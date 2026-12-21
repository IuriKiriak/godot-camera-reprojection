extends SubViewport
## Render only the rays covering the old and new silhouettes, including the background.

const MARGIN := 20
const TILE := 64
const MAX_FRACTION := 0.40

var region := Rect2i()
var render_scale := 1.0
var _camera := Camera3D.new()
var _screen: Vector2i
var _screen_f := Vector2.ZERO
var _half_screen := Vector2.ZERO
var _screen_rect := Rect2()
var _max_area := 0.0
var _focal := 0.0
var _near := 0.05
var _far := 4000.0
var _units := 0.0
var _alloc_size := Vector2i.ZERO
var _configured := false
var _source_valid := false
var _source_bounds := Rect2()
var _source_feet := Vector3.ZERO
var _source_radius := 0.0
var _source_height := 0.0


func _init() -> void:
	name = "FocusRender"
	gui_disable_input = true
	render_target_update_mode = UPDATE_DISABLED
	add_child(_camera)


func configure(view: Viewport, lens: Camera3D, screen: Vector2i, focal: float) -> void:
	sync_quality(view)
	_camera.cull_mask = lens.cull_mask
	_camera.environment = lens.environment
	_camera.attributes = lens.attributes
	_near = lens.near
	_far = lens.far
	_camera.near = _near
	_camera.far = _far
	_camera.make_current()
	_screen = screen
	_screen_f = Vector2(screen)
	_half_screen = _screen_f * 0.5
	_screen_rect = Rect2(Vector2.ZERO, _screen_f)
	_max_area = float(screen.x * screen.y) * MAX_FRACTION
	_focal = focal
	_units = _near / focal
	_alloc_size = size
	_source_valid = false
	_configured = false


func sync_quality(view: Viewport) -> void:
	msaa_3d = view.msaa_3d
	screen_space_aa = view.screen_space_aa
	use_debanding = view.use_debanding
	use_occlusion_culling = view.use_occlusion_culling
	mesh_lod_threshold = view.mesh_lod_threshold
	anisotropic_filtering_level = view.anisotropic_filtering_level
	positional_shadow_atlas_size = view.positional_shadow_atlas_size
	positional_shadow_atlas_16_bits = view.positional_shadow_atlas_16_bits
	positional_shadow_atlas_quad_0 = view.positional_shadow_atlas_quad_0
	positional_shadow_atlas_quad_1 = view.positional_shadow_atlas_quad_1
	positional_shadow_atlas_quad_2 = view.positional_shadow_atlas_quad_2
	positional_shadow_atlas_quad_3 = view.positional_shadow_atlas_quad_3
	vrs_mode = view.vrs_mode
	vrs_update_mode = view.vrs_update_mode
	vrs_texture = view.vrs_texture
	# Avoid temporal FSR 2.2 smear on a per-frame shifted frustum crop; spatial FSR 1.0 is safe.
	if view.scaling_3d_mode == Viewport.SCALING_3D_MODE_FSR2:
		scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
		scaling_3d_scale = 1.0
		render_scale = 1.0
	else:
		scaling_3d_mode = view.scaling_3d_mode
		scaling_3d_scale = view.scaling_3d_scale
		fsr_sharpness = view.fsr_sharpness
		render_scale = view.scaling_3d_scale


func reset_history() -> void:
	_source_valid = false


func _bounds(view: Transform3D, feet: Vector3, radius: float, radius_sq: float,
		near_pad: float, top_offset: float) -> Rect2:
	# Project the tangent rays of the two sphere caps of an upright capsule.
	var bottom := view * (feet + Vector3(0.0, radius, 0.0))
	var top := view * (feet + Vector3(0.0, top_offset, 0.0))
	var bottom_depth := -bottom.z
	var top_depth := -top.z
	if maxf(bottom_depth, top_depth) + radius < _near:
		return Rect2()
	if bottom_depth <= near_pad or top_depth <= near_pad:
		return _screen_rect

	var d0 := bottom_depth * bottom_depth - radius_sq
	var s0 := _focal / d0
	var p0 := _half_screen + Vector2(bottom.x, -bottom.y) * (bottom_depth * s0)
	var e0 := Vector2(sqrt(d0 + bottom.x * bottom.x), sqrt(d0 + bottom.y * bottom.y)) * (radius * s0)
	var cap0 := Rect2(p0 - e0, 2.0 * e0)

	var d1 := top_depth * top_depth - radius_sq
	var s1 := _focal / d1
	var p1 := _half_screen + Vector2(top.x, -top.y) * (top_depth * s1)
	var e1 := Vector2(sqrt(d1 + top.x * top.x), sqrt(d1 + top.y * top.y)) * (radius * s1)
	return cap0.merge(Rect2(p1 - e1, 2.0 * e1))


func prepare(old_view: Transform3D, pose: Transform3D, camera_moved: bool,
		old_feet: Vector3, feet: Vector3, radius: float, height: float) -> bool:
	# Include old screen coordinates as well as the old object in the new view.
	# Transparent outlines can follow background depth instead of the mesh.
	var radius_sq := radius * radius
	var near_pad := _near + radius
	var top_offset := height - radius
	var view := pose.inverse() if camera_moved else old_view
	var bounds := _bounds(view, feet, radius, radius_sq, near_pad, top_offset)
	if camera_moved and old_feet != feet:
		var previous := _bounds(view, old_feet, radius, radius_sq, near_pad, top_offset)
		if previous.has_area():
			bounds = bounds.merge(previous) if bounds.has_area() else previous
	if not _source_valid or _source_feet != old_feet \
			or _source_radius != radius or _source_height != height:
		_source_bounds = _bounds(old_view, old_feet, radius, radius_sq, near_pad, top_offset)
		_source_feet = old_feet
		_source_radius = radius
		_source_height = height
		_source_valid = true
	if _source_bounds.has_area():
		bounds = bounds.merge(_source_bounds) if bounds.has_area() else _source_bounds
	var visible := bounds.intersection(_screen_rect)
	if not visible.has_area():
		region = Rect2i()
		return true
	var req_x := int(ceilf(visible.size.x)) + 2 * MARGIN
	var req_y := int(ceilf(visible.size.y)) + 2 * MARGIN
	var pixels := Vector2i((req_x + TILE - 1) & ~(TILE - 1), (req_y + TILE - 1) & ~(TILE - 1))
	if pixels.x * pixels.y > _max_area:
		return false
	# Keep the allocation across small changes of zoom and subpixel movement.
	if _configured and pixels.x <= _alloc_size.x and pixels.y <= _alloc_size.y \
			and pixels.x >= _alloc_size.x - TILE and pixels.y >= _alloc_size.y - TILE:
		pixels = _alloc_size
	var start := Vector2i(visible.get_center().round()) - pixels / 2
	var next := Rect2i(start, pixels)
	if not _configured or region != next:
		if _alloc_size != pixels:
			size = pixels
			_alloc_size = pixels
		# A shifted frustum selects exactly the same pixel rays as the full view.
		var shift := Vector2(next.get_center()) - _half_screen
		_camera.set_frustum(pixels.y * _units, Vector2(shift.x, -shift.y) * _units,
				_near, _far)
		region = next
		_configured = true
	_camera.global_transform = pose
	render_target_update_mode = UPDATE_ONCE
	return true
