use super::{ADS, SHORTS, TRACKERS};
use adblock::content_blocking::{
    ignore_previous_fp_documents, CbLoadType, CbRule, CbRuleEquivalent, CbType,
};
use adblock::lists::{parse_filter, ParsedLine};
use sha2::{Digest, Sha256};
use std::ffi::{c_char, c_void, CStr};
use std::sync::OnceLock;

fn identifier(mask: u8, hosts: &[u8]) -> String {
    static DIGEST: OnceLock<[u8; 32]> = OnceLock::new();
    let lists = DIGEST.get_or_init(|| {
        let mut hash = Sha256::new();
        for list in [ADS, TRACKERS, SHORTS] {
            hash.update((list.len() as u64).to_be_bytes());
            hash.update(list.as_bytes());
        }
        hash.finalize().into()
    });
    let digest = Sha256::new()
        .chain_update(lists)
        .chain_update([mask])
        .chain_update(hosts)
        .finalize();
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[no_mangle]
unsafe extern "C" fn web_blocking_identifier(
    mask: u8,
    hosts: *const c_char,
    receive: extern "C" fn(*const u8, usize, *mut c_void),
    data: *mut c_void,
) {
    let key = identifier(mask, CStr::from_ptr(hosts).to_bytes());
    receive(key.as_ptr(), key.len(), data);
}

fn convert(line: &str, tracker: bool) -> Result<Vec<CbRule>, String> {
    let parsed = parse_filter(line, true, Default::default()).map_err(|e| format!("{e:?}"))?;
    let ParsedLine::Network(network) = parsed else {
        return Err("Cosmetic".into());
    };
    if network.is_badfilter() {
        return Err("BadFilter".into());
    }
    let equivalent = CbRuleEquivalent::try_from(network).map_err(|e| format!("{e:?}"))?;
    let mut rules = Vec::new();
    for mut rule in equivalent {
        let trigger = &mut rule.trigger;
        if let Some(domains) = &mut trigger.if_domain {
            domains.retain(|domain| !domain[1..].contains('*'));
            if domains.is_empty() {
                continue;
            }
        }
        if tracker {
            if trigger.load_type.contains(&CbLoadType::FirstParty) {
                continue;
            }
            trigger.load_type = vec![CbLoadType::ThirdParty];
        }
        if trigger
            .resource_type
            .as_ref()
            .is_some_and(|types| types.is_empty())
        {
            continue;
        }
        let pattern = line.split('$').next().unwrap_or_default();
        trigger.url_filter = trigger.url_filter.replace(r"\^", r"[^a-zA-Z0-9_.%-]");
        if pattern.ends_with('^') {
            trigger.url_filter.push_str("[^a-zA-Z0-9_.%-]");
        }
        rules.push(rule);
    }
    if rules.is_empty() {
        return Err("NoApplicableType".into());
    }
    Ok(rules)
}

fn translate(mask: u8, mut loss: impl FnMut(u8, String)) -> String {
    let mut blocks = String::from("[");
    let mut exceptions = String::new();
    let mut important = String::new();
    for (bit, list) in [(1, ADS), (2, TRACKERS)] {
        if mask & bit == 0 {
            continue;
        }
        for line in list
            .lines()
            .filter(|l| !l.is_empty() && !l.starts_with(['!', '[']))
        {
            if line.contains("#?#") {
                loss(bit, "Procedural".into());
                continue;
            }
            if line.contains("##") || line.contains("#@#") || line.contains("$generichide") {
                continue;
            }
            let rules = match convert(line, bit == 2) {
                Ok(rules) => rules,
                Err(reason) => {
                    loss(bit, reason);
                    continue;
                }
            };
            for rule in rules {
                let target = if rule.action.typ == CbType::IgnorePreviousRules {
                    &mut exceptions
                } else if line
                    .split_once('$')
                    .is_some_and(|(_, opts)| opts.split(',').any(|o| o == "important"))
                {
                    &mut important
                } else {
                    &mut blocks
                };
                target.push_str(&serde_json::to_string(&rule).unwrap());
                target.push(',');
            }
        }
    }
    blocks.push_str(&exceptions);
    blocks.push_str(&important);
    blocks.push_str(&serde_json::to_string(&ignore_previous_fp_documents()).unwrap());
    blocks.push(']');
    blocks
}

#[no_mangle]
extern "C" fn web_blocking_apple(
    mask: u8,
    receive: extern "C" fn(*const u8, usize, *mut c_void),
    data: *mut c_void,
) {
    let rules = translate(mask, |_, _| {});
    receive(rules.as_ptr(), rules.len(), data);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    #[test]
    fn compiled_list_key_tracks_switches_and_paused_hosts() {
        let hosts = br#"["a.example"]"#;
        let key = identifier(3, hosts);
        assert_eq!(key, identifier(3, hosts));
        assert_ne!(key, identifier(3, br#"["b.example"]"#));
        assert_ne!(key, identifier(7, hosts));
        assert_ne!(key, identifier(1, hosts));
    }

    #[test]
    fn unsupported_domain_does_not_expand_the_rule() {
        let line = TRACKERS
            .lines()
            .find(|line| line.contains("wayfair.*"))
            .unwrap();
        let rules = convert(line, true).unwrap();
        let domains = rules[0].trigger.if_domain.as_ref().unwrap();
        assert!(domains.iter().any(|host| host == "*allmodern.com"));
        assert!(domains.iter().all(|host| !host.ends_with(".*")));
    }

    #[test]
    fn bundled_webkit_rules() {
        let mut losses = BTreeMap::new();
        let json = translate(3, |bit, reason| {
            *losses.entry((bit, reason)).or_insert(0) += 1
        });
        let rules: Vec<CbRule> = serde_json::from_str(&json).unwrap();
        println!("{} rules, {losses:?}", rules.len());
        assert!(rules.len() < 150000);
        let index = |pattern: &str, action| {
            rules
                .iter()
                .position(|r| r.trigger.url_filter.contains(pattern) && r.action.typ == action)
                .unwrap()
        };
        let ad = index(r"adnxs\.com[^", CbType::Block);
        let exception = index(r"adnxs\.com/ast/ast\.js", CbType::IgnorePreviousRules);
        assert!(exception > ad);
        assert_eq!(
            rules[exception].trigger.if_domain.as_ref().unwrap(),
            &["*zone.msn.com"]
        );
        let tracker = index(r"scorecardresearch\.com[^", CbType::Block);
        assert_eq!(rules[tracker].trigger.load_type, [CbLoadType::ThirdParty]);
        assert!(index("streamingtag_plugin_jwplayer", CbType::IgnorePreviousRules) > tracker);
        assert_eq!(rules.last(), Some(&ignore_previous_fp_documents()));
    }
}
