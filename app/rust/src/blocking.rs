#[cfg(any(test, target_vendor = "apple"))]
mod apple;
#[cfg(any(test, target_os = "windows", target_vendor = "apple"))]
mod script;

use adblock::{request::Request, Engine, FilterSet};
use std::ffi::{c_char, CStr};
use std::sync::OnceLock;

const ADS: &str = include_str!("../lists/easylist.txt");
const TRACKERS: &str = include_str!("../lists/easyprivacy.txt");
const SHORTS: &str = include_str!("../lists/yt-shorts.txt");

struct Rules {
    engine: Engine,
    generic: Vec<&'static str>,
}

fn rules(ads: bool) -> &'static Rules {
    static ADS_RULES: OnceLock<Rules> = OnceLock::new();
    static TRACKER_RULES: OnceLock<Rules> = OnceLock::new();
    let (cache, list) = if ads {
        (&ADS_RULES, ADS)
    } else {
        (&TRACKER_RULES, TRACKERS)
    };
    cache.get_or_init(|| {
        let mut filters = FilterSet::new(false);
        filters.add_filter_list(list.to_owned(), Default::default());
        Rules {
            engine: Engine::new_with_filter_set(filters),
            generic: list
                .lines()
                .filter_map(|line| line.strip_prefix("##"))
                .collect(),
        }
    })
}

#[no_mangle]
extern "C" fn web_blocking_load(mask: u8) {
    if mask & 1 != 0 {
        rules(true);
    }
    if mask & 2 != 0 {
        rules(false);
    }
}

fn blocked(mask: u8, url: &str, source: &str, top: &str, kind: &str, method: &str) -> bool {
    let Ok(request) = Request::new(url, source, kind, method) else {
        return false;
    };
    let ads = (mask & 1 != 0).then(|| rules(true).engine.check_network_request(&request));
    let trackers = (mask & 2 != 0
        && Request::new(url, top, kind, method).is_ok_and(|r| r.is_third_party))
    .then(|| rules(false).engine.check_network_request(&request));
    let results = [ads, trackers];
    let matches = results.iter().flatten();
    matches.clone().any(|r| r.important)
        || (!matches.clone().any(|r| r.exception.is_some())
            && matches.clone().any(|r| r.should_block()))
}

#[no_mangle]
unsafe extern "C" fn web_blocking_check(
    mask: u8,
    url: *const c_char,
    source: *const c_char,
    top: *const c_char,
    kind: *const c_char,
    method: *const c_char,
) -> bool {
    let [url, source, top, kind, method] =
        [url, source, top, kind, method].map(|s| CStr::from_ptr(s).to_str().unwrap_or_default());
    blocked(mask, url, source, top, kind, method)
}

fn shorts_selector<'a>(host: &str, line: &'a str) -> Option<&'a str> {
    let (domain, selector) = line.split_once("##").or_else(|| line.split_once("#?#"))?;
    (host == domain || host.ends_with(&format!(".{domain}"))).then_some(selector)
}

fn selectors(mask: u8, url: &str) -> String {
    let mut css = String::new();
    let mut add = |selector: &str| {
        css.push_str(selector);
        css.push_str("{display:none!important}\n");
    };
    if mask & 1 != 0 {
        let rules = rules(true);
        let resources = rules.engine.url_cosmetic_resources(url);
        for selector in resources.hide_selectors {
            add(&selector);
        }
        if !resources.generichide {
            for &selector in &rules.generic {
                if !resources.exceptions.contains(selector) {
                    add(selector);
                }
            }
        }
    }
    if mask & 4 != 0 {
        if let Ok(request) = Request::new(url, "", "document", "GET") {
            for line in SHORTS.lines() {
                if let Some(selector) = shorts_selector(&request.hostname, line) {
                    add(selector);
                }
            }
        }
    }
    css
}

#[no_mangle]
unsafe extern "C" fn web_blocking_css(
    mask: u8,
    url: *const c_char,
    receive: extern "C" fn(*const u8, usize, *mut std::ffi::c_void),
    data: *mut std::ffi::c_void,
) {
    let css = selectors(mask, CStr::from_ptr(url).to_str().unwrap_or_default());
    receive(css.as_ptr(), css.len(), data);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_shorts_rule_applies_to_its_host() {
        for line in SHORTS
            .lines()
            .filter(|line| !line.is_empty() && !line.starts_with('!'))
        {
            let (host, rule) = line.split_once('#').unwrap();
            let selector = rule.trim_start_matches('?').strip_prefix('#').unwrap();
            assert!(!selector.is_empty());
            assert_eq!(shorts_selector(host, line), Some(selector), "{line}");
        }
    }

    #[test]
    fn switches_and_exceptions() {
        for mask in 0..8 {
            let check = |site, url| blocked(mask, url, site, site, "script", "GET");
            assert_eq!(
                check("https://example.org", "https://adnxs.com/ast/ast.js"),
                mask & 1 != 0
            );
            assert!(!check(
                "https://zone.msn.com",
                "https://adnxs.com/ast/ast.js"
            ));
            assert_eq!(
                check(
                    "https://example.org",
                    "https://scorecardresearch.com/tag.js"
                ),
                mask & 2 != 0
            );
            assert!(!check(
                "https://example.org",
                "https://scorecardresearch.com/a/streamingtag_plugin_jwplayer.js"
            ));
            assert!(!check(
                "https://a.scorecardresearch.com",
                "https://b.scorecardresearch.com/tag.js"
            ));
            assert_eq!(
                selectors(mask, "https://www.youtube.com")
                    .contains("ytd-rich-section-renderer:has(a[href^=\"/shorts/\"])"),
                mask & 4 != 0
            );
            assert!(!selectors(mask, "https://notyoutube.com").contains("ytm-reel-shelf-renderer"));
        }
    }
}
