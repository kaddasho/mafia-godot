extends SceneTree
## Flood protection: A and B sit in a private room.
## 1. A talks normally (17 voice packets a second for 2 s): B hears every packet.
## 2. A floods 1500 voice packets at once: B hears only a small burst, not the flood.
## 3. A floods text messages: A's connection is closed; B is still connected and a new player C can
##    still connect and get a welcome.
## Run against a running server:
##   Godot_v4.7.2-stable_win64_console.exe --headless --path server --script res://tests/test_flood.gd -- --port=8091

var url := "ws://127.0.0.1:8080"
var a := WebSocketPeer.new()
var b := WebSocketPeer.new()
var got := {"a": [], "b": []}
var voice_b := 0
var failed := false


func _init() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--port="):
			url = "ws://127.0.0.1:%s" % arg.get_slice("=", 1)
	_run()


func _run() -> void:
	a.connect_to_url(url)
	b.connect_to_url(url)
	await _wait(func() -> bool: return _has("a", "welcome") and _has("b", "welcome"))
	_send(a, {"t": "create", "isPublic": false, "name": "Ann", "gender": "f", "country": "de"})
	await _wait(func() -> bool: return _has("a", "room"))
	var code := str(_last("a", "room").get("code", ""))
	_send(b, {"t": "join", "code": code, "name": "Bob", "gender": "m", "country": "sy"})
	await _wait(func() -> bool: return _players("a") == 2)

	# 1. normal talking
	voice_b = 0
	for i in 34:
		a.send(PackedByteArray([i % 256, 1, 2, 3]), WebSocketPeer.WRITE_MODE_BINARY)
		await _pump_for(60)
	await _pump_for(500)
	_expect(voice_b == 34, "normal talking reaches the other player in full (%d of 34)" % voice_b)

	# 2. voice flood
	await _pump_for(2000)  # let the bucket refill
	voice_b = 0
	for i in 1500:
		a.send(PackedByteArray([7, 7, 7, 7]), WebSocketPeer.WRITE_MODE_BINARY)
	await _pump_for(1500)
	_expect(voice_b < 120, "a voice flood is cut (%d of 1500 got through)" % voice_b)

	# 3. text flood: the flooder is disconnected, everyone else carries on
	for i in 2000:
		if a.get_ready_state() != WebSocketPeer.STATE_OPEN:
			break
		a.send_text(JSON.stringify({"t": "react", "e": 1}))
		if i % 50 == 0:
			await _pump_for(5)
	await _pump_for(1500)
	_expect(a.get_ready_state() != WebSocketPeer.STATE_OPEN, "a player flooding messages is disconnected")
	_expect(b.get_ready_state() == WebSocketPeer.STATE_OPEN, "the other player stays connected")
	var c := WebSocketPeer.new()
	c.connect_to_url(url)
	var welcomed := false
	for k in 100:
		c.poll()
		while c.get_available_packet_count() > 0:
			var d: Variant = JSON.parse_string(c.get_packet().get_string_from_utf8())
			if d is Dictionary and d.get("t") == "welcome":
				welcomed = true
		if welcomed:
			break
		await process_frame
		await create_timer(0.02).timeout
	_expect(welcomed, "a new player can still connect")

	print("ALL CHECKS PASSED" if not failed else "SOME CHECKS FAILED")
	quit(1 if failed else 0)


func _pump_for(ms: int) -> void:
	var end := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < end:
		_pump()
		await process_frame


func _pump() -> void:
	for pair: Array in [["a", a], ["b", b]]:
		var ws: WebSocketPeer = pair[1]
		ws.poll()
		while ws.get_available_packet_count() > 0:
			var pkt := ws.get_packet()
			if ws.was_string_packet():
				var d: Variant = JSON.parse_string(pkt.get_string_from_utf8())
				if d is Dictionary:
					got[pair[0]].append(d)
			elif pair[0] == "b":
				voice_b += 1


func _wait(cond: Callable) -> void:
	for i in 300:
		_pump()
		if cond.call():
			return
		await process_frame
		await create_timer(0.02).timeout
	print("FAIL: timed out")
	failed = true


func _send(ws: WebSocketPeer, m: Dictionary) -> void:
	ws.send_text(JSON.stringify(m))


func _has(who: String, t: String) -> bool:
	return got[who].any(func(d: Dictionary) -> bool: return d.get("t") == t)


func _last(who: String, t: String) -> Dictionary:
	for i in range(got[who].size() - 1, -1, -1):
		if got[who][i].get("t") == t:
			return got[who][i]
	return {}


func _players(who: String) -> int:
	return (_last(who, "room").get("players", []) as Array).size()


func _expect(cond: bool, what: String) -> void:
	print(("ok: " if cond else "FAIL: ") + what)
	if not cond:
		failed = true
