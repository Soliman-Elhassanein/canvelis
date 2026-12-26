use super::{ADS, SHORTS};
use std::ffi::c_void;

fn script(mask: u8) -> String {
    let mut lines = Vec::new();
    if mask & 1 != 0 {
        lines.extend(ADS.lines().filter(|line| {
            !line.starts_with('!')
                && !line.contains("#?#")
                && (line.contains("##") || line.contains("#@#") || line.contains("$generichide"))
        }));
    }
    if mask & 4 != 0 {
        lines.extend(SHORTS.lines().filter(|line| line.contains('#')));
    }
    let data = lines
        .join("\n")
        .replace('\\', "\\\\")
        .replace('\'', "\\'")
        .replace('\n', "\\n");
    include_str!("style.js").replace("RULE_DATA", &data)
}

#[no_mangle]
extern "C" fn web_blocking_script(
    mask: u8,
    receive: extern "C" fn(*const u8, usize, *mut c_void),
    data: *mut c_void,
) {
    let source = script(mask);
    receive(source.as_ptr(), source.len(), data);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn document_rules_are_independent() {
        for mask in 0..8 {
            let source = script(mask);
            assert_eq!(source.contains("ytm-reel-shelf-renderer"), mask & 4 != 0);
            assert_eq!(
                source.contains("accounts.google.com^$generichide"),
                mask & 1 != 0
            );
        }
    }
}
