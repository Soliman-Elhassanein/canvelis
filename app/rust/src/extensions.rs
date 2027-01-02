use std::collections::HashMap;
use std::fs::File;
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use canvas_extensions::{Call, Control, Fault, Instance, Manifest, Problem, Reply, Request, Switch, API, MAX_MANIFEST_BYTES, MAX_SOURCE_BYTES};
use sha2::{Digest, Sha256};

use crate::api::{LuaCommand, LuaControl, LuaFailure, LuaManifest, LuaOffer, LuaPanel, LuaRequest};

impl From<Fault> for LuaFailure {
    fn from(fault: Fault) -> Self {
        Self { problem: format!("{:?}", fault.problem).to_ascii_lowercase(), message: fault.message }
    }
}

struct Package {
    manifest: LuaManifest,
    source: Vec<u8>,
}

fn missing() -> Fault {
    Fault::new(Problem::Missing, "The package folder or one of its files could not be opened.")
}

#[cfg(unix)]
struct Folder(File);

#[cfg(unix)]
impl Folder {
    fn open(path: &Path) -> Result<Self, Fault> {
        use rustix::fs::{open, Mode, OFlags};
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let directory = open(path, flags, Mode::empty()).map_err(|_| missing())?;
        Ok(Self(directory.into()))
    }

    fn file(&self, name: &str) -> Result<File, Fault> {
        use rustix::fs::{openat, Mode, OFlags};
        let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK | OFlags::NOCTTY;
        let file = openat(&self.0, name, flags, Mode::empty()).map_err(|_| missing())?;
        Ok(file.into())
    }
}

#[cfg(not(unix))]
struct Folder(std::path::PathBuf);

#[cfg(not(unix))]
impl Folder {
    fn open(path: &Path) -> Result<Self, Fault> {
        if !std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_dir()) {
            return Err(missing());
        }
        Ok(Self(path.to_owned()))
    }

    fn file(&self, name: &str) -> Result<File, Fault> {
        let path = self.0.join(name);
        if !std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
            return Err(missing());
        }
        File::open(path).map_err(|_| missing())
    }
}

fn read(file: File, limit: usize, problem: Problem) -> Result<Vec<u8>, Fault> {
    if !file.metadata().is_ok_and(|meta| meta.is_file()) {
        return Err(missing());
    }
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut bytes).map_err(|_| missing())?;
    if bytes.len() > limit {
        return Err(Fault::new(problem, "A package file is too large."));
    }
    Ok(bytes)
}

fn package(folder: &str) -> Result<Package, Fault> {
    let folder = Path::new(folder);
    if !folder.is_absolute() || folder.components().any(|part| part == std::path::Component::ParentDir) {
        return Err(missing());
    }
    let parent = folder.parent().ok_or_else(missing)?;
    let folder = Folder::open(&parent.join(folder.file_name().ok_or_else(missing)?))?;
    let bytes = read(folder.file("manifest.json")?, MAX_MANIFEST_BYTES, Problem::Manifest)?;
    let Manifest { id, name, version, entry, permissions } = Manifest::read(&bytes)?;
    let source = read(folder.file(&entry)?, MAX_SOURCE_BYTES, Problem::Script)?;
    let mut hash = Sha256::new();
    hash.update((bytes.len() as u64).to_le_bytes());
    hash.update(bytes);
    hash.update(&source);
    let digest = hash.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    let manifest = LuaManifest { id, name, version, entry, permissions, digest, api: API };
    Ok(Package { manifest, source })
}

pub fn inspect(folder: &str) -> Result<LuaManifest, LuaFailure> {
    Ok(package(folder)?.manifest)
}

impl From<Control> for LuaControl {
    fn from(value: Control) -> Self {
        let simple = |kind: &str, label, command| LuaControl {
            kind: kind.into(), label, command, preference: None, options: vec![], initial: None, scope: None,
        };
        match value {
            Control::Text(text) => simple("text", text, None),
            Control::Button { label, command } => simple("button", label, Some(command)),
            Control::Selection => simple("selection", String::new(), None),
            Control::Choice(choice) => Self {
                kind: "choice".into(), label: choice.label, command: None, preference: Some(choice.preference),
                options: choice.options, initial: Some(choice.initial), scope: choice.scope,
            },
        }
    }
}

const MAX_INSTANCES: u32 = 16;
static LIVE: AtomicU32 = AtomicU32::new(0);

struct Slot;

impl Slot {
    fn reserve() -> Result<Self, Fault> {
        LIVE.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| (n < MAX_INSTANCES).then_some(n + 1))
            .map_err(|_| Fault::new(Problem::Memory, "Disable another package before starting this one."))?;
        Ok(Self)
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        LIVE.fetch_sub(1, Ordering::Relaxed);
    }
}

struct Running {
    switch: Arc<Switch>,
    instance: Mutex<Instance>,
    _slot: Slot,
}

fn packages() -> &'static Mutex<HashMap<u32, Arc<Running>>> {
    static PACKAGES: OnceLock<Mutex<HashMap<u32, Arc<Running>>>> = OnceLock::new();
    PACKAGES.get_or_init(Mutex::default)
}

pub fn load(folder: &str, digest: &str) -> Result<LuaOffer, LuaFailure> {
    static NEXT: AtomicU32 = AtomicU32::new(1);
    let slot = Slot::reserve()?;
    let Package { manifest, source } = package(folder)?;
    if digest != manifest.digest {
        return Err(Fault::new(Problem::Changed, "The package changed since you reviewed it.").into());
    }
    let switch = Arc::new(Switch::default());
    let instance = Instance::load(&manifest.entry, &source, switch.clone())?;
    let offered = instance.contributions().clone();
    let commands = offered.commands.into_iter().map(|command| LuaCommand {
        id: command.id, title: command.title, menus: command.menus, shortcut: command.shortcut,
    }).collect();
    let panels = offered.panels.into_iter().map(|panel| LuaPanel {
        id: panel.id, title: panel.title, controls: panel.controls.into_iter().map(Into::into).collect(),
    }).collect();
    let handle = NEXT.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
        .map_err(|_| Fault::new(Problem::Closed, "Restart Canvelis to load more packages."))?;
    let running = Running { switch, instance: Mutex::new(instance), _slot: slot };
    packages().lock().unwrap().insert(handle, Arc::new(running));
    Ok(LuaOffer { handle, commands, panels, events: offered.events, defaults: offered.defaults })
}

fn step(handle: u32, run: impl FnOnce(&mut Instance) -> Result<Option<Request>, Fault>) -> Result<Option<LuaRequest>, LuaFailure> {
    let running = packages().lock().unwrap().get(&handle).cloned()
        .ok_or_else(|| Fault::new(Problem::Closed, "The package is not running."))?;
    let mut instance = running.instance.lock().unwrap();
    let result = run(&mut instance);
    if matches!(&result, Err(Fault { problem: Problem::Time | Problem::Memory | Problem::Closed, .. })) {
        close(handle);
    }
    Ok(result?.map(|request| LuaRequest { id: request.id, operation: request.operation, input: request.input }))
}

pub fn start(handle: u32, call: u32, name: String, event: bool) -> Result<Option<LuaRequest>, LuaFailure> {
    let wanted = if event { Call::Event(name) } else { Call::Command(name) };
    step(handle, |instance| instance.start(call.into(), &wanted))
}

pub fn answer(handle: u32, request: u32, reply: Reply) -> Result<Option<LuaRequest>, LuaFailure> {
    step(handle, |instance| instance.answer(request, &reply))
}

pub fn cancel(handle: u32, call: u32) {
    let running = packages().lock().unwrap().get(&handle).cloned();
    if let Some(running) = running {
        running.switch.cancel(call.into());
        if let Ok(mut instance) = running.instance.try_lock() {
            instance.discard_cancelled();
        }
    }
}

pub fn close(handle: u32) {
    let running = packages().lock().unwrap().remove(&handle);
    if let Some(running) = running {
        running.switch.close();
    }
}

#[cfg(all(test, unix))]
#[test]
fn the_entry_is_opened_from_the_same_directory_as_the_manifest() {
    use std::fs;
    let base = std::env::temp_dir().join(format!("canvelis-directory-{}", std::process::id()));
    fs::create_dir(&base).unwrap();
    let path = base.join("package");
    fs::create_dir(&path).unwrap();
    fs::write(path.join("main.lua"), b"original").unwrap();
    let folder = Folder::open(&path).unwrap();
    fs::rename(&path, base.join("moved")).unwrap();
    fs::create_dir(&path).unwrap();
    fs::write(path.join("main.lua"), b"replacement").unwrap();
    let file = folder.file("main.lua").unwrap();
    let bytes = read(file, MAX_SOURCE_BYTES, Problem::Script).unwrap();
    fs::remove_dir_all(base).unwrap();
    assert_eq!(bytes, b"original");
}
