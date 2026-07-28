class_name HarnessConfig
extends Resource

## Every tunable in the harness, in one place.
##
## Fields are grouped by whether changing them invalidates the diffusion field.
## LIVE fields can be changed mid-run with no rebuild. REBUILD fields change the
## plume itself and require re-running the preroll (§7.3 stability clamp is also
## recomputed there).

# --- World geometry (REBUILD) ---
@export var world_size: Vector2 = Vector2(1024.0, 1024.0)
@export var cell_size: float = 8.0
@export var nest_pos: Vector2 = Vector2(200.0, 512.0)
@export var food_pos: Vector2 = Vector2(500.0, 512.0)
@export var food_radius: float = 12.0
@export var reach_range: float = 10.0

# --- Field (REBUILD) — design brief §7.1-7.4 ---
@export var diffusivity: float = 300.0
@export var decay_rate: float = 0.05
@export var emission_rate: float = 400.0
@export var diffusion_substeps: int = 1
@export var field_epsilon: float = 1.0e-12
@export var preroll_steps: int = 3000
@export var freeze_field: bool = true

# --- Trail channel (REBUILD) — §7.2, §7.5 ---
## A deposited trail from nest to food. Unlike the food plume this has EDGES,
## which is what the trail-following and postural sampling behaviours in
## Draft et al. depend on — a radial plume has none.
@export var trail_enabled: bool = true
@export var trail_width: float = 10.0
## Vapour spread sets the recruitment radius. Colony channels want this LOW:
## a trail's usefulness depends on having an edge, and high diffusivity smears
## the edge away. Cranking it up trades precision for detection range.
@export var trail_vapour_diffusivity: float = 60.0
@export var trail_vapour_decay: float = 0.97
## Deposit decay sets trail lifetime, independent of the above.
@export var trail_deposit_decay: float = 0.9993
@export var trail_evaporation: float = 0.05
@export var trail_amount: float = 1.0
## Fraction along the nest->food line to leave undeposited, for testing what
## happens when a trail runs out. 0 disables.
@export var trail_gap_start: float = 0.0
@export var trail_gap_end: float = 0.0

## Which channel the brains steer on: 0 = food plume, 1 = trail.
@export var navigate_channel: int = 0

# --- Receptor (LIVE) — §6.5 ---
@export var odor_min: float = 1.0e-4
@export var curve: int = 1  # Receptor.Curve.LOG1P
@export var michaelis_sat: float = 1.0
## Noise is ON by default, against the brief's "off by default, a difficulty
## parameter". The sweep says it is load-bearing: with noise at zero, a static
## diffusion plume plus a hard detection floor produces exactly ZERO signal
## dropouts across 48 ants over 60 sim seconds. Nothing is ever lost, so nothing
## needs recovering. See README, finding 2.
@export var noise_amount: float = 0.35

# --- Morphology (REBUILD: changes the plane-fit basis) — §6.4 ---
@export var antenna_angle_deg: float = 30.0
@export var antenna_length: float = 5.0
@export var centre_forward: float = 1.5

# --- Locomotion (LIVE) — §11.2 caste stats ---
@export var move_speed: float = 40.0
## When on, forward speed and turn rate share one budget (see HarnessSim.step).
## Turns the turn-rate capability gate into a time cost — measured 33% -> 100%
## for the single-sensor strategy at 180 deg/s, at 2.5x the travel time.
@export var speed_turn_coupling: bool = true
@export var max_turn_rate_deg: float = 180.0
## Calibrated against the difference-form bias (see HarnessSim._decide).
## Success saturates at ~98% from gain 4 upward; 8 is comfortably inside the
## plateau without being so high that every reading pins the turn rate.
@export var klino_gain: float = 8.0

# --- Body sweep, brains B and D (LIVE) ---
## The paper's "sinusoidal" module: antennae held rigid, the BODY does the
## sweeping. Not a recovery behaviour — a continuous tracking mode.
@export var sweep_rate_deg: float = 60.0
@export var sweep_period_ticks: int = 15

# --- Sequential sampling, brain D (LIVE) ---
## Gain on the latched left/right difference. Sharply tuned: at a 540 deg/s
## caste, gain 3 gives 100% and gain 10 gives 12%. Worth a slider.
@export var temporal_gain: float = 10.0

## Per-caste max turn rate, parallel to `brains`. Turn rate gates which
## navigation strategies are available at all (README finding 6), so the harness
## needs to vary it per brain within one run to show that.
## With coupling on, a modest pivot rate is enough for every strategy, so these
## no longer need to differ. Raise the last one to watch the single-sensor ant
## get faster; turn coupling off to watch it fail outright below ~540.
@export var brain_turn_rate_deg: PackedFloat32Array = PackedFloat32Array([360.0, 360.0, 360.0, 360.0])

# --- EMA smoothing, brain C (LIVE) — §4.9 memory node stand-in ---
@export var ema_half_life_ticks: float = 8.0
@export var ema_signal_floor: float = 0.02

# --- Trial setup ---
@export var ants_per_brain: int = 32
@export var brains: PackedInt32Array = PackedInt32Array([0, 1, 2, 3])
@export var timeout_ticks: int = 3600
@export var world_seed: int = 12345


func clone() -> HarnessConfig:
	var copy: HarnessConfig = duplicate(true) as HarnessConfig
	return copy
