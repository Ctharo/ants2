extends SceneTree

## Headless sweep runner.
##
##   godot --headless --script res://scripts/sweep_cli.gd
##   godot --headless --script res://scripts/sweep_cli.gd -- --steps=12 --ants=48 --seed=7
##   godot --headless --script res://scripts/sweep_cli.gd -- --noise=0.25 --curve=3
##
## Writes user://sweep.csv and prints a table. Run it before touching the GUI:
## the numbers settle Open Question 1, the GUI only explains why.

const CURVE_HELP: String = "0=linear 1=log1p 2=log_ratio 3=michaelis"


func _initialize() -> void:
	var args: Dictionary = _parse_args()
	if args.has("help"):
		print(_usage())
		quit(0)
		return

	var cfg: HarnessConfig = HarnessConfig.new()
	if args.has("seed"):
		cfg.world_seed = int(args["seed"])
	if args.has("ants"):
		cfg.ants_per_brain = int(args["ants"])
	if args.has("noise"):
		cfg.noise_amount = float(args["noise"])
	if args.has("curve"):
		cfg.curve = int(args["curve"])
	if args.has("diffusivity"):
		cfg.diffusivity = float(args["diffusivity"])
	if args.has("decay"):
		cfg.decay_rate = float(args["decay"])
	if args.has("preroll"):
		cfg.preroll_steps = int(args["preroll"])
	if args.has("timeout"):
		cfg.timeout_ticks = int(args["timeout"])

	var steps: int = 10
	if args.has("steps"):
		steps = int(args["steps"])

	print("Prerolling plume (%d field steps)..." % cfg.preroll_steps)
	var summary: Dictionary = Sweep.plume_summary(cfg)
	_print_plume(cfg, summary)

	if float(summary["c_at_nest"]) <= 0.0:
		printerr("Concentration at the nest is zero. The plume never arrives, so no threshold can separate the brains.")
		printerr("Raise preroll_steps or diffusivity, lower decay_rate, or move the food closer.")
		quit(1)
		return

	var probe: HarnessSim = HarnessSim.new()
	probe.setup(cfg)
	var thresholds: PackedFloat32Array = Sweep.auto_thresholds(probe, steps)

	print("\nSweeping %d thresholds x %d brains x %d ants..." % [
		thresholds.size(), cfg.brains.size(), cfg.ants_per_brain,
	])
	var reporter: Callable = func(index: int, total: int) -> void:
		print("  threshold %d/%d" % [index + 1, total])
	var rows: Array[Dictionary] = Sweep.run(cfg, thresholds, reporter)

	print("\n" + Sweep.to_table(rows, cfg.brains))
	for b: int in cfg.brains:
		if b != HarnessSim.Brain.TROPO:
			print(Sweep.window_report(rows, HarnessSim.Brain.TROPO, b, 0.20))
	if cfg.noise_amount <= 0.0:
		print("\nNote: arrival noise is off. A static plume plus a hard floor produces no")
		print("signal dropouts at all, so neither recovery brain has anything to recover")
		print("from. Re-run with --noise=0.35 before concluding anything about recovery.")

	var path: String = "user://sweep.csv"
	var file: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		printerr("Could not write %s" % path)
	else:
		file.store_string(Sweep.to_csv(rows))
		file.close()
		print("\nWrote %s" % ProjectSettings.globalize_path(path))

	quit(0)


func _print_plume(cfg: HarnessConfig, summary: Dictionary) -> void:
	print("\n--- Plume ---")
	print("  requested D            %.1f" % cfg.diffusivity)
	print("  effective D            %.1f  (stability clamp, brief 7.3)" % float(summary["effective_diffusivity"]))
	print("  decay rate             %.4f /s" % cfg.decay_rate)
	print("  length constant        %.1f world units" % float(summary["length_constant"]))
	print("  nest -> food distance  %.1f world units" % cfg.nest_pos.distance_to(cfg.food_pos))
	print("  C at food              %.6e" % float(summary["c_at_food"]))
	print("  C at nest              %.6e" % float(summary["c_at_nest"]))
	print("  dynamic range          %.1fx" % (float(summary["c_at_food"]) / maxf(float(summary["c_at_nest"]), 1.0e-30)))
	var conv: float = float(summary["preroll_convergence"])
	var verdict: String = "converged" if conv < 0.01 else "NOT CONVERGED - raise preroll_steps"
	print("  preroll convergence    %.4f  (%s)" % [conv, verdict])


func _parse_args() -> Dictionary:
	var out: Dictionary = {}
	for arg: String in OS.get_cmdline_user_args():
		var trimmed: String = arg.lstrip("-")
		if trimmed.contains("="):
			var parts: PackedStringArray = trimmed.split("=", true, 1)
			out[parts[0]] = parts[1]
		else:
			out[trimmed] = "1"
	return out


func _usage() -> String:
	return """Ant sensing harness — ODOR_MIN sweep

  --steps=N        thresholds to test (default 10)
  --ants=N         ants per brain (default 32)
  --seed=N         world seed (default 12345)
  --noise=F        multiplicative receptor noise, 0 disables (default 0)
  --curve=N        %s (default 1)
  --diffusivity=F  requested D, clamped for stability
  --decay=F        lambda, per second
  --preroll=N      field steps before ants spawn
  --timeout=N      trial timeout in sim ticks (default 3600 = 60s)
""" % CURVE_HELP
