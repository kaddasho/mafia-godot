extends Node
## Accounts, friends, private messages and room invites.
## A device keeps a permanent account id + secret; "auth" signs the connection in (creating the
## account the first time). Everything is stored through `store` (Supabase or memory).
##
## Client -> server: auth, friends, search, friend_request, friend_respond, friend_remove,
##                   msg_send, msg_history, invite, photo_set, photo_remove, photo_get,
##                   img_send, img_get, block, unblock, report
## Server -> client: me, friends, search, friend_req, friends_changed, msg, history, invite, photo, img
## Pictures (profile photos, chat images) live in the private storage bucket; the server checks who
## may see them and hands them over itself, so no picture is ever publicly reachable.

const MSG_MAX := 500
const MSG_GAP_MS := 400
const PHOTO_MAX := 200 * 1024  # bytes after decoding (the app sends ~256 px JPEGs)
const IMAGE_MAX := 600 * 1024  # bytes after decoding (the app sends <= 1024 px JPEGs)
const REPORT_MAX := 300
const NEW_ACCOUNTS_PER_MIN := 60  # brand-new accounts the whole server accepts per minute
const HISTORY_PAGE := 30

const Progression := preload("res://progression.gd")

var store: Node
var server: Node  # for _send(id, data) and the room of a client
var online: Dictionary = {}  # account id -> Client
var _last_msg: Dictionary = {}  # account id -> ms
var _new_accounts: Array = []  # creation times (ms) of accounts made in the last minute


func handles(t: String) -> bool:
	return t in ["auth", "friends", "search", "friend_request", "friend_respond", "friend_remove", "msg_send", "msg_history",
		"invite", "photo_set", "photo_remove", "photo_get", "img_send", "img_get", "block", "unblock", "report",
		"report_msg", "link_start", "link_finish", "link_native", "ad_double", "account_delete", "privacy", "join_friend", "join_answer", "host_answer", "invite_answer", "equip", "leaderboard",
		"daily_claim", "pro_verify", "pro_double", "referral", "pro_gift", "gift_send", "shop_buy", "shop_wear", "shop_set"]


func handle(c: Object, m: Dictionary) -> void:
	var t := str(m.get("t", ""))
	if t == "auth":
		await _auth(c, m)
		return
	if t == "link_finish":  # comes from the sign-in web page, not from the app
		await _link_finish(c, str(m.get("nonce", "")), str(m.get("access_token", "")))
		return
	if c.account == "":
		_err(c, "not_signed_in")
		return
	match t:
		"friends":
			await send_friends(c)
		"search":
			await _search(c, str(m.get("q", "")).strip_edges().left(30))
		"friend_request":
			await _request(c, str(m.get("to", "")))
		"friend_respond":
			await _respond(c, str(m.get("from", "")), bool(m.get("accept", false)))
		"friend_remove":
			await _remove(c, str(m.get("id", "")))
		"msg_send":
			await _msg_send(c, str(m.get("to", "")), str(m.get("body", "")), str(m.get("ref", "")))
		"msg_history":
			await _history(c, str(m.get("with", "")), int(m.get("before", 0)))
		"photo_set":
			await _photo_set(c, str(m.get("data", "")))
		"photo_remove":
			await _photo_remove(c)
		"photo_get":
			await _photo_get(c, str(m.get("account", "")))
		"img_send":
			await _img_send(c, str(m.get("to", "")), str(m.get("data", "")), str(m.get("body", "")), str(m.get("ref", "")))
		"img_get":
			await _img_get(c, int(m.get("id", 0)))
		"block":
			await _block(c, str(m.get("id", "")), true)
		"unblock":
			await _block(c, str(m.get("id", "")), false)
		"report":
			await _report(c, str(m.get("id", "")), str(m.get("reason", "")))
		"invite":
			await _invite(c, str(m.get("to", "")))
		"report_msg":
			await _report_msg(c, int(m.get("id", 0)), str(m.get("reason", "")))
		"link_start":
			_link_start(c, str(m.get("nonce", "")))
		"ad_double":
			await _ad_double(c)
		"pro_double":
			await _ad_double(c, true)
		"daily_claim":
			await _daily_claim(c)
		"pro_verify":
			await _pro_verify(c, str(m.get("json", "")), str(m.get("sig", "")))
		"referral":
			await _referral(c, str(m.get("from", "")).to_lower())
		"pro_gift":
			await _pro_gift(c, str(m.get("to", "")).to_lower())
		"shop_buy":
			await _shop_buy(c, str(m.get("item", "")))
		"shop_set":
			await _shop_set(c, str(m.get("set", "")))
		"shop_wear":
			await _shop_wear(c, str(m.get("kind", "")), str(m.get("item", "")))
		"gift_send":
			await _gift_send(c, str(m.get("to", "")).to_lower(), str(m.get("gift", "")), bool(m.get("free", false)), bool(m.get("room", false)))
		"link_native":
			await _link_native(c, str(m.get("id_token", "")), str(m.get("nonce", "")))
		"account_delete":
			await _account_delete(c)
		"privacy":
			await _privacy(c, m)
		"equip":
			await _equip(c, str(m.get("frame", "")), str(m.get("title", "")))
		"leaderboard":
			var scope := str(m.get("scope", ""))
			await _leaderboard(c, scope if scope in ["friends", "season", "country"] else "global")
		"join_friend":
			await _join_friend(c, str(m.get("id", "")))
		"join_answer":
			await _join_answer(c, str(m.get("from", "")), bool(m.get("accept", false)))
		"host_answer":
			_host_answer(c, str(m.get("from", "")), bool(m.get("accept", false)))
		"invite_answer":
			await _invite_answer(c, str(m.get("to", "")), bool(m.get("accept", false)))


## Called by the server when a connection closes.
func signed_out(c: Object) -> void:
	if c.account != "" and online.get(c.account) == c:
		online.erase(c.account)
		await _tell_friends(c.account)


func _send(c: Object, data: Dictionary) -> void:
	server._send(c.id, data)


func _err(c: Object, code: String) -> void:
	_send(c, {"t": "error", "code": code})


static func _valid_id(s: String) -> bool:
	return s.length() == 36 and s.count("-") == 4 and s.replace("-", "").is_valid_hex_number()


static func _hash(secret: String) -> String:
	var h := HashingContext.new()
	h.start(HashingContext.HASH_SHA256)
	h.update(secret.to_utf8_buffer())
	return h.finish().hex_encode()


# --- account ---

func _auth(c: Object, m: Dictionary) -> void:
	var id := str(m.get("account", "")).to_lower()
	var secret := str(m.get("secret", ""))
	if not _valid_id(id) or secret.length() < 32:
		_err(c, "auth_failed")
		return
	var profile := {
		"name": str(m.get("name", "")).strip_edges().left(20),
		"gender": str(m.get("gender", "")) if str(m.get("gender", "")) in ["m", "f"] else "",
		"country": str(m.get("country", "")).to_lower().left(2),
	}
	if profile.name == "":
		profile.name = "Player"
	var p: Dictionary = await store.get_player(id)
	if p.is_empty():
		# at most NEW_ACCOUNTS_PER_MIN brand-new accounts a minute for the whole server: a script
		# creating fake accounts in bulk is slowed down, real new players almost never notice
		var now := Time.get_ticks_msec()
		_new_accounts = _new_accounts.filter(func(t: int) -> bool: return now - t < 60000)
		if _new_accounts.size() >= NEW_ACCOUNTS_PER_MIN:
			_err(c, "busy")
			return
		_new_accounts.append(now)
		p = profile.duplicate()
		p.merge({"id": id, "secret_hash": _hash(secret), "tag": randi_range(1000, 9999)})
		p = await store.create_player(p)
		if p.is_empty():
			_err(c, "storage_error")
			return
	elif p.secret_hash != _hash(secret):
		_err(c, "auth_failed")
		return
	elif bool(p.get("banned", false)):
		_err(c, "banned")  # suspended by a moderator after reports
		return
	else:
		# only what the app actually sent: a phone that just got this account back (Google sign-in)
		# has no name / gender / country yet and must not wipe the saved ones
		var changes := {"last_seen": Time.get_datetime_string_from_system(true) + "Z"}
		for k in ["gender", "country"]:
			if str(profile[k]) != "":
				changes[k] = profile[k]
		if str(m.get("name", "")).strip_edges() != "":
			changes["name"] = profile.name
		await store.update_player(id, changes)
		p.merge(changes, true)
	if c.account != "" and c.account != id and online.get(c.account) == c:
		online.erase(c.account)  # this phone signed out and now uses another account
		await _tell_friends(c.account)
	c.show_online = bool(m.get("show_online", true))
	c.allow_join = bool(m.get("allow_join", true))
	c.profile = {"name": str(p.get("name", profile.name)), "gender": str(p.get("gender", "")) if p.get("gender") != null else "",
		"country": str(p.get("country", "")) if p.get("country") != null else "", "avatar": clampi(int(m.get("avatar", 0)), 0, 15)}
	var prog := Progression.clean(p.get("progress"))
	var sum := Progression.summary(prog)
	c.progress = {"level": sum.level, "rp": int(sum.rp), "frame": sum.frame, "title": sum.title, "pro": sum.pro,
		"ring": str(sum.eq.get("ring", "")), "bubble": str(sum.eq.get("bubble", "")), "line": str(sum.eq.get("line", "")), "entry": str(sum.eq.get("entry", ""))}
	c.account = id
	c.photo = str(p.get("photo", "")) if p.get("photo") != null else ""
	online[id] = c
	_send(c, {"t": "me", "id": id, "name": p.name, "tag": int(p.tag), "photo": c.photo, "persistent": store.persistent(),
		"gender": c.profile.gender, "country": c.profile.country, "progress": sum,
		"google": str(p.get("google_id", "")) not in ["", "<null>"], "admin": is_admin(id)})
	await send_friends(c)
	await _tell_friends(id)


# --- friends ---

## Friend list with requests both ways, online state, room and unread count.
func send_friends(c: Object) -> void:
	var me: String = c.account
	var links: Array = await store.get_friendships(me)
	var others := {}
	for f: Dictionary in links:
		var other: String = f.b if f.a == me else f.a
		var status := "friend" if f.status == "accepted" else ("outgoing" if f.requester == me else "incoming")
		others[other] = status
	var people: Array = await store.get_players(others.keys())
	var unread: Dictionary = await store.unread_counts(me)
	var list := []
	for p: Dictionary in people:
		var status: String = others[p.id]
		var friend_client: Object = online.get(p.id) if status == "friend" else null
		if friend_client != null and not friend_client.show_online:
			friend_client = null  # appears offline (privacy); the room is never shown either
		var playing: bool = friend_client != null and friend_client.room_code != ""
		list.append({
			"id": p.id, "name": p.name, "gender": p.get("gender", ""), "country": p.get("country", ""), "tag": int(p.get("tag", 0)),
			"photo": _photo_of(p), "status": status,
			"online": friend_client != null,
			"state": "offline" if friend_client == null else ("playing" if playing else "available"),
			# how you can join them: "direct" (they allow it), "request" (they approve each time), "" = no
			"join": ("direct" if friend_client.allow_join else "request") if playing else "",
			"unread": int(unread.get(p.id, 0)),
			"level": Progression.level_of(Progression.clean(p.get("progress")).xp)[0], "frame": _frame_of(p),
		})
	# people you blocked, so you can unblock them
	var blocked_ids: Array = await store.blocked_by(me)
	var blocked := []
	for p: Dictionary in await store.get_players(blocked_ids):
		blocked.append({"id": p.id, "name": p.name, "gender": p.get("gender", ""), "country": p.get("country", ""), "tag": int(p.get("tag", 0))})
	_send(c, {"t": "friends", "list": list, "blocked": blocked})


func _search(c: Object, q: String) -> void:
	if q.length() < 2:
		_send(c, {"t": "search", "results": []})
		return
	var found: Array = await store.search_players(q)
	var mine: Array = await store.blocked_by(c.account)
	var results := []
	for p: Dictionary in found:
		if p.id != c.account and not mine.has(p.id):
			results.append({"id": p.id, "name": p.name, "gender": p.get("gender", ""), "country": p.get("country", ""), "tag": int(p.get("tag", 0)), "photo": _photo_of(p)})
	_send(c, {"t": "search", "results": results})


func _request(c: Object, to: String) -> void:
	var me: String = c.account
	var target_player: Dictionary = await store.get_player(to) if _valid_id(to) else {}
	if to == me or target_player.is_empty():
		_err(c, "bad_target")
		return
	var blocked: bool = await store.is_blocked(me, to)
	if blocked:
		_err(c, "blocked")
		return
	var f: Dictionary = await store.get_friendship(me, to)
	if f.get("status", "") == "accepted":
		return
	if f.get("status", "") == "pending" and f.requester == to:
		await store.set_friendship(me, to, "accepted", to)  # they had asked us: that's a yes
	else:
		await store.set_friendship(me, to, "pending", me)
		var target: Object = online.get(to)
		if target != null:
			var p: Dictionary = await store.get_player(me)
			_send(target, {"t": "friend_req", "from": {"id": me, "name": p.get("name", ""), "country": p.get("country", ""), "gender": p.get("gender", "")}})
	await _refresh(me)
	await _refresh(to)


func _respond(c: Object, from: String, accept: bool) -> void:
	var me: String = c.account
	var f: Dictionary = await store.get_friendship(me, from)
	if f.get("status", "") != "pending" or f.requester != from:
		_err(c, "bad_target")
		return
	if accept:
		await store.set_friendship(me, from, "accepted", from)
	else:
		await store.delete_friendship(me, from)
	await _refresh(me)
	await _refresh(from)


func _remove(c: Object, other: String) -> void:
	await store.delete_friendship(c.account, other)
	await _refresh(c.account)
	await _refresh(other)


## Accepted friends who have not blocked each other: the only pairs that may message and share images.
func _are_friends(x: String, y: String) -> bool:
	var f: Dictionary = await store.get_friendship(x, y)
	if f.get("status", "") != "accepted":
		return false
	var blocked: bool = await store.is_blocked(x, y)
	return not blocked


# --- messages ---

func _msg_send(c: Object, to: String, body: String, ref: String = "") -> void:
	var me: String = c.account
	body = body.strip_edges().left(MSG_MAX)
	if body == "" or body.begins_with(GIFT_MARK):  # gifts only through gift_send
		return
	var friends: bool = await _are_friends(me, to)
	if not friends:
		_err(c, "not_friends")
		return
	var now := Time.get_ticks_msec()
	if now - int(_last_msg.get(me, -100000)) < MSG_GAP_MS:
		return
	_last_msg[me] = now
	var row: Dictionary = await store.add_message(me, to, body)
	var out := {"t": "msg", "m": _public_msg(row)}
	_send(c, out.merged({"ref": ref}))  # the ref lets the app swap its "sending" copy for this one
	var target: Object = online.get(to)
	if target != null:
		_send(target, out)


## A page of the conversation: the latest messages, or the ones older than `before` (scrolling up).
func _history(c: Object, other: String, before: int = 0) -> void:
	var friends: bool = await _are_friends(c.account, other)
	if not friends:
		_err(c, "not_friends")
		return
	var msgs: Array = await store.get_messages(c.account, other, HISTORY_PAGE, before)
	if before <= 0:
		await store.mark_read(c.account, other)
		var them: Object = online.get(other)
		if them != null:
			_send(them, {"t": "msg_read", "by": c.account})  # their ticks turn to "read"
	_send(c, {"t": "history", "with": other, "messages": msgs.map(func(r: Dictionary) -> Dictionary: return _public_msg(r)), "before": before, "more": msgs.size() >= HISTORY_PAGE})


## Room invite to an online friend: they get the room code and can join with one tap.
func _invite(c: Object, to: String) -> void:
	if c.room_code == "":
		_err(c, "not_in_room")
		return
	var friends: bool = await _are_friends(c.account, to)
	if not friends:
		_err(c, "not_friends")
		return
	var target: Object = online.get(to)
	if target == null or not target.show_online:
		_err(c, "friend_offline")
		return
	var room: Object = server.room_of(c)
	if room != null and not room.is_public and room.host_id != c.id:
		# private room: the host approves invitations sent by other players
		var host: Object = server.client(room.host_id)
		if host == null or host.account == "":
			_err(c, "need_host")
			return
		var tp: Dictionary = await store.get_player(to)
		_pending_invites[room.code + ":" + to] = c.account
		_send(host, {"t": "invite_ask", "from": _card(c), "to": {"id": to, "name": tp.get("name", "")}})
		_send(c, {"t": "invite_pending"})
		return
	_send(target, {"t": "invite", "code": c.room_code, "from": _card(c)})
	_send(c, {"t": "invite_sent"})
	await _bump(c.account, "invites")


# --- pushing changes ---

## Fresh friend list to this account if it is online.
func _refresh(account: String) -> void:
	var c: Object = online.get(account)
	if c != null:
		await send_friends(c)


## Online friends of `account` get a fresh list (someone came online / went offline).
func _tell_friends(account: String) -> void:
	var links: Array = await store.get_friendships(account)
	for f: Dictionary in links:
		if f.status == "accepted":
			await _refresh(f.b if f.a == account else f.a)


## A friend's room changed (joined / left a room): their friends' lists show it.
func room_changed(c: Object) -> void:
	if c.account != "":
		await _tell_friends(c.account)


# --- pictures ---

static func _photo_of(p: Dictionary) -> String:
	return str(p.get("photo", "")) if p.get("photo") != null else ""


## Base64 text from the app -> image bytes, or empty if it is not a JPEG/PNG of acceptable size.
static func _decode_image(data: String, max_bytes: int) -> PackedByteArray:
	if data.length() > max_bytes * 4 / 3 + 8:
		return PackedByteArray()
	var bytes := Marshalls.base64_to_raw(data)
	if bytes.size() < 64 or bytes.size() > max_bytes:
		return PackedByteArray()
	var jpeg := bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF
	var png := bytes[0] == 0x89 and bytes[1] == 0x50 and bytes[2] == 0x4E and bytes[3] == 0x47
	return bytes if jpeg or png else PackedByteArray()


static func _random_name() -> String:
	return Crypto.new().generate_random_bytes(8).hex_encode()


## Your own profile photo (only ever your own account: the path comes from the signed-in connection).
func _photo_set(c: Object, data: String) -> void:
	var bytes := _decode_image(data, PHOTO_MAX)
	if bytes.is_empty():
		_err(c, "bad_image")
		return
	var ver := _random_name()
	var ok: bool = await store.put_file("photos/%s/%s.jpg" % [c.account, ver], bytes)
	if not ok:
		_err(c, "upload_failed")
		return
	var old: String = c.photo
	await store.update_player(c.account, {"photo": ver})
	c.photo = ver
	if old != "":
		await store.delete_file("photos/%s/%s.jpg" % [c.account, old])
	await _photo_changed(c)


func _photo_remove(c: Object) -> void:
	if c.photo == "":
		return
	var old: String = c.photo
	await store.update_player(c.account, {"photo": ""})
	c.photo = ""
	await store.delete_file("photos/%s/%s.jpg" % [c.account, old])
	await _photo_changed(c)


func _photo_changed(c: Object) -> void:
	_send(c, {"t": "me_photo", "photo": c.photo})
	server.photo_changed(c)
	await _tell_friends(c.account)


## Profile photos are shown to everyone a player meets (rooms, search), so any signed-in player may
## fetch one - but only through the server, never by a public link.
func _photo_get(c: Object, account: String) -> void:
	if not _valid_id(account):
		return
	var p: Dictionary = await store.get_player(account)
	var ver := _photo_of(p)
	if ver == "":
		_send(c, {"t": "photo", "account": account, "ver": "", "data": ""})
		return
	var bytes: PackedByteArray = await store.get_file("photos/%s/%s.jpg" % [account, ver])
	_send(c, {"t": "photo", "account": account, "ver": ver, "data": Marshalls.raw_to_base64(bytes) if not bytes.is_empty() else ""})


## Image in a private chat: only between accepted friends (checked here, not only in the app).
## `ref` comes back with the result so the app can match it to its pending upload.
func _img_send(c: Object, to: String, data: String, body: String, ref: String) -> void:
	var me: String = c.account
	var friends: bool = await _are_friends(me, to)
	if not friends:
		_send(c, {"t": "img_failed", "ref": ref, "code": "not_friends"})
		return
	var bytes := _decode_image(data, IMAGE_MAX)
	if bytes.is_empty():
		_send(c, {"t": "img_failed", "ref": ref, "code": "bad_image"})
		return
	var ab: Array = store.pair(me, to)
	var path := "chat/%s_%s/%s.jpg" % [ab[0], ab[1], _random_name()]
	var ok: bool = await store.put_file(path, bytes)
	if not ok:
		_send(c, {"t": "img_failed", "ref": ref, "code": "upload_failed"})
		return
	var row: Dictionary = await store.add_message(me, to, body.strip_edges().left(MSG_MAX), path)
	var out := {"t": "msg", "m": _public_msg(row), "ref": ref}
	_send(c, out)
	var target: Object = online.get(to)
	if target != null:
		_send(target, {"t": "msg", "m": _public_msg(row)})


## Only the two people in that conversation can open its images.
func _img_get(c: Object, id: int) -> void:
	var m: Dictionary = await store.get_message(id)
	var path := str(m.get("image", "")) if m.get("image") != null else ""
	if path == "" or bool(m.get("hidden", false)) or (m.get("sender") != c.account and m.get("receiver") != c.account):
		_send(c, {"t": "img", "id": id, "data": ""})
		return
	var bytes: PackedByteArray = await store.get_file(path)
	_send(c, {"t": "img", "id": id, "data": Marshalls.raw_to_base64(bytes) if not bytes.is_empty() else ""})


## Message as the app sees it: the storage path stays on the server, only "has an image" goes out.
static func _public_msg(row: Dictionary) -> Dictionary:
	var out := row.duplicate()
	out["image"] = row.get("image") != null and str(row.get("image", "")) != ""
	if bool(row.get("hidden", false)):  # reported: neither text nor picture is handed out any more
		out["body"] = ""
		out["image"] = false
		out["hidden"] = true
	return out


# --- blocking and reports ---

## Blocking ends the friendship and stops requests, messages and images both ways.
func _block(c: Object, other: String, on: bool) -> void:
	if not _valid_id(other) or other == c.account:
		_err(c, "bad_target")
		return
	await store.set_block(c.account, other, on)
	if on:
		await store.delete_friendship(c.account, other)
	await _refresh(c.account)
	await _refresh(other)


func _report(c: Object, other: String, reason: String) -> void:
	if not _valid_id(other) or other == c.account:
		_err(c, "bad_target")
		return
	await store.add_report(c.account, other, reason.strip_edges().left(REPORT_MAX))
	_send(c, {"t": "reported", "id": other})

## Report one message or image you received: it is stored for the moderator together with the
## sender, and hidden for both of you at once (the image is no longer handed out to anyone).
func _report_msg(c: Object, id: int, reason: String) -> void:
	var m: Dictionary = await store.get_message(id) if id > 0 else {}
	if m.is_empty() or str(m.get("receiver", "")) != c.account:
		_err(c, "bad_target")
		return
	var image := str(m.get("image", "")) if m.get("image") != null else ""
	await store.add_report(c.account, str(m.sender), reason.strip_edges().left(REPORT_MAX), id, image)
	await store.hide_message(id)
	m["hidden"] = true
	var out := {"t": "msg_hidden", "id": id}
	_send(c, out)
	var sender: Object = online.get(str(m.sender))
	if sender != null:
		_send(sender, out)
	_send(c, {"t": "reported", "id": str(m.sender), "message": id})


# --- Google sign-in (links the device account to a Google account, or restores it on a new phone) ---
# 1. The app sends link_start with a random one-time code and opens the sign-in page in the browser.
# 2. The page signs in with Google through Supabase Auth and sends link_finish with that code and
#    its access token over its own WebSocket. 3. The server checks the token with Supabase.

const LINK_TTL_MS := 10 * 60 * 1000
var _links: Dictionary = {}  # one-time code -> {client, at}


func _link_start(c: Object, nonce: String) -> void:
	if nonce.length() < 32 or not nonce.is_valid_hex_number():
		_err(c, "bad_target")
		return
	var now := Time.get_ticks_msec()
	for k: String in _links.keys():  # forget old codes
		if now - int(_links[k].at) > LINK_TTL_MS:
			_links.erase(k)
	_links[nonce] = {"client": c, "at": now}


func _link_finish(page: Object, nonce: String, access_token: String) -> void:
	var link: Dictionary = _links.get(nonce, {})
	_links.erase(nonce)  # each code works once
	var app: Object = link.get("client")
	if link.is_empty() or Time.get_ticks_msec() - int(link.at) > LINK_TTL_MS or app == null or app.account == "":
		_send(page, {"t": "link_done", "ok": false, "code": "expired"})
		return
	var user: Dictionary = await store.auth_user(access_token)
	await _link_gid(app, page, str(user.get("id", "")))


## Sign-in inside the app (Android Credential Manager, no browser): the app sends the Google ID token
## and the raw nonce it hashed into it; Supabase turns them into the same Auth user as the website.
func _link_native(app: Object, id_token: String, nonce: String) -> void:
	if id_token == "" or id_token.length() > 8192 or nonce.length() > 128:
		_send(app, {"t": "link_failed"})
		return
	var user: Dictionary = await store.google_id_token_user(id_token, nonce)
	await _link_gid(app, null, str(user.get("id", "")))


## Links the app's account to this Google (Supabase Auth) user, or hands the phone the account that
## already has it. `page`: the sign-in web page to answer, or null for the in-app sign-in.
func _link_gid(app: Object, page: Object, gid: String) -> void:
	if not is_instance_valid(app) or app.account == "":
		return
	if gid == "":
		if page != null:
			_send(page, {"t": "link_done", "ok": false, "code": "auth_failed"})
		_send(app, {"t": "link_failed"})
		return
	var owner: Dictionary = await store.find_player_by_google(gid)
	if not owner.is_empty() and str(owner.id) != app.account:
		if bool(owner.get("banned", false)):
			if page != null:
				_send(page, {"t": "link_done", "ok": false, "code": "banned"})
			_send(app, {"t": "link_failed", "code": "banned"})
			return
		# this Google account already has a game account: hand it to this phone with a new secret
		var secret := Crypto.new().generate_random_bytes(32).hex_encode()
		await store.update_player(str(owner.id), {"secret_hash": _hash(secret)})
		var old: Object = online.get(str(owner.id))
		if old != null and old != app:
			_err(old, "signed_in_elsewhere")
		_send(app, {"t": "account_restore", "account": str(owner.id), "secret": secret})
	else:
		await store.update_player(app.account, {"google_id": gid})
		_send(app, {"t": "linked"})
	if page != null:
		_send(page, {"t": "link_done", "ok": true})


# --- account deletion (Google Play: in the app and on the website) ---

## Deletes the account for good: profile photos, the images this player sent, the account row with
## its friendships, messages, blocks and reports, and the Google sign-in record.
func _account_delete(c: Object) -> void:
	var id: String = c.account
	var p: Dictionary = await store.get_player(id)
	for path: String in await store.list_files("photos/%s/" % id):
		await store.delete_file(path)
	for path: String in await store.images_sent_by(id):
		await store.delete_file(path)
	var friends: Array = (await store.get_friendships(id)).map(func(f: Dictionary) -> String: return str(f.b if f.a == id else f.a))
	var ok: bool = await store.delete_player(id)
	if not ok:
		_err(c, "storage_error")
		return
	var gid := str(p.get("google_id", "")) if p.get("google_id") != null else ""
	await store.delete_auth_user(gid)
	online.erase(id)
	c.account = ""
	c.photo = ""
	_send(c, {"t": "account_deleted"})
	for other: String in friends:
		await _refresh(other)

# --- privacy, joining friends, approvals, blocked players in the same room ---

var _pending_invites: Dictionary = {}  # "<room code>:<invited account>" -> account of the friend who invited
var _join_requests: Dictionary = {}  # "<friend account>><requester account>" -> true (waiting for the friend)
var _host_requests: Dictionary = {}  # "<room code>:<requester account>" -> true (waiting for the host)


## Small public card of a signed-in player (invites, requests).
func _card(c: Object) -> Dictionary:
	return {"id": c.account, "name": c.profile.get("name", ""), "country": c.profile.get("country", ""), "gender": c.profile.get("gender", "")}


## "Show me as online" and "friends may join me" switches from the app.
func _privacy(c: Object, m: Dictionary) -> void:
	if m.has("show_online"):
		c.show_online = bool(m.show_online)
	if m.has("allow_join"):
		c.allow_join = bool(m.allow_join)
	await _tell_friends(c.account)


## "Join" next to a friend in the list. They must be a friend, online and visible, and in a room.
func _join_friend(c: Object, to: String) -> void:
	var friends: bool = await _are_friends(c.account, to)
	var target: Object = online.get(to)
	if not friends or target == null or not target.show_online or target.room_code == "":
		_err(c, "friend_unavailable")
		return
	if target.room_code == c.room_code:
		return
	if not target.allow_join:
		# they decide each time
		_join_requests[to + ">" + c.account] = true
		_send(target, {"t": "join_request", "from": _card(c)})
		_send(c, {"t": "join_requested"})
		return
	_try_join(c, target)


## The friend answers "X wants to join you".
func _join_answer(c: Object, from: String, accept: bool) -> void:
	var key: String = c.account + ">" + from
	if not _join_requests.has(key):
		return
	_join_requests.erase(key)
	var requester: Object = online.get(from)
	if requester == null:
		return
	if not accept:
		_err(requester, "join_declined")
		return
	_try_join(requester, c)


## Room checks shared by every way of joining a friend: full rooms say so, private rooms need their
## host (unless the friend is the host), a running game means waiting for the next round.
func _try_join(c: Object, friend: Object) -> void:
	var room: Object = server.room_of(friend)
	if room == null:
		_err(c, "friend_unavailable")
		return
	if room.mode == "ranked" or (room.seats_taken() >= room.max_players and not room.is_open()):
		_err(c, "room_full")
		return
	if not room.is_public and room.host_id != friend.id:
		var host: Object = server.client(room.host_id)
		if host == null:
			_err(c, "need_host")
			return
		_host_requests[room.code + ":" + c.account] = true
		_send(host, {"t": "join_ask_host", "from": _card(c), "via": friend.profile.get("name", "")})
		_send(c, {"t": "join_requested", "host": true})
		return
	server.join_room(c, room)


## The host of a private room answers "X (friend of Y) wants to join".
func _host_answer(c: Object, from: String, accept: bool) -> void:
	var room: Object = server.room_of(c)
	if room == null or room.host_id != c.id:
		return
	var key: String = room.code + ":" + from
	if not _host_requests.has(key):
		return
	_host_requests.erase(key)
	var requester: Object = online.get(from)
	if requester == null:
		return
	if not accept:
		_err(requester, "join_declined")
	elif room.seats_taken() >= room.max_players:
		_err(requester, "room_full")
	else:
		server.join_room(requester, room)


## The host of a private room answers "X wants to invite Y".
func _invite_answer(c: Object, to: String, accept: bool) -> void:
	var room: Object = server.room_of(c)
	if room == null or room.host_id != c.id:
		return
	var key: String = room.code + ":" + to
	var inviter_id: String = _pending_invites.get(key, "")
	if inviter_id == "":
		return
	_pending_invites.erase(key)
	var inviter: Object = online.get(inviter_id)
	if not accept:
		if inviter != null:
			_err(inviter, "invite_declined")
		return
	var target: Object = online.get(to)
	if target == null or not target.show_online:
		if inviter != null:
			_err(inviter, "friend_offline")
		return
	_send(target, {"t": "invite", "code": room.code, "from": _card(inviter) if inviter != null else _card(c)})
	if inviter != null:
		_send(inviter, {"t": "invite_sent"})


## Entering a room with someone you blocked (or who blocked you): only a notice to the one who
## blocked, who decides to stay or leave. Nothing is told to the blocked player.
func block_alert(c: Object, room: Object) -> void:
	if c.account == "":
		return
	var here := {}  # account -> [client, name]
	for p: Dictionary in room.players + room.waiting:
		var other: Object = server.client(str(p.id))
		if other != null and other != c and other.account != "":
			here[other.account] = [other, str(p.name)]
	if here.is_empty():
		return
	var mine: Array = await store.blocked_by(c.account)
	var names := []
	for acc: String in mine:
		if here.has(acc):
			names.append(here[acc][1])
	if not names.is_empty():
		_send(c, {"t": "blocked_here", "names": names})
	for acc: String in await store.blockers_of(c.account):
		if here.has(acc):
			_send(here[acc][0], {"t": "blocked_here", "names": [c.profile.get("name", "")]})

# --- progression: XP, levels, achievements, frames, titles (rules in progression.gd) ---

## The frame a player wears (only if still unlocked).
func _frame_of(p: Dictionary) -> String:
	var prog := Progression.clean(p.get("progress"))
	return prog.f if Progression.frames_of(prog).has(prog.f) else ""


## Level / frame / title for a player's seat in a room.
func room_extra(c: Object) -> Dictionary:
	return c.progress


## A game ended in `room`: every player in it gets the game counted once (the game id is kept,
## so a repeated call never counts it twice), XP, rank points, any new achievements, and a fresh
## summary with whatever the game unlocked.
func record_match(results: Array, room: Object) -> void:
	var accounts := results.map(func(r: Dictionary) -> String: return str(r.account))
	var rated: bool = room.mode in ["", "ranked"]  # classic and fast are for fun: XP, but no rating
	var gid: String = room.game_id  # read now: the room may start another game while this runs
	# first everyone's rating before the game, for the team averages (Elo is team against team)
	var progs := {}
	for r: Dictionary in results:
		var p: Dictionary = await store.get_player(str(r.account))
		if not p.is_empty():
			progs[str(r.account)] = Progression.clean(p.get("progress"))
	var sums := {"mafia": [0.0, 0], "town": [0.0, 0]}
	for r: Dictionary in results:
		if progs.has(str(r.account)):
			var side := "mafia" if str(r.role) in ["mafia", "silencer"] else "town"
			sums[side][0] += float(progs[str(r.account)].rp)
			sums[side][1] += 1
	var avg := func(side: String) -> float:
		return sums[side][0] / sums[side][1] if sums[side][1] > 0 else float(Progression.START_RP)
	for r: Dictionary in results:
		var account := str(r.account)
		if not progs.has(account):
			continue
		var prog: Dictionary = progs[account]
		if prog.g == gid:
			continue  # already counted
		prog.g = gid
		var was := _unlocks(prog)
		var links: Array = await store.get_friendships(account)
		r["friend_in_game"] = links.any(func(f: Dictionary) -> bool:
			return f.status == "accepted" and accounts.has(str(f.b if f.a == account else f.a)))
		var before: int = Progression.level_of(prog.xp)[0]
		var gained := Progression.add_game(prog, r)
		prog["dx"] = {"g": gid, "xp": gained, "at": int(Time.get_unix_time_from_system())}  # a rewarded ad can double it
		var side := "mafia" if str(r.role) in ["mafia", "silencer"] else "town"
		var rank := Progression.rank_game(prog, r, r.get("group", accounts), int(r.get("players", accounts.size())) if rated else 0, int(r.get("rounds", 0)),
			avg.call(side), avg.call("town" if side == "mafia" else "mafia"))
		var new: Array = Progression.check_achievements(prog)
		await _save_progress(account, prog, new, before, gained, was, rank)
		await _referral_check(account, prog)

## Rewarded ad watched after a match: that match's XP once more. Once per match, within 15 minutes,
## at most AD_DOUBLES_PER_DAY a day (the app asks after the ad SDK reported the reward).
const AD_DOUBLES_PER_DAY := 10

func _ad_double(c: Object, pro: bool = false) -> void:
	var p: Dictionary = await store.get_player(c.account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	var dx: Dictionary = prog.get("dx") if prog.get("dx") is Dictionary else {}
	var dd: Dictionary = prog.get("dd") if prog.get("dd") is Dictionary else {}
	var today := Time.get_date_string_from_system(true)
	if str(dd.get("day", "")) != today:
		dd = {"day": today, "n": 0}
	var xp := int(dx.get("xp", 0))
	if pro and not prog.pro:
		xp = 0  # "double without an ad" is for Pro only
	if xp <= 0 or int(Time.get_unix_time_from_system()) - int(dx.get("at", 0)) > 900 or int(dd.n) >= AD_DOUBLES_PER_DAY:
		_send(c, {"t": "ad_double_done", "ok": false})
		return
	var was := _unlocks(prog)
	var before: int = Progression.level_of(prog.xp)[0]
	prog.xp = int(prog.xp) + xp
	prog.erase("dx")
	dd.n = int(dd.n) + 1
	prog["dd"] = dd
	var new: Array = Progression.check_achievements(prog)
	await _save_progress(c.account, prog, new, before, xp, was)
	_send(c, {"t": "ad_double_done", "ok": true, "xp": xp})


## Daily reward: once per (UTC) day; coming back the next day grows the streak (day 1..7, then again).
func _daily_claim(c: Object) -> void:
	var p: Dictionary = await store.get_player(c.account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	var st := Progression.daily_state(prog)
	if not bool(st.ready):
		_send(c, {"t": "daily_done", "ok": false})
		return
	var was := _unlocks(prog)
	var before: int = Progression.level_of(prog.xp)[0]
	prog["dl"] = {"day": Progression.today(), "streak": int(st.streak)}
	prog.xp = int(prog.xp) + int(st.xp)
	var new: Array = Progression.check_achievements(prog)
	await _save_progress(c.account, prog, new, before, int(st.xp), was)
	_send(c, {"t": "daily_done", "ok": true, "xp": int(st.xp), "day": int(st.day), "streak": int(st.streak)})


## Pro bought in Google Play: the purchase (Google's JSON and its signature) is checked with the
## app's Play licence key (env PLAY_LICENSE_KEY, base64 from Play Console > Monetization setup),
## must be this app's "pro" product, paid, and made from this account. Then Pro is kept for good.
const PRO_PRODUCT := "pro"
const PRO_GIFT_PRODUCT := "pro_gift"  # Pro bought for a friend (consumable: can be bought again)
const PACKAGE := "com.oday.mafianight"

func _pro_verify(c: Object, json_text: String, sig: String) -> void:
	var data: Variant = JSON.parse_string(json_text) if json_text != "" else null
	var product := str(data.get("productId", "")) if data is Dictionary else ""
	var ok := _purchase_valid(json_text, sig, c.account, product)
	if ok != "":
		push_warning("purchase refused (%s) for %s" % [ok, c.account])
		_send(c, {"t": "pro_done", "ok": false, "why": ok, "product": product})
		return
	var token := str(data.get("purchaseToken", ""))
	var order := str(data.get("orderId", token))
	var p: Dictionary = await store.get_player(c.account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	var reply := {"t": "pro_done", "ok": true, "token": token, "product": product, "consume": product != PRO_PRODUCT}
	if prog.ord.has(order):
		_send(c, reply)  # counted before (the app asks again until it could consume it)
		return
	var was := _unlocks(prog)
	var before: int = Progression.level_of(prog.xp)[0]
	match product:
		PRO_PRODUCT:
			prog.pro = true
			prog["po"] = order
		PRO_GIFT_PRODUCT:
			# Pro bought for a friend: the friend's id rides in the purchase (obfuscatedProfileId)
			var to := str(data.get("obfuscatedProfileId", "")).to_lower()
			if not _valid_id(to) or to == c.account or (await store.get_player(to)).is_empty():
				_send(c, {"t": "pro_done", "ok": false, "why": "no_friend", "product": product})
				return
			await _make_pro(to, "bought:" + c.account, str(c.profile.get("name", "")))
			reply["to"] = to
		_:
			prog.coins = int(prog.coins) + int(Progression.COIN_PACKS[product])
			reply["coins"] = prog.coins
	prog.ord.append(order)
	prog.ord = prog.ord.slice(-100)
	await _save_progress(c.account, prog, [], before, 0, was)
	_send(c, reply)


## Makes `to` Pro (a gift) and tells them.
func _make_pro(to: String, why: String, from_name: String) -> void:
	var p: Dictionary = await store.get_player(to)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	if prog.pro:
		return
	var was := _unlocks(prog)
	prog.pro = true
	prog["po"] = why
	await _save_progress(to, prog, [], Progression.level_of(prog.xp)[0], 0, was)
	var friend: Object = online.get(to)
	if friend != null:
		_send(friend, {"t": "pro_gifted", "from": from_name})


## A gift in a chat: costs coins (or today's free rose), the friend gets XP, and it shows in the chat.
const GIFT_MARK := "🎁gift:"

func _gift_send(c: Object, to: String, gift: String, free: bool, in_room: bool = false) -> void:
	# in a game room: to anyone at the same table, and everyone there sees it; else: a friend, in the chat
	var room: Object = server.room_of(c) if in_room else null
	var ok_target := false
	if Progression.GIFTS.has(gift) and _valid_id(to) and to != c.account:
		if in_room:
			ok_target = room != null and not room.player_by_account(to).is_empty()
		else:
			ok_target = await _are_friends(c.account, to)
	if not ok_target:
		_send(c, {"t": "gift_done", "ok": false, "why": "bad"})
		return
	var p: Dictionary = await store.get_player(c.account)
	var prog := Progression.clean(p.get("progress"))
	var fg: Dictionary = prog.get("fg") if prog.get("fg") is Dictionary else {}
	var cost: int = int(Progression.GIFTS[gift][0])
	if free:
		if gift != Progression.FREE_GIFT or str(fg.get("day", "")) == Progression.today():
			_send(c, {"t": "gift_done", "ok": false, "why": "free_used"})
			return
		prog["fg"] = {"day": Progression.today()}
	elif int(prog.coins) < cost:
		_send(c, {"t": "gift_done", "ok": false, "why": "coins"})
		return
	else:
		prog.coins = int(prog.coins) - cost
	await _save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
	# the friend gets the XP
	var xp: int = int(Progression.GIFTS[gift][1])
	var fp: Dictionary = await store.get_player(to)
	if not fp.is_empty():
		var fprog := Progression.clean(fp.get("progress"))
		var was := _unlocks(fprog)
		var before: int = Progression.level_of(fprog.xp)[0]
		fprog.xp = int(fprog.xp) + xp
		fprog.s["gifts_got"] = int(fprog.s.get("gifts_got", 0)) + 1
		var new: Array = Progression.check_achievements(fprog)
		await _save_progress(to, fprog, new, before, xp, was)
	var target: Object = online.get(to)
	if in_room:
		var to_seat: Dictionary = room.player_by_account(to)
		var from_seat: Dictionary = room.player_by_account(c.account)
		room.announce({"t": "room_gift", "gift": gift, "xp": xp, "from": c.account, "to": to,
			"from_name": str(from_seat.get("name", c.profile.get("name", ""))), "to_name": str(to_seat.get("name", ""))})
	else:
		var row: Dictionary = await store.add_message(c.account, to, GIFT_MARK + gift)
		var out := {"t": "msg", "m": _public_msg(row)}
		_send(c, out)
		if target != null:
			_send(target, out)
	if target != null:
		_send(target, {"t": "gift_got", "gift": gift, "xp": xp, "from": str(c.profile.get("name", "")), "room": in_room})
	_send(c, {"t": "gift_done", "ok": true, "gift": gift, "coins": prog.coins, "free": free})


## The game's owner (env PRO_ADMINS: account ids, comma separated) can give Pro to friends for free.
static func is_admin(account: String) -> bool:
	return account != "" and account in OS.get_environment("PRO_ADMINS").to_lower().replace(" ", "").split(",", false)


func _pro_gift(c: Object, to: String) -> void:
	if not is_admin(c.account) or not _valid_id(to):
		_err(c, "not_allowed")
		return
	var link: Dictionary = await store.get_friendship(c.account, to)
	if link.is_empty() or str(link.get("status", "")) != "accepted":
		_send(c, {"t": "pro_gift_done", "ok": false, "to": to})
		return
	await _make_pro(to, "gift:" + c.account, str(c.profile.get("name", "")))
	_send(c, {"t": "pro_gift_done", "ok": true, "to": to})


## "" if the purchase is good, else why not.
func _purchase_valid(json_text: String, sig: String, account: String, product: String = PRO_PRODUCT) -> String:
	var key_b64 := OS.get_environment("PLAY_LICENSE_KEY").strip_edges()
	if key_b64 == "":
		return "no_key"
	if json_text == "" or sig == "":
		return "empty"
	var data: Variant = JSON.parse_string(json_text)
	if not data is Dictionary:
		return "bad_json"
	if str(data.get("packageName", "")) != PACKAGE or str(data.get("productId", "")) != product \
			or not (product in [PRO_PRODUCT, PRO_GIFT_PRODUCT] or Progression.COIN_PACKS.has(product)):
		return "wrong_product"
	if int(data.get("purchaseState", 1)) != 0:
		return "not_paid"
	var owner := str(data.get("obfuscatedAccountId", ""))
	if owner != "" and owner != _hash(account):
		return "other_account"
	var pem := "-----BEGIN PUBLIC KEY-----\n"
	for i in range(0, key_b64.length(), 64):
		pem += key_b64.substr(i, 64) + "\n"
	pem += "-----END PUBLIC KEY-----\n"
	var key := CryptoKey.new()
	if key.load_from_string(pem, true) != OK:
		return "bad_key"
	var h := HashingContext.new()
	h.start(HashingContext.HASH_SHA1)
	h.update(json_text.to_utf8_buffer())
	var digest := h.finish()
	if not Crypto.new().verify(HashingContext.HASH_SHA1, digest, Marshalls.base64_to_raw(sig), key):
		return "bad_signature"
	return ""


## The app was installed from a friend's invite link (Play Store referrer): remember who invited.
## Only for a new player (no games yet), not yourself, once.
func _referral(c: Object, from: String) -> void:
	if not _valid_id(from) or from == c.account:
		return
	var p: Dictionary = await store.get_player(c.account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	if str(prog.get("rf", "")) != "" or int(prog.s.get("matches", 0)) > 0:
		return
	if (await store.get_player(from)).is_empty():
		return
	prog["rf"] = from
	await store.update_player(c.account, {"progress": prog})


## After a game: an invited player who reached REFERRAL_GAMES games pays out the invite, once, to both.
func _referral_check(account: String, prog: Dictionary) -> void:
	var from := str(prog.get("rf", ""))
	if from == "" or bool(prog.get("rfd", false)) or int(prog.s.get("matches", 0)) < Progression.REFERRAL_GAMES:
		return
	prog["rfd"] = true
	for who: String in [account, from]:
		var p: Dictionary = prog if who == account else Progression.clean((await store.get_player(who)).get("progress"))
		if who != account and (await store.get_player(who)).is_empty():
			continue
		var was := _unlocks(p)
		var before: int = Progression.level_of(p.xp)[0]
		p.xp = int(p.xp) + Progression.REFERRAL_XP
		if who == from:
			p.s["recruits"] = int(p.s.get("recruits", 0)) + 1
		var new: Array = Progression.check_achievements(p)
		await _save_progress(who, p, new, before, Progression.REFERRAL_XP, was)
		var c: Object = online.get(who)
		if c != null:
			_send(c, {"t": "referral_done", "xp": Progression.REFERRAL_XP, "inviter": who == from})


## +1 to a stat outside games (invites sent).
func _bump(account: String, stat: String) -> void:
	var p: Dictionary = await store.get_player(account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	var was := _unlocks(prog)
	prog.s[stat] = int(prog.s.get(stat, 0)) + 1
	var before: int = Progression.level_of(prog.xp)[0]
	var new: Array = Progression.check_achievements(prog)
	await _save_progress(account, prog, new, before, 0, was)


## Frames and titles unlocked right now, to tell what a change adds.
func _unlocks(prog: Dictionary) -> Array:
	return [Progression.frames_of(prog), Progression.titles_of(prog)]


## Saves the progress and tells the player (if online) and their room (seat level / frame / title).
## `was` = _unlocks() before the change (new frames / titles are sent for the reward reveal),
## `rank` = Progression.rank_game() result.
func _save_progress(account: String, prog: Dictionary, new: Array, level_before: int, gained: int, was: Array = [], rank: Dictionary = {}) -> void:
	await store.update_player(account, {"progress": prog, "rp": prog.rp, "season": prog.season, "season_games": prog.sg, "ranked_games": prog.rk})
	var sum := Progression.summary(prog)
	var c: Object = online.get(account)
	if c == null:
		return
	c.progress = {"level": sum.level, "rp": int(sum.rp), "frame": sum.frame, "title": sum.title, "pro": sum.pro,
		"ring": str(sum.eq.get("ring", "")), "bubble": str(sum.eq.get("bubble", "")), "line": str(sum.eq.get("line", "")), "entry": str(sum.eq.get("entry", ""))}
	var msg := {"t": "progress", "p": sum, "new": new, "level_up": sum.level > level_before, "gained": gained}
	if not was.is_empty():
		msg["new_frames"] = sum.frames.filter(func(id: String) -> bool: return not was[0].has(id))
		msg["new_titles"] = sum.titles.filter(func(id: String) -> bool: return not was[1].has(id))
	if not rank.is_empty():
		msg["rank"] = rank
	_send(c, msg)
	var room: Object = server.room_of(c)
	if room != null:
		room.set_progress(account, sum.level, sum.frame, sum.title, sum.pro, sum.eq)


## Leaderboards: "global" (everyone who played ranked), "season" (ranked this season), "country"
## (your country), "friends" (you and your friends). Top 100 rows, plus your own place even when you
## are not in them ("you" = position, "me" = your row).
func _leaderboard(c: Object, scope: String) -> void:
	var season := Progression.season_now()
	var p: Dictionary = await store.get_player(c.account)
	var mine := Progression.clean(p.get("progress"))
	var country := str(p.get("country", ""))
	var rows: Array = []
	var filter := {}
	match scope:
		"friends":
			var ids := [c.account]
			for f: Dictionary in await store.get_friendships(c.account):
				if f.status == "accepted":
					ids.append(str(f.b if f.a == c.account else f.a))
			rows = await store.players_progress(ids)
		"season":
			filter = {"season": season}
		"country":
			filter = {"country": country}
	if scope != "friends":
		rows = await store.top_rated(filter, 100)
	var list := []
	for row: Dictionary in rows:
		list.append(_board_row(row))
	list.sort_custom(func(x: Dictionary, y: Dictionary) -> bool: return x.rp > y.rp)
	var me_row := _board_row(p)
	var pos := -1
	for i in list.size():
		if list[i].id == c.account:
			pos = i + 1
	var played: bool = mine.rk > 0 and (scope != "season" or (str(p.get("season", "")) == season and mine.sg > 0))
	if pos < 0 and played and scope != "friends":
		pos = await store.count_rated_above(filter, mine.rp) + 1  # your place outside the top 100
	_send(c, {"t": "leaderboard", "scope": scope, "season": season, "country": country, "rows": list,
		"you": pos, "me": me_row, "ranked": played})


func _board_row(p: Dictionary) -> Dictionary:
	var prog := Progression.clean(p.get("progress"))
	var s: Dictionary = prog.s
	return {"id": str(p.get("id", "")), "name": str(p.get("name", "")), "gender": str(p.get("gender", "")),
		"country": str(p.get("country", "")), "tag": int(p.get("tag", 0)), "photo": _photo_of(p),
		"rp": prog.rp, "rank": Progression.rank_of(prog.rp), "level": Progression.level_of(prog.xp)[0],
		"wins": int(s.get("wins", 0)), "matches": int(s.get("matches", 0)),
		"frame": prog.f if Progression.frames_of(prog).has(prog.f) else "", "title": prog.t if Progression.titles_of(prog).has(prog.t) else ""}

## Buy a shop item with coins (the week's item is cheaper). Bought items are worn at once.
func _shop_buy(c: Object, item: String) -> void:
	if not Progression.SHOP.has(item):
		_send(c, {"t": "shop_done", "ok": false, "why": "item"})
		return
	var p: Dictionary = await store.get_player(c.account)
	var prog := Progression.clean(p.get("progress"))
	if (prog.own as Array).has(item):
		_send(c, {"t": "shop_done", "ok": false, "why": "owned"})
		return
	var cost := Progression.shop_price(item)
	if int(prog.coins) < cost:
		_send(c, {"t": "shop_done", "ok": false, "why": "coins"})
		return
	prog.coins = int(prog.coins) - cost
	(prog.own as Array).append(item)
	prog.eq[Progression.SHOP[item][0]] = item
	await _save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
	_send(c, {"t": "shop_done", "ok": true, "item": item, "coins": prog.coins})


## A whole set: buys what is missing of it (cheaper together) and puts all of it on. A Pro set is only put on.
func _shop_set(c: Object, id: String) -> void:
	var items: Array = Progression.SETS.get(id, Progression.PRO_SETS.get(id, []))
	if items.is_empty():
		_send(c, {"t": "shop_done", "ok": false, "why": "item"})
		return
	var p: Dictionary = await store.get_player(c.account)
	var prog := Progression.clean(p.get("progress"))
	if Progression.SETS.has(id):
		var cost := Progression.set_price(id, prog.own)[1]
		if int(prog.coins) < cost:
			_send(c, {"t": "shop_done", "ok": false, "why": "coins"})
			return
		prog.coins = int(prog.coins) - cost
		(prog.own as Array).append_array(Progression.set_missing(id, prog.own))
	for item: String in items:
		if not Progression.can_wear(prog, item):
			_send(c, {"t": "shop_done", "ok": false, "why": "item"})
			return
		prog.eq[Progression.item_kind(item)] = item
	await _save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
	_send(c, {"t": "shop_done", "ok": true, "set": id, "coins": prog.coins})


## Wear an owned shop item of one kind, or none ("").
func _shop_wear(c: Object, kind: String, item: String) -> void:
	if not Progression.SHOP_KINDS.has(kind):
		return
	var p: Dictionary = await store.get_player(c.account)
	var prog := Progression.clean(p.get("progress"))
	if item != "" and (Progression.item_kind(item) != kind or not Progression.can_wear(prog, item)):
		_err(c, "not_unlocked")
		return
	prog.eq[kind] = item
	await _save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)


## Wear an unlocked frame / title ("" = none). Anything not unlocked is refused.
func _equip(c: Object, frame: String, title: String) -> void:
	var p: Dictionary = await store.get_player(c.account)
	var prog := Progression.clean(p.get("progress"))
	if (frame != "" and not Progression.frames_of(prog).has(frame)) or (title != "" and not Progression.titles_of(prog).has(title)):
		_err(c, "not_unlocked")
		return
	prog.f = frame
	prog.t = title
	await _save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)