use serde::de::{Deserializer, MapAccess, Visitor};
use serde_json::{Map, Value};

use crate::text::{is_entry, is_label, is_package_id, is_version};
use crate::{Fault, Problem, API, MAX_MANIFEST_BYTES};

const KEYS: &[&str] = &["id", "name", "version", "api", "entry", "permissions"];
const MAX_PERMISSIONS: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Manifest {
    pub id: String,
    pub name: String,
    pub version: String,
    pub entry: String,
    pub permissions: Vec<String>,
}

fn wrong(message: impl Into<String>) -> Fault {
    Fault::new(Problem::Manifest, message)
}

fn text(fields: &Map<String, Value>, key: &str, valid: fn(&str) -> bool) -> Result<String, Fault> {
    match fields.get(key) {
        Some(Value::String(text)) if valid(text) => Ok(text.clone()),
        Some(_) => Err(wrong(format!("manifest.json has a wrong \"{key}\"."))),
        None => Err(wrong(format!("manifest.json has no \"{key}\"."))),
    }
}

struct Fields;

impl<'de> Visitor<'de> for Fields {
    type Value = Map<String, Value>;

    fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("a manifest with unique fields")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut input: A) -> Result<Self::Value, A::Error> {
        let mut fields = Map::new();
        while let Some(key) = input.next_key::<String>()? {
            if fields.contains_key(&key) {
                return Err(serde::de::Error::custom("duplicate manifest field"));
            }
            fields.insert(key, input.next_value()?);
        }
        Ok(fields)
    }
}

impl Manifest {
    pub fn read(bytes: &[u8]) -> Result<Self, Fault> {
        if bytes.len() > MAX_MANIFEST_BYTES {
            return Err(wrong("manifest.json is too large."));
        }
        let mut decoder = serde_json::Deserializer::from_slice(bytes);
        let fields = decoder
            .deserialize_map(Fields)
            .and_then(|fields| decoder.end().map(|()| fields))
            .map_err(|_| wrong("manifest.json must be one JSON object with unique fields."))?;
        match fields.get("api").map(Value::as_u64) {
            Some(Some(api)) if api == u64::from(API) => {}
            Some(Some(_)) => return Err(Fault::new(Problem::Api, "This package needs another version of Canvelis.")),
            Some(None) => return Err(wrong("manifest.json has a wrong \"api\".")),
            None => return Err(wrong("manifest.json has no \"api\".")),
        }
        if fields.keys().any(|key| !KEYS.contains(&key.as_str())) {
            return Err(wrong("manifest.json has an entry that Canvelis does not know."));
        }
        let mut permissions = Vec::new();
        match fields.get("permissions") {
            None => {}
            Some(Value::Array(wanted)) if wanted.len() <= MAX_PERMISSIONS => {
                for permission in wanted {
                    match permission.as_str() {
                        Some(name) if !permissions.iter().any(|known| known == name) => permissions.push(name.to_owned()),
                        _ => return Err(wrong("manifest.json has a wrong or repeated permission.")),
                    }
                }
            }
            Some(_) => return Err(wrong("manifest.json has a wrong \"permissions\".")),
        }
        Ok(Self {
            id: text(&fields, "id", is_package_id)?,
            name: text(&fields, "name", is_label)?,
            version: text(&fields, "version", is_version)?,
            entry: text(&fields, "entry", is_entry)?,
            permissions,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOOD: &str = r#"{"id":"canvelis.study","name":"Study","version":"1.0","api":1,"entry":"main.lua","permissions":["map.create"]}"#;

    fn problem(text: &str) -> Problem {
        Manifest::read(text.as_bytes()).unwrap_err().problem
    }

    #[test]
    fn a_manifest_is_read_whole_or_refused() {
        let good = Manifest::read(GOOD.as_bytes()).unwrap();
        assert_eq!((good.id.as_str(), good.entry.as_str(), good.permissions.len()), ("canvelis.study", "main.lua", 1));
        for (from, to) in [
            ("canvelis.study", "study"), ("main.lua", "../main.lua"), ("\"Study\"", "\"\""), ("\"1.0\"", "1"),
            ("\"api\":1", "\"api\":\"1\""), ("\"api\":1,", ""), ("\"entry\":\"main.lua\",", ""), ("[\"map.create\"]", "{}"),
            ("[\"map.create\"]", "[\"a\",\"a\"]"), ("\"api\":1", "\"api\":1,\"network\":true"),
        ] {
            assert_eq!(problem(&GOOD.replacen(from, to, 1)), Problem::Manifest, "{from} -> {to}");
        }
        for text in ["", "[]", "null", "{"] {
            assert_eq!(problem(text), Problem::Manifest);
        }
        assert_eq!(problem(&format!("{GOOD}{}", " ".repeat(MAX_MANIFEST_BYTES))), Problem::Manifest);
        assert_eq!(problem(&GOOD.replacen("\"api\":1", "\"api\":2,\"later\":true", 1)), Problem::Api);
    }

    #[test]
    fn duplicate_fields_are_rejected_before_the_last_value_can_win() {
        for field in [
            r#""api":2"#,
            r#""\u0061pi":1"#,
            r#""permissions":["map.read"]"#,
            r#""id":"other.tools""#,
            r#""entry":"other.lua""#,
            r#""name":"Study""#,
            r#""version":"1.0""#,
        ] {
            let json = format!("{{{field},{}", &GOOD[1..]);
            assert_eq!(problem(&json), Problem::Manifest);
        }
        assert_eq!(problem(&format!("{GOOD}{{}}")), Problem::Manifest);
    }

    #[test]
    fn permissions_may_be_left_out() {
        let text = GOOD.replace(",\"permissions\":[\"map.create\"]", "");
        assert!(Manifest::read(text.as_bytes()).unwrap().permissions.is_empty());
    }
}
