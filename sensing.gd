class_name Sensing
extends RefCounted

## Three-site contact olfaction — design brief §6.3, §6.4.
##
## Sites are fixed in ant-local space, so the plane-fit matrix is constant and
## its inverse is computed once here rather than per ant per tick. Runtime is
## three field lookups plus six multiply-adds plus one rotation.
##
## Local frame: +x is forward (heading), +y is the ant's right. Godot 2D has y
## down on screen, so rotating the heading vector by a positive angle turns
## toward the ant's right — which is why `right` sits at +antenna_angle and the
## bias signal (right - left) has the sign you want to feed straight into a turn
## rate with no negation.
##
## Why three sites and not two: the mean of two symmetric antennae equals the
## value at their midpoint, which lies on the heading axis. One axial point gives
## no forward derivative. The determinant below makes that concrete — it is
## 2 * yA * (xA - centre_forward), so it collapses to zero exactly when the
## centre site is collinear with the antenna midpoint, or when the antennae are
## not splayed at all.

var local_left: Vector2 = Vector2.ZERO
var local_right: Vector2 = Vector2.ZERO
var local_centre: Vector2 = Vector2.ZERO

## Coefficient rows of the inverted plane-fit matrix. Dotted with
## (C_left, C_right, C_centre) they give the local gradient components.
var gx_coef: Vector3 = Vector3.ZERO
var gy_coef: Vector3 = Vector3.ZERO

var determinant: float = 0.0
var degenerate: bool = false

const MIN_DET: float = 1.0e-6


func configure(antenna_angle_deg: float, antenna_length: float, centre_forward: float) -> void:
	var a: float = deg_to_rad(antenna_angle_deg)
	var ca: float = cos(a)
	var sa: float = sin(a)
	local_right = Vector2(ca * antenna_length, sa * antenna_length)
	local_left = Vector2(ca * antenna_length, -sa * antenna_length)
	local_centre = Vector2(centre_forward, 0.0)
	_solve_basis()


## General 3x3 inverse of [[1, xL, yL], [1, xR, yR], [1, xC, yC]].
## The symmetric default layout collapses this to
##     gy = (C_right - C_left) / (2 * yA)
##     gx = ((C_left + C_right) / 2 - C_centre) / (xA - centre_forward)
## but the general form is kept so asymmetric layouts (caste variation, a damaged
## antenna) work without a special case.
func _solve_basis() -> void:
	var b: float = local_left.x
	var c: float = local_left.y
	var e: float = local_right.x
	var f: float = local_right.y
	var h: float = local_centre.x
	var i: float = local_centre.y

	determinant = (e * i - f * h) - b * (i - f) + c * (h - e)
	if absf(determinant) < MIN_DET:
		degenerate = true
		gx_coef = Vector3.ZERO
		gy_coef = Vector3.ZERO
		return
	degenerate = false
	var inv_det: float = 1.0 / determinant
	# Row 1 of the adjugate -> gradient x. Row 2 -> gradient y.
	gx_coef = Vector3(f - i, i - c, c - f) * inv_det
	gy_coef = Vector3(h - e, b - h, e - b) * inv_det


## World positions of the three receptor sites for an ant at `pos` with the given
## heading basis. Order is (left, right, centre).
func site_positions(pos: Vector2, cos_h: float, sin_h: float) -> PackedVector2Array:
	var out: PackedVector2Array = PackedVector2Array()
	var _ok: int = out.resize(3)
	out[0] = pos + _rotate(local_left, cos_h, sin_h)
	out[1] = pos + _rotate(local_right, cos_h, sin_h)
	out[2] = pos + _rotate(local_centre, cos_h, sin_h)
	return out


## Raw (pre-receptor) concentrations at the three sites, as (left, right, centre).
func sample_raw(field: DiffusionField, ch: int, pos: Vector2, cos_h: float, sin_h: float) -> Vector3:
	var wl: Vector2 = pos + _rotate(local_left, cos_h, sin_h)
	var wr: Vector2 = pos + _rotate(local_right, cos_h, sin_h)
	var wc: Vector2 = pos + _rotate(local_centre, cos_h, sin_h)
	return Vector3(field.sample(ch, wl), field.sample(ch, wr), field.sample(ch, wc))


## Ant-relative gradient from three transduced readings. Six multiply-adds.
func gradient(readings: Vector3) -> Vector2:
	return Vector2(gx_coef.dot(readings), gy_coef.dot(readings))


func _rotate(v: Vector2, cos_h: float, sin_h: float) -> Vector2:
	return Vector2(v.x * cos_h - v.y * sin_h, v.x * sin_h + v.y * cos_h)
