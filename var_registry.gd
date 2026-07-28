class_name VarRegistry
extends RefCounted

## The single source of truth for every queryable value (§8.6).
##
## Editor dropdowns, inspector forms, the test panel, cache invalidation, the
## cost model and sparse sense population are all derived from this. Adding a new
## queryable value must touch exactly one registration site (pillar 6).
##
## Two entry shapes are supported:
##   - explicit singles, e.g. `energy`
##   - generative families, e.g. the `<subject>.<scope>.<measure>` cross product
##     and the `odor.<channel>.<site>` set, each with a validity table so the
##     meaningless combinations never appear.

enum Channel {
	VITALS = 0,
	ACTION = 1,
	POSTURE = 2,
	REACH = 3,
	VISION = 4,
	ODOUR = 5,
	COLONY = 6,
}

enum Scope { PER_ANT = 0, COLONY = 1 }

const CHANNEL_NAMES: PackedStringArray = PackedStringArray([
	"vitals", "action", "posture", "reach", "vision", "odour", "colony",
])

## Whether caching a channel is worth it is a per-channel judgement, not
## something derivable from how often it changes — vitals change every tick and
## the validity check costs more than the recompute. Declared, never inferred.
const CHANNEL_CACHEABLE: Dictionary = {
	Channel.VITALS: false,
	Channel.ACTION: true,
	Channel.POSTURE: true,
	Channel.REACH: true,
	Channel.VISION: true,
	Channel.ODOUR: true,
	Channel.COLONY: true,
}

var _entries: Dictionary = {}      # key -> entry Dictionary
var _order: PackedStringArray = PackedStringArray()
var _aliases: Dictionary = {}      # old key -> current key
## Per-channel spatial scale in world units, used for the timescale check in
## §4.9. For odour channels this is the vapour length constant sqrt(D/lambda).
var _channel_feature_scale: Dictionary = {}


func register(
	key: String,
	type: int,
	channel: int,
	scope: int,
	default_x: float,
	default_y: float,
	cost: int,
	category: String,
	ui_min: float,
	ui_max: float,
	resolver: Callable
) -> void:
	if _entries.has(key):
		push_error("VarRegistry: duplicate key '%s'" % key)
		return
	_entries[key] = {
		"key": key,
		"type": type,
		"channel": channel,
		"cacheable": bool(CHANNEL_CACHEABLE.get(channel, false)),
		"scope": scope,
		"default_x": default_x,
		"default_y": default_y,
		"cost": cost,
		"category": category,
		"ui_min": ui_min,
		"ui_max": ui_max,
		"resolver": resolver,
	}
	_order.append(key)


## Register a cross product, skipping combinations the validity table rejects.
## `validity` is called as validity.call(part_a, part_b, part_c) -> bool.
func register_family(
	prefix: String,
	parts_a: PackedStringArray,
	parts_b: PackedStringArray,
	parts_c: PackedStringArray,
	validity: Callable,
	type_for: Callable,
	channel_for: Callable,
	cost_for: Callable,
	category: String,
	resolver_for: Callable
) -> void:
	for a: String in parts_a:
		for b: String in parts_b:
			for c: String in parts_c:
				if validity.is_valid() and not bool(validity.call(a, b, c)):
					continue
				var key: String = a + "." + b + "." + c
				if prefix != "":
					key = prefix + "." + key
				var vtype: int = int(type_for.call(a, b, c))
				var default_y: float = 0.0
				register(
					key, vtype, int(channel_for.call(a, b, c)), Scope.PER_ANT,
					0.0, default_y, int(cost_for.call(a, b, c)),
					category, 0.0, 1.0, resolver_for.call(a, b, c)
				)


func add_alias(old_key: String, current_key: String) -> void:
	_aliases[old_key] = current_key


## Resolve a possibly-renamed key. Returns "" when unknown, which the compiler
## turns into a broken node rather than a silent default (§8.6).
func resolve(key: String) -> String:
	if _entries.has(key):
		return key
	if _aliases.has(key):
		var target: String = String(_aliases[key])
		return target if _entries.has(target) else ""
	return ""


func has(key: String) -> bool:
	return _entries.has(key)


func entry(key: String) -> Dictionary:
	return _entries.get(key, {}) as Dictionary


func keys() -> PackedStringArray:
	return _order


func keys_in_category(category: String) -> PackedStringArray:
	var out: PackedStringArray = PackedStringArray()
	for key: String in _order:
		if String(entry(key).get("category", "")) == category:
			out.append(key)
	return out


func categories() -> PackedStringArray:
	var out: PackedStringArray = PackedStringArray()
	for key: String in _order:
		var cat: String = String(entry(key).get("category", ""))
		if not out.has(cat):
			out.append(cat)
	return out


func set_channel_feature_scale(channel: int, world_units: float) -> void:
	_channel_feature_scale[channel] = world_units


func channel_feature_scale(channel: int) -> float:
	return float(_channel_feature_scale.get(channel, 0.0))


## Iterates every entry and asserts the contract holds. Returns a list of
## failures; empty means the registry is sound (§8.6).
func contract_failures() -> PackedStringArray:
	var out: PackedStringArray = PackedStringArray()
	for key: String in _order:
		var e: Dictionary = entry(key)
		for field: String in ["type", "channel", "cacheable", "scope", "cost", "resolver"]:
			if not e.has(field):
				out.append("%s: missing '%s'" % [key, field])
		var t: int = int(e.get("type", -1))
		if t < 0 or t > Opcodes.VType.VECTOR:
			out.append("%s: bad type %d" % [key, t])
		var resolver: Callable = e.get("resolver", Callable()) as Callable
		if not resolver.is_valid():
			out.append("%s: resolver is not callable" % key)
		var ch: int = int(e.get("channel", -1))
		if ch < 0 or ch >= CHANNEL_NAMES.size():
			out.append("%s: bad channel %d" % [key, ch])
		if int(e.get("cost", -1)) < 0:
			out.append("%s: negative cost" % key)
	return out
