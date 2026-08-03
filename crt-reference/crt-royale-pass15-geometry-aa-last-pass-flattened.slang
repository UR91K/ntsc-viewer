// ============================================================================
// FLATTENED SOURCE for crt-royale pass 15 (LAST PASS):
//   crt-royale-geometry-aa-last-pass.slang -> ....h
//
// HEADERS ALREADY COVERED: compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h, bind-shader-params.h, gamma-management.h.
//
// *** IMPORTANT GOTCHA WORTH FLAGGING NOW THAT WE'RE AT THE LAST PASS ***
// compat_macros.inc (pass 4's file) contains `#define const` -- i.e. it
// preprocesses away EVERY `const` qualifier in EVERY ONE of these 16 passes.
// It's not real GLSL const anywhere in this codebase; it's just a marker
// left over from the Cg/HLSL source that gets stripped to nothing. This
// pass is the one place that actually EXPLOITS that: in
// get_border_dim_factor() below, `penetration_ratio` is declared "const"
// and then reassigned two lines later inside an `if` -- which only compiles
// because `const` is blank there. When you port to WGSL, every one of these
// "const" locals across all 15 passes needs to become `let` for the ones
// that are genuinely single-assignment, or `var` for the (rarer) ones like
// this that get reassigned. This pass is the canary that would fail loudly
// if you assumed `const` meant `const`.
//
// NEW FOR THIS PASS: tex2Dantialias.h and geometry-functions.h. Given how
// much of both files is unconditionally reachable (see notes below), I'm
// including nearly all of them rather than trimming aggressively like
// earlier passes.
//
// PASS-DEFINING MACRO: this is the only pass besides pass 4 that sets
// pipeline-position macros -- #define LAST_PASS + SIMULATE_CRT_ON_LCD.
// That means (unlike passes 5-14): gamma_encode_output == TRUE here, so
// encode_output() actually applies 1.0/get_lcd_gamma() at the very end --
// this is where the whole pipeline's linear-light image finally gets
// gamma-encoded for display. linearize_input stays FALSE (this isn't
// FIRST_PASS), so tex2D_linearize() is still a plain fetch.
//
// RESOLUTION NOTES:
//
//   - RUNTIME_GEOMETRY_TILT is ON (default) -> the #ifndef RUNTIME_GEOMETRY_TILT
//     block at the top of the original .h (a statically-precomputed tilt
//     rotation matrix) is DEAD and omitted entirely; both vertex and
//     fragment shaders use the runtime-computed global_to_local matrix.
//   - RUNTIME_GEOMETRY_MODE is ON (default) -> geom_mode = geom_mode_runtime
//     (global.geom_mode_runtime, a runtime uniform defaulting to 0.0 = "off").
//     The static geom_mode_static fallback is dead.
//   - DRIVERS_ALLOW_DERIVATIVES is off -> in
//     get_curved_video_uv_coords_and_tangent_matrix(), the ddx/ddy-based
//     tangent matrix branch is DEAD; the manual branch is ACTIVE.
//     geom_force_correct_tangent_matrix is a static const bool = true
//     (user-settings.h) -> within that manual branch, the full
//     pixel_to_object/object_to_tangent computation path is ACTIVE; the
//     flat-scaling fallback (`else`) is dead.
//   - aa_level = 12.0 (static const, user-settings.h; NOT overridden by a
//     runtime uniform -- it's not in bind-shader-params.h's UBO) ->
//     tex2Daa()'s dispatcher picks tex2Daa12x() specifically (12.0 falls in
//     the `< 15.5` bracket). I only included tex2Daa12x() below, not the
//     4x/5x/6x/7x/8x/16x/20x/24x/debug variants -- they're unreachable dead
//     code for this preset since aa_level is a compile-time constant here.
//   - aa_filter = 6.0 (static const, user-settings.h = "Cubic, separable")
//     -> eval_unorm_rgb_weights()'s `aa_filter < 6.5` branch (separable
//     cubic) is the ONLY reachable branch; I trimmed the box/tent/Gaussian/
//     Lanczos branches since aa_filter is also compile-time-fixed here.
//     Consequently aa_xy_axis_importance resolves to float2(1.0, 0.0)
//     (cubic gets horizontal-only importance weighting).
//   - RUNTIME_ANTIALIAS_WEIGHTS is ON -> assign_aa_cubic_constants() DOES
//     compute the cubic_branch*_coeff globals at runtime (called once per
//     tex2Daa12x invocation); eval_cubic_filter()'s local recomputation
//     (guarded by #ifndef RUNTIME_ANTIALIAS_WEIGHTS) is DEAD and omitted --
//     it reads the runtime globals instead.
//   - ANTIALIAS_DISABLE_ANISOTROPIC is never #defined -> tex2Daa_tiled_linearize()
//     always resolves to a plain tex2D_linearize() call.
//   - *** BIG ONE: by DEFAULT runtime settings (geom_mode_runtime = 0.0,
//     geom_overscan_x/y = 1.0), the fragment shader's condition
//     `aa_level > 0.5 && (geom_mode > 0.5 || overscan != 1.0)` is FALSE --
//     no curvature, no overscan -- so the tex2Daa()-based antialiased
//     sampling branch does NOT run out of the box. The
//     `need_subpixel_aa` branch right after it is TRULY dead code (not
//     just default-off): `need_subpixel_aa` is a hardcoded
//     `const bool ... = false` in the original source, with the real
//     computation commented out and a note "disabling it for now" --
//     that's an upstream author decision, not something default-config
//     related. So OUT OF THE BOX, this pass just does a plain
//     tex2D_linearize() sample plus border dimming -- no AA, no curvature.
//     Enabling Geometry Mode or Overscan at runtime activates the
//     tex2Daa12x() path, which IS a real runtime toggle (not dead), hence
//     it's included below rather than dropped.
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
	vec4 MASKED_SCANLINESSize;
	vec4 HALATION_BLURSize;
	vec4 BRIGHTPASSSize;
} params;


// ----------------------------------------------------------------------------
// crt-royale/src/geometry-functions.h
// ----------------------------------------------------------------------------

#define MAX_POINT_CLOUD_SIZE 9

float2 quadratic_solve(const float a, const float b_over_2, const float c)
{
    const float discriminant = b_over_2*b_over_2 - a*c;
    const float solution0 = c/(-b_over_2 + sqrt(discriminant));
    return float2(solution0, discriminant);
}

float2 intersect_sphere(const float3 view_vec, const float3 eye_pos_vec)
{
    const float a = dot(view_vec, view_vec);
    const float b_over_2 = dot(view_vec, eye_pos_vec);
    const float c = dot(eye_pos_vec, eye_pos_vec) - geom_radius*geom_radius;
    return quadratic_solve(a, b_over_2, c);
}

float2 intersect_cylinder(const float3 view_vec, const float3 eye_pos_vec)
{
    const float3 cylinder_top_vec = float3(0.0, geom_radius, 0.0);
    const float3 cylinder_axis_vec = float3(0.0, 1.0, 0.0);
    const float3 top_to_eye_vec = eye_pos_vec - cylinder_top_vec;
    const float3 axis_x_view = cross(cylinder_axis_vec, view_vec);
    const float3 axis_x_top_to_eye = cross(cylinder_axis_vec, top_to_eye_vec);
    const float a = dot(axis_x_view, axis_x_view);
    const float b_over_2 = dot(axis_x_top_to_eye, axis_x_view);
    const float c = dot(axis_x_top_to_eye, axis_x_top_to_eye) -
        geom_radius*geom_radius;
    return quadratic_solve(a, b_over_2, c);
}

float2 cylinder_xyz_to_uv(const float3 intersection_pos_local,
    const float2 geom_aspect)
{
    const float angle_from_image_center = atan2(intersection_pos_local.x,
        intersection_pos_local.z);
    const float signed_arc_len = angle_from_image_center * geom_radius;
    const float2 square_uv = float2(signed_arc_len, -intersection_pos_local.y);
    const float2 video_uv = square_uv / geom_aspect;
    return video_uv;
}

float3 cylinder_uv_to_xyz(const float2 video_uv, const float2 geom_aspect)
{
    const float2 square_uv = video_uv * geom_aspect;
    const float arc_len = square_uv.x;
    const float angle_from_image_center = arc_len / geom_radius;
    const float x_pos = sin(angle_from_image_center) * geom_radius;
    const float z_pos = cos(angle_from_image_center) * geom_radius;
    const float3 intersection_pos_local = float3(x_pos, -square_uv.y, z_pos);
    return intersection_pos_local;
}

float2 sphere_xyz_to_uv(const float3 intersection_pos_local,
    const float2 geom_aspect)
{
    const float3 image_center_pos_local = float3(0.0, 0.0, geom_radius);
    const float cp_len =
        length(cross(intersection_pos_local, image_center_pos_local));
    const float dp = dot(intersection_pos_local, image_center_pos_local);
    const float angle_from_image_center = atan2(cp_len, dp);
    const float arc_len = angle_from_image_center * geom_radius;
    const float2 square_uv_unit = normalize(float2(intersection_pos_local.x,
        -intersection_pos_local.y));
    const float2 square_uv = arc_len * square_uv_unit;
    const float2 video_uv = square_uv / geom_aspect;
    return video_uv;
}

float3 sphere_uv_to_xyz(const float2 video_uv, const float2 geom_aspect)
{
    const float2 square_uv = video_uv * geom_aspect;
    const float2 square_uv_unit = normalize(square_uv);
    const float arc_len = square_uv.y/square_uv_unit.y;
    const float angle_from_image_center = arc_len / geom_radius;
    const float xy_dist_from_sphere_center =
        sin(angle_from_image_center) * geom_radius;
    const float2 xy_pos = xy_dist_from_sphere_center * square_uv_unit;
    const float z_pos = cos(angle_from_image_center) * geom_radius;
    const float3 intersection_pos_local = float3(xy_pos.x, -xy_pos.y, z_pos);
    return intersection_pos_local;
}

float2 sphere_alt_xyz_to_uv(const float3 intersection_pos_local,
    const float2 geom_aspect)
{
    const float2 angle_from_image_center = atan2(
        float2(intersection_pos_local.x, -intersection_pos_local.y),
        intersection_pos_local.zz);
    const float2 signed_arc_len = angle_from_image_center * geom_radius;
    const float2 video_uv = signed_arc_len / geom_aspect;
    return video_uv;
}

float3 sphere_alt_uv_to_xyz(const float2 video_uv, const float2 geom_aspect)
{
    const float2 square_uv = video_uv * geom_aspect;
    const float2 arc_len = square_uv;
    const float2 angle_from_image_center = arc_len / geom_radius;
    const float2 xy_pos = sin(angle_from_image_center) * geom_radius;
    const float z_pos = sqrt(geom_radius*geom_radius - dot(xy_pos, xy_pos));
    return float3(xy_pos.x, -xy_pos.y, z_pos);
}

inline float2 intersect(const float3 view_vec_local, const float3 eye_pos_local,
    const float geom_mode)
{
    return geom_mode < 2.5 ? intersect_sphere(view_vec_local, eye_pos_local) :
        intersect_cylinder(view_vec_local, eye_pos_local);
}

inline float2 xyz_to_uv(const float3 intersection_pos_local,
    const float2 geom_aspect, const float geom_mode)
{
    return geom_mode < 1.5 ?
            sphere_xyz_to_uv(intersection_pos_local, geom_aspect) :
        geom_mode < 2.5 ?
            sphere_alt_xyz_to_uv(intersection_pos_local, geom_aspect) :
            cylinder_xyz_to_uv(intersection_pos_local, geom_aspect);
}

inline float3 uv_to_xyz(const float2 uv, const float2 geom_aspect,
    const float geom_mode)
{
    return geom_mode < 1.5 ? sphere_uv_to_xyz(uv, geom_aspect) :
        geom_mode < 2.5 ? sphere_alt_uv_to_xyz(uv, geom_aspect) :
        cylinder_uv_to_xyz(uv, geom_aspect);
}

float2 view_vec_to_uv(const float3 view_vec_local, const float3 eye_pos_local,
    const float2 geom_aspect, const float geom_mode, out float3 intersection_pos)
{
    const float2 intersect_dist_and_discriminant = intersect(view_vec_local,
        eye_pos_local, geom_mode);
    const float3 intersection_pos_local = eye_pos_local +
        view_vec_local * intersect_dist_and_discriminant.x;
    intersection_pos = intersection_pos_local;
    return intersect_dist_and_discriminant.y > 0.005 ?
        xyz_to_uv(intersection_pos_local, geom_aspect, geom_mode) : float2(1.0);
}

float3 get_ideal_global_eye_pos_for_points(float3 eye_pos,
    const float2 geom_aspect, const float3 global_coords[MAX_POINT_CLOUD_SIZE],
    const int num_points)
{
    static const int max_centering_iters = 1;
    for(int iter = 0; iter < max_centering_iters; iter++)
    {
        float3 eyespace_coords[MAX_POINT_CLOUD_SIZE];
        for(int i = 0; i < num_points; i++)
        {
            eyespace_coords[i] = global_coords[i] - eye_pos;
        }
        float abs_radius = abs(geom_radius);
        float2 offset_dr_min = float2(10.0 * abs_radius, 10.0 * abs_radius);
        float2 offset_ul_max = float2(-10.0 * abs_radius, -10.0 * abs_radius);
        for(int i = 0; i < num_points; i++)
        {
            static const float2 flipy = float2(1.0, -1.0);
            float3 eyespace_xyz = eyespace_coords[i];
            float2 offset_dr = eyespace_xyz.xy - float2(-0.5) *
                (geom_aspect * -eyespace_xyz.z) / (geom_view_dist * flipy);
            float2 offset_ul = eyespace_xyz.xy - float2(0.5) *
                (geom_aspect * -eyespace_xyz.z) / (geom_view_dist * flipy);
            offset_dr_min = min(offset_dr_min, offset_dr);
            offset_ul_max = max(offset_ul_max, offset_ul);
        }
        float2 center_offset = 0.5 * (offset_ul_max + offset_dr_min);
        eye_pos.xy += center_offset;
        for(int i = 0; i < num_points; i++)
        {
            eyespace_coords[i] = global_coords[i] - eye_pos;
        }
        float offset_z_max = -10.0 * geom_radius * geom_view_dist;
        for(int i = 0; i < num_points; i++)
        {
            float3 eyespace_xyz_flipy = eyespace_coords[i] *
                float3(1.0, -1.0, 1.0);
            float4 offset_zzzz = eyespace_xyz_flipy.zzzz +
                (eyespace_xyz_flipy.xyxy * geom_view_dist) /
                (float4(-0.5, -0.5, 0.5, 0.5) * float4(geom_aspect, geom_aspect));
            offset_z_max = (eyespace_xyz_flipy.x < 0.0) ?
                max(offset_z_max, offset_zzzz.x) : offset_z_max;
            offset_z_max = (eyespace_xyz_flipy.y < 0.0) ?
                max(offset_z_max, offset_zzzz.y) : offset_z_max;
            offset_z_max = (eyespace_xyz_flipy.x > 0.0) ?
                max(offset_z_max, offset_zzzz.z) : offset_z_max;
            offset_z_max = (eyespace_xyz_flipy.y > 0.0) ?
                max(offset_z_max, offset_zzzz.w) : offset_z_max;
            offset_z_max = max(offset_z_max, eyespace_xyz_flipy.z);
        }
        eye_pos.z += offset_z_max;
    }
    return eye_pos;
}

float3 get_ideal_global_eye_pos(const float3x3 local_to_global,
    const float2 geom_aspect, const float geom_mode)
{
    //  Called UNCONDITIONALLY from the vertex shader below, regardless of
    //  geom_mode (even geom_mode == 0 / "off" still runs the sphere-formula
    //  path here, since geom_mode < 2.5 selects sphere math). The result is
    //  simply unused downstream when the fragment shader's curvature branch
    //  doesn't fire.
    const float3 high_view = float3(0.0, geom_aspect.y, -geom_view_dist);
    const float3 low_view = high_view * float3(1.0, -1.0, 1.0);
    const float len_sq = dot(high_view, high_view);
    const float fov = abs(acos(dot(high_view, low_view)/len_sq));
    const float eye_z_spherical = geom_radius/sin(fov*0.5);
    const float3 eye_pos = geom_mode < 2.5 ?
        float3(0.0, 0.0, eye_z_spherical) :
        float3(0.0, 0.0, max(geom_view_dist, eye_z_spherical));

    static const int num_points = MAX_POINT_CLOUD_SIZE;
    float3 global_coords[MAX_POINT_CLOUD_SIZE];
    global_coords[0] = mul(local_to_global, uv_to_xyz(float2(0.0, 0.0), geom_aspect, geom_mode));
    global_coords[1] = mul(local_to_global, uv_to_xyz(float2(0.0, -0.5), geom_aspect, geom_mode));
    global_coords[2] = mul(local_to_global, uv_to_xyz(float2(0.0, 0.5), geom_aspect, geom_mode));
    global_coords[3] = mul(local_to_global, uv_to_xyz(float2(-0.5, 0.0), geom_aspect, geom_mode));
    global_coords[4] = mul(local_to_global, uv_to_xyz(float2(0.5, 0.0), geom_aspect, geom_mode));
    global_coords[5] = mul(local_to_global, uv_to_xyz(float2(-0.5, -0.5), geom_aspect, geom_mode));
    global_coords[6] = mul(local_to_global, uv_to_xyz(float2(0.5, -0.5), geom_aspect, geom_mode));
    global_coords[7] = mul(local_to_global, uv_to_xyz(float2(-0.5, 0.5), geom_aspect, geom_mode));
    global_coords[8] = mul(local_to_global, uv_to_xyz(float2(0.5, 0.5), geom_aspect, geom_mode));
    float num_negative_z_coords = 0.0;
    for(int i = 0; i < num_points; i++)
    {
        num_negative_z_coords += float(global_coords[0].z < 0.0);
    }
    return num_negative_z_coords > 0.5 ? eye_pos :
        get_ideal_global_eye_pos_for_points(eye_pos, geom_aspect,
            global_coords, num_points);
}

float3x3 get_pixel_to_object_matrix(const float3x3 global_to_local,
    const float3 eye_pos_local, const float3 view_vec_global,
    const float3 intersection_pos_local, const float3 normal,
    const float2 output_size_inv)
{
    const float3 pos = intersection_pos_local;
    const float3 eye_pos = eye_pos_local;
    const float3 view_vec_right_global = view_vec_global +
        float3(output_size_inv.x, 0.0, 0.0);
    const float3 view_vec_down_global = view_vec_global +
        float3(0.0, -output_size_inv.y, 0.0);
    const float3 view_vec_right_local =
        mul(global_to_local, view_vec_right_global);
    const float3 view_vec_down_local =
        mul(global_to_local, view_vec_down_global);
    const float3 intersection_vec_dot_normal = float3(dot(pos - eye_pos, normal), dot(pos - eye_pos, normal), dot(pos - eye_pos, normal));
    const float3 right_pos = eye_pos + (intersection_vec_dot_normal /
        dot(view_vec_right_local, normal))*view_vec_right_local;
    const float3 down_pos = eye_pos + (intersection_vec_dot_normal /
        dot(view_vec_down_local, normal))*view_vec_down_local;
    const float3 object_right_vec = right_pos - pos;
    const float3 object_down_vec = down_pos - pos;
    const float3x3 pixel_to_object = float3x3(
        object_right_vec.x, object_down_vec.x, 0.0,
        object_right_vec.y, object_down_vec.y, 0.0,
        object_right_vec.z, object_down_vec.z, 0.0);
    return pixel_to_object;
}

float3x3 get_object_to_tangent_matrix(const float3 intersection_pos_local,
    const float3 normal, const float2 geom_aspect, const float geom_mode)
{
    const float3 pos = intersection_pos_local;
    static const float3 x_vec = float3(1.0, 0.0, 0.0);
    static const float3 y_vec = float3(0.0, 1.0, 0.0);
    float3 cotangent_unscaled, cobitangent_unscaled;
    //  geom_mode should be constant-folded without RUNTIME_GEOMETRY_MODE --
    //  but RUNTIME_GEOMETRY_MODE IS on for this preset, so this is a genuine
    //  runtime branch, not compile-time dead:
    if(geom_mode < 1.5)
    {
        //  Sphere (this is the branch that matters at the DEFAULT geom_mode = 0):
        cotangent_unscaled = normalize(cross(y_vec, pos)) * geom_aspect.y;
        cobitangent_unscaled = normalize(cross(x_vec, pos)) * geom_aspect.x;
    }
    else if(geom_mode < 2.5)
    {
        //  Sphere, alternate mapping:
        const float3 tangent = normalize(
            cross(y_vec, float3(pos.x, 0.0, pos.z))) * geom_aspect.x;
        const float3 bitangent = normalize(
            cross(x_vec, float3(0.0, pos.yz))) * geom_aspect.y;
        cotangent_unscaled = cross(normal, bitangent);
        cobitangent_unscaled = cross(tangent, normal);
    }
    else
    {
        //  Cylinder:
        cotangent_unscaled = cross(y_vec, normal) * geom_aspect.y;
        cobitangent_unscaled = float3(0.0, -geom_aspect.x, 0.0);
    }
    const float3 computed_normal =
        cross(cobitangent_unscaled, cotangent_unscaled);
    const float inv_determinant = rsqrt(dot(computed_normal, computed_normal));
    const float3 cotangent = cotangent_unscaled * inv_determinant;
    const float3 cobitangent = cobitangent_unscaled * inv_determinant;
    const float3x3 object_to_tangent = float3x3(cotangent, cobitangent, normal);
    return object_to_tangent;
}

float2 get_curved_video_uv_coords_and_tangent_matrix(
    const float2 flat_video_uv, const float3 eye_pos_local,
    const float2 output_size_inv, const float2 geom_aspect,
    const float geom_mode, const float3x3 global_to_local,
    out float2x2 pixel_to_tangent_video_uv)
{
    const float2 view_uv = (flat_video_uv - float2(0.5)) * geom_aspect;
    const float3 view_vec_global =
        float3(view_uv.x, -view_uv.y, -geom_view_dist);
    const float3 view_vec_local = mul(global_to_local, view_vec_global);
    float3 pos;
    const float2 centered_uv = view_vec_to_uv(
        view_vec_local, eye_pos_local, geom_aspect, geom_mode, pos);
    const float2 video_uv = centered_uv + float2(0.5);
    //  DEAD (DRIVERS_ALLOW_DERIVATIVES is off): the ddx/ddy branch is omitted.
    //  ACTIVE: manual matrix branch, and geom_force_correct_tangent_matrix ==
    //  true (static const) -> the full pixel_to_object/object_to_tangent path:
    if(geom_force_correct_tangent_matrix)
    {
        const float3 normal_base = geom_mode < 2.5 ? pos :
            float3(pos.x, 0.0, pos.z);
        const float3 normal = normalize(normal_base);
        const float3x3 pixel_to_object = get_pixel_to_object_matrix(
            global_to_local, eye_pos_local, view_vec_global, pos, normal,
            output_size_inv);
        const float3x3 object_to_tangent = get_object_to_tangent_matrix(
            pos, normal, geom_aspect, geom_mode);
        const float3x3 pixel_to_tangent3x3 =
            mul(object_to_tangent, pixel_to_object);
        pixel_to_tangent_video_uv = float2x2(
            pixel_to_tangent3x3[0][0], pixel_to_tangent3x3[0][1], pixel_to_tangent3x3[1][0], pixel_to_tangent3x3[1][1]);
    }
    else
    {
        //  DEAD (geom_force_correct_tangent_matrix is always true here):
        pixel_to_tangent_video_uv = float2x2(
            output_size_inv.x, 0.0, 0.0, output_size_inv.y);
    }
    return video_uv;
}

float get_border_dim_factor(const float2 video_uv, const float2 geom_aspect)
{
    //  NOTE: penetration_ratio below is declared "const" and then reassigned
    //  inside the if -- only legal because compat_macros.inc #defines `const`
    //  to nothing. Port this as a mutable local (`var` in WGSL), not `let`.
    const float2 edge_dists = min(video_uv, float2(1.0) - video_uv) *
        geom_aspect;
    const float2 border_penetration =
        max(float2(border_size) - edge_dists, float2(0.0));
    const float penetration_ratio = length(border_penetration)/border_size;
    if (border_size == 0.0)
        penetration_ratio = 0.0;
    const float border_escape_ratio = max(1.0 - penetration_ratio, 0.0);
    const float border_dim_factor =
        pow(border_escape_ratio, border_darkness) * max(1.0, border_compress);
    return min(border_dim_factor, 1.0);
}


// ----------------------------------------------------------------------------
// crt-royale/src/tex2Dantialias.h
// ANTIALIAS_OVERRIDE_BASICS + ANTIALIAS_OVERRIDE_PARAMETERS are both
// #defined by bind-shader-params.h, so the static aa_level/aa_filter/
// aa_temporal declarations at the top of the original file are skipped
// (they come from user-settings.h instead -- already known: aa_level=12.0,
// aa_filter=6.0, aa_temporal=false). aa_cubic_c/aa_gauss_sigma and
// get_aa_subpixel_r_offset() also come from bind-shader-params.h (already
// have them). Only the ANTIALIAS_OVERRIDE_STATIC_CONSTANTS block below is
// NOT overridden anywhere, so it's still live from this file.
// ----------------------------------------------------------------------------

static const float aa_pixel_diameter = 1.0;
static const float aa_lanczos_lobes = 3.0;
static const float aa_gauss_support = 1.0 / aa_pixel_diameter;
static const float aa_tent_support = 1.0 / aa_pixel_diameter;
//  aa_filter == 6.0 (cubic) is in the "< 8.5" bracket -> float2(1.0, 0.0):
static const float2 aa_xy_axis_importance = float2(1.0, 0.0);

static const float aa_box_support = 0.5;
static const float aa_cubic_support = 2.0;

//  RUNTIME_ANTIALIAS_WEIGHTS is ON -> these globals ARE used (ACTIVE):
float aa_cubic_b;
float cubic_branch1_x3_coeff;
float cubic_branch1_x2_coeff;
float cubic_branch1_x0_coeff;
float cubic_branch2_x3_coeff;
float cubic_branch2_x2_coeff;
float cubic_branch2_x1_coeff;
float cubic_branch2_x0_coeff;

void assign_aa_cubic_constants()
{
    //  ACTIVE (RUNTIME_ANTIALIAS_WEIGHTS is on). aa_filter == 6.0 is in
    //  (5.5, 7.5) so this condition is compile-time true for this preset,
    //  but I left it as a runtime `if` since aa_cubic_c itself is a runtime
    //  uniform (global.aa_cubic_c) and this needs to re-run when it changes:
    if(aa_filter > 5.5 && aa_filter < 7.5)
    {
        aa_cubic_b = 1.0 - 2.0*aa_cubic_c;
        cubic_branch1_x3_coeff = 12.0 - 9.0*aa_cubic_b - 6.0*aa_cubic_c;
        cubic_branch1_x2_coeff = -18.0 + 12.0*aa_cubic_b + 6.0*aa_cubic_c;
        cubic_branch1_x0_coeff = 6.0 - 2.0 * aa_cubic_b;
        cubic_branch2_x3_coeff = -aa_cubic_b - 6.0 * aa_cubic_c;
        cubic_branch2_x2_coeff = 6.0*aa_cubic_b + 30.0*aa_cubic_c;
        cubic_branch2_x1_coeff = -12.0*aa_cubic_b - 48.0*aa_cubic_c;
        cubic_branch2_x0_coeff = 8.0*aa_cubic_b + 24.0*aa_cubic_c;
    }
}

inline float4 get_subpixel_support_diam_and_final_axis_importance()
{
    //  aa_filter == 6.0 -> base_support_radius resolves to aa_cubic_support:
    static const float base_support_radius = aa_cubic_support;
    const float2 subpixel_support_radius_raw =
        float2(base_support_radius) + abs(get_aa_subpixel_r_offset());
    //  ACTIVE (aa_filter is not < 1.5):
    const float2 subpixel_support_radius = max(float2(aa_box_support, aa_box_support),
        subpixel_support_radius_raw * aa_xy_axis_importance);
    const float2 final_axis_importance = aa_xy_axis_importance *
        subpixel_support_radius_raw/subpixel_support_radius;
    const float2 subpixel_support_diam = 2.0 * subpixel_support_radius;
    return float4(subpixel_support_diam, final_axis_importance);
}

inline float eval_cubic_filter(const float dist)
{
    //  ACTIVE (RUNTIME_ANTIALIAS_WEIGHTS is on): reads the globals set by
    //  assign_aa_cubic_constants() instead of recomputing them locally.
    const float abs_dist = abs(dist);
    return (abs_dist < 1.0 ?
        (cubic_branch1_x3_coeff*abs_dist +
            cubic_branch1_x2_coeff)*abs_dist*abs_dist +
            cubic_branch1_x0_coeff :
        abs_dist < 2.0 ?
            ((cubic_branch2_x3_coeff*abs_dist +
                cubic_branch2_x2_coeff)*abs_dist +
                cubic_branch2_x1_coeff)*abs_dist + cubic_branch2_x0_coeff :
            0.0)/6.0;
}

inline float eval_separable_cubic_filter(const float2 offset)
{
    return eval_cubic_filter(offset.x) *
        eval_cubic_filter(offset.y);
}

inline float3 eval_unorm_rgb_weights(const float2 offset,
    const float2 final_axis_importance)
{
    const float2 offset_g = offset * final_axis_importance;
    const float2 aa_r_offset = get_aa_subpixel_r_offset();
    const float2 offset_r = offset_g - aa_r_offset * final_axis_importance;
    const float2 offset_b = offset_g + aa_r_offset * final_axis_importance;
    //  ACTIVE branch for this preset (aa_filter == 6.0, in [5.5, 6.5)):
    //  all other filter branches (box/tent/Gaussian/Lanczos) are dead here
    //  since aa_filter is compile-time fixed for this pass.
    return float3(
        eval_cubic_filter(offset_r.x) * eval_cubic_filter(offset_r.y),
        eval_cubic_filter(offset_g.x) * eval_cubic_filter(offset_g.y),
        eval_cubic_filter(offset_b.x) * eval_cubic_filter(offset_b.y));
}

inline float4 tex2Daa_tiled_linearize(const sampler2D samp, const float2 s)
{
    //  ACTIVE (ANTIALIAS_DISABLE_ANISOTROPIC never #defined):
    return tex2D_linearize(samp, s);
}

inline float2 get_frame_sign(const float frame)
{
    //  ACTIVE else (aa_temporal is a static const false):
    if(aa_temporal)
    {
        const float frame_odd = float(fmod(frame, 2.0) > 0.5);
        const float2 aa_r_offset = get_aa_subpixel_r_offset();
        const float2 mirror = -float2(abs(aa_r_offset.x) < (FIX_ZERO(0.0)), abs(aa_r_offset.y) < (FIX_ZERO(0.0)));
        return mirror;
    }
    else
    {
        return float2(1.0, 1.0);
    }
}

float3 tex2Daa_subpixel_weights_only(const sampler2D tex,
    const float2 tex_uv, const float2x2 pixel_to_tex_uv)
{
    //  Unused for this preset's default config (aa_level == 12.0 always
    //  selects tex2Daa12x below), but kept since it's cheap and
    //  code-identical to what the .h ships.
    const float2 aa_r_offset = get_aa_subpixel_r_offset();
    const float2 aa_r_offset_uv_offset = mul(pixel_to_tex_uv, aa_r_offset);
    const float color_g = tex2D_linearize(tex, tex_uv).g;
    const float color_r = tex2D_linearize(tex, tex_uv + aa_r_offset_uv_offset).r;
    const float color_b = tex2D_linearize(tex, tex_uv - aa_r_offset_uv_offset).b;
    return float3(color_r, color_g, color_b);
}

//  ACTIVE for this preset: aa_level == 12.0 (static const) always selects
//  this one out of tex2Daa()'s dispatcher (see tex2Daa() at the bottom) --
//  the 4x/5x/6x/7x/8x/16x/20x/24x/debug variants are unreachable and omitted.
float3 tex2Daa12x(const sampler2D tex, const float2 tex_uv,
    const float2x2 pixel_to_tex_uv, const float frame)
{
    //  Diagonally symmetric 12-superqueens sampling pattern.
    static const float grid_size = 12.0;
    assign_aa_cubic_constants();
    const float4 ssd_fai = get_subpixel_support_diam_and_final_axis_importance();
    const float2 subpixel_support_diameter = ssd_fai.xy;
    const float2 final_axis_importance = ssd_fai.zw;
    const float2 xy_step = float2(1.0)/grid_size * subpixel_support_diameter;
    const float2 xy_start_offset = float2(0.5 - grid_size*0.5) * xy_step;
    const float2 xy_offset0 = xy_start_offset + float2(3.0, 0.0) * xy_step;
    const float2 xy_offset1 = xy_start_offset + float2(9.0, 1.0) * xy_step;
    const float2 xy_offset2 = xy_start_offset + float2(6.0, 2.0) * xy_step;
    const float2 xy_offset3 = xy_start_offset + float2(1.0, 3.0) * xy_step;
    const float2 xy_offset4 = xy_start_offset + float2(11.0, 4.0) * xy_step;
    const float2 xy_offset5 = xy_start_offset + float2(4.0, 5.0) * xy_step;
    const float3 w0 = eval_unorm_rgb_weights(xy_offset0, final_axis_importance);
    const float3 w1 = eval_unorm_rgb_weights(xy_offset1, final_axis_importance);
    const float3 w2 = eval_unorm_rgb_weights(xy_offset2, final_axis_importance);
    const float3 w3 = eval_unorm_rgb_weights(xy_offset3, final_axis_importance);
    const float3 w4 = eval_unorm_rgb_weights(xy_offset4, final_axis_importance);
    const float3 w5 = eval_unorm_rgb_weights(xy_offset5, final_axis_importance);
    const float3 w6 = w5.bgr;
    const float3 w7 = w4.bgr;
    const float3 w8 = w3.bgr;
    const float3 w9 = w2.bgr;
    const float3 w10 = w1.bgr;
    const float3 w11 = w0.bgr;
    const float3 half_sum = w0 + w1 + w2 + w3 + w4 + w5;
    const float3 w_sum = half_sum + half_sum.bgr;
    const float3 w_sum_inv = float3(1.0)/w_sum;
    const float2x2 true_pixel_to_tex_uv =
        float2x2((pixel_to_tex_uv * aa_pixel_diameter));
    const float2 frame_sign = get_frame_sign(frame);
    const float2 uv_offset0 = mul(true_pixel_to_tex_uv, xy_offset0 * frame_sign);
    const float2 uv_offset1 = mul(true_pixel_to_tex_uv, xy_offset1 * frame_sign);
    const float2 uv_offset2 = mul(true_pixel_to_tex_uv, xy_offset2 * frame_sign);
    const float2 uv_offset3 = mul(true_pixel_to_tex_uv, xy_offset3 * frame_sign);
    const float2 uv_offset4 = mul(true_pixel_to_tex_uv, xy_offset4 * frame_sign);
    const float2 uv_offset5 = mul(true_pixel_to_tex_uv, xy_offset5 * frame_sign);
    const float3 sample0 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset0).rgb;
    const float3 sample1 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset1).rgb;
    const float3 sample2 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset2).rgb;
    const float3 sample3 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset3).rgb;
    const float3 sample4 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset4).rgb;
    const float3 sample5 = tex2Daa_tiled_linearize(tex, tex_uv + uv_offset5).rgb;
    const float3 sample6 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset5).rgb;
    const float3 sample7 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset4).rgb;
    const float3 sample8 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset3).rgb;
    const float3 sample9 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset2).rgb;
    const float3 sample10 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset1).rgb;
    const float3 sample11 = tex2Daa_tiled_linearize(tex, tex_uv - uv_offset0).rgb;
    return w_sum_inv * (
        w0 * sample0 + w1 * sample1 + w2 * sample2 + w3 * sample3 +
        w4 * sample4 + w5 * sample5 + w6 * sample6 + w7 * sample7 +
        w8 * sample8 + w9 * sample9 + w10 * sample10 + w11 * sample11);
}

inline float3 tex2Daa(const sampler2D tex, const float2 tex_uv,
    const float2x2 pixel_to_tex_uv, const float frame)
{
    //  ACTIVE (aa_level == 12.0 is a static const -> always this branch):
    return tex2Daa12x(tex, tex_uv, pixel_to_tex_uv, frame);
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 15 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-geometry-aa-last-pass.h
// ----------------------------------------------------------------------------

//  Pass settings (this is LAST_PASS -- gamma_encode_output == true below):
#define LAST_PASS
#define SIMULATE_CRT_ON_LCD

float2x2 mul_scale(float2 scale, float2x2 matrix)
{
    vec4 temp_matrix = (vec4(matrix[0][0], matrix[0][1], matrix[1][0], matrix[1][1])* scale . xxyy);
    return mat2x2(temp_matrix.x, temp_matrix.y, temp_matrix.z, temp_matrix.w);
}

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec4 video_and_texture_size_inv;
layout(location = 2) out vec2 output_size_inv;
layout(location = 3) out vec3 eye_pos_local;
layout(location = 4) out vec4 geom_aspect_and_overscan;
layout(location = 5) out vec3 global_to_local_row0;
layout(location = 6) out vec3 global_to_local_row1;
layout(location = 7) out vec3 global_to_local_row2;

void main()
{
   gl_Position = global.MVP * Position;
   tex_uv = TexCoord;
    video_and_texture_size_inv =
        float4(1.0, 1.0, 1.0, 1.0) / float4(IN.video_size, IN.texture_size);
    output_size_inv = float2(1.0, 1.0)/IN.output_size;

    const float viewport_aspect_ratio = IN.output_size.x/IN.output_size.y;
    const float2 geom_aspect = get_aspect_vector(viewport_aspect_ratio);
    const float2 geom_overscan = get_geom_overscan_vector();
    geom_aspect_and_overscan = float4(geom_aspect, geom_overscan);

    //  ACTIVE (RUNTIME_GEOMETRY_TILT is on): the static geom_*_static matrix
    //  fallback from the top of the original .h is dead and was omitted.
    const float2 geom_tilt_angle = get_geom_tilt_angle_vector();
    const float2 sin_tilt = sin(geom_tilt_angle);
    const float2 cos_tilt = cos(geom_tilt_angle);
          static const float3x3 rot_x_matrix = float3x3(
              1.0, 0.0, 0.0,
              0.0, cos_tilt.y, -sin_tilt.y,
              0.0, sin_tilt.y, cos_tilt.y);
          static const float3x3 rot_y_matrix = float3x3(
              cos_tilt.x, 0.0, sin_tilt.x,
              0.0, 1.0, 0.0,
              -sin_tilt.x, 0.0, cos_tilt.x);
          static const float3x3 local_to_global =
              mul(rot_y_matrix, rot_x_matrix);
    //  This is a pure rotation, so transpose = inverse:
    const float3x3 global_to_local = transpose(local_to_global);
    global_to_local_row0 = float3(global_to_local[0][0], global_to_local[0][1], global_to_local[0][2]);
    global_to_local_row1 = float3(global_to_local[1][0], global_to_local[1][1], global_to_local[1][2]);
    global_to_local_row2 = float3(global_to_local[2][0], global_to_local[2][1], global_to_local[2][2]);

    //  ACTIVE (RUNTIME_GEOMETRY_MODE is on): geom_mode_runtime default 0.0.
    const float geom_mode = geom_mode_runtime;

    //  Called unconditionally (see notes on get_ideal_global_eye_pos above):
    const float3 eye_pos_global =
        get_ideal_global_eye_pos(local_to_global, geom_aspect, geom_mode);
    eye_pos_local = mul(global_to_local, eye_pos_global);
}

#pragma stage fragment
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec4 video_and_texture_size_inv;
layout(location = 2) in vec2 output_size_inv;
layout(location = 3) in vec3 eye_pos_local;
layout(location = 4) in vec4 geom_aspect_and_overscan;
layout(location = 5) in vec3 global_to_local_row0;
layout(location = 6) in vec3 global_to_local_row1;
layout(location = 7) in vec3 global_to_local_row2;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
    const float2 geom_aspect = geom_aspect_and_overscan.xy;
    const float2 geom_overscan = geom_aspect_and_overscan.zw;
    const float2 video_size_inv = video_and_texture_size_inv.xy;
    const float2 texture_size_inv = video_and_texture_size_inv.zw;
    //  ACTIVE (RUNTIME_GEOMETRY_TILT is on):
    const float3x3 global_to_local = float3x3(global_to_local_row0,
        global_to_local_row1, global_to_local_row2);
    //  ACTIVE (RUNTIME_GEOMETRY_MODE is on):
    const float geom_mode = geom_mode_runtime;

    const float2 flat_video_uv = tex_uv * (IN.texture_size * video_size_inv);
    float2x2 pixel_to_video_uv;
    float2 video_uv_no_geom_overscan;
    //  RUNTIME branch: geom_mode_runtime defaults to 0.0 -> this is FALSE by
    //  default (curvature off) but user-adjustable via Geometry - Mode:
    if(geom_mode > 0.5)
    {
        video_uv_no_geom_overscan =
            get_curved_video_uv_coords_and_tangent_matrix(flat_video_uv,
                eye_pos_local, output_size_inv, geom_aspect,
                geom_mode, global_to_local, pixel_to_video_uv);
    }
    else
    {
        //  ACTIVE by default:
        video_uv_no_geom_overscan = flat_video_uv;
        pixel_to_video_uv = float2x2(
            output_size_inv.x, 0.0, 0.0, output_size_inv.y);
    }
    //  Correct for overscan here (not in curvature code):
    const float2 video_uv =
        (video_uv_no_geom_overscan - float2(0.5, 0.5))/geom_overscan + float2(0.5, 0.5);
    const float2 tex_uv = video_uv * (IN.video_size * texture_size_inv);

    const float2x2 pixel_to_tex_uv =
        mul_scale(IN.video_size * texture_size_inv /
            geom_aspect_and_overscan.zw, pixel_to_video_uv);

    const float2 abs_aa_r_offset = abs(get_aa_subpixel_r_offset());
    //  TRULY dead code (not just default-off): need_subpixel_aa is
    //  hardcoded false in the shipped source, with the real computation
    //  commented out. This is an upstream author decision to disable it,
    //  not something tied to this preset's config:
    const bool need_subpixel_aa = false;
    float3 color;

    //  RUNTIME branch (geom_overscan defaults to (1,1), geom_mode defaults
    //  to 0 -> condition is FALSE by default; user-adjustable):
    if(aa_level > 0.5 && (geom_mode > 0.5 || any(bool2((geom_overscan.x != 1.0), (geom_overscan.y != 1.0)))))
    {
        color = tex2Daa(input_texture, tex_uv, pixel_to_tex_uv, float(IN.frame_count));
    }
    else if(aa_level > 0.5 && need_subpixel_aa)
    {
        //  DEAD (need_subpixel_aa is permanently false -- see above):
        color = tex2Daa_subpixel_weights_only(
            input_texture, tex_uv, pixel_to_tex_uv);
    }
    else
    {
        //  ACTIVE by default (no curvature, overscan == 1.0):
        color = tex2D_linearize(input_texture, tex_uv).rgb;
    }

    //  Dim borders and output the final result:
    const float border_dim_factor = get_border_dim_factor(video_uv, geom_aspect);
    const float3 final_color = color * border_dim_factor;

    //  This is LAST_PASS: gamma_encode_output == true, so encode_output()
    //  here actually applies 1.0/get_lcd_gamma() -- final display gamma
    //  correction for the whole pipeline happens right here:
    FragColor = encode_output(float4(final_color, 1.0));
}
