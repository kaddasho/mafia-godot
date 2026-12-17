extends RefCounted
## Player progression rules, decided on the server only (the app just shows them): XP and levels,
## competitive rank points (RP) with monthly seasons, achievements (normal, legendary, secret),
## unlockable frames and titles with rarities. A player's progress is one JSON value in the
## players table ("progress"):
##   {xp, rp, season, best_rank, hist: {season: rp}, rg: [recent groups], s: {stat: n},
##    a: [achievement ids], f: equipped frame, t: equipped title, g: last game id}
## The same ids are described for display in the app's progression.gd.

const XP_MATCH := 20
const XP_WIN := 30
const XP_SURVIVE := 10
const XP_FRIENDS := 5

## Ranked games: at least this many signed-in players and this many rounds, so two friends alone
## (or a game abandoned at once) cannot farm points.
const RANKED_MIN_PLAYERS := 5
const RANKED_MIN_ROUNDS := 2
const SAME_GROUP_WINDOW := 2 * 3600  # seconds: the same group again soon earns less (half, then nothing)

## Competitive rating (RP): Elo. Everyone starts at 1000; a game moves your RP by
## K * (result - expected), where "expected" comes from your team's average RP against the other
## team's. Beating stronger teams earns more, losing to weaker ones costs more. XP is separate.
const START_RP := 1000
const RATING_VERSION := 2  # progress saved before Elo (0-based points) is moved onto the 1000 scale once
const SEASON_MIN_GAMES := 10  # ranked games in a season before its final rank counts for season rewards

## id, minimum RP. Index 8 and up are the legendary ranks. New players start in Bronze (1000).
const RANKS := [
	["rookie", 0], ["bronze", 1000], ["silver", 1100], ["gold", 1200], ["platinum", 1300], ["diamond", 1400],
	["master", 1500], ["grandmaster", 1600],
	["crime_lord", 1700], ["underworld_legend", 1800], ["godfather", 1900], ["immortal_legend", 2000],
]
const LEGENDARY_RANK := 8

## id -> [stat, target, bonus xp, rarity, secret]
const ACHIEVEMENTS := {
	"first_win": ["wins", 1, 30, "common", false],
	"wins_10": ["wins", 10, 60, "uncommon", false],
	"wins_50": ["wins", 50, 150, "rare", false],
	"wins_100": ["wins", 100, 300, "legendary", false],
	"perfect_win": ["perfect", 1, 80, "rare", false],
	"mafia_kill": ["mafia_kills", 1, 30, "common", false],
	"last_mafia": ["last_mafia", 1, 100, "rare", false],
	"master_deceiver": ["deceiver", 1, 120, "epic", false],
	"first_check": ["correct_checks", 1, 30, "common", false],
	"find_mafia": ["detective_wins", 1, 60, "uncommon", false],
	"master_detective": ["correct_checks", 10, 150, "epic", false],
	"play_10": ["matches", 10, 40, "common", false],
	"play_100": ["matches", 100, 200, "rare", false],
	"invite_friends": ["invites", 5, 40, "uncommon", false],
	"friend_games": ["friend_games", 1, 30, "common", false],
	# legendary
	"perfect_crime": ["mafia_wins", 20, 250, "legendary", false],
	"master_manipulator": ["deceiver", 10, 300, "legendary", false],
	"untouchable": ["last_mafia", 10, 300, "legendary", false],
	"king_of_deception": ["mafia_wins", 50, 400, "legendary", false],
	"sherlocks_legacy": ["correct_checks", 50, 300, "legendary", false],
	"master_investigator": ["det_role_wins", 20, 300, "legendary", false],
	"no_escape": ["all_mafia_found", 10, 300, "legendary", false],
	"truth_seeker": ["correct_checks", 100, 400, "legendary", false],
	"last_survivor": ["last_standing", 10, 300, "legendary", false],
	"unbreakable": ["best_streak", 5, 250, "legendary", false],
	# secret: the app shows "???" until earned
	"hidden_identity": ["mafia_healed_win", 1, 150, "epic", true],
	"the_shadow": ["shadow_win", 1, 150, "epic", true],
	"final_verdict": ["all_roles", 1, 200, "legendary", true],
}

## Unlock rules: ["level", n], ["ach", id], ["rank", index reached at least once], ["all", "secret"]
## or ["all", rarity] (every achievement of that kind). id -> [rule, rarity]
const FRAMES := {
	# in order from plain to the most luxurious: common -> mythic (the frames tab shows them in this order)
	# common: the first levels
	"bronze": [["level", 5], "common"],
	"silver": [["level", 10], "common"],
	# uncommon
	"gold": [["level", 15], "uncommon"],
	"lightning": [["level", 20], "uncommon"],
	# rare
	"mafia_1": [["won", "mafia", 10], "rare"],
	"detective_1": [["won", "detective", 10], "rare"],
	"doctor_1": [["won", "doctor", 10], "rare"],
	"citizen_1": [["won", "citizen", 10], "rare"],
	"knight_shield": [["level", 25], "rare"],
	"violet_night": [["level", 30], "rare"],
	"royal_ice": [["level", 35], "rare"],
	"season_laurel": [["season", 3], "rare"],
	# epic
	"mafia_2": [["won", "mafia", 40], "epic"],
	"detective_2": [["won", "detective", 40], "epic"],
	"doctor_2": [["won", "doctor", 40], "epic"],
	"citizen_2": [["won", "citizen", 40], "epic"],
	"mafia_boss": [["ach", "master_deceiver"], "epic"],
	"eye_of_truth": [["level", 40], "epic"],
	"rose_gold": [["level", 45], "epic"],
	"pink_diamond": [["level", 50], "epic"],
	"sapphire_angel": [["level", 55], "epic"],
	"elite": [["rank", 4], "epic"],
	"ice_king": [["rank", 6], "epic"],
	"season_star": [["season", 5], "epic"],
	# legendary
	"immortal": [["ach", "wins_100"], "legendary"],
	"casino_don": [["ach", "play_100"], "legendary"],
	"emerald_serpents": [["ach", "wins_50"], "legendary"],
	"golden_don": [["level", 60], "legendary"],
	"golden_empire": [["rank", 5], "legendary"],
	"black_emerald": [["level", 65], "legendary"],
	"bloodline": [["ach", "untouchable"], "legendary"],
	"black_rose": [["level", 70], "legendary"],
	"crimson_godfather": [["ach", "king_of_deception"], "legendary"],
	"dark_knight": [["level", 75], "legendary"],
	"crimson_devil": [["rank", 7], "legendary"],
	"mafia_3": [["won", "mafia", 120], "legendary"],
	"detective_3": [["won", "detective", 120], "legendary"],
	"doctor_3": [["won", "doctor", 120], "legendary"],
	"citizen_3": [["won", "citizen", 120], "legendary"],
	"royal_crown": [["rank", 8], "legendary"],
	"season_crown": [["season", 7], "legendary"],
	"underworld_crown": [["rank", 9], "legendary"],
	"last_don": [["rank", 10], "legendary"],
	# mythic: the hardest
	"hellfire": [["level", 85], "mythic"],
	"violet_galaxy": [["level", 95], "mythic"],
	"eternal_legend": [["level", 110], "mythic"],
	"fire_throne": [["season", 9], "mythic"],
	"eternal_godfather": [["rank", 11], "mythic"],
	"rainbow_legend": [["level", 125], "mythic"],
	"phantom_legend": [["all", "secret"], "mythic"],
	"emperor_of_crime": [["all", "legendary"], "mythic"],
	# Pro (one-time purchase): only looks, no advantage in the game
	"pro_gold": [["pro"], "legendary"],
	"pro_diamond": [["pro"], "legendary"],
	"pro_noir": [["pro"], "mythic"],
	"pro_royal": [["pro"], "mythic"],
}

## Daily reward: day 1..7 of a streak (then it starts again at day 1); Pro gets twice as much.
const DAILY_XP := [20, 30, 40, 50, 60, 80, 150]

## Daily missions: id -> [counter, target, XP]. Three a day, the same for everyone (picked from the date).
const MISSIONS := {
	"play3": ["matches", 3, 40],
	"play5": ["matches", 5, 70],
	"win1": ["wins", 1, 50],
	"win2": ["wins", 2, 80],
	"survive2": ["survived", 2, 40],
	"mafia_win": ["mafia_wins", 1, 60],
	"town_win": ["town_wins", 1, 50],
	"check1": ["correct_checks", 1, 50],
}
const MISSIONS_PER_DAY := 3

## Chat gifts: id -> [coins it costs, XP the friend gets]. One free gift a day (FREE_GIFT).
const GIFTS := {
	"rose": [10, 20],
	"cigar": [30, 60],
	"champagne": [60, 130],
	"diamond": [100, 250],
	"fedora": [200, 500],
	"crown": [300, 800],
}
const FREE_GIFT := "rose"

## Coin packs (Google Play consumables): product id -> coins.

## The shop: things bought with coins, worn by the player. id: [kind, coins, rarity].
## Kinds: "ring" (a coloured ring round your portrait while you talk; everyone sees it), "table" (the cloth
## of your own game table), "bubble" (how your chat lines look to everyone), "line" (the shape of your voting
## line; everyone sees it), "clock" (the watch on your own table), "entry" (how the player comes into a
## room; everyone sees it). One item each week is cheaper.
const SHOP := {
	"ring_brass": ["ring", 80, "common"], "ring_ruby": ["ring", 210, "rare"],
	"ring_smoke": ["ring", 350, "epic"], "ring_gold": ["ring", 630, "legendary"],
	"table_green": ["table", 110, "common"], "table_navy": ["table", 210, "rare"],
	"table_black": ["table", 350, "epic"],
	"bubble_telegram": ["bubble", 70, "common"], "bubble_card": ["bubble", 180, "rare"],
	"bubble_gold": ["bubble", 320, "epic"],
	"ring_bars": ["ring", 240, "rare"], "ring_stars": ["ring", 320, "rare"],
	"ring_flame": ["ring", 490, "epic"], "ring_bolt": ["ring", 700, "legendary"],
	"line_thread": ["line", 110, "common"], "line_smoke": ["line", 210, "rare"],
	"line_bullets": ["line", 350, "epic"], "line_fire": ["line", 490, "epic"],
	"line_bolt": ["line", 700, "legendary"],
	"table_rain": ["table", 560, "epic"], "table_smoke": ["table", 630, "epic"],
	"table_roulette": ["table", 840, "legendary"], "table_lava": ["table", 980, "legendary"],
	"table_galaxy": ["table", 1120, "legendary"],
	"ring_radar": ["ring", 280, "rare"], "ring_suits": ["ring", 390, "epic"],
	"ring_bullets": ["ring", 450, "epic"], "ring_rose": ["ring", 530, "epic"],
	"ring_poison": ["ring", 560, "epic"], "ring_ice": ["ring", 770, "legendary"],
	"line_chalk": ["line", 140, "common"], "line_steps": ["line", 280, "rare"],
	"line_cards": ["line", 420, "epic"], "line_coins": ["line", 530, "epic"],
	"line_poison": ["line", 560, "epic"], "line_laser": ["line", 770, "legendary"],
	"clock_steel": ["clock", 280, "rare"], "clock_neon": ["clock", 490, "epic"],
	"clock_bomb": ["clock", 630, "epic"], "clock_moon": ["clock", 770, "legendary"],
	"clock_gears": ["clock", 910, "legendary"],
	"clock_casino": ["clock", 560, "epic"], "clock_poison": ["clock", 600, "epic"],
	"clock_storm": ["clock", 810, "legendary"], "clock_fire": ["clock", 840, "legendary"],
	"table_suits": ["table", 490, "rare"], "table_ocean": ["table", 630, "epic"],
	"table_poison": ["table", 700, "epic"], "table_storm": ["table", 840, "legendary"],
	"table_aurora": ["table", 980, "legendary"], "table_clockwork": ["table", 1120, "legendary"],
	## legendary entrances across the whole screen (ProEntry); the first three came free with Pro
	"entry_pro_royal": ["entry", 1050, "legendary"], "entry_pro_car": ["entry", 1120, "legendary"],
	"entry_pro_storm": ["entry", 1190, "legendary"], "entry_raid": ["entry", 1050, "legendary"],
	"entry_vault": ["entry", 1260, "legendary"], "entry_eclipse": ["entry", 1260, "legendary"],
	"entry_phoenix": ["entry", 1400, "legendary"],
	"entry_warmap": ["entry", 1120, "legendary"], "entry_airraid": ["entry", 1260, "legendary"],
	"entry_tank": ["entry", 1400, "legendary"], "entry_fighter": ["entry", 1400, "legendary"],
	"entry_ship": ["entry", 1540, "legendary"], "entry_drop": ["entry", 1680, "legendary"],
	## entrance cards (SetCard), one for every set
	"entry_casino": ["entry", 530, "epic"], "entry_fire": ["entry", 700, "legendary"], "entry_poison": ["entry", 560, "epic"],
	"entry_storm": ["entry", 700, "legendary"], "entry_gang": ["entry", 530, "epic"], "entry_detective": ["entry", 350, "rare"],
	"entry_moon": ["entry", 560, "epic"], "entry_neon": ["entry", 560, "epic"], "entry_rich": ["entry", 840, "legendary"],
	## frames, for who does not want to wait for the level that gives them free; worn with "equip", like any frame
	"frame_lightning": ["frame", 280, "uncommon"], "frame_knight_shield": ["frame", 420, "rare"],
	"frame_violet_night": ["frame", 450, "rare"], "frame_royal_ice": ["frame", 490, "rare"],
	"frame_eye_of_truth": ["frame", 700, "epic"], "frame_rose_gold": ["frame", 700, "epic"],
	"frame_pink_diamond": ["frame", 840, "epic"], "frame_sapphire_angel": ["frame", 910, "epic"],
	"frame_golden_don": ["frame", 1260, "legendary"], "frame_black_emerald": ["frame", 1330, "legendary"],
	"frame_black_rose": ["frame", 1400, "legendary"], "frame_dark_knight": ["frame", 1540, "legendary"],
	"frame_hellfire": ["frame", 2100, "mythic"], "frame_violet_galaxy": ["frame", 2240, "mythic"],
	"frame_eternal_legend": ["frame", 2450, "mythic"], "frame_rainbow_legend": ["frame", 2800, "mythic"],
}
## Only for Pro players: never sold for coins, worn while the account is Pro. id: [kind, 0, rarity].
const PRO_ITEMS := {
	"ring_pro_crown": ["ring", 0, "legendary"], "ring_pro_diamond": ["ring", 0, "legendary"],
	"table_pro_gold": ["table", 0, "legendary"], "table_pro_diamond": ["table", 0, "legendary"],
	"ring_pro_galaxy": ["ring", 0, "legendary"], "ring_pro_wings": ["ring", 0, "legendary"],
	"line_pro_galaxy": ["line", 0, "legendary"], "line_pro_ribbon": ["line", 0, "legendary"],
	"clock_pro_royal": ["clock", 0, "legendary"], "clock_pro_eclipse": ["clock", 0, "legendary"],
	"entry_pro_royal": ["entry", 0, "legendary"], "entry_pro_car": ["entry", 0, "legendary"],
	"entry_pro_storm": ["entry", 0, "legendary"], "entry_pro_plate": ["entry", 0, "legendary"],
	"table_pro_royal": ["table", 0, "legendary"], "table_pro_blackhole": ["table", 0, "legendary"],
	"line_pro_chain": ["line", 0, "legendary"], "line_pro_diamond": ["line", 0, "legendary"],
}
const SHOP_KINDS := ["ring", "line", "table", "clock", "entry", "bubble"]
## The weekly deal only goes round these: app versions from before the voting lines work out the deal's
## price themselves from this same list, so it must not change while they are in use.
const DEAL_ITEMS := ["table_rain", "ring_flame", "clock_casino", "ring_gold", "table_green", "table_navy",
	"table_black", "bubble_telegram", "bubble_card", "bubble_gold"]
const DEAL_OFF := 30  # per cent off the item of the week


## Sets: things of one style, bought together for less (each of them is also sold alone). Who already owns
## some of them pays only for the rest. The Pro sets are put on with one tap.
const SETS := {
	"set_casino": ["ring_suits", "line_cards", "table_roulette", "clock_casino", "entry_casino"],
	"set_fire": ["ring_flame", "line_fire", "table_lava", "clock_fire", "entry_fire"],
	"set_poison": ["ring_poison", "line_poison", "table_poison", "clock_poison", "entry_poison"],
	"set_storm": ["ring_bolt", "line_bolt", "table_storm", "clock_storm", "entry_storm"],
	"set_gang": ["ring_bullets", "line_bullets", "table_smoke", "clock_bomb", "entry_gang"],
	"set_detective": ["ring_radar", "line_steps", "table_rain", "clock_steel", "entry_detective"],
	"set_moon": ["ring_stars", "line_smoke", "table_galaxy", "clock_moon", "entry_moon"],
	"set_neon": ["ring_bars", "line_laser", "table_aurora", "clock_neon", "entry_neon"],
	"set_rich": ["ring_rose", "line_coins", "table_clockwork", "clock_gears", "entry_rich"],
}
const PRO_SETS := {
	"set_pro_royal": ["ring_pro_crown", "line_pro_ribbon", "table_pro_royal", "clock_pro_royal", "entry_pro_royal"],
	"set_pro_diamond": ["ring_pro_diamond", "line_pro_diamond", "table_pro_diamond", "clock_pro_royal", "entry_pro_storm"],
	"set_pro_galaxy": ["ring_pro_galaxy", "line_pro_galaxy", "table_pro_blackhole", "clock_pro_eclipse", "entry_pro_storm"],
	"set_pro_gold": ["ring_pro_wings", "line_pro_chain", "table_pro_gold", "clock_pro_eclipse", "entry_pro_car"],
}
## What stood in a set before (new: old): who wears the old one still has the whole set.
const OLD_PARTS := {"ring_rose": "ring_gold"}
const SET_OFF := 25  # per cent off when at least two things are missing


static func set_missing(id: String, own: Array) -> Array:
	return (SETS[id] as Array).filter(func(item: String) -> bool: return not own.has(item))


## [what the missing things cost one by one, what they cost together].
static func set_price(id: String, own: Array) -> Array[int]:
	var missing := set_missing(id, own)
	var alone := 0
	for item: String in missing:
		alone += shop_price(item)
	return [alone, int(alone * (100 - SET_OFF) / 1000.0) * 10 if missing.size() > 1 else alone]



## This week's cheaper item (the same for everyone, changes every Monday).
static func shop_deal() -> String:
	var ids: Array = DEAL_ITEMS
	var week := int((Time.get_unix_time_from_system() / 86400.0 + 3.0) / 7.0)  # weeks counted from a Monday
	return str(ids[week % ids.size()])


## "ring", "line", "table", "bubble" of a shop or Pro item, "" if there is no such item.
static func item_kind(id: String) -> String:
	if SHOP.has(id):
		return str(SHOP[id][0])
	return str(PRO_ITEMS[id][0]) if PRO_ITEMS.has(id) else ""


## Seconds left until this week's deal changes.
static func shop_deal_left() -> int:
	var days := Time.get_unix_time_from_system() / 86400.0 + 3.0
	return int((7.0 - fmod(days, 7.0)) * 86400.0)


static func shop_price(id: String) -> int:
	var price := int(SHOP[id][1])
	return price - price * DEAL_OFF / 100 if id == shop_deal() else price

const COIN_PACKS := {"coins_100": 100, "coins_330": 330, "coins_600": 600,
	"coins_1300": 1300, "coins_2800": 2800, "coins_5200": 5200}

## Invite a friend: when the invited player has played this many games, both get REFERRAL_XP.
const REFERRAL_GAMES := 3
const REFERRAL_XP := 300

const TITLES := {
	"beginner": [["level", 1], "common"],
	"street_suspect": [["level", 3], "common"],
	"informant": [["ach", "first_check"], "uncommon"],
	"private_detective": [["ach", "find_mafia"], "uncommon"],
	"shadow_hunter": [["level", 12], "rare"],
	"mafia_associate": [["ach", "mafia_kill"], "uncommon"],
	"crime_lord": [["level", 20], "rare"],
	"godfather": [["ach", "wins_50"], "epic"],
	"mastermind": [["ach", "master_deceiver"], "epic"],
	"legendary_survivor": [["ach", "perfect_win"], "rare"],
	"king_of_shadows": [["ach", "master_manipulator"], "legendary"],
	"the_untouchable": [["ach", "untouchable"], "legendary"],
	"master_of_deception": [["ach", "king_of_deception"], "legendary"],
	"legendary_detective": [["ach", "sherlocks_legacy"], "legendary"],
	"the_last_don": [["rank", 10], "legendary"],
	"emperor_underworld": [["rank", 9], "legendary"],
	"eternal_godfather": [["rank", 11], "mythic"],
	"season_contender": [["season", 3], "rare"],
	"season_champion": [["season", 7], "legendary"],
	"the_immortal": [["ach", "wins_100"], "legendary"],
}


## XP needed to go from `level` to the next one: grows with every level.
static func xp_for(level: int) -> int:
	return 100 + 50 * (level - 1)


## [level, xp gathered inside this level, xp needed for the next level]
static func level_of(xp: int) -> Array:
	var level := 1
	var left := maxi(0, xp)
	while left >= xp_for(level):
		left -= xp_for(level)
		level += 1
	return [level, left, xp_for(level)]


static func rank_of(rp: int) -> int:
	var idx := 0
	for i in RANKS.size():
		if rp >= int(RANKS[i][1]):
			idx = i
	return idx


## Seasons run by calendar month (UTC): "2026-11".
static func season_now() -> String:
	var d := Time.get_datetime_dict_from_system(true)
	return "%04d-%02d" % [d.year, d.month]


static func clean(raw: Variant) -> Dictionary:
	var p: Dictionary = raw.duplicate(true) if raw is Dictionary else {}
	p["xp"] = int(p.get("xp", 0))
	var had_points := p.has("rp")
	p["rp"] = int(p.get("rp", START_RP))
	p["best_rank"] = int(p.get("best_rank", 0))
	if not p.get("s") is Dictionary:
		p["s"] = {}
	if not p.get("a") is Array:
		p["a"] = []
	if not p.get("hist") is Dictionary:
		p["hist"] = {}
	if not p.get("rg") is Array:
		p["rg"] = []
	p["f"] = str(p.get("f", ""))
	p["t"] = str(p.get("t", ""))
	p["g"] = str(p.get("g", ""))
	p["coins"] = int(p.get("coins", 0))  # bought coins (for chat gifts)
	if not p.get("ord") is Array:
		p["ord"] = []  # Google Play order ids already counted (never twice)
	p["pro"] = bool(p.get("pro", false))  # bought Pro (set only by the server after Google Play confirmed it)
	if not p.get("own") is Array:
		p["own"] = []  # shop items bought with coins
	if not p.get("eq") is Dictionary:
		p["eq"] = {}  # shop items worn: {ring, line, table, bubble}
	p["sg"] = int(p.get("sg", 0))  # ranked games this season
	p["rk"] = int(p.get("rk", 0))  # ranked games ever
	if int(p.get("rv", 0)) < RATING_VERSION:
		# saved before Elo: old points (from 0) become a head start on the 1000 scale, nothing is lost
		p.rp = START_RP + int(p.rp) if had_points else START_RP
		p["rv"] = RATING_VERSION
		p.best_rank = maxi(rank_of(p.rp), 0)
	# a new season: the old one is kept in the history (final RP and games played), the rating moves
	# halfway back to 1000 (soft reset)
	var now := season_now()
	var season := str(p.get("season", ""))
	if season != now:
		if season != "":
			p.hist[season] = {"rp": p.rp, "g": p.sg}
			p.rp = START_RP + int((p.rp - START_RP) / 2)
		p["season"] = now
		p.sg = 0
	return p


## Best final rank of a finished season the player really played (SEASON_MIN_GAMES ranked games).
static func best_season_rank(p: Dictionary) -> int:
	var best := -1
	for key: String in p.hist:
		var h: Variant = p.hist[key]
		if h is Dictionary and int(h.get("g", 0)) >= SEASON_MIN_GAMES:
			best = maxi(best, rank_of(int(h.get("rp", 0))))
	return best


static func _unlocked(rule: Array, p: Dictionary) -> bool:
	match str(rule[0]):
		"level":
			return int(level_of(p.xp)[0]) >= int(rule[1])
		"ach":
			return p.a.has(rule[1])
		"rank":
			return int(p.best_rank) >= int(rule[1])
		"season":
			return best_season_rank(p) >= int(rule[1])
		"won":
			return int(p.s.get("won_as_" + str(rule[1]), 0)) >= int(rule[2])
		"pro":
			return bool(p.get("pro", false))
		"all":
			for id: String in ACHIEVEMENTS:
				var def: Array = ACHIEVEMENTS[id]
				var in_group: bool = bool(def[4]) if rule[1] == "secret" else def[3] == rule[1]
				if in_group and not p.a.has(id):
					return false
			return true
	return false


static func frames_of(p: Dictionary) -> Array:
	var own: Array = p.get("own", [])  # bought in the shop, or earned
	return FRAMES.keys().filter(func(id: String) -> bool: return own.has("frame_" + id) or _unlocked(FRAMES[id][0], p))


static func titles_of(p: Dictionary) -> Array:
	return TITLES.keys().filter(func(id: String) -> bool: return _unlocked(TITLES[id][0], p))


## Adds the achievements whose stat reached its target (each only once) and their bonus XP.
## Returns the new ids.
static func check_achievements(p: Dictionary) -> Array:
	var new := []
	for id: String in ACHIEVEMENTS:
		if p.a.has(id):
			continue
		var rule: Array = ACHIEVEMENTS[id]
		if int(p.s.get(rule[0], 0)) >= int(rule[1]):
			p.a.append(id)
			p.xp += int(rule[2])
			new.append(id)
	return new


static func _inc(s: Dictionary, key: String, n: int = 1) -> void:
	s[key] = int(s.get(key, 0)) + n


## One finished game for one player. `r` = {role, won, survived, team_all_alive, kills,
## voted_against, correct_checks, all_mafia_found, last_mafia, last_standing, healed,
## big_game, friend_in_game}. Returns the XP earned for the game itself.
static func add_game(p: Dictionary, r: Dictionary) -> int:
	var s: Dictionary = p.s
	var won := bool(r.get("won", false))
	var role := str(r.get("role", ""))
	var mafia := role in ["mafia", "silencer"]
	_inc(s, "matches")
	_inc(s, "wins" if won else "losses")
	s["streak"] = int(s.get("streak", 0)) + 1 if won else 0
	s["best_streak"] = maxi(int(s.get("best_streak", 0)), int(s.streak))
	if won:
		_inc(s, "won_as_" + role)
		if ["mafia", "detective", "doctor", "citizen"].all(func(x: String) -> bool: return int(s.get("won_as_" + x, 0)) > 0):
			s["all_roles"] = 1
		if bool(r.get("team_all_alive", false)):
			_inc(s, "perfect")
		if bool(r.get("last_standing", false)):
			_inc(s, "last_standing")
	if mafia:
		_inc(s, "mafia_kills", int(r.get("kills", 0)))
		if won:
			_inc(s, "mafia_wins")
			if bool(r.get("last_mafia", false)):
				_inc(s, "last_mafia")
			if bool(r.get("survived", false)) and int(r.get("voted_against", 0)) == 0:
				_inc(s, "deceiver")
			if bool(r.get("healed", false)):
				_inc(s, "mafia_healed_win")  # secret: the doctor protected you, the mafia, and you won
	if role == "detective" and won:
		_inc(s, "det_role_wins")
	var checks := int(r.get("correct_checks", 0))
	if checks > 0:
		_inc(s, "correct_checks", checks)
		if won:
			_inc(s, "detective_wins")
	if bool(r.get("all_mafia_found", false)):
		_inc(s, "all_mafia_found")
	if won and role == "citizen" and bool(r.get("survived", false)) and int(r.get("voted_against", 0)) == 0 \
			and bool(r.get("big_game", false)):
		_inc(s, "shadow_win")  # secret: a citizen nobody ever suspected, in a big game
	if bool(r.get("friend_in_game", false)):
		_inc(s, "friend_games")
	var bonus := mission_tick(p, r)
	var xp := bonus + XP_MATCH + (XP_WIN if won else 0) + (XP_SURVIVE if bool(r.get("survived", false)) else 0) \
		+ (XP_FRIENDS if bool(r.get("friend_in_game", false)) else 0)
	p.xp += xp
	return xp


## Elo step size: bigger for the first games (finds your level quickly), smaller at the top.
static func k_factor(p: Dictionary) -> float:
	if int(p.rk) < 10:
		return 40.0
	if int(p.rp) >= int(RANKS[LEGENDARY_RANK][1]):
		return 20.0
	return 28.0


## Expected result (0..1) for a team with average rating `mine` against one with `theirs`.
static func expected(mine: float, theirs: float) -> float:
	return 1.0 / (1.0 + pow(10.0, (theirs - mine) / 400.0))


## Rating change for one ranked game: Elo against the other team's average RP (`team_rp` = your
## team's average, `opp_rp` = theirs, both measured before the game). Only the result counts - no
## points for kills, chat or anything else that could be farmed. Unranked when the game is too small
## or too short; the same group playing again within two hours gains half, then nothing (losses
## still count). Returns {delta, ranked, reason, before, after, rp}.
static func rank_game(p: Dictionary, r: Dictionary, group: Array, players: int, rounds: int, team_rp: float = -1.0, opp_rp: float = -1.0) -> Dictionary:
	var before := rank_of(p.rp)
	if players < RANKED_MIN_PLAYERS or rounds < RANKED_MIN_ROUNDS:
		return {"delta": 0, "ranked": false, "reason": "too_small" if players < RANKED_MIN_PLAYERS else "too_short", "before": before, "after": before, "rp": p.rp}
	if team_rp < 0.0:
		team_rp = p.rp
	if opp_rp < 0.0:
		opp_rp = p.rp
	var key := ",".join(group)
	var now := int(Time.get_unix_time_from_system())
	p.rg = p.rg.filter(func(g: Dictionary) -> bool: return now - int(g.get("t", 0)) < SAME_GROUP_WINDOW)
	var repeats: int = p.rg.filter(func(g: Dictionary) -> bool: return str(g.get("h", "")) == key.sha256_text()).size()
	p.rg.append({"h": key.sha256_text(), "t": now})
	while p.rg.size() > 8:
		p.rg.pop_front()
	var won := bool(r.get("won", false))
	var delta := int(round(k_factor(p) * ((1.0 if won else 0.0) - expected(team_rp, opp_rp))))
	if won:
		delta = maxi(delta, 1)  # a win never costs points
	var reason := ""
	if repeats == 1 and delta > 0:
		delta = int(delta / 2)
		reason = "same_group"
	elif repeats >= 2 and delta > 0:
		delta = 0
		reason = "same_group"
	p.rp = maxi(0, p.rp + delta)
	p.rk = int(p.rk) + 1
	p.sg = int(p.sg) + 1
	var after := rank_of(p.rp)
	p.best_rank = maxi(int(p.best_rank), after)
	return {"delta": delta, "ranked": true, "reason": reason, "before": before, "after": after, "rp": p.rp}

## What the app gets: level and XP bar, rank and RP bar, stats, achievements, unlocked / equipped.
## Coins for a rewarded ad watched to the end: so many coins, so many times a day.
const AD_COINS := 10
const AD_COINS_PER_DAY := 15

static func ad_coins_left(p: Dictionary) -> int:
	var d: Dictionary = p.get("ac") if p.get("ac") is Dictionary else {}
	return maxi(0, AD_COINS_PER_DAY - int(d.get("n", 0))) if str(d.get("day", "")) == today() else AD_COINS_PER_DAY

## Keys for private rooms: making one takes a key. One is free every day (it does not add up), more cost
## coins or a rewarded ad. Joining a friend's room, public rooms and the modes need none.
const KEY_PACKS := {1: 30, 5: 120}  # keys -> coins
const KEY_ADS_PER_DAY := 2


static func key_free(p: Dictionary) -> bool:
	return str(p.get("kd", "")) != today()


static func key_ads_left(p: Dictionary) -> int:
	var d: Dictionary = p.get("ka") if p.get("ka") is Dictionary else {}
	return maxi(0, KEY_ADS_PER_DAY - int(d.get("n", 0))) if str(d.get("day", "")) == today() else KEY_ADS_PER_DAY


## Uses today's free key, or one of the player's own. False: there is none.
static func take_key(p: Dictionary) -> bool:
	if key_free(p):
		p["kd"] = today()
		return true
	if int(p.get("keys", 0)) <= 0:
		return false
	p["keys"] = int(p.keys) - 1
	return true


## More keys: `n` of them for coins, or one for an ad (n = 0). "" or why not.
static func get_keys(p: Dictionary, n: int) -> String:
	if n == 0:
		var left := key_ads_left(p)
		if left <= 0:
			return "day"
		p["ka"] = {"day": today(), "n": KEY_ADS_PER_DAY - left + 1}
		p["keys"] = int(p.get("keys", 0)) + 1
		return ""
	if not KEY_PACKS.has(n):
		return "item"
	if int(p.coins) < int(KEY_PACKS[n]):
		return "coins"
	p.coins = int(p.coins) - int(KEY_PACKS[n])
	p["keys"] = int(p.get("keys", 0)) + n
	return ""


static func today() -> String:
	return Time.get_date_string_from_system(true)


static func yesterday() -> String:
	return Time.get_date_string_from_unix_time(int(Time.get_unix_time_from_system()) - 86400)


## Today's three missions (the same for everyone: picked from the date).
static func missions_for(day: String) -> Array:
	var ids: Array = MISSIONS.keys()
	var seed_ := hash(day)
	var out := []
	var i := 0
	while out.size() < MISSIONS_PER_DAY and i < 50:
		var id: String = ids[absi(seed_ + i * 7919) % ids.size()]
		# not two missions on the same counter (e.g. "win1" and "win2")
		if not out.any(func(o: String) -> bool: return MISSIONS[o][0] == MISSIONS[id][0]):
			out.append(id)
		i += 1
	return out


## Today's mission progress {day, c: {counter: n}, done: [ids]} (a new day starts empty).
static func missions_state(p: Dictionary) -> Dictionary:
	var dm: Dictionary = p.get("dm") if p.get("dm") is Dictionary else {}
	if str(dm.get("day", "")) != today():
		dm = {"day": today(), "c": {}, "done": []}
	p["dm"] = dm
	return dm


## Counts a game for today's missions; returns the XP of missions it completed (each pays once).
static func mission_tick(p: Dictionary, r: Dictionary) -> int:
	var dm := missions_state(p)
	var won := bool(r.get("won", false))
	var mafia := str(r.get("role", "")) in ["mafia", "silencer"]
	var add := {"matches": 1, "wins": 1 if won else 0, "survived": 1 if bool(r.get("survived", false)) else 0,
		"mafia_wins": 1 if won and mafia else 0, "town_wins": 1 if won and not mafia else 0,
		"correct_checks": int(r.get("correct_checks", 0))}
	for k: String in add:
		dm.c[k] = int(dm.c.get(k, 0)) + int(add[k])
	var xp := 0
	for id: String in missions_for(dm.day):
		var m: Array = MISSIONS[id]
		if not dm.done.has(id) and int(dm.c.get(m[0], 0)) >= int(m[1]):
			dm.done.append(id)
			xp += int(m[2])
	return xp


## Daily reward state: can it be claimed now, the streak day it would be, and its XP.
static func daily_state(p: Dictionary) -> Dictionary:
	var dl: Dictionary = p.get("dl") if p.get("dl") is Dictionary else {}
	var last := str(dl.get("day", ""))
	var streak := int(dl.get("streak", 0))
	var ready := last != today()
	var next := (streak + 1 if last == yesterday() else 1) if ready else streak
	var day := (next - 1) % DAILY_XP.size() + 1
	var xp: int = int(DAILY_XP[day - 1]) * (2 if bool(p.get("pro", false)) else 1)
	return {"ready": ready, "streak": next, "day": day, "xp": xp, "days": DAILY_XP}


static func summary(p: Dictionary) -> Dictionary:
	var lv := level_of(p.xp)
	var frame: String = p.f if frames_of(p).has(p.f) else ""
	var title: String = p.t if titles_of(p).has(p.t) else ""
	var rank := rank_of(p.rp)
	var next_rp: int = int(RANKS[rank + 1][1]) if rank + 1 < RANKS.size() else -1
	return {"xp": p.xp, "level": lv[0], "xp_in": lv[1], "xp_need": lv[2], "stats": p.s, "achievements": p.a,
		"frames": frames_of(p), "titles": titles_of(p), "frame": frame, "title": title,
		"rp": p.rp, "rank": rank, "rank_min": int(RANKS[rank][1]), "rank_next": next_rp, "best_rank": p.best_rank,
		"season": p.season, "hist": p.hist, "season_games": p.sg, "ranked_games": p.rk, "best_season": best_season_rank(p),
		"pro": p.pro, "coins": p.coins, "ad_coins_left": ad_coins_left(p), "keys": int(p.get("keys", 0)), "key_free": key_free(p), "key_ads_left": key_ads_left(p), "free_gift": str((p.get("fg") if p.get("fg") is Dictionary else {}).get("day", "")) != today(),
		"daily": daily_state(p), "missions": _missions_view(p),
		"referred": str(p.get("rf", "")) != "", "referral_done": bool(p.get("rfd", false)),
		"own": p.own, "eq": worn(p), "deal": shop_deal(), "deal_left": shop_deal_left()}


## May this player wear the item: bought with coins, or a Pro item while the account is Pro.
static func can_wear(p: Dictionary, id: String) -> bool:
	return bool(p.get("pro", false)) if PRO_ITEMS.has(id) else SHOP.has(id) and (p.own as Array).has(id)


## The shop items a player wears, only ones they may wear.
static func worn(p: Dictionary) -> Dictionary:
	var out := {}
	for kind: String in SHOP_KINDS:
		var id := str((p.eq as Dictionary).get(kind, ""))
		if item_kind(id) == kind and can_wear(p, id):
			out[kind] = id
	return out


## The set somebody wears from head to toe ("" = none): the king of the table. Any entrance goes with it.
static func worn_set(eq: Dictionary) -> String:
	for sets: Dictionary in [SETS, PRO_SETS]:
		for id: String in sets:
			if (sets[id] as Array).all(func(item: String) -> bool: return item_kind(item) == "entry" or str(eq.get(item_kind(item), "")) in [item, OLD_PARTS.get(item, item)]):
				return id
	return ""


static func _missions_view(p: Dictionary) -> Array:
	var dm := missions_state(p)
	var out := []
	for id: String in missions_for(dm.day):
		var m: Array = MISSIONS[id]
		out.append({"id": id, "n": mini(int(dm.c.get(m[0], 0)), int(m[1])), "of": int(m[1]), "xp": int(m[2]), "done": dm.done.has(id)})
	return out


## Is it one of the gift codes? Capitals, spaces and dashes make no difference; short codes do not count.
static func code_ok(text: String, codes: String) -> bool:
	var tidy := func(t: String) -> String: return t.to_upper().replace(" ", "").replace("-", "")
	var typed: String = tidy.call(text.left(64))
	if typed.length() < 8:
		return false
	for one: String in codes.split(",", false):
		if tidy.call(one) == typed:
			return true
	return false


## Withdrawn from sale (the app has the same list): a gift code does not bring them back.
const NOT_SOLD := ["ring_brass", "ring_ruby", "ring_smoke", "ring_gold", "table_green", "table_navy", "table_black"]


## Everything the shop sells, for nothing. Returns how many things were new.
static func give_all(p: Dictionary) -> int:
	var n := 0
	for id: String in SHOP:
		if not NOT_SOLD.has(id) and not (p.own as Array).has(id):
			(p.own as Array).append(id)
			n += 1
	return n
