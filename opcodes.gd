class_name Opcodes
extends RefCounted

## Opcode table for the compiled behaviour program (§8.1).
##
## Everything the compiler and the VM need to know about an op lives here in one
## place: how many inputs it takes, what types it accepts and returns, what it
## costs in the benchmark (§9.1), and how many per-ant state floats it needs.
##
## Query nodes do NOT get their own opcodes. `food.reach.distance` resolves
## through the registry to a variable slot and compiles to OP_PROPERTY, which
## keeps the sense family open-ended (pillar 6) without touching this file.

enum VType { BOOL = 0, FLOAT = 1, VECTOR = 2 }

enum Op {
	LITERAL = 0,
	PROPERTY = 1,

	AND = 10, OR = 11, NOT = 12, XOR = 13,

	LT = 20, GT = 21, EQ = 22, LE = 23, GE = 24, NE = 25,

	DELAY = 30, HOLD = 31, PULSE = 32, COOLDOWN = 33, LATCH = 34,

	PREVIOUS = 40, HOLD_VALUE = 41, EMA = 42,
	MIN_OVER = 43, MAX_OVER = 44, DELTA = 45,

	VEC_CONST = 50, FROM_ANGLE = 51, VADD = 52, VSUB = 53, VSCALE = 54,
	VROTATE = 55, VNORMALIZE = 56, VLENGTH = 57, VANGLE = 58, VDOT = 59,

	# Plain scalar arithmetic — the counterpart to the vector ops above.
	# Separate range (60s) so nothing above had to be renumbered.
	ADD = 60, SUB = 61, MUL = 62, DIV = 63, CLAMP = 64, LERP = 65, NEG = 66,
}

const ARITY_VARIADIC: int = -1

## min_arity, max_arity (-1 = variadic), result type, cost, state floats.
## Result type FLOAT on a memory op means "matches input" — the compiler
## overrides it from the child's type (§4.9).
const TABLE: Dictionary = {
	Op.LITERAL:     {"min": 0, "max": 0, "type": VType.FLOAT,  "cost": 0, "state": 0},
	Op.PROPERTY:    {"min": 0, "max": 0, "type": VType.FLOAT,  "cost": 1, "state": 0},

	Op.AND:  {"min": 1, "max": ARITY_VARIADIC, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.OR:   {"min": 1, "max": ARITY_VARIADIC, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.NOT:  {"min": 1, "max": 1,              "type": VType.BOOL, "cost": 1, "state": 0},
	Op.XOR:  {"min": 1, "max": ARITY_VARIADIC, "type": VType.BOOL, "cost": 1, "state": 0},

	Op.LT: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.GT: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.EQ: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.LE: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.GE: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},
	Op.NE: {"min": 2, "max": 2, "type": VType.BOOL, "cost": 1, "state": 0},

	# Timing: input, optional reset. State = [timer, latched].
	Op.DELAY:    {"min": 1, "max": 2, "type": VType.BOOL, "cost": 1, "state": 2},
	Op.HOLD:     {"min": 1, "max": 2, "type": VType.BOOL, "cost": 1, "state": 2},
	Op.PULSE:    {"min": 1, "max": 2, "type": VType.BOOL, "cost": 1, "state": 3},
	Op.COOLDOWN: {"min": 1, "max": 2, "type": VType.BOOL, "cost": 1, "state": 2},
	Op.LATCH:    {"min": 1, "max": 2, "type": VType.BOOL, "cost": 1, "state": 1},

	# Memory: state sized by the compiler for windowed ops. Base sizes here
	# cover x, y and a "has previous sample" flag.
	Op.PREVIOUS:   {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 3},
	Op.HOLD_VALUE: {"min": 2, "max": 2, "type": VType.FLOAT, "cost": 1, "state": 3},
	Op.EMA:        {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 3},
	Op.MIN_OVER:   {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 3},
	Op.MAX_OVER:   {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 3},
	Op.DELTA:      {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 3},

	Op.VEC_CONST:  {"min": 0, "max": 0, "type": VType.VECTOR, "cost": 0, "state": 0},
	Op.FROM_ANGLE: {"min": 1, "max": 1, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VADD:       {"min": 2, "max": 2, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VSUB:       {"min": 2, "max": 2, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VSCALE:     {"min": 2, "max": 2, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VROTATE:    {"min": 2, "max": 2, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VNORMALIZE: {"min": 1, "max": 1, "type": VType.VECTOR, "cost": 1, "state": 0},
	Op.VLENGTH:    {"min": 1, "max": 1, "type": VType.FLOAT,  "cost": 1, "state": 0},
	Op.VANGLE:     {"min": 1, "max": 1, "type": VType.FLOAT,  "cost": 1, "state": 0},
	Op.VDOT:       {"min": 2, "max": 2, "type": VType.FLOAT,  "cost": 1, "state": 0},

	# Scalar arithmetic. All FLOAT in, FLOAT out — a weight function is built
	# from exactly these plus the comparisons/booleans above.
	Op.ADD:   {"min": 2, "max": 2, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.SUB:   {"min": 2, "max": 2, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.MUL:   {"min": 2, "max": 2, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.DIV:   {"min": 2, "max": 2, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.CLAMP: {"min": 3, "max": 3, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.LERP:  {"min": 3, "max": 3, "type": VType.FLOAT, "cost": 1, "state": 0},
	Op.NEG:   {"min": 1, "max": 1, "type": VType.FLOAT, "cost": 1, "state": 0},
}

const NAMES: Dictionary = {
	Op.LITERAL: "literal", Op.PROPERTY: "property",
	Op.AND: "and", Op.OR: "or", Op.NOT: "not", Op.XOR: "xor",
	Op.LT: "lt", Op.GT: "gt", Op.EQ: "eq", Op.LE: "le", Op.GE: "ge", Op.NE: "ne",
	Op.DELAY: "delay", Op.HOLD: "hold", Op.PULSE: "pulse",
	Op.COOLDOWN: "cooldown", Op.LATCH: "latch",
	Op.PREVIOUS: "previous", Op.HOLD_VALUE: "hold_value", Op.EMA: "ema",
	Op.MIN_OVER: "min_over", Op.MAX_OVER: "max_over", Op.DELTA: "delta",
	Op.VEC_CONST: "const", Op.FROM_ANGLE: "from_angle", Op.VADD: "add",
	Op.VSUB: "sub", Op.VSCALE: "scale", Op.VROTATE: "rotate",
	Op.VNORMALIZE: "normalize", Op.VLENGTH: "length", Op.VANGLE: "angle",
	Op.VDOT: "dot",
	Op.ADD: "add", Op.SUB: "sub", Op.MUL: "mul", Op.DIV: "div",
	Op.CLAMP: "clamp", Op.LERP: "lerp", Op.NEG: "neg",
}


static func name_of(op: int) -> String:
	return String(NAMES.get(op, "op<%d>" % op))


static func info(op: int) -> Dictionary:
	return TABLE.get(op, {}) as Dictionary


## Stateful ops are per-ant and can never be hoisted to colony scope (§8.4) or
## skipped by short-circuit reordering (§4.6) — they must advance every tick.
static func is_stateful(op: int) -> bool:
	return int(info(op).get("state", 0)) > 0


static func is_timing(op: int) -> bool:
	return op >= Op.DELAY and op <= Op.LATCH


static func is_memory(op: int) -> bool:
	return op >= Op.PREVIOUS and op <= Op.DELTA


static func is_windowed(op: int) -> bool:
	return op == Op.MIN_OVER or op == Op.MAX_OVER


static func is_arithmetic(op: int) -> bool:
	return op >= Op.ADD and op <= Op.NEG


## Memory ops return whatever their input is (§4.9). Everything else has a fixed
## result type from the table.
static func result_type(op: int, child_type: int) -> int:
	if is_memory(op):
		return child_type
	return int(info(op).get("type", VType.FLOAT))
