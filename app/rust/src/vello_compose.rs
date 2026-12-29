use canvas_vello::compose::{self, Blend, Composition, Op};
use canvas_vello::Raster;

#[unsafe(no_mangle)]
pub extern "C" fn canvelis_image_generation(id: u64) -> u64 {
    compose::image_stats(id).map_or(0, |(serial, _)| serial)
}

#[unsafe(no_mangle)]
pub extern "C" fn canvelis_image_uploads(id: u64) -> i64 {
    compose::image_stats(id).map_or(-1, |(_, uploads)| uploads as i64)
}

const FILL: u32 = 0;
const IMAGE: u32 = 1;
const CLIP: u32 = 2;
const OPACITY: u32 = 3;
const DARKEN: u32 = 4;
const MULTIPLY: u32 = 5;
const POP: u32 = 6;
const STROKE: u32 = 7;
const ROUND_CLIP: u32 = 8;
const SHADOW: u32 = 9;

fn decode(words: &[u32], values: &[f64]) -> Option<Vec<Op>> {
    let mut ops = Vec::new();
    let mut w = words.iter().copied();
    let mut v = values.iter().copied();
    let mut take = |n: usize| -> Option<Vec<f64>> {
        let taken: Vec<f64> = v.by_ref().take(n).collect();
        (taken.len() == n).then_some(taken)
    };
    while let Some(code) = w.next() {
        ops.push(match code {
            FILL => {
                let (argb, contours) = (w.next()?, w.next()?);
                Op::Fill { argb, contours, transform: take(6)?.try_into().ok()? }
            }
            IMAGE => {
                let image = u64::from(w.next()?) | u64::from(w.next()?) << 32;
                let source = take(4)?.try_into().ok()?;
                Op::Image { image, source, transform: take(6)?.try_into().ok()? }
            }
            CLIP => Op::Clip { rect: take(4)?.try_into().ok()?, radius: 0. },
            ROUND_CLIP => Op::Clip { rect: take(4)?.try_into().ok()?, radius: take(1)?[0] },
            SHADOW => Op::Shadow {
                argb: w.next()?, card: take(4)?.try_into().ok()?, radius: take(1)?[0], offset: take(2)?.try_into().ok()?,
                spread: take(1)?[0], blur: take(1)?[0],
            },
            OPACITY => Op::Opacity { alpha: take(1)?[0] as f32 },
            DARKEN => Op::Blend { mode: Blend::Darken },
            MULTIPLY => Op::Blend { mode: Blend::Multiply },
            POP => Op::Pop,
            STROKE => Op::Stroke { argb: w.next()?, paths: w.next()?, width: take(1)?[0] },
            _ => return None,
        });
    }
    take(1).is_none().then_some(ops)
}

pub(crate) fn compose(width: u16, height: u16, words: &[u32], values: &[f64], points: &[f32], counts: &[u32],
    prefer_gpu: bool) -> Option<Raster> {
    let ops = decode(words, values)?;
    compose::compose(&Composition { width, height, ops: &ops, points, counts }, prefer_gpu)
}

pub(crate) const MAX_SCREEN_PIXELS: usize = 1 << 20;

pub(crate) fn screen_runs(width: u16, height: u16, words: &[u32], values: &[f64], points: &[f32], counts: &[u32])
    -> Option<Vec<u32>> {
    if width == 0 || height == 0 || usize::from(width) * usize::from(height) > MAX_SCREEN_PIXELS
        || points.len() > 1 << 24 || counts.len() > 1 << 19 {
        return None;
    }
    let ops = decode(words, values)?;
    compose::with_cpu_pixels(&Composition { width, height, ops: &ops, points, counts },
        |pixels| encode_runs(usize::from(width), pixels))
}

fn encode_runs(width: usize, pixels: &[u8]) -> Vec<u32> {
    let mut runs = Vec::new();
    for (y, row) in pixels.chunks_exact(width * 4).enumerate() {
        let row = row.as_chunks::<4>().0;
        let mut x = 0;
        while x < row.len() {
            let pixel = row[x];
            let mut end = x + 1;
            while end < row.len() && row[end] == pixel {
                end += 1;
            }
            let [r, g, b, a] = pixel;
            if a != 0 {
                let straight = |c: u8| ((u32::from(c) * 255 + u32::from(a) / 2) / u32::from(a)).min(255);
                let color = (u32::from(a) << 24) | (straight(r) << 16) | (straight(g) << 8) | straight(b);
                runs.extend([x as u32, end as u32, y as u32, color]);
            }
            x = end;
        }
    }
    runs
}

#[cfg(test)]
mod tests {
    use super::*;

    fn owned_runs(width: u16, height: u16, words: &[u32], values: &[f64], points: &[f32], counts: &[u32])
        -> Option<Vec<u32>> {
        let raster = compose(width, height, words, values, points, counts, false)?;
        Some(encode_runs(usize::from(width), &raster.pixels))
    }

    #[test]
    fn screen_runs_match_owned_pixels_for_clipped_translucent_overlaps() {
        let words = [CLIP, FILL, 0x80ff0000, 1, STROKE, 0x800000ff, 1, POP];
        let values = [1., 1., 16., 10., 1., 0., 0., 1., 0., 0., 3.5];
        let points = [-2., 2.5, 12., 2.5, 12., 12., -2., 12., 4., -1., 14., 11.];
        let expected = owned_runs(17, 11, &words, &values, &points, &[4, 2]).unwrap();
        let runs = expected.as_chunks::<4>().0;
        assert!(runs.iter().any(|r| r[3] >> 24 > 128));
        assert!(runs.iter().any(|r| r[3] >> 24 < 128));
        assert!(runs.iter().all(|r| r[0] >= 1 && r[1] <= 16 && (1..10).contains(&r[2])));
        assert_eq!(screen_runs(17, 11, &words, &values, &points, &[4, 2]), Some(expected));
    }

    #[test]
    fn screen_runs_match_owned_rejections_and_enforce_tile_limits() {
        let rejects = |w, h, words: &[u32], values: &[f64], points: &[f32], counts: &[u32]| {
            assert_eq!(owned_runs(w, h, words, values, points, counts), None);
            assert_eq!(screen_runs(w, h, words, values, points, counts), None);
        };
        rejects(0, 1, &[], &[], &[], &[]);
        rejects(1, 0, &[], &[], &[], &[]);
        rejects(compose::MAX_SIDE + 1, 1, &[], &[], &[], &[]);
        rejects(8, 8, &[FILL, 0], &[], &[], &[]);
        rejects(8, 8, &[CLIP], &[0., 0., 4., 4.], &[], &[]);
        rejects(8, 8, &[STROKE, u32::MAX, 1], &[1.], &[0., 1.], &[2]);
        rejects(8, 8, &[STROKE, u32::MAX, 1], &[1.], &[0., f32::NAN], &[1]);
        assert_eq!(screen_runs(1025, 1024, &[], &[], &[], &[]), None);
        assert_eq!(screen_runs(1, 1, &[], &[], &[], &vec![0; (1 << 19) + 1]), None);
    }

    #[test]
    fn screen_runs_match_owned_pixels_at_tile_limit() {
        let words = [STROKE, 0x80765432, 1];
        let points = [-1., 0.5, 1025., 1023.5];
        let owned = || owned_runs(1024, 1024, &words, &[3.5], &points, &[2]).unwrap();
        let borrowed = || screen_runs(1024, 1024, &words, &[3.5], &points, &[2]).unwrap();
        assert_eq!(owned(), borrowed());

        if !cfg!(debug_assertions) && std::env::var_os("CANVELIS_BENCH_SCREEN_RUNS").is_some() {
            let measure = |render: &dyn Fn() -> Vec<u32>| {
                let start = std::time::Instant::now();
                std::hint::black_box(render());
                start.elapsed()
            };
            let mut copies = Vec::new();
            let mut borrows = Vec::new();
            for round in 0..30 {
                if round % 2 == 0 {
                    copies.push(measure(&owned));
                    borrows.push(measure(&borrowed));
                } else {
                    borrows.push(measure(&borrowed));
                    copies.push(measure(&owned));
                }
            }
            copies.sort_unstable();
            borrows.sort_unstable();
            eprintln!("1024x1024 screen runs p50 owned {:?}, borrowed {:?}", copies[14], borrows[14]);
        }
    }

    #[test]
    fn screen_runs_join_identical_pixels_and_keep_coverage() {
        let pixels = [[0, 0, 0, 0], [128, 0, 0, 128], [128, 0, 0, 128], [0, 63, 0, 255]];
        assert_eq!(encode_runs(4, pixels.as_flattened()), vec![
            1, 3, 0, 0x80ff0000, 3, 4, 0, 0xff003f00,
        ]);
    }

    #[test]
    fn dense_screen_tiles_preserve_every_nontransparent_run() {
        let pixels = [[0, 0, 0, 255], [255, 255, 255, 255]].repeat(512 * 129);
        let runs = encode_runs(1024, pixels.as_flattened());
        assert_eq!(runs.len(), pixels.len() * 4);
        assert_eq!(runs.last(), Some(&0xffffffff));
    }

    #[test]
    fn preview_strokes_cover_round_caps_and_single_points_without_closing_the_path() {
        let points = [4., 4., 12., 4., 12., 12., 4., 12.];
        let runs = screen_runs(16, 16, &[7, 0xff123456, 2], &[4.], &points, &[3, 1]).unwrap();
        let covers = |x, y| runs.as_chunks::<4>().0.iter().any(|r| r[0] <= x && x < r[1] && r[2] == y && r[3] == 0xff123456);
        assert!(covers(3, 4));
        assert!(covers(12, 8));
        assert!(covers(4, 12));
        assert!(!covers(8, 8));
        for width in [f64::NAN, 0., -1.] {
            assert!(screen_runs(16, 16, &[7, 0xff123456, 2], &[width], &points, &[3, 1]).is_none());
        }
    }

    #[test]
    fn zoomed_preview_clips_distant_endpoints_without_losing_visible_ink() {
        let points = [-1e12, 4., 1e12, 4., 1e12, 12., -1e12, 12.];
        let runs = screen_runs(16, 16, &[7, 0xff123456, 1], &[2.], &points, &[4]).unwrap();
        let rows: Vec<_> = runs.as_chunks::<4>().0.iter().map(|r| (r[0], r[1], r[2])).collect();
        assert_eq!(rows, [(0, 16, 3), (0, 16, 4), (0, 16, 11), (0, 16, 12)]);
    }

    #[test]
    fn every_op_decodes_and_leftovers_refuse() {
        let id = [1., 0., 0., 1., 0., 0.];
        let words = [FILL, 0xff00_0000, 1, IMAGE, 7, 1, CLIP, ROUND_CLIP, SHADOW, 0x3300_0000, OPACITY, DARKEN, MULTIPLY, POP];
        let values = [&id[..], &[0., 0., 2., 2.], &id, &[1., 2., 3., 4.], &[1., 2., 3., 4., 5.], &[1., 2., 3., 4., 5., 6., 7., 8., 9.], &[0.5]].concat();
        let ops = decode(&words, &values).unwrap();
        assert_eq!(ops, [
            Op::Fill { argb: 0xff00_0000, contours: 1, transform: id },
            Op::Image { image: 7 | 1 << 32, source: [0., 0., 2., 2.], transform: id },
            Op::Clip { rect: [1., 2., 3., 4.], radius: 0. },
            Op::Clip { rect: [1., 2., 3., 4.], radius: 5. },
            Op::Shadow { argb: 0x3300_0000, card: [1., 2., 3., 4.], radius: 5., offset: [6., 7.], spread: 8., blur: 9. },
            Op::Opacity { alpha: 0.5 },
            Op::Blend { mode: Blend::Darken },
            Op::Blend { mode: Blend::Multiply },
            Op::Pop,
        ]);
        assert!(decode(&words, &[&values[..], &[1.]].concat()).is_none(), "a value left over");
        assert!(decode(&words[..words.len() - 1], &values).is_some(), "a pop takes no values");
        assert!(decode(&[FILL, 0], &id).is_none(), "a missing word");
        assert!(decode(&[CLIP], &[1., 2., 3.]).is_none(), "a missing value");
        assert!(decode(&[99], &[]).is_none(), "an unknown op");
    }
}
