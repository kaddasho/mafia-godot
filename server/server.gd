extends Node
## Headless Mafia server: accepts WebSocket clients, routes their messages to rooms, ticks room clocks.
## Run:  Godot_v4.7.2-stable_win64_console.exe --headless --path server   (optional: -- --port=8080)
## Online it runs from the Dockerfile in this folder; the host's PORT variable picks the port.

const Room := preload("res://room.gd")
const Store := preload("res://store.gd")
const Social := preload("res://social.gd")
const CODE_CHARS := "ABCDEFGHJKLMNPQRSTUVWXYZ"
const MAX_VOICE_BYTES := 4096
## Flood protection. Each player has two buckets that refill over time: one for text messages, one
## for voice packets. A normal player never empties them (talking sends ~17 voice packets a second,
## tapping around a few messages); a modified app that floods gets its extra packets dropped, and one
## that keeps flooding is disconnected. Online every player arrives through the host's proxy, so the
## server cannot tell people apart by address: limits are per connection, plus a cap on all of them.
const TEXT_BURST := 40.0  # messages that may arrive at once (opening a screen sends several)
const TEXT_PER_SEC := 12.0
const VOICE_BURST := 40.0  # voice packets
const VOICE_PER_SEC := 25.0  # 60 ms packets: ~17 a second while talking
const FLOOD_KICK := 400  # packets dropped in a row before the connection is closed
const MAX_CLIENTS := 3000  # all open connections together
const HANDSHAKE_MS := 10000  # a connection must finish opening within this time
const DEFAULT_NAMES := {"ar": "لاعب", "ru": "Игрок", "en": "Player", "tr": "Oyuncu", "de": "Spieler"}


const Progression := preload("res://progression.gd")


class Client:
	var id: String
	var token: String
	var ws: WebSocketPeer
	var room_code: String = ""
	var welcomed: bool = false
	var account: String = ""  # permanent account id once signed in ("auth")
	var photo: String = ""  # version of the account's profile photo ("" = none)
	var show_online: bool = true  # privacy: friends see this player as online (false = appear offline)
	var allow_join: bool = true  # privacy: friends may join this player's room without asking
	var profile: Dictionary = {}  # name / gender / country / avatar from the last sign-in
	var progress: Dictionary = {}  # level / frame / title shown on this player's seat
	var key_busy: bool = false  # a key is being bought or used: one at a time
	var opened_at: int = 0  # when the socket was accepted (ms)
	var text_tokens: float = TEXT_BURST
	var voice_tokens: float = VOICE_BURST
	var refilled_at: int = 0
	var dropped: int = 0  # packets dropped in a row for flooding

	## Takes one token from the text or voice bucket; false = over the limit, drop the packet.
	func allow(voice: bool, now: int) -> bool:
		var dt := (now - refilled_at) / 1000.0
		refilled_at = now
		text_tokens = minf(TEXT_BURST, text_tokens + dt * TEXT_PER_SEC)
		voice_tokens = minf(VOICE_BURST, voice_tokens + dt * VOICE_PER_SEC)
		if voice:
			if voice_tokens < 1.0:
				dropped += 1
				return false
			voice_tokens -= 1.0
		else:
			if text_tokens < 1.0:
				dropped += 1
				return false
			text_tokens -= 1.0
		dropped = 0
		return true


var _tcp := TCPServer.new()
var _social: Social
var _crypto := Crypto.new()
var _clients: Dictionary = {}  # id -> Client
var _rooms: Dictionary = {}  # code -> Room
var _parked: Dictionary = {}  # token -> Client whose socket closed while in a room


func _ready() -> void:
	var port := 8080
	if OS.has_environment("PORT"):  # set by hosts such as Render
		port = int(OS.get_environment("PORT"))
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--port="):
			port = int(arg.get_slice("=", 1))
		elif arg.begins_with("--grace="):
			Room.grace_ms = int(arg.get_slice("=", 1))
		elif arg.begins_with("--modewait="):
			Room.mode_wait = float(arg.get_slice("=", 1))
		elif arg.begins_with("--botwait="):
			Room.bot_wait_ms = int(arg.get_slice("=", 1))
	var store := Store.new()
	add_child(store)
	_social = Social.new()
	_social.store = store
	_social.server = self
	add_child(_social)
	if _tcp.listen(port) != OK:
		push_error("Can't listen on port %d" % port)
		get_tree().quit(1)
		return
	print("Mafia server listening on port %d" % port)


func _process(_delta: float) -> void:
	while _tcp.is_connection_available():
		if _clients.size() >= MAX_CLIENTS:
			_tcp.take_connection().disconnect_from_host()  # full: refuse instead of slowing everyone
			continue
		var c := Client.new()
		c.opened_at = Room.now_ms()
		c.refilled_at = c.opened_at
		c.id = _crypto.generate_random_bytes(4).hex_encode()
		c.token = _crypto.generate_random_bytes(16).hex_encode()
		c.ws = WebSocketPeer.new()
		# room for chat images and profile photos (sent as base64 text)
		c.ws.inbound_buffer_size = 1 << 20
		c.ws.outbound_buffer_size = 1 << 21
		c.ws.accept_stream(_tcp.take_connection())
		_clients[c.id] = c

	var tick_now := Room.now_ms()
	for c: Client in _clients.values():
		c.ws.poll()
		match c.ws.get_ready_state():
			WebSocketPeer.STATE_CONNECTING:
				if tick_now - c.opened_at > HANDSHAKE_MS:
					c.ws.close()  # never finished opening: don't let half-open sockets pile up
			WebSocketPeer.STATE_OPEN:
				if not c.welcomed:
					c.welcomed = true
					_send(c.id, {"t": "welcome", "id": c.id, "token": c.token, "news": _news()})
				while c.ws.get_available_packet_count() > 0:
					var pkt := c.ws.get_packet()
					var text := c.ws.was_string_packet()
					if not c.allow(not text, tick_now):
						if c.dropped >= FLOOD_KICK:
							c.ws.close(1008, "flood")
							break
						continue  # over the limit: dropped
					if text:
						_handle(c, pkt.get_string_from_utf8())
					else:
						_relay_voice(c, pkt)
			WebSocketPeer.STATE_CLOSED:
				_clients.erase(c.id)
				_social.signed_out(c)
				var room: Room = _rooms.get(c.room_code)
				if room != null:
					room.disconnect_player(c.id)
					_parked[c.token] = c

	var now := Room.now_ms()
	for room: Room in _rooms.values():
		room.tick(now)
		if room.is_empty():
			_rooms.erase(room.code)

	# Forget parked sessions whose seat is gone (grace ran out, room closed).
	for token: String in _parked.keys():
		var c: Client = _parked[token]
		var room: Room = _rooms.get(c.room_code)
		if room == null or room.find(c.id).is_empty() or room.find(c.id).gone:
			_parked.erase(token)


func _send(id: String, data: Dictionary) -> void:
	var c: Client = _clients.get(id)
	if c != null and c.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		c.ws.send_text(JSON.stringify(data))


## A rewarded ad watched to the end (the app asks after the ad SDK reported the reward): a few coins,
## Progression.AD_COINS_PER_DAY times a day.
func _ad_coins(c: Client) -> void:
	if c.account == "":
		return
	var p: Dictionary = await _social.store.get_player(c.account)
	if p.is_empty():
		return
	var prog := Progression.clean(p.get("progress"))
	var left := Progression.ad_coins_left(prog)
	if left <= 0:
		_send(c.id, {"t": "ad_coins_done", "ok": false, "left": 0})
		return
	prog["ac"] = {"day": Progression.today(), "n": Progression.AD_COINS_PER_DAY - left + 1}
	prog.coins = int(prog.coins) + Progression.AD_COINS
	await _social._save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
	_send(c.id, {"t": "ad_coins_done", "ok": true, "coins": Progression.AD_COINS, "left": left - 1})


const CODE_TRIES := 5  # wrong codes an account may type in an hour
var _code_tries := {}  # account -> [wrong codes, when the hour is over (ms)]


## A gift code typed in the shop. The codes live only in the server's settings (REDEEM_CODES, separated by
## commas, eight letters or more), never in the code. A right one gives everything the shop sells.
func _use_code(c: Client, text: String) -> void:
	if c.account == "" or c.key_busy:
		_send(c.id, {"t": "code_done", "ok": false, "why": "sign_in" if c.account == "" else "busy"})
		return
	var now := Room.now_ms()
	var tries: Array = _code_tries.get(c.account, [0, 0])
	if now > int(tries[1]):
		tries = [0, now + 3600000]
	if int(tries[0]) >= CODE_TRIES:
		_send(c.id, {"t": "code_done", "ok": false, "why": "wait"})
		return
	if not Progression.code_ok(text, OS.get_environment("REDEEM_CODES")):
		tries[0] = int(tries[0]) + 1
		_code_tries[c.account] = tries
		_send(c.id, {"t": "code_done", "ok": false, "why": "code"})
		return
	c.key_busy = true
	var p: Dictionary = await _social.store.get_player(c.account)
	if not p.is_empty():
		var prog := Progression.clean(p.get("progress"))
		var n := Progression.give_all(prog)
		if n > 0:
			await _social._save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
		_send(c.id, {"t": "code_done", "ok": true, "n": n})
	c.key_busy = false


## More keys for private rooms, for coins (n of them) or for a rewarded ad (n = 0).
func _get_keys(c: Client, n: int) -> void:
	if c.account == "" or c.key_busy:
		return
	c.key_busy = true
	var p: Dictionary = await _social.store.get_player(c.account)
	if not p.is_empty():
		var prog := Progression.clean(p.get("progress"))
		var why := Progression.get_keys(prog, n)
		if why == "":
			await _social._save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
		_send(c.id, {"t": "keys_done", "ok": why == "", "why": why, "n": maxi(n, 1)})
	c.key_busy = false


## The key for a private room. Without an account there is nothing to count, so nothing is taken.
func _take_key(c: Client) -> bool:
	if c.account == "":
		return true
	if c.key_busy:
		return false
	c.key_busy = true
	var ok := true
	var p: Dictionary = await _social.store.get_player(c.account)
	if not p.is_empty():
		var prog := Progression.clean(p.get("progress"))
		ok = Progression.take_key(prog)
		if ok:
			await _social._save_progress(c.account, prog, [], Progression.level_of(prog.xp)[0], 0)
		else:
			_send(c.id, {"t": "keys_done", "ok": false, "why": "key"})
	c.key_busy = false
	return ok and _clients.has(c.id)


func _handle(c: Client, text: String) -> void:
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	var m: Dictionary = parsed
	if _social.handles(str(m.get("t", ""))):
		_social.handle(c, m)
		return
	if str(m.get("t", "")) == "ad_coins":
		_ad_coins(c)
		return
	if str(m.get("t", "")) == "code":
		_use_code(c, str(m.get("code", "")))
		return
	if str(m.get("t", "")) == "key_get":
		_get_keys(c, int(m.get("n", -1)))
		return
	# "key": an app that knows the keys (older ones make private rooms as before)
	if str(m.get("t", "")) == "create" and not bool(m.get("isPublic", false)) and bool(m.get("key", false)):
		if not await _take_key(c):
			return
	var room: Room = _rooms.get(c.room_code)
	var err := ""
	match str(m.get("t", "")):
		"create":
			_leave(c, false)
			var max_count := clampi(int(m.get("maxPlayers", Room.MAX_PLAYERS)), Room.MIN_PLAYERS, Room.MAX_PLAYERS)
			var player_name := _clean_name(m)
			var created := _new_room(player_name, bool(m.get("isPublic", false)), max_count)
			created.lang = str(m.get("lang", ""))
			created.pace = str(m.get("pace", "medium")) if Room.PACES.has(str(m.get("pace", ""))) else "medium"
			created.open_talk = bool(m.get("openTalk", false))
			created.extra_roles = bool(m.get("extraRoles", true))
			err = _enter_room(c, created, player_name, m)
		"join":
			_leave(c, false)
			var target: Room = _rooms.get(str(m.get("code", "")).strip_edges().to_upper())
			if target != null and target.mode == "ranked":
				err = "room_full"  # ranked rooms are put together by level and rating only
			else:
				err = "room_not_found" if target == null else _enter_room(c, target, _clean_name(m), m)
		"quick":
			_leave(c, false)
			var player_name := _clean_name(m)
			var target: Room = null
			var mode := str(m.get("mode", ""))
			if Room.MODES.has(mode):
				if mode == "ranked" and c.account == "":
					err = "ranked_sign_in"
				else:
					err = _enter_room(c, _mode_room(c, mode, player_name, str(m.get("lang", ""))), player_name, m)
				if err != "":
					_send(c.id, {"t": "error", "code": err})
				return
			for r: Room in _rooms.values():  # apps without the modes: any open room but ranked
				if r.is_public and r.mode != "ranked" and r.is_open():
					target = r
					break
			if target == null:
				target = _new_room(player_name, true, Room.MAX_PLAYERS)
				target.lang = str(m.get("lang", ""))
				target.auto_start = true  # quick-play rooms start themselves; hosted rooms wait for the host
				target.bot_fill = true  # and bots fill the seats when not enough people come
			err = _enter_room(c, target, player_name, m)
		"list":
			var listed := []
			for r: Room in _rooms.values():
				if r.is_public and r.mode != "ranked" and r.is_open():
					listed.append(r.summary())
			_send(c.id, {"t": "rooms", "rooms": listed})
		"resume":
			_resume(c, str(m.get("token", "")))
		"leave":
			_leave(c, true)
		"ready":
			if room != null:
				room.set_ready(c.id, bool(m.get("value", true)))
		"start":
			err = "not_in_room" if room == null else room.start(c.id)
		"settings":
			if room == null:
				err = "not_in_room"
			elif m.has("pace"):
				err = room.set_pace(c.id, str(m.pace))
			elif m.has("mafia"):
				err = room.set_mafia(c.id, int(m.mafia))
			elif m.has("openTalk"):
				err = room.set_open_talk(c.id, bool(m.openTalk))
			elif m.has("extraRoles"):
				err = room.set_extra_roles(c.id, bool(m.extraRoles))
			elif m.has("cards"):
				err = room.set_cards(c.id, m.cards)
			elif m.has("maxPlayers"):
				err = room.set_max_players(c.id, int(m.maxPlayers))
		"turn":
			err = "not_in_room" if room == null else room.turn(c.id, str(m.get("action", "")), str(m.get("target", "")))
		"react":
			err = "not_in_room" if room == null else room.react(c.id, int(m.get("e", -1)))
		"chat":
			err = "not_in_room" if room == null else room.chat(c.id, str(m.get("text", "")))
		"mute":
			if room != null:
				room.set_muted(c.id, bool(m.get("on", false)))
		"act":
			err = "not_in_room" if room == null else room.act(c.id, str(m.get("target", "")))
		"skip":
			err = "not_in_room" if room == null else room.skip(c.id)
		"vote":
			var target_id: Variant = m.get("target")
			err = "not_in_room" if room == null else room.vote(c.id, "" if target_id == null else str(target_id))
		"ping":
			_send(c.id, {"t": "pong"})
	if err != "":
		_send(c.id, {"t": "error", "code": err})


## Binary packets are voice: forwarded as [8-byte speaker id][audio] to whoever may hear the speaker.
func _relay_voice(c: Client, audio: PackedByteArray) -> void:
	var room: Room = _rooms.get(c.room_code)
	if room == null or audio.is_empty() or audio.size() > MAX_VOICE_BYTES:
		return
	var out := c.id.to_ascii_buffer() + audio
	for id in room.voice_targets(c.id):
		var listener: Client = _clients.get(id)
		if listener != null and listener.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
			listener.ws.send(out, WebSocketPeer.WRITE_MODE_BINARY)


## A new connection takes over an earlier session (same token): it gets back that player id and seat.
func _resume(c: Client, token: String) -> void:
	var old: Client = _parked.get(token)
	if old == null:
		# The old socket may not have noticed it is dead yet.
		for other: Client in _clients.values():
			if other != c and other.token == token and token != "":
				old = other
				_clients.erase(other.id)
				other.ws.close()
				break
	var room: Room = null if old == null else _rooms.get(old.room_code)
	if room == null or room.find(old.id).is_empty() or room.find(old.id).gone:
		_send(c.id, {"t": "resume_failed"})
		return
	_parked.erase(token)
	_leave(c, false)
	_clients.erase(c.id)
	c.id = old.id
	c.token = old.token
	c.room_code = old.room_code
	if c.account == "" and old.account != "":
		c.account = old.account
		c.photo = old.photo
		c.profile = old.profile
		c.progress = old.progress
		c.show_online = old.show_online
		c.allow_join = old.allow_join
		_social.online[old.account] = c
	_clients[c.id] = c
	_send(c.id, {"t": "welcome", "id": c.id, "token": c.token, "resumed": true, "news": _news()})
	room.reconnect_player(c.id)


## A room of the start button for this player: one that waits for people (ranked: of about the same level and
## rating, the closest first), or a new one.
func _mode_room(c: Client, mode: String, player_name: String, lang: String) -> Room:
	var best: Room = null
	var near := INF
	var level := int(c.progress.get("level", 1))
	var rp := int(c.progress.get("rp", Progression.START_RP))
	for r: Room in _rooms.values():
		if r.mode != mode or not r.is_open() or r.seats_taken() == 0:
			continue
		var d := r.distance_to(level, rp) if mode == "ranked" else -float(r.players.size())  # the fullest first
		if mode == "ranked" and d > r.reach(Room.now_ms()):
			continue
		if d < near:
			near = d
			best = r
	if best == null:
		best = _new_room(player_name, true, int(Room.MODES[mode].seats))
		best.lang = lang
		best.set_mode(mode)
	return best


func _new_room(room_name: String, public: bool, max_count: int) -> Room:
	var code := ""
	while code == "" or _rooms.has(code):
		code = ""
		for i in 4:
			code += CODE_CHARS[randi() % CODE_CHARS.length()]
	var room := Room.new(code, room_name, public, max_count, _send)
	room.on_game_over = func(results: Array) -> void: _social.record_match(results, room)
	_rooms[code] = room
	return room


## Joins `room` with the profile sent in the message: gender "m"/"f", country as a 2-letter code.
## Called by Social when a player changes their profile photo while in a room.
func photo_changed(c: Client) -> void:
	var room: Room = _rooms.get(c.room_code)
	if room != null:
		room.set_photo(c.account, c.photo)


func _enter_room(c: Client, room: Room, player_name: String, m: Dictionary) -> String:
	var gender := str(m.get("gender", ""))
	if gender not in ["m", "f"]:
		gender = ""
	var country := str(m.get("country", "")).strip_edges().to_lower()
	if country.length() != 2 or not country.is_valid_identifier():
		country = ""
	var avatar := clampi(int(m.get("avatar", 0)), 0, 15)
	var extra: Dictionary = _social.room_extra(c).duplicate()
	extra["roles"] = int(m.get("roles", 0))  # how many roles this app knows (old apps: the classic four)
	var err := room.add_player(c.id, player_name, gender, country, c.account, avatar, c.photo, extra)
	if err == "":
		c.room_code = room.code
		_social.room_changed(c)
		_social.block_alert(c, room)
		_arrive(c, room, player_name)
	elif room.is_empty():
		_rooms.erase(room.code)
	return err


## Somebody came in. Who wears a whole set is the king of the table: the ring and the line are known here, and only when
## they fit together is the rest looked up (read only). Then everyone sees the entrance the player wears (Pro: the theatre).
func _arrive(c: Object, room: Object, player_name: String) -> void:
	var extra: Dictionary = _social.room_extra(c)
	var king := ""
	var sets: Array = Progression.SETS.values() + Progression.PRO_SETS.values()
	if sets.any(func(items: Array) -> bool: return items.has(str(extra.get("ring", ""))) and items.has(str(extra.get("line", "")))):
		var p: Dictionary = await _social.store.get_player(c.account)
		var sum := Progression.summary(Progression.clean(p.get("progress")))
		king = Progression.worn_set(sum.eq)
		if king != "":
			room.set_progress(c.account, sum.level, sum.frame, sum.title, sum.pro, sum.eq)
	if bool(extra.get("pro", false)) or str(extra.get("entry", "")) != "":
		# an app before 1.7 shows its "Pro" plate for "pro_enter", so others come with a name it doesn't know
		room.announce({"t": "pro_enter" if bool(extra.get("pro", false)) else "enter", "name": player_name, "frame": str(extra.get("frame", "")), "account": c.account,
			"entry": str(extra.get("entry", "")), "king": king})


## Social puts a player into a room (join a friend, after any approvals); same checks as "join".
func join_room(c: Client, room: Room) -> void:
	if c.room_code == room.code:
		return
	_leave(c, false)
	var err := _enter_room(c, room, _clean_name(c.profile), c.profile)
	if err != "":
		_send(c.id, {"t": "error", "code": err})


func room_of(c: Client) -> Room:
	return _rooms.get(c.room_code)


func client(id: String) -> Client:
	return _clients.get(id)


func _leave(c: Client, notify: bool) -> void:
	if c.room_code == "":
		return
	var room: Room = _rooms.get(c.room_code)
	c.room_code = ""
	_social.room_changed(c)
	if room != null:
		room.remove_player(c.id)
		if room.is_empty():
			_rooms.erase(room.code)
	if notify:
		_send(c.id, {"t": "left"})


func _clean_name(m: Dictionary) -> String:
	var n := str(m.get("name", "")).strip_edges().left(20)
	if n == "":
		n = "%s %d" % [DEFAULT_NAMES.get(str(m.get("lang", "en")), "Player"), randi_range(10, 99)]
	return n


## The news strip on the players' home screen, from the NEWS setting on the host (no new version
## needed): JSON like {"id": "2026-12-a", "ar": "...", "en": "..."}; empty or invalid = no strip.
func _news() -> Dictionary:
	var raw := OS.get_environment("NEWS").strip_edges()
	if raw == "":
		return {}
	var parsed: Variant = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY or str((parsed as Dictionary).get("id", "")) == "":
		return {}
	return parsed
