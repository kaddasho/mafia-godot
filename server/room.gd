extends RefCounted
## One room: its players, the lobby and the game itself
## (roles -> night -> day with speaking turns -> secret vote -> result -> night ...).
## Every change is pushed with broadcast(); each player gets their own view (hidden roles stay hidden).

const Progression := preload("res://progression.gd")
const MIN_PLAYERS := 4
const MAX_PLAYERS := 15
const AUTO_START_MS := 15000
const ROLES_MS := 7000
const RESULT_MS := 7000
const ENDED_MS := 20000
const REACTIONS := 7  # emoji 0..6, drawn by the client
const REACT_GAP_MS := 400  # per player, to stop spam
const CHAT_GAP_MS := 600  # per player, to stop spam
const CHAT_MAX := 200  # characters per chat line
## Phase lengths (ms) the host picks in the lobby; "turn" is each speaker's time in the discussion.
const PACES := {
	"short": {"night": 30000, "day": 60000, "vote": 30000, "turn": 20000},
	"medium": {"night": 45000, "day": 180000, "vote": 45000, "turn": 30000},
	"long": {"night": 60000, "day": 300000, "vote": 60000, "turn": 45000},
}
const NIGHT_ROLES: Array[String] = ["mafia", "doctor", "detective", "sniper", "silencer"]
const MAFIA_TEAM: Array[String] = ["mafia", "silencer"]
## Extra roles: they join from these room sizes, and only when every player's app knows them.
const EXTRA_FROM := {"mayor": 8, "sniper": 9, "silencer": 10}
## Role cards the host may put in or leave out (mafia and citizens are always there), in the order they are dealt.
const CARDS: Array[String] = ["detective", "doctor", "sniper", "mayor", "silencer"]
const ROLES_LEVEL := 2  # what an app sends as "roles" once it knows the sniper, mayor and silencer
const TALK_PHASES: Array[String] = ["night", "day", "vote", "result"]
const BOT_WAIT_MS := 20000  # quick play: bots fill the room when it stays short of players this long
const BOT_TARGET := 7  # quick play: seats filled up to this many with bots
## The ways to play from the start button. seats: room size (classic and fast start when it is full, bots
## take the seats that stay empty). Ranked: people only, of about the same level and rating; it starts with
## `least` of them when nobody else comes. Only ranked changes the rating.
const MODES := {
	"classic": {"seats": 15, "least": 15, "pace": "medium", "bots": true},
	"fast": {"seats": 6, "least": 6, "pace": "short", "bots": true},
	"ranked": {"seats": 8, "least": 6, "pace": "medium", "bots": false},
}
const MODE_START_MS := 6000  # a full room starts after this
const RANKED_START_MS := 25000  # ranked with `least` players waits this long for more
const RANKED_WIDEN_MS := 12000  # every so often ranked accepts players one step further away
const BOT_NAMES_AR := [["سامر", "m"], ["ليلى", "f"], ["كريم", "m"], ["نور", "f"], ["يوسف", "m"], ["ريم", "f"], ["عمر", "m"],
	["هبة", "f"], ["خالد", "m"], ["سلمى", "f"], ["طارق", "m"], ["دانة", "f"], ["فادي", "m"], ["جود", "f"], ["مازن", "m"],
	["رنا", "f"], ["زياد", "m"], ["لين", "f"], ["باسل", "m"], ["تالا", "f"]]
const BOT_NAMES_INTL := [["Alex", "m"], ["Mia", "f"], ["Leo", "m"], ["Emma", "f"], ["Ivan", "m"], ["Sara", "f"], ["Emre", "m"],
	["Lena", "f"], ["Max", "m"], ["Zoe", "f"], ["Omar", "m"], ["Nina", "f"], ["Can", "m"], ["Elif", "f"], ["Tom", "m"]]
const BOT_COUNTRIES_AR := ["sy", "sa", "eg", "iq", "jo", "lb", "ma", "dz", "ae", "kw", "ps", "tn"]
const BOT_COUNTRIES_INTL := ["de", "tr", "ru", "us", "gb", "fr", "nl", "sy", "eg"]

## How long a disconnected player keeps their seat before they count as having left.
static var grace_ms: int = 60000
static var bot_wait_ms: int = BOT_WAIT_MS  # tests shorten it with --botwait=
static var mode_wait: float = 1.0  # tests shorten the waits of the modes with --modewait=

var code: String
var name: String
var is_public: bool
var max_players: int

var lang: String = ""  # creator's language, shown in the public room list
var auto_start: bool = false  # quick-play rooms start on their own once enough players are in
var mode: String = ""  # "classic" / "fast" / "ranked" from the start button, "" = any other room
var _made_at: int = now_ms()
var bot_fill: bool = false  # quick-play rooms: bots take the empty seats when players are short
var _human_join_at: int = 0  # when the last real player joined the lobby (bots wait BOT_WAIT_MS after it)
var _bot_add_at: int = 0  # next bot joins at this time (one by one, like people coming in)
var _bot_seq: int = 0
var pace: String = "medium"
var mafia_count: int = 0  # 0 = automatic
var open_talk: bool = false  # discussion without a time limit; the host moves it on to the vote
var extra_roles: bool = true  # sniper / mayor / silencer in bigger rooms
var cards_auto: bool = true  # the room size decides which roles are dealt
var cards: Array[String] = []  # otherwise the ones the host picked
var phase: String = "lobby"
var deadline: int = 0
var auto_start_at: int = 0
var round_no: int = 0
var host_id: String = ""
## {id, name, gender, country, ready, connected, alive, role, gone, drop_at}
var players: Array[Dictionary] = []
## Joined while a game was running (invite / join a friend): they wait in the lobby view and take a
## seat when the room goes back to the lobby. They see no roles and get no voice or chat.
var waiting: Array[Dictionary] = []

## Speaking turns in the discussion: everyone may talk, the turn just says whose floor it is.
var turn_order: Array[String] = []
var turn_idx: int = -1  # -1 = no current speaker (open floor after the last turn)
var turn_deadline: int = 0
var _last_react: Dictionary = {}  # player id -> ms
var _last_chat: Dictionary = {}  # player id -> ms

var night_actions: Dictionary = {}  # actor id -> target id
var day_skips: Dictionary = {}  # player id -> true
var votes: Dictionary = {}  # voter id -> target id ("" = skip)
var checks: Dictionary = {}  # detective id -> [{target, mafia}]
var last_night: Dictionary = {}
var last_vote: Dictionary = {}
var winner: String = ""

var _send: Callable
## Called once when a game ends, with one result per player (progression: XP, achievements).
var on_game_over: Callable = Callable()
var game_id: String = ""
var _kills: Dictionary = {}  # mafia player id -> night kills they voted for that went through
var _voted_against: Dictionary = {}  # player id -> votes received over the whole game
var _healed: Dictionary = {}  # player id -> the doctor protected them at least once
var _bullets: Dictionary = {}  # sniper id -> true once the one bullet is fired
var silenced: String = ""  # player who can't talk in this day / vote / result
var _last_silenced: String = ""  # the silencer can't pick the same player two nights in a row


func _init(room_code: String, room_name: String, public: bool, max_count: int, send: Callable) -> void:
	code = room_code
	name = room_name
	is_public = public
	max_players = max_count
	_send = send


static func now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


func find(id: String) -> Dictionary:
	for p in players:
		if p.id == id:
			return p
	return {}


## True when nobody is connected and nobody is still within their reconnect window.
func is_empty() -> bool:
	for p in players:
		if p.get("bot", false):
			continue
		if p.connected or p.drop_at > 0:
			return false
	return waiting.is_empty()


## Seats taken, counting the players waiting for the next round.
func seats_taken() -> int:
	return players.size() + waiting.size()


func is_waiting(id: String) -> bool:
	return waiting.any(func(w: Dictionary) -> bool: return w.id == id)


func is_open() -> bool:
	return phase == "lobby" and players.size() - (_bot_ids().size() if mode != "" else 0) < max_players


## Makes this a room of the start button: fixed size and pace, it starts by itself.
func set_mode(value: String) -> void:
	mode = value
	max_players = int(MODES[mode].seats)
	pace = str(MODES[mode].pace)
	auto_start = true
	bot_fill = bool(MODES[mode].bots)


func _bot_target() -> int:
	return BOT_TARGET if mode == "" else max_players


## Ranked: how far these are from the people inside, in steps (5 levels or 100 rating points each).
func distance_to(level: int, rp: int) -> float:
	var n := 0
	var lv := 0.0
	var r := 0.0
	for p in players:
		if not p.gone:
			n += 1
			lv += float(p.level)
			r += float(p.get("rp", 1000))
	return 0.0 if n == 0 else maxf(absf(lv / n - level) / 5.0, absf(r / n - rp) / 100.0)


## Ranked: the steps accepted now. Starts strict and widens while the room waits, so nobody waits for ever.
func reach(now: int) -> float:
	return 1.0 + float(now - _made_at) / (RANKED_WIDEN_MS * mode_wait)


## One line of the public room list.
func summary() -> Dictionary:
	return {"code": code, "name": name, "players": players.size(), "max": max_players,
		"lang": lang, "pace": pace, "mode": mode, "mafia": mafia_count, "openTalk": open_talk, "extraRoles": extra_roles}


# --- lobby ---

func add_player(id: String, player_name: String, gender: String = "", country: String = "", account: String = "", avatar: int = 0, photo: String = "", extra: Dictionary = {}) -> String:
	if seats_taken() >= max_players and not (phase == "lobby" and _bot_ids().size() > 0 and not id.begins_with("bot-")):
		return "room_full"
	if seats_taken() >= max_players:  # full in the lobby, but a bot gives up its seat
		_remove_bot(_bot_ids()[-1])
	var p := {"id": id, "name": player_name, "gender": gender, "country": country, "account": account, "avatar": avatar, "photo": photo,
		"ready": false, "connected": true, "alive": true, "role": "", "gone": false, "drop_at": 0,
		"level": int(extra.get("level", 0)), "frame": str(extra.get("frame", "")), "title": str(extra.get("title", "")),
		"pro": bool(extra.get("pro", false)), "ring": str(extra.get("ring", "")), "bubble": str(extra.get("bubble", "")),
		"line": str(extra.get("line", "")), "king": "",
		"roles": int(extra.get("roles", 0)), "rp": int(extra.get("rp", 1000))}
	if bool(extra.get("bot", false)):
		p.bot = true
		p.ready = true
		p.roles = ROLES_LEVEL
	if phase != "lobby":
		# a game is running: wait for the next round instead of joining it
		waiting.append(p)
		_send.call(id, view_for(p))
		return ""
	players.append(p)
	if not p.get("bot", false):
		_human_join_at = now_ms()
		_trim_bots()
	if host_id == "" and not p.get("bot", false):
		host_id = id
	_update_auto_start()
	broadcast()
	return ""


## Leaving (or disconnecting) in the lobby removes the player; during a game they die and stay listed.
func remove_player(id: String) -> void:
	if is_waiting(id):
		waiting = waiting.filter(func(w: Dictionary) -> bool: return w.id != id)
		return
	var p := find(id)
	if p.is_empty():
		return
	if phase == "lobby":
		players.remove_at(_index(id))
	else:
		p.connected = false
		p.drop_at = 0
		p.gone = true
		p.alive = false
		night_actions.erase(id)
		votes.erase(id)
		day_skips.erase(id)
	if host_id == id:
		_pick_host()
	if phase == "lobby":
		_update_auto_start()
	elif phase != "ended" and (_check_win() or _maybe_advance_early()):
		return
	elif phase == "day" and current_speaker() == id:
		_next_turn()
		return
	broadcast()


## Lost connection: keep the seat for grace_ms, then remove_player() runs from tick().
func disconnect_player(id: String) -> void:
	if is_waiting(id):  # nothing to keep for someone who was only waiting
		remove_player(id)
		return
	var p := find(id)
	if p.is_empty() or p.gone:
		return
	p.connected = false
	p.drop_at = now_ms() + grace_ms
	if host_id == id:
		_pick_host()
	broadcast()


func reconnect_player(id: String) -> bool:
	var p := find(id)
	if p.is_empty() or p.gone:
		return false
	p.connected = true
	p.drop_at = 0
	if host_id == "":
		host_id = id
	broadcast()
	return true


func set_pace(by: String, value: String) -> String:
	var err := _host_lobby(by)
	if err != "":
		return err
	if not PACES.has(value):
		return "bad_value"
	pace = value
	broadcast()
	return ""


## Host's mafia count: 0 = automatic, 1..4 = fixed (capped by max_mafia() when the game starts).
func set_mafia(by: String, value: int) -> String:
	var err := _host_lobby(by)
	if err != "":
		return err
	if value < 0 or value > 4:
		return "bad_value"
	mafia_count = value
	broadcast()
	return ""


func set_extra_roles(by: String, value: bool) -> String:
	var err := _host_lobby(by)
	if err != "":
		return err
	extra_roles = value
	broadcast()
	return ""


## The role cards the host wants in the game, in every mode; anything but a list goes back to automatic.
func set_cards(by: String, value: Variant) -> String:
	if phase != "lobby":
		return "room_in_progress"
	if by != host_id:
		return "not_host"
	if not value is Array:
		cards_auto = true
		cards.clear()
		broadcast()
		return ""
	var picked: Array[String] = []
	for c: String in CARDS:
		if (value as Array).has(c):
			picked.append(c)
	if picked.size() != (value as Array).size() or _town_cards(picked) > max_cards(max_players):
		return "bad_value"
	cards = picked
	cards_auto = false
	broadcast()
	return ""


static func _town_cards(list: Array) -> int:
	return list.filter(func(c: String) -> bool: return not is_mafia(c)).size()


## Seats for town roles in a game of n: one citizen stays at least.
func max_cards(n: int) -> int:
	return maxi(0, n - _mafia_for(n) - 1)


func _mafia_for(n: int) -> int:
	return mini(mafia_count, max_mafia(n)) if mafia_count > 0 else (1 if n < 6 else (2 if n < 9 else (3 if n < 13 else 4)))


## The role cards dealt in a game of n players.
func cards_for(n: int) -> Array[String]:
	var mafia := _mafia_for(n)
	var out: Array[String] = []
	for c: String in CARDS:
		var known: bool = not EXTRA_FROM.has(c) or players.all(func(p: Dictionary) -> bool: return int(p.get("roles", 0)) >= ROLES_LEVEL)
		var wanted: bool = (not EXTRA_FROM.has(c) or (extra_roles and n >= int(EXTRA_FROM[c]))) if cards_auto else cards.has(c)
		var fits: bool = mafia >= 2 if c == "silencer" else (cards_auto or _town_cards(out) < max_cards(n))
		if known and wanted and fits:
			out.append(c)
	return out


static func is_mafia(role: String) -> bool:
	return MAFIA_TEAM.has(role)


func set_open_talk(by: String, value: bool) -> String:
	var err := _host_lobby(by)
	if err != "":
		return err
	open_talk = value
	broadcast()
	return ""


## Room size 4..15; never below the players already inside.
func set_max_players(by: String, value: int) -> String:
	var err := _host_lobby(by)
	if err != "":
		return err
	if value < maxi(MIN_PLAYERS, players.size()) or value > MAX_PLAYERS:
		return "bad_value"
	max_players = value
	broadcast()
	return ""


func _host_lobby(by: String) -> String:
	if phase != "lobby":
		return "room_in_progress"
	if by != host_id or mode != "":  # the modes have fixed settings
		return "not_host"
	return ""


## Mafia must start as a clear minority, otherwise they win at once.
static func max_mafia(n: int) -> int:
	return maxi(1, mini(4, (n - 1) / 2))


## Emoji reaction, sent to everyone in the room; doesn't touch the game state.
func react(id: String, emoji: int) -> String:
	var p := find(id)
	if p.is_empty() or emoji < 0 or emoji >= REACTIONS:
		return "bad_value"
	var now := now_ms()
	if now - int(_last_react.get(id, 0)) < REACT_GAP_MS:
		return ""  # too fast: silently dropped
	_last_react[id] = now
	for q in players:
		if q.connected:
			_send.call(q.id, {"t": "react", "from": id, "e": emoji})
	return ""


## Text chat in the room. Same rule as voice (who may talk now reaches whoever may hear them);
## the sender also gets their own line back. At night the mafia's lines are marked "team".
func chat(id: String, text: String) -> String:
	var p := find(id)
	if p.is_empty():
		return "not_in_room"
	text = text.strip_edges().replace("\n", " ").left(CHAT_MAX)
	if text == "":
		return ""
	var now := now_ms()
	if now - int(_last_chat.get(id, 0)) < CHAT_GAP_MS:
		return ""  # too fast: silently dropped
	var targets := voice_targets(id)
	if targets.is_empty() and TALK_PHASES.has(phase) and (not p.alive or (phase == "night" and not is_mafia(p.role)) or p.id == silenced):
		return "cant_talk_now"
	_last_chat[id] = now
	var line := {"t": "chat", "from": id, "name": p.name, "text": text, "team": phase == "night", "bubble": str(p.get("bubble", ""))}
	_send.call(id, line)
	for t in targets:
		_send.call(t, line)
	return ""


## A player changed their profile photo: the room shows the new one.
func set_photo(account: String, ver: String) -> void:
	for p in players:
		if p.account == account and p.get("photo", "") != ver:
			p["photo"] = ver
			broadcast()
			return


## The player's own mute switch, shown to the others as a small red badge.
func set_muted(id: String, on: bool) -> void:
	var p := find(id)
	if p.is_empty() or bool(p.get("muted", false)) == on:
		return
	p["muted"] = on
	broadcast()


func _ms(phase_name: String) -> int:
	if mode == "classic" and phase_name == "day":  # fifteen at the table: everybody gets their turn
		return maxi(PACES[pace].day, players.filter(func(p: Dictionary) -> bool: return p.alive).size() * int(PACES[pace].turn))
	return PACES[pace][phase_name]


## Who hears this speaker right now. Lobby / roles / end: everyone. Day and vote: the living speak
## to all. Night: mafia speak only to living mafia. The dead never speak during a game.
func voice_targets(speaker_id: String) -> Array[String]:
	var out: Array[String] = []
	var s := find(speaker_id)
	if s.is_empty():
		return out
	var in_game := TALK_PHASES.has(phase)
	if in_game and not s.alive:
		return out
	if phase == "night" and not is_mafia(s.role):
		return out
	if in_game and speaker_id == silenced:
		return out
	for p in players:
		if p.id == speaker_id or not p.connected:
			continue
		if phase == "night" and not (p.alive and is_mafia(p.role)):
			continue
		out.append(p.id)
	return out


func set_ready(id: String, value: bool) -> void:
	var p := find(id)
	if phase != "lobby" or p.is_empty():
		return
	p.ready = value
	broadcast()


func start(by: String) -> String:
	if phase != "lobby":
		return "room_in_progress"
	if by != host_id or mode != "":
		return "not_host"
	if players.size() < MIN_PLAYERS:
		return "not_enough_players"
	for p in players:
		if p.id != host_id and not p.ready:
			return "not_everyone_ready"
	_begin_game()
	return ""


# --- game actions ---

func act(id: String, target: String) -> String:
	if phase != "night":
		return "wrong_phase"
	var p := find(id)
	if p.is_empty() or not p.alive or not NIGHT_ROLES.has(p.role):
		return "not_allowed"
	if p.role == "sniper" and _bullets.has(id):
		return "not_allowed"
	if target == "" and p.role == "sniper":  # the sniper holds his bullet tonight
		night_actions[id] = ""
		if not _maybe_advance_early():
			broadcast()
		return ""
	var t := find(target)
	if t.is_empty() or not t.alive:
		return "bad_target"
	if (is_mafia(p.role) and is_mafia(t.role)) or (p.role in ["detective", "sniper"] and target == id):
		return "bad_target"
	if p.role == "silencer" and not silencer_kills(p) and (target == _last_silenced or target == id):
		return "bad_target"
	night_actions[id] = target
	if not _maybe_advance_early():
		broadcast()
	return ""


func skip(id: String) -> String:
	if phase != "day":
		return "wrong_phase"
	var p := find(id)
	if p.is_empty() or not p.alive:
		return "not_allowed"
	day_skips[id] = true
	if not _maybe_advance_early():
		broadcast()
	return ""


func current_speaker() -> String:
	return turn_order[turn_idx] if turn_idx >= 0 and turn_idx < turn_order.size() else ""


## Discussion turns. The speaker can "pass"; the host can go "next" / "prev", "select" anyone alive,
## or "vote" to end the discussion.
func turn(by: String, action: String, target: String = "") -> String:
	if phase != "day":
		return "wrong_phase"
	match action:
		"pass":
			if by != current_speaker():
				return "not_allowed"
			_next_turn()
		"next", "prev", "select", "vote":
			if by != host_id:
				return "not_host"
			match action:
				"next":
					_next_turn()
				"prev":
					_set_turn(maxi(0, turn_idx - 1), -1)
				"select":
					var i := turn_order.find(target)
					var t := find(target)
					if i < 0 or t.is_empty() or not t.alive:
						return "bad_target"
					_set_turn(i, 1)
				"vote":
					_enter("vote", _ms("vote"))
		_:
			return "bad_value"
	return ""


func _next_turn() -> void:
	_set_turn(turn_idx + 1, 1)


## Moves the floor to index `i`, stepping in direction `dir` past anyone dead or offline.
## Past the last speaker: open floor if the discussion is unlimited, otherwise on to the vote.
func _set_turn(i: int, dir: int) -> void:
	while i >= 0 and i < turn_order.size():
		var p := find(turn_order[i])
		if not p.is_empty() and p.alive and p.connected:
			break
		i += dir
	if i < 0 or i >= turn_order.size():
		if not open_talk and dir > 0:
			_enter("vote", _ms("vote"))
			return
		i = -1 if dir > 0 else turn_idx
	turn_idx = i
	turn_deadline = now_ms() + _ms("turn") if turn_idx >= 0 and not open_talk else 0
	broadcast()


## target "" means "skip the vote".
func vote(id: String, target: String) -> String:
	if phase != "vote":
		return "wrong_phase"
	var p := find(id)
	if p.is_empty() or not p.alive:
		return "not_allowed"
	if target != "":
		var t := find(target)
		if t.is_empty() or not t.alive or target == id:
			return "bad_target"
	votes[id] = target
	if not _maybe_advance_early():
		broadcast()
	return ""


func tick(now: int) -> void:
	for p in players.duplicate():
		if p.drop_at > 0 and now >= p.drop_at:
			remove_player(p.id)
	_bots_tick(now)
	if phase == "lobby":
		if auto_start_at > 0 and now >= auto_start_at:
			auto_start_at = 0
			if players.size() >= _least():
				_begin_game()
			else:
				broadcast()
		return
	if deadline > 0 and now >= deadline:
		_advance()
	elif phase == "day" and turn_deadline > 0 and now >= turn_deadline:
		_next_turn()


# --- game flow ---

func _begin_game() -> void:
	auto_start_at = 0
	round_no = 0
	winner = ""
	last_night = {}
	last_vote = {}
	checks = {}
	_kills = {}
	_voted_against = {}
	_healed = {}
	_bullets = {}
	silenced = ""
	_last_silenced = ""
	game_id = "%s-%d" % [code, now_ms()]
	var roles := _role_list(players.size())
	roles.shuffle()
	for i in players.size():
		players[i].role = roles[i]
		players[i].alive = true
	_enter("roles", ROLES_MS)


func _role_list(n: int) -> Array[String]:
	var mafia := _mafia_for(n)
	var roles: Array[String] = []
	for i in mafia:
		roles.append("mafia")
	for c: String in cards_for(n):
		if c == "silencer":
			roles[mafia - 1] = c  # takes a mafia seat: the balance stays the same
		else:
			roles.append(c)
	while roles.size() < n:
		roles.append("citizen")
	return roles


func _enter(new_phase: String, ms: int) -> void:
	phase = new_phase
	deadline = now_ms() + ms if ms > 0 else 0
	turn_deadline = 0
	match phase:
		"night":
			round_no += 1
			night_actions.clear()
			silenced = ""
		"day":
			day_skips.clear()
			if open_talk:
				deadline = 0
			# living players speak in seat order, starting one seat later each round
			var living: Array[String] = []
			for p in players:
				if p.alive:
					living.append(p.id)
			turn_order.clear()
			for k in living.size():
				turn_order.append(living[(k + round_no - 1) % living.size()])
			turn_idx = -1
			_set_turn(0, 1)
			return  # _set_turn broadcasts
		"vote":
			votes.clear()
			turn_idx = -1
	broadcast()


func _advance() -> void:
	match phase:
		"roles":
			_enter("night", _ms("night"))
		"night":
			_resolve_night()
		"day":
			_enter("vote", _ms("vote"))
		"vote":
			_resolve_vote()
		"result":
			_enter("night", _ms("night"))
		"ended":
			_back_to_lobby()


## Ends the current phase early once every living player who can act has acted.
func _maybe_advance_early() -> bool:
	for p in players:
		if not p.alive:
			continue
		match phase:
			"night":
				if acts_tonight(p) and not night_actions.has(p.id):
					return false
			"day":
				if not day_skips.has(p.id):
					return false
			"vote":
				if not votes.has(p.id):
					return false
			_:
				return false
	_advance()
	return true


func _resolve_night() -> void:
	var mafia_votes := {}
	var heal := ""
	var shots := {}  # sniper id -> target
	var hush := ""
	for actor_id: String in night_actions:
		var actor := find(actor_id)
		if actor.is_empty() or not actor.alive:
			continue
		var target: String = night_actions[actor_id]
		match actor.role:
			"mafia":
				mafia_votes[target] = int(mafia_votes.get(target, 0)) + 1
			"silencer":
				if silencer_kills(actor):
					mafia_votes[target] = int(mafia_votes.get(target, 0)) + 1
				else:
					hush = target
			"doctor":
				heal = target
			"detective":
				if not checks.has(actor_id):
					checks[actor_id] = []
				checks[actor_id].append({"target": target, "round": round_no, "mafia": is_mafia(find(target).role)})
			"sniper":
				if target != "":
					shots[actor_id] = target
					_bullets[actor_id] = true

	# Split mafia votes: pick one of the most-voted targets at random.
	var victim := ""
	var top: Array = _most_voted(mafia_votes)
	if not top.is_empty():
		victim = top.pick_random()
	last_night = {"round": round_no, "killed": "", "saved": false, "shot": "", "sniperOut": "", "silenced": ""}
	if heal != "" and (victim != "" or not shots.is_empty()):
		_healed[heal] = true
	if victim != "":
		if victim == heal:
			last_night.saved = true
		else:
			find(victim).alive = false
			last_night.killed = victim
			for actor_id: String in night_actions:  # the mafia who chose this victim get the kill
				if night_actions[actor_id] == victim and is_mafia(find(actor_id).get("role", "")):
					_kills[actor_id] = int(_kills.get(actor_id, 0)) + 1
	for sniper_id: String in shots:
		var target: String = shots[sniper_id]
		var hit := find(target)
		if hit.is_empty():
			continue
		if target == heal:
			last_night.saved = true
		elif hit.alive:
			hit.alive = false
			last_night.shot = target
			if is_mafia(hit.role):
				_kills[sniper_id] = int(_kills.get(sniper_id, 0)) + 1
		if not is_mafia(hit.role):  # an innocent shot: the sniper pays for it
			find(sniper_id).alive = false
			last_night.sniperOut = sniper_id
	silenced = ""
	if hush != "" and find(hush).get("alive", false):
		silenced = hush
		last_night.silenced = hush
	_last_silenced = hush
	if not _check_win():
		_enter("day", _ms("day"))


## Does this player have a night move tonight (the sniper only while he has his bullet).
func acts_tonight(p: Dictionary) -> bool:
	if not NIGHT_ROLES.has(p.role):
		return false
	return not (p.role == "sniper" and _bullets.has(p.id))


## The silencer kills instead of silencing once no other mafia is left alive.
func silencer_kills(p: Dictionary) -> bool:
	return p.role == "silencer" and not players.any(func(q: Dictionary) -> bool: return q.alive and q.role == "mafia")


func _resolve_vote() -> void:
	var tally := {}
	for voter: String in votes:
		var target: String = votes[voter]
		var weight := 2 if find(voter).get("role", "") == "mayor" else 1
		tally[target] = int(tally.get(target, 0)) + weight
		if target != "":
			_voted_against[target] = int(_voted_against.get(target, 0)) + weight
	# Nobody leaves on a tie, or when "skip" wins.
	var out := ""
	var top: Array = _most_voted(tally)
	if top.size() == 1 and top[0] != "":
		out = top[0]
		find(out).alive = false
	tally.erase("")
	last_vote = {"round": round_no, "out": out, "votes": votes.duplicate(), "tally": tally,
		"abstained": votes.values().count("")}
	if not _check_win():
		_enter("result", RESULT_MS)


func _most_voted(tally: Dictionary) -> Array:
	var best := 0
	var top := []
	for key in tally:
		var n: int = tally[key]
		if n > best:
			best = n
			top = [key]
		elif n == best:
			top.append(key)
	return top


func _check_win() -> bool:
	var mafia := 0
	var town := 0
	for p in players:
		if p.alive:
			if is_mafia(p.role):
				mafia += 1
			else:
				town += 1
	if mafia == 0:
		winner = "town"
	elif mafia >= town:
		winner = "mafia"
	else:
		return false
	if on_game_over.is_valid():
		on_game_over.call(game_results())
	_enter("ended", ENDED_MS)
	return true


## One entry per player still in the room at the end (players who left are not counted).
func game_results() -> Array:
	var out := []
	var alive_mafia := players.filter(func(p: Dictionary) -> bool: return p.alive and is_mafia(p.role)).size()
	var total_mafia := players.filter(func(p: Dictionary) -> bool: return is_mafia(p.role)).size()
	var accounts := []  # signed-in players of this game, sorted: the "group" for anti-farming
	for p in players:
		if str(p.get("account", "")) != "" and not accounts.has(p.account):
			accounts.append(p.account)
	accounts.sort()
	for p in players:
		if p.gone or str(p.get("account", "")) == "":
			continue
		var team := "mafia" if is_mafia(p.role) else "town"
		var team_alive := players.all(func(q: Dictionary) -> bool:
			return q.alive or is_mafia(q.role) != (team == "mafia"))
		var correct := 0
		var found := {}
		for c: Dictionary in checks.get(p.id, []):
			if bool(c.get("mafia", false)):
				correct += 1
				found[c.target] = true
		var team_left := players.filter(func(q: Dictionary) -> bool:
			return q.alive and not q.gone and is_mafia(q.role) == (team == "mafia")).size()
		out.append({"account": p.account, "role": p.role, "won": winner == team, "survived": p.alive,
			"team_all_alive": team_alive, "kills": int(_kills.get(p.id, 0)),
			"voted_against": int(_voted_against.get(p.id, 0)), "correct_checks": correct,
			"all_mafia_found": total_mafia > 0 and found.size() >= total_mafia,
			"last_mafia": is_mafia(p.role) and p.alive and alive_mafia == 1,
			"last_standing": winner == team and p.alive and team_left == 1,
			"healed": bool(_healed.get(p.id, false)), "big_game": players.size() >= 8,
			"players": maxi(accounts.size(), players.filter(func(q: Dictionary) -> bool: return not q.gone).size()),
			"rounds": round_no, "group": accounts})
	return out


## Sends one message to everyone in the room (gifts, a Pro player coming in).
func announce(m: Dictionary) -> void:
	for p in players + waiting:
		if bool(p.get("connected", true)) and not bool(p.get("bot", false)):
			_send.call(p.id, m)


## The seat (or waiting place) of an account, {} if not here.
func player_by_account(account: String) -> Dictionary:
	for p in players + waiting:
		if str(p.get("account", "")) == account and not bool(p.get("bot", false)):
			return p
	return {}


## A player's level / frame / title changed (after a game or when they equip): seats update.
func set_progress(account: String, level: int, frame: String, title: String, pro: bool = false, worn: Dictionary = {}) -> void:
	var changed := false
	for p in players + waiting:
		if str(p.get("account", "")) == account:
			p["ring"] = str(worn.get("ring", ""))
			p["bubble"] = str(worn.get("bubble", ""))
			p["line"] = str(worn.get("line", ""))
			p["king"] = Progression.worn_set(worn)
			p.level = level
			p.frame = frame
			p.title = title
			p.pro = pro
			changed = true
	if changed:
		broadcast()


func _back_to_lobby() -> void:
	for i in range(players.size() - 1, -1, -1):
		if players[i].gone:
			players.remove_at(i)
	for p in players:
		p.ready = false
		p.alive = true
		p.role = ""
	for w in waiting:  # the players who waited take their seats now
		if players.size() < max_players:
			players.append(w)
	waiting.clear()
	phase = "lobby"
	_made_at = now_ms()
	deadline = 0
	winner = ""
	_trim_bots()
	_update_auto_start()
	broadcast()


func _update_auto_start() -> void:
	if auto_start and phase == "lobby" and players.size() >= _least():
		var full := mode != "" and players.size() >= max_players
		var wait := AUTO_START_MS if mode == "" else int((MODE_START_MS if full else RANKED_START_MS) * mode_wait)
		if auto_start_at == 0:
			auto_start_at = now_ms() + wait
		elif full:  # the last seat was taken: no reason to wait longer
			auto_start_at = mini(auto_start_at, now_ms() + wait)
	else:
		auto_start_at = 0


## Players needed for a start without the host.
func _least() -> int:
	return MIN_PLAYERS if mode == "" else int(MODES[mode].least)


func _pick_host() -> void:
	host_id = ""
	for p in players:
		if p.connected and not p.get("bot", false):
			host_id = p.id
			return


func _index(id: String) -> int:
	for i in players.size():
		if players[i].id == id:
			return i
	return -1


# --- what each player sees ---

func broadcast() -> void:
	for p in players:
		if p.connected:
			_send.call(p.id, view_for(p))
	for w in waiting:
		_send.call(w.id, view_for(w))


func view_for(me: Dictionary) -> Dictionary:
	var list := []
	for p in players:
		var visible: bool = phase == "ended" or p.id == me.id or not p.alive \
				or (is_mafia(me.role) and is_mafia(p.role))
		list.append({
			"id": p.id,
			"name": p.name,
			"gender": p.gender,
			"country": p.country,
			"avatar": p.get("avatar", 0),  # chosen portrait 1..15, 0 = none
			"photo": p.get("photo", ""),  # version of the uploaded profile photo, "" = none
			"account": p.account,  # public account id, so players can add each other as friends
			"ready": p.ready,
			"host": p.id == host_id,
			"connected": p.connected,
			"muted": bool(p.get("muted", false)),
			"level": int(p.get("level", 0)),
			"frame": str(p.get("frame", "")),
			"title": str(p.get("title", "")),
			"pro": bool(p.get("pro", false)),  # Pro players: badge and gold name
			"ring": str(p.get("ring", "")),  # shop: talking ring colour
			"bubble": str(p.get("bubble", "")),  # shop: chat line style
			"line": str(p.get("line", "")),  # shop: shape of the voting line
			"king": str(p.get("king", "")),  # shop: the whole set this player wears ("king of the table")
			"rp": int(p.get("rp", 1000)) if mode == "ranked" else 0,  # ranked: the rank under the name
			"alive": p.alive,
			"silenced": p.id == silenced,
			"role": p.role if visible and p.role != "" else null,
		})

	var you := {
		"id": me.id,
		"role": me.role if me.role != "" else null,
		"alive": me.alive,
		"target": night_actions.get(me.id, null),
		"vote": votes.get(me.id, null),
		"skipped": day_skips.has(me.id),
		"checks": checks.get(me.id, []),
	}
	if me.role == "sniper":
		you["bullet"] = not _bullets.has(me.id)
	if me.role == "silencer":
		you["silencerKills"] = silencer_kills(me)
		you["lastSilenced"] = _last_silenced
	if is_mafia(me.role) and phase == "night":
		var team := {}
		for actor_id: String in night_actions:
			var actor := find(actor_id)
			if actor.role == "mafia" or silencer_kills(actor):
				team[actor_id] = night_actions[actor_id]
		you["mafiaTargets"] = team

	var d := {
		"t": "room",
		"code": code,
		"name": name,
		"isPublic": is_public,
		"pace": pace,
		"mode": mode,
		"least": _least(),
		"mafia": mafia_count,
		"mafiaMax": max_mafia(players.size()),
		"openTalk": open_talk,
		"extraRoles": extra_roles,
		"cards": cards_for(max_players),
		"cardsAuto": cards_auto,
		"cardsMax": max_cards(max_players),
		"silenced": silenced,
		"max": max_players,
		"phase": phase,
		"round": round_no,
		"now": now_ms(),
		"deadline": deadline,
		"autoStartAt": auto_start_at,
		"players": list,
		"you": you,
		"lastNight": last_night,
		"lastVote": last_vote,
		"winner": winner,
	}
	if is_waiting(str(me.id)):
		# lobby view with the game hidden: who is in the room, and "you join next round"
		d["phase"] = "lobby"
		d["waiting"] = true
		d["lastNight"] = {}
		d["lastVote"] = {}
		for p: Dictionary in list:
			p["role"] = null
			p["alive"] = true
		return d
	if phase == "day":
		d["skips"] = day_skips.keys()
		d["turn"] = {"speaker": current_speaker(), "idx": turn_idx, "total": turn_order.size(),
			"deadline": turn_deadline, "order": turn_order}
	if phase == "vote":
		# votes stay secret until the result: only progress is shared
		var alive := 0
		for p in players:
			if p.alive:
				alive += 1
		d["voted"] = votes.size()
		d["voters"] = alive
	return d


# --- bots (quick play) ---
# Bots are seats without a connection: the room plays their turns. They join a quick-play room that
# waited BOT_WAIT_MS without enough people, fill it up to BOT_TARGET, and give their seat to every
# real player who comes (in the lobby, or at the next round). Silent: they act, pass and vote.

func _bot_ids() -> Array[String]:
	var out: Array[String] = []
	for p in players:
		if p.get("bot", false):
			out.append(p.id)
	return out


func _humans() -> int:
	return players.filter(func(p: Dictionary) -> bool: return not p.get("bot", false) and p.connected and not p.gone).size() + waiting.size()


func _add_bot() -> void:
	var arabic := lang == "" or lang == "ar"
	var names: Array = BOT_NAMES_AR if arabic else BOT_NAMES_INTL
	var taken := players.map(func(p: Dictionary) -> String: return str(p.name))
	var free := names.filter(func(n: Array) -> bool: return not taken.has(n[0]))
	var pick: Array = (free if not free.is_empty() else names).pick_random()
	var gender: String = pick[1]
	var portraits := range(1, 16).filter(func(i: int) -> bool: return (i % 2 == 1) == (gender == "m"))
	var level := randi_range(2, 30)
	var frames := ["", "bronze", "silver", "gold", "lightning", "violet_night"].filter(func(f: String) -> bool:
		return f == "" or level >= {"bronze": 2, "silver": 5, "gold": 10, "lightning": 8, "violet_night": 12}[f])
	var countries: Array = BOT_COUNTRIES_AR if arabic else BOT_COUNTRIES_INTL
	_bot_seq += 1
	var id := "bot-%d-%d" % [_bot_seq, randi() % 100000]
	if add_player(id, pick[0], gender, countries.pick_random(), "", portraits.pick_random(), "",
			{"level": level, "frame": frames.pick_random(), "title": "", "bot": true}) != "":
		push_warning("bot could not join room %s" % code)


func _remove_bot(id: String) -> void:
	var i := _index(id)
	if i >= 0 and phase == "lobby":
		players.remove_at(i)


## Bots step aside for real players: never more seats than BOT_TARGET while bots sit in them.
func _trim_bots() -> void:
	if phase != "lobby":
		return
	var ids := _bot_ids()
	while not ids.is_empty() and (players.size() > _bot_target() or _humans() == 0):
		_remove_bot(ids.pop_back())


func _bots_tick(now: int) -> void:
	if phase == "lobby":
		if not bot_fill or _humans() == 0 or players.size() >= _bot_target():
			_bot_add_at = 0
			return
		if now - _human_join_at < (bot_wait_ms / 2 if mode == "fast" else bot_wait_ms):
			return
		if _bot_add_at == 0:
			_bot_add_at = now + (randi_range(300, 900) if mode == "classic" else randi_range(500, 2500))  # fourteen seats to fill
		elif now >= _bot_add_at:
			_bot_add_at = 0
			_add_bot()
		return
	if _bot_ids().is_empty():
		return
	if phase == "day":
		var sp := find(current_speaker())
		if not sp.is_empty() and sp.get("bot", false):
			if int(sp.get("bot_turn_at", 0)) == 0 or int(sp.get("bot_turn_for", -1)) != turn_idx:
				sp.bot_turn_at = now + randi_range(3000, 7000)
				sp.bot_turn_for = turn_idx
			elif now >= int(sp.bot_turn_at):
				sp.bot_turn_at = 0
				turn(sp.id, "pass")
				return
	for p in players.duplicate():
		if not p.get("bot", false) or not p.alive or p.gone:
			continue
		var key := "%s/%d" % [phase, round_no]
		if str(p.get("bot_key", "")) != key:  # new phase: pick when this bot acts
			p.bot_key = key
			p.bot_at = now + _bot_delay()
			continue
		if int(p.get("bot_at", 0)) == 0 or now < int(p.bot_at):
			continue
		p.bot_at = 0
		var before := phase
		_bot_act(p)
		if phase != before:
			return  # the phase moved on: the rest act in the next one


func _bot_delay() -> int:
	match phase:
		"night":
			return randi_range(4000, 14000)
		"day":
			return randi_range(15000, 35000)  # "skip the discussion" after people had time to talk
		"vote":
			return randi_range(5000, 16000)
	return 0


func _bot_act(b: Dictionary) -> void:
	var others := players.filter(func(q: Dictionary) -> bool: return q.alive and not q.gone and q.id != b.id)
	if others.is_empty():
		return
	match phase:
		"night":
			match b.role:
				"mafia", "silencer":
					var town := others.filter(func(q: Dictionary) -> bool: return not is_mafia(q.role))
					if b.role == "silencer" and not silencer_kills(b):
						town = town.filter(func(q: Dictionary) -> bool: return q.id != _last_silenced)
					if town.is_empty():
						return
					var target: String = town.pick_random().id
					if b.role == "silencer" and not silencer_kills(b):
						act(b.id, target)
						return
					for q in players:  # follow the other mafia's pick most of the time
						if is_mafia(q.role) and q.id != b.id and night_actions.has(q.id) and randf() < 0.8:
							target = night_actions[q.id]
							break
					act(b.id, target)
				"doctor":
					act(b.id, b.id if randf() < 0.3 else others.pick_random().id)
				"sniper":  # rarely shoots, and not on the first night
					act(b.id, others.pick_random().id if round_no > 1 and randf() < 0.25 else "")
				"detective":
					var seen := (checks.get(b.id, []) as Array).map(func(c: Dictionary) -> String: return str(c.target))
					var fresh := others.filter(func(q: Dictionary) -> bool: return not seen.has(q.id))
					act(b.id, (fresh if not fresh.is_empty() else others).pick_random().id)
		"day":
			skip(b.id)
		"vote":
			vote(b.id, _bot_vote(b, others))


func _bot_vote(b: Dictionary, others: Array) -> String:
	if b.role == "detective":  # a mafia it found and still alive
		for c: Dictionary in checks.get(b.id, []):
			var t := find(str(c.target))
			if bool(c.get("mafia", false)) and not t.is_empty() and t.alive:
				return t.id
	var pool := others if not is_mafia(b.role) else others.filter(func(q: Dictionary) -> bool: return not is_mafia(q.role))
	if pool.is_empty():
		return ""
	var tally := {}
	for v: String in votes.values():
		if v != "" and v != b.id and pool.any(func(q: Dictionary) -> bool: return q.id == v):
			tally[v] = int(tally.get(v, 0)) + 1
	if not tally.is_empty() and randf() < (0.65 if is_mafia(b.role) else 0.55):
		var best := ""
		for k: String in tally:
			if best == "" or tally[k] > tally[best]:
				best = k
		return best
	if not is_mafia(b.role) and randf() < 0.15:
		return ""  # skip
	return pool.pick_random().id
