use canvas_vello::compose::{self, Blend, Composition, Op};
use canvas_vello::Raster;

const FILL: u32 = 0;
const IMAGE: u32 = 1;
const CLIP: u32 = 2;
const OPACITY: u32 = 3;
const DARKEN: u32 = 4;
const MULTIPLY: u32 = 5;
const POP: u32 = 6;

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
            CLIP => Op::Clip { rect: take(4)?.try_into().ok()? },
            OPACITY => Op::Opacity { alpha: take(1)?[0] as f32 },
            DARKEN => Op::Blend { mode: Blend::Darken },
            MULTIPLY => Op::Blend { mode: Blend::Multiply },
            POP => Op::Pop,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_op_decodes_and_leftovers_refuse() {
        let id = [1., 0., 0., 1., 0., 0.];
        let words = [FILL, 0xff00_0000, 1, IMAGE, 7, 1, CLIP, OPACITY, DARKEN, MULTIPLY, POP];
        let values = [&id[..], &[0., 0., 2., 2.], &id, &[1., 2., 3., 4.], &[0.5]].concat();
        let ops = decode(&words, &values).unwrap();
        assert_eq!(ops, [
            Op::Fill { argb: 0xff00_0000, contours: 1, transform: id },
            Op::Image { image: 7 | 1 << 32, source: [0., 0., 2., 2.], transform: id },
            Op::Clip { rect: [1., 2., 3., 4.] },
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
