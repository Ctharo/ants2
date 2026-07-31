class_name BehaviourVM
extends RefCounted

## Executes a compiled program (§3.4 step 5).
##
## ONE pass per ant produces all output sets. The slot array is shared
## scratch reused across ants; only timing and memory state is per-ant and
## persistent. Slots [0, hoisted_count) are colony-scope and are evaluated once
## per tick by `evaluate_colony()` before any ant runs — they are never
## recomputed, which is where §8.4's saving actually lands.
##
## §4.5's exactly-once guarantee needs no runtime cache here: it falls out of the
## flat topological ordering, because each slot is written exactly once per tick
## in dependency order and every reference to a deduplicated subtree points at
## the same slot.

const DT: float = SimTime.DT
const TRUTHY: float = 0.000001

var prog: BehaviourProgram = null

# Shared per-tick scratch, indexed by slot.
var slot_x: PackedFloat32Array = PackedFloat32Array()
var slot_y: PackedFloat32Array = PackedFloat32Array()
var slot_def: PackedByteArray = PackedByteArray()

# Variable values for the ant currently being evaluated. Filled sparsely — only
# the keys the program actually reads (§8.6).
var var_x: PackedFloat32Array = PackedFloat32Array()
var var_y: PackedFloat32Array = PackedFloat32Array()
var var_def: PackedByteArray = PackedByteArray()

# Per-ant persistent state, ant_index * prog.state_total + offset.
var state: PackedFloat32Array = PackedFloat32Array()

# Outputs of the last evaluate_ant call.
var selected_rule: int = -1
var selected_action: int = 0
var action_param_a: Vector2 = Vector2.ZERO
var action_param_b: Vector2 = Vector2.ZERO
var emitter_rate: PackedFloat32Array = PackedFloat32Array()
var posture_value: PackedFloat32Array = PackedFloat32Array()
## Sum of every active influence's (direction * weight) this tick. Parallel and
## additive, unlike `selected_rule` — see "How movement actually works" in the
## design doc. Vector2.ZERO if no influence had both a defined direction and a
## defined weight; that is the "no clue" case, not a request to hold zero pull.
var movement: Vector2 = Vector2.ZERO

var _ant_count: int = 0


func setup(program: BehaviourProgram, ant_count: int) -> void:
	prog = program
	_ant_count = ant_count
	var n: int = prog.slot_count()
	var _a: int = slot_x.resize(n)
	var _b: int = slot_y.resize(n)
	var _c: int = slot_def.resize(n)
	var _d: int = var_x.resize(prog.var_keys.size())
	var _e: int = var_y.resize(prog.var_keys.size())
	var _f: int = var_def.resize(prog.var_keys.size())
	var _g: int = emitter_rate.resize(prog.emitter_channel.size())
	var _h: int = posture_value.resize(prog.posture_output.size())
	# Timing state is runtime-only and never serialised — a document loaded from
	# disk starts with every timer at zero (§4.8).
	var _i: int = state.resize(ant_count * prog.state_total)
	state.fill(0.0)
	slot_x.fill(0.0)
	slot_y.fill(0.0)
	slot_def.fill(0)


## Colony-hoisted subtrees. Call once per tick, before any ant.
func evaluate_colony() -> void:
	for slot: int in range(prog.hoisted_count):
		_eval_slot(slot, -1)


func evaluate_ant(ant_index: int) -> void:
	for slot: int in range(prog.hoisted_count, prog.slot_count()):
		_eval_slot(slot, ant_index)

	selected_rule = -1
	selected_action = 0
	action_param_a = Vector2.ZERO
	action_param_b = Vector2.ZERO
	# Ordered list, first match wins (§5.7). Early-out on the first true
	# condition is the whole reason arbitration is a list and not a scoring pass.
	for r: int in range(prog.rule_condition_slot.size()):
		var cs: int = prog.rule_condition_slot[r]
		if cs < 0 or slot_def[cs] == 0:
			continue
		if absf(slot_x[cs]) > TRUTHY:
			selected_rule = r
			selected_action = prog.rule_action[r]
			action_param_a = _slot_vec(prog.rule_param_a[r])
			action_param_b = _slot_vec(prog.rule_param_b[r])
			break

	# Emitters run alongside whatever exclusive action was selected — emission is
	# a gland, not a behaviour (§5.1).
	for e: int in range(prog.emitter_condition_slot.size()):
		var ec: int = prog.emitter_condition_slot[e]
		var on: bool = ec >= 0 and slot_def[ec] == 1 and absf(slot_x[ec]) > TRUTHY
		var rs: int = prog.emitter_rate_slot[e]
		emitter_rate[e] = slot_x[rs] if (on and rs >= 0 and slot_def[rs] == 1) else 0.0

	for p: int in range(prog.posture_slot.size()):
		var ps: int = prog.posture_slot[p]
		posture_value[p] = slot_x[ps] if (ps >= 0 and slot_def[ps] == 1) else 0.0

	# Movement influences: parallel, weighted, summed — never exclusive and
	# never first-match. A thrashing resultant, because two influences fight
	# every tick, is a real physically-costed outcome (paid for through the
	# sim's shared speed/turn budget), not something arbitrated away here.
	# An influence with an undefined direction or an undefined weight drops out
	# of the sum entirely rather than contributing zero — same "undefined
	# propagates, never substitutes a default" rule as everywhere else in this
	# VM (§4.4). An ant with no home trail truly has no home vector; it does
	# not have a home vector of length zero that happens not to move it.
	movement = Vector2.ZERO
	for k: int in range(prog.influence_direction_slot.size()):
		var ds: int = prog.influence_direction_slot[k]
		var ws: int = prog.influence_weight_slot[k]
		if ds < 0 or ws < 0 or slot_def[ds] == 0 or slot_def[ws] == 0:
			continue
		movement += Vector2(slot_x[ds], slot_y[ds]) * slot_x[ws]


func _slot_vec(slot: int) -> Vector2:
	if slot < 0 or slot_def[slot] == 0:
		return Vector2.ZERO
	return Vector2(slot_x[slot], slot_y[slot])


func _eval_slot(slot: int, ant: int) -> void:
	var op: int = prog.op[slot]
	var base: int = prog.operand_start[slot]
	var count: int = prog.operand_count[slot]

	if op == Opcodes.Op.LITERAL or op == Opcodes.Op.VEC_CONST:
		slot_x[slot] = prog.param_x[slot]
		slot_y[slot] = prog.param_y[slot]
		slot_def[slot] = 1
		return

	if op == Opcodes.Op.PROPERTY:
		var v: int = prog.param_i[slot]
		slot_x[slot] = var_x[v]
		slot_y[slot] = var_y[v]
		slot_def[slot] = var_def[v]
		return

	# Undefined propagates to every ancestor rather than substituting a default
	# (§4.4). A degenerate gradient — antennae pulled together so the plane fit
	# collapses (§6.4) — is the main way this fires at runtime.
	var all_defined: bool = true
	for k: int in range(count):
		if slot_def[prog.operands[base + k]] == 0:
			all_defined = false
			break
	if not all_defined and not Opcodes.is_stateful(op):
		slot_def[slot] = 0
		return

	if Opcodes.is_timing(op):
		_eval_timing(slot, op, base, count, ant, all_defined)
		return
	if Opcodes.is_memory(op):
		_eval_memory(slot, op, base, count, ant, all_defined)
		return

	_eval_pure(slot, op, base, count)


func _eval_pure(slot: int, op: int, base: int, count: int) -> void:
	slot_def[slot] = 1
	match op:
		Opcodes.Op.AND:
			var all_true: bool = true
			for k: int in range(count):
				if absf(slot_x[prog.operands[base + k]]) <= TRUTHY:
					all_true = false
			slot_x[slot] = 1.0 if all_true else 0.0
		Opcodes.Op.OR:
			var any_true: bool = false
			for k: int in range(count):
				if absf(slot_x[prog.operands[base + k]]) > TRUTHY:
					any_true = true
			slot_x[slot] = 1.0 if any_true else 0.0
		Opcodes.Op.NOT:
			slot_x[slot] = 0.0 if absf(slot_x[prog.operands[base]]) > TRUTHY else 1.0
		Opcodes.Op.XOR:
			var odd: int = 0
			for k: int in range(count):
				if absf(slot_x[prog.operands[base + k]]) > TRUTHY:
					odd += 1
			slot_x[slot] = 1.0 if odd % 2 == 1 else 0.0
		Opcodes.Op.LT:
			slot_x[slot] = 1.0 if slot_x[prog.operands[base]] < slot_x[prog.operands[base + 1]] else 0.0
		Opcodes.Op.GT:
			slot_x[slot] = 1.0 if slot_x[prog.operands[base]] > slot_x[prog.operands[base + 1]] else 0.0
		Opcodes.Op.LE:
			slot_x[slot] = 1.0 if slot_x[prog.operands[base]] <= slot_x[prog.operands[base + 1]] else 0.0
		Opcodes.Op.GE:
			slot_x[slot] = 1.0 if slot_x[prog.operands[base]] >= slot_x[prog.operands[base + 1]] else 0.0
		Opcodes.Op.EQ:
			# Approximate, not bit equality. A player writing `energy == 50` in a
			# simulation that integrates energy every tick should not be
			# silently betrayed (§4.7).
			slot_x[slot] = 1.0 if is_equal_approx(slot_x[prog.operands[base]], slot_x[prog.operands[base + 1]]) else 0.0
		Opcodes.Op.NE:
			slot_x[slot] = 0.0 if is_equal_approx(slot_x[prog.operands[base]], slot_x[prog.operands[base + 1]]) else 1.0
		Opcodes.Op.FROM_ANGLE:
			var a: float = deg_to_rad(slot_x[prog.operands[base]])
			slot_x[slot] = cos(a)
			slot_y[slot] = sin(a)
		Opcodes.Op.VADD:
			slot_x[slot] = slot_x[prog.operands[base]] + slot_x[prog.operands[base + 1]]
			slot_y[slot] = slot_y[prog.operands[base]] + slot_y[prog.operands[base + 1]]
		Opcodes.Op.VSUB:
			slot_x[slot] = slot_x[prog.operands[base]] - slot_x[prog.operands[base + 1]]
			slot_y[slot] = slot_y[prog.operands[base]] - slot_y[prog.operands[base + 1]]
		Opcodes.Op.VSCALE:
			var s: float = slot_x[prog.operands[base + 1]]
			slot_x[slot] = slot_x[prog.operands[base]] * s
			slot_y[slot] = slot_y[prog.operands[base]] * s
		Opcodes.Op.VROTATE:
			var rv: Vector2 = Vector2(slot_x[prog.operands[base]], slot_y[prog.operands[base]])
			var rr: Vector2 = rv.rotated(deg_to_rad(slot_x[prog.operands[base + 1]]))
			slot_x[slot] = rr.x
			slot_y[slot] = rr.y
		Opcodes.Op.VNORMALIZE:
			var nv: Vector2 = Vector2(slot_x[prog.operands[base]], slot_y[prog.operands[base]])
			# Zero stays zero, which keeps `length(direction) > 0` an honest
			# emptiness test (§4.10, §4.11).
			var nn: Vector2 = nv.normalized() if nv.length() > 0.0 else Vector2.ZERO
			slot_x[slot] = nn.x
			slot_y[slot] = nn.y
		Opcodes.Op.VLENGTH:
			slot_x[slot] = Vector2(slot_x[prog.operands[base]], slot_y[prog.operands[base]]).length()
		Opcodes.Op.VANGLE:
			slot_x[slot] = rad_to_deg(Vector2(slot_x[prog.operands[base]], slot_y[prog.operands[base]]).angle())
		Opcodes.Op.VDOT:
			slot_x[slot] = slot_x[prog.operands[base]] * slot_x[prog.operands[base + 1]] \
				+ slot_y[prog.operands[base]] * slot_y[prog.operands[base + 1]]
		# Scalar arithmetic — the counterpart to the vector ops above. Divide by
		# zero resolves to 0.0, not inf/nan, matching the compile-time fold in
		# BehaviourCompiler so a weight function behaves identically whether or
		# not its inputs happened to be constant.
		Opcodes.Op.ADD:
			slot_x[slot] = slot_x[prog.operands[base]] + slot_x[prog.operands[base + 1]]
		Opcodes.Op.SUB:
			slot_x[slot] = slot_x[prog.operands[base]] - slot_x[prog.operands[base + 1]]
		Opcodes.Op.MUL:
			slot_x[slot] = slot_x[prog.operands[base]] * slot_x[prog.operands[base + 1]]
		Opcodes.Op.DIV:
			var divisor: float = slot_x[prog.operands[base + 1]]
			slot_x[slot] = (slot_x[prog.operands[base]] / divisor) if divisor != 0.0 else 0.0
		Opcodes.Op.CLAMP:
			slot_x[slot] = clampf(
				slot_x[prog.operands[base]],
				slot_x[prog.operands[base + 1]],
				slot_x[prog.operands[base + 2]],
			)
		Opcodes.Op.LERP:
			slot_x[slot] = lerpf(
				slot_x[prog.operands[base]],
				slot_x[prog.operands[base + 1]],
				slot_x[prog.operands[base + 2]],
			)
		Opcodes.Op.NEG:
			slot_x[slot] = -slot_x[prog.operands[base]]
		_:
			slot_def[slot] = 0


func _state_base(slot: int, ant: int) -> int:
	return ant * prog.state_total + prog.state_offset[slot]


func _eval_timing(slot: int, op: int, base: int, count: int, ant: int, defined: bool) -> void:
	var sb: int = _state_base(slot, ant)
	var input: bool = defined and absf(slot_x[prog.operands[base]]) > TRUTHY
	var reset: bool = count > 1 and slot_def[prog.operands[base + 1]] == 1 \
		and absf(slot_x[prog.operands[base + 1]]) > TRUTHY
	# Integer tick counts, never accumulated seconds — see the compiler.
	var dur: int = prog.param_i[slot]
	var out: bool = false

	match op:
		Opcodes.Op.DELAY:
			var t: int = int(state[sb]) + 1 if input else 0
			if reset:
				t = 0
			state[sb] = float(t)
			out = input and t >= dur
		Opcodes.Op.HOLD:
			var rem: int = int(state[sb])
			if input:
				rem = dur
			else:
				rem = maxi(0, rem - 1)
			if reset:
				rem = 0
			state[sb] = float(rem)
			out = input or rem > 0
		Opcodes.Op.PULSE:
			var timer: int = int(state[sb])
			var firing: bool = state[sb + 1] > 0.5
			var prev: bool = state[sb + 2] > 0.5
			if input and not prev and not firing:
				firing = true
				timer = dur
			if firing:
				timer -= 1
				if timer <= 0:
					firing = false
			if reset:
				firing = false
				timer = 0
			state[sb] = float(timer)
			state[sb + 1] = 1.0 if firing else 0.0
			state[sb + 2] = 1.0 if input else 0.0
			out = firing
		Opcodes.Op.COOLDOWN:
			var cd: int = maxi(0, int(state[sb]) - 1)
			if reset:
				cd = 0
			if input and cd <= 0:
				out = true
				cd = dur
			state[sb] = float(cd)
		Opcodes.Op.LATCH:
			var latched: bool = state[sb] > 0.5
			if input:
				latched = true
			if reset:
				latched = false
			state[sb] = 1.0 if latched else 0.0
			out = latched

	slot_x[slot] = 1.0 if out else 0.0
	slot_def[slot] = 1


func _eval_memory(slot: int, op: int, base: int, count: int, ant: int, defined: bool) -> void:
	var sb: int = _state_base(slot, ant)
	var in_slot: int = prog.operands[base]
	var ix: float = slot_x[in_slot]
	var iy: float = slot_y[in_slot]

	match op:
		Opcodes.Op.EMA:
			# FIX: the original had `alpha` declared twice in this scope (once
			# from a leftover `param_x` read, once from the half-life formula) —
			# a GDScript compile error, not a runtime bug. Only the half-life
			# form is needed.
			var half_life: float = maxf(prog.param_x[slot], 0.0001)
			var alpha: float = 1.0 - pow(0.5, DT / half_life)
			if state[sb + 2] < 0.5:
				state[sb] = ix
				state[sb + 1] = iy
				state[sb + 2] = 1.0
			else:
				state[sb] += alpha * (ix - state[sb])
				state[sb + 1] += alpha * (iy - state[sb + 1])
			slot_x[slot] = state[sb]
			slot_y[slot] = state[sb + 1]
			slot_def[slot] = 1
		Opcodes.Op.DELTA:
			if state[sb + 2] < 0.5:
				slot_x[slot] = 0.0
				slot_y[slot] = 0.0
			else:
				slot_x[slot] = ix - state[sb]
				slot_y[slot] = iy - state[sb + 1]
			state[sb] = ix
			state[sb + 1] = iy
			state[sb + 2] = 1.0
			slot_def[slot] = 1
		Opcodes.Op.HOLD_VALUE:
			var gate: bool = count > 1 and slot_def[prog.operands[base + 1]] == 1 \
				and absf(slot_x[prog.operands[base + 1]]) > TRUTHY
			var prev_gate: bool = state[sb + 2] > 0.5
			# Latches on the RISING edge. This plus a sweep alternator is the
			# whole basis of the sequential-sampling strategy (§6.6) — without
			# rising-edge semantics the latch tracks rather than samples.
			if gate and not prev_gate:
				state[sb] = ix
				state[sb + 1] = iy
			state[sb + 2] = 1.0 if gate else 0.0
			slot_x[slot] = state[sb]
			slot_y[slot] = state[sb + 1]
			slot_def[slot] = 1
		Opcodes.Op.PREVIOUS:
			var n: int = maxi(1, prog.param_i[slot])
			var ring: int = sb + 3
			var head: int = int(state[sb])
			var filled: float = state[sb + 1]
			var read: int = (head + 1) % n
			if filled > 0.5:
				slot_x[slot] = state[ring + read * 2]
				slot_y[slot] = state[ring + read * 2 + 1]
			else:
				slot_x[slot] = ix
				slot_y[slot] = iy
			state[ring + head * 2] = ix
			state[ring + head * 2 + 1] = iy
			head = (head + 1) % n
			state[sb] = float(head)
			if head == 0:
				state[sb + 1] = 1.0
			slot_def[slot] = 1
		Opcodes.Op.MIN_OVER, Opcodes.Op.MAX_OVER:
			var w: int = maxi(1, prog.param_i[slot])
			var wring: int = sb + 3
			var whead: int = int(state[sb])
			var wfilled: int = int(state[sb + 1])
			state[wring + whead] = ix
			whead = (whead + 1) % w
			wfilled = mini(wfilled + 1, w)
			state[sb] = float(whead)
			state[sb + 1] = float(wfilled)
			var best: float = state[wring]
			for k: int in range(1, wfilled):
				var v: float = state[wring + k]
				if (op == Opcodes.Op.MIN_OVER and v < best) or (op == Opcodes.Op.MAX_OVER and v > best):
					best = v
			slot_x[slot] = best
			slot_y[slot] = 0.0
			slot_def[slot] = 1
		_:
			slot_def[slot] = 0
