// ============================================================================
// FLATTENED SOURCE for crt-royale pass 4:
//   crt-royale-first-pass-linearize-crt-gamma-bob-fields.slang
//
// This is the full #include chain, concatenated in the exact order a real
// preprocessor would resolve it (each header's body appears once, at its
// first-include point; #include header guards are noted but not left in
// since they'd be dead weight in a single-file port).
//
// Resolved against the DEFAULT config from user-settings.h, i.e. what's
// actually active in crt-royale-ntsc-composite.slangp as loaded:
//   - DRIVERS_ALLOW_DERIVATIVES / DYNAMIC_BRANCHES / TEX2DLOD / TEX2DBIAS: OFF
//   - INTEGRATED_GRAPHICS_COMPATIBILITY_MODE: OFF
//   - RUNTIME_SHADER_PARAMS_ENABLE: ON  (so HARDCODE_SETTINGS is NOT active;
//     the #pragma parameter / global.* uniform bindings in bind-shader-params.h
//     ARE the live code path, not the static-const fallback block above them)
//   - RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT: ON (via FORCE_RUNTIME_...)
//   - FIRST_PASS is #defined by this pass; SIMULATE_CRT_ON_LCD is #defined.
//     LAST_PASS is NOT defined here (this is pass 4 of 16), so
//     gamma_encode_output == false for this pass (linear output to next pass).
//
// I did NOT hand-resolve every #ifdef below -- they're left in place so you
// can see exactly which branch is live per the notes above while you port.
// The dead branches (HARDCODE_SETTINGS, DRIVERS_ALLOW_*, etc.) are still
// present as text but should be treated as reference/rejected branches.
// ============================================================================


// ----------------------------------------------------------------------------
// [1/9] include/compat_macros.inc
// (HLSL-isms -> GLSL-isms; in WGSL none of these exist, all call sites need
//  real WGSL equivalents: vec2/vec3/vec4, mix(), clamp(), fract(), dFdx-less
//  since derivatives are off anyway, etc.)
// ----------------------------------------------------------------------------
#define mul(a,b) (b*a)
#define lerp(a,b,c) mix(a,b,c)
#define saturate(c) clamp(c, 0.0, 1.0)
#define frac(x) (fract(x))
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define bool2 bvec2
#define bool3 bvec3
#define bool4 bvec4
#define float2x2 mat2x2
#define float3x3 mat3x3
#define float4x4 mat4x4
#define float4x3 mat4x3
#define float2x4 mat2x4
#define IN params
#define texture_size SourceSize.xy
#define video_size SourceSize.xy
#define output_size OutputSize.xy
#define frame_count FrameCount
#define static
#define inline
#define const
#define fmod(x,y) mod(x,y)
#define ddx(c) dFdx(c)
#define ddy(c) dFdy(c)
#define atan2(x,y) atan(x,y)
#define rsqrt(c) inversesqrt(c)


// ----------------------------------------------------------------------------
// [2/9] crt-royale/user-settings.h
// (all end-user tunables; the RUNTIME_* defines here determine whether a
//  given setting below resolves to a compile-time static const or a runtime
//  uniform -- see bind-shader-params.h for where that fork happens)
// ----------------------------------------------------------------------------

/////////////////////////////  DRIVER CAPABILITIES  ////////////////////////////
//  ALL OFF BY DEFAULT IN THIS PRESET -- kept commented exactly as shipped:
    //#define DRIVERS_ALLOW_DERIVATIVES
    #ifdef DRIVERS_ALLOW_DERIVATIVES
        #define DRIVERS_ALLOW_FINE_DERIVATIVES
    #endif
    //#define DRIVERS_ALLOW_DYNAMIC_BRANCHES
    //#define ACCOMODATE_POSSIBLE_DYNAMIC_LOOPS
    //#define DRIVERS_ALLOW_TEX2DLOD
    //#define DRIVERS_ALLOW_TEX2DBIAS
    //#define INTEGRATED_GRAPHICS_COMPATIBILITY_MODE

////////////////////////////  USER CODEPATH OPTIONS  ///////////////////////////
//  ACTIVE (this is the live config):
#define RUNTIME_SHADER_PARAMS_ENABLE
#define RUNTIME_PHOSPHOR_BLOOM_SIGMA
#define RUNTIME_ANTIALIAS_WEIGHTS
//#define RUNTIME_ANTIALIAS_SUBPIXEL_OFFSETS
#define RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE
#define RUNTIME_GEOMETRY_TILT
#define RUNTIME_GEOMETRY_MODE
#define FORCE_RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT

//  PHOSPHOR MASK (not used by this pass, kept for completeness):
    #define PHOSPHOR_MASK_MANUALLY_RESIZE
    #define PHOSPHOR_MASK_RESIZE_LANCZOS_WINDOW
    #define PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_3_PIXELS
    //#define PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_6_PIXELS
    //#define PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_9_PIXELS
    //#define PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_12_PIXELS

///////////////////////////////  USER PARAMETERS  //////////////////////////////
//  NOTE: With RUNTIME_SHADER_PARAMS_ENABLE on, most of these *_static consts
//  are NOT what actually drives the shader for this pass's needs (interlace
//  detection etc. use the uniform path below) -- they're the fallback for
//  the HARDCODE_SETTINGS branch, which is dead code here. Kept for reference.

//  GAMMA:
    static const float crt_gamma_static = 2.5;                  //  range [1, 5]
    static const float lcd_gamma_static = 2.2;                  //  range [1, 5]

//  LEVELS MANAGEMENT:
    static const float levels_contrast_static = 1.0;            //  range [0, 4)
    static const float levels_autodim_temp = 0.5;               //  range (0, 1]

//  HALATION/DIFFUSION/BLOOM:
    static const float halation_weight_static = 0.0;            //  range [0, 1]
    static const float diffusion_weight_static = 0.075;         //  range [0, 1]
    static const float bloom_underestimate_levels_static = 0.8; //  range [0, 5]
    static const float bloom_excess_static = 0.0;               //  range [0, 1]
#ifndef RADEON_FIX
    static const float bloom_approx_filter_static = 2.0;   // <- ACTIVE (RADEON_FIX undefined)
#else
    static const float bloom_approx_filter_static = 1.0;
#endif

//  ELECTRON BEAM SCANLINE DISTRIBUTION:
    static const float beam_num_scanlines = 3.0;                //  range [2, 6]
    static const bool beam_generalized_gaussian = true;
    static const float beam_antialias_level = 1.0;              //  range [0, 2]
    static const float beam_min_sigma_static = 0.02;            //  range (0, 1]
    static const float beam_max_sigma_static = 0.3;             //  range (0, 1]
    static const float beam_spot_shape_function = 0.0;
    static const float beam_spot_power_static = 1.0/3.0;    //  range (0, 16]
    static const float beam_min_shape_static = 2.0;         //  range [2, 32]
    static const float beam_max_shape_static = 4.0;         //  range [2, 32]
    static const float beam_shape_power_static = 1.0/4.0;   //  range (0, 16]
    static const float beam_horiz_filter_static = 0.0;
    static const float beam_horiz_sigma_static = 0.35;      //  range (0, 2/3]
    static const float beam_horiz_linear_rgb_weight_static = 1.0;   //  range [0, 1]
    static const bool beam_misconvergence = true;
    static const float2 convergence_offsets_r_static = float2(0.1, 0.2);
    static const float2 convergence_offsets_g_static = float2(0.3, 0.4);
    static const float2 convergence_offsets_b_static = float2(0.5, 0.6);
    static const bool interlace_detect_static = true;
    static const bool interlace_1080i_static = false;
    static const bool interlace_bff_static = false;

//  ANTIALIASING:
    static const float aa_level = 12.0;                     //  range [0, 24]
    static const float aa_filter = 6.0;                     //  range [0, 9]
    static const bool aa_temporal = false;
    static const float2 aa_subpixel_r_offset_static = float2(-1.0/3.0, 0.0);
    static const float aa_cubic_c_static = 0.5;             //  range [0, 4]
    static const float aa_gauss_sigma_static = 0.5;     //  range [0.0625, 1.0]

//  PHOSPHOR MASK:
    static const float mask_type_static = 1.0;                  //  range [0, 2]
    static const float mask_sample_mode_static = 0.0;           //  range [0, 2]
    static const float mask_specify_num_triads_static = 0.0;    //  range [0, 1]
    static const float mask_triad_size_desired_static = 24.0 / 8.0;
    static const float mask_num_triads_desired_static = 480.0;
    static const float mask_sinc_lobes = 3.0;                   //  range [2, 4]
    static const float mask_min_allowed_triad_size = 2.0;

//  GEOMETRY:
    static const float geom_mode_static = 0.0;      //  range [0, 3]
    static const float geom_radius_static = 2.0;    //  range [1/(2*pi), 1024]
    static const float geom_view_dist_static = 2.0; //  range [0.5, 1024]
    static const float2 geom_tilt_angle_static = float2(0.0, 0.0);  //  range [-pi, pi]
    static const float geom_aspect_ratio_static = 1.313069909;
    static const float2 geom_overscan_static = float2(1.0, 1.0);
    static const bool geom_force_correct_tangent_matrix = true;

//  BORDERS:
    static const float border_size_static = 0.015;           //  range [0, 0.5]
    static const float border_darkness_static = 2.0;        //  range [0, inf)
    static const float border_compress_static = 2.5;        //  range [1, inf)


// ----------------------------------------------------------------------------
// [3/9] crt-royale/src/user-cgp-constants.h
// (must match the .slangp's actual pass scales -- these are the values that
//  correspond to your loaded crt-royale-ntsc-composite.slangp)
// ----------------------------------------------------------------------------
static const float bloom_approx_size_x = 320.0;
static const float bloom_approx_size_x_for_fake = 400.0;
static const float2 mask_resize_viewport_scale = float2(0.0625, 0.0625);
static const float geom_max_aspect_ratio = 4.0/3.0;

static const float2 mask_texture_small_size = float2(64.0, 64.0);
static const float2 mask_texture_large_size = float2(512.0, 512.0);
static const float mask_triads_per_tile = 8.0;
//#define PHOSPHOR_MASK_GRILLE14   // not defined -> 15-wide grille avg color used
static const float mask_grille14_avg_color = 50.6666666/255.0;
static const float mask_grille15_avg_color = 53.0/255.0;
static const float mask_slot_avg_color = 46.0/255.0;
static const float mask_shadow_avg_color = 41.0/255.0;

#ifdef PHOSPHOR_MASK_GRILLE14
    static const float mask_grille_avg_color = mask_grille14_avg_color;
#else
    static const float mask_grille_avg_color = mask_grille15_avg_color;   // <- ACTIVE
#endif


// ----------------------------------------------------------------------------
// [4/9] crt-royale/src/derived-settings-and-constants.h
// ----------------------------------------------------------------------------

//  Avoid dividing by zero; using a macro overloads for float, float2, etc.:
#define FIX_ZERO(c) (max(abs(c), 0.0000152587890625))   //  2^-16

//  Ensure the first pass decodes CRT gamma and the last encodes LCD gamma.
#ifndef SIMULATE_CRT_ON_LCD
    #define SIMULATE_CRT_ON_LCD
#endif

//  ACTIVE (all three -- none are undef'd since DRIVERS_ALLOW_DERIVATIVES/
//  TEX2DLOD/TEX2DBIAS are all off, so we fall through to the "else" branch
//  further down which keeps TILE_FLAT_TWICE):
    #define ANISOTROPIC_TILING_COMPAT_TEX2DLOD              // will be undef'd below
    #define ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE       // <- SURVIVES, this is the live strategy
    #define ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES   // will be undef'd below
    //#define ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD

//////////////////////////////  DERIVED SETTINGS  //////////////////////////////

//  INTEGRATED_GRAPHICS_COMPATIBILITY_MODE is OFF -> else branch is ACTIVE:
#ifdef INTEGRATED_GRAPHICS_COMPATIBILITY_MODE
    #ifdef PHOSPHOR_MASK_MANUALLY_RESIZE
        #undef PHOSPHOR_MASK_MANUALLY_RESIZE
    #endif
    #ifdef RUNTIME_GEOMETRY_MODE
        #undef RUNTIME_GEOMETRY_MODE
    #endif
    static const float bloom_approx_filter =
        bloom_approx_filter_static > 1.5 ? 0.0 : bloom_approx_filter_static;
#else
    static const float bloom_approx_filter = bloom_approx_filter_static;  // <- ACTIVE: = 2.0
#endif

//  RUNTIME_SHADER_PARAMS_ENABLE is ON -> this whole block is skipped (nothing undef'd):
#ifndef RUNTIME_SHADER_PARAMS_ENABLE
    #ifdef RUNTIME_PHOSPHOR_BLOOM_SIGMA
        #undef RUNTIME_PHOSPHOR_BLOOM_SIGMA
    #endif
    #ifdef RUNTIME_ANTIALIAS_WEIGHTS
        #undef RUNTIME_ANTIALIAS_WEIGHTS
    #endif
    #ifdef RUNTIME_ANTIALIAS_SUBPIXEL_OFFSETS
        #undef RUNTIME_ANTIALIAS_SUBPIXEL_OFFSETS
    #endif
    #ifdef RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE
        #undef RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE
    #endif
    #ifdef RUNTIME_GEOMETRY_TILT
        #undef RUNTIME_GEOMETRY_TILT
    #endif
    #ifdef RUNTIME_GEOMETRY_MODE
        #undef RUNTIME_GEOMETRY_MODE
    #endif
    #ifdef FORCE_RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
        #undef FORCE_RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
    #endif
#endif

//  Make tex2Dbias a backup for tex2Dlod for wider compatibility.
#ifdef ANISOTROPIC_TILING_COMPAT_TEX2DLOD
    #define ANISOTROPIC_TILING_COMPAT_TEX2DBIAS   // gets defined, then undef'd below
#endif
#ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD
    #define ANISOTROPIC_RESAMPLING_COMPAT_TEX2DBIAS
#endif
//  Rule out unavailable anisotropic compatibility strategies (all of the
//  DRIVERS_ALLOW_* below are OFF in this config, so ALL of this fires):
#ifndef DRIVERS_ALLOW_DERIVATIVES
    #ifdef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
        #undef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES   // <- fires, now undefined
    #endif
#endif
#ifndef DRIVERS_ALLOW_TEX2DLOD
    #ifdef ANISOTROPIC_TILING_COMPAT_TEX2DLOD
        #undef ANISOTROPIC_TILING_COMPAT_TEX2DLOD               // <- fires, now undefined
    #endif
    #ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD
        #undef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD
    #endif
    #ifdef ANTIALIAS_DISABLE_ANISOTROPIC
        #undef ANTIALIAS_DISABLE_ANISOTROPIC
    #endif
#endif
#ifndef DRIVERS_ALLOW_TEX2DBIAS
    #ifdef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS
        #undef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS              // <- fires, now undefined
    #endif
    #ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DBIAS
        #undef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DBIAS
    #endif
#endif
//  RESULT: only ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE remains defined.
//  (the "prioritize" #ifdef cascade below is included for completeness but
//  is now inert since TEX2DLOD/TEX2DBIAS are both undefined)
#ifdef ANISOTROPIC_TILING_COMPAT_TEX2DLOD
    #ifdef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS
        #undef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS
    #endif
    #ifdef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
        #undef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
    #endif
    #ifdef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
        #undef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
    #endif
#else
    #ifdef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS
        #ifdef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
            #undef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
        #endif
        #ifdef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
            #undef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
        #endif
    #else
        #ifdef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
            #ifdef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
                #undef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
            #endif
        #endif
    #endif
#endif
#ifdef ANISOTROPIC_TILING_COMPAT_TEX2DLOD
    #define ANISOTROPIC_TILING_COMPAT_TEX2DLOD_FAMILY
#endif
#ifdef ANISOTROPIC_TILING_COMPAT_TEX2DBIAS
    #define ANISOTROPIC_TILING_COMPAT_TEX2DLOD_FAMILY
#endif
//  RESULT: ANISOTROPIC_TILING_COMPAT_TEX2DLOD_FAMILY is NOT defined.
#ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD
    #ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DBIAS
        #undef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DBIAS
    #endif
#endif

///////////////////////  DERIVED PHOSPHOR MASK CONSTANTS  //////////////////////

//  DRIVERS_ALLOW_TEX2DLOD is off -> else branch ACTIVE:
#ifdef DRIVERS_ALLOW_TEX2DLOD
    #ifdef ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD
        #define PHOSPHOR_MASK_RESIZE_MIPMAPPED_LUT
        static const float2 mask_resize_src_lut_size = mask_texture_large_size;
    #else
        static const float2 mask_resize_src_lut_size = mask_texture_small_size;
    #endif
#else
    static const float2 mask_resize_src_lut_size = mask_texture_small_size;   // <- ACTIVE
#endif

//  DRIVERS_ALLOW_DYNAMIC_BRANCHES is off; FORCE_RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
//  is ON -> RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT ends up DEFINED:
#ifdef DRIVERS_ALLOW_DYNAMIC_BRANCHES
    #define RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
#else
    #ifdef FORCE_RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
        #define RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT   // <- ACTIVE
    #endif
#endif

//  GEOMETRY_EARLY is never defined anywhere in this pipeline -> else branches ACTIVE:
#ifdef GEOMETRY_EARLY
        static const float max_subpixel_offset = aa_subpixel_r_offset_static.x;
        static const float max_aa_base_pixel_border = 4.0 +
            max_subpixel_offset;
#else
    static const float max_aa_base_pixel_border = 0.0;   // <- ACTIVE
#endif
#ifndef ANISOTROPIC_TILING_COMPAT_TEX2DLOD_FAMILY
    static const float max_aniso_pixel_border = max_aa_base_pixel_border + 0.5;   // <- ACTIVE (= 0.5)
#else
    static const float max_aniso_pixel_border = max_aa_base_pixel_border;
#endif
#ifdef ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES
    static const float max_tiled_pixel_border = max_aniso_pixel_border + 1.0;
#else
    static const float max_tiled_pixel_border = max_aniso_pixel_border;   // <- ACTIVE (= 0.5)
#endif
#ifdef GEOMETRY_EARLY
    static const float max_mask_texel_border =
        ceil(max_tiled_pixel_border * 3.0);
#else
    static const float max_mask_texel_border = ceil(max_tiled_pixel_border);   // <- ACTIVE (= 1.0)
#endif
static const float max_mask_tile_border = max_mask_texel_border/
    (mask_min_allowed_triad_size * mask_triads_per_tile);   // = 1.0/(2.0*8.0) = 0.0625

#ifndef GEOMETRY_EARLY
    #ifdef ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE
        //  <- ACTIVE branch: render two tiles without borders.
        static const float mask_resize_num_tiles = 1.0 + 1.0;   // = 2.0
        static const float mask_start_texels = 0.0;
    #else
        static const float mask_resize_num_tiles = 1.0 +
            2.0 * max_mask_tile_border;
        static const float mask_start_texels = max_mask_texel_border;
    #endif
#else
    static const float mask_resize_num_tiles = 1.0 + 2.0*max_mask_tile_border;
    static const float mask_start_texels = max_mask_texel_border;
#endif

static const float mask_resize_num_triads =
    mask_resize_num_tiles * mask_triads_per_tile;
static const float2 min_allowed_viewport_triads =
    float2(mask_resize_num_triads) / mask_resize_viewport_scale;

////////////////////////  COMMON MATHEMATICAL CONSTANTS  ///////////////////////

static const float pi = 3.141592653589;
static const float under_half = 0.4995;


// ----------------------------------------------------------------------------
// [5/9] include/special-functions.h
// (erf/gamma/incomplete-gamma approximations used by the generalized-Gaussian
//  scanline beam math -- not used by THIS pass directly, but pulled in via
//  scanline-functions.h; every float/float3/float2/float4 overload kept)
// ----------------------------------------------------------------------------

float4 erf6(float4 x)
{
    static const float4 one = float4(1.0);
    const float4 sign_x = sign(x);
    const float4 t = one/(one + 0.47047*abs(x));
    const float4 result = one - t*(0.3480242 + t*(-0.0958798 + t*0.7478556))*
        exp(-(x*x));
    return result * sign_x;
}

float3 erf6(const float3 x)
{
    static const float3 one = float3(1.0);
    const float3 sign_x = sign(x);
    const float3 t = one/(one + 0.47047*abs(x));
    const float3 result = one - t*(0.3480242 + t*(-0.0958798 + t*0.7478556))*
        exp(-(x*x));
    return result * sign_x;
}

float2 erf6(const float2 x)
{
    static const float2 one = float2(1.0);
    const float2 sign_x = sign(x);
    const float2 t = one/(one + 0.47047*abs(x));
    const float2 result = one - t*(0.3480242 + t*(-0.0958798 + t*0.7478556))*
        exp(-(x*x));
    return result * sign_x;
}

float erf6(const float x)
{
    const float sign_x = sign(x);
    const float t = 1.0/(1.0 + 0.47047*abs(x));
    const float result = 1.0 - t*(0.3480242 + t*(-0.0958798 + t*0.7478556))*
        exp(-(x*x));
    return result * sign_x;
}

float4 erft(const float4 x) { return tanh(1.202760580 * x); }
float3 erft(const float3 x) { return tanh(1.202760580 * x); }
float2 erft(const float2 x) { return tanh(1.202760580 * x); }
float erft(const float x)   { return tanh(1.202760580 * x); }

//  ERF_FAST_APPROXIMATION is never defined -> erf6() path is ACTIVE:
inline float4 erf(const float4 x)
{
    #ifdef ERF_FAST_APPROXIMATION
        return erft(x);
    #else
        return erf6(x);
    #endif
}
inline float3 erf(const float3 x)
{
    #ifdef ERF_FAST_APPROXIMATION
        return erft(x);
    #else
        return erf6(x);
    #endif
}
inline float2 erf(const float2 x)
{
    #ifdef ERF_FAST_APPROXIMATION
        return erft(x);
    #else
        return erf6(x);
    #endif
}
inline float erf(const float x)
{
    #ifdef ERF_FAST_APPROXIMATION
        return erft(x);
    #else
        return erf6(x);
    #endif
}

float4 gamma_impl(const float4 s, const float4 s_inv)
{
    static const float4 g = float4(1.12906830989);
    static const float4 c0 = float4(0.8109119309638332633713423362694399653724431);
    static const float4 c1 = float4(0.4808354605142681877121661197951496120000040);
    static const float4 e = float4(2.71828182845904523536028747135266249775724709);
    const float4 sph = s + float4(0.5);
    const float4 lanczos_sum = c0 + c1/(s + float4(1.0));
    const float4 base = (sph + g)/e;
    return (pow(base, sph) * lanczos_sum) * s_inv;
}
float3 gamma_impl(const float3 s, const float3 s_inv)
{
    static const float3 g = float3(1.12906830989);
    static const float3 c0 = float3(0.8109119309638332633713423362694399653724431);
    static const float3 c1 = float3(0.4808354605142681877121661197951496120000040);
    static const float3 e = float3(2.71828182845904523536028747135266249775724709);
    const float3 sph = s + float3(0.5);
    const float3 lanczos_sum = c0 + c1/(s + float3(1.0));
    const float3 base = (sph + g)/e;
    return (pow(base, sph) * lanczos_sum) * s_inv;
}
float2 gamma_impl(const float2 s, const float2 s_inv)
{
    static const float2 g = float2(1.12906830989);
    static const float2 c0 = float2(0.8109119309638332633713423362694399653724431);
    static const float2 c1 = float2(0.4808354605142681877121661197951496120000040);
    static const float2 e = float2(2.71828182845904523536028747135266249775724709);
    const float2 sph = s + float2(0.5);
    const float2 lanczos_sum = c0 + c1/(s + float2(1.0));
    const float2 base = (sph + g)/e;
    return (pow(base, sph) * lanczos_sum) * s_inv;
}
float gamma_impl(const float s, const float s_inv)
{
    static const float g = 1.12906830989;
    static const float c0 = 0.8109119309638332633713423362694399653724431;
    static const float c1 = 0.4808354605142681877121661197951496120000040;
    static const float e = 2.71828182845904523536028747135266249775724709;
    const float sph = s + 0.5;
    const float lanczos_sum = c0 + c1/(s + 1.0);
    const float base = (sph + g)/e;
    return (pow(base, sph) * lanczos_sum) * s_inv;
}

float4 gamma(const float4 s) { return gamma_impl(s, float4(1.0)/s); }
float3 gamma(const float3 s) { return gamma_impl(s, float3(1.0)/s); }
float2 gamma(const float2 s) { return gamma_impl(s, float2(1.0)/s); }
float gamma(const float s)   { return gamma_impl(s, 1.0/s); }

float4 ligamma_small_z_impl(const float4 s, const float4 z, const float4 s_inv)
{
    const float4 scale = pow(z, s);
    float4 sum = s_inv;
    const float4 z_sq = z*z;
    const float4 denom1 = s + float4(1.0);
    const float4 denom2 = 2.0*s + float4(4.0);
    const float4 denom3 = 6.0*s + float4(18.0);
    sum -= z/denom1;
    sum += z_sq/denom2;
    sum -= z * z_sq/denom3;
    return scale * sum;
}
float3 ligamma_small_z_impl(const float3 s, const float3 z, const float3 s_inv)
{
    const float3 scale = pow(z, s);
    float3 sum = s_inv;
    const float3 z_sq = z*z;
    const float3 denom1 = s + float3(1.0);
    const float3 denom2 = 2.0*s + float3(4.0);
    const float3 denom3 = 6.0*s + float3(18.0);
    sum -= z/denom1;
    sum += z_sq/denom2;
    sum -= z * z_sq/denom3;
    return scale * sum;
}
float2 ligamma_small_z_impl(const float2 s, const float2 z, const float2 s_inv)
{
    const float2 scale = pow(z, s);
    float2 sum = s_inv;
    const float2 z_sq = z*z;
    const float2 denom1 = s + float2(1.0);
    const float2 denom2 = 2.0*s + float2(4.0);
    const float2 denom3 = 6.0*s + float2(18.0);
    sum -= z/denom1;
    sum += z_sq/denom2;
    sum -= z * z_sq/denom3;
    return scale * sum;
}
float ligamma_small_z_impl(const float s, const float z, const float s_inv)
{
    const float scale = pow(z, s);
    float sum = s_inv;
    const float z_sq = z*z;
    const float denom1 = s + 1.0;
    const float denom2 = 2.0*s + 4.0;
    const float denom3 = 6.0*s + 18.0;
    sum -= z/denom1;
    sum += z_sq/denom2;
    sum -= z * z_sq/denom3;
    return scale * sum;
}

float4 uigamma_large_z_impl(const float4 s, const float4 z)
{
    const float4 numerator = pow(z, s) * exp(-z);
    float4 denom = float4(7.0) + z - s;
    denom = float4(5.0) + z - s + (3.0*s - float4(9.0))/denom;
    denom = float4(3.0) + z - s + (2.0*s - float4(4.0))/denom;
    denom = float4(1.0) + z - s + (s - float4(1.0))/denom;
    return numerator / denom;
}
float3 uigamma_large_z_impl(const float3 s, const float3 z)
{
    const float3 numerator = pow(z, s) * exp(-z);
    float3 denom = float3(7.0) + z - s;
    denom = float3(5.0) + z - s + (3.0*s - float3(9.0))/denom;
    denom = float3(3.0) + z - s + (2.0*s - float3(4.0))/denom;
    denom = float3(1.0) + z - s + (s - float3(1.0))/denom;
    return numerator / denom;
}
float2 uigamma_large_z_impl(const float2 s, const float2 z)
{
    const float2 numerator = pow(z, s) * exp(-z);
    float2 denom = float2(7.0) + z - s;
    denom = float2(5.0) + z - s + (3.0*s - float2(9.0))/denom;
    denom = float2(3.0) + z - s + (2.0*s - float2(4.0))/denom;
    denom = float2(1.0) + z - s + (s - float2(1.0))/denom;
    return numerator / denom;
}
float uigamma_large_z_impl(const float s, const float z)
{
    const float numerator = pow(z, s) * exp(-z);
    float denom = 7.0 + z - s;
    denom = 5.0 + z - s + (3.0*s - 9.0)/denom;
    denom = 3.0 + z - s + (2.0*s - 4.0)/denom;
    denom = 1.0 + z - s + (s - 1.0)/denom;
    return numerator / denom;
}

float4 normalized_ligamma_impl(const float4 s, const float4 z,
    const float4 s_inv, const float4 gamma_s_inv)
{
    static const float4 thresh = float4(0.775075);
    bool4 z_is_large;
    z_is_large.x = z.x > thresh.x;
    z_is_large.y = z.y > thresh.y;
    z_is_large.z = z.z > thresh.z;
    z_is_large.w = z.w > thresh.w;
    const float4 large_z = float4(1.0) - uigamma_large_z_impl(s, z) * gamma_s_inv;
    const float4 small_z = ligamma_small_z_impl(s, z, s_inv) * gamma_s_inv;
    bool4 inverse_z_is_large = not(z_is_large);
    return large_z * float4(z_is_large) + small_z * float4(inverse_z_is_large);
}
float3 normalized_ligamma_impl(const float3 s, const float3 z,
    const float3 s_inv, const float3 gamma_s_inv)
{
    static const float3 thresh = float3(0.775075);
    bool3 z_is_large;
    z_is_large.x = z.x > thresh.x;
    z_is_large.y = z.y > thresh.y;
    z_is_large.z = z.z > thresh.z;
    const float3 large_z = float3(1.0) - uigamma_large_z_impl(s, z) * gamma_s_inv;
    const float3 small_z = ligamma_small_z_impl(s, z, s_inv) * gamma_s_inv;
    bool3 inverse_z_is_large = not(z_is_large);
    return large_z * float3(z_is_large) + small_z * float3(inverse_z_is_large);
}
float2 normalized_ligamma_impl(const float2 s, const float2 z,
    const float2 s_inv, const float2 gamma_s_inv)
{
    static const float2 thresh = float2(0.775075);
    bool2 z_is_large;
    z_is_large.x = z.x > thresh.x;
    z_is_large.y = z.y > thresh.y;
    const float2 large_z = float2(1.0) - uigamma_large_z_impl(s, z) * gamma_s_inv;
    const float2 small_z = ligamma_small_z_impl(s, z, s_inv) * gamma_s_inv;
    bool2 inverse_z_is_large = not(z_is_large);
    return large_z * float2(z_is_large) + small_z * float2(inverse_z_is_large);
}
float normalized_ligamma_impl(const float s, const float z,
    const float s_inv, const float gamma_s_inv)
{
    static const float thresh = 0.775075;
    const bool z_is_large = z > thresh;
    const float large_z = 1.0 - uigamma_large_z_impl(s, z) * gamma_s_inv;
    const float small_z = ligamma_small_z_impl(s, z, s_inv) * gamma_s_inv;
    return large_z * float(z_is_large) + small_z * float(!z_is_large);
}

float4 normalized_ligamma(const float4 s, const float4 z)
{
    const float4 s_inv = float4(1.0)/s;
    const float4 gamma_s_inv = float4(1.0)/gamma_impl(s, s_inv);
    return normalized_ligamma_impl(s, z, s_inv, gamma_s_inv);
}
float3 normalized_ligamma(const float3 s, const float3 z)
{
    const float3 s_inv = float3(1.0)/s;
    const float3 gamma_s_inv = float3(1.0)/gamma_impl(s, s_inv);
    return normalized_ligamma_impl(s, z, s_inv, gamma_s_inv);
}
float2 normalized_ligamma(const float2 s, const float2 z)
{
    const float2 s_inv = float2(1.0)/s;
    const float2 gamma_s_inv = float2(1.0)/gamma_impl(s, s_inv);
    return normalized_ligamma_impl(s, z, s_inv, gamma_s_inv);
}
float normalized_ligamma(const float s, const float z)
{
    const float s_inv = 1.0/s;
    const float gamma_s_inv = 1.0/gamma_impl(s, s_inv);
    return normalized_ligamma_impl(s, z, s_inv, gamma_s_inv);
}


// ----------------------------------------------------------------------------
// [6/9] include/gamma-management.h
// (this pass #defines FIRST_PASS + SIMULATE_CRT_ON_LCD before this point;
//  LAST_PASS is NOT defined -> gamma_encode_output resolves to FALSE for
//  this pass, i.e. encode_output() is a passthrough here. linearize_input
//  resolves to TRUE, i.e. tex2D_linearize() DOES decode CRT gamma.)
// ----------------------------------------------------------------------------

///////////////////////////////  BASE CONSTANTS  ///////////////////////////////

//  OVERRIDE_STANDARD_GAMMA is not defined -> this block is ACTIVE:
#ifndef OVERRIDE_STANDARD_GAMMA
    static const float ntsc_gamma = 2.2;
    static const float pal_gamma = 2.8;
    static const float crt_reference_gamma_high = 2.5;  //  In (2.35, 2.55)
    static const float crt_reference_gamma_low = 2.35;  //  In (2.35, 2.55)
    static const float lcd_reference_gamma = 2.5;       //  To match CRT
    static const float crt_office_gamma = 2.2;
    static const float lcd_office_gamma = 2.2;
#endif  //  OVERRIDE_STANDARD_GAMMA

//  OVERRIDE_ALPHA_ASSUMPTIONS is not defined -> ACTIVE:
#ifndef OVERRIDE_ALPHA_ASSUMPTIONS
    static const bool assume_opaque_alpha = false;
#endif

///////////////////////  DERIVED CONSTANTS AS FUNCTIONS  ///////////////////////

//  OVERRIDE_DEVICE_GAMMA IS defined by bind-shader-params.h (see [7/9] below)
//  -> this branch is ACTIVE for this pass (crt_gamma/gba_gamma/lcd_gamma come
//  from the uniform bindings established in bind-shader-params.h):
#ifdef OVERRIDE_DEVICE_GAMMA
    inline float get_crt_gamma()    {   return crt_gamma;   }
    inline float get_gba_gamma()    {   return gba_gamma;   }
    inline float get_lcd_gamma()    {   return lcd_gamma;   }
#else
    inline float get_crt_gamma()    {   return crt_reference_gamma_high;    }
    inline float get_gba_gamma()    {   return 3.5; }
    inline float get_lcd_gamma()    {   return lcd_office_gamma;            }
#endif  //  OVERRIDE_DEVICE_GAMMA

//  OVERRIDE_FINAL_GAMMA is NOT defined -> else branch; SIMULATE_CRT_ON_LCD
//  IS defined by this pass -> the SIMULATE_CRT_ON_LCD sub-branch is ACTIVE:
#ifdef OVERRIDE_FINAL_GAMMA
    inline float get_intermediate_gamma()   {   return intermediate_gamma;  }
    inline float get_input_gamma()          {   return input_gamma;         }
    inline float get_output_gamma()         {   return output_gamma;        }
#else
    inline float get_intermediate_gamma()   {   return ntsc_gamma;          }
    #ifdef SIMULATE_CRT_ON_LCD
        inline float get_input_gamma()      {   return get_crt_gamma();     }   // <- ACTIVE
        inline float get_output_gamma()     {   return get_lcd_gamma();     }   // <- ACTIVE
    #else
    #ifdef SIMULATE_GBA_ON_LCD
        inline float get_input_gamma()      {   return get_gba_gamma();     }
        inline float get_output_gamma()     {   return get_lcd_gamma();     }
    #else
    #ifdef SIMULATE_LCD_ON_CRT
        inline float get_input_gamma()      {   return get_lcd_gamma();     }
        inline float get_output_gamma()     {   return get_crt_gamma();     }
    #else
    #ifdef SIMULATE_GBA_ON_CRT
        inline float get_input_gamma()      {   return get_gba_gamma();     }
        inline float get_output_gamma()     {   return get_crt_gamma();     }
    #else
        inline float get_input_gamma()      {   return ntsc_gamma;          }
        inline float get_output_gamma()     {   return ntsc_gamma;          }
    #endif
    #endif
    #endif
    #endif
#endif  //  OVERRIDE_FINAL_GAMMA

//  GAMMA_ENCODE_EVERY_FBO is never defined anywhere in this preset -> the
//  #ifndef branch is ACTIVE. FIRST_PASS IS defined (this pass); LAST_PASS is
//  NOT defined for pass 4:
#ifndef GAMMA_ENCODE_EVERY_FBO
    #ifdef FIRST_PASS
        static const bool linearize_input = true;                         // <- ACTIVE
        inline float get_pass_input_gamma()     {   return get_input_gamma();   }  // <- ACTIVE
    #else
        static const bool linearize_input = false;
        inline float get_pass_input_gamma()     {   return 1.0;                 }
    #endif
    #ifdef LAST_PASS
        static const bool gamma_encode_output = true;
        inline float get_pass_output_gamma()    {   return get_output_gamma();  }
    #else
        static const bool gamma_encode_output = false;                    // <- ACTIVE
        inline float get_pass_output_gamma()    {   return 1.0;                 } // <- ACTIVE
    #endif
#else
    static const bool linearize_input = true;
    static const bool gamma_encode_output = true;
    #ifdef FIRST_PASS
        inline float get_pass_input_gamma()     {   return get_input_gamma();   }
    #else
        inline float get_pass_input_gamma()     {   return get_intermediate_gamma();    }
    #endif
    #ifdef LAST_PASS
        inline float get_pass_output_gamma()    {   return get_output_gamma();  }
    #else
        inline float get_pass_output_gamma()    {   return get_intermediate_gamma();    }
    #endif
#endif

static const bool gamma_aware_bilinear = !linearize_input;

//////////////////////  COLOR ENCODING/DECODING FUNCTIONS  /////////////////////

inline float4 encode_output(const float4 color)
{
    if(gamma_encode_output)
    {
        if(assume_opaque_alpha)
        {
            return float4(pow(color.rgb, float3(1.0/get_pass_output_gamma())), 1.0);
        }
        else
        {
            return float4(pow(color.rgb, float3(1.0/get_pass_output_gamma())), color.a);
        }
    }
    else
    {
        return color;
    }
}

inline float4 decode_input(const float4 color)
{
    if(linearize_input)
    {
        if(assume_opaque_alpha)
        {
            return float4(pow(color.rgb, float3(get_pass_input_gamma())), 1.0);
        }
        else
        {
            return float4(pow(color.rgb, float3(get_pass_input_gamma())), color.a);
        }
    }
    else
    {
        return color;
    }
}

inline float4 decode_gamma_input(const float4 color, const float3 gamma)
{
    if(assume_opaque_alpha)
    {
        return float4(pow(color.rgb, gamma), 1.0);
    }
    else
    {
        return float4(pow(color.rgb, gamma), color.a);
    }
}

///////////////////////////  TEXTURE LOOKUP WRAPPERS  //////////////////////////
//  (only the tex2D* variants -- tex1D/tex3D are fully commented dead code in
//  the original and are omitted here)

inline float4 tex2D_linearize(const sampler2D tex, float2 tex_coords)
{   return decode_input(texture(tex, tex_coords));   }

inline float4 tex2D_linearize(const sampler2D tex, float3 tex_coords)
{   return decode_input(texture(tex, tex_coords.xy));   }

inline float4 tex2D_linearize(const sampler2D tex, float2 tex_coords, int texel_off)
{   return decode_input(textureLod(tex, tex_coords, texel_off));    }

inline float4 tex2D_linearize(const sampler2D tex, float3 tex_coords, int texel_off)
{   return decode_input(textureLod(tex, tex_coords.xy, texel_off));    }

inline float4 tex2Dlod_linearize(const sampler2D tex, float4 tex_coords)
{   return decode_input(textureLod(tex, tex_coords.xy, 0.0));    }

inline float4 tex2Dlod_linearize(const sampler2D tex, float4 tex_coords, int texel_off)
{   return decode_input(textureLod(tex, tex_coords.xy, texel_off));     }

inline float4 tex2D_linearize_gamma(const sampler2D tex, const float2 tex_coords, const float3 gamma)
{   return decode_gamma_input(texture(tex, tex_coords), gamma);   }

inline float4 tex2D_linearize_gamma(const sampler2D tex, const float3 tex_coords, const float3 gamma)
{   return decode_gamma_input(texture(tex, tex_coords.xy), gamma);   }

inline float4 tex2Dlod_linearize_gamma(const sampler2D tex, float4 tex_coords, float3 gamma)
{   return decode_gamma_input(textureLod(tex, tex_coords.xy, 0.0), gamma);    }

inline float4 tex2Dlod_linearize_gamma(const sampler2D tex, float4 tex_coords, int texel_off, float3 gamma)
{   return decode_gamma_input(textureLod(tex, tex_coords.xy, texel_off), gamma);     }


// ----------------------------------------------------------------------------
// [7/9] crt-royale/src/scanline-functions.h
// (this pass only actually calls is_interlaced() at the bottom; the beam/
//  scanline math above it is dead weight for THIS pass but is used by later
//  passes -- kept since you said copy everything)
// ----------------------------------------------------------------------------

inline float3 get_gaussian_sigma(const float3 color, const float sigma_range)
{
    if(beam_spot_shape_function < 0.5)
    {
        return float3(beam_min_sigma) + sigma_range *
            pow(color, float3(beam_spot_power));
    }
    else
    {
        const float3 color_minus_1 = color - float3(1.0);
        return float3(beam_min_sigma) + sigma_range *
            sqrt(float3(1.0) - color_minus_1*color_minus_1);
    }
}

inline float3 get_generalized_gaussian_beta(const float3 color,
    const float shape_range)
{
    return beam_min_shape + shape_range * pow(color, float3(beam_shape_power));
}

float3 scanline_gaussian_integral_contrib(const float3 dist,
    const float3 color, const float pixel_height, const float sigma_range)
{
    const float3 sigma = get_gaussian_sigma(color, sigma_range);
    const float3 ph_offset = float3(pixel_height * 0.5);
    const float3 denom_inv = 1.0/(sigma*sqrt(2.0));
    const float3 integral_high = erf((dist + ph_offset)*denom_inv);
    const float3 integral_low = erf((dist - ph_offset)*denom_inv);
    return color * 0.5*(integral_high - integral_low)/pixel_height;
}

float3 scanline_generalized_gaussian_integral_contrib(float3 dist,
    float3 color, float pixel_height, float sigma_range,
    float shape_range)
{
    const float3 alpha = sqrt(2.0) * get_gaussian_sigma(color, sigma_range);
    const float3 beta = get_generalized_gaussian_beta(color, shape_range);
    const float3 alpha_inv = float3(1.0)/alpha;
    const float3 s = float3(1.0)/beta;
    const float3 ph_offset = float3(pixel_height * 0.5);
    const float3 gamma_s_inv = float3(1.0)/gamma_impl(s, beta);
    const float3 dist1 = dist + ph_offset;
    const float3 dist0 = dist - ph_offset;
    const float3 integral_high = sign(dist1) * normalized_ligamma_impl(
        s, pow(abs(dist1)*alpha_inv, beta), beta, gamma_s_inv);
    const float3 integral_low = sign(dist0) * normalized_ligamma_impl(
        s, pow(abs(dist0)*alpha_inv, beta), beta, gamma_s_inv);
    return color * 0.5*(integral_high - integral_low)/pixel_height;
}

float3 scanline_gaussian_sampled_contrib(const float3 dist, const float3 color,
    const float pixel_height, const float sigma_range)
{
    const float3 sigma = get_gaussian_sigma(color, sigma_range);
    const float3 sigma_inv = float3(1.0)/sigma;
    const float3 inner_denom_inv = 0.5 * sigma_inv * sigma_inv;
    const float3 outer_denom_inv = sigma_inv/sqrt(2.0*pi);
    if(beam_antialias_level > 0.5)
    {
        const float3 sample_offset = float3(pixel_height/3.0);
        const float3 dist2 = dist + sample_offset;
        const float3 dist3 = abs(dist - sample_offset);
        const float3 scale = color/3.0 * outer_denom_inv;
        const float3 weight1 = exp(-(dist*dist)*inner_denom_inv);
        const float3 weight2 = exp(-(dist2*dist2)*inner_denom_inv);
        const float3 weight3 = exp(-(dist3*dist3)*inner_denom_inv);
        return scale * (weight1 + weight2 + weight3);
    }
    else
    {
        return color*exp(-(dist*dist)*inner_denom_inv)*outer_denom_inv;
    }
}

float3 scanline_generalized_gaussian_sampled_contrib(float3 dist,
    float3 color, float pixel_height, float sigma_range,
    float shape_range)
{
    const float3 alpha = sqrt(2.0) * get_gaussian_sigma(color, sigma_range);
    const float3 beta = get_generalized_gaussian_beta(color, shape_range);
    const float3 alpha_inv = float3(1.0)/alpha;
    const float3 beta_inv = float3(1.0)/beta;
    const float3 scale = color * beta * 0.5 * alpha_inv /
        gamma_impl(beta_inv, beta);
    if(beam_antialias_level > 0.5)
    {
        const float3 sample_offset = float3(pixel_height/3.0);
        const float3 dist2 = dist + sample_offset;
        const float3 dist3 = abs(dist - sample_offset);
        const float3 weight1 = exp(-pow(abs(dist*alpha_inv), beta));
        const float3 weight2 = exp(-pow(abs(dist2*alpha_inv), beta));
        const float3 weight3 = exp(-pow(abs(dist3*alpha_inv), beta));
        return scale/3.0 * (weight1 + weight2 + weight3);
    }
    else
    {
        return scale * exp(-pow(abs(dist*alpha_inv), beta));
    }
}

inline float3 scanline_contrib(float3 dist, float3 color,
    float pixel_height, const float sigma_range, const float shape_range)
{
    if(beam_generalized_gaussian)
    {
        if(beam_antialias_level > 1.5)
        {
            return scanline_generalized_gaussian_integral_contrib(
                dist, color, pixel_height, sigma_range, shape_range);
        }
        else
        {
            return scanline_generalized_gaussian_sampled_contrib(
                dist, color, pixel_height, sigma_range, shape_range);
        }
    }
    else
    {
        if(beam_antialias_level > 1.5)
        {
            return scanline_gaussian_integral_contrib(
                dist, color, pixel_height, sigma_range);
        }
        else
        {
            return scanline_gaussian_sampled_contrib(
                dist, color, pixel_height, sigma_range);
        }
    }
}

inline float3 get_raw_interpolated_color(const float3 color0,
    const float3 color1, const float3 color2, const float3 color3,
    const float4 weights)
{
    return max(mul(weights, float4x3(color0, color1, color2, color3)), 0.0);
}

float3 get_interpolated_linear_color(const float3 color0, const float3 color1,
    const float3 color2, const float3 color3, const float4 weights)
{
    const float intermediate_gamma = get_intermediate_gamma();
    //  RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE IS defined and
    //  DRIVERS_ALLOW_DYNAMIC_BRANCHES is NOT -> SCANLINES_BRANCH_FOR_LINEAR_RGB_WEIGHT
    //  is NOT defined -> the #else branch at the bottom is ACTIVE:
    #ifndef RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE
        #define SCANLINES_BRANCH_FOR_LINEAR_RGB_WEIGHT
    #else
        #ifdef DRIVERS_ALLOW_DYNAMIC_BRANCHES
            #define SCANLINES_BRANCH_FOR_LINEAR_RGB_WEIGHT
        #endif
    #endif
    #ifdef SCANLINES_BRANCH_FOR_LINEAR_RGB_WEIGHT
        #ifdef GAMMA_ENCODE_EVERY_FBO
            const float3 gamma_mixed_color = pow(get_raw_interpolated_color(
                color0, color1, color2, color3, weights), float3(intermediate_gamma));
            if(beam_horiz_linear_rgb_weight > 0.0)
            {
                const float3 linear_mixed_color = get_raw_interpolated_color(
                    pow(color0, float3(intermediate_gamma)),
                    pow(color1, float3(intermediate_gamma)),
                    pow(color2, float3(intermediate_gamma)),
                    pow(color3, float3(intermediate_gamma)),
                    weights);
                return lerp(gamma_mixed_color, linear_mixed_color,
                    beam_horiz_linear_rgb_weight);
            }
            else
            {
                return gamma_mixed_color;
            }
        #else
            const float3 linear_mixed_color = get_raw_interpolated_color(
                color0, color1, color2, color3, weights);
            if(beam_horiz_linear_rgb_weight < 1.0)
            {
                const float3 gamma_mixed_color = get_raw_interpolated_color(
                    pow(color0, float3(1.0/intermediate_gamma)),
                    pow(color1, float3(1.0/intermediate_gamma)),
                    pow(color2, float3(1.0/intermediate_gamma)),
                    pow(color3, float3(1.0/intermediate_gamma)),
                    weights);
                return lerp(gamma_mixed_color, linear_mixed_color,
                    beam_horiz_linear_rgb_weight);
            }
            else
            {
                return linear_mixed_color;
            }
        #endif  //  GAMMA_ENCODE_EVERY_FBO
    #else
        //  <- ACTIVE (GAMMA_ENCODE_EVERY_FBO not defined -> this inner #else too):
        #ifdef GAMMA_ENCODE_EVERY_FBO
            const float3 gamma_mixed_color = pow(get_raw_interpolated_color(
                color0, color1, color2, color3, weights), intermediate_gamma);
            const float3 linear_mixed_color = get_raw_interpolated_color(
                pow(color0, float3(intermediate_gamma)),
                pow(color1, float3(intermediate_gamma)),
                pow(color2, float3(intermediate_gamma)),
                pow(color3, float3(intermediate_gamma)),
                weights);
            return lerp(gamma_mixed_color, linear_mixed_color,
                beam_horiz_linear_rgb_weight);
        #else
            //  <- THE LIVE PATH:
            const float3 linear_mixed_color = get_raw_interpolated_color(
                color0, color1, color2, color3, weights);
            const float3 gamma_mixed_color = get_raw_interpolated_color(
                    pow(color0, float3(1.0/intermediate_gamma)),
                    pow(color1, float3(1.0/intermediate_gamma)),
                    pow(color2, float3(1.0/intermediate_gamma)),
                    pow(color3, float3(1.0/intermediate_gamma)),
                    weights);
            return lerp(gamma_mixed_color, linear_mixed_color,
                global.beam_horiz_linear_rgb_weight);
        #endif  //  GAMMA_ENCODE_EVERY_FBO
    #endif  //  SCANLINES_BRANCH_FOR_LINEAR_RGB_WEIGHT
}

float3 get_scanline_color(const sampler2D tex, const float2 scanline_uv,
    const float2 uv_step_x, const float4 weights)
{
    const float3 color1 = texture(tex, scanline_uv).rgb;
    const float3 color2 = texture(tex, scanline_uv + uv_step_x).rgb;
    float3 color0 = float3(0.0);
    float3 color3 = float3(0.0);
    if(beam_horiz_filter > 0.5)
    {
        color0 = texture(tex, scanline_uv - uv_step_x).rgb;
        color3 = texture(tex, scanline_uv + 2.0 * uv_step_x).rgb;
    }
    return get_interpolated_linear_color(color0, color1, color2, color3, weights);
}

float3 sample_single_scanline_horizontal(const sampler2D tex,
    const float2 tex_uv, const float2 tex_size,
    const float2 texture_size_inv)
{
    const float2 curr_texel = tex_uv * tex_size;
    const float2 prev_texel =
        floor(curr_texel - float2(under_half)) + float2(0.5);
    const float2 prev_texel_hor = float2(prev_texel.x, curr_texel.y);
    const float2 prev_texel_hor_uv = prev_texel_hor * texture_size_inv;
    const float prev_dist = curr_texel.x - prev_texel_hor.x;
    const float4 sample_dists = float4(1.0 + prev_dist, prev_dist,
        1.0 - prev_dist, 2.0 - prev_dist);
    float4 weights;
    if(beam_horiz_filter < 0.5)
    {
        const float x = sample_dists.y;
        const float w2 = x*x*x*(x*(x*6.0 - 15.0) + 10.0);
        weights = float4(0.0, 1.0 - w2, w2, 0.0);
    }
    else if(beam_horiz_filter < 1.5)
    {
        float inner_denom_inv = 1.0/(2.0*beam_horiz_sigma*beam_horiz_sigma);
        weights = exp(-(sample_dists*sample_dists)*inner_denom_inv);
    }
    else
    {
        const float4 pi_dists = FIX_ZERO(sample_dists * pi);
        weights = 2.0 * sin(pi_dists) * sin(pi_dists * 0.5) /
            (pi_dists * pi_dists);
    }
    const float4 final_weights = weights/dot(weights, float4(1.0));
    const float2 uv_step_x = float2(texture_size_inv.x, 0.0);
    return get_scanline_color(
        tex, prev_texel_hor_uv, uv_step_x, final_weights);
}

float3 sample_rgb_scanline_horizontal(const sampler2D tex,
    const float2 tex_uv, const float2 tex_size,
    const float2 texture_size_inv)
{
    if(beam_misconvergence)
    {
        const float3 convergence_offsets_rgb =
            get_convergence_offsets_x_vector();
        const float3 offset_u_rgb =
            convergence_offsets_rgb * texture_size_inv.xxx;
        const float2 scanline_uv_r = tex_uv - float2(offset_u_rgb.r, 0.0);
        const float2 scanline_uv_g = tex_uv - float2(offset_u_rgb.g, 0.0);
        const float2 scanline_uv_b = tex_uv - float2(offset_u_rgb.b, 0.0);
        const float3 sample_r = sample_single_scanline_horizontal(
            tex, scanline_uv_r, tex_size, texture_size_inv);
        const float3 sample_g = sample_single_scanline_horizontal(
            tex, scanline_uv_g, tex_size, texture_size_inv);
        const float3 sample_b = sample_single_scanline_horizontal(
            tex, scanline_uv_b, tex_size, texture_size_inv);
        return float3(sample_r.r, sample_g.g, sample_b.b);
    }
    else
    {
        return sample_single_scanline_horizontal(tex, tex_uv, tex_size,
            texture_size_inv);
    }
}

float2 get_last_scanline_uv(const float2 tex_uv, const float2 tex_size,
    const float2 texture_size_inv, const float2 il_step_multiple,
    const float frame_count, out float dist)
{
    const float field_offset = floor(il_step_multiple.y * 0.75) *
        fmod(frame_count + float(global.interlace_bff), 2.0);
    const float2 curr_texel = tex_uv * tex_size;
    const float2 prev_texel_num = floor(curr_texel - float2(under_half));
    const float wrong_field = fmod(
        prev_texel_num.y + field_offset, il_step_multiple.y);
    const float2 scanline_texel_num = prev_texel_num - float2(0.0, wrong_field);
    const float2 scanline_texel = scanline_texel_num + float2(0.5);
    const float2 scanline_uv = scanline_texel * texture_size_inv;
    dist = (curr_texel.y - scanline_texel.y)/il_step_multiple.y;
    return scanline_uv;
}

inline bool is_interlaced(float num_lines)
{
    //  THIS is the function pass 4 actually calls, gated on `interlace_detect`
    //  which is bound below in bind-shader-params.h to a runtime uniform.
    if(interlace_detect)
    {
        const bool sd_interlace = ((num_lines > 288.5) && (num_lines < 576.5));
        const bool hd_interlace = bool(interlace_1080i) ?
            ((num_lines > 1079.5) && (num_lines < 1080.5)) :
            false;
        return (sd_interlace || hd_interlace);
    }
    else
    {
        return false;
    }
}


// ----------------------------------------------------------------------------
// [8/9] crt-royale/src/bind-shader-params.h
// (this establishes the actual push/uniform layout AND the live parameter
//  bindings for this config: RUNTIME_SHADER_PARAMS_ENABLE is ON so
//  HARDCODE_SETTINGS is NEVER defined -> the whole HARDCODE_SETTINGS static
//  const block is dead code here; the #pragma parameter / global.* block
//  below it is what's actually live.)
// ----------------------------------------------------------------------------

layout(std140, set = 0, binding = 0) uniform UBO
{
    mat4 MVP;
    float crt_gamma;
    float lcd_gamma;
    float levels_contrast;
    float halation_weight;
    float diffusion_weight;
    float bloom_underestimate_levels;
    float bloom_excess;
    float beam_min_sigma;
    float beam_max_sigma;
    float beam_spot_power;
    float beam_min_shape;
    float beam_max_shape;
    float beam_shape_power;
    float beam_horiz_filter;
    float beam_horiz_sigma;
    float beam_horiz_linear_rgb_weight;
    float convergence_offset_x_r;
    float convergence_offset_x_g;
    float convergence_offset_x_b;
    float convergence_offset_y_r;
    float convergence_offset_y_g;
    float convergence_offset_y_b;
    float mask_type;
    float mask_sample_mode_desired;
    float mask_num_triads_desired;
    float mask_triad_size_desired;
    float mask_specify_num_triads;
    float aa_subpixel_r_offset_x_runtime;
    float aa_subpixel_r_offset_y_runtime;
    float aa_cubic_c;
    float aa_gauss_sigma;
    float geom_mode_runtime;
    float geom_radius;
    float geom_view_dist;
    float geom_tilt_angle_x;
    float geom_tilt_angle_y;
    float geom_aspect_ratio_x;
    float geom_aspect_ratio_y;
    float geom_overscan_x;
    float geom_overscan_y;
    float border_size;
    float border_darkness;
    float border_compress;
    float interlace_bff;
    float interlace_1080i;
    float interlace_detect_toggle;
} global;

//  Override some parameters for gamma-management.h and tex2Dantialias.h:
#define OVERRIDE_DEVICE_GAMMA
static const float gba_gamma = 3.5; //  Irrelevant but necessary to define.
#define ANTIALIAS_OVERRIDE_BASICS
#define ANTIALIAS_OVERRIDE_PARAMETERS

//  RUNTIME_SHADER_PARAMS_ENABLE IS defined -> HARDCODE_SETTINGS is NEVER
//  defined for this build -> jump straight to the #else at "Bind option
//  names..." below. (RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE,
//  RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT, RUNTIME_ANTIALIAS_WEIGHTS are
//  all defined too, so none of the sub-overrides below fire either):
#ifdef RUNTIME_SHADER_PARAMS_ENABLE
    #ifndef RUNTIME_SCANLINES_HORIZ_FILTER_COLORSPACE
        static const float beam_horiz_filter = clamp(beam_horiz_filter_static, 0.0, 2.0);
        static const float beam_horiz_linear_rgb_weight = clamp(beam_horiz_linear_rgb_weight_static, 0.0, 1.0);
    #endif
    #ifndef RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
        static const float mask_type = clamp(mask_type_static, 0.0, 2.0);
    #endif
    #ifndef RUNTIME_ANTIALIAS_WEIGHTS
        static const float aa_cubic_c = aa_cubic_c_static;
        static const float aa_gauss_sigma = max(FIX_ZERO(0.0), aa_gauss_sigma_static);
    #endif
#else
    #define HARDCODE_SETTINGS
#endif

//  ---- DEAD BRANCH (HARDCODE_SETTINGS never defined in this config) ----
#ifdef HARDCODE_SETTINGS
    static const float crt_gamma = max(0.0, crt_gamma_static);
    static const float lcd_gamma = max(0.0, lcd_gamma_static);
    static const float levels_contrast = clamp(levels_contrast_static, 0.0, 4.0);
    static const float halation_weight = clamp(halation_weight_static, 0.0, 1.0);
    static const float diffusion_weight = clamp(diffusion_weight_static, 0.0, 1.0);
    static const float bloom_underestimate_levels = max(FIX_ZERO(0.0), bloom_underestimate_levels_static);
    static const float bloom_excess = clamp(bloom_excess_static, 0.0, 1.0);
    static const float beam_min_sigma = max(FIX_ZERO(0.0), beam_min_sigma_static);
    static const float beam_max_sigma = max(beam_min_sigma, beam_max_sigma_static);
    static const float beam_spot_power = max(beam_spot_power_static, 0.0);
    static const float beam_min_shape = max(2.0, beam_min_shape_static);
    static const float beam_max_shape = max(beam_min_shape, beam_max_shape_static);
    static const float beam_shape_power = max(0.0, beam_shape_power_static);
    static const float beam_horiz_filter = clamp(beam_horiz_filter_static, 0.0, 2.0);
    static const float beam_horiz_sigma = max(FIX_ZERO(0.0), beam_horiz_sigma_static);
    static const float beam_horiz_linear_rgb_weight = clamp(beam_horiz_linear_rgb_weight_static, 0.0, 1.0);
    static const float convergence_offset_x_r = clamp(convergence_offsets_r_static.x, -4.0, 4.0);
    static const float convergence_offset_x_g = clamp(convergence_offsets_g_static.x, -4.0, 4.0);
    static const float convergence_offset_x_b = clamp(convergence_offsets_b_static.x, -4.0, 4.0);
    static const float convergence_offset_y_r = clamp(convergence_offsets_r_static.y, -4.0, 4.0);
    static const float convergence_offset_y_g = clamp(convergence_offsets_g_static.y, -4.0, 4.0);
    static const float convergence_offset_y_b = clamp(convergence_offsets_b_static.y, -4.0, 4.0);
    static const float mask_type = clamp(mask_type_static, 0.0, 2.0);
    static const float mask_sample_mode_desired = clamp(mask_sample_mode_static, 0.0, 2.0);
    static const float mask_specify_num_triads = clamp(mask_specify_num_triads_static, 0.0, 1.0);
    static const float mask_triad_size_desired = clamp(mask_triad_size_desired_static, 1.0, 18.0);
    static const float mask_num_triads_desired = clamp(mask_num_triads_desired_static, 342.0, 1920.0);
    static const float aa_subpixel_r_offset_x_runtime = clamp(aa_subpixel_r_offset_static.x, -0.5, 0.5);
    static const float aa_subpixel_r_offset_y_runtime = clamp(aa_subpixel_r_offset_static.y, -0.5, 0.5);
    static const float aa_cubic_c = aa_cubic_c_static;
    static const float aa_gauss_sigma = max(FIX_ZERO(0.0), aa_gauss_sigma_static);
    static const float geom_mode_runtime = clamp(geom_mode_static, 0.0, 3.0);
    static const float geom_radius = max(1.0/(2.0*pi), geom_radius_static);
    static const float geom_view_dist = max(0.5, geom_view_dist_static);
    static const float geom_tilt_angle_x = clamp(geom_tilt_angle_static.x, -pi, pi);
    static const float geom_tilt_angle_y = clamp(geom_tilt_angle_static.y, -pi, pi);
    static const float geom_aspect_ratio_x = geom_aspect_ratio_static;
    static const float geom_aspect_ratio_y = 1.0;
    static const float geom_overscan_x = max(FIX_ZERO(0.0), geom_overscan_static.x);
    static const float geom_overscan_y = max(FIX_ZERO(0.0), geom_overscan_static.y);
    static const float border_size = clamp(border_size_static, 0.0, 0.5);
    static const float border_darkness = max(0.0, border_darkness_static);
    static const float border_compress = max(1.0, border_compress_static);
    static const bool  interlace_detect = bool(interlace_detect_static);
    static const bool  interlace_bff = bool(interlace_bff_static);
    static const bool  interlace_1080i = bool(interlace_1080i_static);
//  ---- LIVE BRANCH: runtime-parameter bindings (this is what actually runs) ----
#else
#pragma parameter crt_gamma "Simulated CRT Gamma" 2.5 1.0 5.0 0.025
#define crt_gamma global.crt_gamma
#pragma parameter lcd_gamma "Your Display Gamma" 2.2 1.0 5.0 0.025
#define lcd_gamma global.lcd_gamma
#pragma parameter levels_contrast "Contrast" 1.0 0.0 4.0 0.015625
#define levels_contrast global.levels_contrast
#pragma parameter halation_weight "Halation Weight" 0.0 0.0 1.0 0.005
#pragma parameter diffusion_weight "Diffusion Weight" 0.075 0.0 1.0 0.005
#pragma parameter bloom_underestimate_levels "Bloom - Underestimate Levels" 0.8 0.0 5.0 0.01
#define bloom_underestimate_levels global.bloom_underestimate_levels
#pragma parameter bloom_excess "Bloom - Excess" 0.0 0.0 1.0 0.005
#pragma parameter beam_min_sigma "Beam - Min Sigma" 0.02 0.005 1.0 0.005
#define beam_min_sigma global.beam_min_sigma
#pragma parameter beam_max_sigma "Beam - Max Sigma" 0.3 0.005 1.0 0.005
#define beam_max_sigma global.beam_max_sigma
#pragma parameter beam_spot_power "Beam - Spot Power" 0.33 0.01 16.0 0.01
#define beam_spot_power global.beam_spot_power
#pragma parameter beam_min_shape "Beam - Min Shape" 2.0 2.0 32.0 0.1
#define beam_min_shape global.beam_min_shape
#pragma parameter beam_max_shape "Beam - Max Shape" 4.0 2.0 32.0 0.1
#define beam_max_shape global.beam_max_shape
#pragma parameter beam_shape_power "Beam - Shape Power" 0.25 0.01 16.0 0.01
#define beam_shape_power global.beam_shape_power
#pragma parameter beam_horiz_filter "Beam - Horiz Filter" 0.0 0.0 2.0 1.0
#define beam_horiz_filter global.beam_horiz_filter
#pragma parameter beam_horiz_sigma "Beam - Horiz Sigma" 0.35 0.0 0.67 0.005
#define beam_horiz_sigma global.beam_horiz_sigma
#pragma parameter beam_horiz_linear_rgb_weight "Beam - Horiz Linear RGB Weight" 1.0 0.0 1.0 0.01
#pragma parameter convergence_offset_x_r "Convergence - Offset X Red" 0.0 -4.0 4.0 0.05
#define convergence_offset_x_r global.convergence_offset_x_r
#pragma parameter convergence_offset_x_g "Convergence - Offset X Green" 0.0 -4.0 4.0 0.05
#define convergence_offset_x_g global.convergence_offset_x_g
#pragma parameter convergence_offset_x_b "Convergence - Offset X Blue" 0.0 -4.0 4.0 0.05
#define convergence_offset_x_b global.convergence_offset_x_b
#pragma parameter convergence_offset_y_r "Convergence - Offset Y Red" 0.0 -2.0 2.0 0.05
#define convergence_offset_y_r global.convergence_offset_y_r
#pragma parameter convergence_offset_y_g "Convergence - Offset Y Green" 0.0 -2.0 2.0 0.05
#define convergence_offset_y_g global.convergence_offset_y_g
#pragma parameter convergence_offset_y_b "Convergence - Offset Y Blue" 0.0 -2.0 2.0 0.05
#define convergence_offset_y_b global.convergence_offset_y_b
#pragma parameter mask_type "Mask - Type" 1.0 0.0 2.0 1.0
#define mask_type global.mask_type
#pragma parameter mask_sample_mode_desired "Mask - Sample Mode" 0.0 0.0 2.0 1.0
#define mask_sample_mode_desired global.mask_sample_mode_desired
#pragma parameter mask_specify_num_triads "Mask - Specify Number of Triads" 0.0 0.0 1.0 1.0
#pragma parameter mask_triad_size_desired "Mask - Triad Size Desired" 3.0 1.0 18.0 0.125
#pragma parameter mask_num_triads_desired "Mask - Number of Triads Desired" 480.0 342.0 1920.0 1.0
#pragma parameter aa_subpixel_r_offset_x_runtime "AA - Subpixel R Offset X" -0.333333333 -0.333333333 0.333333333 0.333333333
#define aa_subpixel_r_offset_x_runtime global.aa_subpixel_r_offset_x_runtime
#pragma parameter aa_subpixel_r_offset_y_runtime "AA - Subpixel R Offset Y" 0.0 -0.333333333 0.333333333 0.333333333
#define aa_subpixel_r_offset_y_runtime global.aa_subpixel_r_offset_y_runtime
#pragma parameter aa_cubic_c "AA - Cubic Sharpness" 0.5 0.0 4.0 0.015625
#define aa_cubic_c global.aa_cubic_c
#pragma parameter aa_gauss_sigma "AA - Gaussian Sigma" 0.5 0.0625 1.0 0.015625
#define aa_gauss_sigma global.aa_gauss_sigma
#pragma parameter geom_mode_runtime "Geometry - Mode" 0.0 0.0 3.0 1.0
#define geom_mode_runtime global.geom_mode_runtime
#pragma parameter geom_radius "Geometry - Radius" 2.0 0.16 1024.0 0.1
#define geom_radius global.geom_radius
#pragma parameter geom_view_dist "Geometry - View Distance" 2.0 0.5 1024.0 0.25
#define geom_view_dist global.geom_view_dist
#pragma parameter geom_tilt_angle_x "Geometry - Tilt Angle X" 0.0 -3.14159265 3.14159265 0.017453292519943295
#define geom_tilt_angle_x global.geom_tilt_angle_x
#pragma parameter geom_tilt_angle_y "Geometry - Tilt Angle Y" 0.0 -3.14159265 3.14159265 0.017453292519943295
#define geom_tilt_angle_y global.geom_tilt_angle_y
#pragma parameter geom_aspect_ratio_x "Geometry - Aspect Ratio X" 432.0 1.0 512.0 1.0
#define geom_aspect_ratio_x global.geom_aspect_ratio_x
#pragma parameter geom_aspect_ratio_y "Geometry - Aspect Ratio Y" 329.0 1.0 512.0 1.0
#define geom_aspect_ratio_y global.geom_aspect_ratio_y
#pragma parameter geom_overscan_x "Geometry - Overscan X" 1.0 0.00390625 4.0 0.00390625
#define geom_overscan_x global.geom_overscan_x
#pragma parameter geom_overscan_y "Geometry - Overscan Y" 1.0 0.00390625 4.0 0.00390625
#define geom_overscan_y global.geom_overscan_y
#pragma parameter border_size "Border - Size" 0.015 0.0000001 0.5 0.005
#define border_size global.border_size
#pragma parameter border_darkness "Border - Darkness" 2.0 0.0 16.0 0.0625
#define border_darkness global.border_darkness
#pragma parameter border_compress "Border - Compression" 2.5 1.0 64.0 0.0625
#define border_compress global.border_compress
#pragma parameter interlace_detect_toggle "Interlacing - Toggle" 1.0 0.0 1.0 1.0
//  <- THIS is what actually gates is_interlaced() for pass 4:
bool interlace_detect = bool(global.interlace_detect_toggle);
#pragma parameter interlace_bff "Interlacing - Bottom Field First" 0.0 0.0 1.0 1.0
//#define interlace_bff global.interlace_bff
#pragma parameter interlace_1080i "Interlace - Detect 1080i" 0.0 0.0 1.0 1.0
#define interlace_1080i global.interlace_1080i
#endif

//  Provide accessors for vector constants that pack scalar uniforms:
inline float2 get_aspect_vector(const float geom_aspect_ratio)
{
    const float geom_clamped_aspect_ratio =
        min(geom_aspect_ratio, geom_max_aspect_ratio);
    const float2 geom_aspect =
        normalize(float2(geom_clamped_aspect_ratio, 1.0));
    return geom_aspect;
}

inline float2 get_geom_overscan_vector()
{
    return float2(geom_overscan_x, geom_overscan_y);
}

inline float2 get_geom_tilt_angle_vector()
{
    return float2(geom_tilt_angle_x, geom_tilt_angle_y);
}

inline float3 get_convergence_offsets_x_vector()
{
    return float3(convergence_offset_x_r, convergence_offset_x_g,
        convergence_offset_x_b);
}

inline float3 get_convergence_offsets_y_vector()
{
    return float3(convergence_offset_y_r, convergence_offset_y_g,
        convergence_offset_y_b);
}

inline float2 get_convergence_offsets_r_vector()
{
    return float2(convergence_offset_x_r, convergence_offset_y_r);
}

inline float2 get_convergence_offsets_g_vector()
{
    return float2(convergence_offset_x_g, convergence_offset_y_g);
}

inline float2 get_convergence_offsets_b_vector()
{
    return float2(convergence_offset_x_b, convergence_offset_y_b);
}

inline float2 get_aa_subpixel_r_offset()
{
    //  RUNTIME_ANTIALIAS_WEIGHTS is ON, RUNTIME_ANTIALIAS_SUBPIXEL_OFFSETS is
    //  OFF -> the inner #else (static value) is ACTIVE:
    #ifdef RUNTIME_ANTIALIAS_WEIGHTS
        #ifdef RUNTIME_ANTIALIAS_SUBPIXEL_OFFSETS
            return float2(aa_subpixel_r_offset_x_runtime,
                aa_subpixel_r_offset_y_runtime);
        #else
            return aa_subpixel_r_offset_static;   // <- ACTIVE
        #endif
    #else
        return aa_subpixel_r_offset_static;
    #endif
}

inline float get_mask_amplify()
{
    static const float mask_grille_amplify = 1.0/mask_grille_avg_color;
    static const float mask_slot_amplify = 1.0/mask_slot_avg_color;
    static const float mask_shadow_amplify = 1.0/mask_shadow_avg_color;
    return mask_type < 0.5 ? mask_grille_amplify :
        mask_type < 1.5 ? mask_slot_amplify :
        mask_shadow_amplify;
}

inline float get_mask_sample_mode()
{
    //  RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT IS defined (see [4/9] above);
    //  PHOSPHOR_MASK_MANUALLY_RESIZE IS defined -> first sub-branch ACTIVE:
    #ifdef RUNTIME_PHOSPHOR_MASK_MODE_TYPE_SELECT
        #ifdef PHOSPHOR_MASK_MANUALLY_RESIZE
            return mask_sample_mode_desired;   // <- ACTIVE
        #else
            return clamp(mask_sample_mode_desired, 1.0, 2.0);
        #endif
    #else
        #ifdef PHOSPHOR_MASK_MANUALLY_RESIZE
            return mask_sample_mode_static;
        #else
            return clamp(mask_sample_mode_static, 1.0, 2.0);
        #endif
    #endif
}


// ----------------------------------------------------------------------------
// [9/9] THE ACTUAL PASS 4 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-first-pass-linearize-crt-gamma-bob-fields.slang
// ----------------------------------------------------------------------------

#version 450

//  Pass settings that gated the #ifdef branches resolved above:
#define FIRST_PASS
#define SIMULATE_CRT_ON_LCD

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
} params;

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec2 uv_step;
layout(location = 2) out float interlaced;

void main()
{
   gl_Position = global.MVP * Position;
   tex_uv = TexCoord * 1.00001;
   uv_step = float2(1.0)/IN.texture_size;

    //  Detect interlacing: 1.0 = true, 0.0 = false.
    const float2 _video_size = IN.video_size;
    interlaced = float(is_interlaced(_video_size.y));
}

#pragma stage fragment
#pragma format R8G8B8A8_SRGB
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 uv_step;
layout(location = 2) in float interlaced;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
    //  Linearize the input based on CRT gamma and bob interlaced fields.
    //  Bobbing ensures we can immediately blur without getting artifacts.
    //  Note: TFF/BFF won't matter for sources that double-weave or similar.
    if(bool(interlaced))
    {
        //  Sample the current line and an average of the previous/next line;
        //  tex2D_linearize will decode CRT gamma.
        const float2 v_step = float2(0.0, uv_step.y);
        const float3 curr_line = tex2D_linearize(
            input_texture, tex_uv).rgb;
        const float3 last_line = tex2D_linearize(
            input_texture, tex_uv - v_step).rgb;
        const float3 next_line = tex2D_linearize(
            input_texture, tex_uv + v_step).rgb;
        const float3 interpolated_line = 0.5 * (last_line + next_line);
        //  If we're interlacing, determine which field curr_line is in:
        const float modulus = interlaced + 1.0;
        const float field_offset =
            fmod(params.frame_count + global.interlace_bff, modulus);
        const float curr_line_texel = tex_uv.y * IN.texture_size.y;
        const float line_num_last = floor(curr_line_texel - under_half);
        const float wrong_field = fmod(line_num_last + field_offset, modulus);
        const float3 color = lerp(curr_line, interpolated_line, wrong_field);
        FragColor =  encode_output(float4(color, 1.0));
    }
    else
    {
        FragColor =  encode_output(tex2D_linearize(input_texture, tex_uv));
    }
}
