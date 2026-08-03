// crt-royale pass 9 - phosphor mask resize, vertical
// Reference: crt-reference/crt-royale-pass9-mask-resize-vertical-flattened.slang
// Target: (64 x viewport_height * 0.0625), Rgba8Unorm (mask is already linear)
//
// Lanczos-windowed sinc downsample of the 64x64 slot-mask LUT, vertically. Only
// the top mask_resize_num_tiles (2) tiles are ever read later, so everything
// past them is discarded rather than computed.
//
// tex0 = mask_slot_texture_small, sampled with samp_repeat (the LUT's .slangp
//        entry sets wrap_mode = "repeat"; the shader tiles with fract() itself,
//        but bilinear taps at a tile edge still need the wrap).
//
// The reference's grille and shadow branches are dropped: only the slot LUT is
// shipped here, so mask_type is fixed.

struct Pass9Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) src_tex_uv_wrap: vec2<f32>,
    @location(1) @interpolate(flat) resize_magnification_scale: vec2<f32>,
    /// Tile coordinates, used only to decide what to discard.
    @location(2) tile_uv_wrap: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass9Vert {
    let base = fullscreen_vert(i);
    let tex_uv = base.uv;

    // The reference estimates the viewport here - it recovers the height from
    // its own output size, but has to guess the width from geom_aspect_ratio,
    // because RetroArch won't tell a pass the viewport size. We pass both in
    // (params.viewport_size), and likewise use the real MASK_RESIZE output size
    // instead of a second estimate. Same formulas, exact inputs - and passes
    // 9 and 10 now agree on the tile size instead of merely coming close.
    let mask_resize_tile_size = get_resized_mask_tile_size(
        params.viewport_size.xy,
        params.mask_resize_size.xy,
        false,
    );
    let pass_output_tile_size = vec2<f32>(
        min(mask_resize_src_lut_size.x, params.output_size.x),
        mask_resize_tile_size.y,
    );

    let output_tiles_this_pass = params.output_size.xy / pass_output_tile_size;
    // The reference's `tex_uv * texture_size / video_size`, which is 1:1 for an
    // FBO pass.
    let tile_uv_wrap = tex_uv * output_tiles_this_pass;

    var out: Pass9Vert;
    out.pos = base.pos;
    out.src_tex_uv_wrap = tile_uv_wrap;
    out.tile_uv_wrap = tile_uv_wrap;
    out.resize_magnification_scale = pass_output_tile_size / mask_resize_src_lut_size;
    return out;
}

/// Vertical half of the separable sinc resize. Kept in this file rather than the
/// prelude because only this pass uses it, and its horizontal twin in pass 10
/// differs only in which axis it steps along.
fn downsample_vertical_sinc_tiled(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    dr: f32,
    magnification_scale: f32,
    tile_size_uv_r: f32,
) -> vec3<f32> {
    let input_tiles_per_texture_r = 1.0 / tile_size_uv_r;
    let first = get_first_texel_tile_uv_and_dist(
        tex_uv,
        tex_size,
        dr,
        input_tiles_per_texture_r,
        f32(max_sinc_resize_samples),
        true,
    );
    let first_texel_tile_uv_rrrr = vec4<f32>(first.x);
    let first_dist_unscaled = vec4<f32>(first.y);
    let tile_dr = dr * input_tiles_per_texture_r;

    var weight_sum = vec4<f32>(0.0);
    var pixel_color = vec3<f32>(0.0);
    // Four samples per iteration - the reference does this with macros that
    // capture the enclosing scope, hand-expanded here.
    for (var i = 0; i < max_sinc_resize_samples; i += 4) {
        let true_i = vec4<f32>(f32(i)) + vec4<f32>(0.0, 1.0, 2.0, 3.0);
        let tile_uv_r = fract(first_texel_tile_uv_rrrr + true_i * tile_dr);
        let tex_uv_r = tile_uv_r * tile_size_uv_r;

        // textureSampleLevel, not textureSample: this runs inside the
        // non-uniform discard branch below, where WGSL forbids the implicit
        // derivatives textureSample needs. The reference wanted exactly this
        // (tex2Dlod0try = "explicit LOD 0 if the driver allows it") and only
        // fell back to a plain fetch because its drivers didn't; these textures
        // have one mip level, so LOD 0 is the same fetch either way.
        let new_sample0 = textureSampleLevel(tex0, samp_repeat, vec2<f32>(tex_uv.x, tex_uv_r.x), 0.0).rgb;
        let new_sample1 = textureSampleLevel(tex0, samp_repeat, vec2<f32>(tex_uv.x, tex_uv_r.y), 0.0).rgb;
        let new_sample2 = textureSampleLevel(tex0, samp_repeat, vec2<f32>(tex_uv.x, tex_uv_r.z), 0.0).rgb;
        let new_sample3 = textureSampleLevel(tex0, samp_repeat, vec2<f32>(tex_uv.x, tex_uv_r.w), 0.0).rgb;

        let dist = magnification_scale * abs(first_dist_unscaled - true_i);
        let weights = sinc_resample_weights(dist);
        pixel_color += new_sample0 * weights.xxx;
        pixel_color += new_sample1 * weights.yyy;
        pixel_color += new_sample2 * weights.zzz;
        pixel_color += new_sample3 * weights.www;
        weight_sum += weights;
    }

    let weight_sum_reduce = weight_sum.xy + weight_sum.zw;
    let scalar_weight_sum = vec3<f32>(weight_sum_reduce.x + weight_sum_reduce.y);
    return pixel_color / scalar_weight_sum;
}

@fragment
fn fs_main(in: Pass9Vert) -> @location(0) vec4<f32> {
    // Only the tiles pass 11 actually reads are worth resizing. royale.rs clears
    // this target every frame so the discarded region is deterministic.
    if (get_mask_sample_mode() >= 0.5 || in.tile_uv_wrap.y > mask_resize_num_tiles) {
        discard;
    }

    let src_dy = 1.0 / mask_resize_src_lut_size.y;
    let src_tex_uv = fract(in.src_tex_uv_wrap);
    let pixel_color = downsample_vertical_sinc_tiled(
        src_tex_uv,
        mask_resize_src_lut_size,
        src_dy,
        in.resize_magnification_scale.y,
        1.0,
    );
    // The LUT was linear RGB and so is this target.
    return vec4<f32>(pixel_color, 1.0);
}
