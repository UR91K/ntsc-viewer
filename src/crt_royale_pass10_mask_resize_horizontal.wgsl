// crt-royale pass 10 - phosphor mask resize, horizontal
// Reference: crt-reference/crt-royale-pass10-mask-resize-horizontal-flattened.slang
// Alias: MASK_RESIZE
// Target: (viewport_width * 0.0625 x pass9 height), Rgba8Unorm
//
// Horizontal twin of pass 9, completing the separable sinc resize. Its .slangp
// entry sets filter_linear = false, so pass 11 reads this output with
// samp_nearest.
//
// tex0 = Source (pass 9), sampled linear per filter_linear9 = true.
//
// Unlike pass 9 this pass's estimate of the viewport is exact already -
// output_size / mask_resize_viewport_scale recovers it directly, since this
// pass's target *is* the viewport scaled by that factor - so the reference
// formula is kept verbatim.

struct Pass10Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) src_tex_uv_wrap: vec2<f32>,
    @location(1) tile_uv_wrap: vec2<f32>,
    @location(2) @interpolate(flat) resize_magnification_scale: vec2<f32>,
    @location(3) @interpolate(flat) src_dxdy: vec2<f32>,
    @location(4) @interpolate(flat) tile_size_uv: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass10Vert {
    let base = fullscreen_vert(i);
    let tex_uv = base.uv;

    let estimated_viewport_size = params.output_size.xy / mask_resize_viewport_scale;
    let mask_resize_tile_size = get_resized_mask_tile_size(
        estimated_viewport_size,
        params.output_size.xy,
        false,
    );

    let output_tiles_this_pass = params.output_size.xy / mask_resize_tile_size;
    let tile_uv_wrap = tex_uv * output_tiles_this_pass;

    // Texel size of one input tile. Pass 9's output is 64 wide, so the min()
    // resolves to the LUT width.
    let input_tile_size = vec2<f32>(
        min(mask_resize_src_lut_size.x, params.source_size.x),
        mask_resize_tile_size.y,
    );

    var out: Pass10Vert;
    out.pos = base.pos;
    out.tile_uv_wrap = tile_uv_wrap;
    out.tile_size_uv = input_tile_size / params.source_size.xy;
    out.src_tex_uv_wrap = tile_uv_wrap * out.tile_size_uv;
    out.resize_magnification_scale = mask_resize_tile_size / input_tile_size;
    out.src_dxdy = vec2<f32>(params.source_size.z, 0.0);
    return out;
}

/// Horizontal half of the separable sinc resize. Differs from pass 9's vertical
/// twin only in stepping x instead of y (and in `dr`/`tile_size_uv_r` varying
/// with the runtime texture size rather than being compile-time constants).
fn downsample_horizontal_sinc_tiled(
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
        false,
    );
    let first_texel_tile_uv_rrrr = vec4<f32>(first.x);
    let first_dist_unscaled = vec4<f32>(first.y);
    let tile_dr = dr * input_tiles_per_texture_r;

    var weight_sum = vec4<f32>(0.0);
    var pixel_color = vec3<f32>(0.0);
    for (var i = 0; i < max_sinc_resize_samples; i += 4) {
        let true_i = vec4<f32>(f32(i)) + vec4<f32>(0.0, 1.0, 2.0, 3.0);
        let tile_uv_r = fract(first_texel_tile_uv_rrrr + true_i * tile_dr);
        let tex_uv_r = tile_uv_r * tile_size_uv_r;

        // Explicit LOD 0 - see the note in pass 9.
        let new_sample0 = textureSampleLevel(tex0, samp_linear, vec2<f32>(tex_uv_r.x, tex_uv.y), 0.0).rgb;
        let new_sample1 = textureSampleLevel(tex0, samp_linear, vec2<f32>(tex_uv_r.y, tex_uv.y), 0.0).rgb;
        let new_sample2 = textureSampleLevel(tex0, samp_linear, vec2<f32>(tex_uv_r.z, tex_uv.y), 0.0).rgb;
        let new_sample3 = textureSampleLevel(tex0, samp_linear, vec2<f32>(tex_uv_r.w, tex_uv.y), 0.0).rgb;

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
fn fs_main(in: Pass10Vert) -> @location(0) vec4<f32> {
    if (get_mask_sample_mode() >= 0.5
        || max(in.tile_uv_wrap.x, in.tile_uv_wrap.y) > mask_resize_num_tiles) {
        discard;
    }

    let src_tex_uv = fract(in.src_tex_uv_wrap);
    let pixel_color = downsample_horizontal_sinc_tiled(
        src_tex_uv,
        params.source_size.xy,
        in.src_dxdy.x,
        in.resize_magnification_scale.x,
        in.tile_size_uv.x,
    );
    return vec4<f32>(pixel_color, 1.0);
}
