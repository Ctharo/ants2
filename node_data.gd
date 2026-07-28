class_name NodeData
extends RefCounted

## The editor-side behaviour tree (§3.3). The runtime must never dereference one
## of these — it sees only the flat program the compiler emits. Violating that
## boundary forfeits every performance property in §8.
##
## Deliberately dumb: no evaluation, no caching, no type inference. It is a
## document format. All the intelligence lives in the compiler.

var op: int = Opcodes.Op.LITERAL
var children: Array[NodeData] = []

## Interpretation depends on the op:
##   LITERAL      value_x
##   VEC_CONST    value_x, value_y
##   PROPERTY     var_key
##   timing ops   duration_seconds
##   EMA          half_life_seconds
##   PREVIOUS     lookback_ticks
##   MIN/MAX_OVER window_seconds
var value_x: float = 0.0
var value_y: float = 0.0
var var_key: String = ""
var duration: float = 0.0
var lookback_ticks: int = 1

## Purely for diagnostics — lets a compile error point at something the player
## can find on the canvas.
var label: String = ""


static func literal(v: float) -> NodeData:
	var n: NodeData = NodeData.new()
	n.op = Opcodes.Op.LITERAL
	n.value_x = v
	return n


static func vec(x: float, y: float) -> NodeData:
	var n: NodeData = NodeData.new()
	n.op = Opcodes.Op.VEC_CONST
	n.value_x = x
	n.value_y = y
	return n


static func prop(key: String) -> NodeData:
	var n: NodeData = NodeData.new()
	n.op = Opcodes.Op.PROPERTY
	n.var_key = key
	return n


static func make(op: int, kids: Array[NodeData]) -> NodeData:
	var n: NodeData = NodeData.new()
	n.op = op
	n.children = kids
	return n


static func timed(op: int, kids: Array[NodeData], seconds: float) -> NodeData:
	var n: NodeData = make(op, kids)
	n.duration = seconds
	return n


func with_label(text: String) -> NodeData:
	label = text
	return self


func describe() -> String:
	if op == Opcodes.Op.PROPERTY:
		return var_key
	if op == Opcodes.Op.LITERAL:
		return "%.3f" % value_x
	if label != "":
		return "%s (%s)" % [Opcodes.name_of(op), label]
	return Opcodes.name_of(op)


## Structural hash for dedup (§8.2). Two subtrees with the same shape, ops and
## parameters collapse to one slot regardless of how many rules reference them.
## Child order matters — `sub(a, b)` is not `sub(b, a)`.
func structural_hash() -> String:
	var parts: PackedStringArray = PackedStringArray()
	parts.append(str(op))
	parts.append("%.9g" % value_x)
	parts.append("%.9g" % value_y)
	parts.append(var_key)
	parts.append("%.9g" % duration)
	parts.append(str(lookback_ticks))
	for child: NodeData in children:
		parts.append(child.structural_hash())
	return "(" + "|".join(parts) + ")"
