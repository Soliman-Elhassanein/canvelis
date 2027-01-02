use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use mlua::{Error, Function, HookTriggers, Lua, LuaOptions, MultiValue, StdLib, Thread, ThreadStatus, Value, VmState};
use serde_json::Value as Json;

use crate::contributions::{Contributions, Registration};
use crate::text::{is_id, is_plain};
use crate::values::{decode, encode, MAX_TEXT};
use crate::{Fault, Problem, MAX_SOURCE_BYTES};

const MEMORY: usize = 8 * 1024 * 1024;
const LUA_TIME: Duration = Duration::from_secs(1);
const CHECK_EVERY: u32 = 100;
const MAX_REQUESTS: u32 = 64;
const MAX_MESSAGE: usize = 200;

const RUNNING: u8 = 0;
const OUT_OF_TIME: u8 = 1;
const CANCELLED: u8 = 2;
const CLOSED: u8 = 3;

#[derive(Default)]
pub struct Switch {
    closed: AtomicBool,
    cancelled: AtomicU64,
}

impl Switch {
    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
    }

    pub fn cancel(&self, call: u64) {
        self.cancelled.fetch_max(call, Ordering::SeqCst);
    }

    fn state(&self, call: u64) -> u8 {
        if self.closed.load(Ordering::SeqCst) {
            CLOSED
        } else if self.cancelled.load(Ordering::SeqCst) >= call {
            CANCELLED
        } else {
            RUNNING
        }
    }
}

pub enum Call {
    Command(String),
    Event(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    pub id: u32,
    pub operation: String,
    pub input: String,
}

pub struct Reply {
    pub status: String,
    pub value: Option<String>,
    pub problem: Option<String>,
}

struct Active {
    thread: Thread,
    call: u64,
    spent: Duration,
    request: u32,
    asked: u32,
}

pub struct Instance {
    lua: Lua,
    resume: Function,
    switch: Arc<Switch>,
    commands: HashMap<String, Function>,
    events: HashMap<String, Function>,
    offered: Contributions,
    active: Option<Active>,
    requests: u32,
}

fn cancelled() -> Fault {
    Fault::new(Problem::Cancelled, "The package was stopped.")
}

fn closed() -> Fault {
    Fault::new(Problem::Closed, "The package is not running.")
}

fn script(message: &str) -> Fault {
    let line = message.lines().next().unwrap_or_default();
    let line: String = line.chars().filter(|&c| is_plain(c)).take(MAX_MESSAGE).collect();
    Fault::new(Problem::Script, format!("The package has an error: {line}"))
}

fn out_of_memory() -> Fault {
    Fault::new(Problem::Memory, "The package used too much memory.")
}

fn fault(error: &Error) -> Fault {
    match error {
        Error::MemoryError(_) => out_of_memory(),
        Error::CallbackError { cause, .. } => fault(cause),
        Error::RuntimeError(message) if message.lines().next().is_some_and(|line| {
            line == "not enough memory" || line.ends_with("resulting string too large")
        }) => out_of_memory(),
        Error::RuntimeError(message) | Error::SyntaxError { message, .. } => script(message),
        other => script(&other.to_string()),
    }
}

fn start_lua(registration: &Arc<Mutex<Option<Registration>>>) -> mlua::Result<(Lua, Function)> {
    let libraries = StdLib::COROUTINE | StdLib::TABLE | StdLib::STRING | StdLib::UTF8 | StdLib::MATH;
    let lua = Lua::new_with(libraries, LuaOptions::default())?;
    let contributions = registration.clone();
    let register = lua.create_function(move |_, (kind, given): (String, MultiValue)| {
        Ok(match contributions.lock().unwrap().as_mut() {
            Some(registration) => registration.add(&kind, given).err(),
            None => Some("this is only possible while the package loads".into()),
        })
    })?;
    let loading = registration.clone();
    let encode = lua.create_function(move |_, (operation, input): (Value, Value)| {
        if loading.lock().unwrap().is_some() {
            return Ok((None, Some("a request is only possible in a command or an event")));
        }
        let named = matches!(&operation, Value::String(name) if name.to_str().is_ok_and(|name| is_id(&name)));
        Ok(if !named {
            (None, Some("a request needs the name of an operation"))
        } else {
            match encode(input) {
                Ok(input) => (Some(input), None),
                Err(problem) => (None, Some(problem)),
            }
        })
    })?;
    let resume = lua.load(include_str!("prelude.lua")).set_name("=canvelis").call::<Function>((register, encode))?;
    lua.set_memory_limit(MEMORY)?;
    Ok((lua, resume))
}

impl Instance {
    pub fn load(entry: &str, source: &[u8], switch: Arc<Switch>) -> Result<Self, Fault> {
        if source.len() > MAX_SOURCE_BYTES {
            return Err(Fault::new(Problem::Script, format!("{entry} is too large.")));
        }
        let source = std::str::from_utf8(source).map_err(|_| Fault::new(Problem::Script, format!("{entry} is not UTF-8 text.")))?;
        let registration = Arc::new(Mutex::new(Some(Registration::default())));
        let (lua, resume) = start_lua(&registration).map_err(|error| fault(&error))?;
        let main = lua.load(source).set_name(format!("={entry}")).set_mode(mlua::ChunkMode::Text).into_function()
            .map_err(|error| fault(&error))?;
        let mut instance = Self {
            lua, resume, switch, commands: HashMap::new(), events: HashMap::new(), offered: Contributions::default(), active: None, requests: 0,
        };
        instance.run(main, 1)?;
        let registered = registration.lock().unwrap().take().ok_or_else(closed)?;
        registered.finish().map_err(|problem| script(&problem))?;
        instance.commands = registered.commands;
        instance.events = registered.events;
        instance.offered = registered.offered;
        Ok(instance)
    }

    pub fn contributions(&self) -> &Contributions {
        &self.offered
    }

    pub fn discard_cancelled(&mut self) {
        self.active.take_if(|active| self.switch.state(active.call) != RUNNING);
    }

    pub fn start(&mut self, call: u64, wanted: &Call) -> Result<Option<Request>, Fault> {
        self.discard_cancelled();
        if self.active.is_some() {
            return Err(script("another command is still running"));
        }
        let run = match wanted {
            Call::Command(id) => self.commands.get(id),
            Call::Event(name) => self.events.get(name),
        };
        let run = run.cloned().ok_or_else(|| script("this command or event is not there"))?;
        self.run(run, call)
    }

    fn run(&mut self, run: Function, call: u64) -> Result<Option<Request>, Fault> {
        let thread = self.lua.create_thread(run).map_err(|error| fault(&error))?;
        self.step(Active { thread, call, spent: Duration::ZERO, request: 0, asked: 0 }, MultiValue::new())
    }

    pub fn answer(&mut self, request: u32, reply: &Reply) -> Result<Option<Request>, Fault> {
        let active = self.active.take_if(|active| active.request == request).ok_or_else(cancelled)?;
        let values = self.values(reply)?;
        self.step(active, values)
    }

    fn values(&self, reply: &Reply) -> Result<MultiValue, Fault> {
        let value = match &reply.value {
            None => Json::Null,
            Some(text) if text.len() <= MAX_TEXT => {
                serde_json::from_str(text).map_err(|_| script("the answer of Canvelis could not be read"))?
            }
            Some(_) => return Err(script("the answer of Canvelis was too large")),
        };
        let text = |text: &str| self.lua.create_string(text).map(Value::String);
        let build = || {
            Ok(MultiValue::from_vec(vec![
                text(&reply.status)?,
                decode(&self.lua, &value)?,
                reply.problem.as_deref().map_or(Ok(Value::Nil), text)?,
            ]))
        };
        build().map_err(|error: Error| fault(&error))
    }

    fn step(&mut self, mut active: Active, values: MultiValue) -> Result<Option<Request>, Fault> {
        let stopped = Arc::new(AtomicU8::new(self.switch.state(active.call)));
        let started = Instant::now();
        let result = if stopped.load(Ordering::Relaxed) == RUNNING {
            self.watch(&active, started, &stopped);
            self.resume.call::<MultiValue>((active.thread.clone(), values))
        } else {
            Ok(MultiValue::new())
        };
        active.spent += started.elapsed();
        self.lua.remove_hook();
        let elapsed = if active.spent >= LUA_TIME { OUT_OF_TIME } else { RUNNING };
        match stopped.load(Ordering::Relaxed).max(elapsed).max(self.switch.state(active.call)) {
            RUNNING => {}
            OUT_OF_TIME => return Err(Fault::new(Problem::Time, "The package took too long.")),
            CANCELLED => return Err(cancelled()),
            _ => return Err(closed()),
        }
        let values = result.map_err(|error| fault(&error))?;
        if active.thread.status() != ThreadStatus::Resumable {
            return Ok(None);
        }
        if active.asked == MAX_REQUESTS {
            return Err(script("too many requests in one call"));
        }
        let mut values = values.into_iter().map(|value| match value {
            Value::String(text) => text.to_str().ok().map(|text| text.to_owned()),
            _ => None,
        });
        let (Some(Some(operation)), Some(Some(input))) = (values.next(), values.next()) else {
            return Err(script("the request could not be read"));
        };
        self.requests = self.requests.checked_add(1).ok_or_else(|| {
            self.switch.close();
            closed()
        })?;
        active.request = self.requests;
        active.asked += 1;
        self.active = Some(active);
        Ok(Some(Request { id: self.requests, operation, input }))
    }

    fn watch(&self, active: &Active, started: Instant, stopped: &Arc<AtomicU8>) {
        let (switch, call, stopped) = (self.switch.clone(), active.call, stopped.clone());
        let left = LUA_TIME.saturating_sub(active.spent);
        let every = |count| HookTriggers::new().every_nth_instruction(count);
        active.thread.set_hook(every(CHECK_EVERY), move |lua, _| {
            let state = match switch.state(call) {
                RUNNING if started.elapsed() >= left => OUT_OF_TIME,
                state => state,
            };
            if state == RUNNING {
                if lua.inspect_stack(24000).is_some() {
                    return Err(Error::runtime("too many nested calls"));
                }
                return Ok(VmState::Continue);
            }
            stopped.store(state, Ordering::Relaxed);
            lua.current_thread().set_hook(every(1), |_, _| Err(Error::runtime("stopped")));
            Ok(VmState::Yield)
        });
    }
}

#[cfg(test)]
#[test]
fn request_ids_never_wrap_or_accept_an_old_answer() {
    let source = b"canvelis.command{id='go',title='Go',run=function() canvelis.map.selection() canvelis.map.selection() end}";
    let mut instance = Instance::load("main.lua", source, Arc::default()).unwrap();
    instance.requests = u32::MAX - 1;
    let go = Call::Command("go".into());
    let last = instance.start(2, &go).unwrap().unwrap();
    assert_eq!(last.id, u32::MAX);
    let reply = Reply { status: "ready".into(), value: None, problem: None };
    assert_eq!(instance.answer(last.id, &reply).unwrap_err().problem, Problem::Closed);
    assert_eq!(instance.requests, u32::MAX);
    assert_eq!(instance.answer(last.id, &reply).unwrap_err().problem, Problem::Cancelled);
    assert_eq!(instance.start(3, &go).unwrap_err().problem, Problem::Closed);
}
