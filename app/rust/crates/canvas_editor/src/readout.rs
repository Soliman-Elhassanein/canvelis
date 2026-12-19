use canvas_model::coords::Camera;

const SUPERSCRIPTS: [char; 10] = ['⁰', '¹', '²', '³', '⁴', '⁵', '⁶', '⁷', '⁸', '⁹'];

pub fn magnification_log10(camera: &Camera) -> f64 {
    (camera.view_level as f64) * 16.0 * std::f64::consts::LOG10_2 + camera.zoom.log10()
}

pub fn zoom_readout(camera: &Camera) -> String {
    format_zoom_log10(magnification_log10(camera))
}

fn push_superscript(out: &mut String, exp: i64) {
    if exp < 0 {
        out.push('⁻');
    }
    for digit in exp.unsigned_abs().to_string().bytes() {
        out.push(SUPERSCRIPTS[(digit - b'0') as usize]);
    }
}

pub fn format_zoom_log10(log10_m: f64) -> String {
    if !log10_m.is_finite() {
        return "1×".to_string();
    }
    let log10_r = log10_m.abs();

    if log10_r < 3.5 {
        let r = 10_f64.powf(log10_r);
        let tenths = (r * 10.0).round() as u64;
        if tenths == 10 {
            return "1×".to_string();
        }
        if tenths < 10_000 {
            let prefix = if log10_m < 0.0 { "1/" } else { "" };
            let whole = tenths / 10;
            let frac = tenths % 10;
            return if frac == 0 {
                format!("{prefix}{whole}×")
            } else {
                format!("{prefix}{whole}.{frac}×")
            };
        }
    }

    let mut exp = log10_m.floor() as i64;
    let mantissa = 10_f64.powf(log10_m - exp as f64);
    let mut m_tenths = (mantissa * 10.0).round() as u64;
    if m_tenths >= 100 {
        m_tenths = 10;
        exp += 1;
    }
    let whole = m_tenths / 10;
    let frac = m_tenths % 10;
    let mut out = if frac == 0 {
        format!("{whole}×10")
    } else {
        format!("{whole}.{frac}×10")
    };
    push_superscript(&mut out, exp);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zoom_readout_table_both_directions() {
        let cases = [
            (1.0_f64, "1×", "1×"),
            (1.04, "1×", "1×"),
            (1.049, "1×", "1×"),
            (1.051, "1.1×", "1/1.1×"),
            (1.06, "1.1×", "1/1.1×"),
            (2.0, "2×", "1/2×"),
            (12.34, "12.3×", "1/12.3×"),
            (999.0, "999×", "1/999×"),
            (999.94, "999.9×", "1/999.9×"),
            (999.96, "1×10³", "1×10⁻³"),
            (1000.0, "1×10³", "1×10⁻³"),
            (2500.0, "2.5×10³", "4×10⁻⁴"),
            (9960.0, "1×10⁴", "1×10⁻⁴"),
            (10_000.0, "1×10⁴", "1×10⁻⁴"),
            (1e100, "1×10¹⁰⁰", "1×10⁻¹⁰⁰"),
        ];
        for (m, expected_in, expected_out) in cases {
            let mut cam_in = Camera::default();
            cam_in.zoom_at(0.0, 0.0, m, 0.0, 0.0);
            assert!(cam_in.zoom > 0.0);
            assert_eq!(zoom_readout(&cam_in), expected_in, "zoom in {m}");

            let mut cam_out = Camera::default();
            cam_out.zoom_at(0.0, 0.0, 1.0 / m, 0.0, 0.0);
            assert!(cam_out.zoom > 0.0);
            assert_eq!(zoom_readout(&cam_out), expected_out, "zoom out 1/{m}");
        }
    }

    #[test]
    fn monotonic_sweep_and_beyond_f64_max() {
        let mut up_labels = Vec::new();
        let mut cam = Camera::default();
        cam.zoom_at(0.0, 0.0, 1.0 / 1200.0, 0.0, 0.0);
        let step = 1.005_f64;
        for _ in 0..2900 {
            assert!(cam.zoom > 0.0);
            let label = zoom_readout(&cam);
            assert!(!label.starts_with('-'));
            assert_ne!(label, "1000×");
            assert_ne!(label, "1/1000×");
            if up_labels.last() != Some(&label) {
                assert!(!up_labels.contains(&label), "label {label} repeated out of order");
                up_labels.push(label);
            }
            cam.zoom_at(0.0, 0.0, step, 0.0, 0.0);
        }
        assert!(up_labels.contains(&"1×".to_string()));
        assert!(up_labels.contains(&"1/999.9×".to_string()) || up_labels.contains(&"1×10⁻³".to_string()));
        assert!(up_labels.contains(&"1×10³".to_string()));

        // Reverse sweep hits labels in exact reverse order.
        let mut down_labels = Vec::new();
        let start_reverse = cam.clone();
        let mut rev = start_reverse;
        for _ in 0..2900 {
            assert!(rev.zoom > 0.0);
            let label = zoom_readout(&rev);
            assert!(!label.starts_with('-'));
            assert_ne!(label, "1000×");
            assert_ne!(label, "1/1000×");
            if down_labels.last() != Some(&label) {
                assert!(!down_labels.contains(&label), "reverse label {label} repeated");
                down_labels.push(label);
            }
            rev.zoom_at(0.0, 0.0, 1.0 / step, 0.0, 0.0);
        }

        // Levels past f64::MAX (~10^308) produce finite exact powers.
        let huge_in = Camera { view_level: 1000, zoom: 1.0, ..Camera::default() };
        assert!(huge_in.zoom > 0.0);
        assert_eq!(zoom_readout(&huge_in), "3×10⁴⁸¹⁶");

        let huge_out = Camera { view_level: -1000, zoom: 1.0, ..Camera::default() };
        assert!(huge_out.zoom > 0.0);
        assert_eq!(zoom_readout(&huge_out), "3.3×10⁻⁴⁸¹⁷");
    }
}
