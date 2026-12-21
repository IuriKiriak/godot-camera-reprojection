shader_type canvas_item;
render_mode unshaded, blend_disabled;

uniform sampler2D history_depth : filter_nearest, repeat_disable;
uniform sampler2D history_color : filter_linear, repeat_disable;
uniform sampler2D focus_color : filter_nearest, repeat_disable;
uniform vec4 focus_rect = vec4(0.0);
uniform vec2 crop = vec2(1.0);
// Signed UV focal lengths, with +Y pointing down in texture space.
uniform vec2 focal;
uniform vec2 inverse_range;
uniform mat4 to_source;
// 0 = identity / hold / stationary camera, 1 = pure rotation, 2 = full parallax.
uniform int motion_mode = 0;

varying vec2 v_base;
varying vec2 v_base_depth_px;
varying vec2 v_local;
varying vec2 v_focus_uv;
varying vec3 v_ray_px;
varying flat vec4 v_far_z_origin;
varying flat vec4 v_half_scale;
varying flat vec2 v_px_to_depth;
varying flat ivec2 v_max_texel;
varying flat float accept_motion;


vec2 previous_uv_from_ray(vec2 base_depth_px, vec2 f_slope_px, vec2 texel,
		vec2 far_origin_px, vec2 z_origin_px, vec4 half_scale,
		vec2 px_to_depth, ivec2 max_texel) {
	// Reverse Z is affine in reciprocal view depth; fold inverse_range into pixel offsets.
	vec2 far_px = far_origin_px + f_slope_px * half_scale.z;
	vec2 z_parallax_px = z_origin_px + f_slope_px * half_scale.w;

	// Intersect the new ray with the old depth image. Start near the orbit
	// pivot to keep the foreground silhouette, then refine the correspondence.
	ivec2 t0 = clamp(ivec2(base_depth_px), ivec2(0), max_texel);
	float z0 = texelFetch(history_depth, t0, 0).r;
	vec2 a_px = far_px + z_parallax_px * z0;
	ivec2 ta = clamp(ivec2(a_px * px_to_depth), ivec2(0), max_texel);
	if (ta == t0) {
		return a_px * texel;
	}
	float za = texelFetch(history_depth, ta, 0).r;
	vec2 b_px = far_px + z_parallax_px * za;
	ivec2 tb = clamp(ivec2(b_px * px_to_depth), ivec2(0), max_texel);
	if (tb == ta) {
		return b_px * texel;
	}
	float zb = texelFetch(history_depth, tb, 0).r;
	vec2 c_px = far_px + z_parallax_px * zb;
	vec2 error = c_px - b_px;
	if (dot(error, error) <= 1.0) {
		return c_px * texel;
	}

	// At a discontinuity, retry from the rotation-only ray. If neither
	// approach converges, prefer the farther surface to stretching the foreground.
	vec2 rotated_px = half_scale.xy + f_slope_px;
	ivec2 tr = clamp(ivec2(rotated_px * px_to_depth), ivec2(0), max_texel);
	float zr = texelFetch(history_depth, tr, 0).r;
	vec2 alt_px = far_px + z_parallax_px * zr;
	ivec2 talt = clamp(ivec2(alt_px * px_to_depth), ivec2(0), max_texel);
	if (talt == tr) {
		return alt_px * texel;
	}
	float zalt = texelFetch(history_depth, talt, 0).r;
	vec2 correction = z_parallax_px * (zalt - zr);
	if (dot(correction, correction) <= 1.0) {
		return alt_px * texel;
	}
	return (zb < za ? b_px : a_px) * texel;
}


// Compare matching rays just outside the actor bounds. Run this on the four
// vertices, so all pixels make one decision without a CPU readback.
bool lighting_matches(vec2 texel, vec2 padded, vec2 focal_px, vec2 half_padded,
		vec4 far_z_origin, vec4 half_scale, vec2 px_to_depth, ivec2 max_texel) {
	vec3 bias = vec3(0.0);
	float error = 0.0;
	float count = 0.0;
	vec2 inv_focus = 1.0 / focus_rect.zw;
	vec2 screen_size = padded * crop;
	vec2 base_offset = 0.5 * (vec2(1.0) - crop);
	vec2 depth_size = vec2(max_texel + ivec2(1));
	for (int i = 0; i < 24; i++) {
		float t = (float(i % 6) + 0.5) / 6.0;
		vec2 side = i < 12 ? vec2(t, float(i / 6)) : vec2(float(i / 6 - 2), t);
		vec2 pixel = floor(mix(vec2(10.0), focus_rect.zw - 10.0, side)) + 0.5;
		vec2 full_px = focus_rect.xy + pixel;
		if (any(lessThan(full_px, vec2(0.0))) || any(greaterThan(full_px, screen_size))) {
			continue;
		}
		vec2 base = base_offset + full_px * texel;
		vec2 history_uv = base;
		if (motion_mode > 0) {
			vec3 ray = mat3(to_source) * vec3((base - 0.5) / focal, -1.0);
			vec2 f_slope_px = (ray.xy * focal_px) / max(-ray.z, 0.001);
			if (motion_mode == 1) {
				history_uv = (half_padded + f_slope_px) * texel;
			} else {
				history_uv = previous_uv_from_ray(base * depth_size, f_slope_px, texel,
						far_z_origin.xy, far_z_origin.zw, half_scale, px_to_depth, max_texel);
			}
		}
		vec3 scene = textureLod(history_color, history_uv, 0.0).rgb;
		vec3 local = textureLod(focus_color, pixel * inv_focus, 0.0).rgb;
		// Limit the influence of individual moving blades and thin silhouettes.
		vec3 delta = clamp(local - scene, vec3(-0.20), vec3(0.20));
		bias += delta;
		error += dot(abs(delta), vec3(0.333333));
		count += 1.0;
	}
	vec3 shift = abs(bias);
	return count >= 6.0 && max(max(shift.x, shift.y), shift.z) < 0.045 * count
			&& error < 0.085 * count;
}


void vertex() {
	v_base = vec2(0.5) + (UV - 0.5) * crop;
	vec2 padded = 1.0 / TEXTURE_PIXEL_SIZE;
	vec2 focal_px = focal * padded;
	vec2 half_padded = 0.5 * padded;
	if (focus_rect.z > 0.0) {
		v_local = UV * crop * padded - focus_rect.xy;
		v_focus_uv = v_local / focus_rect.zw;
	}
	if (motion_mode > 0) {
		vec3 ray = mat3(to_source) * vec3((v_base - 0.5) / focal, -1.0);
		v_ray_px = vec3(ray.xy * focal_px, -ray.z);
		if (motion_mode == 2) {
			ivec2 depth_dims = textureSize(history_depth, 0);
			vec2 depth_size = vec2(depth_dims);
			v_base_depth_px = v_base * depth_size;
			v_px_to_depth = depth_size * TEXTURE_PIXEL_SIZE;
			v_max_texel = depth_dims - ivec2(1);
			vec3 origin = to_source[3].xyz;
			v_far_z_origin = vec4(
				half_padded + focal_px * (origin.xy * inverse_range.y),
				focal_px * (origin.xy * inverse_range.x)
			);
			v_half_scale = vec4(half_padded, 1.0 + origin.z * inverse_range.y, origin.z * inverse_range.x);
		} else {
			v_half_scale = vec4(half_padded, 1.0, 0.0);
		}
	}
	accept_motion = 1.0;
	if (focus_rect.z > 0.0 && !lighting_matches(TEXTURE_PIXEL_SIZE, padded, focal_px,
			half_padded, v_far_z_origin, v_half_scale, v_px_to_depth, v_max_texel)) {
		// A mismatched pass must never expose a rectangle or an unprotected warp.
		accept_motion = 0.0;
	}
}


vec2 sample_uv(vec2 texel) {
	if (motion_mode == 2) {
		vec2 f_slope_px = v_ray_px.xy / max(v_ray_px.z, 0.001);
		return previous_uv_from_ray(v_base_depth_px, f_slope_px, texel,
				v_far_z_origin.xy, v_far_z_origin.zw, v_half_scale, v_px_to_depth, v_max_texel);
	}
	if (motion_mode == 1) {
		return (v_half_scale.xy + v_ray_px.xy / max(v_ray_px.z, 0.001)) * texel;
	}
	return v_base;
}


void fragment() {
	vec3 color;
	if (accept_motion < 0.5 || (motion_mode == 0 && focus_rect.z <= 0.0)) {
		color = textureLod(TEXTURE, v_base, 0.0).rgb;
	} else if (focus_rect.z > 0.0) {
		vec2 edge = min(v_local, focus_rect.zw - v_local);
		float d = min(edge.x, edge.y);
		// Feather only the extra scenery around the actor, never its silhouette.
		if (d >= 16.0) {
			color = textureLod(focus_color, v_focus_uv, 0.0).rgb;
		} else if (d > 2.0) {
			float weight = smoothstep(2.0, 16.0, d);
			vec3 fg = textureLod(focus_color, v_focus_uv, 0.0).rgb;
			vec3 bg = textureLod(TEXTURE, sample_uv(TEXTURE_PIXEL_SIZE), 0.0).rgb;
			color = mix(bg, fg, weight);
		} else {
			color = textureLod(TEXTURE, sample_uv(TEXTURE_PIXEL_SIZE), 0.0).rgb;
		}
	} else {
		color = textureLod(TEXTURE, sample_uv(TEXTURE_PIXEL_SIZE), 0.0).rgb;
	}
	COLOR = vec4(color, 1.0);
}
