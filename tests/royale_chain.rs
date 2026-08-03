//! Runs the whole crt-royale chain on a headless device.
//!
//! `tests/shaders_validate.rs` catches WGSL that doesn't parse, but most of the
//! ways an eleven-pass chain breaks are on the wgpu side: a bind group that
//! doesn't match its layout, a uniform struct whose Rust and WGSL sizes have
//! drifted, a target format that disagrees with its pipeline. None of that
//! shows up until a window is open with an image dropped on it, which is a slow
//! and manual loop for a port this size - so drive it from a test instead.

#[path = "../src/royale.rs"]
#[allow(dead_code)]
mod royale;

const DECODED: (u32, u32) = (512, 240);
const TARGET: (u32, u32) = (800, 600);

struct Headless {
    device: wgpu::Device,
    queue: wgpu::Queue,
}

/// `None` when the machine has no usable adapter, so the test skips rather than
/// failing for reasons that have nothing to do with the shaders.
fn headless() -> Option<Headless> {
    let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
        backends: wgpu::Backends::PRIMARY,
        ..Default::default()
    });
    let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance,
        compatible_surface: None,
        force_fallback_adapter: false,
    }))
    .ok()?;
    let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
        label: Some("royale_chain_test"),
        required_features: wgpu::Features::empty(),
        required_limits: wgpu::Limits::default(),
        memory_hints: Default::default(),
        ..Default::default()
    }))
    .ok()?;
    Some(Headless { device, queue })
}

/// Stands in for the NTSC decode output: a horizontal ramp with a vertical
/// green wedge, so a pass that silently drops a channel or collapses a gradient
/// is visible in the readback.
fn create_decoded(device: &wgpu::Device, queue: &wgpu::Queue) -> (wgpu::Texture, wgpu::TextureView) {
    let (width, height) = DECODED;
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("decoded"),
        size: wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8UnormSrgb,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[wgpu::TextureFormat::Rgba8Unorm],
    });

    let mut pixels = vec![0u8; (width * height * 4) as usize];
    for y in 0..height {
        for x in 0..width {
            let i = ((y * width + x) * 4) as usize;
            pixels[i] = (x * 255 / (width - 1)) as u8;
            pixels[i + 1] = (y * 255 / (height - 1)) as u8;
            pixels[i + 2] = 128;
            pixels[i + 3] = 255;
        }
    }
    queue.write_texture(
        wgpu::TexelCopyTextureInfo {
            texture: &texture,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        &pixels,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(4 * width),
            rows_per_image: Some(height),
        },
        wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
    );

    // The non-sRGB view crt-royale pass 4 reads through, matching what
    // main.rs hands it.
    let view = texture.create_view(&wgpu::TextureViewDescriptor {
        label: Some("decoded_linear_view"),
        format: Some(wgpu::TextureFormat::Rgba8Unorm),
        ..Default::default()
    });
    (texture, view)
}

fn read_back(
    device: &wgpu::Device,
    queue: &wgpu::Queue,
    texture: &wgpu::Texture,
    width: u32,
    height: u32,
) -> Vec<u8> {
    let unpadded = width * 4;
    let padded = unpadded.div_ceil(256) * 256;
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"),
        size: (padded * height) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let mut encoder =
        device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
    encoder.copy_texture_to_buffer(
        wgpu::TexelCopyTextureInfo {
            texture,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        wgpu::TexelCopyBufferInfo {
            buffer: &buffer,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(padded),
                rows_per_image: Some(height),
            },
        },
        wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
    );
    queue.submit(Some(encoder.finish()));

    let slice = buffer.slice(..);
    let (tx, rx) = std::sync::mpsc::channel();
    slice.map_async(wgpu::MapMode::Read, move |r| {
        let _ = tx.send(r);
    });
    device
        .poll(wgpu::PollType::Wait {
            submission_index: None,
            timeout: None,
        })
        .unwrap();
    rx.recv().unwrap().unwrap();

    let data = slice.get_mapped_range();
    let mut pixels = vec![0u8; (unpadded * height) as usize];
    for row in 0..height {
        let src = (row * padded) as usize;
        let dst = (row * unpadded) as usize;
        pixels[dst..dst + unpadded as usize].copy_from_slice(&data[src..src + unpadded as usize]);
    }
    drop(data);
    buffer.unmap();
    pixels
}

#[test]
fn chain_runs_and_produces_output() {
    let Some(Headless { device, queue }) = headless() else {
        eprintln!("no usable wgpu adapter; skipping");
        return;
    };

    let (_decoded_texture, decoded_view) = create_decoded(&device, &queue);
    let target_format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("target"),
        size: wgpu::Extent3d {
            width: TARGET.0,
            height: TARGET.1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: target_format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let target_view = target.create_view(&wgpu::TextureViewDescriptor::default());

    device.push_error_scope(wgpu::ErrorFilter::Validation);
    let mut chain = royale::Royale::new(&device, &queue, target_format, target_format);

    // Two frames: the first builds the targets, the second reuses them. A
    // bind group that doesn't survive the size-unchanged path would slip
    // through a single-frame test.
    for _ in 0..2 {
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        chain.draw(
            &device,
            &queue,
            &mut encoder,
            &decoded_view,
            DECODED,
            DECODED.0 / 2,
            &target_view,
            (0.0, 0.0, TARGET.0 as f32, TARGET.1 as f32),
            false,
        );
        queue.submit(Some(encoder.finish()));
    }

    if let Some(err) = pollster::block_on(device.pop_error_scope()) {
        panic!("wgpu validation error running the royale chain: {err}");
    }

    let pixels = read_back(&device, &queue, &target, TARGET.0, TARGET.1);
    assert!(
        pixels.chunks(4).any(|px| px[0] > 0 || px[1] > 0 || px[2] > 0),
        "royale chain wrote an entirely black frame"
    );

    // The chain dims twice (pass 5's auto-dim, then the mask's average
    // brightness) and undims both in pass 14. If that bookkeeping doesn't
    // cancel, the frame comes out either near-black or clipped white - and
    // a NaN anywhere lands as 0 after the unorm clamp, so this catches that too.
    let mean = pixels
        .chunks(4)
        .map(|px| px[0] as u64 + px[1] as u64 + px[2] as u64)
        .sum::<u64>() as f64
        / (pixels.len() / 4) as f64
        / 3.0;
    eprintln!("mean output brightness: {mean:.1}/255");
    assert!(
        (4.0..250.0).contains(&mean),
        "mean output brightness {mean:.1}/255 is implausible; the dim/undim \
         bookkeeping across passes 5, 11, 12 and 14 doesn't cancel"
    );

    // Input R ramps left to right, so output R must too. Compared as column
    // means over the outer tenths, because the phosphor mask modulates
    // individual columns hard.
    let column_mean_r = |x0: usize, x1: usize| {
        let mut sum = 0u64;
        for y in 0..TARGET.1 as usize {
            for x in x0..x1 {
                sum += pixels[(y * TARGET.0 as usize + x) * 4] as u64;
            }
        }
        sum as f64 / ((x1 - x0) * TARGET.1 as usize) as f64
    };
    let tenth = TARGET.0 as usize / 10;
    let left = column_mean_r(0, tenth);
    let right = column_mean_r(TARGET.0 as usize - tenth, TARGET.0 as usize);
    assert!(
        right > left + 4.0,
        "output red doesn't increase left to right ({left:.1} -> {right:.1}); \
         the input ramp isn't surviving the horizontal reconstruction"
    );
}

/// Pass 14 applies pass 15's border vignette, the one part of that unported pass
/// that's on at crt-royale's defaults. It must darken a thin band at the edges
/// and leave the interior at exactly full brightness - `border_compress` scaling
/// the falloff past 1.0 before the clamp is what guarantees the second half.
#[test]
fn border_dim_darkens_only_the_edges() {
    let Some(Headless { device, queue }) = headless() else {
        eprintln!("no usable wgpu adapter; skipping");
        return;
    };

    let (_decoded_texture, decoded_view) = create_decoded(&device, &queue);
    let target_format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("target"),
        size: wgpu::Extent3d {
            width: TARGET.0,
            height: TARGET.1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: target_format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let target_view = target.create_view(&wgpu::TextureViewDescriptor::default());

    let mut chain = royale::Royale::new(&device, &queue, target_format, target_format);
    let mut encoder =
        device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
    chain.draw(
        &device,
        &queue,
        &mut encoder,
        &decoded_view,
        DECODED,
        DECODED.0 / 2,
        &target_view,
        (0.0, 0.0, TARGET.0 as f32, TARGET.1 as f32),
        false,
    );
    queue.submit(Some(encoder.finish()));
    let pixels = read_back(&device, &queue, &target, TARGET.0, TARGET.1);

    // Every measurement averages over a *band*, not a single row or column: the
    // scanlines make consecutive rows alternate bright and dark, and the mask
    // does the same to columns, so single-line samples say more about which
    // phase they landed on than about the vignette.
    let band_mean = |x0: usize, x1: usize, y0: usize, y1: usize| {
        let mut sum = 0f64;
        for y in y0..y1 {
            for x in x0..x1 {
                let i = (y * TARGET.0 as usize + x) * 4;
                sum += pixels[i] as f64 + pixels[i + 1] as f64 + pixels[i + 2] as f64;
            }
        }
        sum / ((x1 - x0) * (y1 - y0)) as f64
    };
    let (w, h) = (TARGET.0 as usize, TARGET.1 as usize);
    // Wide enough to span several scanlines and several mask triads.
    let band = 20;

    let centre = band_mean(w / 2 - band, w / 2 + band, h / 2 - band, h / 2 + band);
    let horizontal_strip = |y0: usize, y1: usize| band_mean(0, w, y0, y1);
    let vertical_strip = |x0: usize, x1: usize| band_mean(x0, x1, 0, h);

    for (name, edge, reference) in [
        ("top", horizontal_strip(0, 3), horizontal_strip(h / 2 - band, h / 2 + band)),
        ("bottom", horizontal_strip(h - 3, h), horizontal_strip(h / 2 - band, h / 2 + band)),
        ("left", vertical_strip(0, 3), vertical_strip(w / 2 - band, w / 2 + band)),
        ("right", vertical_strip(w - 3, w), vertical_strip(w / 2 - band, w / 2 + band)),
    ] {
        assert!(
            edge < reference * 0.9,
            "{name} edge ({edge:.1}) isn't dimmed relative to the middle ({reference:.1})"
        );
    }

    // border_size is 0.015 in aspect-corrected units, and border_compress
    // scales the falloff past 1.0 before the clamp, so the band should be fully
    // finished within ~10px at this size. 5% in must be completely clear of it -
    // this is meant to be a thin edge treatment, not a gradient across the
    // picture.
    let inset = h / 20;
    let inset_strip = horizontal_strip(inset, inset + band);
    let same_depth_centre = band_mean(w / 2 - band, w / 2 + band, inset, inset + band);
    assert!(
        inset_strip > same_depth_centre * 0.9,
        "the vignette still reaches {inset}px in ({inset_strip:.1} across the full width \
         vs {same_depth_centre:.1} in the middle of the same rows); border_compress should \
         confine it to the outermost band"
    );
    assert!(
        centre > 0.0,
        "centre band is black, so the comparisons above are meaningless"
    );
}

/// Runs the chain once and hands back the requested intermediate's contents.
fn run_and_read(
    device: &wgpu::Device,
    queue: &wgpu::Queue,
    pass_name: &str,
) -> (Vec<u8>, u32, u32) {
    let (_decoded_texture, decoded_view) = create_decoded(device, queue);
    let target_format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("target"),
        size: wgpu::Extent3d {
            width: TARGET.0,
            height: TARGET.1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: target_format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        view_formats: &[],
    });
    let target_view = target.create_view(&wgpu::TextureViewDescriptor::default());

    let mut chain = royale::Royale::new(device, queue, target_format, target_format);
    let mut encoder =
        device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
    chain.draw(
        device,
        queue,
        &mut encoder,
        &decoded_view,
        DECODED,
        DECODED.0 / 2,
        &target_view,
        (0.0, 0.0, TARGET.0 as f32, TARGET.1 as f32),
        false,
    );
    queue.submit(Some(encoder.finish()));

    let (texture, width, height) = chain
        .debug_targets()
        .find(|(name, ..)| *name == pass_name)
        .map(|(_, tex, w, h)| (tex.clone(), w, h))
        .unwrap_or_else(|| panic!("no royale target named {pass_name}"));
    let pixels = read_back(device, queue, &texture, width, height);
    (pixels, width, height)
}

/// Pass 5 resamples 240 source scanlines to a 600px viewport with the beam
/// profile, and pass 11 multiplies that by the mask. A smooth input therefore
/// has to come out banded vertically: 240 bright lines with gaps between them.
/// If pass 5's beam math or its scanline indexing is wrong the usual failure is
/// a smooth gradient (no banding at all) or solid black, both caught here.
#[test]
fn masked_scanlines_are_banded_vertically() {
    let Some(Headless { device, queue }) = headless() else {
        eprintln!("no usable wgpu adapter; skipping");
        return;
    };

    let (pixels, width, height) = run_and_read(&device, &queue, "pass11_masked_scanlines");
    assert_eq!((width, height), TARGET);

    // Average each row across x, so the mask's horizontal stripes average out
    // and only the vertical scanline profile is left.
    let row_means: Vec<f32> = (0..height as usize)
        .map(|y| {
            let mut sum = 0u32;
            for x in 0..width as usize {
                let i = (y * width as usize + x) * 4;
                sum += pixels[i] as u32 + pixels[i + 1] as u32 + pixels[i + 2] as u32;
            }
            sum as f32 / (width as f32 * 3.0)
        })
        .collect();

    let brightest = row_means.iter().copied().fold(0.0f32, f32::max);
    assert!(
        brightest > 4.0,
        "MASKED_SCANLINES is essentially black (brightest row mean {brightest:.2})"
    );

    // Count sign changes in the row-to-row derivative: one peak per source
    // scanline means roughly 2 * 240 turning points. Well under that would mean
    // the scanlines have been smeared together.
    let mut turning_points = 0;
    for w in row_means.windows(3) {
        let rising = w[1] > w[0];
        let falling = w[2] < w[1];
        if rising && falling {
            turning_points += 1;
        }
    }
    assert!(
        turning_points > 100,
        "MASKED_SCANLINES has only {turning_points} vertical peaks across {height} rows; \
         expected roughly one per source scanline ({}), so the beam profile is smearing \
         lines together instead of resolving them",
        DECODED.1
    );
}

/// Passes 9 and 10 resize the phosphor mask LUT. A phosphor mask is by
/// definition a repeating RGB stripe pattern, so its resized form has to vary
/// horizontally and put different energy in different channels. Getting the
/// tiling or the sinc weights wrong tends to produce flat grey or solid black,
/// both of which this catches - and neither of which "the chain ran" would.
#[test]
fn mask_resize_produces_a_patterned_tile() {
    let Some(Headless { device, queue }) = headless() else {
        eprintln!("no usable wgpu adapter; skipping");
        return;
    };

    let (_decoded_texture, decoded_view) = create_decoded(&device, &queue);
    let target_format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let target = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("target"),
        size: wgpu::Extent3d {
            width: TARGET.0,
            height: TARGET.1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: target_format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        view_formats: &[],
    });
    let target_view = target.create_view(&wgpu::TextureViewDescriptor::default());

    let mut chain = royale::Royale::new(&device, &queue, target_format, target_format);
    let mut encoder =
        device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
    chain.draw(
        &device,
        &queue,
        &mut encoder,
        &decoded_view,
        DECODED,
        DECODED.0 / 2,
        &target_view,
        (0.0, 0.0, TARGET.0 as f32, TARGET.1 as f32),
        false,
    );
    queue.submit(Some(encoder.finish()));

    let (_, mask_texture, width, height) = chain
        .debug_targets()
        .find(|(name, ..)| *name == "pass10_mask_resize_horizontal")
        .map(|(name, tex, w, h)| (name, tex.clone(), w, h))
        .expect("MASK_RESIZE target missing");

    let pixels = read_back(&device, &queue, &mask_texture, width, height);

    // Row 0 is inside the first resized tile, so it must carry the mask
    // pattern.
    let row: Vec<[u8; 3]> = (0..width as usize)
        .map(|x| {
            let i = x * 4;
            [pixels[i], pixels[i + 1], pixels[i + 2]]
        })
        .collect();

    let brightest = row.iter().flatten().copied().max().unwrap();
    assert!(
        brightest > 8,
        "MASK_RESIZE is essentially black (brightest channel {brightest}); \
         the sinc weights or tiling are wrong"
    );

    let luma = |px: &[u8; 3]| px[0] as i32 + px[1] as i32 + px[2] as i32;
    let (lo, hi) = row.iter().fold((i32::MAX, i32::MIN), |(lo, hi), px| {
        (lo.min(luma(px)), hi.max(luma(px)))
    });
    assert!(
        hi - lo > 16,
        "MASK_RESIZE has no horizontal structure (luma range {lo}..{hi}); \
         it should be a repeating phosphor stripe, not a flat fill"
    );

    // The stripes are per-channel, so at least one pixel has to be clearly
    // dominated by one channel.
    assert!(
        row.iter().any(|px| {
            let max = px.iter().copied().max().unwrap() as i32;
            let min = px.iter().copied().min().unwrap() as i32;
            max - min > 16
        }),
        "MASK_RESIZE has no per-channel separation; the RGB phosphor stripes \
         have been averaged away"
    );
}

#[test]
fn targets_are_rebuilt_when_the_viewport_changes() {
    let Some(Headless { device, queue }) = headless() else {
        eprintln!("no usable wgpu adapter; skipping");
        return;
    };

    let (_decoded_texture, decoded_view) = create_decoded(&device, &queue);
    let target_format = wgpu::TextureFormat::Rgba8UnormSrgb;
    device.push_error_scope(wgpu::ErrorFilter::Validation);
    let mut chain = royale::Royale::new(&device, &queue, target_format, target_format);

    // Pass 5 is source-width x viewport-height and passes 9/10 scale with the
    // viewport, so a resize has to reallocate most of the chain. Sizes chosen
    // to make the mask passes land on different integer sizes.
    for (w, h) in [(800u32, 600u32), (1280, 720), (313, 197)] {
        let target = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("target"),
            size: wgpu::Extent3d {
                width: w,
                height: h,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: target_format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let view = target.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        chain.draw(
            &device,
            &queue,
            &mut encoder,
            &decoded_view,
            DECODED,
            DECODED.0 / 2,
            &view,
            (0.0, 0.0, w as f32, h as f32),
            false,
        );
        queue.submit(Some(encoder.finish()));
    }

    if let Some(err) = pollster::block_on(device.pop_error_scope()) {
        panic!("wgpu validation error after a viewport change: {err}");
    }
}
