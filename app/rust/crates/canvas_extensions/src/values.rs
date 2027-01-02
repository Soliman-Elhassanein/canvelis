use mlua::{IntoLua, Lua, Table, Value};
use serde_json::{Map, Number, Value as Json};

pub const MAX_TEXT: usize = 64 * 1024;
const MAX_VALUES: usize = 4096;
const MAX_DEPTH: usize = 80;

#[derive(Default)]
struct Size {
    values: usize,
    staged: usize,
    bytes: usize,
}

impl Size {
    fn text(&mut self, text: &mlua::String) -> Result<String, &'static str> {
        self.bytes += text.as_bytes().len();
        if self.bytes > MAX_TEXT {
            return Err("the request is too large");
        }
        text.to_str().map(|text| text.to_owned()).map_err(|_| "the request has text that is not UTF-8")
    }

    fn json(&mut self, value: Value, depth: usize) -> Result<Json, &'static str> {
        self.values += 1;
        if self.values > MAX_VALUES || depth > MAX_DEPTH {
            return Err("the request is too large");
        }
        match value {
            Value::Nil => Ok(Json::Null),
            Value::Boolean(flag) => Ok(Json::Bool(flag)),
            Value::Integer(number) => Ok(number.into()),
            Value::Number(number) => Number::from_f64(number).map(Json::Number).ok_or("the request has a number that is not finite"),
            Value::String(text) => Ok(Json::String(self.text(&text)?)),
            Value::Table(table) => self.table(&table, depth + 1),
            _ => Err("the request may only hold text, numbers, true, false and tables"),
        }
    }

    fn table(&mut self, table: &Table, depth: usize) -> Result<Json, &'static str> {
        const MIXED: &str = "a table in the request must be a list or have only text keys";
        let length = table.raw_len();
        if length > MAX_VALUES - self.staged {
            return Err("the request is too large");
        }
        self.staged += length;
        let mut list = vec![None; length];
        let mut named = Map::new();
        for pair in table.pairs::<Value, Value>() {
            let (key, value) = pair.map_err(|_| "the request could not be read")?;
            let value = self.json(value, depth)?;
            match key {
                Value::Integer(at) if (1..=length as i64).contains(&at) => list[at as usize - 1] = Some(value),
                Value::String(name) => {
                    named.insert(self.text(&name)?, value);
                }
                _ => return Err(MIXED),
            }
        }
        match (list.is_empty(), named.is_empty()) {
            (true, _) => Ok(Json::Object(named)),
            (false, true) => list.into_iter().collect::<Option<_>>().map(Json::Array).ok_or(MIXED),
            _ => Err(MIXED),
        }
    }
}

pub fn encode(input: Value) -> Result<String, &'static str> {
    let input = match input {
        Value::Nil => Json::Object(Map::new()),
        table @ Value::Table(_) => match Size::default().json(table, 0)? {
            fields @ Json::Object(_) => fields,
            _ => return Err("the input of a request must have only text keys"),
        },
        _ => return Err("the input of a request must be a table"),
    };
    let encoded = input.to_string();
    if encoded.len() > MAX_TEXT { return Err("the request is too large"); }
    Ok(encoded)
}

pub fn decode(lua: &Lua, value: &Json) -> mlua::Result<Value> {
    match value {
        Json::Null => Ok(Value::Nil),
        Json::Bool(flag) => Ok(Value::Boolean(*flag)),
        Json::Number(number) => match number.as_i64() {
            Some(whole) => Ok(Value::Integer(whole)),
            None => number.as_f64().unwrap_or_default().into_lua(lua),
        },
        Json::String(text) => text.as_str().into_lua(lua),
        Json::Array(list) => {
            let table = lua.create_table()?;
            for (index, value) in list.iter().enumerate() {
                table.raw_set(index + 1, decode(lua, value)?)?;
            }
            Ok(Value::Table(table))
        }
        Json::Object(fields) => {
            let table = lua.create_table()?;
            for (name, value) in fields {
                table.raw_set(name.as_str(), decode(lua, value)?)?;
            }
            Ok(Value::Table(table))
        }
    }
}

#[cfg(test)]
#[test]
fn recursive_lists_cannot_reserve_another_full_staging_vector() {
    let lua = Lua::new();
    let table = lua.create_sequence_from(1..=MAX_VALUES).unwrap();
    table.raw_set(1, table.clone()).unwrap();
    let mut size = Size::default();
    assert_eq!(size.json(Value::Table(table), 0).unwrap_err(), "the request is too large");
    assert_eq!(size.values, 2);

    let dense = lua.create_sequence_from(1..MAX_VALUES).unwrap();
    let value = Size::default().json(Value::Table(dense), 0).unwrap();
    assert_eq!(value.as_array().unwrap().len(), MAX_VALUES - 1);
}
