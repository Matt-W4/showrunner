## Showrunner in-engine demo.
##
## A recordable, self-contained scene: a procedurally drawn forge, an NPC whose
## face reacts to the LLM's `emotion`, a live view of the raw JSON event, and the
## NPC's rolling SQLite memory. Everything is real: each turn is a live call to
## a local Showrunner server backed by Ollama.
##
## Controls:  SPACE = play scripted demo   R = reset (clears NPC memory)
##            After the script finishes, type your own lines in the chat box.
extends Control

const ShowrunnerClientScript := preload("res://ShowrunnerClient.gd")

const BASE_URL := "http://127.0.0.1:8000"
const NPC_ID := "blacksmith"
const NPC_NAME := "Brenna Ironhand"
const PLAYER_NAME := "Matthew"
const ALLOWED_ACTIONS: Array = ["none", "open_shop", "start_quest"]

const SCRIPTED_TURNS: Array = [
	{"text": "Morning! I'm Matthew. Got any swords for sale?",
		"world": {"time": "morning", "location": "forge", "player_gold": 250}},
	{"text": "I'll clear the bandits off the mine road if you forge me a sword for 100 gold.",
		"world": {"time": "noon", "location": "forge", "player_gold": 250}},
	{"text": "Do you remember my name and what we agreed on?",
		"world": {"time": "night", "location": "forge", "player_gold": 150}},
]

const EMOTION_COLORS := {
	"neutral": Color("9aa4b1"),
	"happy": Color("7bd88f"),
	"angry": Color("ff6b5b"),
	"reluctant": Color("f2c14e"),
	"suspicious": Color("c792ea"),
}

const C_PANEL := Color(0.09, 0.075, 0.07, 0.94)
const C_BORDER := Color(0.36, 0.25, 0.17)
const C_ACCENT := Color("ff9f43")
const C_TEXT := Color("f1e7dc")
const C_DIM := Color("a8998c")

var client: Node
var mono: SystemFont

var emotion := "neutral"
var busy := false
var talking := false
var thinking := false
var time_acc := 0.0
var shop_anim := 0.0
var shop_target := 0.0
var quest_anim := 0.0
var quest_target := 0.0
var autoplay := false
var quit_when_done := false
var capture_dir := ""
var capture_n := 0

var status_label: Label
var player_line: RichTextLabel
var npc_name_label: Label
var emotion_chip: Label
var emotion_chip_style: StyleBoxFlat
var npc_line: RichTextLabel
var json_view: RichTextLabel
var meta_label: RichTextLabel
var memory_view: RichTextLabel
var banner: PanelContainer
var banner_label: Label
var chat_input: LineEdit
var hint_label: Label


func _ready() -> void:
	mono = SystemFont.new()
	mono.font_names = PackedStringArray(["Cascadia Mono", "Consolas", "Courier New", "monospace"])

	client = ShowrunnerClientScript.new()
	client.base_url = BASE_URL
	add_child(client)

	_build_ui()
	await _check_health()

	# Optional user args (after `--`):  --autoplay  --capture=<dir>  --quit-when-done
	for arg in OS.get_cmdline_user_args():
		if arg == "--autoplay":
			autoplay = true
		elif arg == "--quit-when-done":
			quit_when_done = true
		elif arg.begins_with("--capture="):
			capture_dir = arg.trim_prefix("--capture=")
	if autoplay:
		await get_tree().create_timer(2.0).timeout
		await _play_script()
		if quit_when_done:
			await get_tree().create_timer(1.0).timeout
			get_tree().quit()


# ---------------------------------------------------------------------------
# UI construction
# ---------------------------------------------------------------------------

func _panel_style(bg: Color = C_PANEL, border: Color = C_BORDER, radius: int = 10) -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = bg
	sb.border_color = border
	sb.set_border_width_all(2)
	sb.set_corner_radius_all(radius)
	sb.content_margin_left = 16
	sb.content_margin_right = 16
	sb.content_margin_top = 12
	sb.content_margin_bottom = 12
	return sb


func _label(text: String, size: int, color: Color = C_TEXT) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	return l


func _rich(size: int, font: Font = null) -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = true
	r.fit_content = true
	r.scroll_active = false
	r.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	r.add_theme_font_size_override("normal_font_size", size)
	r.add_theme_font_size_override("bold_font_size", size)
	r.add_theme_color_override("default_color", C_TEXT)
	if font:
		r.add_theme_font_override("normal_font", font)
		r.add_theme_font_override("bold_font", font)
	return r


func _build_ui() -> void:
	# Header -----------------------------------------------------------------
	var title := _label("SHOWRUNNER", 26, C_ACCENT)
	title.position = Vector2(24, 12)
	add_child(title)
	var subtitle := _label("local LLM game director  ·  Ollama → validated JSON NPC events", 15, C_DIM)
	subtitle.position = Vector2(232, 20)
	add_child(subtitle)
	status_label = _label("● connecting…", 15, C_DIM)
	status_label.position = Vector2(860, 20)
	status_label.size = Vector2(396, 24)
	status_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	add_child(status_label)

	# Action banner (hidden until an action fires) -----------------------------
	banner = PanelContainer.new()
	banner.add_theme_stylebox_override("panel", _panel_style(Color(0.16, 0.1, 0.04, 0.96), C_ACCENT, 8))
	banner.position = Vector2(150, 70)
	banner.custom_minimum_size = Vector2(520, 0)
	banner.modulate.a = 0.0
	banner_label = _label("", 20, C_ACCENT)
	banner_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	banner.add_child(banner_label)
	add_child(banner)

	# Dialogue box -----------------------------------------------------------
	var dlg := PanelContainer.new()
	dlg.add_theme_stylebox_override("panel", _panel_style())
	dlg.position = Vector2(20, 520)
	dlg.size = Vector2(790, 180)
	dlg.custom_minimum_size = Vector2(790, 180)
	add_child(dlg)
	var dv := VBoxContainer.new()
	dv.add_theme_constant_override("separation", 8)
	dlg.add_child(dv)

	player_line = _rich(18)
	player_line.text = "[color=#a8998c]Press SPACE to start the demo.[/color]"
	dv.add_child(player_line)

	var name_row := HBoxContainer.new()
	name_row.add_theme_constant_override("separation", 10)
	dv.add_child(name_row)
	npc_name_label = _label(NPC_NAME, 18, C_ACCENT)
	name_row.add_child(npc_name_label)
	var chip := PanelContainer.new()
	emotion_chip_style = _panel_style(Color(0, 0, 0, 0.35), EMOTION_COLORS["neutral"], 12)
	emotion_chip_style.content_margin_top = 1
	emotion_chip_style.content_margin_bottom = 1
	emotion_chip_style.content_margin_left = 10
	emotion_chip_style.content_margin_right = 10
	chip.add_theme_stylebox_override("panel", emotion_chip_style)
	emotion_chip = _label("neutral", 14, EMOTION_COLORS["neutral"])
	chip.add_child(emotion_chip)
	name_row.add_child(chip)

	npc_line = _rich(21)
	npc_line.text = ""
	dv.add_child(npc_line)

	chat_input = LineEdit.new()
	chat_input.placeholder_text = "Say something to Brenna and press Enter…"
	chat_input.add_theme_font_size_override("font_size", 16)
	chat_input.visible = false
	chat_input.text_submitted.connect(_on_chat_submitted)
	dv.add_child(chat_input)

	# Right panel: JSON event + memory ----------------------------------------
	var side := PanelContainer.new()
	side.add_theme_stylebox_override("panel", _panel_style())
	side.position = Vector2(830, 62)
	side.size = Vector2(430, 638)
	side.custom_minimum_size = Vector2(430, 638)
	add_child(side)
	var sv := VBoxContainer.new()
	sv.add_theme_constant_override("separation", 8)
	side.add_child(sv)

	sv.add_child(_label("LIVE JSON EVENT  ·  POST /v1/npc/interact", 14, C_ACCENT))
	meta_label = _rich(14, mono)
	meta_label.text = "[color=#a8998c]waiting for first turn…[/color]"
	sv.add_child(meta_label)
	json_view = _rich(14, mono)
	json_view.custom_minimum_size = Vector2(0, 250)
	sv.add_child(json_view)

	var sep := HSeparator.new()
	sep.add_theme_color_override("separator", C_BORDER)
	sv.add_child(sep)
	sv.add_child(_label("ROLLING NPC MEMORY  ·  SQLite", 14, C_ACCENT))
	memory_view = _rich(14)
	memory_view.text = "[color=#a8998c](empty)[/color]"
	sv.add_child(memory_view)

	hint_label = _label("SPACE  play demo     R  reset memory", 13, C_DIM)
	hint_label.position = Vector2(24, 492)
	add_child(hint_label)


# ---------------------------------------------------------------------------
# Server calls
# ---------------------------------------------------------------------------

func _check_health() -> void:
	var h: Dictionary = await client.health()
	if h.is_empty():
		status_label.text = "● Showrunner offline at %s" % BASE_URL
		status_label.add_theme_color_override("font_color", EMOTION_COLORS["angry"])
	elif not h.get("ollama_connected", false):
		status_label.text = "● Showrunner up · Ollama offline"
		status_label.add_theme_color_override("font_color", EMOTION_COLORS["reluctant"])
	else:
		status_label.text = "● on-device · %s" % h.get("default_model", "?")
		status_label.add_theme_color_override("font_color", EMOTION_COLORS["happy"])


func _fetch_memory() -> Array:
	var http := HTTPRequest.new()
	add_child(http)
	http.request("%s/v1/npc/%s/memory" % [BASE_URL, NPC_ID])
	var out: Array = await http.request_completed
	http.queue_free()
	if out[0] != HTTPRequest.RESULT_SUCCESS or out[1] != 200:
		return []
	var parsed: Variant = JSON.parse_string((out[3] as PackedByteArray).get_string_from_utf8())
	return parsed if parsed is Array else []


func _refresh_memory() -> void:
	var rows: Array = await _fetch_memory()
	if rows.is_empty():
		memory_view.text = "[color=#a8998c](empty)[/color]"
		return
	var lines: PackedStringArray = []
	var start: int = max(0, rows.size() - 5)
	for i in range(start, rows.size()):
		var row: Dictionary = rows[i]
		lines.append("[color=#ff9f43]%d.[/color] %s" % [i + 1, _esc(str(row.get("memory_summary", "")))])
	memory_view.text = "\n".join(lines)


# ---------------------------------------------------------------------------
# Turn flow
# ---------------------------------------------------------------------------

func _play_script() -> void:
	busy = true
	hint_label.text = "live · every reply below is generated on this PC"
	await _reset_memory()
	for turn: Dictionary in SCRIPTED_TURNS:
		await _run_turn(turn["text"], turn["world"])
		await get_tree().create_timer(1.4).timeout
	busy = false
	hint_label.text = "SPACE  replay demo     R  reset memory     or type below"
	chat_input.visible = true
	chat_input.grab_focus()


func _on_chat_submitted(text: String) -> void:
	text = text.strip_edges()
	if text == "" or busy:
		return
	chat_input.text = ""
	busy = true
	await _run_turn(text, {"time": "evening", "location": "forge"})
	busy = false
	chat_input.grab_focus()


func _reset_memory() -> void:
	await client.clear_memory(NPC_ID)
	_set_emotion("neutral")
	shop_target = 0.0
	quest_target = 0.0
	npc_line.text = ""
	json_view.text = ""
	meta_label.text = "[color=#a8998c]memory cleared[/color]"
	await _refresh_memory()


func _run_turn(text: String, world: Dictionary) -> void:
	# 1. Player speaks.
	player_line.text = "[color=#7fb4ff][b]%s:[/b][/color] %s" % [PLAYER_NAME, _esc(text)]
	player_line.visible_ratio = 0.0
	var tw := create_tween()
	tw.tween_property(player_line, "visible_ratio", 1.0, text.length() * 0.022)
	await tw.finished

	# 2. NPC "thinks" while the local model runs.
	thinking = true
	npc_line.visible_ratio = 1.0
	npc_line.text = "[color=#a8998c]…[/color]"
	meta_label.text = "[color=#a8998c]Ollama generating…  allowed_actions = %s[/color]" % _esc(JSON.stringify(ALLOWED_ACTIONS))
	var t0 := Time.get_ticks_msec()
	var resp: Dictionary = await client.interact(NPC_ID, text, world, ALLOWED_ACTIONS)
	var latency := Time.get_ticks_msec() - t0
	thinking = false

	# 3. Show the raw validated event.
	var fb: bool = resp.get("fallback_used", false)
	meta_label.text = "[color=#7bd88f]200 OK[/color]  ·  %d ms  ·  schema [color=#7bd88f]valid[/color]  ·  fallback %s" % [
		latency, "[color=#ff6b5b]true[/color]" if fb else "[color=#7bd88f]false[/color]"]
	json_view.text = _json_bb(resp)
	json_view.visible_ratio = 0.0
	create_tween().tween_property(json_view, "visible_ratio", 1.0, 0.45)

	# 4. React: emotion, action, dialogue.
	_set_emotion(str(resp.get("emotion", "neutral")))
	var action: Dictionary = resp.get("action", {})
	_fire_action(str(action.get("type", "none")), action.get("params", {}))

	var line := str(resp.get("dialogue", "..."))
	npc_line.text = "“%s”" % _esc(line)
	npc_line.visible_ratio = 0.0
	talking = true
	var tw2 := create_tween()
	tw2.tween_property(npc_line, "visible_ratio", 1.0, clamp(line.length() * 0.028, 0.6, 4.0))
	await tw2.finished
	talking = false

	await _refresh_memory()
	await _capture()


## Save a PNG of the current frame when launched with --capture=<dir>.
func _capture() -> void:
	if capture_dir == "":
		return
	await RenderingServer.frame_post_draw
	capture_n += 1
	DirAccess.make_dir_recursive_absolute(capture_dir)
	get_viewport().get_texture().get_image().save_png("%s/turn_%d.png" % [capture_dir, capture_n])


func _set_emotion(e: String) -> void:
	emotion = e if EMOTION_COLORS.has(e) else "neutral"
	var c: Color = EMOTION_COLORS[emotion]
	emotion_chip.text = emotion
	emotion_chip.add_theme_color_override("font_color", c)
	emotion_chip_style.border_color = c


func _fire_action(kind: String, params: Variant) -> void:
	if kind == "none":
		return
	var p := ""
	if params is Dictionary and not (params as Dictionary).is_empty():
		p = "  " + JSON.stringify(params)
	banner_label.text = "ACTION  →  %s%s" % [kind, p]
	if kind == "open_shop":
		shop_target = 1.0
	elif kind == "start_quest":
		quest_target = 1.0
	var tw := create_tween()
	banner.modulate.a = 0.0
	banner.scale = Vector2(0.9, 0.9)
	banner.pivot_offset = banner.size / 2.0
	tw.set_parallel(true)
	tw.tween_property(banner, "modulate:a", 1.0, 0.2)
	tw.tween_property(banner, "scale", Vector2.ONE, 0.25).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tw.chain().tween_interval(2.6)
	tw.chain().tween_property(banner, "modulate:a", 0.0, 0.4)


# ---------------------------------------------------------------------------
# Input
# ---------------------------------------------------------------------------

func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey and event.pressed and not event.echo):
		return
	var key := (event as InputEventKey).keycode
	if busy:
		return
	if key == KEY_SPACE:
		get_viewport().set_input_as_handled()
		_play_script()
	elif key == KEY_R:
		get_viewport().set_input_as_handled()
		busy = true
		player_line.text = "[color=#a8998c]Press SPACE to start the demo.[/color]"
		await _reset_memory()
		busy = false


# ---------------------------------------------------------------------------
# Procedural forge scene
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	time_acc += delta
	shop_anim = move_toward(shop_anim, shop_target, delta * 2.5)
	quest_anim = move_toward(quest_anim, quest_target, delta * 2.5)
	queue_redraw()


func _draw() -> void:
	var t := time_acc
	var flicker := 0.85 + 0.1 * sin(t * 9.0) + 0.05 * sin(t * 23.0)

	# Back wall and floor.
	draw_rect(Rect2(0, 56, 820, 450), Color(0.11, 0.085, 0.075))
	for row in range(9):
		var y := 64 + row * 44
		var off := 0 if row % 2 == 0 else 45
		for col in range(-1, 10):
			draw_rect(Rect2(col * 90 + off, y, 86, 40), Color(0.135, 0.1, 0.085), true)
	draw_rect(Rect2(0, 440, 820, 66), Color(0.17, 0.12, 0.09))
	draw_line(Vector2(0, 440), Vector2(820, 440), Color(0.26, 0.18, 0.12), 3.0)

	# Forge glow.
	var forge_c := Vector2(120, 370)
	for i in range(6):
		var r := 260.0 - i * 38.0
		draw_circle(forge_c, r, Color(1.0, 0.45, 0.1, 0.035 * flicker))
	draw_rect(Rect2(40, 250, 160, 190), Color(0.24, 0.15, 0.11))
	draw_rect(Rect2(40, 250, 160, 190), Color(0.12, 0.08, 0.06), false, 3.0)
	draw_rect(Rect2(25, 230, 190, 24), Color(0.2, 0.13, 0.1))
	var mouth := PackedVector2Array([Vector2(70, 440), Vector2(70, 330), Vector2(120, 300), Vector2(170, 330), Vector2(170, 440)])
	draw_colored_polygon(mouth, Color(0.08, 0.04, 0.03))
	draw_circle(Vector2(120, 410), 38 * flicker, Color(1.0, 0.55, 0.15, 0.9))
	draw_circle(Vector2(120, 412), 22 * flicker, Color(1.0, 0.85, 0.45, 0.95))
	for i in range(5):
		var sx := 100.0 + fmod(i * 37.0 + t * 25.0, 50.0)
		var sy := 400.0 - fmod(t * (60.0 + i * 13.0) + i * 31.0, 120.0)
		draw_circle(Vector2(sx, sy), 2.0, Color(1.0, 0.75, 0.3, 0.8))

	# Father's hammer above the forge.
	draw_rect(Rect2(110, 150, 8, 70), Color(0.35, 0.24, 0.15))
	draw_rect(Rect2(92, 140, 44, 20), Color(0.45, 0.46, 0.5))

	# Anvil + shop sign.
	_draw_anvil(Vector2(620, 440))
	if shop_anim > 0.0:
		_draw_sign(Vector2(620, 150 + (1.0 - shop_anim) * -90.0), "SHOP OPEN", Color("7bd88f"), shop_anim)
	if quest_anim > 0.0:
		_draw_sign(Vector2(470, 150 + (1.0 - quest_anim) * -90.0), "QUEST", Color("ff9f43"), quest_anim)

	# The blacksmith.
	_draw_npc(Vector2(400, 300), t)


func _draw_anvil(base: Vector2) -> void:
	var dark := Color(0.25, 0.26, 0.29)
	var lite := Color(0.42, 0.43, 0.47)
	draw_rect(Rect2(base.x - 30, base.y - 50, 60, 50), dark)
	draw_rect(Rect2(base.x - 50, base.y - 10, 100, 12), dark)
	var top := PackedVector2Array([
		Vector2(base.x - 95, base.y - 78), Vector2(base.x + 70, base.y - 78),
		Vector2(base.x + 70, base.y - 50), Vector2(base.x - 50, base.y - 50)])
	draw_colored_polygon(top, lite)
	draw_rect(Rect2(base.x - 15, base.y - 92, 60, 10), Color(0.9, 0.45, 0.15, 0.9))  # hot blade


func _draw_sign(pos: Vector2, text: String, col: Color, a: float) -> void:
	var font := ThemeDB.fallback_font
	draw_line(Vector2(pos.x - 50, 56), Vector2(pos.x - 50, pos.y), Color(0.5, 0.4, 0.3, a), 2.0)
	draw_line(Vector2(pos.x + 50, 56), Vector2(pos.x + 50, pos.y), Color(0.5, 0.4, 0.3, a), 2.0)
	draw_rect(Rect2(pos.x - 70, pos.y, 140, 42), Color(0.2, 0.13, 0.08, a))
	draw_rect(Rect2(pos.x - 70, pos.y, 140, 42), Color(col, a), false, 3.0)
	var w := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, 20).x
	draw_string(font, Vector2(pos.x - w / 2.0, pos.y + 29), text, HORIZONTAL_ALIGNMENT_LEFT, -1, 20, Color(col, a))


func _draw_npc(c: Vector2, t: float) -> void:
	var ecol: Color = EMOTION_COLORS[emotion]
	var bob := sin(t * 2.0) * 2.0
	var head := c + Vector2(0, -40 + bob)

	# Emotion aura.
	for i in range(4):
		draw_circle(head + Vector2(0, 40), 120.0 - i * 22.0, Color(ecol, 0.05))

	var skin := Color(0.85, 0.64, 0.48)
	var shirt := Color(0.36, 0.23, 0.16)
	var apron := Color(0.22, 0.16, 0.12)
	# Legs + boots.
	draw_rect(Rect2(c.x - 32, c.y + 110, 26, 30), Color(0.15, 0.12, 0.1))
	draw_rect(Rect2(c.x + 6, c.y + 110, 26, 30), Color(0.15, 0.12, 0.1))
	# Torso.
	draw_rect(Rect2(c.x - 55, c.y - 5 + bob, 110, 120), shirt)
	draw_rect(Rect2(c.x - 40, c.y + 15 + bob, 80, 100), apron)
	draw_line(Vector2(c.x - 40, c.y + 15 + bob), Vector2(c.x - 20, c.y - 5 + bob), apron, 4.0)
	draw_line(Vector2(c.x + 40, c.y + 15 + bob), Vector2(c.x + 20, c.y - 5 + bob), apron, 4.0)
	# Arms.
	draw_rect(Rect2(c.x - 78, c.y + bob, 24, 95), skin.darkened(0.08))
	var swing := 0.0
	if thinking:
		swing = sin(t * 8.0) * 0.35
	var shoulder := Vector2(c.x + 66, c.y + 8 + bob)
	var hand := shoulder + Vector2(0, 88).rotated(-0.5 - swing)
	draw_line(shoulder, hand, skin.darkened(0.08), 24.0)
	# Hammer in right hand.
	var hdir := (hand - shoulder).normalized().rotated(-PI / 2)
	draw_line(hand, hand + hdir * 60, Color(0.4, 0.27, 0.16), 7.0)
	var hh := hand + hdir * 60
	draw_line(hh - hdir.rotated(PI / 2) * 18, hh + hdir.rotated(PI / 2) * 18, Color(0.5, 0.5, 0.55), 18.0)

	# Head.
	draw_circle(head, 42, skin)
	# Hair + braid.
	draw_arc(head, 42, PI * 1.05, PI * 1.95, 24, Color(0.55, 0.22, 0.1), 16.0)
	draw_circle(head + Vector2(44, 10), 9, Color(0.55, 0.22, 0.1))
	draw_circle(head + Vector2(48, 26), 8, Color(0.55, 0.22, 0.1))

	# Eyes (blink every ~4s).
	var blink := fmod(t, 4.0) < 0.12
	var le := head + Vector2(-15, -4)
	var re := head + Vector2(15, -4)
	if blink:
		draw_line(le + Vector2(-5, 0), le + Vector2(5, 0), Color.BLACK, 2.0)
		draw_line(re + Vector2(-5, 0), re + Vector2(5, 0), Color.BLACK, 2.0)
	else:
		var squint := 3.0 if emotion == "suspicious" else 5.0
		draw_rect(Rect2(le.x - 3, le.y - squint / 2, 6, squint), Color(0.1, 0.07, 0.06))
		draw_rect(Rect2(re.x - 3, re.y - squint / 2, 6, squint), Color(0.1, 0.07, 0.06))

	# Brows by emotion: [left inner dy, left outer dy, right inner dy, right outer dy].
	var brows := {
		"neutral": [0, 0, 0, 0],
		"happy": [-4, -2, -4, -2],
		"angry": [5, -5, 5, -5],
		"reluctant": [-5, 2, -5, 2],
		"suspicious": [3, 0, -6, -8],
	}
	var b: Array = brows[emotion]
	var by := head.y - 16
	var brow_col := Color(0.4, 0.16, 0.08)
	draw_line(Vector2(head.x - 24, by + b[1]), Vector2(head.x - 7, by + b[0]), brow_col, 4.0)
	draw_line(Vector2(head.x + 7, by + b[2]), Vector2(head.x + 24, by + b[3]), brow_col, 4.0)

	# Mouth: animated while talking, otherwise shaped by emotion.
	var m := head + Vector2(0, 18)
	var mc := Color(0.35, 0.12, 0.1)
	if talking:
		var open: float = 2.0 + absf(sin(t * 18.0)) * 7.0
		draw_rect(Rect2(m.x - 9, m.y - open / 2, 18, open), mc)
	else:
		match emotion:
			"happy":
				draw_arc(m + Vector2(0, -6), 12, 0.2, PI - 0.2, 12, mc, 3.0)
			"angry":
				draw_arc(m + Vector2(0, 10), 11, PI + 0.3, TAU - 0.3, 12, mc, 3.0)
			"reluctant":
				draw_line(m + Vector2(-10, 2), m + Vector2(10, -1), mc, 3.0)
			"suspicious":
				draw_line(m + Vector2(-10, 0), m + Vector2(10, -5), mc, 3.0)
			_:
				draw_line(m + Vector2(-10, 0), m + Vector2(10, 0), mc, 3.0)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

func _esc(s: String) -> String:
	return s.replace("[", "[lb]")


## Pretty-print a JSON value as syntax-highlighted BBCode.
func _json_bb(v: Variant, indent: int = 0) -> String:
	var pad := "  ".repeat(indent)
	var pad_in := "  ".repeat(indent + 1)
	if v is Dictionary:
		var d: Dictionary = v
		if d.is_empty():
			return "{}"
		var parts: PackedStringArray = []
		for k in d.keys():
			parts.append("%s[color=#82aaff]\"%s\"[/color]: %s" % [pad_in, _esc(str(k)), _json_bb(d[k], indent + 1)])
		return "{\n%s\n%s}" % [",\n".join(parts), pad]
	if v is Array:
		var a: Array = v
		if a.is_empty():
			return "[lb]]"
		var items: PackedStringArray = []
		for x in a:
			items.append(_json_bb(x, indent + 1))
		return "[lb]%s]" % ", ".join(items)
	if v is String:
		return "[color=#c3e88d]\"%s\"[/color]" % _esc(v)
	if v is bool:
		return "[color=#ff9f43]%s[/color]" % ("true" if v else "false")
	if v == null:
		return "[color=#ff9f43]null[/color]"
	return "[color=#f78c6c]%s[/color]" % str(v)
