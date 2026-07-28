extends Node2D

## Interactive sensing harness.
##
## Two groups of controls, and the split matters:
##   LIVE     — receptor and locomotion. Change them mid-run, no rebuild. This is
##              where ODOR_MIN lives, because watching the detectable region
##              shrink under your hand is the fastest way to understand what the
##              detection floor actually does.
##   REBUILD  — world, field, morphology. These change the plume or the plane-fit
##              basis, so the preroll has to run again. Press Rebuild.
##
## The sweep is the deliverable; this is the explanation. Run sweep_cli.gd
## headless for numbers, open this to see why the numbers came out that way.

const PANEL_WIDTH: float = 340.0
const SPEED_STEPS: PackedInt32Array = PackedInt32Array([1, 2, 4, 16, 60])

var cfg: HarnessConfig = null
var sim: HarnessSim = null
var view: Node2D = null

var _camera: Camera2D = null
var _controls: VBoxContainer = null
var _readout: Label = null
var _status: Label = null
var _odor_slider: HSlider = null
var _odor_value_label: Label = null

var _playing: bool = false
var _speed_index: int = 2
var _last_sweep: String = ""


func _ready() -> void:
	cfg = HarnessConfig.new()
	_build_scene()
	_rebuild()


# --- Scene construction ----------------------------------------------------

func _build_scene() -> void:
	view = Node2D.new()
	view.name = "FieldView"
	view.set_script(load("res://scripts/field_view.gd"))
	add_child(view)

	_camera = Camera2D.new()
	_camera.zoom = Vector2(0.8, 0.8)
	_camera.position = Vector2(306.0, 512.0)
	add_child(_camera)
	_camera.make_current()

	var layer: CanvasLayer = CanvasLayer.new()
	add_child(layer)

	var panel: PanelContainer = PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_LEFT_WIDE)
	panel.custom_minimum_size = Vector2(PANEL_WIDTH, 0.0)
	panel.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	layer.add_child(panel)

	var scroll: ScrollContainer = ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	panel.add_child(scroll)

	_controls = VBoxContainer.new()
	_controls.custom_minimum_size = Vector2(PANEL_WIDTH - 24.0, 0.0)
	_controls.add_theme_constant_override("separation", 4)
	scroll.add_child(_controls)

	_readout = Label.new()
	_readout.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_readout.position = Vector2(-430.0, 12.0)
	_readout.custom_minimum_size = Vector2(420.0, 0.0)
	_readout.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_readout.add_theme_color_override("font_color", Color(0.88, 0.9, 0.95))
	_readout.add_theme_font_size_override("font_size", 13)
	layer.add_child(_readout)

	_build_controls()


func _build_controls() -> void:
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status.custom_minimum_size = Vector2(PANEL_WIDTH - 32.0, 0.0)
	_status.add_theme_font_size_override("font_size", 12)
	_controls.add_child(_status)

	_heading("Playback")
	_button("Play / pause", func() -> void:
		_playing = not _playing
	)
	_button("Step one tick", func() -> void:
		_playing = false
		_advance(1)
	)
	_button("Restart ants (keep plume)", func() -> void:
		sim.respawn_ants()
		_reset_view_state()
	)
	_option("Speed", ["1x", "2x", "4x", "16x", "60x"], _speed_index, func(index: int) -> void:
		_speed_index = index
	)

	_heading("Receptor  (live)")
	_odor_slider = _slider("ODOR_MIN (log10)", -14.0, 0.0, 0.05, -4.0, func(v: float) -> void:
		cfg.odor_min = pow(10.0, v)
		_odor_value_label.text = "    = %.3e   (%.3f x C at nest)" % [
			cfg.odor_min, cfg.odor_min / maxf(sim.c_at_nest, 1.0e-30),
		]
		_call_view("rebuild_field_texture")
	)
	_odor_value_label = Label.new()
	_odor_value_label.add_theme_font_size_override("font_size", 11)
	_controls.add_child(_odor_value_label)

	_option("Response curve", ["linear", "log1p", "log_ratio", "michaelis"], cfg.curve,
		func(index: int) -> void:
			cfg.curve = index
	)
	var _noise: HSlider = _slider("Arrival noise", 0.0, 1.0, 0.01, cfg.noise_amount, func(v: float) -> void:
		cfg.noise_amount = v
	)

	_heading("Locomotion & brains  (live)")
	var _speed: HSlider = _slider("Move speed", 5.0, 120.0, 1.0, cfg.move_speed, func(v: float) -> void:
		cfg.move_speed = v
	)
	var _turn: HSlider = _slider("Max turn rate (deg/s)", 30.0, 720.0, 5.0, cfg.max_turn_rate_deg, func(v: float) -> void:
		cfg.max_turn_rate_deg = v
		sim.refresh_live_params()
	)
	var _gain: HSlider = _slider("Klinotaxis gain", 0.2, 20.0, 0.1, cfg.klino_gain, func(v: float) -> void:
		cfg.klino_gain = v
	)
	var _swr: HSlider = _slider("Body sweep rate (deg/s)", 0.0, 360.0, 5.0, cfg.sweep_rate_deg, func(v: float) -> void:
		cfg.sweep_rate_deg = v
		sim.refresh_live_params()
	)
	var _swp: HSlider = _slider("Sweep half-period (ticks)", 5.0, 60.0, 1.0, float(cfg.sweep_period_ticks), func(v: float) -> void:
		cfg.sweep_period_ticks = int(v)
	)
	var _tg: HSlider = _slider("Temporal gain (brain D)", 0.5, 60.0, 0.5, cfg.temporal_gain, func(v: float) -> void:
		cfg.temporal_gain = v
	)
	var _ema: HSlider = _slider("EMA half-life (ticks)", 1.0, 90.0, 1.0, cfg.ema_half_life_ticks, func(v: float) -> void:
		cfg.ema_half_life_ticks = v
		sim.refresh_live_params()
	)

	_heading("Field  (rebuild required)")
	var _diff: HSlider = _slider("Diffusivity D", 10.0, 2000.0, 10.0, cfg.diffusivity, func(v: float) -> void:
		cfg.diffusivity = v
	)
	var _decay: HSlider = _slider("Decay rate", 0.005, 0.5, 0.005, cfg.decay_rate, func(v: float) -> void:
		cfg.decay_rate = v
	)
	var _emit: HSlider = _slider("Emission rate", 10.0, 4000.0, 10.0, cfg.emission_rate, func(v: float) -> void:
		cfg.emission_rate = v
	)
	var _sub: HSlider = _slider("Diffusion substeps", 1.0, 8.0, 1.0, float(cfg.diffusion_substeps), func(v: float) -> void:
		cfg.diffusion_substeps = int(v)
	)
	var _pre: HSlider = _slider("Preroll steps", 200.0, 12000.0, 100.0, float(cfg.preroll_steps), func(v: float) -> void:
		cfg.preroll_steps = int(v)
	)
	var _dist: HSlider = _slider("Nest to food distance", 60.0, 700.0, 10.0, 300.0, func(v: float) -> void:
		cfg.food_pos = cfg.nest_pos + Vector2(v, 0.0)
	)

	_heading("Trail  (rebuild required)")
	_option("Steer on", ["food plume", "trail"], cfg.navigate_channel, func(index: int) -> void:
		cfg.navigate_channel = index
	)
	var _tvd: HSlider = _slider("Trail vapour spread", 5.0, 600.0, 5.0, cfg.trail_vapour_diffusivity, func(v: float) -> void:
		cfg.trail_vapour_diffusivity = v
	)
	var _tdd: HSlider = _slider("Trail deposit decay", 0.98, 0.99999, 0.0001, cfg.trail_deposit_decay, func(v: float) -> void:
		cfg.trail_deposit_decay = v
	)
	var _tw: HSlider = _slider("Trail width", 4.0, 40.0, 1.0, cfg.trail_width, func(v: float) -> void:
		cfg.trail_width = v
	)
	var _tgs: HSlider = _slider("Trail gap start (fraction)", 0.0, 1.0, 0.05, cfg.trail_gap_start, func(v: float) -> void:
		cfg.trail_gap_start = v
	)
	var _tge: HSlider = _slider("Trail gap end (fraction)", 0.0, 1.0, 0.05, cfg.trail_gap_end, func(v: float) -> void:
		cfg.trail_gap_end = v
	)

	_heading("Morphology  (rebuild required)")
	var _ang: HSlider = _slider("Antenna angle (deg)", 2.0, 85.0, 1.0, cfg.antenna_angle_deg, func(v: float) -> void:
		cfg.antenna_angle_deg = v
	)
	var _len: HSlider = _slider("Antenna length", 1.0, 20.0, 0.5, cfg.antenna_length, func(v: float) -> void:
		cfg.antenna_length = v
	)
	var _fwd: HSlider = _slider("Centre site forward offset", -6.0, 18.0, 0.5, cfg.centre_forward, func(v: float) -> void:
		cfg.centre_forward = v
	)

	_button("Rebuild plume", func() -> void:
		_rebuild()
	)

	_heading("Sweep")
	_button("Run ODOR_MIN sweep (blocks)", func() -> void:
		_run_sweep()
	)
	_button("Toggle field overlay", func() -> void:
		if view.get("show_field") != null:
			view.set("show_field", not bool(view.get("show_field")))
			view.queue_redraw()
	)


func _heading(text: String) -> void:
	var spacer: Control = Control.new()
	spacer.custom_minimum_size = Vector2(0.0, 10.0)
	_controls.add_child(spacer)
	var label: Label = Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", 14)
	label.add_theme_color_override("font_color", Color(0.55, 0.82, 0.95))
	_controls.add_child(label)


func _slider(text: String, min_v: float, max_v: float, step: float, value: float, changed: Callable) -> HSlider:
	var label: Label = Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", 11)
	_controls.add_child(label)
	var slider: HSlider = HSlider.new()
	slider.min_value = min_v
	slider.max_value = max_v
	slider.step = step
	slider.value = value
	slider.custom_minimum_size = Vector2(PANEL_WIDTH - 40.0, 0.0)
	_controls.add_child(slider)
	var _c: int = slider.value_changed.connect(func(v: float) -> void:
		label.text = "%s: %.3f" % [text, v]
		changed.call(v)
	)
	label.text = "%s: %.3f" % [text, value]
	return slider


func _button(text: String, pressed: Callable) -> Button:
	var button: Button = Button.new()
	button.text = text
	_controls.add_child(button)
	var _c: int = button.pressed.connect(pressed)
	return button


func _option(text: String, items: Array, selected: int, changed: Callable) -> OptionButton:
	var label: Label = Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", 11)
	_controls.add_child(label)
	var option: OptionButton = OptionButton.new()
	for k: int in range(items.size()):
		option.add_item(String(items[k]), k)
	option.select(selected)
	_controls.add_child(option)
	var _c: int = option.item_selected.connect(func(index: int) -> void:
		changed.call(index)
	)
	return option


# --- Lifecycle -------------------------------------------------------------

func _rebuild() -> void:
	_playing = false
	_status.text = "Prerolling %d field steps..." % cfg.preroll_steps
	sim = HarnessSim.new()
	sim.setup(cfg)
	_call_view("attach", sim)
	_reset_view_state()
	_retune_odor_slider()
	_update_status()


func _reset_view_state() -> void:
	if view.get("focus_index") != null:
		view.set("focus_index", -1)
	_call_view("clear_trail")
	view.queue_redraw()


## Anchor the ODOR_MIN slider to the plume that actually exists, so the useful
## range is always under the handle regardless of the emission rate.
func _retune_odor_slider() -> void:
	var lo: float = log(maxf(sim.c_at_nest * 0.001, 1.0e-30)) / log(10.0)
	var hi: float = log(maxf(sim.c_max, 1.0e-20)) / log(10.0)
	_odor_slider.min_value = floor(lo)
	_odor_slider.max_value = ceil(hi)
	var mid: float = log(maxf(sim.c_at_nest, 1.0e-30)) / log(10.0)
	_odor_slider.value = mid
	cfg.odor_min = pow(10.0, mid)
	_odor_value_label.text = "    = %.3e   (%.3f x C at nest)" % [cfg.odor_min, 1.0]
	_call_view("rebuild_field_texture")


func _update_status() -> void:
	var clamped: String = ""
	if sim.effective_diffusivity < cfg.diffusivity - 0.5:
		clamped = "\nD clamped %.0f -> %.0f for stability (brief 7.3)." % [
			cfg.diffusivity, sim.effective_diffusivity,
		]
	var converged: String = ""
	if sim.preroll_convergence > 0.01:
		converged = "\nPreroll NOT converged (%.3f). Raise preroll steps or the plume is still growing." % sim.preroll_convergence
	var degenerate: String = ""
	if sim.sensing.degenerate:
		degenerate = "\nPlane fit is degenerate: the centre site is collinear with the antenna midpoint. No forward gradient exists."
	_status.text = "C at food %.3e / C at nest %.3e  (range %.0fx)\nLength constant %.0f units, nest-food %.0f units.%s%s%s" % [
		sim.c_at_food, sim.c_at_nest,
		sim.c_at_food / maxf(sim.c_at_nest, 1.0e-30),
		sim.length_constant,
		cfg.nest_pos.distance_to(cfg.food_pos),
		clamped, converged, degenerate,
	]


func _process(_delta: float) -> void:
	if _playing and not sim.is_done():
		_advance(SPEED_STEPS[_speed_index])
	_update_readout()


func _advance(ticks: int) -> void:
	for k: int in range(ticks):
		if sim.is_done():
			break
		sim.step()
	_call_view("push_trail_point")
	if not cfg.freeze_field:
		_call_view("rebuild_field_texture")
	view.queue_redraw()


func _update_readout() -> void:
	var lines: PackedStringArray = PackedStringArray()
	lines.append("tick %d / %d      searching %d / %d" % [
		sim.tick, cfg.timeout_ticks, sim.active_count, sim.ant_count,
	])
	lines.append("active field tiles %d" % sim.field.last_active_tiles)
	lines.append("")
	for b: int in range(cfg.brains.size()):
		var row: Dictionary = sim.results_for_brain(cfg.brains[b])
		var secs: float = float(row["median_seconds"])
		var secs_text: String = "--" if secs < 0.0 else "%.2fs" % secs
		lines.append("%-16s %2d/%-2d found   median %s   tortuosity %.2f" % [
			String(row["name"]), int(row["found"]), int(row["total"]),
			secs_text, float(row["mean_tortuosity"]),
		])

	var focus: int = int(view.get("focus_index")) if view.get("focus_index") != null else -1
	if focus >= 0 and focus < sim.ant_count:
		lines.append("")
		lines.append("--- ant %d (%s) ---" % [focus, HarnessSim.BRAIN_NAMES[sim.brain[focus]]])
		lines.append("left %.4f   right %.4f   centre %.4f" % [
			sim.read_left[focus], sim.read_right[focus], sim.read_centre[focus],
		])
		lines.append("bias %.4f   gradient (%.4f, %.4f)" % [
			sim.bias[focus], sim.grad_x[focus], sim.grad_y[focus],
		])
		lines.append("sweep %s   max turn %.0f deg/s   lost for %d ticks" % [
			"right" if sim.sweep_dir[focus] > 0 else "left",
			rad_to_deg(sim.max_turn[focus]), sim.lost_ticks[focus],
		])
		if sim.brain[focus] == HarnessSim.Brain.KLINO_TEMPORAL:
			lines.append("held L %.4f   held R %.4f" % [
				sim.hold_left[focus], sim.hold_right[focus],
			])
	else:
		lines.append("")
		lines.append("Click an ant to inspect its receptor sites.")

	if _last_sweep != "":
		lines.append("")
		lines.append(_last_sweep)
	_readout.text = "\n".join(lines)


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb: InputEventMouseButton = event as InputEventMouseButton
		if mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT:
			var world: Vector2 = view.get_global_mouse_position()
			if world.x < 0.0 or world.y < 0.0:
				return
			var picked: int = int(view.call("pick_ant", world, 14.0))
			view.set("focus_index", picked)
			_call_view("clear_trail")
			view.queue_redraw()
	elif event is InputEventKey:
		var key: InputEventKey = event as InputEventKey
		if key.pressed and key.keycode == KEY_SPACE:
			_playing = not _playing


func _run_sweep() -> void:
	_playing = false
	var sweep_cfg: HarnessConfig = cfg.clone()
	var probe: HarnessSim = HarnessSim.new()
	probe.setup(sweep_cfg)
	var thresholds: PackedFloat32Array = Sweep.auto_thresholds(probe, 9)
	var rows: Array[Dictionary] = Sweep.run(sweep_cfg, thresholds, Callable())
	print(Sweep.to_table(rows, sweep_cfg.brains))
	var report: String = Sweep.window_report(
		rows, HarnessSim.Brain.TROPO, HarnessSim.Brain.TROPO_EMA, 0.20
	)
	print(report)
	print(Sweep.window_report(
		rows, HarnessSim.Brain.TROPO, HarnessSim.Brain.KLINO_TEMPORAL, 0.20
	))
	_last_sweep = report


func _call_view(method: String, arg: Variant = null) -> void:
	if view == null or not view.has_method(method):
		return
	if arg == null:
		var _r0: Variant = view.call(method)
	else:
		var _r1: Variant = view.call(method, arg)
