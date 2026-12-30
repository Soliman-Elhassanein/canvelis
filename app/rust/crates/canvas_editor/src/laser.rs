use std::collections::HashMap;
use std::sync::Arc;

use canvas_model::coords::CanvasPos;
use canvas_model::document::{LaserSample, Space};
use canvas_model::paper::page_camera_for;

use crate::Session;

const FADE: u64 = 48_000 * 320 / 1000;
const RED_LIFETIME: u64 = 48_000;
const MAX_REPLAY_EVENTS: usize = FADE as usize + 2;

fn intersects_view(a: [f64; 2], b: [f64; 2], viewport: [f64; 2], radius: f64) -> bool {
    let (mut enter, mut exit) = (0.0_f64, 1.0_f64);
    for axis in 0..2 {
        let low = -radius;
        let high = viewport[axis] + radius;
        let delta = b[axis] - a[axis];
        if delta == 0. {
            if a[axis] < low || a[axis] > high { return false; }
        } else {
            let start = (low - a[axis]) / delta;
            let end = (high - a[axis]) / delta;
            enter = enter.max(start.min(end));
            exit = exit.min(start.max(end));
        }
    }
    enter <= exit
}

#[derive(Default)]
pub(crate) struct LaserTrack {
    pub(crate) samples: Arc<Vec<LaserSample>>,
    by_key: HashMap<u64, Vec<usize>>,
    off_page: Option<u64>,
}

impl LaserTrack {
    pub(crate) fn load(samples: Arc<Vec<LaserSample>>) -> Self {
        let mut by_key = HashMap::<u64, Vec<usize>>::new();
        let mut repaired: Option<Vec<LaserSample>> = None;
        for (index, sample) in samples.iter().enumerate() {
            let indices = by_key.entry(sample.key).or_default();
            if let Some(&previous) = indices.last() {
                let last = &repaired.as_ref().unwrap_or(&samples)[previous];
                if let Some(cancel) = Self::crossing(last, sample) {
                    let events = repaired.get_or_insert_with(|| samples[..index].to_vec());
                    indices.push(events.len());
                    events.push(cancel);
                }
            }
            if let Some(events) = &mut repaired {
                indices.push(events.len());
                events.push(sample.clone());
            } else {
                indices.push(index);
            }
        }
        let samples = repaired.map(Arc::new).unwrap_or(samples);
        for indices in by_key.values_mut() {
            indices.sort_by_key(|&i| samples[i].at);
        }
        Self { samples, by_key, off_page: None }
    }

    fn crossing(last: &LaserSample, next: &LaserSample) -> Option<LaserSample> {
        (matches!(last.phase, 0 | 1) && next.phase == 0 && last.page != next.page)
            .then(|| LaserSample { at: next.at, phase: 3, ..last.clone() })
    }

    fn append(&mut self, sample: LaserSample) {
        self.by_key.entry(sample.key).or_default().push(self.samples.len());
        Arc::make_mut(&mut self.samples).push(sample);
    }
}

impl Session {
    pub fn record_laser(&mut self, phase: u8, x: f64, y: f64) {
        let Some(clock) = self.recording.as_ref().filter(|r| r.running() && r.key != 0) else { return; };
        let key = clock.key;
        let at = clock.samples();
        let base = match phase {
            0..=3 => 0,
            8..=11 => 8,
            _ => return,
        };
        let phase = phase - base;
        let resume = self.laser.off_page.take() == Some(key) && phase == 1;
        let phase = if resume { 0 } else { phase };
        let last = self.laser.samples.last().filter(|s| {
            s.key == key && (s.phase == base || s.phase == base + 1 || (s.phase == 2 && base == 0 && phase == 3))
        });
        if phase != 0 && last.is_none() { return; }
        let positioned = phase < 2 && x.is_finite() && y.is_finite();
        let point = if positioned {
            let [w, h] = self.view.viewport;
            match &self.document.space {
                Space::Infinite { .. } => Some((0, self.view.camera.screen_to_canvas(x, y, w, h))),
                Space::Pages { pages, .. } if base == 8 => {
                    let page = if phase == 1 {
                        last.map(|s| s.page)
                    } else {
                        self.hit_page_at(x, y).map(|(_, id, _)| id)
                            .or_else(|| pages.get(self.view.active_page_idx).map(|p| p.id))
                    };
                    page.and_then(|id| self.page_camera_for_id(id).map(|cam| (id, cam.screen_to_canvas(x, y, w, h))))
                }
                Space::Pages { .. } => self.hit_page_at(x, y).map(|(_, page, rect)| {
                    (page, page_camera_for(&self.view.camera, rect).screen_to_canvas(x, y, w, h))
                }),
            }
        } else {
            None
        };
        if let Some((page, pos)) = point {
            let phase = if last.is_some_and(|s| s.page != page) { 0 } else { phase };
            let sample = LaserSample { key, at, phase: base + phase, page, pos };
            if let Some(cancel) = last.and_then(|s| LaserTrack::crossing(s, &sample)) {
                self.laser.append(cancel);
            }
            self.laser.append(sample);
        } else {
            if positioned {
                self.laser.off_page = Some(key);
            }
            if let Some(last) = last {
                let phase = if phase == 2 { 2 } else { 3 };
                self.laser.append(LaserSample { at, phase: base + phase, ..last.clone() });
            }
        }
    }

    pub(crate) fn finish_laser(&mut self, key: u64, samples: u64) -> bool {
        let Some(indices) = self.laser.by_key.get(&key) else { return false; };
        for &i in indices.iter().rev() {
            if self.laser.samples[i].at <= samples { break; }
            Arc::make_mut(&mut self.laser.samples)[i].at = samples;
        }
        !Arc::ptr_eq(&self.snapshot().laser, &self.laser.samples)
    }

    pub fn laser_replay(&self, key: u64, at: u64) -> Vec<(u8, u64, f64, f64)> {
        let mut events = Vec::new();
        let Some(indices) = self.laser.by_key.get(&key) else { return events; };
        let samples = &self.laser.samples;
        let mut end = indices.partition_point(|&i| samples[i].at <= at);
        while end > 0 {
            let last = &samples[indices[end - 1]];
            if (last.page == 0 && matches!(last.phase, 2 | 3)) || self.scene_by_id(last.page).is_some() {
                break;
            }
            while end > 0 && samples[indices[end - 1]].page == last.page {
                end -= 1;
            }
        }
        let latest = end;
        let [w, h] = self.view.viewport;
        while end > 0 {
            let last = &samples[indices[end - 1]];
            let age = at - last.at;
            if age >= RED_LIFETIME && (end != latest || !matches!(last.phase, 0 | 1 | 8 | 9)) { break; }
            let visible = match last.phase {
                0 | 1 | 8 | 9 => end == latest,
                2 => end == latest && age < FADE,
                10 => age < RED_LIFETIME,
                _ => false,
            };
            let red = last.phase >= 8;
            let base = if red { 8 } else { 0 };
            let mut neighbor = false;
            let mut camera = match &self.document.space {
                _ if !visible => None,
                Space::Infinite { .. } => self.page_camera_for_id(last.page),
                Space::Pages { .. } => self.page_rect_by_id(last.page).and_then(|(index, rect)| {
                    let view = page_camera_for(&self.view.camera, rect);
                    neighbor = index != self.view.active_page_idx;
                    if neighbor {
                        let origin = CanvasPos::default();
                        let [left, top] = view.screen_to_canvas(0., 0., w, h).relative_to(&origin, 0, 1.);
                        let [right, bottom] = view.screen_to_canvas(w, h, w, h).relative_to(&origin, 0, 1.);
                        if right <= 0. || bottom <= 0. || left >= rect[2] - rect[0] || top >= rect[3] - rect[1] {
                            return None;
                        }
                    }
                    Some(view)
                }),
            };
            let before = events.len();
            loop {
                end -= 1;
                let sample = &samples[indices[end]];
                if let Some(view) = &camera {
                    let [x, y] = view.canvas_to_screen(&sample.pos, w, h);
                    if !x.is_finite() || !y.is_finite() {
                        events.truncate(before);
                        camera = None;
                    } else {
                        let trim = !red && (at - sample.at >= FADE || events.len() - before + 1 == MAX_REPLAY_EVENTS);
                        events.push((if trim { 0 } else { sample.phase }, sample.at, x, y));
                        if trim { camera = None; }
                    }
                }
                if !red && at - sample.at >= RED_LIFETIME { end = 0; break; }
                if sample.phase == base || end == 0 { break; }
                let prev = &samples[indices[end - 1]];
                if prev.page != last.page || (prev.phase != base && prev.phase != base + 1) { break; }
            }
            if neighbor {
                let stroke = &events[before..];
                let radius = if red { 3. } else { 11. };
                if !stroke.iter().enumerate().any(|(i, a)| {
                    let b = stroke.get(i + 1).unwrap_or(a);
                    intersects_view([a.2, a.3], [b.2, b.3], [w, h], radius)
                }) {
                    events.truncate(before);
                }
            }
        }
        events.reverse();
        events
    }
}
