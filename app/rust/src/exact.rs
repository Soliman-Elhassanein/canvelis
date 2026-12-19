use num_bigint::BigInt;
use num_traits::FromPrimitive;
use crate::coords::{cell_scale, scaled_integer, Camera, CanvasPos};
use std::collections::HashMap;
use crate::scene::VisibleTile;
use crate::stroke::Mesh;

const FRACTION_BITS: i64 = 160;
const MARGIN_PX: f64 = 2.0;

type Pos = [BigInt; 2];

fn exact_f32(value: f32, shift: i64) -> BigInt {
    let bits = value.to_bits();
    let exponent_bits = i64::from((bits >> 23) & 0xff);
    let fraction = i64::from(bits & 0x7f_ffff);
    let (mantissa, exponent) = if exponent_bits == 0 { (fraction, -149) } else { (fraction | 0x80_0000, exponent_bits - 150) };
    let mantissa = BigInt::from(if bits >> 31 == 1 { -mantissa } else { mantissa });
    mantissa << usize::try_from(exponent + shift).expect("shift covers every f32 exponent")
}

pub struct ExactView {
    near: [[f64; 2]; 2],
    base: Pos,
    local_shift: i64,
    half: Pos,
    px_exponent: f64,
    zoom: f64,
    center: [f64; 2],
}

impl ExactView {
    pub fn new(camera: &Camera, origin: &CanvasPos, width: f64, height: f64) -> Self {
        let level = origin.level.max(camera.pos.level).max(camera.view_level);
        let mut cam = camera.pos.clone();
        cam.refine(level);
        let mut tile = origin.clone();
        tile.refine(level);
        let fraction = usize::try_from(FRACTION_BITS).unwrap();
        let base = std::array::from_fn(|axis| {
            ((&tile.cell[axis] - &cam.cell[axis]) << fraction)
                + exact_f32(tile.offset[axis], FRACTION_BITS)
                - exact_f32(cam.offset[axis], FRACTION_BITS)
        });
        let view_shift = usize::try_from(16 * (level - camera.view_level)).unwrap();
        let half = [width, height].map(|size| {
            let units = ((size / 2.0 + MARGIN_PX) / camera.zoom * 2f64.powi(20)).ceil();
            BigInt::from_f64(units).unwrap() << (fraction - 20 + view_shift)
        });
        let scale = cell_scale(origin.level, camera.view_level, camera.zoom);
        let camera_local = camera.pos.relative_to(origin, origin.level, 1.0);
        let near = std::array::from_fn(|axis| {
            let reach = ([width, height][axis] / 2.0 + MARGIN_PX) / scale + 1e-9 * (1.0 + camera_local[axis].abs());
            [camera_local[axis] - reach, camera_local[axis] + reach]
        });
        Self {
            near, base, local_shift: 16 * (level - origin.level) + FRACTION_BITS, half,
            px_exponent: -((FRACTION_BITS + 16 * (level - camera.view_level)) as f64),
            zoom: camera.zoom, center: [width / 2.0, height / 2.0],
        }
    }

    pub(crate) fn screen_origin(&self) -> [f64; 2] {
        std::array::from_fn(|axis| {
            scaled_integer(&self.base[axis], self.px_exponent) * self.zoom + self.center[axis]
        })
    }

    fn point(&self, x: f32, y: f32) -> Pos {
        [&self.base[0] + exact_f32(x, self.local_shift), &self.base[1] + exact_f32(y, self.local_shift)]
    }

    pub fn overlaps(&self, bounds: [f32; 4]) -> bool {
        if (0..2).any(|axis| (bounds[axis + 2] as f64) < self.near[axis][0] || (bounds[axis] as f64) > self.near[axis][1]) {
            return false;
        }
        let low = self.point(bounds[0].next_down(), bounds[1].next_down());
        let high = self.point(bounds[2].next_up(), bounds[3].next_up());
        self.half.iter().zip(low.iter().zip(&high)).all(|(half, (low, high))| *high >= -half && low <= half)
    }

    pub fn append_clipped(&self, mesh: &Mesh, target: &mut Mesh) {
        let points: Vec<Pos> = mesh.vertices.as_chunks::<2>().0.iter().map(|v| self.point(v[0], v[1])).collect();
        for triangle in mesh.indices.as_chunks::<3>().0 {
            let mut polygon: Vec<Pos> = triangle.iter().map(|&i| points[i as usize].clone()).collect();
            for (axis, half) in self.half.iter().enumerate() {
                polygon = clip(&polygon, axis, half, true);
                polygon = clip(&polygon, axis, &-half, false);
            }
            if polygon.len() < 3 { continue; }
            let start = u32::try_from(target.vertices.len() / 2).expect("mesh too large");
            for pos in &polygon {
                for (value, center) in pos.iter().zip(self.center) {
                    target.vertices.push((scaled_integer(value, self.px_exponent) * self.zoom + center) as f32);
                }
            }
            for i in 1..polygon.len() as u32 - 1 {
                target.indices.extend_from_slice(&[start, start + i, start + i + 1]);
            }
        }
        let mut point_idx = 0usize;
        for &count in &mesh.outline_counts {
            let end = point_idx + count as usize * 2;
            let mut polygon: Vec<Pos> = mesh.outline_points[point_idx..end]
                .as_chunks::<2>()
                .0
                .iter()
                .map(|v| self.point(v[0], v[1]))
                .collect();
            point_idx = end;
            for (axis, half) in self.half.iter().enumerate() {
                polygon = clip(&polygon, axis, half, true);
                polygon = clip(&polygon, axis, &-half, false);
            }
            if polygon.len() < 3 { continue; }
            target.outline_counts.push(u32::try_from(polygon.len()).expect("contour too large"));
            for pos in &polygon {
                for (value, center) in pos.iter().zip(self.center) {
                    target.outline_points.push((scaled_integer(value, self.px_exponent) * self.zoom + center) as f32);
                }
            }
        }
    }
}

pub(crate) fn drawn(tiles: &[VisibleTile], cache: &mut HashMap<u64, Mesh>) -> Vec<[[f64; 2]; 3]> {
    for tile in tiles {
        if let Some(mesh) = &tile.changed_mesh { cache.insert(tile.id, mesh.clone()); }
    }
    tiles.iter().flat_map(|tile| {
        let mesh = &cache[&tile.id];
        let t = tile.transform;
        let screen = |i: u32| {
            let i = i as usize * 2;
            [(mesh.vertices[i] * t.scale + t.translate_x) as f64, (mesh.vertices[i + 1] * t.scale + t.translate_y) as f64]
        };
        mesh.indices.as_chunks::<3>().0.iter().map(move |tri| [screen(tri[0]), screen(tri[1]), screen(tri[2])]).collect::<Vec<_>>()
    }).collect()
}

pub(crate) fn covered(triangles: &[[[f64; 2]; 3]], p: [f64; 2]) -> bool {
    triangles.iter().any(|[a, b, c]| {
        let side = |u: [f64; 2], v: [f64; 2]| (v[0] - u[0]) * (p[1] - u[1]) - (v[1] - u[1]) * (p[0] - u[0]);
        let (d1, d2, d3) = (side(*a, *b), side(*b, *c), side(*c, *a));
        !((d1 < 0.0 || d2 < 0.0 || d3 < 0.0) && (d1 > 0.0 || d2 > 0.0 || d3 > 0.0))
    })
}

fn clip(polygon: &[Pos], axis: usize, limit: &BigInt, below: bool) -> Vec<Pos> {
    let inside = |p: &Pos| if below { p[axis] <= *limit } else { p[axis] >= *limit };
    let other = 1 - axis;
    let mut result = Vec::with_capacity(polygon.len() + 1);
    for (i, current) in polygon.iter().enumerate() {
        let previous = &polygon[(i + polygon.len() - 1) % polygon.len()];
        if inside(current) != inside(previous) {
            let mut crossing = [BigInt::default(), BigInt::default()];
            crossing[axis] = limit.clone();
            crossing[other] = &previous[other] + (&current[other] - &previous[other]) * (limit - &previous[axis])
                / (&current[axis] - &previous[axis]);
            result.push(crossing);
        }
        if inside(current) { result.push(current.clone()); }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f32_values_convert_exactly() {
        assert_eq!(exact_f32(1.5, 160), BigInt::from(3) << 159usize);
        assert_eq!(exact_f32(-0.25, 160), BigInt::from(-1) << 158usize);
        assert_eq!(exact_f32(f32::from_bits(1), 149), BigInt::from(1));
        assert_eq!(exact_f32(0.0, 160), BigInt::from(0));
    }
}
