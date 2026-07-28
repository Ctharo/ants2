extends SceneTree

## Headless test suite for the behaviour graph.
##
##   godot --headless --path . --script res://scripts/graph/tests.gd
##
## Covers the three things §8 claims and nothing else has checked:
##   - the registry contract holds for every entry (§8.6)
##   - the compiler rejects what it should and folds/dedups what it should
##   - the same program on the same inputs produces a bit-identical state hash
##     across runs (§3.1) — built alongside the compiler, not after it.

var _pass: int = 0
var _fail: int = 0


func _initialize() -> void:
	print("=== behaviour graph tests ===\n")
	_test_registry_contract()
	_test_type_rejection()
	_test_constant_folding()
	_test_dedup()
	_test_exactly_once()
	_test_timing_is_exact()
	_test_hoisting()
	_test_sequential_sampling()
	_test_timescale_warning()
	_test_determinism()
	print("\n%d passed, %d failed" % [_pass, _fail])
	quit(1 if _fail > 0 else 0)


func _check(label: String, condition: bool, detail: String = "") -> void:
	if condition:
		_pass += 1
		print("  ok    %s" % label)
	else:
		_fail += 1
		print("  FAIL  %s %s" % [label, detail])


# --- A tiny registry standing in for the real senses provider ----------------

var _env: Dictionary = {}


func _build_registry() -> VarRegistry:
	var reg: VarRegistry = VarRegistry.new()
	var get_f: Callable = func(key: String) -> float: return float(_env.get(key, 0.0))

	reg.register("energy", Opcodes.VType.FLOAT, VarRegistry.Channel.VITALS,
		VarRegistry.Scope.PER_ANT, 0.0, 0.0, 1, "Vitals", 0.0, 100.0,
		func() -> float: return get_f.call("energy"))
	reg.register("health", Opcodes.VType.FLOAT, VarRegistry.Channel.VITALS,
		VarRegistry.Scope.PER_ANT, 0.0, 0.0, 1, "Vitals", 0.0, 100.0,
		func() -> float: return get_f.call("health"))
	reg.register("odor.trail.bias", Opcodes.VType.FLOAT, VarRegistry.Channel.ODOUR,
		VarRegistry.Scope.PER_ANT, 0.0, 0.0, 4, "Odour", -1.0, 1.0,
		func() -> float: return get_f.call("odor.trail.bias"))
	reg.register("odor.trail.centre", Opcodes.VType.FLOAT, VarRegistry.Channel.ODOUR,
		VarRegistry.Scope.PER_ANT, 0.0, 0.0, 4, "Odour", 0.0, 1.0,
		func() -> float: return get_f.call("odor.trail.centre"))
	reg.register("odor.trail.gradient", Opcodes.VType.VECTOR, VarRegistry.Channel.ODOUR,
		VarRegistry.Scope.PER_ANT, 0.0, 0.0, 1, "Odour", -1.0, 1.0,
		func() -> float: return 0.0)
	reg.register("colony.food_stores", Opcodes.VType.FLOAT, VarRegistry.Channel.COLONY,
		VarRegistry.Scope.COLONY, 0.0, 0.0, 1, "Colony", 0.0, 1000.0,
		func() -> float: return get_f.call("colony.food_stores"))
	reg.register("colony.population", Opcodes.VType.FLOAT, VarRegistry.Channel.COLONY,
		VarRegistry.Scope.COLONY, 0.0, 0.0, 1, "Colony", 0.0, 500.0,
		func() -> float: return get_f.call("colony.population"))

	reg.add_alias("stores", "colony.food_stores")
	# Vapour length constant of the trail channel, sqrt(D/lambda) ~ 10 units for
	# the harness defaults. This is what makes the timescale check possible.
	reg.set_channel_feature_scale(VarRegistry.Channel.ODOUR, 20.0)
	return reg


func _rule(cond: NodeData, action: int) -> Dictionary:
	return {"condition": cond, "action": action, "param_a": null, "param_b": null}


func _compile(reg: VarRegistry, rules: Array, emitters: Array = [], posture: Array = [],
		speed: float = 40.0) -> BehaviourProgram:
	var c: BehaviourCompiler = BehaviourCompiler.new()
	return c.compile(reg, rules, emitters, posture, speed)


# --- Tests -------------------------------------------------------------------

func _test_registry_contract() -> void:
	print("registry")
	var reg: VarRegistry = _build_registry()
	var failures: PackedStringArray = reg.contract_failures()
	_check("every entry declares type/channel/cacheable/scope/cost/resolver",
		failures.is_empty(), "\n    " + "\n    ".join(failures))
	_check("aliases resolve", reg.resolve("stores") == "colony.food_stores")
	_check("unknown keys resolve to empty", reg.resolve("nope") == "")
	_check("vitals declared uncacheable",
		not bool(reg.entry("energy")["cacheable"]))
	_check("odour declared cacheable",
		bool(reg.entry("odor.trail.bias")["cacheable"]))


func _test_type_rejection() -> void:
	print("\ntype system")
	var reg: VarRegistry = _build_registry()

	var vec_in_compare: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("odor.trail.gradient"), NodeData.literal(0.0),
	])
	_check("a vector in a comparison is a compile error",
		not _compile(reg, [_rule(vec_in_compare, 1)]).ok())

	var empty_and: NodeData = NodeData.make(Opcodes.Op.AND, [])
	_check("an empty `and` is undefined, not vacuously true",
		not _compile(reg, [_rule(empty_and, 1)]).ok())

	var unknown: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("does.not.exist"), NodeData.literal(1.0),
	])
	_check("unknown variables fail loudly",
		not _compile(reg, [_rule(unknown, 1)]).ok())

	var good: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("energy"), NodeData.literal(50.0),
	])
	_check("a well-formed rule compiles", _compile(reg, [_rule(good, 1)]).ok())


func _test_constant_folding() -> void:
	print("\nconstant folding")
	var reg: VarRegistry = _build_registry()
	var folded: NodeData = NodeData.make(Opcodes.Op.AND, [
		NodeData.make(Opcodes.Op.GT, [NodeData.literal(5.0), NodeData.literal(2.0)]),
		NodeData.make(Opcodes.Op.GT, [NodeData.prop("energy"), NodeData.literal(10.0)]),
	])
	var p: BehaviourProgram = _compile(reg, [_rule(folded, 1)])
	_check("literal comparison folds away", p.folded_literals >= 1,
		"folded=%d" % p.folded_literals)
	_check("folding does not touch the live comparison", p.ok())


func _test_dedup() -> void:
	print("\nstructural dedup")
	var reg: VarRegistry = _build_registry()
	var shared: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("energy"), NodeData.literal(50.0),
	])
	var twin: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("energy"), NodeData.literal(50.0),
	])
	var both: NodeData = NodeData.make(Opcodes.Op.AND, [shared, twin])
	var p: BehaviourProgram = _compile(reg, [_rule(both, 1)])
	_check("structurally identical subtrees collapse to one slot",
		p.dedup_saved >= 1, "dedup_saved=%d" % p.dedup_saved)
	_check("slots out is fewer than nodes in",
		p.slots_out < p.nodes_in, "%d vs %d" % [p.slots_out, p.nodes_in])


func _test_exactly_once() -> void:
	print("\nexactly-once evaluation (the claim §4.5 rests on)")
	var reg: VarRegistry = _build_registry()
	# One delay node consumed by BOTH a rule and an emitter. Under separate
	# programs it would advance twice per tick and fire early.
	var delay_node: NodeData = NodeData.timed(Opcodes.Op.DELAY, [
		NodeData.make(Opcodes.Op.GT, [NodeData.prop("energy"), NodeData.literal(10.0)]),
	], 0.1)
	var rules: Array = [_rule(delay_node, 1)]
	var emitters: Array = [{
		"condition": delay_node, "channel": 0, "rate": NodeData.literal(1.0),
	}]
	var p: BehaviourProgram = _compile(reg, rules, emitters)
	_check("one program covers rules and emitters", p.ok())

	var delay_slots: int = 0
	for s: int in range(p.slot_count()):
		if p.op[s] == Opcodes.Op.DELAY:
			delay_slots += 1
	_check("the shared delay occupies exactly one slot", delay_slots == 1,
		"found %d" % delay_slots)

	var vm: BehaviourVM = BehaviourVM.new()
	vm.setup(p, 1)
	_env = {"energy": 100.0}
	var fired_at: int = -1
	for tick: int in range(30):
		_fill_vars(vm, p)
		vm.evaluate_colony()
		vm.evaluate_ant(0)
		if vm.selected_rule == 0 and fired_at < 0:
			fired_at = tick + 1
	_check("delay(0.1s) fires on tick 6, not 3", fired_at == 6, "fired at %d" % fired_at)


func _test_timing_is_exact() -> void:
	print("\ntiming durations are exact")
	var reg: VarRegistry = _build_registry()
	for seconds: float in [0.05, 0.1, 0.25, 1.0]:
		var want: int = int(round(seconds * 60.0))
		var node: NodeData = NodeData.timed(Opcodes.Op.DELAY, [
			NodeData.make(Opcodes.Op.GT, [NodeData.prop("energy"), NodeData.literal(1.0)]),
		], seconds)
		var p: BehaviourProgram = _compile(reg, [_rule(node, 1)])
		var vm: BehaviourVM = BehaviourVM.new()
		vm.setup(p, 1)
		_env = {"energy": 100.0}
		var fired: int = -1
		for tick: int in range(200):
			_fill_vars(vm, p)
			vm.evaluate_colony()
			vm.evaluate_ant(0)
			if vm.selected_rule == 0:
				fired = tick + 1
				break
		_check("delay(%.2fs) fires on tick %d" % [seconds, want], fired == want,
			"fired at %d" % fired)


func _test_hoisting() -> void:
	print("\ncolony-scope hoisting")
	var reg: VarRegistry = _build_registry()
	var colony_only: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("colony.food_stores"), NodeData.literal(100.0),
	])
	var per_ant: NodeData = NodeData.make(Opcodes.Op.GT, [
		NodeData.prop("energy"), NodeData.literal(50.0),
	])
	var mixed: NodeData = NodeData.make(Opcodes.Op.AND, [colony_only, per_ant])
	var p: BehaviourProgram = _compile(reg, [_rule(mixed, 1)])
	_check("colony-only subtree is hoisted", p.hoisted_count >= 3,
		"hoisted=%d" % p.hoisted_count)

	# A timing node anywhere below makes the subtree per-ant stateful and it can
	# never be hoisted or shared, however colony-scoped its inputs look.
	var stateful_colony: NodeData = NodeData.timed(Opcodes.Op.DELAY, [colony_only], 0.5)
	var p2: BehaviourProgram = _compile(reg, [_rule(stateful_colony, 1)])
	var hoisted_delay: bool = false
	for s: int in range(p2.hoisted_count):
		if p2.op[s] == Opcodes.Op.DELAY:
			hoisted_delay = true
	_check("a timing node blocks hoisting even on colony inputs", not hoisted_delay)


func _test_sequential_sampling() -> void:
	print("\nsequential sampling is authorable (§6.6)")
	var reg: VarRegistry = _build_registry()
	# hold_value gated by a cooldown alternator: latch the reading at each sweep
	# reversal, steer on the difference between latches. One sensor.
	var sweep_gate: NodeData = NodeData.timed(Opcodes.Op.COOLDOWN, [
		NodeData.make(Opcodes.Op.GT, [NodeData.prop("odor.trail.centre"), NodeData.literal(0.0)]),
	], 0.25)
	var latched: NodeData = NodeData.make(Opcodes.Op.HOLD_VALUE, [
		NodeData.prop("odor.trail.centre"), sweep_gate,
	])
	var difference: NodeData = NodeData.make(Opcodes.Op.GT, [
		latched, NodeData.prop("odor.trail.centre"),
	])
	var p: BehaviourProgram = _compile(reg, [_rule(difference, 1)])
	_check("hold_value + cooldown compiles", p.ok(), p.summary())
	_check("per-ant state was allocated", p.state_total > 0,
		"state_total=%d" % p.state_total)

	var vm: BehaviourVM = BehaviourVM.new()
	vm.setup(p, 4)
	_env = {"odor.trail.centre": 0.5}
	_fill_vars(vm, p)
	vm.evaluate_colony()
	vm.evaluate_ant(0)
	_check("evaluating one ant leaves other ants' state untouched",
		vm.state[1 * p.state_total] == 0.0)


func _test_timescale_warning() -> void:
	print("\ntimescale diagnostic (harness finding 14)")
	var reg: VarRegistry = _build_registry()
	var smoothed: NodeData = NodeData.timed(Opcodes.Op.EMA, [
		NodeData.prop("odor.trail.bias"),
	], 0.133)
	var rule: NodeData = NodeData.make(Opcodes.Op.GT, [smoothed, NodeData.literal(0.0)])
	var p: BehaviourProgram = _compile(reg, [_rule(rule, 1)], [], [], 40.0)
	_check("8-tick smoothing on a 20-unit trail warns", p.warnings.size() > 0,
		"no warning raised")

	var short_smooth: NodeData = NodeData.timed(Opcodes.Op.EMA, [
		NodeData.prop("odor.trail.bias"),
	], 0.02)
	var rule2: NodeData = NodeData.make(Opcodes.Op.GT, [short_smooth, NodeData.literal(0.0)])
	var p2: BehaviourProgram = _compile(reg, [_rule(rule2, 1)], [], [], 40.0)
	_check("1-tick smoothing on the same trail does not warn", p2.warnings.is_empty(),
		"warned: " + "; ".join(p2.warnings))


func _test_determinism() -> void:
	print("\ndeterminism harness (§3.1)")
	var reg: VarRegistry = _build_registry()
	var tree: NodeData = NodeData.make(Opcodes.Op.AND, [
		NodeData.timed(Opcodes.Op.DELAY, [
			NodeData.make(Opcodes.Op.GT, [NodeData.prop("energy"), NodeData.literal(30.0)]),
		], 0.15),
		NodeData.make(Opcodes.Op.GT, [
			NodeData.timed(Opcodes.Op.EMA, [NodeData.prop("odor.trail.bias")], 0.02),
			NodeData.literal(0.0),
		]),
	])
	var p: BehaviourProgram = _compile(reg, [_rule(tree, 1)])
	_check("determinism fixture compiles", p.ok(), p.summary())

	var hash_a: int = _run_and_hash(p, 12345)
	var hash_b: int = _run_and_hash(p, 12345)
	var hash_c: int = _run_and_hash(p, 999)
	_check("same seed gives an identical state hash", hash_a == hash_b,
		"%d vs %d" % [hash_a, hash_b])
	_check("a different seed gives a different hash", hash_a != hash_c)


## Runs the program headless for N ticks and hashes every per-ant state float
## plus the final slot values. This is the shape the full harness needs: add the
## ant columns and the field buffers and it becomes the §3.1 check.
func _run_and_hash(p: BehaviourProgram, seed: int) -> int:
	var vm: BehaviourVM = BehaviourVM.new()
	var ants: int = 8
	vm.setup(p, ants)
	var acc: int = 0
	for tick: int in range(240):
		vm.evaluate_colony()
		for a: int in range(ants):
			# Deterministic pseudo-input from an integer hash, no RNG stream.
			for v: int in range(p.var_keys.size()):
				vm.var_x[v] = Receptor.hash_unit(seed + v, a, tick) * 60.0 + 40.0
				vm.var_y[v] = 0.0
				vm.var_def[v] = 1
			vm.evaluate_ant(a)
	for i: int in range(vm.state.size()):
		acc = (acc * 31 + int(vm.state[i] * 1000000.0)) & 0x7FFFFFFF
	for i: int in range(vm.slot_x.size()):
		acc = (acc * 31 + int(vm.slot_x[i] * 1000000.0)) & 0x7FFFFFFF
	return acc


func _fill_vars(vm: BehaviourVM, p: BehaviourProgram) -> void:
	for v: int in range(p.var_keys.size()):
		vm.var_x[v] = float(_env.get(p.var_keys[v], 0.0))
		vm.var_y[v] = 0.0
		vm.var_def[v] = 1
