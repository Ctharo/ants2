class_name BehaviourCompiler
extends RefCounted

## Editor tree -> flat program (§8.1, §8.2, §8.4).
##
## What this does, in the order it matters:
##   1. Type-checks. A node that cannot produce an answer is a COMPILE ERROR, not
##      a warning (§4.4) — a rule that can never fire wastes the player's time.
##   2. Constant-folds literals away so they cost nothing at runtime.
##   3. Hash-conses identical subtrees to one slot (§8.2). This is what makes
##      §4.5's exactly-once guarantee fall out of the ordering rather than
##      needing a runtime cache.
##   4. Computes a dependency mask per slot and hoists colony-scope subtrees to
##      the front so they run once per colony (§8.4).
##   5. Allocates per-ant state for timing and memory nodes.
##   6. Resolves every name to an integer slot. The runtime never sees a string.
##
## Diagnostics come out of the same pass, including the timescale check that
## finding 14 in the harness README argues for.

const TICKS_PER_SECOND: float = SimTime.TICKS_PER_SECOND
const WINDOW_CAP_TICKS: int = 240

enum Posture { SPLAY = 0, REACH = 1, SKEW = 2 }

var _reg: VarRegistry = null
var _prog: BehaviourProgram = null
var _hash_to_slot: Dictionary = {}
var _var_slot: Dictionary = {}
var _movement_speed: float = 40.0

# Per-slot scratch, parallel to the emitted order.
var _const_x: PackedFloat32Array = PackedFloat32Array()
var _const_y: PackedFloat32Array = PackedFloat32Array()
var _is_const: PackedByteArray = PackedByteArray()
var _stateful_below: PackedByteArray = PackedByteArray()


## `rules` is an Array of {condition: NodeData, action: int,
## param_a: NodeData|null, param_b: NodeData|null}.
## `emitters` is an Array of {condition: NodeData, channel: int, rate: NodeData}.
## `posture` is an Array of {output: int, value: NodeData}.
## `influences` is an Array of {direction: NodeData, weight: NodeData}. Parallel
## and summed, never exclusive — an ant's movement is whatever these vectors add
## up to, not a choice between them (design doc, "How movement actually works").
func compile(
	registry: VarRegistry,
	rules: Array,
	emitters: Array,
	posture: Array,
	movement_speed: float = 40.0,
	influences: Array = []
) -> BehaviourProgram:
	_reg = registry
	_prog = BehaviourProgram.new()
	_hash_to_slot = {}
	_var_slot = {}
	_movement_speed = movement_speed
	_const_x = PackedFloat32Array()
	_const_y = PackedFloat32Array()
	_is_const = PackedByteArray()
	_stateful_below = PackedByteArray()

	for rule: Dictionary in rules:
		var cond: NodeData = rule.get("condition") as NodeData
		var slot: int = _emit_typed(cond, Opcodes.VType.BOOL, "rule condition")
		_prog.rule_condition_slot.append(slot)
		_prog.rule_action.append(int(rule.get("action", 0)))
		_prog.rule_param_a.append(_emit_optional(rule.get("param_a")))
		_prog.rule_param_b.append(_emit_optional(rule.get("param_b")))

	for em: Dictionary in emitters:
		var cond2: NodeData = em.get("condition") as NodeData
		_prog.emitter_condition_slot.append(_emit_typed(cond2, Opcodes.VType.BOOL, "emitter condition"))
		_prog.emitter_channel.append(int(em.get("channel", 0)))
		_prog.emitter_rate_slot.append(_emit_typed(em.get("rate") as NodeData, Opcodes.VType.FLOAT, "emitter rate"))

	for po: Dictionary in posture:
		var out_id: int = int(po.get("output", 0))
		_prog.posture_output.append(out_id)
		_prog.posture_slot.append(_emit_typed(po.get("value") as NodeData, Opcodes.VType.FLOAT, "posture output"))
		if out_id == Posture.SKEW:
			# An unwired skew output means constant zero means symmetric, which
			# keeps the gradient solve at two precomputed reciprocals. Driving it
			# forces the full 3x3 inverse per ant per tick (§5.6, §6.4).
			_prog.antenna_symmetric = false

	for inf: Dictionary in influences:
		# Direction and weight are emitted and type-checked independently, then
		# joined only by list position — an influence with a broken weight still
		# reports its own error and does not block the direction from compiling,
		# same as a rule's param_a failing does not block its condition.
		var dir_slot: int = _emit_typed(inf.get("direction") as NodeData, Opcodes.VType.VECTOR, "influence direction")
		var weight_slot: int = _emit_typed(inf.get("weight") as NodeData, Opcodes.VType.FLOAT, "influence weight")
		_prog.influence_direction_slot.append(dir_slot)
		_prog.influence_weight_slot.append(weight_slot)

	_allocate_state()
	_hoist()
	_finalise_diagnostics()
	return _prog


# --- Emission ---------------------------------------------------------------

func _emit_optional(node: Variant) -> int:
	if node == null:
		return -1
	return _emit(node as NodeData)


func _emit_typed(node: NodeData, want: int, role: String) -> int:
	if node == null:
		_prog.errors.append("%s is not wired" % role)
		return -1
	var slot: int = _emit(node)
	if slot < 0:
		return -1
	var got: int = _prog.slot_type[slot]
	if want == Opcodes.VType.VECTOR and got != Opcodes.VType.VECTOR:
		_prog.errors.append("%s expects a vector, got %s" % [role, _type_name(got)])
	elif want != Opcodes.VType.VECTOR and got == Opcodes.VType.VECTOR:
		# Vectors have no ordering and no meaningful truthiness (§4.3). Take a
		# length or an angle first rather than coercing silently.
		_prog.errors.append("%s cannot take a vector — use length or angle first" % role)
	return slot


func _emit(node: NodeData) -> int:
	_prog.nodes_in += 1

	var key: String = node.structural_hash()
	if _hash_to_slot.has(key):
		_prog.dedup_saved += 1
		return int(_hash_to_slot[key])

	var child_slots: PackedInt32Array = PackedInt32Array()
	for child: NodeData in node.children:
		var cs: int = _emit(child)
		if cs < 0:
			return -1
		child_slots.append(cs)

	if not _check_arity(node, child_slots.size()):
		return -1
	if not _check_types(node, child_slots):
		return -1

	var folded: int = _try_fold(node, child_slots)
	if folded >= 0:
		_hash_to_slot[key] = folded
		return folded

	var slot: int = _append_slot(node, child_slots)
	_hash_to_slot[key] = slot
	return slot


func _check_arity(node: NodeData, n: int) -> bool:
	var info: Dictionary = Opcodes.info(node.op)
	if info.is_empty():
		_prog.errors.append("unknown op on %s" % node.describe())
		return false
	var lo: int = int(info["min"])
	var hi: int = int(info["max"])
	if n < lo or (hi != Opcodes.ARITY_VARIADIC and n > hi):
		# An empty `and` is undefined, not vacuously true (§4.6).
		_prog.errors.append("%s takes %s inputs, got %d" % [
			node.describe(),
			str(lo) if hi == lo else ("%d+" % lo if hi == Opcodes.ARITY_VARIADIC else "%d-%d" % [lo, hi]),
			n,
		])
		return false
	return true


func _check_types(node: NodeData, kids: PackedInt32Array) -> bool:
	var op: int = node.op

	if op == Opcodes.Op.PROPERTY:
		var resolved: String = _reg.resolve(node.var_key)
		if resolved == "":
			# Unknown variables fail loudly and block the run (§8.6).
			_prog.errors.append("unknown variable '%s'" % node.var_key)
			return false
		return true

	for i: int in range(kids.size()):
		var t: int = _prog.slot_type[kids[i]]
		var vector_ok: bool = _vector_input_allowed(op, i)
		if t == Opcodes.VType.VECTOR and not vector_ok:
			_prog.errors.append("%s: input %d is a vector — take a length or angle first" % [
				node.describe(), i,
			])
			return false
		if t != Opcodes.VType.VECTOR and _vector_input_required(op, i):
			_prog.errors.append("%s: input %d must be a vector" % [node.describe(), i])
			return false
	return true


func _vector_input_allowed(op: int, index: int) -> bool:
	if Opcodes.is_memory(op):
		return index == 0
	match op:
		Opcodes.Op.VADD, Opcodes.Op.VSUB, Opcodes.Op.VDOT:
			return true
		Opcodes.Op.VSCALE, Opcodes.Op.VROTATE:
			return index == 0
		Opcodes.Op.VNORMALIZE, Opcodes.Op.VLENGTH, Opcodes.Op.VANGLE:
			return true
	# ADD/SUB/MUL/DIV/CLAMP/LERP/NEG are not listed here, so they fall through
	# to false — a vector into any scalar-arithmetic input is a compile error,
	# same as it would be into a comparison (§4.3).
	return false


func _vector_input_required(op: int, index: int) -> bool:
	match op:
		Opcodes.Op.VADD, Opcodes.Op.VSUB, Opcodes.Op.VDOT:
			return true
		Opcodes.Op.VSCALE, Opcodes.Op.VROTATE:
			return index == 0
		Opcodes.Op.VNORMALIZE, Opcodes.Op.VLENGTH, Opcodes.Op.VANGLE:
			return true
	return false


## Fold a subtree whose inputs are all compile-time constants. Never folds a
## stateful op — those must advance every tick regardless of their input.
func _try_fold(node: NodeData, kids: PackedInt32Array) -> int:
	if Opcodes.is_stateful(node.op) or node.op == Opcodes.Op.PROPERTY:
		return -1
	for k: int in kids:
		if _is_const[k] == 0:
			return -1

	var xs: PackedFloat32Array = PackedFloat32Array()
	var ys: PackedFloat32Array = PackedFloat32Array()
	for k: int in kids:
		xs.append(_const_x[k])
		ys.append(_const_y[k])

	var out: Vector2 = Vector2.ZERO
	var vtype: int = Opcodes.result_type(node.op, Opcodes.VType.FLOAT)
	match node.op:
		Opcodes.Op.LITERAL:
			out = Vector2(node.value_x, 0.0)
		Opcodes.Op.VEC_CONST:
			out = Vector2(node.value_x, node.value_y)
		_:
			var r: Dictionary = _eval_pure(node, xs, ys)
			if not bool(r.get("ok", false)):
				return -1
			out = Vector2(float(r["x"]), float(r["y"]))
			vtype = int(r["type"])

	if node.op != Opcodes.Op.LITERAL and node.op != Opcodes.Op.VEC_CONST:
		_prog.folded_literals += 1

	var slot: int = _append_const_slot(out, vtype)
	return slot


func _eval_pure(node: NodeData, xs: PackedFloat32Array, ys: PackedFloat32Array) -> Dictionary:
	var op: int = node.op
	var b: Callable = func(i: int) -> bool: return absf(xs[i]) > 0.000001
	match op:
		Opcodes.Op.AND:
			var all_true: bool = true
			for i: int in range(xs.size()):
				if not bool(b.call(i)):
					all_true = false
			return {"ok": true, "x": 1.0 if all_true else 0.0, "y": 0.0, "type": Opcodes.VType.BOOL}
		Opcodes.Op.OR:
			var any_true: bool = false
			for i: int in range(xs.size()):
				if bool(b.call(i)):
					any_true = true
			return {"ok": true, "x": 1.0 if any_true else 0.0, "y": 0.0, "type": Opcodes.VType.BOOL}
		Opcodes.Op.NOT:
			return {"ok": true, "x": 0.0 if bool(b.call(0)) else 1.0, "y": 0.0, "type": Opcodes.VType.BOOL}
		Opcodes.Op.XOR:
			var count: int = 0
			for i: int in range(xs.size()):
				if bool(b.call(i)):
					count += 1
			return {"ok": true, "x": 1.0 if count % 2 == 1 else 0.0, "y": 0.0, "type": Opcodes.VType.BOOL}
		Opcodes.Op.LT:
			return _bool_result(xs[0] < xs[1])
		Opcodes.Op.GT:
			return _bool_result(xs[0] > xs[1])
		Opcodes.Op.LE:
			return _bool_result(xs[0] <= xs[1])
		Opcodes.Op.GE:
			return _bool_result(xs[0] >= xs[1])
		Opcodes.Op.EQ:
			return _bool_result(is_equal_approx(xs[0], xs[1]))
		Opcodes.Op.NE:
			return _bool_result(not is_equal_approx(xs[0], xs[1]))
		Opcodes.Op.VADD:
			return _vec_result(Vector2(xs[0] + xs[1], ys[0] + ys[1]))
		Opcodes.Op.VSUB:
			return _vec_result(Vector2(xs[0] - xs[1], ys[0] - ys[1]))
		Opcodes.Op.VSCALE:
			return _vec_result(Vector2(xs[0] * xs[1], ys[0] * xs[1]))
		Opcodes.Op.VDOT:
			return {"ok": true, "x": xs[0] * xs[1] + ys[0] * ys[1], "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.VLENGTH:
			return {"ok": true, "x": Vector2(xs[0], ys[0]).length(), "y": 0.0, "type": Opcodes.VType.FLOAT}
		# Scalar arithmetic — the counterpart to the vector ops above. Divide by
		# zero folds to 0.0, not inf/nan, so a constant-folded weight function
		# can never hand the determinism check in §3.1 a non-finite float.
		Opcodes.Op.ADD:
			return {"ok": true, "x": xs[0] + xs[1], "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.SUB:
			return {"ok": true, "x": xs[0] - xs[1], "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.MUL:
			return {"ok": true, "x": xs[0] * xs[1], "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.DIV:
			return {"ok": true, "x": (xs[0] / xs[1] if xs[1] != 0.0 else 0.0), "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.CLAMP:
			return {"ok": true, "x": clampf(xs[0], xs[1], xs[2]), "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.LERP:
			return {"ok": true, "x": lerpf(xs[0], xs[1], xs[2]), "y": 0.0, "type": Opcodes.VType.FLOAT}
		Opcodes.Op.NEG:
			return {"ok": true, "x": -xs[0], "y": 0.0, "type": Opcodes.VType.FLOAT}
	# from_angle, rotate, normalize and angle all go through libm. Folding them
	# at compile time is fine for determinism (it happens once, at load) but the
	# runtime versions are the ones flagged in §3.1.
	match op:
		Opcodes.Op.FROM_ANGLE:
			var a: float = deg_to_rad(xs[0])
			return _vec_result(Vector2(cos(a), sin(a)))
		Opcodes.Op.VROTATE:
			return _vec_result(Vector2(xs[0], ys[0]).rotated(deg_to_rad(xs[1])))
		Opcodes.Op.VNORMALIZE:
			var v: Vector2 = Vector2(xs[0], ys[0])
			return _vec_result(v.normalized() if v.length() > 0.0 else Vector2.ZERO)
		Opcodes.Op.VANGLE:
			return {"ok": true, "x": rad_to_deg(Vector2(xs[0], ys[0]).angle()), "y": 0.0, "type": Opcodes.VType.FLOAT}
	return {"ok": false}


func _bool_result(v: bool) -> Dictionary:
	return {"ok": true, "x": 1.0 if v else 0.0, "y": 0.0, "type": Opcodes.VType.BOOL}


func _vec_result(v: Vector2) -> Dictionary:
	return {"ok": true, "x": v.x, "y": v.y, "type": Opcodes.VType.VECTOR}


# --- Slot construction ------------------------------------------------------

func _append_const_slot(value: Vector2, vtype: int) -> int:
	var slot: int = _prog.op.size()
	_prog.op.append(Opcodes.Op.LITERAL if vtype != Opcodes.VType.VECTOR else Opcodes.Op.VEC_CONST)
	_prog.operand_start.append(_prog.operands.size())
	_prog.operand_count.append(0)
	_prog.param_x.append(value.x)
	_prog.param_y.append(value.y)
	_prog.param_i.append(0)
	_prog.slot_type.append(vtype)
	_prog.dep_mask.append(0)
	_prog.state_offset.append(-1)
	_prog.state_size.append(0)
	_const_x.append(value.x)
	_const_y.append(value.y)
	_is_const.append(1)
	_stateful_below.append(0)
	return slot


func _append_slot(node: NodeData, kids: PackedInt32Array) -> int:
	var slot: int = _prog.op.size()
	var mask: int = 0
	var stateful_below: bool = Opcodes.is_stateful(node.op)
	var child_type: int = Opcodes.VType.FLOAT
	for i: int in range(kids.size()):
		mask |= _prog.dep_mask[kids[i]]
		if _stateful_below[kids[i]] == 1:
			stateful_below = true
		if i == 0:
			child_type = _prog.slot_type[kids[i]]

	var param_i: int = 0
	if Opcodes.is_timing(node.op):
		# Durations are converted to INTEGER TICKS here, not accumulated as
		# floats at runtime. Accumulating 1/60 six times lands just under 0.1,
		# so a player asking for a 0.1 s delay would silently get 7 ticks
		# instead of 6. Integer counting also removes a float-accumulation path
		# from the determinism surface (§3.1).
		param_i = maxi(1, int(round(node.duration * TICKS_PER_SECOND)))
	elif node.op == Opcodes.Op.PROPERTY:
		var resolved: String = _reg.resolve(node.var_key)
		var entry: Dictionary = _reg.entry(resolved)
		param_i = _variable_slot(resolved, entry)
		mask |= 1 << int(entry["channel"])
		child_type = int(entry["type"])
	elif node.op == Opcodes.Op.PREVIOUS:
		param_i = maxi(1, node.lookback_ticks)
	elif Opcodes.is_windowed(node.op):
		var ticks: int = int(round(node.duration * TICKS_PER_SECOND))
		if ticks > WINDOW_CAP_TICKS:
			_prog.warnings.append("%s window %.1fs exceeds the %.1fs cap and was clamped — each windowed node costs one float per ant per tick of window" % [
				node.describe(), node.duration, float(WINDOW_CAP_TICKS) / TICKS_PER_SECOND,
			])
		param_i = clampi(ticks, 1, WINDOW_CAP_TICKS)

	_prog.op.append(node.op)
	_prog.operand_start.append(_prog.operands.size())
	_prog.operand_count.append(kids.size())
	for k: int in kids:
		_prog.operands.append(k)
	_prog.param_x.append(node.duration if node.op != Opcodes.Op.LITERAL else node.value_x)
	_prog.param_y.append(node.value_y)
	_prog.param_i.append(param_i)
	_prog.slot_type.append(Opcodes.result_type(node.op, child_type))
	_prog.dep_mask.append(mask)
	_prog.state_offset.append(-1)
	_prog.state_size.append(0)
	_const_x.append(0.0)
	_const_y.append(0.0)
	_is_const.append(0)
	_stateful_below.append(1 if stateful_below else 0)

	var cost: int = int(Opcodes.info(node.op).get("cost", 1))
	if node.op == Opcodes.Op.PROPERTY:
		cost = int(_reg.entry(_reg.resolve(node.var_key)).get("cost", 1))
	elif node.op == Opcodes.Op.AND or node.op == Opcodes.Op.OR or node.op == Opcodes.Op.XOR:
		cost = kids.size()
	elif Opcodes.is_windowed(node.op):
		cost = 1 + param_i
	_prog.static_cost += cost
	return slot


func _variable_slot(key: String, entry: Dictionary) -> int:
	if _var_slot.has(key):
		return int(_var_slot[key])
	var idx: int = _prog.var_keys.size()
	_prog.var_keys.append(key)
	_prog.var_channel.append(int(entry["channel"]))
	_prog.var_type.append(int(entry["type"]))
	_var_slot[key] = idx
	return idx


# --- State, hoisting, diagnostics -------------------------------------------

func _allocate_state() -> void:
	var offset: int = 0
	for slot: int in range(_prog.op.size()):
		var op: int = _prog.op[slot]
		if not Opcodes.is_stateful(op):
			continue
		var size: int = int(Opcodes.info(op).get("state", 0))
		if Opcodes.is_windowed(op):
			size += _prog.param_i[slot]
		elif op == Opcodes.Op.PREVIOUS:
			size += 2 * _prog.param_i[slot]
		_prog.state_offset[slot] = offset
		_prog.state_size[slot] = size
		offset += size
	_prog.state_total = offset


## Move every colony-scope, stateless-below slot to the front. Safe because a
## colony-scope node can only depend on colony-scope nodes, so the relative
## order of dependencies is preserved by a stable partition.
func _hoist() -> void:
	var n: int = _prog.op.size()
	var colony_bit: int = 1 << VarRegistry.Channel.COLONY
	var order: PackedInt32Array = PackedInt32Array()
	var rest: PackedInt32Array = PackedInt32Array()
	for slot: int in range(n):
		var mask: int = _prog.dep_mask[slot]
		var only_colony: bool = mask == 0 or (mask & ~colony_bit) == 0
		# Any subtree containing a timing or memory node is per-ant stateful and
		# can never be shared across the colony (§8.4).
		if only_colony and _stateful_below[slot] == 0:
			order.append(slot)
		else:
			rest.append(slot)
	_prog.hoisted_count = order.size()
	for slot: int in rest:
		order.append(slot)

	var remap: PackedInt32Array = PackedInt32Array()
	var _r: int = remap.resize(n)
	for new_index: int in range(n):
		remap[order[new_index]] = new_index
	_permute(order, remap)


func _permute(order: PackedInt32Array, remap: PackedInt32Array) -> void:
	var n: int = order.size()
	var new_op: PackedInt32Array = PackedInt32Array()
	var new_start: PackedInt32Array = PackedInt32Array()
	var new_count: PackedInt32Array = PackedInt32Array()
	var new_operands: PackedInt32Array = PackedInt32Array()
	var new_px: PackedFloat32Array = PackedFloat32Array()
	var new_py: PackedFloat32Array = PackedFloat32Array()
	var new_pi: PackedInt32Array = PackedInt32Array()
	var new_type: PackedInt32Array = PackedInt32Array()
	var new_mask: PackedInt32Array = PackedInt32Array()
	var new_soff: PackedInt32Array = PackedInt32Array()
	var new_ssize: PackedInt32Array = PackedInt32Array()

	for i: int in range(n):
		var old: int = order[i]
		new_op.append(_prog.op[old])
		new_start.append(new_operands.size())
		new_count.append(_prog.operand_count[old])
		var base: int = _prog.operand_start[old]
		for k: int in range(_prog.operand_count[old]):
			new_operands.append(remap[_prog.operands[base + k]])
		new_px.append(_prog.param_x[old])
		new_py.append(_prog.param_y[old])
		new_pi.append(_prog.param_i[old])
		new_type.append(_prog.slot_type[old])
		new_mask.append(_prog.dep_mask[old])
		new_soff.append(_prog.state_offset[old])
		new_ssize.append(_prog.state_size[old])

	_prog.op = new_op
	_prog.operand_start = new_start
	_prog.operand_count = new_count
	_prog.operands = new_operands
	_prog.param_x = new_px
	_prog.param_y = new_py
	_prog.param_i = new_pi
	_prog.slot_type = new_type
	_prog.dep_mask = new_mask
	_prog.state_offset = new_soff
	_prog.state_size = new_ssize

	_remap_outputs(_prog.rule_condition_slot, remap)
	_remap_outputs(_prog.rule_param_a, remap)
	_remap_outputs(_prog.rule_param_b, remap)
	_remap_outputs(_prog.emitter_condition_slot, remap)
	_remap_outputs(_prog.emitter_rate_slot, remap)
	_remap_outputs(_prog.posture_slot, remap)
	_remap_outputs(_prog.influence_direction_slot, remap)
	_remap_outputs(_prog.influence_weight_slot, remap)


func _remap_outputs(list: PackedInt32Array, remap: PackedInt32Array) -> void:
	for i: int in range(list.size()):
		if list[i] >= 0:
			list[i] = remap[list[i]]


func _type_name(t: int) -> String:
	match t:
		Opcodes.VType.BOOL:
			return "bool"
		Opcodes.VType.FLOAT:
			return "float"
		Opcodes.VType.VECTOR:
			return "vector"
	return "?"


func _finalise_diagnostics() -> void:
	_prog.slots_out = _prog.op.size()

	# Timescale check (harness finding 14). Useful smoothing has to be shorter
	# than the time it takes the signal to change, and how fast the signal
	# changes is set by how wide the features are. An 8-tick half-life is
	# optimal on a food plume (features hundreds of units across) and gives 0%
	# success on a pheromone trail (corridor ~20 units) because the ant steers
	# on where the trail was half a corridor ago.
	var odour_bit: int = 1 << VarRegistry.Channel.ODOUR
	var scale: float = _reg.channel_feature_scale(VarRegistry.Channel.ODOUR)
	if scale > 0.0:
		for slot: int in range(_prog.op.size()):
			if _prog.op[slot] != Opcodes.Op.EMA:
				continue
			if (_prog.dep_mask[slot] & odour_bit) == 0:
				continue
			var half_life_s: float = _prog.param_x[slot]
			var travel: float = half_life_s * _movement_speed
			if travel > scale * 0.5:
				_prog.warnings.append(
					"ema half-life %.2fs moves the ant %.0f units, more than half the %.0f-unit feature scale of the odour it reads — it will steer on where the signal was, not where it is (try %.2fs or shorter)" % [
						half_life_s, travel, scale, (scale * 0.25) / maxf(_movement_speed, 0.001),
					]
				)

	if _prog.rule_condition_slot.is_empty():
		_prog.warnings.append("no rules — every ant will fall through to IDLE")
	if _prog.influence_direction_slot.is_empty():
		_prog.warnings.append("no influences — every ant will hold heading and coast, never steering toward anything")
