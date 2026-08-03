// crt-royale pass 12 - brightpass
// Reference: crt-reference/crt-royale-pass12-brightpass-flattened.slang
// Alias: BRIGHTPASS   Target: viewport, Rgba8UnormSrgb
//
// Works out what fraction of each pixel should bloom, by comparing its own
// intensity against how much energy it expects to receive from blooming
// neighbours (estimated from BLOOM_APPROX).
//
// tex0 = MASKED_SCANLINES (pass 11), linear
// tex1 = BLOOM_APPROX (pass 6), linear

struct Pass12Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) scanline_tex_uv: vec2<f32>,
    @location(1) blur3x3_tex_uv: vec2<f32>,
    @location(2) @interpolate(flat) bloom_sigma_runtime: f32,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass12Vert {
    let base = fullscreen_vert(i);
    var out: Pass12Vert;
    out.pos = base.pos;
    // video_size == texture_size for FBO passes, so the reference's per-texture
    // uv rescalings are identity.
    out.scanline_tex_uv = base.uv;
    out.blur3x3_tex_uv = base.uv;
    out.bloom_sigma_runtime = get_bloom_sigma_runtime();
    return out;
}

@fragment
fn fs_main(in: Pass12Vert) -> @location(0) vec4<f32> {
    let intensity_dim = textureSample(tex0, samp_linear, in.scanline_tex_uv).rgb;

    // Recover the true intensity: undo pass 5's auto-dim and the mask's average
    // dimming, then apply contrast.
    let auto_dim_factor = levels_autodim_temp;
    let undim_factor = 1.0 / auto_dim_factor;
    let mask_amplify = get_mask_amplify();
    let intensity = intensity_dim * undim_factor * mask_amplify * global.levels_contrast;

    // What a straight blur of the masked scanlines would look like, which
    // stands in for the energy arriving from neighbours.
    let phosphor_blur_approx =
        global.levels_contrast * textureSample(tex1, samp_linear, in.blur3x3_tex_uv).rgb;

    let bloom_sigma = get_final_bloom_sigma(in.bloom_sigma_runtime);
    let center_weight = get_center_weight(bloom_sigma);
    let max_area_contribution_approx =
        max(vec3<f32>(0.0), phosphor_blur_approx - center_weight * intensity);
    let area_contrib_underestimate =
        global.bloom_underestimate_levels * max_area_contribution_approx;
    let intensity_underestimate = global.bloom_underestimate_levels * intensity;

    // BRIGHTPASS_AREA_BASED is never defined anywhere in the reference, so only
    // this plain intensity-based ratio is reachable.
    let blur_ratio_temp = ((vec3<f32>(1.0) - area_contrib_underestimate)
        / intensity_underestimate - vec3<f32>(1.0)) / (center_weight - 1.0);
    let blur_ratio = clamp(blur_ratio_temp, vec3<f32>(0.0), vec3<f32>(1.0));

    // Based on the dimmed, unamplified scanlines: pass 14 does the undimming.
    let brightpass = intensity_dim * mix(blur_ratio, vec3<f32>(1.0), global.bloom_excess);
    return vec4<f32>(brightpass, 1.0);
}
