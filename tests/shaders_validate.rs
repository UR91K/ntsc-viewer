//! Parses and validates every WGSL shader in `src/`. wgpu only compiles these
//! at runtime (on device init / first draw), so without this a malformed
//! shader builds clean and only fails when the window opens.

use naga::valid::{Capabilities, ValidationFlags, Validator};

fn validate(name: &str, source: &str) {
    let module = naga::front::wgsl::parse_str(source)
        .unwrap_or_else(|e| panic!("{name}: WGSL parse failed:\n{}", e.emit_to_string(source)));

    Validator::new(ValidationFlags::all(), Capabilities::all())
        .validate(&module)
        .unwrap_or_else(|e| panic!("{name}: WGSL validation failed:\n{e:?}"));
}

macro_rules! shader_test {
    ($test_name:ident, $file:literal) => {
        #[test]
        fn $test_name() {
            validate($file, include_str!(concat!("../src/", $file)));
        }
    };
}

shader_test!(blit, "gpu_renderer_blit.wgsl");
shader_test!(ntsc_encode, "gpu_renderer_ntsc_encode.wgsl");
shader_test!(ntsc_decode, "gpu_renderer_ntsc_decode.wgsl");
shader_test!(ntsc_vresample, "gpu_renderer_ntsc_vresample.wgsl");
shader_test!(ntsc_resample_smooth, "gpu_renderer_ntsc_resample_smooth.wgsl");
