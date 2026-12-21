extends Node
## Attach to a Camera3D. Optionally follow perspective camera changes in the same viewport.

signal active_changed(active: bool)
## Screen rectangle of the last 3D pass, in pixels. Empty means native.
signal render_region_changed(region: Rect2i)
## Internal 3D scaling factor of the last 3D pass. Zero means native viewport scale.
signal render_scale_changed(scale: float)

const DepthCapture := preload("depth_capture.gd")
const FocusView := preload("focus_view.gd")
const REPROJECT := preload("reproject.gdshader")
const BORDER := 0.02
const MAX_TURN := deg_to_rad(1.8)
const MIN_TURN_TRACE := 1.0 + 2.0 * cos(MAX_TURN)
const MAX_TRAVEL := 0.32
const MAX_TRAVEL_SQ := MAX_TRAVEL * MAX_TRAVEL
const MAX_DOLLY := 0.12

## Turn off to return rendering to the parent viewport. Input and simulation stay with the host.
@export var enabled := true
## Disable only the warp to compare with holding the previous image at the same render rate.
@export var reproject_motion := true:
	set(value):
		if reproject_motion == value:
			return
		reproject_motion = value
		if _capture != null:
			_capture.enabled = value
		if value:
			_capture_confirmed = false
			invalidate()
## Zero follows the output cadence using auto_interval. A positive value sets a manual target.
@export_range(0, 240, 1, "or_greater") var world_fps := 0:
	set(value):
		if world_fps == maxi(value, 0):
			return
		world_fps = maxi(value, 0)
		_reset_cadence()
## Maximum number of output frames per full render in Auto, including the full frame.
@export_range(2, 4, 1) var auto_interval := 2:
	set(value):
		var interval := clampi(value, 2, 4)
		if auto_interval == interval:
			return
		auto_interval = interval
		if world_fps == 0:
			_reset_cadence()
## Follow camera handoffs in this viewport. Use only one presenter per viewport.
@export var follow_current_camera := false
## Optional upright actor. The origin is at its feet. The region is redrawn on intermediate frames.
@export var focus_target: Node3D:
	set(value):
		if focus_target == value:
			return
		focus_target = value
		invalidate()
@export_range(0.05, 5.0, 0.01, "or_greater") var focus_radius := 0.64
@export_range(0.1, 10.0, 0.01, "or_greater") var focus_height := 1.96

var full_frames := 0
var warped_frames := 0
var held_frames := 0
var focus_frames := 0
var active := false
## Full, reprojected and repeated frames per second, sampled while active.
var last_rates := Vector3i.ZERO

var _tree: SceneTree
var _view: Viewport
var _host: Camera3D
var _player: Camera3D
var _world: SubViewport
var _focus: FocusView
var _feet: Vector3
var _had_focus := false
var _region := Rect2i()
var _focus_rect := Rect2i()
var _world_region := Rect2i()
var _lens: Camera3D
var _layer: CanvasLayer
var _material: ShaderMaterial
var _capture: DepthCapture
var _size := Vector2i.ZERO
var _focal_px := 0.0
var _pose: Transform3D
var _pose_inv := Transform3D.IDENTITY
var _phase := 0.0
var _valid := false
var _depth_bound := false
var _warping := false
var _motion_mode := 0
var _capture_confirmed := false
var _last_capture := 0
var _missing := 0
var _fov := 0.0
var _near := 0.0
var _far := 0.0
var _keep_aspect := -1
var _cull_mask := 0
var _environment: Environment
var _attributes: CameraAttributes
var _msaa_3d := -1
var _screen_space_aa := -1
var _use_debanding := false
var _use_occlusion_culling := false
var _mesh_lod_threshold := -1.0
var _aniso := -1
var _shadow_atlas_size := -1
var _shadow_atlas_16 := false
var _shadow_quad_0 := -1
var _shadow_quad_1 := -1
var _shadow_quad_2 := -1
var _shadow_quad_3 := -1
var _vrs_mode := -1
var _vrs_update_mode := -1
var _vrs_texture: Texture2D
var _scaling_mode := -1
var _scaling_scale := -1.0
var _fsr_sharpness := -1.0
var _render_scale := 0.0
var _elapsed := 0.0
var _sample_start := Vector3i.ZERO


func _ready() -> void:
	_tree = get_tree()
	_host = get_parent() as Camera3D
	_player = _host
	_view = get_viewport()
	if _player == null or RenderingServer.get_current_rendering_method() != "forward_plus" \
			or RenderingServer.get_rendering_device() == null:
		set_process(false)
		return
	process_mode = PROCESS_MODE_ALWAYS
	process_priority = 1000
	set_process(true)


func _exit_tree() -> void:
	request_ready()
	_deactivate()
	if _capture != null:
		_lens.compositor = null
		_material.set_shader_parameter(&"history_depth", null)
		_capture.release()
		_capture = null
		if _focus != null:
			_material.set_shader_parameter(&"history_color", null)
			_material.set_shader_parameter(&"focus_color", null)
			remove_child(_focus)
			_focus.queue_free()
			_focus = null
		remove_child(_layer)
		_layer.queue_free()
		_layer = null
		remove_child(_world)
		_world.queue_free()
		_world = null
		_lens = null
		_material = null
		_environment = null
		_attributes = null
		_vrs_texture = null
		_size = Vector2i.ZERO
		_keep_aspect = -1
		_warping = false
		_motion_mode = 0
		_depth_bound = false
		_capture_confirmed = false
		_missing = 0
	_tree = null


func invalidate() -> void:
	_valid = false
	_phase = 0.0


func _reset_cadence() -> void:
	invalidate()
	last_rates = Vector3i.ZERO
	_elapsed = 0.0
	_sample_start = Vector3i(full_frames, warped_frames, held_frames)


func _process(delta: float) -> void:
	if not enabled:
		_deactivate()
		return
	var current := _view.get_camera_3d() if follow_current_camera else _host
	if current != _player:
		_player = current
		invalidate()
	if not is_instance_valid(_player):
		_deactivate()
		return
	var fov := _player.fov
	if not _can_present(fov):
		_deactivate()
		return
	var size := Vector2i(_view.get_visible_rect().size)
	if size.x < 2 or size.y < 2:
		_deactivate()
		return
	if not active:
		_activate()
	if _scaling_changed():
		_sync_viewport_quality(_world)
		if _focus != null:
			_focus.sync_quality(_view)
		_material.set_shader_parameter(&"history_depth", null)
		_depth_bound = false
		invalidate()
	if size != _size or _lens_changed(fov):
		_resize(size, fov)
	var time_scale := Engine.time_scale
	var seconds := delta if time_scale == 1.0 else delta / maxf(time_scale, 0.001)
	_present(seconds)
	_sample_rates(seconds)


func _can_present(fov: float) -> bool:
	return not _tree.paused \
			and (follow_current_camera or _player.is_current()) \
			and (active or not _view.disable_3d) \
			and (Engine.max_fps == 0 or Engine.max_fps > world_fps) \
			and _player.projection == Camera3D.PROJECTION_PERSPECTIVE and fov < 170.0 \
			and _player.compositor == null \
			and not _view.use_xr and not _view.use_taa


func _activate() -> void:
	if _world == null:
		_create_surface()
	_view.disable_3d = true
	_layer.show()
	active = true
	_elapsed = 0.0
	_sample_start = Vector3i(full_frames, warped_frames, held_frames)
	invalidate()
	active_changed.emit(true)


func _deactivate() -> void:
	if not active:
		return
	active = false
	_world.render_target_update_mode = SubViewport.UPDATE_DISABLED
	if _focus != null:
		_focus.render_target_update_mode = SubViewport.UPDATE_DISABLED
	_set_region(Rect2i(), false)
	_set_render_scale(0.0)
	_layer.hide()
	_view.disable_3d = false
	invalidate()
	active_changed.emit(false)


func _scaling_changed() -> bool:
	return _view.scaling_3d_mode != _scaling_mode \
			or _view.scaling_3d_scale != _scaling_scale \
			or _view.fsr_sharpness != _fsr_sharpness


func _quality_changed() -> bool:
	return _scaling_changed() \
			or _view.msaa_3d != _msaa_3d \
			or _view.screen_space_aa != _screen_space_aa \
			or _view.use_debanding != _use_debanding \
			or _view.use_occlusion_culling != _use_occlusion_culling \
			or _view.mesh_lod_threshold != _mesh_lod_threshold \
			or _view.anisotropic_filtering_level != _aniso \
			or _view.positional_shadow_atlas_size != _shadow_atlas_size \
			or _view.positional_shadow_atlas_16_bits != _shadow_atlas_16 \
			or _view.positional_shadow_atlas_quad_0 != _shadow_quad_0 \
			or _view.positional_shadow_atlas_quad_1 != _shadow_quad_1 \
			or _view.positional_shadow_atlas_quad_2 != _shadow_quad_2 \
			or _view.positional_shadow_atlas_quad_3 != _shadow_quad_3 \
			or _view.vrs_mode != _vrs_mode \
			or _view.vrs_update_mode != _vrs_update_mode \
			or _view.vrs_texture != _vrs_texture


func _sync_viewport_quality(target: SubViewport) -> void:
	_msaa_3d = _view.msaa_3d
	_screen_space_aa = _view.screen_space_aa
	_use_debanding = _view.use_debanding
	_use_occlusion_culling = _view.use_occlusion_culling
	_mesh_lod_threshold = _view.mesh_lod_threshold
	_aniso = _view.anisotropic_filtering_level
	_shadow_atlas_size = _view.positional_shadow_atlas_size
	_shadow_atlas_16 = _view.positional_shadow_atlas_16_bits
	_shadow_quad_0 = _view.positional_shadow_atlas_quad_0
	_shadow_quad_1 = _view.positional_shadow_atlas_quad_1
	_shadow_quad_2 = _view.positional_shadow_atlas_quad_2
	_shadow_quad_3 = _view.positional_shadow_atlas_quad_3
	_vrs_mode = _view.vrs_mode
	_vrs_update_mode = _view.vrs_update_mode
	_vrs_texture = _view.vrs_texture
	_scaling_mode = _view.scaling_3d_mode
	_scaling_scale = _view.scaling_3d_scale
	_fsr_sharpness = _view.fsr_sharpness
	target.msaa_3d = _msaa_3d
	target.screen_space_aa = _screen_space_aa
	target.use_debanding = _use_debanding
	target.use_occlusion_culling = _use_occlusion_culling
	target.mesh_lod_threshold = _mesh_lod_threshold
	target.anisotropic_filtering_level = _aniso
	target.positional_shadow_atlas_size = _shadow_atlas_size
	target.positional_shadow_atlas_16_bits = _shadow_atlas_16
	target.positional_shadow_atlas_quad_0 = _shadow_quad_0
	target.positional_shadow_atlas_quad_1 = _shadow_quad_1
	target.positional_shadow_atlas_quad_2 = _shadow_quad_2
	target.positional_shadow_atlas_quad_3 = _shadow_quad_3
	target.vrs_mode = _vrs_mode
	target.vrs_update_mode = _vrs_update_mode
	target.vrs_texture = _vrs_texture
	target.scaling_3d_mode = _scaling_mode
	target.scaling_3d_scale = _scaling_scale
	target.fsr_sharpness = _fsr_sharpness


func _create_surface() -> void:
	# Inherit World3D. The real camera remains current for picking, terrain and gameplay.
	_world = SubViewport.new()
	_world.name = "WorldRender"
	_world.render_target_update_mode = SubViewport.UPDATE_DISABLED
	_world.gui_disable_input = true
	_sync_viewport_quality(_world)
	add_child(_world)
	_capture = DepthCapture.new()
	_capture.enabled = reproject_motion
	_lens = Camera3D.new()
	_lens.compositor = Compositor.new()
	_lens.compositor.compositor_effects = [_capture]
	_world.add_child(_lens)
	_lens.make_current()
	_layer = CanvasLayer.new()
	_layer.name = "WorldImage"
	_layer.layer = -100
	add_child(_layer)
	_material = ShaderMaterial.new()
	_material.shader = REPROJECT
	var image := TextureRect.new()
	image.mouse_filter = Control.MOUSE_FILTER_IGNORE
	image.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	image.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	image.texture_repeat = CanvasItem.TEXTURE_REPEAT_DISABLED
	image.texture = _world.get_texture()
	image.material = _material
	_layer.add_child(image)
	image.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)


func _ensure_focus() -> void:
	if _focus != null:
		return
	_focus = FocusView.new()
	add_child(_focus)
	# The canvas default texture is unavailable in the vertex stage.
	_material.set_shader_parameter(&"history_color", _world.get_texture())
	_material.set_shader_parameter(&"focus_color", _focus.get_texture())
	_focus.configure(_view, _lens, _size, _focal_px)


func _lens_changed(fov: float) -> bool:
	return fov != _fov or _player.near != _near or _player.far != _far \
			or _player.keep_aspect != _keep_aspect or _player.cull_mask != _cull_mask \
			or _player.environment != _environment or _player.attributes != _attributes


func _resize(size: Vector2i, fov: float) -> void:
	_size = size
	_fov = fov
	_near = _player.near
	_far = _player.far
	_keep_aspect = _player.keep_aspect
	_cull_mask = _player.cull_mask
	_environment = _player.environment
	_attributes = _player.attributes
	# A few extra pixels around the image reveal scenery on small turns.
	var padded := size + Vector2i((Vector2(size) * BORDER).ceil()) * 2
	_world_region = Rect2i((size - padded) / 2, padded)
	if _world.size != padded:
		# The new texture is only valid after the resized viewport has drawn.
		_material.set_shader_parameter(&"history_depth", null)
		_depth_bound = false
		_world.size = padded
	var crop := Vector2(size) / Vector2(padded)
	var scale := crop.y if _keep_aspect == Camera3D.KEEP_HEIGHT else crop.x
	_lens.keep_aspect = _keep_aspect
	_lens.cull_mask = _cull_mask
	_lens.environment = _environment
	_lens.attributes = _attributes
	_lens.set_perspective(rad_to_deg(2.0 * atan(tan(deg_to_rad(_fov) * 0.5) / scale)),
			_near, _far)
	var projection := _lens.get_camera_projection()
	_focal_px = 0.5 * padded.x * projection.x.x
	if is_instance_valid(focus_target):
		if _focus == null:
			_ensure_focus()
		else:
			_focus.configure(_view, _lens, size, _focal_px)
	elif _focus != null:
		_focus.configure(_view, _lens, size, _focal_px)
	_material.set_shader_parameter(&"focal", 0.5 * Vector2(projection.x.x, -projection.y.y))
	_material.set_shader_parameter(&"crop", crop)
	_material.set_shader_parameter(&"inverse_range", Vector2(1.0 / _near - 1.0 / _far, 1.0 / _far))
	invalidate()


func _present(seconds: float) -> void:
	var pose := _player.get_camera_transform()
	if reproject_motion and _valid and not _capture_confirmed:
		var captures := _capture.capture_count()
		if captures == _last_capture:
			_missing += 1
			if _missing >= 4:
				push_warning("CameraReprojection: no new depth, restoring native 3D.")
				_deactivate()
				set_process(false)
				return
			invalidate()
		else:
			_last_capture = captures
			_capture_confirmed = true
			_missing = 0
	var tracked := is_instance_valid(focus_target) and focus_target.is_inside_tree()
	var feet := focus_target.global_position if tracked else Vector3.ZERO
	var step := 1.0 / auto_interval if world_fps == 0 else seconds * world_fps
	_phase += step
	# An early full render restarts the interval. Fixed targets use the nearest tick.
	if not _valid or _phase + 0.5 * step >= 1.0 or step >= 0.99 or tracked != _had_focus:
		_phase = _phase - 1.0 if _valid and tracked == _had_focus and step < 0.99 else 0.0
		_render_world(pose, tracked, feet)
		return
	var camera_moved := pose != _pose
	var focus_moved := tracked and _feet != feet
	if not reproject_motion or (not camera_moved and not focus_moved):
		_set_motion_mode(0)
		_warping = false
		_set_region(_region, false)
		held_frames += 1
		return
	var mode := 0
	var relative := Transform3D.IDENTITY
	if camera_moved:
		relative = _pose_inv * pose
		if _unsafe_motion(relative):
			_phase = 0.0
			_render_world(pose, tracked, feet)
			return
		mode = 1 if relative.origin == Vector3.ZERO else 2
	if tracked:
		_ensure_focus()
		if not _focus.prepare(_pose_inv, pose, camera_moved, _feet, feet,
				focus_radius, maxf(focus_height, 2.0 * focus_radius)):
			_phase = 0.0
			_render_world(pose, tracked, feet)
			return
	var rect := _focus.region if tracked else Rect2i()
	_set_region(rect, true)
	if rect.has_area():
		focus_frames += 1
	if mode == 2 and not _depth_bound:
		_material.set_shader_parameter(&"history_depth", _capture.texture)
		_depth_bound = true
	if mode > 0:
		_material.set_shader_parameter(&"to_source", relative)
	_set_motion_mode(mode)
	_warping = true
	warped_frames += 1


func _unsafe_motion(relative: Transform3D) -> bool:
	var b := relative.basis
	return relative.origin.length_squared() > MAX_TRAVEL_SQ \
			or absf(relative.origin.z) > MAX_DOLLY \
			or (b.x.x + b.y.y + b.z.z) < MIN_TURN_TRACE


func _render_world(pose: Transform3D, tracked: bool, feet: Vector3) -> void:
	if _quality_changed():
		_sync_viewport_quality(_world)
		if _focus != null:
			_focus.sync_quality(_view)
	_set_motion_mode(0)
	_warping = false
	_set_region(_world_region, false)
	_had_focus = tracked
	if tracked:
		_feet = feet
	_lens.global_transform = pose
	_world.render_target_update_mode = SubViewport.UPDATE_ONCE
	_pose = pose
	_pose_inv = pose.inverse()
	if _focus != null:
		_focus.reset_history()
	if reproject_motion:
		if not _capture_confirmed:
			_last_capture = _capture.capture_count()
		_capture_confirmed = false
	else:
		_capture_confirmed = true
	_valid = true
	full_frames += 1


func _set_region(region: Rect2i, focus: bool) -> void:
	var rect := region if focus else Rect2i()
	if _focus_rect != rect:
		_focus_rect = rect
		_material.set_shader_parameter(&"focus_rect", Vector4(rect.position.x, rect.position.y,
				rect.size.x, rect.size.y))
	# A frame without a 3D draw needs no change to the host's screen-space uniforms.
	if _region != region and (not focus or rect.has_area()):
		_region = region
		render_region_changed.emit(region)
	if focus and rect.has_area():
		_set_render_scale(_focus.render_scale)
	elif not focus:
		_set_render_scale(_scaling_scale if active else 0.0)


func _set_render_scale(scale: float) -> void:
	if scale != _render_scale:
		_render_scale = scale
		render_scale_changed.emit(scale)


func _set_motion_mode(mode: int) -> void:
	if mode != _motion_mode:
		_motion_mode = mode
		_material.set_shader_parameter(&"motion_mode", mode)


func _sample_rates(seconds: float) -> void:
	_elapsed += seconds
	if _elapsed >= 1.0:
		var totals := Vector3i(full_frames, warped_frames, held_frames)
		last_rates = Vector3i((Vector3(totals - _sample_start) / _elapsed).round())
		_sample_start = totals
		_elapsed = 0.0
