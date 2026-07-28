class_name Receptor
extends RefCounted

## Chemoreceptor transduction — design brief §6.5.
##
## This is the whole point of the harness. A raw float sampled off the grid is a
## strictly better sensor than a real antenna: no detection floor, no saturation,
## no noise. That over-capability is what collapses food-finding into three nodes
## and deletes the reason sweeping, sequential sampling, and recruitment exist.
##
## Curve shapes are exposed because "log curve shape" is explicitly unresolved
## (Open Question 1). Note the difference at the threshold itself:
##
##   LOG1P      C == ODOR_MIN reports ln(2) ~= 0.693 — a hard step out of zero.
##              Detection is discrete, which is arguably the honest model, but it
##              makes the first detectable reading a large one.
##   LOG_RATIO  C == ODOR_MIN reports exactly 0.0 — continuous, but now "just
##              detected" and "nothing there" are the same number. Anything built
##              on `length(gradient) > 0` as an emptiness test (§4.10) is lying.
##              If this curve wins, the schema needs a separate `detected` bool.
##   MICHAELIS  Receptor-binding saturation. Bounded output in [0, 1).
##   LINEAR     Control. Use it to confirm a result is caused by the curve rather
##              than by the floor.

enum Curve {
	LINEAR = 0,
	LOG1P = 1,
	LOG_RATIO = 2,
	MICHAELIS = 3,
}

const CURVE_NAMES: PackedStringArray = PackedStringArray([
	"linear", "log1p", "log_ratio", "michaelis",
])


## Transduce one raw concentration into a reported receptor value.
## `raw` is post-noise. Returns exactly 0.0 when below the detection floor.
static func respond(raw: float, odor_min: float, curve: int, sat: float) -> float:
	if odor_min <= 0.0:
		return raw
	if raw < odor_min:
		return 0.0
	var ratio: float = raw / odor_min
	match curve:
		Curve.LINEAR:
			return ratio
		Curve.LOG1P:
			return log(1.0 + ratio)
		Curve.LOG_RATIO:
			return log(ratio)
		Curve.MICHAELIS:
			return ratio / (sat + ratio)
	return 0.0


## Multiplicative arrival noise, applied to the raw concentration *before* the
## floor so that the threshold itself flickers. That flicker is the dropout the
## memory nodes in §4.9 exist to bridge; additive post-transduction noise would
## not produce it.
##
## Deterministic: seeded from (world_seed, ant_id, tick, site) with an integer
## hash, so no RNG object state crosses ants or ticks (§3.1).
static func apply_noise(raw: float, amount: float, world_seed: int, ant_id: int, tick: int, site: int) -> float:
	if amount <= 0.0:
		return raw
	var u: float = hash_unit(world_seed * 31 + site, ant_id, tick)
	return maxf(0.0, raw * (1.0 + amount * u))


## Integer hash -> [-1, 1]. Integer ops only, so it is bit-identical on every
## platform, unlike anything routed through libm.
static func hash_unit(a: int, b: int, c: int) -> float:
	return float(hash3(a, b, c)) / 1073741823.5 - 1.0


static func hash3(a: int, b: int, c: int) -> int:
	var h: int = (a * 73856093) ^ (b * 19349663) ^ (c * 83492791)
	h = h & 0x7FFFFFFF
	h = h ^ (h >> 15)
	h = (h * 2246822519) & 0x7FFFFFFF
	h = h ^ (h >> 13)
	h = (h * 3266489917) & 0x7FFFFFFF
	h = h ^ (h >> 16)
	return h & 0x7FFFFFFF
