//! Package-agnostic plugin host.
//!
//! Each package gets its own sandboxed Lua 5.4 VM. Packages are discovered from
//! `<data_dir>/packages/*/manifest.json` and loaded once by [`init`]. The host
//! exposes a single `canvelis` table with capability-gated storage, commands,
//! keys and UI panels. Nothing here knows about domain-specific panel content.
//!
//! Panel descriptor ids are `<package_id>:<panel_id>` (the local panel id is
//! validated to `[A-Za-z0-9_-]+`), which keeps ids deterministic and unique
//! across packages without needing a separate lookup table.

use mlua::{Function, Lua, LuaOptions, MultiValue, StdLib, Table, Value as LuaValue};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::ErrorKind;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

static NEXT_TOKEN: AtomicU64 = AtomicU64::new(1);
static NEXT_REQUEST_ID: AtomicU64 = AtomicU64::new(1);
const CALLBACKS_KEY: &str = "canvelis_callbacks";
const MAX_JSON_DEPTH: usize = 64;
const MAX_JSON_NODES: usize = 100_000;
const MAX_NOTIFICATIONS: usize = 256;
const MAX_PENDING_REQUESTS: usize = 4096;

struct Package {
    lua: Mutex<Lua>,
    alive: Arc<AtomicBool>,
}

impl Drop for Package {
    fn drop(&mut self) {
        // Mark the package inactive before Lua closes its state, so `__gc`
        // finalizers cannot register callbacks or mutate host state.
        self.alive.store(false, Ordering::SeqCst);
    }
}

struct CommandEntry {
    package: String,
    _title: String,
    token: u64,
}

struct KeyBinding {
    package: String,
    sequence: Vec<String>,
    token: u64,
}

struct PanelEntry {
    id: String,
    package: String,
    title: String,
    render: Option<u64>,
    on_event: Option<u64>,
}

struct PendingRequest {
    id: i64,
    package: String,
    #[allow(dead_code)]
    kind: String,
    #[allow(dead_code)]
    payload_json: String,
    callback: Option<u64>,
}

struct QueuedRequest {
    id: i64,
    package: String,
    kind: String,
    payload_json: String,
}

impl PanelEntry {
    fn clone_entry(&self) -> Self {
        Self {
            id: self.id.clone(),
            package: self.package.clone(),
            title: self.title.clone(),
            render: self.render,
            on_event: self.on_event,
        }
    }
}

#[derive(Default)]
struct Shared {
    document_id: Option<String>,
    notifications: Vec<String>,
    packages: HashMap<String, Arc<Package>>,
    commands: HashMap<String, CommandEntry>,
    keys: Vec<KeyBinding>,
    panels: Vec<PanelEntry>,
    pending_keys: Vec<String>,
    pending_requests: Vec<PendingRequest>,
    request_queue: Vec<QueuedRequest>,
    surface_selections: HashMap<String, String>,
    canvas_edited: bool,
}

static SHARED: OnceLock<Mutex<Shared>> = OnceLock::new();

fn shared() -> MutexGuard<'static, Shared> {
    SHARED
        .get_or_init(|| Mutex::new(Shared::default()))
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn push_notification(shared: &mut Shared, message: String) {
    if shared.notifications.len() >= MAX_NOTIFICATIONS {
        shared.notifications.remove(0);
    }
    shared.notifications.push(message);
}

fn queue_notification(message: String) {
    let mut sh = shared();
    push_notification(&mut sh, message);
}

fn package_arc(package_id: &str) -> Option<Arc<Package>> {
    shared().packages.get(package_id).cloned()
}

// ---------------------------------------------------------------------------
// Lua <-> JSON conversion
// ---------------------------------------------------------------------------

fn lua_to_json(value: LuaValue) -> Value {
    let mut remaining = MAX_JSON_NODES;
    lua_to_json_depth(value, 0, &mut remaining)
}

fn lua_to_json_depth(value: LuaValue, depth: usize, remaining: &mut usize) -> Value {
    if *remaining == 0 {
        return Value::Null;
    }
    *remaining -= 1;
    match value {
        LuaValue::Nil => Value::Null,
        LuaValue::Boolean(flag) => Value::Bool(flag),
        LuaValue::Integer(number) => json!(number),
        LuaValue::Number(number) => serde_json::Number::from_f64(number)
            .map(Value::Number)
            .unwrap_or(Value::Null),
        LuaValue::String(text) => Value::String(text.to_string_lossy()),
        LuaValue::Table(table) => lua_table_to_json(table, depth + 1, remaining),
        _ => Value::Null,
    }
}

fn lua_table_to_json(table: Table, depth: usize, remaining: &mut usize) -> Value {
    if depth > MAX_JSON_DEPTH {
        return Value::Null;
    }
    let mut entries: Vec<(LuaValue, LuaValue)> = Vec::new();
    for pair in table.pairs::<LuaValue, LuaValue>() {
        match pair {
            Ok((key, value)) => {
                entries.push((key, value));
                if entries.len() > MAX_JSON_NODES {
                    return Value::Null;
                }
            }
            Err(_) => return Value::Null,
        }
    }

    let mut is_array = !entries.is_empty();
    let mut array_len = 0usize;
    if is_array {
        let mut keys = Vec::with_capacity(entries.len());
        for (key, _) in &entries {
            match key {
                LuaValue::Integer(index) if *index >= 1 => keys.push(*index),
                _ => {
                    is_array = false;
                    break;
                }
            }
        }
        if is_array {
            keys.sort_unstable();
            is_array = keys
                .iter()
                .enumerate()
                .all(|(position, key)| *key == position as i64 + 1);
            if is_array {
                array_len = keys.len();
            }
        }
    }

    if is_array {
        let mut items = vec![Value::Null; array_len];
        for (key, value) in entries {
            if let LuaValue::Integer(index) = key {
                if index >= 1 && (index as usize) <= array_len {
                    items[index as usize - 1] = lua_to_json_depth(value, depth, remaining);
                }
            }
        }
        return Value::Array(items);
    }

    let mut object = Map::new();
    for (key, value) in entries {
        let key = match key {
            LuaValue::String(text) => text.to_string_lossy(),
            LuaValue::Integer(index) => index.to_string(),
            LuaValue::Number(number) => number.to_string(),
            _ => continue,
        };
        object.insert(key, lua_to_json_depth(value, depth, remaining));
    }
    Value::Object(object)
}

fn json_to_lua(lua: &Lua, value: &Value) -> mlua::Result<LuaValue> {
    match value {
        Value::Null => Ok(LuaValue::Nil),
        Value::Bool(flag) => Ok(LuaValue::Boolean(*flag)),
        Value::Number(number) => {
            if let Some(integer) = number.as_i64() {
                Ok(LuaValue::Integer(integer))
            } else {
                Ok(LuaValue::Number(number.as_f64().unwrap_or(0.0)))
            }
        }
        Value::String(text) => Ok(LuaValue::String(lua.create_string(text)?)),
        Value::Array(items) => {
            let table = lua.create_table()?;
            for (index, item) in items.iter().enumerate() {
                table.set(index + 1, json_to_lua(lua, item)?)?;
            }
            Ok(LuaValue::Table(table))
        }
        Value::Object(object) => {
            let table = lua.create_table()?;
            for (key, item) in object {
                let converted = json_to_lua(lua, item)?;
                if !matches!(converted, LuaValue::Nil) {
                    table.set(key.as_str(), converted)?;
                }
            }
            Ok(LuaValue::Table(table))
        }
    }
}

// ---------------------------------------------------------------------------
// Lua callback tokens
// ---------------------------------------------------------------------------

fn callbacks_table(lua: &Lua) -> mlua::Result<Table> {
    match lua.named_registry_value::<LuaValue>(CALLBACKS_KEY)? {
        LuaValue::Table(table) => Ok(table),
        _ => {
            let table = lua.create_table()?;
            lua.set_named_registry_value(CALLBACKS_KEY, &table)?;
            Ok(table)
        }
    }
}

fn store_callback(lua: &Lua, function: Function) -> mlua::Result<u64> {
    let token = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    callbacks_table(lua)?.set(token as i64, function)?;
    Ok(token)
}

fn call_token(lua: &Lua, token: u64, args: impl mlua::IntoLuaMulti) -> mlua::Result<MultiValue> {
    let function: Function = callbacks_table(lua)?.get(token as i64)?;
    function.call(args)
}

// ---------------------------------------------------------------------------
// Storage
// ---------------------------------------------------------------------------

#[derive(Clone)]
enum StorageScope {
    Package(PathBuf),
    Document {
        data_dir: PathBuf,
        package_id: String,
    },
}

fn hex_bytes(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn hash_key(key: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(key.as_bytes());
    hex_bytes(&hasher.finalize())
}

fn safe_component(input: &str) -> String {
    let safe = !input.is_empty()
        && input
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_');
    if safe {
        input.to_string()
    } else {
        hash_key(input)
    }
}

fn scope_dir(scope: &StorageScope, write: bool) -> mlua::Result<Option<PathBuf>> {
    match scope {
        StorageScope::Package(dir) => Ok(Some(dir.clone())),
        StorageScope::Document {
            data_dir,
            package_id,
        } => {
            let document = shared().document_id.clone();
            match document {
                Some(id) if !id.is_empty() => Ok(Some(
                    data_dir
                        .join("canvas-packages")
                        .join(safe_component(&id))
                        .join(package_id),
                )),
                _ if write => Err(mlua::Error::RuntimeError(
                    "no document is set for document-scoped storage".to_string(),
                )),
                _ => Ok(None),
            }
        }
    }
}

fn values_file(dir: &Path) -> PathBuf {
    dir.join("values.json")
}

fn read_values(dir: &Path) -> Result<Map<String, Value>, String> {
    match fs::read(values_file(dir)) {
        Ok(bytes) => {
            let value: Value = serde_json::from_slice(&bytes)
                .map_err(|error| format!("corrupt package storage: {error}"))?;
            match value {
                Value::Object(map) => Ok(map),
                _ => Err("corrupt package storage: expected an object".to_string()),
            }
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Map::new()),
        Err(error) => Err(format!("cannot read package storage: {error}")),
    }
}

fn write_values(dir: &Path, map: &Map<String, Value>) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|error| format!("cannot create storage directory: {error}"))?;
    let bytes = serde_json::to_vec(&Value::Object(map.clone()))
        .map_err(|error| format!("cannot encode package storage: {error}"))?;
    fs::write(values_file(dir), bytes)
        .map_err(|error| format!("cannot write package storage: {error}"))
}

fn lua_err(error: impl std::fmt::Display) -> mlua::Error {
    mlua::Error::RuntimeError(error.to_string())
}

fn blob_path(dir: &Path, key: &str) -> PathBuf {
    dir.join("blobs").join(hash_key(key))
}

fn build_storage_table(
    lua: &Lua,
    capabilities: Vec<String>,
    package_id: String,
    scope: StorageScope,
    alive: Arc<AtomicBool>,
) -> mlua::Result<Table> {
    let table = lua.create_table()?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_get = alive.clone();
    table.set(
        "get",
        lua.create_function(move |lua, key: String| -> mlua::Result<LuaValue> {
            if !alive_get.load(Ordering::SeqCst) {
                return Ok(LuaValue::Nil);
            }
            check_cap(&caps, &pid, "storage")?;
            let Some(dir) = scope_dir(&sc, false)? else {
                return Ok(LuaValue::Nil);
            };
            let values = read_values(&dir).map_err(lua_err)?;
            match values.get(&key) {
                Some(value) => json_to_lua(lua, value),
                None => Ok(LuaValue::Nil),
            }
        })?,
    )?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_set = alive.clone();
    table.set(
        "set",
        lua.create_function(move |_lua, (key, value): (String, LuaValue)| -> mlua::Result<()> {
            if !alive_set.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "storage")?;
            let dir = scope_dir(&sc, true)?
                .ok_or_else(|| lua_err("no document is set for document-scoped storage"))?;
            let mut values = read_values(&dir).map_err(lua_err)?;
            let changed = if matches!(value, LuaValue::Nil) {
                values.remove(&key).is_some()
            } else {
                values.insert(key, lua_to_json(value));
                true
            };
            if changed {
                write_values(&dir, &values).map_err(lua_err)?;
            }
            Ok(())
        })?,
    )?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_delete = alive.clone();
    table.set(
        "delete",
        lua.create_function(move |_lua, key: String| -> mlua::Result<()> {
            if !alive_delete.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "storage")?;
            let Some(dir) = scope_dir(&sc, false)? else {
                return Ok(());
            };
            let mut values = read_values(&dir).map_err(lua_err)?;
            if values.remove(&key).is_some() {
                write_values(&dir, &values).map_err(lua_err)?;
            }
            Ok(())
        })?,
    )?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_read_blob = alive.clone();
    table.set(
        "read_blob",
        lua.create_function(move |lua, key: String| -> mlua::Result<LuaValue> {
            if !alive_read_blob.load(Ordering::SeqCst) {
                return Ok(LuaValue::Nil);
            }
            check_cap(&caps, &pid, "storage")?;
            let Some(dir) = scope_dir(&sc, false)? else {
                return Ok(LuaValue::Nil);
            };
            match fs::read(blob_path(&dir, &key)) {
                Ok(bytes) => Ok(LuaValue::String(lua.create_string(&bytes)?)),
                Err(error) if error.kind() == ErrorKind::NotFound => Ok(LuaValue::Nil),
                Err(error) => Err(lua_err(format!("cannot read blob: {error}"))),
            }
        })?,
    )?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_write_blob = alive.clone();
    table.set(
        "write_blob",
        lua.create_function(move |_lua, (key, data): (String, mlua::String)| -> mlua::Result<()> {
            if !alive_write_blob.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "storage")?;
            let dir = scope_dir(&sc, true)?
                .ok_or_else(|| lua_err("no document is set for document-scoped storage"))?;
            let blobs = dir.join("blobs");
            fs::create_dir_all(&blobs)
                .map_err(|error| lua_err(format!("cannot create blob directory: {error}")))?;
            let bytes = data.as_bytes();
            fs::write(blobs.join(hash_key(&key)), bytes.as_ref())
                .map_err(|error| lua_err(format!("cannot write blob: {error}")))
        })?,
    )?;

    let caps = capabilities.clone();
    let pid = package_id.clone();
    let sc = scope.clone();
    let alive_delete_blob = alive.clone();
    table.set(
        "delete_blob",
        lua.create_function(move |_lua, key: String| -> mlua::Result<()> {
            if !alive_delete_blob.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "storage")?;
            let Some(dir) = scope_dir(&sc, false)? else {
                return Ok(());
            };
            match fs::remove_file(blob_path(&dir, &key)) {
                Ok(()) => Ok(()),
                Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
                Err(error) => Err(lua_err(format!("cannot delete blob: {error}"))),
            }
        })?,
    )?;

    Ok(table)
}

// ---------------------------------------------------------------------------
// Lua host API
// ---------------------------------------------------------------------------

fn check_cap(capabilities: &[String], package_id: &str, required: &str) -> mlua::Result<()> {
    if capabilities.iter().any(|cap| cap == required) {
        Ok(())
    } else {
        Err(mlua::Error::RuntimeError(format!(
            "package '{package_id}' does not declare capability '{required}'"
        )))
    }
}

fn valid_panel_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

fn install_api(
    lua: &Lua,
    package_id: &str,
    capabilities: &[String],
    package_dir: &Path,
    data_dir: &Path,
    alive: Arc<AtomicBool>,
) -> mlua::Result<()> {
    // Base library is loaded by Lua itself; drop anything that can touch files,
    // processes, modules or the debug API.
    let globals = lua.globals();
    for name in [
        "os", "io", "package", "debug", "require", "dofile", "loadfile", "load",
    ] {
        globals.set(name, LuaValue::Nil)?;
    }

    let canvelis = lua.create_table()?;

    let storage = lua.create_table()?;
    storage.set(
        "package",
        build_storage_table(
            lua,
            capabilities.to_vec(),
            package_id.to_string(),
            StorageScope::Package(package_dir.join("data")),
            alive.clone(),
        )?,
    )?;
    storage.set(
        "document",
        build_storage_table(
            lua,
            capabilities.to_vec(),
            package_id.to_string(),
            StorageScope::Document {
                data_dir: data_dir.to_path_buf(),
                package_id: package_id.to_string(),
            },
            alive.clone(),
        )?,
    )?;
    canvelis.set("storage", storage)?;

    let commands = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_register = alive.clone();
    commands.set(
        "register",
        lua.create_function(
            move |lua, (id, title, function): (String, String, Function)| -> mlua::Result<()> {
                if !alive_register.load(Ordering::SeqCst) {
                    return Ok(());
                }
                check_cap(&caps, &pid, "commands")?;
                if id.is_empty() {
                    return Err(lua_err("command id must be non-empty"));
                }
                {
                    let sh = shared();
                    if let Some(existing) = sh.commands.get(&id) {
                        if existing.package != pid {
                            return Err(lua_err(format!(
                                "command id '{id}' is already registered by package '{}'",
                                existing.package
                            )));
                        }
                    }
                }
                let token = store_callback(lua, function)?;
                {
                    let mut sh = shared();
                    if let Some(existing) = sh.commands.get(&id) {
                        if existing.package != pid {
                            return Err(lua_err(format!(
                                "command id '{id}' is already registered by package '{}'",
                                existing.package
                            )));
                        }
                    }
                    sh.commands.insert(
                        id,
                        CommandEntry {
                            package: pid.clone(),
                            _title: title,
                            token,
                        },
                    );
                }
                Ok(())
            },
        )?,
    )?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_run = alive.clone();
    commands.set(
        "run",
        lua.create_function(move |lua, id: String| -> mlua::Result<MultiValue> {
            if !alive_run.load(Ordering::SeqCst) {
                return Ok(MultiValue::from_vec(vec![LuaValue::Nil]));
            }
            check_cap(&caps, &pid, "commands")?;
            let found = {
                shared()
                    .commands
                    .get(&id)
                    .map(|entry| (entry.package.clone(), entry.token))
            };
            let Some((package, token)) = found else {
                return Ok(MultiValue::from_vec(vec![LuaValue::Nil]));
            };
            if package == pid {
                return call_token(lua, token, ());
            }
            let Some(package_lua) = package_arc(&package) else {
                return Ok(MultiValue::from_vec(vec![LuaValue::Nil]));
            };
            let guard = package_lua.lua.try_lock().map_err(|_| {
                mlua::Error::RuntimeError(format!("package '{package}' is busy"))
            })?;
            call_token(&guard, token, ())
        })?,
    )?;
    canvelis.set("commands", commands)?;

    let keys = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_bind = alive.clone();
    keys.set(
        "bind",
        lua.create_function(move |lua, (sequence, function): (String, Function)| -> mlua::Result<()> {
            if !alive_bind.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "keys")?;
            let sequence: Vec<String> = sequence
                .split_whitespace()
                .map(|key| key.to_lowercase())
                .collect();
            if sequence.is_empty() {
                return Err(lua_err("key sequence must be non-empty"));
            }
            let token = store_callback(lua, function)?;
            let mut sh = shared();
            if let Some(existing) = sh
                .keys
                .iter_mut()
                .find(|binding| binding.package == pid && binding.sequence == sequence)
            {
                existing.token = token;
            } else {
                sh.keys.push(KeyBinding {
                    package: pid.clone(),
                    sequence,
                    token,
                });
            }
            sh.pending_keys.clear();
            Ok(())
        })?,
    )?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_unbind = alive.clone();
    keys.set(
        "unbind",
        lua.create_function(move |_lua, sequence: String| -> mlua::Result<bool> {
            if !alive_unbind.load(Ordering::SeqCst) {
                return Ok(false);
            }
            check_cap(&caps, &pid, "keys")?;
            let sequence: Vec<String> = sequence
                .split_whitespace()
                .map(|key| key.to_lowercase())
                .collect();
            if sequence.is_empty() {
                return Ok(false);
            }
            let mut sh = shared();
            let before = sh.keys.len();
            sh.keys
                .retain(|binding| !(binding.package == pid && binding.sequence == sequence));
            let removed = sh.keys.len() != before;
            if removed {
                sh.pending_keys.clear();
            }
            Ok(removed)
        })?,
    )?;
    canvelis.set("keys", keys)?;

    let ui = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_panel = alive.clone();
    ui.set(
        "panel",
        lua.create_function(move |lua, spec: Table| -> mlua::Result<()> {
            if !alive_panel.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "ui")?;
            let local_id: String = spec
                .get::<Option<String>>("id")?
                .ok_or_else(|| lua_err("panel spec requires a string 'id'"))?;
            if !valid_panel_id(&local_id) {
                return Err(lua_err(format!(
                    "invalid panel id '{local_id}': use letters, digits, '-' or '_'"
                )));
            }
            let title = spec
                .get::<Option<String>>("title")?
                .unwrap_or_else(|| local_id.clone());
            let render = match spec.get::<Option<Function>>("render")? {
                Some(function) => Some(store_callback(lua, function)?),
                None => None,
            };
            let on_event = match spec.get::<Option<Function>>("on_event")? {
                Some(function) => Some(store_callback(lua, function)?),
                None => None,
            };
            let descriptor_id = format!("{pid}:{local_id}");
            let entry = PanelEntry {
                id: descriptor_id.clone(),
                package: pid.clone(),
                title,
                render,
                on_event,
            };
            let mut sh = shared();
            if let Some(existing) = sh.panels.iter_mut().find(|panel| panel.id == descriptor_id) {
                *existing = entry;
            } else {
                sh.panels.push(entry);
            }
            Ok(())
        })?,
    )?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_toast = alive.clone();
    ui.set(
        "toast",
        lua.create_function(move |_lua, text: String| -> mlua::Result<()> {
            if !alive_toast.load(Ordering::SeqCst) {
                return Ok(());
            }
            check_cap(&caps, &pid, "notifications")?;
            let mut sh = shared();
            push_notification(&mut sh, text);
            Ok(())
        })?,
    )?;
    canvelis.set("ui", ui)?;

    let canvas = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_capture = alive.clone();
    canvas.set(
        "capture_selection",
        lua.create_function(move |lua, ()| -> mlua::Result<LuaValue> {
            if !alive_capture.load(Ordering::SeqCst) {
                return Ok(LuaValue::Nil);
            }
            check_cap(&caps, &pid, "canvas")?;
            let bytes = crate::api::session().capture_selection_clip();
            match bytes {
                Some(bytes) => Ok(LuaValue::String(lua.create_string(&bytes)?)),
                None => Ok(LuaValue::Nil),
            }
        })?,
    )?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_paste = alive.clone();
    canvas.set(
        "paste_clip_here",
        lua.create_function(move |_lua, blob: mlua::String| -> mlua::Result<bool> {
            if !alive_paste.load(Ordering::SeqCst) {
                return Ok(false);
            }
            check_cap(&caps, &pid, "canvas")?;
            let bytes = blob.as_bytes();
            let outcome = crate::api::session().paste_clip_here(bytes.as_ref());
            match outcome {
                Ok(applied) => {
                    if applied {
                        shared().canvas_edited = true;
                    }
                    Ok(applied)
                }
                Err(error) => {
                    queue_notification(format!(
                        "canvas paste in package '{pid}' failed: {error}"
                    ));
                    Ok(false)
                }
            }
        })?,
    )?;
    canvelis.set("canvas", canvas)?;

    let host = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_request = alive.clone();
    host.set(
        "request",
        lua.create_function(
            move |lua,
                  (kind, payload, callback): (
                String,
                Option<LuaValue>,
                Option<LuaValue>,
            )|
                  -> mlua::Result<LuaValue> {
                if !alive_request.load(Ordering::SeqCst) {
                    return Ok(LuaValue::Nil);
                }
                check_cap(&caps, &pid, "host")?;
                if kind.trim().is_empty() {
                    return Ok(LuaValue::Nil);
                }
                let payload = match payload {
                    None | Some(LuaValue::Nil) => json!({}),
                    Some(LuaValue::Table(table)) => {
                        let value = lua_to_json(LuaValue::Table(table));
                        match value {
                            Value::Object(_) => value,
                            _ => return Ok(LuaValue::Nil),
                        }
                    }
                    Some(_) => return Ok(LuaValue::Nil),
                };
                let callback = match callback {
                    None | Some(LuaValue::Nil) => None,
                    Some(LuaValue::Function(function)) => Some(store_callback(lua, function)?),
                    Some(_) => return Ok(LuaValue::Nil),
                };
                let Ok(payload_json) = serde_json::to_string(&payload) else {
                    return Ok(LuaValue::Nil);
                };
                let raw_id = NEXT_REQUEST_ID.fetch_add(1, Ordering::Relaxed);
                let Ok(id) = i64::try_from(raw_id) else {
                    return Ok(LuaValue::Nil);
                };
                {
                    let mut sh = shared();
                    if sh.pending_requests.len() >= MAX_PENDING_REQUESTS
                        || sh.request_queue.len() >= MAX_PENDING_REQUESTS
                    {
                        return Ok(LuaValue::Nil);
                    }
                    sh.pending_requests.push(PendingRequest {
                        id,
                        package: pid.clone(),
                        kind: kind.clone(),
                        payload_json: payload_json.clone(),
                        callback,
                    });
                    sh.request_queue.push(QueuedRequest {
                        id,
                        package: pid.clone(),
                        kind,
                        payload_json,
                    });
                }
                Ok(LuaValue::Integer(id))
            },
        )?,
    )?;
    canvelis.set("host", host)?;

    let surfaces = lua.create_table()?;
    let caps = capabilities.to_vec();
    let pid = package_id.to_string();
    let alive_selection = alive.clone();
    surfaces.set(
        "selection",
        lua.create_function(move |lua, kind: String| -> mlua::Result<LuaValue> {
            if !alive_selection.load(Ordering::SeqCst) {
                return Ok(LuaValue::Nil);
            }
            check_cap(&caps, &pid, "surfaces")?;
            let raw = {
                let sh = shared();
                sh.surface_selections.get(&kind).cloned()
            };
            let Some(raw) = raw else {
                return Ok(LuaValue::Nil);
            };
            match serde_json::from_str::<Value>(&raw) {
                Ok(value) => json_to_lua(lua, &value),
                Err(_) => Ok(LuaValue::Nil),
            }
        })?,
    )?;
    canvelis.set("surfaces", surfaces)?;

    lua.globals().set("canvelis", canvelis)?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Manifest and package loading
// ---------------------------------------------------------------------------

struct Manifest {
    id: String,
    name: String,
    version: String,
    entry: String,
    capabilities: Vec<String>,
}

fn valid_package_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-' || byte == b'_')
}

fn validate_entry(entry: &str) -> Result<(), String> {
    if entry.is_empty() {
        return Err("manifest 'entry' must not be empty".to_string());
    }
    if entry.contains('\\') || entry.contains(':') {
        return Err(format!("invalid package entry '{entry}'"));
    }
    let path = Path::new(entry);
    if path.is_absolute() {
        return Err(format!("package entry '{entry}' must be relative"));
    }
    let mut has_normal = false;
    for component in path.components() {
        match component {
            Component::Normal(_) => has_normal = true,
            Component::CurDir => {}
            _ => return Err(format!("package entry '{entry}' must not contain path traversal")),
        }
    }
    if !has_normal {
        return Err(format!("invalid package entry '{entry}'"));
    }
    Ok(())
}

fn parse_manifest(object: &Map<String, Value>) -> Result<Manifest, String> {
    let id = match object.get("id") {
        Some(Value::String(id)) if !id.is_empty() => id.clone(),
        Some(Value::String(_)) => return Err("manifest 'id' must not be empty".to_string()),
        Some(_) => return Err("manifest 'id' must be a string".to_string()),
        None => return Err("manifest is missing required 'id'".to_string()),
    };
    if !valid_package_id(&id) {
        return Err(format!(
            "invalid package id '{id}': use lowercase letters, digits, '-' or '_'"
        ));
    }
    let name = match object.get("name") {
        None => id.clone(),
        Some(Value::String(name)) => name.clone(),
        Some(_) => return Err("manifest 'name' must be a string".to_string()),
    };
    let version = match object.get("version") {
        None => "0.0.0".to_string(),
        Some(Value::String(version)) => version.clone(),
        Some(_) => return Err("manifest 'version' must be a string".to_string()),
    };
    let api = match object.get("api") {
        None => 1,
        Some(value) => value
            .as_i64()
            .ok_or_else(|| "manifest 'api' must be an integer".to_string())?,
    };
    if api != 1 {
        return Err(format!(
            "unsupported package api {api} (host supports api 1)"
        ));
    }
    let entry = match object.get("entry") {
        None => "main.lua".to_string(),
        Some(Value::String(entry)) => entry.clone(),
        Some(_) => return Err("manifest 'entry' must be a string".to_string()),
    };
    validate_entry(&entry)?;
    let capabilities = match object.get("capabilities") {
        None => Vec::new(),
        Some(Value::Array(items)) => {
            let mut capabilities = Vec::with_capacity(items.len());
            for item in items {
                match item {
                    Value::String(capability) => capabilities.push(capability.clone()),
                    _ => {
                        return Err(
                            "manifest 'capabilities' must be an array of strings".to_string()
                        )
                    }
                }
            }
            capabilities
        }
        Some(_) => return Err("manifest 'capabilities' must be an array of strings".to_string()),
    };
    Ok(Manifest {
        id,
        name,
        version,
        entry,
        capabilities,
    })
}

fn summary_entry(
    id: &str,
    name: &str,
    version: &str,
    loaded: bool,
    error: Option<String>,
) -> Value {
    json!({
        "id": id,
        "name": name,
        "version": version,
        "loaded": loaded,
        "error": error,
    })
}

fn remove_registrations(shared: &mut Shared, package_id: &str) {
    shared.commands.retain(|_, entry| entry.package != package_id);
    shared.keys.retain(|binding| binding.package != package_id);
    shared.panels.retain(|panel| panel.package != package_id);
}

fn load_package(dir: &Path, manifest_path: &Path, data_dir: &Path) -> Value {
    let dir_id = dir
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("unknown")
        .to_string();
    let text = match fs::read_to_string(manifest_path) {
        Ok(text) => text,
        Err(error) => {
            return summary_entry(
                &dir_id,
                &dir_id,
                "0.0.0",
                false,
                Some(format!("cannot read manifest: {error}")),
            )
        }
    };
    let raw: Value = match serde_json::from_str(&text) {
        Ok(value) => value,
        Err(error) => {
            return summary_entry(
                &dir_id,
                &dir_id,
                "0.0.0",
                false,
                Some(format!("invalid manifest JSON: {error}")),
            )
        }
    };
    let empty = Map::new();
    let object = raw.as_object().unwrap_or(&empty);
    let best_id = object
        .get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .unwrap_or(&dir_id)
        .to_string();
    let best_name = object
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or(&best_id)
        .to_string();
    let best_version = object
        .get("version")
        .and_then(Value::as_str)
        .unwrap_or("0.0.0")
        .to_string();
    let manifest = match parse_manifest(object) {
        Ok(manifest) => manifest,
        Err(error) => {
            return summary_entry(&best_id, &best_name, &best_version, false, Some(error))
        }
    };
    if manifest.id != dir_id {
        return summary_entry(
            &manifest.id,
            &manifest.name,
            &manifest.version,
            false,
            Some(format!(
                "manifest id '{}' does not match package folder '{dir_id}'",
                manifest.id
            )),
        );
    }
    match load_manifest_package(dir, data_dir, &manifest) {
        Ok(()) => summary_entry(&manifest.id, &manifest.name, &manifest.version, true, None),
        Err(error) => summary_entry(
            &manifest.id,
            &manifest.name,
            &manifest.version,
            false,
            Some(error),
        ),
    }
}

fn load_manifest_package(dir: &Path, data_dir: &Path, manifest: &Manifest) -> Result<(), String> {
    let lua = Lua::new_with(
        StdLib::TABLE | StdLib::STRING | StdLib::MATH | StdLib::UTF8,
        LuaOptions::default(),
    )
    .map_err(|error| format!("cannot create Lua state: {error}"))?;
    let alive = Arc::new(AtomicBool::new(true));
    install_api(
        &lua,
        &manifest.id,
        &manifest.capabilities,
        dir,
        data_dir,
        alive.clone(),
    )
    .map_err(|error| format!("cannot initialize Lua API: {error}"))?;
    let package = Arc::new(Package {
        lua: Mutex::new(lua),
        alive,
    });
    let replaced = {
        let mut sh = shared();
        remove_registrations(&mut sh, &manifest.id);
        sh.packages.insert(manifest.id.clone(), package.clone())
    };
    drop(replaced);
    let result = (|| -> Result<(), String> {
        let entry_path = dir.join(&manifest.entry);
        let source = fs::read_to_string(&entry_path)
            .map_err(|error| format!("cannot read entry '{}': {error}", manifest.entry))?;
        let guard = package.lua.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        guard
            .load(&source)
            .set_name(format!("@{}", entry_path.display()))
            .exec()
            .map_err(|error| error.to_string())
    })();
    if result.is_err() {
        let removed = {
            let mut sh = shared();
            let removed = if sh
                .packages
                .get(&manifest.id)
                .is_some_and(|current| Arc::ptr_eq(current, &package))
            {
                sh.packages.remove(&manifest.id)
            } else {
                None
            };
            sh.pending_requests.retain(|request| request.package != manifest.id);
            sh.request_queue.retain(|request| request.package != manifest.id);
            remove_registrations(&mut sh, &manifest.id);
            removed
        };
        drop(removed);
    }
    result
}

// ---------------------------------------------------------------------------
// Host entry points
// ---------------------------------------------------------------------------

/// Scan `<data_dir>/packages/*/manifest.json`, load every valid package into its
/// own Lua VM, and return a JSON summary. Resets all previous host state.
pub fn init(data_dir: &str) -> String {
    let old = {
        let mut sh = shared();
        std::mem::take(&mut *sh)
    };
    // Drop old Lua states outside the shared lock: Lua close runs `__gc`
    // finalizers, and a package finalizer must not be able to re-enter (or
    // deadlock on) the host lock.
    drop(old);
    let packages_dir = Path::new(data_dir).join("packages");
    let mut dirs: Vec<PathBuf> = match fs::read_dir(&packages_dir) {
        Ok(entries) => entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| path.is_dir())
            .collect(),
        Err(_) => Vec::new(),
    };
    dirs.sort();
    let mut summaries = Vec::new();
    for dir in dirs {
        let manifest_path = dir.join("manifest.json");
        if !manifest_path.is_file() {
            continue;
        }
        summaries.push(load_package(&dir, &manifest_path, Path::new(data_dir)));
    }
    serde_json::to_string(&json!({ "packages": summaries }))
        .unwrap_or_else(|_| "{\"packages\":[]}".to_string())
}

fn default_panel_body() -> Value {
    json!({ "type": "panel", "children": [] })
}

fn render_body(entry: &PanelEntry) -> Value {
    let Some(token) = entry.render else {
        return default_panel_body();
    };
    let Some(package) = package_arc(&entry.package) else {
        return default_panel_body();
    };
    let guard = package.lua.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    match call_token(&guard, token, ()) {
        Ok(values) => {
            let value = values.into_iter().next().unwrap_or(LuaValue::Nil);
            if matches!(value, LuaValue::Table(_)) {
                lua_to_json(value)
            } else {
                default_panel_body()
            }
        }
        Err(_) => default_panel_body(),
    }
}

fn render_descriptor(entry: &PanelEntry) -> Value {
    let body = render_body(entry);
    json!({
        "id": entry.id,
        "title": entry.title,
        "package": entry.package,
        "body": body,
    })
}

fn descriptor_string(descriptor: Value) -> String {
    serde_json::to_string(&descriptor).unwrap_or_else(|_| "null".to_string())
}

/// Return all panel descriptors as a JSON array.
pub fn panels() -> String {
    let entries: Vec<PanelEntry> = {
        let sh = shared();
        sh.panels.iter().map(PanelEntry::clone_entry).collect()
    };
    let descriptors: Vec<Value> = entries.iter().map(render_descriptor).collect();
    serde_json::to_string(&Value::Array(descriptors)).unwrap_or_else(|_| "[]".to_string())
}

/// Dispatch a JSON event to a panel's package and return its updated descriptor.
pub fn panel_event(panel_id: &str, event_json: &str) -> String {
    let event: Value = match serde_json::from_str(event_json) {
        Ok(value @ Value::Object(_)) => value,
        _ => return "null".to_string(),
    };
    let entry = {
        let sh = shared();
        sh.panels
            .iter()
            .find(|panel| panel.id == panel_id)
            .map(PanelEntry::clone_entry)
    };
    let Some(entry) = entry else {
        return "null".to_string();
    };
    let Some(package) = package_arc(&entry.package) else {
        return "null".to_string();
    };
    let mut event_error = None;
    {
        let guard = package.lua.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(token) = entry.on_event {
            let result = match json_to_lua(&guard, &event) {
                Ok(args) => call_token(&guard, token, args),
                Err(error) => Err(error),
            };
            if let Err(error) = result {
                event_error = Some(format!(
                    "panel '{}' event handler failed: {error}",
                    entry.id
                ));
            }
        }
    }
    if let Some(message) = event_error {
        queue_notification(message);
    }
    descriptor_string(render_descriptor(&entry))
}

/// Handle a key press against the registered key sequences.
pub fn key_event(key: &str) -> bool {
    let key = key.to_lowercase();
    if key == "escape" {
        let mut sh = shared();
        if sh.pending_keys.is_empty() {
            return false;
        }
        sh.pending_keys.clear();
        return true;
    }

    let (exact, is_prefix) = {
        let mut sh = shared();
        let resolve = |candidate: &[String], keys: &[KeyBinding]| {
            let mut exact = Vec::new();
            let mut is_prefix = false;
            for binding in keys {
                if binding.sequence == candidate {
                    exact.push((binding.package.clone(), binding.token));
                } else if binding.sequence.len() > candidate.len()
                    && binding.sequence.starts_with(candidate)
                {
                    is_prefix = true;
                }
            }
            (exact, is_prefix)
        };
        let mut candidate = sh.pending_keys.clone();
        let had_pending = !candidate.is_empty();
        candidate.push(key.clone());
        let (mut exact, mut is_prefix) = resolve(&candidate, &sh.keys);
        if had_pending && exact.is_empty() && !is_prefix {
            // A stale prefix does not swallow the new key: restart the sequence.
            candidate = vec![key];
            (exact, is_prefix) = resolve(&candidate, &sh.keys);
        }
        if !exact.is_empty() {
            sh.pending_keys.clear();
        } else if is_prefix {
            sh.pending_keys = candidate;
        } else {
            sh.pending_keys.clear();
        }
        (exact, is_prefix)
    };

    if exact.is_empty() {
        return is_prefix;
    }
    for (package, token) in exact {
        let Some(package_lua) = package_arc(&package) else {
            continue;
        };
        let result = {
            let guard = package_lua
                .lua
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            call_token(&guard, token, ())
        };
        if let Err(error) = result {
            queue_notification(format!(
                "key binding in package '{package}' failed: {error}"
            ));
        }
    }
    true
}

pub fn set_document(document_id: Option<String>) {
    shared().document_id = document_id;
}

pub fn run_command(command_id: &str) -> bool {
    let found = {
        shared()
            .commands
            .get(command_id)
            .map(|entry| (entry.package.clone(), entry.token))
    };
    let Some((package, token)) = found else {
        return false;
    };
    let Some(package_lua) = package_arc(&package) else {
        return false;
    };
    let result = {
        let guard = package_lua
            .lua
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        call_token(&guard, token, ())
    };
    match result {
        Ok(_) => true,
        Err(error) => {
            queue_notification(format!(
                "command '{command_id}' in package '{package}' failed: {error}"
            ));
            false
        }
    }
}

pub fn take_notifications() -> String {
    let notifications = {
        let mut sh = shared();
        std::mem::take(&mut sh.notifications)
    };
    serde_json::to_string(&notifications).unwrap_or_else(|_| "[]".to_string())
}

/// Drain the queue of pending host requests as a JSON array of
/// `{id, package, kind, payload}` objects.
pub fn take_requests() -> String {
    let queued = {
        let mut sh = shared();
        std::mem::take(&mut sh.request_queue)
    };
    let requests: Vec<Value> = queued
        .into_iter()
        .map(|entry| {
            let payload: Value = serde_json::from_str(&entry.payload_json)
                .unwrap_or_else(|_| json!({}));
            json!({
                "id": entry.id,
                "package": entry.package,
                "kind": entry.kind,
                "payload": payload,
            })
        })
        .collect();
    serde_json::to_string(&Value::Array(requests)).unwrap_or_else(|_| "[]".to_string())
}

/// Complete a pending host request and invoke its Lua callback, if any.
pub fn resolve_request(request_id: i64, ok: bool, result_json: &str) -> bool {
    let request = {
        let mut sh = shared();
        let Some(position) = sh
            .pending_requests
            .iter()
            .position(|request| request.id == request_id)
        else {
            return false;
        };
        sh.pending_requests.remove(position)
    };
    let Some(token) = request.callback else {
        return true;
    };
    let Some(package) = package_arc(&request.package) else {
        return false;
    };
    if !package.alive.load(Ordering::SeqCst) {
        return false;
    }
    let value = if result_json.trim().is_empty() {
        Value::Null
    } else {
        serde_json::from_str::<Value>(result_json).unwrap_or(Value::Null)
    };
    let mut failure = None;
    {
        let guard = package
            .lua
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !package.alive.load(Ordering::SeqCst) {
            return false;
        }
        let result = json_to_lua(&guard, &value).unwrap_or(LuaValue::Nil);
        if let Err(error) = call_token(&guard, token, (ok, result)) {
            failure = Some(format!(
                "host request callback in package '{}' failed: {error}",
                request.package
            ));
        }
    }
    if let Some(message) = failure {
        queue_notification(message);
        false
    } else {
        true
    }
}

/// Returns whether a package mutated the canvas since the last call and clears it.
pub fn take_canvas_edited() -> bool {
    let mut sh = shared();
    std::mem::replace(&mut sh.canvas_edited, false)
}

pub fn set_surface_selection(kind: &str, json: &str) {
    if kind.is_empty() {
        return;
    }
    let mut sh = shared();
    if json.trim().is_empty() {
        sh.surface_selections.remove(kind);
    } else {
        sh.surface_selections
            .insert(kind.to_string(), json.to_string());
    }
}
