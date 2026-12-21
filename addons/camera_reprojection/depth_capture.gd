@tool
extends CompositorEffect
## Keep a private GPU copy. RenderSceneBuffersRD's depth attachment belongs to the renderer.

const COPY_DEPTH := """
#version 450
layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 0) uniform sampler2D scene_depth;
layout(r32f, set = 0, binding = 1) uniform restrict writeonly image2D history;
void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (all(lessThan(pixel, imageSize(history)))) {
		imageStore(history, pixel, vec4(texelFetch(scene_depth, pixel, 0).r));
	}
}
"""

var texture := Texture2DRD.new()
var _rd: RenderingDevice
var _shader: RID
var _pipeline: RID
var _sampler: RID
var _depth: RID
var _source: RID
var _set: RID
var _size: Vector2i
var _groups_x := 0
var _groups_y := 0
var _lock := Mutex.new()
var _captures := 0


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_depth = true


func capture_count() -> int:
	_lock.lock()
	var result := _captures
	_lock.unlock()
	return result


func _render_callback(_stage: int, data: RenderData) -> void:
	var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
	if buffers == null or buffers.get_view_count() != 1:
		return
	if _rd == null:
		_initialize_pipeline()
	if not _pipeline.is_valid():
		return
	var size := buffers.get_internal_size()
	var source := buffers.get_depth_layer(0)
	if not source.is_valid() or size.x < 2 or size.y < 2:
		return
	if size != _size:
		_allocate(size)
	if not _depth.is_valid():
		return
	if source != _source or not _set.is_valid():
		_bind(source)
	if not _set.is_valid():
		return
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _pipeline)
	_rd.compute_list_bind_uniform_set(list, _set, 0)
	_rd.compute_list_dispatch(list, _groups_x, _groups_y, 1)
	_rd.compute_list_end()
	_lock.lock()
	_captures += 1
	_lock.unlock()


func _initialize_pipeline() -> void:
	_rd = RenderingServer.get_rendering_device()
	var source := RDShaderSource.new()
	source.source_compute = COPY_DEPTH
	var spirv := _rd.shader_compile_spirv_from_source(source)
	if not spirv.compile_error_compute.is_empty():
		push_warning("CameraReprojection: " + spirv.compile_error_compute)
		return
	_shader = _rd.shader_create_from_spirv(spirv)
	if _shader.is_valid():
		_pipeline = _rd.compute_pipeline_create(_shader)
		_sampler = _rd.sampler_create(RDSamplerState.new())


func _allocate(size: Vector2i) -> void:
	var format := RDTextureFormat.new()
	format.width = size.x
	format.height = size.y
	format.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	format.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var previous := _depth
	_depth = _rd.texture_create(format, RDTextureView.new())
	_size = size
	_groups_x = (size.x + 7) >> 3
	_groups_y = (size.y + 7) >> 3
	_set = RID()
	texture.texture_rd_rid = _depth
	if previous.is_valid():
		_rd.free_rid(previous)


func _bind(source: RID) -> void:
	_source = source
	var input := RDUniform.new()
	input.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	input.binding = 0
	input.add_id(_sampler)
	input.add_id(source)
	var output := RDUniform.new()
	output.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	output.binding = 1
	output.add_id(_depth)
	_set = UniformSetCacheRD.get_cache(_shader, 0, [input, output])


func release() -> void:
	enabled = false
	RenderingServer.call_on_render_thread(_release_gpu)


func _release_gpu() -> void:
	# Releasing the shader and textures invalidates their dependent pipeline and cache entry.
	texture.texture_rd_rid = RID()
	if _rd == null:
		return
	if _shader.is_valid():
		_rd.free_rid(_shader)
	if _sampler.is_valid():
		_rd.free_rid(_sampler)
	if _depth.is_valid():
		_rd.free_rid(_depth)
	_shader = RID()
	_pipeline = RID()
	_sampler = RID()
	_depth = RID()
	_source = RID()
	_set = RID()
	_size = Vector2i.ZERO
	_groups_x = 0
	_groups_y = 0
