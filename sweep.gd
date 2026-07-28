class_name Sweep
extends RefCounted

## The ODOR_MIN bake-off (Open Question 1).
##
## The field is independent of the receptor threshold, so the plume is prerolled
## exactly once and every threshold reuses it. Only the ants are respawned.
##
## What you are looking for: a band of thresholds where brain A (pure
## bilateral tropotaxis) fails and a richer strategy succeeds. That band is
## where the game is. Outside it:
##   - A succeeds everywhere  -> floor too low, sensing is over-capable, §6.5 is
##                               not doing the work the brief claims for it.
##   - B fails everywhere     -> floor too high, or the plume never reaches the
##                               nest. Check preroll_convergence and c_at_nest
##                               before blaming the brains.


## Log-spaced thresholds spanning the actual plume, from well below the
## concentration at the nest to the concentration at the food. Absolute values
## are meaningless without this anchoring — the emission rate sets the scale.
static func auto_thresholds(sim: HarnessSim, count: int) -> PackedFloat32Array:
	var lo: float = maxf(sim.c_at_nest * 0.01, 1.0e-18)
	var hi: float = maxf(sim.c_at_food, lo * 10.0)
	var out: PackedFloat32Array = PackedFloat32Array()
	if count <= 1:
		out.append(lo)
		return out
	var log_lo: float = log(lo)
	var log_hi: float = log(hi)
	for k: int in range(count):
		var t: float = float(k) / float(count - 1)
		out.append(exp(log_lo + (log_hi - log_lo) * t))
	return out


## Runs every threshold against every brain in the config. Returns one row per
## (threshold, brain). `progress` is called as progress.call(index, total) if it
## is valid, so the caller can print or drive a bar.
static func run(base_cfg: HarnessConfig, thresholds: PackedFloat32Array, progress: Callable) -> Array[Dictionary]:
	var sim: HarnessSim = HarnessSim.new()
	sim.setup(base_cfg)

	var rows: Array[Dictionary] = []
	for k: int in range(thresholds.size()):
		if progress.is_valid():
			progress.call(k, thresholds.size())
		sim.cfg.odor_min = thresholds[k]
		sim.refresh_live_params()
		sim.respawn_ants()
		sim.run_to_completion()
		for b: int in range(base_cfg.brains.size()):
			var kind: int = base_cfg.brains[b]
			var row: Dictionary = sim.results_for_brain(kind)
			row["odor_min"] = thresholds[k]
			row["rel_to_nest"] = thresholds[k] / maxf(sim.c_at_nest, 1.0e-30)
			rows.append(row)
	return rows


static func plume_summary(base_cfg: HarnessConfig) -> Dictionary:
	var sim: HarnessSim = HarnessSim.new()
	sim.setup(base_cfg)
	return {
		"c_at_nest": sim.c_at_nest,
		"c_at_food": sim.c_at_food,
		"c_max": sim.c_max,
		"effective_diffusivity": sim.effective_diffusivity,
		"length_constant": sim.length_constant,
		"preroll_convergence": sim.preroll_convergence,
	}


static func to_csv(rows: Array[Dictionary]) -> String:
	var out: String = "odor_min,rel_to_nest,brain,found,total,success_rate,median_ticks,median_seconds,mean_tortuosity\n"
	for row: Dictionary in rows:
		out += "%.6e,%.4f,%s,%d,%d,%.4f,%d,%.3f,%.3f\n" % [
			float(row["odor_min"]),
			float(row["rel_to_nest"]),
			String(row["name"]),
			int(row["found"]),
			int(row["total"]),
			float(row["success_rate"]),
			int(row["median_ticks"]),
			float(row["median_seconds"]),
			float(row["mean_tortuosity"]),
		]
	return out


## Compact console table, one line per threshold, one column group per brain.
static func to_table(rows: Array[Dictionary], brain_ids: PackedInt32Array) -> String:
	var by_threshold: Dictionary = {}
	var order: Array[float] = []
	for row: Dictionary in rows:
		var key: float = float(row["odor_min"])
		if not by_threshold.has(key):
			by_threshold[key] = {}
			order.append(key)
		var bucket: Dictionary = by_threshold[key]
		bucket[int(row["brain"])] = row

	var header: String = "%-12s %-10s" % ["ODOR_MIN", "x C(nest)"]
	for b: int in range(brain_ids.size()):
		header += " | %-22s" % HarnessSim.BRAIN_NAMES[brain_ids[b]]
	var out: String = header + "\n" + "-".repeat(header.length()) + "\n"

	for key: float in order:
		var bucket: Dictionary = by_threshold[key]
		var first: Dictionary = bucket[brain_ids[0]]
		var line: String = "%-12.3e %-10.3f" % [key, float(first["rel_to_nest"])]
		for b: int in range(brain_ids.size()):
			var row: Dictionary = bucket[brain_ids[b]]
			var secs: float = float(row["median_seconds"])
			var secs_text: String = "  --  " if secs < 0.0 else "%6.2fs" % secs
			line += " | %3d/%-3d %5.0f%% %s" % [
				int(row["found"]), int(row["total"]),
				float(row["success_rate"]) * 100.0, secs_text,
			]
		out += line + "\n"
	return out


## The one line worth reading: the threshold band where the baseline brain fails
## and the recovery brain does not.
##
## Run this for EVERY non-baseline brain. Comparing against only one of them
## reports "no separation" and points at the wrong knob — that is exactly how the
## first pass of this harness went wrong.
static func window_report(rows: Array[Dictionary], naive_id: int, recovery_id: int, margin: float) -> String:
	var lo: float = -1.0
	var hi: float = -1.0
	var count: int = 0
	for row: Dictionary in rows:
		if int(row["brain"]) != naive_id:
			continue
		var threshold: float = float(row["odor_min"])
		var naive_rate: float = float(row["success_rate"])
		var recovery_rate: float = -1.0
		for other: Dictionary in rows:
			if int(other["brain"]) == recovery_id and is_equal_approx(float(other["odor_min"]), threshold):
				recovery_rate = float(other["success_rate"])
				break
		if recovery_rate - naive_rate >= margin:
			count += 1
			if lo < 0.0:
				lo = threshold
			hi = threshold
	var pair: String = "%s vs %s" % [
		HarnessSim.BRAIN_NAMES[recovery_id], HarnessSim.BRAIN_NAMES[naive_id],
	]
	if count == 0:
		return "%s: NO SEPARATION at any threshold (margin %.0f points)." % [pair, margin * 100.0]
	return "%s: separates for ODOR_MIN in [%.3e, %.3e], %d threshold(s)." % [pair, lo, hi, count]
