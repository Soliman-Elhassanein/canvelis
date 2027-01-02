const MAX_ID: usize = 64;
const MAX_LABEL: usize = 256;

fn parts(text: &str, between: &[char]) -> Option<usize> {
    let plain = |part: &str| !part.is_empty() && part.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit());
    (text.len() <= MAX_ID && text.split(between).all(plain)).then(|| text.split(between).count())
}

pub fn is_package_id(text: &str) -> bool {
    parts(text, &['.', '-']).is_some_and(|count| count > 1)
}

pub fn is_id(text: &str) -> bool {
    parts(text, &['.', '-', '_']).is_some()
}

pub fn is_plain(c: char) -> bool {
    !c.is_control() && !matches!(c, '\u{200e}' | '\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

pub fn is_label(text: &str) -> bool {
    !text.trim().is_empty() && text.chars().count() <= MAX_LABEL && text.chars().all(is_plain)
}

pub fn is_entry(text: &str) -> bool {
    text.len() <= MAX_ID
        && text.strip_suffix(".lua").is_some_and(|name| {
            let reserved = matches!(name.to_ascii_lowercase().as_bytes(),
                b"con" | b"prn" | b"aux" | b"nul" | [b'c', b'o', b'm', b'0'..=b'9'] | [b'l', b'p', b't', b'0'..=b'9']);
            !reserved && !name.is_empty() && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
}

pub fn is_version(text: &str) -> bool {
    (1..=32).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_follow_one_narrow_form() {
        assert!(is_package_id("canvelis.study-tools") && is_package_id("a-1"));
        for bad in ["", "study", "a..b", ".a.b", "a.b.", "A.b", "a/b.c", "a.b\n", &format!("a.{}", "b".repeat(63))] {
            assert!(!is_package_id(bad), "{bad:?}");
        }
        assert!(is_id("journey") && is_id("new_map") && !is_id("a/b") && !is_id(""));
        assert!(is_entry("main.lua") && is_entry("a_b-1.lua"));
        for bad in ["CON.lua", "lpt1.lua", "aux.lua", ".lua", "main", "../main.lua", "a/b.lua", "a\\b.lua", "c:main.lua", "main.lua.so", "a.b.lua"] {
            assert!(!is_entry(bad), "{bad:?}");
        }
        assert!(is_label("Create Journey map") && is_label(&"é".repeat(256)));
        for bad in ["", "  ", "a\nb", "a\u{202e}b", &"x".repeat(257)] {
            assert!(!is_label(bad), "{bad:?}");
        }
        assert!(is_version("1.0.0-beta+2") && !is_version("1 0") && !is_version(""));
    }
}
