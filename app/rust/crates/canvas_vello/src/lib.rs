use vello_cpu::{color::AlphaColor, kurbo::BezPath, Pixmap, RenderContext, Resources};

pub mod compose;
#[cfg(not(target_arch = "wasm32"))]
pub mod direct;
#[cfg(not(target_arch = "wasm32"))]
mod gpu;
#[cfg(not(target_arch = "wasm32"))]
mod instance;
#[cfg(not(target_arch = "wasm32"))]
mod worker;

const SIDE: u16 = 1024;

pub struct Raster {
    pub pixels: Vec<u8>,
    pub width: u16,
    pub height: u16,
    pub left: f64,
    pub top: f64,
    pub gpu: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Fill {
    pub argb: u32,
    pub contours: u32,
}

pub fn rasterize(
    points: &[f32],
    counts: &[u32],
    argb: u32,
    scale: f64,
    prefer_gpu: bool,
) -> Option<Raster> {
    if argb >> 24 != 255 {
        return None;
    }
    let contours = u32::try_from(counts.len()).ok()?;
    rasterize_fills(points, counts, &[Fill { argb, contours }], scale, prefer_gpu)
}

pub fn rasterize_fills(
    points: &[f32],
    counts: &[u32],
    fills: &[Fill],
    scale: f64,
    prefer_gpu: bool,
) -> Option<Raster> {
    if !scale.is_finite()
        || scale <= 0.
        || counts.is_empty()
        || counts.len() > 1024
        || points.len() > 400_000
        || fills.is_empty()
        || fills.len() > counts.len()
        || fills.iter().any(|f| f.contours == 0)
        || fills.iter().map(|f| u64::from(f.contours)).sum::<u64>() != counts.len() as u64
        || counts.iter().any(|&n| n < 3)
        || counts.iter().map(|&n| u64::from(n)).sum::<u64>() * 2 != points.len() as u64
    {
        return None;
    }
    let mut min = [f64::INFINITY; 2];
    let mut max = [f64::NEG_INFINITY; 2];
    for pair in points.as_chunks::<2>().0 {
        for axis in 0..2 {
            let v = f64::from(pair[axis]) * scale;
            if !v.is_finite() || v.abs() > 1e8 {
                return None;
            }
            min[axis] = min[axis].min(v.floor() - 1.);
            max[axis] = max[axis].max(v.ceil() + 1.);
        }
    }
    let [left, top] = min;
    let width = (max[0] - left) as u16;
    let height = (max[1] - top) as u16;
    if width > SIDE || height > SIDE {
        return None;
    }
    let mut paths = Vec::with_capacity(fills.len());
    let mut xy = points.as_chunks::<2>().0.iter();
    let mut counts = counts.iter();
    for fill in fills {
        let mut path = BezPath::new();
        for &count in counts.by_ref().take(fill.contours as usize) {
            for (i, p) in xy.by_ref().take(count as usize).enumerate() {
                let pt = (
                    f64::from(p[0]) * scale - left,
                    f64::from(p[1]) * scale - top,
                );
                if i == 0 {
                    path.move_to(pt);
                } else {
                    path.line_to(pt);
                }
            }
            path.close_path();
        }
        let [a, r, g, b] = fill.argb.to_be_bytes();
        paths.push((path, AlphaColor::from_rgba8(r, g, b, a)));
    }
    #[cfg(not(target_arch = "wasm32"))]
    let paths = if prefer_gpu {
        match gpu::draw(paths, width, height) {
            Ok(pixels) => {
                return Some(Raster {
                    pixels,
                    width,
                    height,
                    left,
                    top,
                    gpu: true,
                });
            }
            Err(paths) => paths,
        }
    } else {
        paths
    };
    #[cfg(target_arch = "wasm32")]
    let _ = prefer_gpu;
    let mut context = RenderContext::new(width, height);
    for (path, color) in &paths {
        context.set_paint(*color);
        context.fill_path(path);
    }
    context.flush();
    let mut pixmap = Pixmap::new(width, height);
    context.render(&mut pixmap, &mut Resources::new());
    Some(Raster {
        pixels: pixmap.data_as_u8_slice().to_vec(),
        width,
        height,
        left,
        top,
        gpu: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    const BOX: &[f32] = &[
        -3., 0., 5., 0., 5., 8., -3., 8., -1., 2., -1., 6., 3., 6., 3., 2.,
    ];
    #[test]
    fn closed_contours_keep_holes_and_transparent_border() {
        let _gpu = crate::gpu::testing::shared();
        for scale in [1., 2., 1.] {
            let cpu = rasterize(BOX, &[4, 4], 0xff1234ab, scale, false).unwrap();
            assert!(!cpu.gpu);
            assert_eq!((cpu.left, cpu.top), (-3. * scale - 1., -1.));
            let row = usize::from(cpu.width) * 4;
            assert_eq!(&cpu.pixels[..4], &[0; 4]);
            assert_eq!(&cpu.pixels[row + 4..row + 8], &[18, 52, 171, 255]);
            let mid = (cpu.height as usize / 2) * row + row / 2;
            assert_eq!(&cpu.pixels[mid..mid + 4], &[0; 4]);
            let auto = rasterize(BOX, &[4, 4], 0xff1234ab, scale, true).unwrap();
            if std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() {
                assert!(auto.gpu);
            }
            assert_eq!(auto.pixels, cpu.pixels);
        }
    }
    #[test]
    fn rejects_oversize_invalid_and_translucent_input() {
        for s in [0., f64::NAN, 200.] {
            assert!(rasterize(BOX, &[4, 4], u32::MAX, s, false).is_none());
        }
        assert!(rasterize(BOX, &[4], u32::MAX, 1., false).is_none());
        assert!(rasterize(BOX, &[4, 4], 0x88ffffff, 1., false).is_none());
        let fill = |argb, contours| Fill { argb, contours };
        for bad in [&[][..], &[fill(u32::MAX, 1)], &[fill(u32::MAX, 2), fill(u32::MAX, 0)], &[fill(u32::MAX, 3)]] {
            assert!(rasterize_fills(BOX, &[4, 4], bad, 1., false).is_none(), "{bad:?}");
        }
    }

    #[test]
    fn fills_paint_in_order_with_their_own_colors_and_alpha() {
        let _gpu = crate::gpu::testing::shared();
        const HALVES: &[f32] = &[0., 0., 4., 0., 4., 4., 0., 4., 2., 0., 6., 0., 6., 4., 2., 4.];
        let fills = [
            Fill { argb: 0xff0000ff, contours: 1 },
            Fill { argb: 0x80ff0000, contours: 1 },
        ];
        for gpu in [false, true] {
            let raster = rasterize_fills(HALVES, &[4, 4], &fills, 1., gpu).unwrap();
            if !gpu || std::env::var_os("CANVELIS_REQUIRE_GPU").is_some() {
                assert_eq!(raster.gpu, gpu);
            }
            let row = usize::from(raster.width) * 4;
            let at = |x: usize| &raster.pixels[2 * row + x * 4..2 * row + x * 4 + 4];
            assert_eq!(at(2), &[0, 0, 255, 255], "blue alone");
            let both = at(4);
            assert!(both[0].abs_diff(128) <= 1 && both[2].abs_diff(127) <= 1 && both[3] == 255, "{both:?}");
            let red = at(6);
            assert!(red[0].abs_diff(128) <= 1 && red[1] == 0 && red[3].abs_diff(128) <= 1, "{red:?}");
        }
    }
}
