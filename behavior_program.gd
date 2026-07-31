class_name BehaviourProgram
extends RefCounted

## A compiled behaviour document (§8.1). Packed arrays only — no per-node
## Dictionary, no string lookup, no object graph. This is the only thing the
## runtime ever sees.
##
## ONE program covers rules, emitters, postural outputs AND movement influences,
## sharing a single slot array and a single topological order. Splitting them
## would let a timing or memory node referenced by two of them advance twice per
## tick and produce durations that do not match what the player specified (§3.4).

# --- Instruction stream, one entry per slot ---
var op: PackedInt32Array = PackedInt32Array()
var operand_start: PackedInt32Array = PackedInt32Array()
var operand_count: PackedInt32Array = PackedInt32Array()
var operands: PackedInt32Array = PackedInt32Array()
var param_x: PackedFloat32Array = PackedFloat32Array()   ## literal / duration / half-life
var param_y: PackedFloat32Array = PackedFloat32Array()   ## vector literal y
var param_i: PackedInt32Array = PackedInt32Array()       ## var slot / lookback / window ticks
var slot_type: PackedInt32Array = PackedInt32Array()
var dep_mask: PackedInt32Array = PackedInt32Array()      ## bitmask over VarRegistry.Channel

## Offset into the per-ant state block, -1 when the slot is stateless.
var state_offset: PackedInt32Array = PackedInt32Array()
var state_size: PackedInt32Array = PackedInt32Array()
var state_total: int = 0

## Slots [0, hoisted_count) depend only on colony-scope variables and contain no
## stateful node, so they are evaluated once per colony per tick rather than once
## per ant (§8.4). The compiler orders them first, which is safe because a
## colony-scope node can only depend on colony-scope nodes.
var hoisted_count: int = 0

# --- Variables the program actually reads ---
## Sparse population: the senses provider fills only these (§8.6).
var var_keys: PackedStringArray = PackedStringArray()
var var_channel: PackedInt32Array = PackedInt32Array()
var var_type: PackedInt32Array = PackedInt32Array()

# --- Output sets ---
## Ordered list, first match wins (§5.7).
var rule_condition_slot: PackedInt32Array = PackedInt32Array()
var rule_action: PackedInt32Array = PackedInt32Array()
var rule_param_a: PackedInt32Array = PackedInt32Array()   ## slot index, -1 if unused
var rule_param_b: PackedInt32Array = PackedInt32Array()

var emitter_condition_slot: PackedInt32Array = PackedInt32Array()
var emitter_channel: PackedInt32Array = PackedInt32Array()
var emitter_rate_slot: PackedInt32Array = PackedInt32Array()

var posture_output: PackedInt32Array = PackedInt32Array()
var posture_slot: PackedInt32Array = PackedInt32Array()

## Movement influences: parallel, weighted, summed — never exclusive and never
## first-match, unlike the rule list above. Direction and weight are two
## independent slots per influence, joined only by list position; either can be
## undefined on a given tick (missing sense, degenerate gradient) without
## disturbing the others. See "How movement actually works" in the design doc.
var influence_direction_slot: PackedInt32Array = PackedInt32Array()  ## VECTOR
var influence_weight_slot: PackedInt32Array = PackedInt32Array()     ## FLOAT

# --- Diagnostics, shown to the player ---
var errors: PackedStringArray = PackedStringArray()
var warnings: PackedStringArray = PackedStringArray()
var nodes_in: int = 0
var slots_out: int = 0
var dedup_saved: int = 0
var folded_literals: int = 0
var static_cost: int = 0
var antenna_symmetric: bool = true


func ok() -> bool:
	return errors.is_empty()


func slot_count() -> int:
	return op.size()


func summary() -> String:
	var lines: PackedStringArray = PackedStringArray()
	lines.append("nodes in: %d   slots out: %d   dedup saved: %d   literals folded: %d" % [
		nodes_in, slots_out, dedup_saved, folded_literals,
	])
	lines.append("hoisted to colony scope: %d   per-ant state floats: %d" % [
		hoisted_count, state_total,
	])
	lines.append("static cost/tick/ant: %d   variables read: %d   antennae: %s" % [
		static_cost, var_keys.size(), "symmetric" if antenna_symmetric else "ASYMMETRIC",
	])
	lines.append("influences: %d" % influence_direction_slot.size())
	for e: String in errors:
		lines.append("ERROR   " + e)
	for w: String in warnings:
		lines.append("warning " + w)
	return "\n".join(lines)
