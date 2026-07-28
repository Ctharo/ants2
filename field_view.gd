extends Node2D

## Debug renderer for the sensing harness.
##
## The most important thing on screen is not the ants. It is the boundary
## between "above ODOR_MIN" and "below ODOR_MIN", drawn as a hard colour break.
## Raising the threshold visibly shrinks the world the ants can perceive, which
## is the entire argument of §6.5 rendered in one image.

const BRAIN_COLOURS: PackedColorArray = PackedColorArray([
	Color(1.0, 0.72, 0.20),   # tropo
	Color(0.30, 0.85, 0.95),  # tropo + sweep
	Color(0.95, 0.45, 0.90),  # tropo + ema
	Color(0.55, 0.95, 0.50),  # klino-temporal
])

const UNDETECTABLE_LOW: Color = Color(0.05, 0.05, 0.07)
const UNDETECTABLE_HIGH: Color = Color(0.16, 0.16, 0.20)
const TRAIL_CAPACITY: int = 600

var sim: HarnessSim = null
var focus_index: int = -1
var show_field: bool = true
var show_sites: bool = true

var _texture: ImageTexture = null
var _pixels: PackedByteArray = PackedByteArray()
var _trail: PackedVector2Array = PackedVector2Array()
var _trail_head: int = 0
var _trail_size: int = 0


func _ready() -> void:
	texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	var _ok: int = _trail.resize(TRAIL_CAPACITY)


func attach(p_sim: HarnessSim) -> void:
	sim = p_sim
	_texture = null
	_pixels = PackedByteArray()
	clear_trail()
	rebuild_field_texture()


func clear_trail() -> void:
	_trail_head = 0
	_trail_size = 0


func push_trail_point() -> void:
	if sim == null or focus_index < 0 or focus_index >= sim.ant_count:
		return
	_trail[_trail_head] = Vector2(sim.pos_x[focus_index], sim.pos_y[focus_index])
	_trail_head = (_trail_head + 1) % TRAIL_CAPACITY
	_trail_size = mini(_trail_size + 1, TRAIL_CAPACITY)


## Rebuild the heatmap. Cheap enough to call whenever ODOR_MIN moves, which is
## what makes the detectability boundary feel like a live control rather than a
## number in a table.
func rebuild_field_texture() -> void:
	if sim == null or sim.field == null:
		return
	var w: int = sim.field.width
	var h: int = sim.field.height
	if _pixels.size() != w * h * 3:
		var _ok: int = _pixels.resize(w * h * 3)

	var floor_value: float = maxf(sim.cfg.odor_min, 1.0e-30)
	var ceiling: float = maxf(sim.c_max, floor_value * 10.0)
	var log_floor: float = log(floor_value)
	var log_span: float = maxf(log(ceiling) - log_floor, 0.0001)

	for y: int in range(h):
		for x: int in range(w):
			var v: float = sim.field.cell_value(sim.cfg.navigate_channel, x, y)
			var col: Color
			if v < floor_value:
				# Below the detection floor: this region is, to an ant, empty.
				# Shaded faintly by magnitude so you can still see the plume the
				# ants cannot.
				var faint: float = 0.0
				if v > 0.0:
					faint = clampf(log(v / floor_value) / 12.0 + 1.0, 0.0, 1.0)
				col = UNDETECTABLE_LOW.lerp(UNDETECTABLE_HIGH, faint)
			else:
				var t: float = clampf((log(v) - log_floor) / log_span, 0.0, 1.0)
				col = _ramp(t)
			var i: int = (y * w + x) * 3
			_pixels[i] = int(col.r * 255.0)
			_pixels[i + 1] = int(col.g * 255.0)
			_pixels[i + 2] = int(col.b * 255.0)

	var img: Image = Image.create_from_data(w, h, false, Image.FORMAT_RGB8, _pixels)
	if _texture == null:
		_texture = ImageTexture.create_from_image(img)
	else:
		_texture.update(img)
	queue_redraw()


func _ramp(t: float) -> Color:
	if t < 0.5:
		return Color(0.10, 0.18, 0.42).lerp(Color(0.15, 0.62, 0.55), t * 2.0)
	return Color(0.15, 0.62, 0.55).lerp(Color(0.98, 0.95, 0.55), (t - 0.5) * 2.0)


func _draw() -> void:
	if sim == null or sim.cfg == null:
		return
	var cfg: HarnessConfig = sim.cfg

	if show_field and _texture != null:
		draw_texture_rect(_texture, Rect2(Vector2.ZERO, cfg.world_size), false)

	draw_rect(Rect2(Vector2.ZERO, cfg.world_size), Color(0.4, 0.4, 0.45), false, 2.0)

	# Ground deposit, drawn on top of the vapour heatmap. This is the layer that
	# never spreads — the sharp line the vapour corridor sits above.
	if cfg.trail_enabled:
		var cs: float = sim.field.cell_size
		for y: int in range(sim.field.height):
			for x: int in range(sim.field.width):
				var d: float = sim.field.deposit_value(HarnessSim.CH_TRAIL, x, y)
				if d <= 0.0:
					continue
				var a: float = clampf(d / maxf(cfg.trail_amount, 0.0001), 0.0, 1.0)
				draw_rect(Rect2(float(x) * cs, float(y) * cs, cs, cs),
					Color(0.95, 0.55, 0.25, 0.20 + 0.55 * a), true)

	# Nest and food.
	draw_circle(cfg.nest_pos, 9.0, Color(0.55, 0.40, 0.25))
	draw_arc(cfg.nest_pos, 9.0, 0.0, TAU, 24, Color(0.9, 0.75, 0.55), 1.5)
	draw_circle(cfg.food_pos, cfg.food_radius, Color(0.35, 0.85, 0.35, 0.85))
	draw_arc(cfg.food_pos, cfg.food_radius + cfg.reach_range, 0.0, TAU, 40, Color(0.4, 1.0, 0.4, 0.5), 1.5)

	# Focus trail.
	if _trail_size > 1:
		var start: int = (_trail_head - _trail_size + TRAIL_CAPACITY) % TRAIL_CAPACITY
		var prev: Vector2 = _trail[start]
		for k: int in range(1, _trail_size):
			var idx: int = (start + k) % TRAIL_CAPACITY
			var cur: Vector2 = _trail[idx]
			var fade: float = float(k) / float(_trail_size)
			draw_line(prev, cur, Color(1.0, 1.0, 1.0, 0.12 + 0.45 * fade), 1.0)
			prev = cur

	# Ants.
	for i: int in range(sim.ant_count):
		var pos: Vector2 = Vector2(sim.pos_x[i], sim.pos_y[i])
		var col: Color = BRAIN_COLOURS[sim.brain[i] % BRAIN_COLOURS.size()]
		if sim.searching[i] == 0:
			draw_circle(pos, 2.0, Color(col.r, col.g, col.b, 0.35))
			continue
		var h: float = sim.heading[i]
		var fwd: Vector2 = Vector2(cos(h), sin(h))
		var side: Vector2 = Vector2(-fwd.y, fwd.x)
		var points: PackedVector2Array = PackedVector2Array([
			pos + fwd * 5.0,
			pos - fwd * 3.0 + side * 2.6,
			pos - fwd * 3.0 - side * 2.6,
		])
		draw_colored_polygon(points, col)
		if sim.brain[i] == HarnessSim.Brain.KLINO_TEMPORAL and sim.lost_ticks[i] == 0:
			draw_arc(pos, 7.0, 0.0, TAU, 12, Color(1.0, 0.35, 0.35, 0.8), 1.0)

	if focus_index >= 0 and focus_index < sim.ant_count:
		_draw_focus(focus_index)


func _draw_focus(i: int) -> void:
	var pos: Vector2 = Vector2(sim.pos_x[i], sim.pos_y[i])
	var h: float = sim.heading[i]
	var cos_h: float = cos(h)
	var sin_h: float = sin(h)

	draw_arc(pos, 12.0, 0.0, TAU, 28, Color(1.0, 1.0, 1.0, 0.9), 1.5)
	draw_line(pos, pos + Vector2(cos_h, sin_h) * 26.0, Color(1.0, 1.0, 1.0, 0.5), 1.0)

	if not show_sites:
		return

	var sites: PackedVector2Array = sim.sensing.site_positions(pos, cos_h, sin_h)
	var readings: PackedFloat32Array = PackedFloat32Array([
		sim.read_left[i], sim.read_right[i], sim.read_centre[i],
	])
	for k: int in range(3):
		var lit: bool = readings[k] > 0.0
		var col: Color = Color(1.0, 0.95, 0.35) if lit else Color(0.35, 0.35, 0.40)
		draw_circle(sites[k], 3.0, col)
		draw_arc(sites[k], 3.0, 0.0, TAU, 12, Color(0, 0, 0, 0.6), 1.0)

	# Local gradient, rotated into world space for display only. The ant itself
	# never sees a world-space vector (§4.10).
	var g: Vector2 = Vector2(sim.grad_x[i], sim.grad_y[i])
	if g.length() > 0.0:
		var world_g: Vector2 = Vector2(
			g.x * cos_h - g.y * sin_h,
			g.x * sin_h + g.y * cos_h
		).normalized() * 34.0
		draw_line(pos, pos + world_g, Color(1.0, 0.4, 0.9), 2.0)
		draw_circle(pos + world_g, 3.0, Color(1.0, 0.4, 0.9))


func pick_ant(world_pos: Vector2, radius: float) -> int:
	if sim == null:
		return -1
	var best: int = -1
	var best_d: float = radius
	for i: int in range(sim.ant_count):
		var d: float = world_pos.distance_to(Vector2(sim.pos_x[i], sim.pos_y[i]))
		if d < best_d:
			best_d = d
			best = i
	return best
