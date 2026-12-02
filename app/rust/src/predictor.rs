const MEASUREMENT_NOISE_PX: f64 = 0.5;
const JERK_NOISE: f64 = 2e-7;
const RESET_AFTER_MS: f64 = 100.0;
const MIN_SAMPLES: u32 = 3;

#[derive(Clone, Copy, Debug)]
struct Axis {
    state: [f64; 3],
    cov: [[f64; 3]; 3],
}

impl Axis {
    fn new(position: f64) -> Self {
        let r = MEASUREMENT_NOISE_PX * MEASUREMENT_NOISE_PX;
        Self { state: [position, 0.0, 0.0], cov: [[r, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 0.01]] }
    }

    fn advance(&mut self, dt: f64) {
        let f = [[1.0, dt, dt * dt / 2.0], [0.0, 1.0, dt], [0.0, 0.0, 1.0]];
        let s = self.state;
        self.state = std::array::from_fn(|i| (0..3).map(|k| f[i][k] * s[k]).sum());
        let fp: [[f64; 3]; 3] = std::array::from_fn(|i| std::array::from_fn(|j| (0..3).map(|k| f[i][k] * self.cov[k][j]).sum()));
        let (t2, t3, t4, t5) = (dt * dt, dt.powi(3), dt.powi(4), dt.powi(5));
        let q = [[t5 / 20.0, t4 / 8.0, t3 / 6.0], [t4 / 8.0, t3 / 3.0, t2 / 2.0], [t3 / 6.0, t2 / 2.0, dt]];
        self.cov = std::array::from_fn(|i| std::array::from_fn(|j| (0..3).map(|k| fp[i][k] * f[j][k]).sum::<f64>() + JERK_NOISE * q[i][j]));
    }

    fn correct(&mut self, measured: f64) {
        let innovation = measured - self.state[0];
        let s = self.cov[0][0] + MEASUREMENT_NOISE_PX * MEASUREMENT_NOISE_PX;
        let gain: [f64; 3] = std::array::from_fn(|i| self.cov[i][0] / s);
        for i in 0..3 { self.state[i] += gain[i] * innovation; }
        let row = self.cov[0];
        for (i, k) in gain.iter().enumerate() {
            for (j, r) in row.iter().enumerate() { self.cov[i][j] -= k * r; }
        }
    }

    fn ahead(&self, ms: f64) -> f64 {
        self.state[0] + self.state[1] * ms + self.state[2] * ms * ms / 2.0
    }
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Predictor {
    axes: Option<[Axis; 2]>,
    last_us: u64,
    samples: u32,
}

impl Predictor {
    pub fn update(&mut self, px: [f64; 2], t_us: u64) {
        let dt = t_us.saturating_sub(self.last_us) as f64 / 1000.0;
        match &mut self.axes {
            Some(axes) if dt <= RESET_AFTER_MS => {
                for (axis, value) in axes.iter_mut().zip(px) {
                    if dt > 0.0 { axis.advance(dt); }
                    axis.correct(value);
                }
                self.samples += 1;
            }
            _ => {
                self.axes = Some(px.map(Axis::new));
                self.samples = 1;
            }
        }
        self.last_us = self.last_us.max(t_us);
    }

    pub fn predict(&self, ahead_us: u64) -> Option<[f64; 2]> {
        if self.samples < MIN_SAMPLES { return None; }
        let ms = ahead_us as f64 / 1000.0;
        self.axes.map(|axes| axes.map(|axis| axis.ahead(ms)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn noise(i: u32) -> f64 {
        let mut x = i.wrapping_mul(2_654_435_761) ^ 0x9e37_79b9;
        x ^= x >> 15;
        (x % 1000) as f64 / 1000.0 - 0.5
    }

    fn run(path: impl Fn(f64) -> [f64; 2], noisy: bool, ahead_ms: f64) -> (f64, f64) {
        let mut kalman = Predictor::default();
        let (mut k_worst, mut l_worst) = (0.0f64, 0.0f64);
        let step = 4.0;
        for i in 0..120u32 {
            let t = i as f64 * step;
            let jitter = if noisy { [noise(2 * i), noise(2 * i + 1)] } else { [0.0; 2] };
            let p = path(t);
            kalman.update([p[0] + jitter[0], p[1] + jitter[1]], (t * 1000.0) as u64);
            if i < 30 { continue; }
            let truth = path(t + ahead_ms);
            let k = kalman.predict((ahead_ms * 1000.0) as u64).unwrap();
            let prev = path(t - step);
            let prev_jitter = if noisy { [noise(2 * i - 2), noise(2 * i - 1)] } else { [0.0; 2] };
            let a = [prev[0] + prev_jitter[0], prev[1] + prev_jitter[1]];
            let b = [p[0] + jitter[0], p[1] + jitter[1]];
            let l = [b[0] + (b[0] - a[0]) * ahead_ms / step, b[1] + (b[1] - a[1]) * ahead_ms / step];
            k_worst = k_worst.max((k[0] - truth[0]).hypot(k[1] - truth[1]));
            l_worst = l_worst.max((l[0] - truth[0]).hypot(l[1] - truth[1]));
        }
        (k_worst, l_worst)
    }

    #[test]
    fn straight_line_is_followed_within_half_a_pixel() {
        let (kalman, _) = run(|t| [100.0 + 0.8 * t, 50.0 + 0.3 * t], false, 16.7);
        assert!(kalman < 0.5, "{kalman} px");
    }

    #[test]
    fn noisy_samples_predict_better_than_two_point_extrapolation() {
        let (kalman, linear) = run(|t| [100.0 + 0.8 * t, 50.0 + 0.3 * t], true, 16.7);
        assert!(kalman < linear / 2.0, "kalman {kalman} px, linear {linear} px");
    }

    #[test]
    fn steady_curve_stays_close() {
        let circle = |t: f64| [300.0 + 80.0 * (t / 150.0).cos(), 300.0 + 80.0 * (t / 150.0).sin()];
        let (kalman, linear) = run(circle, false, 16.7);
        assert!(kalman < 1.0 && kalman < linear, "kalman {kalman} px, linear {linear} px");
    }

    #[test]
    fn sudden_stop_settles_on_the_pen() {
        let mut kalman = Predictor::default();
        for i in 0..40u64 { kalman.update([i as f64 * 4.0, 0.0], i * 4000); }
        for i in 40..70u64 { kalman.update([156.0, 0.0], i * 4000); }
        let p = kalman.predict(16_700).unwrap();
        assert!((p[0] - 156.0).abs() < 1.0, "{p:?}");
    }

    #[test]
    fn first_samples_and_long_pauses_give_no_guess() {
        let mut kalman = Predictor::default();
        kalman.update([0.0, 0.0], 0);
        kalman.update([1.0, 0.0], 4000);
        assert!(kalman.predict(16_700).is_none());
        kalman.update([2.0, 0.0], 8000);
        assert!(kalman.predict(16_700).is_some());
        kalman.update([50.0, 0.0], 500_000);
        assert!(kalman.predict(16_700).is_none());
    }
}
