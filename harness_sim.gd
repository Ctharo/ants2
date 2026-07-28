class_name HarnessSim
extends RefCounted

## Render-free simulation core for the sensing harness.
##
## Deliberately contains no node graph, no compiler, no schema. The three brains
## below are hardcoded GDScript standing in for what will later be authored
## behaviour documents. They exist to answer one question: does a detection floor
## open a window where naive klinotaxis fails and a recovery behaviour succeeds?
## If no such window exists, §6.5's argument is wrong and trail-following really
## is a three-node solution.
##
## Ants are indices into parallel packed columns (§3.2). Nothing here extends
## Node, so the whole thing runs headless.

const TICK_DT: float = 1.0 / 60.0
const TICKS_PER_FIELD_STEP: int = 3
const FIELD_DT: float = TICK_DT * float(TICKS_PER_FIELD_STEP)
const CH_FOOD: int = 0
const CH_TRAIL: int = 1
const CHANNEL_COUNT: int = 2

## Four navigation strategies. Draft et al. (2018) separate tropotaxis
## (simultaneous bilateral comparison) from klinotaxis (sequential temporal
## comparison, how antennectomised ants still track), and identify three distinct
## motor modules with different antennal sampling. These are those distinctions
## made testable.
##
## The earlier "casting" brain is gone. It was miscast as a lost-signal recovery
## firing after N idle ticks; the paper's sinusoidal module is a continuous
## on-trail tracking mode where the antennae stay rigid and the body sweeps.
## Re-tested that way it is brain B.
enum Brain {
	TROPO = 0,           ## A: bilateral difference. Two sensors, one instant.
	TROPO_SWEEP = 1,     ## B: A plus a continuous body sweep (sinusoidal module).
	TROPO_EMA = 2,       ## C: A plus EMA smoothing (§4.9 memory node, by hand).
	KLINO_TEMPORAL = 3,  ## D: ONE sensor. Latch the reading at each sweep
						 ##    reversal, steer on the difference between latches.
						 ##    Baseline is the sweep amplitude, not antenna spacing.
}

const BRAIN_NAMES: PackedStringArray = PackedStringArray([
	"tropo", "tropo+sweep", "tropo+ema", "klino-temporal",
])

var cfg: HarnessConfig = null
var field: DiffusionField = null
var sensing: Sensing = null

# --- Ant columns (SoA) ---
var ant_count: int = 0
var pos_x: PackedFloat32Array = PackedFloat32Array()
var pos_y: PackedFloat32Array = PackedFloat32Array()
var heading: PackedFloat32Array = PackedFloat32Array()
var brain: PackedInt32Array = PackedInt32Array()
var searching: PackedInt32Array = PackedInt32Array()
var found_tick: PackedInt32Array = PackedInt32Array()
var path_len: PackedFloat32Array = PackedFloat32Array()
var lost_ticks: PackedInt32Array = PackedInt32Array()
var sweep_dir: PackedInt32Array = PackedInt32Array()
var sweep_phase: PackedInt32Array = PackedInt32Array()
var hold_left: PackedFloat32Array = PackedFloat32Array()
var hold_right: PackedFloat32Array = PackedFloat32Array()
var max_turn: PackedFloat32Array = PackedFloat32Array()
var read_left: PackedFloat32Array = PackedFloat32Array()
var read_right: PackedFloat32Array = PackedFloat32Array()
var read_centre: PackedFloat32Array = PackedFloat32Array()
var bias: PackedFloat32Array = PackedFloat32Array()
var grad_x: PackedFloat32Array = PackedFloat32Array()
var grad_y: PackedFloat32Array = PackedFloat32Array()
var ema_left: PackedFloat32Array = PackedFloat32Array()
var ema_right: PackedFloat32Array = PackedFloat32Array()
var ema_centre: PackedFloat32Array = PackedFloat32Array()

# --- Run state ---
var tick: int = 0
var active_count: int = 0

# --- Plume diagnostics, filled after preroll ---
var effective_diffusivity: float = 0.0
var length_constant: float = 0.0
var c_at_nest: float = 0.0
var c_at_food: float = 0.0
var c_max: float = 0.0
var preroll_convergence: float = 0.0

var _food_cells: PackedInt32Array = PackedInt32Array()
var _trail_cells: PackedInt32Array = PackedInt32Array()
var _ema_alpha: float = 0.0
var _max_turn_rate: float = 0.0
var _sweep_rate: float = 0.0
var _bounds_min: Vector2 = Vector2.ZERO
var _bounds_max: Vector2 = Vector2.ZERO


# --- Setup -----------------------------------------------------------------

## Full build: configures the field, runs the plume to near steady state, then
## spawns ants. Expensive. Anything that only touches receptor or locomotion
## parameters should call refresh_live_params() and respawn_ants() instead.
func setup(config: HarnessConfig) -> void:
	cfg = config
	field = DiffusionField.new()
	sensing = Sensing.new()

	var grid_w: int = int(round(cfg.world_size.x / cfg.cell_size))
	var grid_h: int = int(round(cfg.world_size.y / cfg.cell_size))
	field.configure(grid_w, grid_h, cfg.cell_size, CHANNEL_COUNT)
	field.epsilon = cfg.field_epsilon
	effective_diffusivity = field.set_channel_params(
		CH_FOOD, cfg.diffusivity, cfg.decay_rate, FIELD_DT, cfg.diffusion_substeps
	)
	length_constant = sqrt(effective_diffusivity / maxf(cfg.decay_rate, 1.0e-9))

	sensing.configure(cfg.antenna_angle_deg, cfg.antenna_length, cfg.centre_forward)

	_bounds_min = Vector2(4.0, 4.0)
	_bounds_max = cfg.world_size - Vector2(4.0, 4.0)
	_food_cells = field.build_disc_cells(cfg.food_pos, cfg.food_radius)

	if cfg.trail_enabled:
		var _eff: float = field.set_channel_params(
			CH_TRAIL, cfg.trail_vapour_diffusivity, 0.0, FIELD_DT, cfg.diffusion_substeps
		)
		field.set_vapour_decay(CH_TRAIL, cfg.trail_vapour_decay)
		field.set_deposit_params(CH_TRAIL, cfg.trail_deposit_decay, cfg.trail_evaporation)
		_trail_cells = _build_trail_cells()
		field.emit_deposit(CH_TRAIL, _trail_cells, cfg.trail_amount * float(_trail_cells.size()))

	refresh_live_params()
	_preroll()
	_measure_plume()
	respawn_ants()


## Receptor, locomotion and brain parameters that need no field rebuild.
func refresh_live_params() -> void:
	_max_turn_rate = deg_to_rad(cfg.max_turn_rate_deg)
	_sweep_rate = deg_to_rad(cfg.sweep_rate_deg)
	var hl: float = maxf(cfg.ema_half_life_ticks, 0.001)
	_ema_alpha = 1.0 - pow(0.5, 1.0 / hl)


## Cells along the nest->food line, minus any gap. Laid once as a deposit; the
## vapour above it establishes during preroll and then holds its width.
func _build_trail_cells() -> PackedInt32Array:
	var out: PackedInt32Array = PackedInt32Array()
	var seen: Dictionary = {}
	var span: Vector2 = cfg.food_pos - cfg.nest_pos
	var steps: int = int(span.length() / (cfg.cell_size * 0.5)) + 1
	for k: int in range(steps + 1):
		var t: float = float(k) / float(steps)
		if cfg.trail_gap_end > cfg.trail_gap_start and t >= cfg.trail_gap_start and t <= cfg.trail_gap_end:
			continue
		var point: Vector2 = cfg.nest_pos + span * t
		var disc: PackedInt32Array = field.build_disc_cells(point, cfg.trail_width * 0.5)
		for j: int in range(disc.size()):
			var idx: int = disc[j]
			if not seen.has(idx):
				seen[idx] = true
				out.append(idx)
	return out


func _preroll() -> void:
	var emission: float = cfg.emission_rate * FIELD_DT
	var probe_prev: float = 0.0
	var probe_now: float = 0.0
	for s: int in range(cfg.preroll_steps):
		field.emit(CH_FOOD, _food_cells, emission)
		field.step()
		if s == cfg.preroll_steps - 101:
			probe_prev = field.sample(CH_FOOD, cfg.nest_pos)
		elif s == cfg.preroll_steps - 1:
			probe_now = field.sample(CH_FOOD, cfg.nest_pos)
	# Relative change in nest concentration over the last 100 steps. If this is
	# not small, the plume has not reached the nest yet and every trial is
	# measuring plume growth rather than search.
	if probe_now > 0.0:
		preroll_convergence = absf(probe_now - probe_prev) / probe_now
	else:
		preroll_convergence = 1.0


## Measured on whichever channel the brains actually steer on, so the ODOR_MIN
## slider stays anchored to the signal in use.
func _measure_plume() -> void:
	var ch: int = cfg.navigate_channel
	c_at_nest = field.sample(ch, cfg.nest_pos)
	c_at_food = field.sample(ch, cfg.food_pos)
	c_max = field.max_value(ch)


## Reset every ant to the nest without touching the field. Cheap — this is what
## the ODOR_MIN sweep calls between thresholds.
func respawn_ants() -> void:
	var brain_count: int = cfg.brains.size()
	ant_count = brain_count * cfg.ants_per_brain
	_resize_columns(ant_count)
	tick = 0
	active_count = ant_count

	for b: int in range(brain_count):
		for k: int in range(cfg.ants_per_brain):
			var i: int = b * cfg.ants_per_brain + k
			# Headings are shared across brains so trials are paired: brain A
			# ant k and brain B ant k start identically and any difference in
			# outcome is attributable to the brain, not the draw.
			var base_angle: float = TAU * float(k) / float(cfg.ants_per_brain)
			var jitter: float = Receptor.hash_unit(cfg.world_seed, k, 991) * 0.02
			pos_x[i] = cfg.nest_pos.x
			pos_y[i] = cfg.nest_pos.y
			heading[i] = wrapf(base_angle + jitter, -PI, PI)
			brain[i] = cfg.brains[b]
			searching[i] = 1
			found_tick[i] = -1
			path_len[i] = 0.0
			lost_ticks[i] = 0
			sweep_dir[i] = 1 if (Receptor.hash3(cfg.world_seed, k, 7) & 1) == 0 else -1
			sweep_phase[i] = 0
			hold_left[i] = 0.0
			hold_right[i] = 0.0
			# Per-caste turn rate (§11.2). Falls back to the global stat when the
			# per-brain table is short.
			var turn_deg: float = cfg.max_turn_rate_deg
			if b < cfg.brain_turn_rate_deg.size():
				turn_deg = cfg.brain_turn_rate_deg[b]
			max_turn[i] = deg_to_rad(turn_deg)
			read_left[i] = 0.0
			read_right[i] = 0.0
			read_centre[i] = 0.0
			bias[i] = 0.0
			grad_x[i] = 0.0
			grad_y[i] = 0.0
			ema_left[i] = 0.0
			ema_right[i] = 0.0
			ema_centre[i] = 0.0


func _resize_columns(n: int) -> void:
	var _a: int = pos_x.resize(n)
	var _b: int = pos_y.resize(n)
	var _c: int = heading.resize(n)
	var _d: int = brain.resize(n)
	var _e: int = searching.resize(n)
	var _f: int = found_tick.resize(n)
	var _g: int = path_len.resize(n)
	var _h: int = lost_ticks.resize(n)
	var _i: int = sweep_dir.resize(n)
	var _j: int = sweep_phase.resize(n)
	var _k: int = hold_left.resize(n)
	var _l: int = hold_right.resize(n)
	var _v: int = max_turn.resize(n)
	var _m: int = read_left.resize(n)
	var _n: int = read_right.resize(n)
	var _o: int = read_centre.resize(n)
	var _p: int = bias.resize(n)
	var _q: int = grad_x.resize(n)
	var _r: int = grad_y.resize(n)
	var _s: int = ema_left.resize(n)
	var _t: int = ema_right.resize(n)
	var _u: int = ema_centre.resize(n)


# --- Step ------------------------------------------------------------------

func is_done() -> bool:
	return active_count == 0 or tick >= cfg.timeout_ticks


## One sim tick. Tick order is a cut-down §3.4: field step on cadence, sense,
## decide, integrate, resolve.
func step() -> void:
	tick += 1

	if not cfg.freeze_field and tick % TICKS_PER_FIELD_STEP == 0:
		field.emit(CH_FOOD, _food_cells, cfg.emission_rate * FIELD_DT)
		field.step()

	var success_radius: float = cfg.food_radius + cfg.reach_range
	for i: int in range(ant_count):
		if searching[i] == 0:
			continue

		var h: float = heading[i]
		var cos_h: float = cos(h)
		var sin_h: float = sin(h)
		var pos: Vector2 = Vector2(pos_x[i], pos_y[i])

		# 1. Sample — three sites, raw concentration.
		var raw: Vector3 = sensing.sample_raw(field, cfg.navigate_channel, pos, cos_h, sin_h)

		# 2. Transduce — noise, then detection floor, then curve.
		var rl: float = Receptor.apply_noise(raw.x, cfg.noise_amount, cfg.world_seed, i, tick, 0)
		var rr: float = Receptor.apply_noise(raw.y, cfg.noise_amount, cfg.world_seed, i, tick, 1)
		var rc: float = Receptor.apply_noise(raw.z, cfg.noise_amount, cfg.world_seed, i, tick, 2)
		var l: float = Receptor.respond(rl, cfg.odor_min, cfg.curve, cfg.michaelis_sat)
		var r: float = Receptor.respond(rr, cfg.odor_min, cfg.curve, cfg.michaelis_sat)
		var c: float = Receptor.respond(rc, cfg.odor_min, cfg.curve, cfg.michaelis_sat)
		read_left[i] = l
		read_right[i] = r
		read_centre[i] = c

		var g: Vector2 = sensing.gradient(Vector3(l, r, c))
		grad_x[i] = g.x
		grad_y[i] = g.y

		# 3. Decide.
		var turn_rate: float = _decide(i, l, r, c)

		# 4. Integrate.
		var new_heading: float = wrapf(h + turn_rate * TICK_DT, -PI, PI)
		# Shared leg budget: speed/max_speed + |turn|/max_turn <= 1.
		# This is the differential-drive constraint, not an invented curve — an
		# animal that turns by driving one side harder than the other has exactly
		# this feasible set, and at zero forward speed the sides counter-rotate
		# and it pivots on the spot. Turning is therefore paid for in ground
		# covered, which is what makes the three sampling postures in Draft et al.
		# three operating points on one curve rather than three separate systems.
		var speed: float = cfg.move_speed
		if cfg.speed_turn_coupling:
			speed = cfg.move_speed * (1.0 - absf(turn_rate) / max_turn[i])
		var step_vec: Vector2 = Vector2(cos(new_heading), sin(new_heading)) * (speed * TICK_DT)
		var new_pos: Vector2 = pos + step_vec
		new_pos.x = clampf(new_pos.x, _bounds_min.x, _bounds_max.x)
		new_pos.y = clampf(new_pos.y, _bounds_min.y, _bounds_max.y)
		path_len[i] = path_len[i] + new_pos.distance_to(pos)
		heading[i] = new_heading
		pos_x[i] = new_pos.x
		pos_y[i] = new_pos.y

		# 5. Resolve.
		if new_pos.distance_to(cfg.food_pos) <= success_radius:
			searching[i] = 0
			found_tick[i] = tick
			active_count -= 1


## Returns a turn rate in radians per second, already clamped to this ant's
## caste turn rate. Clamping the TOTAL is essential: a brain that adds a sweep
## on top of a steering term would otherwise get free turn authority the others
## do not have, and the comparison between strategies would be meaningless.
func _decide(i: int, l: float, r: float, c: float) -> float:
	var kind: int = brain[i]
	var cap: float = max_turn[i]

	# Body sweep alternator, shared by brains B and D. Square wave: flip the
	# turn direction every sweep_period_ticks.
	sweep_phase[i] = sweep_phase[i] + 1
	var flipped: bool = sweep_phase[i] >= cfg.sweep_period_ticks
	if flipped:
		sweep_phase[i] = 0
		sweep_dir[i] = -sweep_dir[i]
	var sweep: float = float(sweep_dir[i]) * _sweep_rate

	var detected: bool = l > 0.0 or r > 0.0 or c > 0.0
	var turn: float = 0.0

	match kind:
		Brain.TROPO:
			lost_ticks[i] = 0 if detected else lost_ticks[i] + 1
			bias[i] = r - l
			turn = clampf(cfg.klino_gain * bias[i], -1.0, 1.0) * cap if detected else 0.0

		Brain.TROPO_SWEEP:
			lost_ticks[i] = 0 if detected else lost_ticks[i] + 1
			bias[i] = r - l
			var steer: float = clampf(cfg.klino_gain * bias[i], -1.0, 1.0) * cap
			turn = (steer + sweep) if detected else sweep

		Brain.TROPO_EMA:
			ema_left[i] = ema_left[i] + _ema_alpha * (l - ema_left[i])
			ema_right[i] = ema_right[i] + _ema_alpha * (r - ema_right[i])
			ema_centre[i] = ema_centre[i] + _ema_alpha * (c - ema_centre[i])
			var ema_sum: float = ema_left[i] + ema_right[i] + ema_centre[i]
			var has_signal: bool = detected or ema_sum > cfg.ema_signal_floor
			lost_ticks[i] = 0 if has_signal else lost_ticks[i] + 1
			bias[i] = ema_right[i] - ema_left[i]
			turn = clampf(cfg.klino_gain * bias[i], -1.0, 1.0) * cap if has_signal else 0.0

		Brain.KLINO_TEMPORAL:
			# ONE sensor. Latch its reading at each sweep reversal — that is the
			# reading taken at the extreme of the swing — and steer on the
			# difference between the two latches. This is `hold_value` gated by
			# the alternator plus a compare, and it is a genuine second solution
			# to the same problem: the sampling baseline is the sweep amplitude
			# rather than the antenna spacing.
			#
			# Do NOT smooth the input. An EMA whose half-life is comparable to
			# the sweep period averages across the swing and collapses the very
			# difference the latches exist to measure — measured 100% -> 4%.
			# Memory nodes are strategy-dependent, not universally good.
			lost_ticks[i] = 0 if c > 0.0 else lost_ticks[i] + 1
			if flipped:
				# sweep_dir has already flipped, so its new sign tells us which
				# extreme we just left.
				if sweep_dir[i] > 0:
					hold_left[i] = c
				else:
					hold_right[i] = c
			var seen: bool = hold_left[i] > 0.0 or hold_right[i] > 0.0
			bias[i] = hold_right[i] - hold_left[i]
			var corr: float = clampf(cfg.temporal_gain * bias[i], -1.0, 1.0) * cap
			turn = sweep + (corr if seen else 0.0)

	return clampf(turn, -cap, cap)


# --- Results ---------------------------------------------------------------

func run_to_completion() -> void:
	while not is_done():
		step()


func results_for_brain(kind: int) -> Dictionary:
	var times: PackedInt32Array = PackedInt32Array()
	var total: int = 0
	var paths: PackedFloat32Array = PackedFloat32Array()
	for i: int in range(ant_count):
		if brain[i] != kind:
			continue
		total += 1
		if found_tick[i] >= 0:
			times.append(found_tick[i])
			paths.append(path_len[i])
	times.sort()
	var straight: float = cfg.nest_pos.distance_to(cfg.food_pos)
	var median_ticks: int = -1
	if not times.is_empty():
		median_ticks = times[times.size() / 2]
	var mean_tortuosity: float = 0.0
	if not paths.is_empty():
		var sum_t: float = 0.0
		for k: int in range(paths.size()):
			sum_t += paths[k] / maxf(straight, 1.0)
		mean_tortuosity = sum_t / float(paths.size())
	return {
		"brain": kind,
		"name": BRAIN_NAMES[kind],
		"found": times.size(),
		"total": total,
		"success_rate": float(times.size()) / float(maxi(total, 1)),
		"median_ticks": median_ticks,
		"median_seconds": -1.0 if median_ticks < 0 else float(median_ticks) * TICK_DT,
		"mean_tortuosity": mean_tortuosity,
	}
