use std::sync::Arc;
use std::thread::{sleep, spawn};
use std::time::{Duration, Instant};

use canvas_extensions::{Call, Control, Fault, Instance, Problem, Reply, Request, Switch};

type Step = Result<Option<Request>, Fault>;

fn load(source: &str) -> Result<Instance, Fault> {
    Instance::load("main.lua", source.as_bytes(), Arc::default())
}

fn command(body: &str) -> Instance {
    load(&format!("canvelis.command{{id = 'go', title = 'Go', run = function()\n{body}\nend}}")).unwrap()
}

fn go(instance: &mut Instance, call: u64) -> Step {
    instance.start(call, &Call::Command("go".into()))
}

fn reply(status: &str, value: Option<&str>) -> Reply {
    Reply { status: status.into(), value: value.map(Into::into), problem: None }
}

fn refused(source: &str) -> Fault {
    load(source).err().unwrap_or_else(|| panic!("loaded: {source}"))
}

fn run(body: &str) -> Step {
    go(&mut command(body), 2)
}

fn holds(body: &str) {
    assert_eq!(run(body), Ok(None), "{body}");
}

fn ends(body: &str, problem: Problem) {
    eprintln!("checking {body}");
    let started = Instant::now();
    let found = run(body).unwrap_err();
    assert_eq!(found.problem, problem, "{body}: {}", found.message);
    assert!(started.elapsed() < Duration::from_secs(10), "{body}: {:?}", started.elapsed());
}

#[test]
fn a_package_offers_what_it_registered_while_loading() {
    let instance = load(r#"
        canvelis.command{id = "journey", title = "Create Journey map", menus = {"pdf"}, shortcut = "ctrl+alt+j", run = function() end}
        canvelis.panel{id = "study", title = "Study Tools", controls = {
            {type = "text", text = "Hello"},
            {type = "choice", label = "Layout", preference = "layout", initial = "b", options = {{"b", "B"}, {"a", "A"}}, scope = "canvas"},
            {type = "button", label = "Create", command = "journey"},
            {type = "selection"},
        }}
        canvelis.on("map.changed", function() end)
        canvelis.default("map.new.layout", "vertical")
    "#).unwrap();
    let offered = instance.contributions();
    assert_eq!((offered.commands[0].id.as_str(), offered.commands[0].menus.as_slice()), ("journey", &["pdf".to_string()][..]));
    assert_eq!(offered.commands[0].shortcut.as_deref(), Some("ctrl+alt+j"));
    assert_eq!(offered.events, ["map.changed"]);
    assert_eq!(offered.defaults, [("map.new.layout".into(), "vertical".into())]);
    let controls = &offered.panels[0].controls;
    assert_eq!((controls.len(), &controls[3]), (4, &Control::Selection));
    let Control::Choice(choice) = &controls[1] else { panic!("{controls:?}") };
    assert_eq!(choice.options, [("b".into(), "B".into()), ("a".into(), "A".into())]);
}

#[test]
fn a_wrong_contribution_names_its_line() {
    for (source, reason) in [
        ("canvelis.command{id = 'a', title = 'A'}", "needs run"),
        ("canvelis.command{id = 'A b', title = 'A', run = print}", "needs run"),
        ("canvelis.command{id = 'A b', title = 'A', run = error}", "wrong id"),
        ("canvelis.command{id = 'a', title = 'A', run = error, hidden = true}", "may only have"),
        ("for _ = 1, 2 do canvelis.command{id = 'a', title = 'A', run = error} end", "there twice"),
        ("canvelis.command{id = 'a', title = 'A', run = error, menus = {'pdf', 'pdf'}}", "wrong menu"),
        ("canvelis.panel{id = 'a', title = 'A', controls = {{type = 'web'}}}", "needs the type"),
        ("canvelis.panel{id = 'a', title = 'A', controls = {[2] = {type = 'selection'}}}", "as a list"),
        ("local c = {} for i = 1, 65 do c[i] = {type = 'selection'} end canvelis.panel{id = 'a', title = 'A', controls = c}", "at most 64"),
        ("canvelis.panel{id='a',title='A',controls={{type='choice',label='L',preference='p',options={{'a','A'}},initial='b'}}}", "one of its options"),
        ("canvelis.panel{id='a',title='A',controls={{type='choice',label='L',preference='p',options={{'a','A'},{'a','B'}},initial='a'}}}", "must be a new"),
        ("for i = 1, 65 do canvelis.command{id = 'c' .. i, title = 'A', run = error} end", "at most 64 commands"),
        ("canvelis.on('a', 1)", "needs a function"),
        ("canvelis.default('a', 1)", "needs a value"),
        ("canvelis.command()", "must be a table"),
    ] {
        let found = refused(source);
        assert_eq!(found.problem, Problem::Script);
        assert!(found.message.contains(reason) && found.message.contains("main.lua:1:"), "{source}: {}", found.message);
    }
    let missing = refused("canvelis.panel{id = 'a', title = 'A', controls = {{type = 'button', label = 'B', command = 'b'}}}");
    assert!(missing.message.contains("names the command \"b\""), "{}", missing.message);
}

#[test]
fn startup_errors_are_short_and_plain() {
    for (source, problem) in [
        ("x = = 1", Problem::Script), ("error('boom')", Problem::Script), ("error({})", Problem::Script),
        ("while true do end", Problem::Time), ("local t = {} while true do t[#t + 1] = {} end", Problem::Memory),
        ("canvelis.map.selection()", Problem::Script), ("\u{1b}LuaT", Problem::Script),
    ] {
        let found = refused(source);
        assert_eq!(found.problem, problem, "{source}: {}", found.message);
        assert!(!found.message.contains('\n') && found.message.len() < 300 && !found.message.contains("traceback"));
    }
    assert!(refused("\nerror('boom')").message.ends_with("main.lua:2: boom"));
    assert!(Instance::load("main.lua", b"\xff", Arc::default()).is_err());
    assert!(Instance::load("main.lua", &vec![b' '; 256 * 1024 + 1], Arc::default()).is_err());
}

#[test]
fn nothing_reaches_outside_the_package() {
    holds(r#"
        for _, name in ipairs{"io", "os", "debug", "package", "require", "load", "loadfile", "dofile", "loadstring", "coroutine",
            "collectgarbage", "print", "warn", "xpcall", "ffi", "jit"} do
            assert(rawget(_G, name) == nil, name)
        end
        for _, name in ipairs{"dump", "find", "match", "gmatch", "gsub", "pack", "unpack"} do assert(string[name] == nil, name) end
        assert(("x").find == nil and ("x"):upper() == "X")
    "#);
    holds("assert(not pcall(setmetatable, {}, {__gc = function() end}))");
    holds("assert(getmetatable('') == false)");
    ends("getmetatable('').__tostring = function() while true do end end error('boom')", Problem::Script);
}

#[test]
fn packages_share_nothing() {
    let (mut first, mut second) = (command("string.upper = nil; shared = 1"), command("assert(string.upper and shared == nil)"));
    assert_eq!((go(&mut first, 2), go(&mut second, 2)), (Ok(None), Ok(None)));
}

#[test]
fn the_list_functions_work_as_in_lua() {
    holds(r#"
        local list = {3, 1, 2}
        table.sort(list) assert(table.concat(list, ",") == "1,2,3")
        table.sort(list, function(a, b) return a > b end) assert(table.concat(list) == "321")
        table.insert(list, 9) table.insert(list, 1, 7) assert(table.concat(list, ",") == "7,3,2,1,9")
        assert(table.remove(list) == 9 and table.remove(list, 1) == 7 and table.concat(list, ",", 2, 3) == "2,1")
        assert(table.remove({}) == nil and #list == 3)
        assert(not pcall(table.insert, list, 9, 1) and not pcall(table.remove, list, 9) and not pcall(table.insert, list))
        table.move(list, 1, 3, 2) assert(table.concat(list, ",") == "3,3,2,1")
        table.move(list, 2, 4, 1) assert(table.concat(list, ",") == "3,2,1,1")
        assert(#table.move(list, 1, 4, 1, {}) == 4 and table.unpack(list) == 3)
    "#);
}

#[test]
fn a_command_asks_and_goes_on_with_the_answer() {
    let mut instance = command(r#"
        local status, value = canvelis.map.selection()
        assert(status == "ready" and value.heading == "Journey" and value.children[1].id == "2" and value.size == 1.5)
        local status, value, problem = canvelis.request("map.create", {root = {heading = "A", children = {{heading = "B"}}}, at = {x = 1, y = 2.5}})
        assert(status == "refused" and value == nil and problem == "place")
        kept = (kept or 0) + 1
        canvelis.notice.show{text = tostring(kept)}
    "#);
    for (call, kept) in [(2, "1"), (3, "2")] {
        let first = go(&mut instance, call).unwrap().unwrap();
        assert_eq!((first.operation.as_str(), first.input.as_str()), ("map.selection", "{}"));
        let tree = r#"{"heading":"Journey","children":[{"id":"2"}],"size":1.5}"#;
        let second = instance.answer(first.id, &reply("ready", Some(tree))).unwrap().unwrap();
        assert_eq!(second.input, r#"{"at":{"x":1,"y":2.5},"root":{"children":[{"heading":"B"}],"heading":"A"}}"#);
        let late = instance.answer(first.id, &reply("ready", None)).unwrap_err();
        assert_eq!(late.problem, Problem::Cancelled);
        let place = Reply { problem: Some("place".into()), ..reply("refused", None) };
        let third = instance.answer(second.id, &place).unwrap().unwrap();
        assert_eq!((third.operation.as_str(), third.input), ("notice.show", format!(r#"{{"text":"{kept}"}}"#)));
        assert_eq!(instance.answer(third.id, &reply("ready", None)), Ok(None));
    }
}

#[test]
fn a_wrong_request_is_an_error_in_the_script() {
    for input in [
        "{1}", "1", "{a = function() end}", "{a = 0/0}", "{a = 1/0}", "{a = {1, x = 2}}", "{a = {[3] = 1}}", "{a = '\\xff'}",
        "{a = string.rep(string.char(1), 12000)}",
        "{a = string.rep('x', 70000)}", "(function() local t = {} t.t = t return t end)()", "{[true] = 1}",
        "(function() local t = {} for i = 1, 5000 do t[i] = i end return {t = t} end)()",
    ] {
        let found = run(&format!("canvelis.request('map.create', {input})")).unwrap_err();
        assert_eq!(found.problem, Problem::Script, "{input}");
        assert!(found.message.contains("main.lua:2: "), "{input}: {}", found.message);
    }
    assert!(run("canvelis.request('Map/Create')").is_err() && run("canvelis.request()").is_err());
    assert!(run("canvelis.command{id = 'late', title = 'Late', run = error}").unwrap_err().message.contains("while the package loads"));
    assert!(run("table.sort({1, 2}, function() canvelis.map.selection() end)").is_err());
}

#[test]
fn an_error_ends_the_call_and_leaves_the_package_usable() {
    let mut instance = command("tries = (tries or 0) + 1 if tries == 1 then error('boom') end");
    assert_eq!(go(&mut instance, 2).unwrap_err().problem, Problem::Script);
    assert_eq!(go(&mut instance, 3), Ok(None));
    assert_eq!(instance.start(4, &Call::Event("map.changed".into())).unwrap_err().problem, Problem::Script);
    holds("local ok, message = pcall(error, 'x', 0) assert(not ok and message == 'x')");
}

#[test]
fn a_call_that_waits_can_be_cancelled_and_never_goes_on() {
    let switch = Arc::new(Switch::default());
    let source = "canvelis.command{id = 'go', title = 'Go', run = function() canvelis.map.selection() error('went on') end}";
    let mut instance = Instance::load("main.lua", source.as_bytes(), switch.clone()).unwrap();
    let asked = go(&mut instance, 2).unwrap().unwrap();
    assert_eq!(go(&mut instance, 3).unwrap_err().problem, Problem::Script, "one call at a time");
    switch.cancel(2);
    assert_eq!(instance.answer(asked.id, &reply("ready", None)).unwrap_err().problem, Problem::Cancelled);
    assert_eq!(instance.answer(asked.id, &reply("ready", None)).unwrap_err().problem, Problem::Cancelled);
    let asked = go(&mut instance, 3).unwrap().unwrap();
    assert!(asked.id > 1);
    switch.close();
    assert_eq!(instance.answer(asked.id, &reply("ready", None)).unwrap_err().problem, Problem::Closed);
    assert_eq!(go(&mut instance, 4).unwrap_err().problem, Problem::Closed);
}

#[test]
fn closing_or_cancelling_stops_lua_that_is_running() {
    for (stop, problem) in [(Switch::close as fn(&Switch), Problem::Closed), (|switch| switch.cancel(2), Problem::Cancelled)] {
        let switch = Arc::new(Switch::default());
        let source = "canvelis.command{id = 'go', title = 'Go', run = function() while true do pcall(function() while true do end end) end end}";
        let mut instance = Instance::load("main.lua", source.as_bytes(), switch.clone()).unwrap();
        let started = Instant::now();
        let other = spawn(move || {
            sleep(Duration::from_millis(50));
            stop(&switch);
        });
        assert_eq!(go(&mut instance, 2).unwrap_err().problem, problem);
        assert!(started.elapsed() < Duration::from_millis(900), "{:?}", started.elapsed());
        other.join().unwrap();
    }
}

#[test]
fn time_ends_every_way_to_run_for_ever() {
    for body in [
        "while true do end",
        "table.sort({1,2}, function() while true do pcall(function() while true do end end) end end)",
        "while true do pcall(function() canvelis.request('map.create', {a = 1/0}) end) end",
        "while true do pcall(function() while true do end end) end",
        "local function f() return pcall(f) or f() end f()",
        "local meta = {} meta.__close = function() while true do end end while true do local x <close> = setmetatable({}, meta) end",
        "local meta = {__close = function() while true do end end}
         local function deep(n) local x <close> = setmetatable({}, meta) if n > 0 then deep(n - 1) end while true do end end deep(20000)",
        "local t = {} for i = 0, 62 do t[1 << i] = 1 end while true do table.insert(t, 1, 1) end",
        "local t = setmetatable({}, {__len = function() return 1 << 60 end}) table.remove(t, 1)",
        "table.move({}, 1, 1 << 60, 2)",
        "table.sort(setmetatable({}, {__len = function() return 2000000000 end}), function() return true end) while true do end",
        "local s = string.rep('x', 1000000) local t = {} for i = 1, 100000 do t[i] = s end table.sort(t) while true do end",
        "local s = string.rep('\\0', 2000000) local r = s .. 'a' while true do local _ = s < r end",
        "local x = string.rep('x', 500000) while true do local _ = x:reverse():upper() end",
    ] {
        ends(body, Problem::Time);
    }
}

#[test]
fn loops_inside_the_library_are_bounded() {
    ends("table.concat(setmetatable({}, {__index = table.concat}), '', 1, 1 << 60)", Problem::Script);
    holds("assert(string.rep('', 1 << 60) == '')");
    ends("error(setmetatable({}, {__tostring=function() while true do end end}))", Problem::Script);
    ends("table.unpack({}, 1, 1 << 40)", Problem::Script);
    ends("local function f() return f() + 1 end f()", Problem::Script);
    ends("local function f() return pcall(pcall, f) end f() local t = setmetatable({}, {}) getmetatable(t).__index = function(t, k) return t[k .. 'x'] end return t.x", Problem::Script);
}

#[test]
fn memory_is_bounded() {
    for body in [
        "local t = {} while true do t[#t + 1] = {} end",
        "local s = 'x' while true do s = s .. s end",
        "local x = string.rep('x', 3000000) while true do local _ = x:reverse():upper() end",
        "local s = string.rep('x', 1 << 40)",
        "local s = string.rep('x', 1 << 30)",
    ] {
        let found = run(body).unwrap_err();
        assert!(matches!(found.problem, Problem::Memory), "{body}: {found:?}");
    }
    ends("local t = {} while true do pcall(function() while true do t[#t + 1] = {} end end) end", Problem::Memory);
    ends("pcall(string.rep, 'x', 1 << 30) canvelis.map.create()", Problem::Memory);
}

#[test]
fn waiting_costs_no_time_but_requests_have_an_end() {
    let mut instance = command("canvelis.map.selection() canvelis.map.selection()");
    let asked = go(&mut instance, 2).unwrap().unwrap();
    sleep(Duration::from_millis(1100));
    assert!(instance.answer(asked.id, &reply("ready", None)).unwrap().is_some());

    let mut instance = command("while true do canvelis.map.selection() end");
    let mut step = go(&mut instance, 2);
    let mut asked = 0;
    while let Ok(Some(request)) = &step {
        asked += 1;
        step = instance.answer(request.id, &reply("ready", None));
    }
    assert_eq!((asked, step.unwrap_err().problem), (64, Problem::Script));
}

#[test]
fn lua_time_adds_up_over_one_call() {
    let mut instance = command("while true do canvelis.map.selection() for _ = 1, 30000000 do end end");
    let mut step = go(&mut instance, 2);
    assert!(matches!(step, Ok(Some(_))));
    while let Ok(Some(request)) = &step {
        step = instance.answer(request.id, &reply("ready", None));
    }
    assert_eq!(step.unwrap_err().problem, Problem::Time);
}

#[test]
fn a_bad_answer_ends_only_the_call() {
    let mut instance = command("canvelis.map.selection()");
    for (call, value) in [(2, "{".to_string()), (3, format!("\"{}\"", "x".repeat(70_000)))] {
        let asked = go(&mut instance, call).unwrap().unwrap();
        assert_eq!(instance.answer(asked.id, &reply("ready", Some(&value))).unwrap_err().problem, Problem::Script);
    }
    assert!(go(&mut instance, 4).unwrap().is_some());
}

#[test]
fn loading_again_and_again_starts_clean() {
    for _ in 0..200 {
        let mut instance = command("assert(seen == nil) seen = string.rep('x', 1000000) canvelis.map.selection()");
        assert!(go(&mut instance, 2).unwrap().is_some());
    }
}

#[test]
fn rejected_registrations_cannot_replace_an_existing_callback() {
    let mut instance = load(r#"
        canvelis.command{id = "go", title = "Go", run = function() end}
        assert(not pcall(canvelis.command, {id = "go", title = "Go", run = error}))
        canvelis.on("map.changed", function() end)
        assert(not pcall(canvelis.on, "map.changed", error))
    "#).unwrap();
    assert_eq!(go(&mut instance, 2), Ok(None));
    assert_eq!(instance.start(3, &Call::Event("map.changed".into())), Ok(None));
}

#[test]
fn copied_controls_cannot_amplify_a_small_script_into_an_unbounded_panel() {
    let found = refused(r#"
        local options = {}
        for i = 1, 16 do options[i] = {tostring(i), string.rep("a", 256)} end
        local controls = {}
        for i = 1, 64 do
            controls[i] = {type = "choice", label = "Choose", preference = "p", initial = "1", options = options}
        end
        canvelis.panel{id = "large", title = "Panel", controls = controls}
    "#);
    assert_eq!(found.problem, Problem::Script);
    assert!(found.message.contains("too much text"));
}
