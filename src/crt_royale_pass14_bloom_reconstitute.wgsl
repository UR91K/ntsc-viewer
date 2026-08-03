// crt-royale pass 14 - bloom blur horizontal + reconstitute (FINAL PASS)
// Reference: crt-reference/crt-royale-pass14-bloom-horizontal-reconstitute-flattened.slang
// Target: the swapchain (or the F10 capture texture), letterboxed viewport
//
// Completes the bloom blur horizontally, adds the dimpass back, undoes pass 5's
// auto-dim and the mask's dimming, and blends in refractive diffusion.
//
// tex0 = Source (pass 13), linear
// tex1 = HALATION_BLUR (pass 8), linear
// tex2 = BRIGHTPASS (pass 12), linear
// tex3 = MASKED_SCANLINES (pass 11), linear
//
// Since pass 15 is out of scope, this is the last pass, so it also picks up one
// thing pass 15 does that isn't tied to its curvature machinery. (Its border
// vignette is the other, but that now runs in pass 4 - see the note there.)
//
//  - The LAST_PASS `pow(rgb, 1/lcd_gamma)` encode. This writes linear and lets
//    the sRGB render target encode instead, which is the same thing at
//    lcd_gamma = 2.2; the pow() below corrects for any other value and is an
//    exact no-op at the default.

struct Pass14Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) scanline_tex_uv: vec2<f32>,
    @location(1) halation_tex_uv: vec2<f32>,
    @location(2) brightpass_tex_uv: vec2<f32>,
    @location(3) bloom_tex_uv: vec2<f32>,
    @location(4) @interpolate(flat) bloom_dxdy: vec2<f32>,
    @location(5) @interpolate(flat) bloom_sigma_runtime: f32,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass14Vert {
    let base = fullscreen_vert(i);
    var out: Pass14Vert;
    out.pos = base.pos;
    // video_size == texture_size for FBO passes, so these are all identity.
    out.scanline_tex_uv = base.uv;
    out.halation_tex_uv = base.uv;
    out.brightpass_tex_uv = base.uv;
    out.bloom_tex_uv = base.uv;
    // Horizontal only, and one input texel per output pixel: this pass must not
    // resize.
    out.bloom_dxdy = vec2<f32>(params.source_size.z, 0.0);
    out.bloom_sigma_runtime = get_bloom_sigma_runtime();
    return out;
}

@fragment
fn fs_main(in: Pass14Vert) -> @location(0) vec4<f32> {
    let bloom_sigma = get_final_bloom_sigma(in.bloom_sigma_runtime);
    let blurred_brightpass = tex2Dblur17fast(in.bloom_tex_uv, in.bloom_dxdy, bloom_sigma);

    let intensity_dim = textureSample(tex3, samp_linear, in.scanline_tex_uv).rgb;
    let undim_factor = 1.0 / levels_autodim_temp;
    let mask_amplify = get_mask_amplify();

    // The part that wasn't bright enough to bloom passes through unblurred; the
    // part that was comes back blurred.
    let brightpass = textureSample(tex2, samp_linear, in.brightpass_tex_uv).rgb;
    let dimpass = intensity_dim - brightpass;
    let phosphor_bloom =
        (dimpass + blurred_brightpass) * mask_amplify * undim_factor * global.levels_contrast;

    // Refractive diffusion. Physically this happens before the phosphor bloom,
    // but adding it in an earlier pass crushes the diffusion colours to black.
    let diffusion_color =
        global.levels_contrast * textureSample(tex1, samp_linear, in.halation_tex_uv).rgb;
    let final_bloom = mix(phosphor_bloom, diffusion_color, global.diffusion_weight);

    // The border dim used to be applied here. It now runs in pass 4, at the
    // head of the chain, so it dims the beam instead of the finished picture -
    // see the note on border_dim() there.

    // No-op at lcd_gamma = 2.2 - see the note at the top of this file.
    let encoded = pow(max(final_bloom, vec3<f32>(0.0)), vec3<f32>(2.2 / global.lcd_gamma));
    return vec4<f32>(encoded, 1.0);
}
