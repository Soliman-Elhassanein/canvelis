use std::collections::{HashMap, HashSet};

use mlua::{Function, MultiValue, Table, Value};

use crate::text::{is_id, is_label};

const MAX_COMMANDS: usize = 64;
const MAX_PANELS: usize = 16;
const MAX_CONTROLS: usize = 64;
const MAX_OPTIONS: usize = 16;
const MAX_PANEL_TEXT: usize = 256 * 1024;
const MAX_NAMES: usize = 16;

type Checked<T> = Result<T, String>;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Command {
    pub id: String,
    pub title: String,
    pub menus: Vec<String>,
    pub shortcut: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Choice {
    pub label: String,
    pub preference: String,
    pub options: Vec<(String, String)>,
    pub initial: String,
    pub scope: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Control {
    Text(String),
    Button { label: String, command: String },
    Choice(Choice),
    Selection,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Panel {
    pub id: String,
    pub title: String,
    pub controls: Vec<Control>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Contributions {
    pub commands: Vec<Command>,
    pub panels: Vec<Panel>,
    pub events: Vec<String>,
    pub defaults: Vec<(String, String)>,
}

#[derive(Default)]
pub struct Registration {
    panel_text: usize,
    pub offered: Contributions,
    pub commands: HashMap<String, Function>,
    pub events: HashMap<String, Function>,
}

struct Spec {
    what: &'static str,
    table: Table,
}

impl Spec {
    fn new(what: &'static str, value: Value, keys: &[&str]) -> Checked<Self> {
        let Value::Table(table) = value else { return Err(format!("{what} must be a table")) };
        for pair in table.pairs::<Value, Value>() {
            let known = match pair {
                Ok((Value::String(key), _)) => keys.iter().any(|known| key.as_bytes() == known.as_bytes()),
                _ => false,
            };
            if !known {
                return Err(format!("{what} may only have {}", keys.join(", ")));
            }
        }
        Ok(Self { what, table })
    }

    fn get(&self, key: &str) -> Checked<Value> {
        self.table.raw_get(key).map_err(|_| format!("{} could not be read", self.what))
    }

    fn optional(&self, key: &str, valid: fn(&str) -> bool) -> Checked<Option<String>> {
        match self.get(key)? {
            Value::Nil => Ok(None),
            value => text(&value, valid).map(Some).ok_or_else(|| format!("{} has a wrong {key}", self.what)),
        }
    }

    fn text(&self, key: &str, valid: fn(&str) -> bool) -> Checked<String> {
        self.optional(key, valid)?.ok_or_else(|| format!("{} needs {key}", self.what))
    }

    fn list(&self, key: &str, most: usize) -> Checked<Vec<Value>> {
        let wrong = || format!("{} needs {key} as a list of at most {most}", self.what);
        match self.get(key)? {
            Value::Table(table) => list(&table, most).ok_or_else(wrong),
            _ => Err(wrong()),
        }
    }
}

fn text(value: &Value, valid: fn(&str) -> bool) -> Option<String> {
    let Value::String(text) = value else { return None };
    text.to_str().ok().filter(|text| valid(text)).map(|text| text.to_owned())
}

fn list(table: &Table, most: usize) -> Option<Vec<Value>> {
    let length = table.raw_len();
    if length > most || table.pairs::<Value, Value>().take(length + 1).count() != length {
        return None;
    }
    (1..=length).map(|at| table.raw_get(at).ok().filter(|value: &Value| !value.is_nil())).collect()
}

fn repeated<'a>(mut names: impl Iterator<Item = &'a str>) -> bool {
    let mut seen = HashSet::new();
    names.any(|name| !seen.insert(name))
}

impl Registration {
    pub fn add(&mut self, kind: &str, given: MultiValue) -> Checked<()> {
        let mut given = given.into_iter();
        let mut next = || given.next().unwrap_or(Value::Nil);
        match kind {
            "command" => self.command(next()),
            "panel" => self.panel(next()),
            "on" => self.event(next(), next()),
            _ => self.default(next(), next()),
        }
    }

    fn command(&mut self, value: Value) -> Checked<()> {
        let spec = Spec::new("a command", value, &["id", "title", "menus", "shortcut", "run"])?;
        let Value::Function(run) = spec.get("run")? else { return Err("a command needs run as a function".into()) };
        let id = spec.text("id", is_id)?;
        let menus = if spec.get("menus")?.is_nil() {
            vec![]
        } else {
            spec.list("menus", MAX_NAMES)?.iter().map(|menu| text(menu, is_id)).collect::<Option<Vec<_>>>()
                .filter(|menus| !repeated(menus.iter().map(String::as_str))).ok_or("a command has a wrong menu")?
        };
        let command = Command { title: spec.text("title", is_label)?, shortcut: spec.optional("shortcut", is_label)?, menus, id };
        if self.offered.commands.len() == MAX_COMMANDS {
            return Err(format!("a package may have at most {MAX_COMMANDS} commands"));
        }
        if self.commands.contains_key(&command.id) {
            return Err(format!("the command \"{}\" is there twice", command.id));
        }
        self.commands.insert(command.id.clone(), run);
        self.offered.commands.push(command);
        Ok(())
    }

    fn panel(&mut self, value: Value) -> Checked<()> {
        let spec = Spec::new("a panel", value, &["id", "title", "controls"])?;
        let panel = Panel {
            id: spec.text("id", is_id)?,
            title: spec.text("title", is_label)?,
            controls: spec.list("controls", MAX_CONTROLS)?.into_iter().map(control).collect::<Checked<_>>()?,
        };
        if self.offered.panels.len() == MAX_PANELS {
            return Err(format!("a package may have at most {MAX_PANELS} panels"));
        }
        if self.offered.panels.iter().any(|known| known.id == panel.id) {
            return Err(format!("the panel \"{}\" is there twice", panel.id));
        }
        let mut bytes = self.panel_text + panel.title.len();
        for control in &panel.controls {
            bytes += match control {
                Control::Text(text) => text.len(),
                Control::Button { label, command } => label.len() + command.len(),
                Control::Selection => 0,
                Control::Choice(choice) => choice.label.len() + choice.preference.len() + choice.initial.len()
                    + choice.options.iter().map(|(key, label)| key.len() + label.len()).sum::<usize>(),
            };
        }
        if bytes > MAX_PANEL_TEXT {
            return Err("the panels have too much text".into());
        }
        self.panel_text = bytes;
        self.offered.panels.push(panel);
        Ok(())
    }

    fn event(&mut self, name: Value, run: Value) -> Checked<()> {
        let name = text(&name, is_id).ok_or("an event needs a name")?;
        let Value::Function(run) = run else { return Err("an event needs a function".into()) };
        if self.events.len() == MAX_NAMES {
            return Err(format!("a package may follow at most {MAX_NAMES} events"));
        }
        if self.events.contains_key(&name) {
            return Err(format!("the event \"{name}\" is there twice"));
        }
        self.events.insert(name.clone(), run);
        self.offered.events.push(name);
        Ok(())
    }

    fn default(&mut self, name: Value, value: Value) -> Checked<()> {
        let name = text(&name, is_id).ok_or("a default needs a name")?;
        let value = text(&value, is_label).ok_or("a default needs a value")?;
        if self.offered.defaults.len() == MAX_NAMES {
            return Err(format!("a package may set at most {MAX_NAMES} defaults"));
        }
        if self.offered.defaults.iter().any(|(known, _)| *known == name) {
            return Err(format!("the default \"{name}\" is there twice"));
        }
        self.offered.defaults.push((name, value));
        Ok(())
    }

    pub fn finish(&self) -> Checked<()> {
        let buttons = self.offered.panels.iter().flat_map(|panel| &panel.controls);
        for control in buttons {
            if let Control::Button { command, .. } = control {
                if !self.commands.contains_key(command) {
                    return Err(format!("a button names the command \"{command}\", which is not there"));
                }
            }
        }
        Ok(())
    }
}

fn control(value: Value) -> Checked<Control> {
    let kind = match &value {
        Value::Table(table) => table.raw_get("type").ok().and_then(|kind| text(&kind, is_id)),
        _ => None,
    };
    match kind.as_deref() {
        Some("text") => Ok(Control::Text(Spec::new("a text", value, &["type", "text"])?.text("text", is_label)?)),
        Some("button") => {
            let spec = Spec::new("a button", value, &["type", "label", "command"])?;
            Ok(Control::Button { label: spec.text("label", is_label)?, command: spec.text("command", is_id)? })
        }
        Some("choice") => choice(value).map(Control::Choice),
        Some("selection") => Spec::new("a selection", value, &["type"]).map(|_| Control::Selection),
        _ => Err("a control needs the type text, button, choice or selection".into()),
    }
}

fn choice(value: Value) -> Checked<Choice> {
    let spec = Spec::new("a choice", value, &["type", "label", "preference", "options", "initial", "scope"])?;
    let option = |value: Value| {
        let Value::Table(pair) = value else { return None };
        match list(&pair, 2)?.as_slice() {
            [value, label] => Some((text(value, is_label)?, text(label, is_label)?)),
            _ => None,
        }
    };
    let options = spec.list("options", MAX_OPTIONS)?.into_iter().map(option).collect::<Option<Vec<_>>>()
        .filter(|options| !repeated(options.iter().map(|(value, _)| value.as_str())))
        .ok_or("each option of a choice must be a new {value, label}")?;
    let initial = spec.text("initial", is_label)?;
    if !options.iter().any(|(value, _)| *value == initial) {
        return Err("the initial value of a choice must be one of its options".into());
    }
    Ok(Choice {
        label: spec.text("label", is_label)?,
        preference: spec.text("preference", is_id)?,
        scope: spec.optional("scope", is_id)?,
        options,
        initial,
    })
}
