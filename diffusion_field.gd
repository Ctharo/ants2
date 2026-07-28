class_name DiffusionField
extends RefCounted

## Molecular diffusion field — design brief §7.
##
## dC/dt = D grad^2 C - lambda C + S    (advection deferred, §7.4 step 4)
##
## Storage notes:
##   - Both ping-pong buffers for every channel live in ONE flat
##     PackedFloat32Array. Swapping is an integer flip of `_front`, so it never
##     copies. Swapping two member Packed arrays would trigger a copy-on-write
##     duplication of the whole grid on the next store.
##   - All grid access goes through the member arrays directly. Nothing is
##     aliased into a local first.
##
## Determinism notes (§3.1):
##   - `exp()` is called only in set_channel_params, never per step. Decay ships
##     as a precomputed per-step multiplier. This is the one place the brief's
##     lambda notation would have put a transcendental inside the sim loop.
##   - Everything else in the step is add/multiply on float32. Bit-identical
##     across platforms.

const TILE_SHIFT: int = 4
const TILE_SIZE: int = 1 << TILE_SHIFT
const MAX_ALPHA: float = 0.25  # explicit 2D diffusion stability limit, §7.3

var width: int = 0
var height: int = 0
var cell_size: float = 8.0
var channel_count: int = 0
var cell_count: int = 0
var tiles_x: int = 0
var tiles_y: int = 0
var tile_count: int = 0
var epsilon: float = 1.0e-12

## Cost readout for §9.1: active_tiles summed over channels, last step.
var last_active_tiles: int = 0

var _cells: PackedFloat32Array = PackedFloat32Array()
## Ground deposit, one buffer per channel. Never diffuses — only decays in
## place — so it needs no ping-pong. This is what an ant lays when it emits.
var _deposit: PackedFloat32Array = PackedFloat32Array()
var _has_deposit: PackedByteArray = PackedByteArray()
var _deposit_decay: PackedFloat32Array = PackedFloat32Array()
var _evap_rate: PackedFloat32Array = PackedFloat32Array()
var _scratch: PackedFloat32Array = PackedFloat32Array()
var _hot: PackedByteArray = PackedByteArray()
var _proc1: PackedByteArray = PackedByteArray()
var _proc2: PackedByteArray = PackedByteArray()
var _touched: PackedByteArray = PackedByteArray()
var _alpha: PackedFloat32Array = PackedFloat32Array()
var _decay_per_step: PackedFloat32Array = PackedFloat32Array()
var _substeps: int = 1
var _front: int = 0


func configure(p_width: int, p_height: int, p_cell_size: float, p_channels: int) -> void:
	width = p_width
	height = p_height
	cell_size = p_cell_size
	channel_count = p_channels
	cell_count = width * height
	tiles_x = int(ceil(float(width) / float(TILE_SIZE)))
	tiles_y = int(ceil(float(height) / float(TILE_SIZE)))
	tile_count = tiles_x * tiles_y

	var _r0: int = _cells.resize(2 * channel_count * cell_count)
	var _r1: int = _scratch.resize(cell_count)
	var _d0: int = _deposit.resize(channel_count * cell_count)
	var _d1: int = _has_deposit.resize(channel_count)
	var _d2: int = _deposit_decay.resize(channel_count)
	var _d3: int = _evap_rate.resize(channel_count)
	_deposit.fill(0.0)
	_has_deposit.fill(0)
	_deposit_decay.fill(1.0)
	_evap_rate.fill(0.0)
	var _r2: int = _hot.resize(tile_count)
	var _r3: int = _proc1.resize(tile_count)
	var _r4: int = _proc2.resize(tile_count)
	var _r5: int = _touched.resize(channel_count * tile_count)
	var _r6: int = _alpha.resize(channel_count)
	var _r7: int = _decay_per_step.resize(channel_count)

	_cells.fill(0.0)
	_scratch.fill(0.0)
	_hot.fill(0)
	_proc1.fill(0)
	_proc2.fill(0)
	_touched.fill(0)
	_alpha.fill(0.0)
	_decay_per_step.fill(1.0)
	_front = 0
	last_active_tiles = 0


## Returns the *effective* diffusivity after the stability clamp, so callers can
## tell the player their D was reduced rather than letting the field diverge.
func set_channel_params(ch: int, diffusivity: float, decay_rate: float, dt: float, substeps: int) -> float:
	_substeps = maxi(1, substeps)
	var sub_dt: float = dt / float(_substeps)
	var a: float = diffusivity * sub_dt / (cell_size * cell_size)
	var effective_d: float = diffusivity
	if a > MAX_ALPHA:
		a = MAX_ALPHA
		effective_d = MAX_ALPHA * cell_size * cell_size / sub_dt
	_alpha[ch] = a
	_decay_per_step[ch] = exp(-decay_rate * dt)
	return effective_d


## Give a channel a ground layer. World channels (food, corpses, the nest) emit
## straight into the air and skip this; colony channels are deposited.
##
## The two rates control different things and that separation is the point:
##   `vapour` diffusivity (set_channel_params) sets the RECRUITMENT RADIUS —
##   how far off a trail an ant can be and still smell it.
##   `deposit_decay_per_step` sets TRAIL LIFETIME — how long the line survives
##   without being refreshed.
## They are dominant rather than strictly orthogonal: deposit decay also drops
## the vapour amplitude, so a fading trail narrows against a fixed detection
## floor before it disappears. Measured, lifetime varies 13x across deposit decay
## and 1.5x across vapour diffusivity.
func set_deposit_params(ch: int, deposit_decay_per_step: float, evaporation_rate: float) -> void:
	_has_deposit[ch] = 1
	_deposit_decay[ch] = deposit_decay_per_step
	_evap_rate[ch] = evaporation_rate


func emit_deposit(ch: int, cells: PackedInt32Array, total_amount: float) -> void:
	if cells.is_empty():
		return
	var base: int = ch * cell_count
	var tbase: int = ch * tile_count
	var per_cell: float = total_amount / float(cells.size())
	for k: int in range(cells.size()):
		var i: int = cells[k]
		_deposit[base + i] = _deposit[base + i] + per_cell
		var tx: int = (i % width) >> TILE_SHIFT
		var ty: int = (i / width) >> TILE_SHIFT
		_touched[tbase + ty * tiles_x + tx] = 1


func deposit_value(ch: int, x: int, y: int) -> float:
	return _deposit[ch * cell_count + y * width + x]


## Set the vapour decay multiplier directly, bypassing exp(). Used where level
## data specifies a per-step multiplier rather than a rate (§3.1).
func set_vapour_decay(ch: int, decay_per_step: float) -> void:
	_decay_per_step[ch] = decay_per_step


func clear() -> void:
	_cells.fill(0.0)
	_deposit.fill(0.0)
	_touched.fill(0)
	_front = 0
	last_active_tiles = 0


# --- Sources ---------------------------------------------------------------

## Precompute the cell indices covered by a circular emitter once, so the per
## step scatter is a straight loop with no geometry in it.
func build_disc_cells(world_pos: Vector2, radius: float) -> PackedInt32Array:
	var out: PackedInt32Array = PackedInt32Array()
	var min_x: int = clampi(int(floor((world_pos.x - radius) / cell_size)), 0, width - 1)
	var max_x: int = clampi(int(floor((world_pos.x + radius) / cell_size)), 0, width - 1)
	var min_y: int = clampi(int(floor((world_pos.y - radius) / cell_size)), 0, height - 1)
	var max_y: int = clampi(int(floor((world_pos.y + radius) / cell_size)), 0, height - 1)
	var r2: float = radius * radius
	for y: int in range(min_y, max_y + 1):
		for x: int in range(min_x, max_x + 1):
			var centre: Vector2 = Vector2((float(x) + 0.5) * cell_size, (float(y) + 0.5) * cell_size)
			if centre.distance_squared_to(world_pos) <= r2:
				out.append(y * width + x)
	if out.is_empty():
		var fx: int = clampi(int(world_pos.x / cell_size), 0, width - 1)
		var fy: int = clampi(int(world_pos.y / cell_size), 0, height - 1)
		out.append(fy * width + fx)
	return out


## Deposit `total_amount` spread evenly over the given cells, into the front
## buffer, so it diffuses on this step.
func emit(ch: int, cells: PackedInt32Array, total_amount: float) -> void:
	if cells.is_empty():
		return
	var base: int = (_front * channel_count + ch) * cell_count
	var tbase: int = ch * tile_count
	var per_cell: float = total_amount / float(cells.size())
	for k: int in range(cells.size()):
		var i: int = cells[k]
		_cells[base + i] = _cells[base + i] + per_cell
		# A source landing in a retired tile must wake it, or the next
		# _mark_hot pass will never look at it.
		var tx: int = (i % width) >> TILE_SHIFT
		var ty: int = (i / width) >> TILE_SHIFT
		_touched[tbase + ty * tiles_x + tx] = 1


# --- Sampling --------------------------------------------------------------

func sample(ch: int, world_pos: Vector2) -> float:
	var gx: float = world_pos.x / cell_size - 0.5
	var gy: float = world_pos.y / cell_size - 0.5
	var x0: int = int(floor(gx))
	var y0: int = int(floor(gy))
	var fx: float = gx - float(x0)
	var fy: float = gy - float(y0)
	var x1: int = clampi(x0 + 1, 0, width - 1)
	var y1: int = clampi(y0 + 1, 0, height - 1)
	x0 = clampi(x0, 0, width - 1)
	y0 = clampi(y0, 0, height - 1)
	var base: int = (_front * channel_count + ch) * cell_count
	var c00: float = _cells[base + y0 * width + x0]
	var c10: float = _cells[base + y0 * width + x1]
	var c01: float = _cells[base + y1 * width + x0]
	var c11: float = _cells[base + y1 * width + x1]
	var top: float = c00 + (c10 - c00) * fx
	var bottom: float = c01 + (c11 - c01) * fx
	return top + (bottom - top) * fy


func cell_value(ch: int, x: int, y: int) -> float:
	var base: int = (_front * channel_count + ch) * cell_count
	return _cells[base + y * width + x]


func max_value(ch: int) -> float:
	var base: int = (_front * channel_count + ch) * cell_count
	var best: float = 0.0
	for i: int in range(cell_count):
		var v: float = _cells[base + i]
		if v > best:
			best = v
	return best


# --- Step ------------------------------------------------------------------

func step() -> void:
	last_active_tiles = 0
	for ch: int in range(channel_count):
		_step_channel(ch)
	if _substeps % 2 == 1:
		_front = 1 - _front


func _step_channel(ch: int) -> void:
	var tbase: int = ch * tile_count
	var front_base: int = (_front * channel_count + ch) * cell_count
	var back_base: int = ((1 - _front) * channel_count + ch) * cell_count

	_mark_hot(ch, front_base, tbase)
	_proc1 = _dilated(_hot)
	_proc2 = _dilated(_proc1)
	_retire(ch, front_base, back_base, tbase)

	# Separable diffusion (§7.3 step 2). Horizontal runs over the wider set so
	# that the vertical pass, which reads scratch one cell above and below, only
	# ever touches scratch that was written this step.
	if _has_deposit[ch] == 1:
		_step_deposit(ch, front_base)

	var alpha: float = _alpha[ch]
	var a_base: int = front_base
	var b_base: int = back_base
	for s: int in range(_substeps):
		_pass_horizontal(a_base, alpha)
		_pass_vertical(b_base, alpha)
		var swap: int = a_base
		a_base = b_base
		b_base = swap
	# Result now lives in a_base.
	_finish(ch, a_base, tbase)


## Decay the ground layer in place and let it evaporate into the air. No
## diffusion pass — a real deposit does not spread laterally, only its vapour
## does. That is what keeps an unreinforced trail a sharp line getting fainter
## rather than a widening smear: measured, half-peak width holds at one cell for
## 60 s where the single-layer model blurs from 24 to 200 world units.
func _step_deposit(ch: int, vapour_base: int) -> void:
	var dep_base: int = ch * cell_count
	var decay: float = _deposit_decay[ch]
	var evap: float = _evap_rate[ch]
	var eps: float = epsilon
	for t: int in range(tile_count):
		if _proc1[t] == 0:
			continue
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		for y: int in range(y0, y1):
			var drow: int = dep_base + y * width
			var vrow: int = vapour_base + y * width
			for x: int in range(x0, x1):
				var d: float = _deposit[drow + x] * decay
				if d <= eps:
					d = 0.0
				_deposit[drow + x] = d
				_cells[vrow + x] = _cells[vrow + x] + evap * d


func _mark_hot(ch: int, base: int, tbase: int) -> void:
	_hot.fill(0)
	for t: int in range(tile_count):
		if _touched[tbase + t] == 0:
			continue
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		var found: bool = false
		var dep_base: int = ch * cell_count
		var check_deposit: bool = _has_deposit[ch] == 1
		for y: int in range(y0, y1):
			var row: int = base + y * width
			var drow: int = dep_base + y * width
			for x: int in range(x0, x1):
				if _cells[row + x] > epsilon:
					found = true
					break
				if check_deposit and _deposit[drow + x] > epsilon:
					found = true
					break
			if found:
				break
		if found:
			_hot[t] = 1


## One-tile halo (§7.4): a tile neighbouring a hot tile is processed so the
## plume can spread into fresh territory.
func _dilated(source: PackedByteArray) -> PackedByteArray:
	var out: PackedByteArray = PackedByteArray()
	var _ok: int = out.resize(tile_count)
	out.fill(0)
	for ty: int in range(tiles_y):
		for tx: int in range(tiles_x):
			if source[ty * tiles_x + tx] == 0:
				continue
			var y_lo: int = maxi(ty - 1, 0)
			var y_hi: int = mini(ty + 1, tiles_y - 1)
			var x_lo: int = maxi(tx - 1, 0)
			var x_hi: int = mini(tx + 1, tiles_x - 1)
			for ny: int in range(y_lo, y_hi + 1):
				for nx: int in range(x_lo, x_hi + 1):
					out[ny * tiles_x + nx] = 1
	return out


## Tiles written last step but not processed this step are zeroed in both
## buffers, so nothing outside the processed set can hold stale values. The mass
## discarded here is bounded by epsilon per cell — that is what pruning is.
func _retire(ch: int, base_a: int, base_b: int, tbase: int) -> void:
	for t: int in range(tile_count):
		if _touched[tbase + t] == 0 or _proc1[t] == 1:
			continue
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		var dep_base: int = ch * cell_count
		for y: int in range(y0, y1):
			var row: int = y * width
			for x: int in range(x0, x1):
				_cells[base_a + row + x] = 0.0
				_cells[base_b + row + x] = 0.0
				_deposit[dep_base + row + x] = 0.0


func _pass_horizontal(base: int, alpha: float) -> void:
	for t: int in range(tile_count):
		if _proc2[t] == 0:
			continue
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		for y: int in range(y0, y1):
			var row: int = y * width
			for x: int in range(x0, x1):
				var i: int = row + x
				var c: float = _cells[base + i]
				# Neumann (zero-flux) walls: odour piles up at map edges rather
				# than leaking out of the world.
				var lft: float = _cells[base + i - 1] if x > 0 else c
				var rgt: float = _cells[base + i + 1] if x < width - 1 else c
				_scratch[i] = c + alpha * (lft - 2.0 * c + rgt)


func _pass_vertical(base: int, alpha: float) -> void:
	for t: int in range(tile_count):
		if _proc1[t] == 0:
			continue
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		for y: int in range(y0, y1):
			var row: int = y * width
			for x: int in range(x0, x1):
				var i: int = row + x
				var c: float = _scratch[i]
				var up: float = _scratch[i - width] if y > 0 else c
				var dn: float = _scratch[i + width] if y < height - 1 else c
				_cells[base + i] = c + alpha * (up - 2.0 * c + dn)


func _finish(ch: int, base: int, tbase: int) -> void:
	var decay: float = _decay_per_step[ch]
	var eps: float = epsilon
	var active: int = 0
	for t: int in range(tile_count):
		_touched[tbase + t] = _proc1[t]
		if _proc1[t] == 0:
			continue
		active += 1
		var tx: int = t % tiles_x
		var ty: int = t / tiles_x
		var x0: int = tx << TILE_SHIFT
		var y0: int = ty << TILE_SHIFT
		var x1: int = mini(x0 + TILE_SIZE, width)
		var y1: int = mini(y0 + TILE_SIZE, height)
		for y: int in range(y0, y1):
			var row: int = base + y * width
			for x: int in range(x0, x1):
				var v: float = _cells[row + x] * decay
				_cells[row + x] = v if v > eps else 0.0
	last_active_tiles += active
