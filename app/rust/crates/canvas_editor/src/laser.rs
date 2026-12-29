use std::collections::HashMap;
use std::sync::Arc;

use canvas_model::document::{LaserSample, Space};
use canvas_model::paper::page_camera_for;

use crate::Session;

const FADE: u64 = 48_000 * 320 / 1000;
const MAX_REPLAY_EVENTS: usize = FADE as usize + 2;

#[derive(Default)]
pub(crate) struct LaserTrack {
    pub(crate) samples: Arc<Vec<LaserSample>>,
    by_key: HashMap<u64, Vec<usize>>,
    off_page: Option<u64>,
}

impl LaserTrack {
    pub(crate) fn load(samples: Arc<Vec<LaserSample>>) -> Self {
        let mut by_key = HashMap::<u64, Vec<usize>>::new();
        for (index, sample) in samples.iter().enumerate() {
            by_key.entry(sample.key).or_default().push(index);
        }
        for indices in by_key.values_mut() {
            indices.sort_by_key(|&i| samples[i].at);
        }
        Self { samples, by_key, off_page: None }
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
        if phase > 3 { return; }
        let resume = self.laser.off_page.take() == Some(key) && phase == 1;
        let phase = if resume { 0 } else { phase };
        let last = self.laser.samples.last().filter(|s| {
            s.key == key && (s.phase < 2 || (s.phase == 2 && phase == 3))
        });
        if phase != 0 && last.is_none() { return; }
        let positioned = phase < 2 && x.is_finite() && y.is_finite();
        let point = if positioned {
            let [w, h] = self.view.viewport;
            match self.document.space {
                Space::Infinite { .. } => Some((0, self.view.camera.screen_to_canvas(x, y, w, h))),
                Space::Pages { .. } => self.hit_page_at(x, y).map(|(_, page, rect)| {
                    (page, page_camera_for(&self.view.camera, rect).screen_to_canvas(x, y, w, h))
                }),
            }
        } else {
            None
        };
        if let Some((page, pos)) = point {
            let phase = if last.is_some_and(|s| s.page != page) { 0 } else { phase };
            self.laser.append(LaserSample { key, at, phase, page, pos });
        } else {
            if positioned {
                self.laser.off_page = Some(key);
            }
            if let Some(last) = last {
                let phase = if phase == 2 { 2 } else { 3 };
                self.laser.append(LaserSample { at, phase, ..last.clone() });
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
        let end = indices.partition_point(|&i| samples[i].at <= at);
        let Some(&head) = indices[..end].last() else { return events; };
        let last = &samples[head];
        if last.phase == 3 || (last.phase == 2 && at - last.at >= FADE) { return events; }
        if let Space::Pages { pages, .. } = &self.document.space {
            if pages.get(self.view.active_page_idx).map(|p| p.id) != Some(last.page) { return events; }
        }
        let Some(camera) = self.page_camera_for_id(last.page) else { return events; };
        let [w, h] = self.view.viewport;
        for &i in indices[..end].iter().rev() {
            let sample = &samples[i];
            if sample.page != last.page || (i != head && sample.phase >= 2) { break; }
            let [x, y] = camera.canvas_to_screen(&sample.pos, w, h);
            if !x.is_finite() || !y.is_finite() { return Vec::new(); }
            let start = sample.phase == 0 || at - sample.at >= FADE || events.len() + 1 == MAX_REPLAY_EVENTS;
            events.push((if start { 0 } else { sample.phase }, sample.at, x, y));
            if start { break; }
        }
        events.reverse();
        events
    }
}
