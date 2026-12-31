use canvelis_core::plugins;
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

// The plugin host is process-global, so tests touching it must not overlap.
static TEST_LOCK: Mutex<()> = Mutex::new(());

fn lock_tests() -> MutexGuard<'static, ()> {
    TEST_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn temp_root() -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "canvelis-plugin-test-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn write_package(root: &Path, dir: &str, manifest: &str, main_lua: Option<&str>) {
    let package = root.join("packages").join(dir);
    fs::create_dir_all(&package).unwrap();
    fs::write(package.join("manifest.json"), manifest).unwrap();
    if let Some(source) = main_lua {
        fs::write(package.join("main.lua"), source).unwrap();
    }
}

#[test]
fn plugin_host_smoke() {
    let _locked = lock_tests();
    let root = temp_root();

    write_package(
        &root,
        "good",
        r#"{
            "id": "good",
            "name": "Good Package",
            "version": "1.2.3",
            "api": 1,
            "capabilities": ["storage", "commands", "keys", "ui", "notifications"]
        }"#,
        Some(
            r#"
            assert(type(canvelis) == "table")
            assert(os == nil and io == nil and package == nil and debug == nil)
            assert(require == nil and dofile == nil and loadfile == nil and load == nil)

            canvelis.storage.package.set("count", 2)
            canvelis.storage.package.set("obj", { a = true, list = { "x", "y" } })
            canvelis.storage.package.write_blob("blob", "hello")

            canvelis.commands.register("good.inc", "Increment", function()
                local count = canvelis.storage.package.get("count") or 0
                count = count + 1
                canvelis.storage.package.set("count", count)
                canvelis.ui.toast("count " .. tostring(count))
                return count
            end)

            canvelis.commands.register("good.echo", "Echo", function()
                return "echoed"
            end)

            canvelis.commands.register("good.chain", "Chain", function()
                canvelis.storage.package.set("chained", canvelis.commands.run("good.echo"))
            end)

            canvelis.commands.register("good.doc", "Doc", function()
                local before = canvelis.storage.document.get("k") == nil
                local ok = pcall(function()
                    canvelis.storage.document.set("k", "v")
                end)
                canvelis.ui.toast("doc:" .. tostring(before) .. ":" .. tostring(ok))
            end)

            canvelis.commands.register("good.readdoc", "Read doc", function()
                canvelis.ui.toast("read:" .. tostring(canvelis.storage.document.get("k")))
            end)

            canvelis.keys.bind("g 1", function()
                canvelis.storage.package.set("keyed", true)
            end)

            canvelis.keys.bind("e", function()
                error("key callback boom")
            end)

            canvelis.ui.panel({
                id = "smoke",
                title = "Smoke",
                render = function()
                    local obj = canvelis.storage.package.get("obj") or {}
                    return {
                        type = "text",
                        text = "count " .. tostring(canvelis.storage.package.get("count")),
                        blob = tostring(canvelis.storage.package.read_blob("blob")),
                        keyed = tostring(canvelis.storage.package.get("keyed")),
                        chained = tostring(canvelis.storage.package.get("chained")),
                        event = tostring(canvelis.storage.package.get("last_event")),
                        list = obj.list,
                    }
                end,
                on_event = function(ev)
                    canvelis.storage.package.set("last_event", ev.value)
                    canvelis.ui.toast("event " .. tostring(ev.value))
                end,
            })
            "#,
        ),
    );

    write_package(
        &root,
        "badcaps",
        r#"{"id": "badcaps", "capabilities": []}"#,
        Some(r#"canvelis.storage.package.set("x", 1)"#),
    );

    write_package(
        &root,
        "broken",
        r#"{"id": "broken"}"#,
        Some(r#"error("init boom")"#),
    );

    write_package(
        &root,
        "traversal",
        r#"{"id": "traversal", "entry": "../escape.lua"}"#,
        Some(r#"error("should not run")"#),
    );

    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let packages = summary["packages"].as_array().unwrap();
    assert_eq!(packages.len(), 4);
    let by_id = |id: &str| packages.iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(by_id("good")["loaded"], true);
    assert_eq!(by_id("good")["name"], "Good Package");
    assert_eq!(by_id("good")["version"], "1.2.3");
    assert!(by_id("good")["error"].is_null());
    assert_eq!(by_id("badcaps")["loaded"], false);
    assert!(by_id("badcaps")["error"]
        .as_str()
        .unwrap()
        .contains("capability 'storage'"));
    assert_eq!(by_id("broken")["loaded"], false);
    assert!(by_id("broken")["error"].as_str().unwrap().contains("init boom"));
    assert_eq!(by_id("traversal")["loaded"], false);
    assert!(by_id("traversal")["error"]
        .as_str()
        .unwrap()
        .contains("traversal"));

    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let panel = &panels[0];
    assert_eq!(panel["id"], "good:smoke");
    assert_eq!(panel["title"], "Smoke");
    assert_eq!(panel["package"], "good");
    assert_eq!(panel["body"]["type"], "text");
    assert_eq!(panel["body"]["text"], "count 2");
    assert_eq!(panel["body"]["blob"], "hello");
    assert_eq!(panel["body"]["keyed"], "nil");
    assert_eq!(panel["body"]["list"], serde_json::json!(["x", "y"]));

    assert!(plugins::run_command("good.inc"));
    assert!(!plugins::run_command("missing.command"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["count 3".to_string()]);
    assert_eq!(plugins::take_notifications(), "[]");

    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "count 3");

    assert!(plugins::run_command("good.chain"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["chained"], "echoed");

    // Key sequences: prefix consumes, completion fires, escape cancels, mismatch does not consume.
    assert!(plugins::key_event("G"));
    assert!(!plugins::panels().contains(r#""keyed":"true""#));
    assert!(plugins::key_event("1"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["keyed"], "true");
    assert!(plugins::key_event("g"));
    assert!(plugins::key_event("escape"));
    assert!(!plugins::key_event("escape"));
    assert!(!plugins::key_event("z"));

    // Callback errors are caught and queued, never panicking.
    assert!(plugins::key_event("e"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert!(notes[0].contains("key callback boom"));

    // Panel events update state and return the re-rendered descriptor.
    let updated: Value =
        serde_json::from_str(&plugins::panel_event("good:smoke", r#"{"value":42}"#)).unwrap();
    assert_eq!(updated["id"], "good:smoke");
    assert_eq!(updated["body"]["event"], "42");
    assert_eq!(plugins::panel_event("missing", "{}"), "null");
    assert_eq!(plugins::panel_event("good:smoke", "not json"), "null");
    assert_eq!(plugins::panel_event("good:smoke", "[1,2]"), "null");
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["event 42".to_string()]);

    // Document-scoped storage requires a document for writes and reads nil without one.
    plugins::set_document(None);
    assert!(plugins::run_command("good.doc"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["doc:true:false".to_string()]);

    plugins::set_document(Some("doc-1".to_string()));
    assert!(plugins::run_command("good.doc"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["doc:true:true".to_string()]);

    // Switching documents isolates document-scoped storage and switching back restores it.
    assert!(plugins::run_command("good.readdoc"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["read:v".to_string()]);
    plugins::set_document(Some("doc-2".to_string()));
    assert!(plugins::run_command("good.readdoc"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["read:nil".to_string()]);
    plugins::set_document(Some("doc-1".to_string()));
    assert!(plugins::run_command("good.readdoc"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["read:v".to_string()]);

    // Re-init resets host state and reloads packages from disk.
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"].as_array().unwrap().len(), 4);
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "count 2");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn host_edge_cases_and_safety() {
    let _locked = lock_tests();
    let root = temp_root();

    // Exact bindings must fire even when a longer binding shares their prefix.
    write_package(
        &root,
        "keys",
        r#"{"id": "keys", "capabilities": ["storage", "keys", "ui"]}"#,
        Some(
            r#"
            canvelis.keys.bind("g", function()
                canvelis.storage.package.set("exact", true)
            end)
            canvelis.keys.bind("g 1", function()
                canvelis.storage.package.set("longer", true)
            end)
            canvelis.keys.bind("h 1", function()
                canvelis.storage.package.set("prefix", true)
            end)
            canvelis.keys.bind("x", function()
                canvelis.storage.package.set("fresh", true)
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    return {
                        type = "text",
                        text = tostring(canvelis.storage.package.get("exact")) .. ":" ..
                            tostring(canvelis.storage.package.get("longer")) .. ":" ..
                            tostring(canvelis.storage.package.get("prefix")) .. ":" ..
                            tostring(canvelis.storage.package.get("fresh")),
                    }
                end,
            })
            "#,
        ),
    );

    // A cyclic/huge table from render() must be bounded rather than hanging.
    write_package(
        &root,
        "cyclic",
        r#"{"id": "cyclic", "capabilities": ["storage", "ui"]}"#,
        Some(
            r#"
            canvelis.ui.panel({
                id = "cycle",
                render = function()
                    local t = {}
                    t[1] = t
                    t[2] = t
                    return t
                end,
            })
            canvelis.ui.panel({
                id = "huge",
                render = function()
                    local t = {}
                    for i = 1, 300 do t[i] = { i, { i } } end
                    return { type = "panel", children = { { type = "text", text = tostring(#t) } } }
                end,
            })
            "#,
        ),
    );

    // Manifest id must match its folder name.
    write_package(
        &root,
        "folder",
        r#"{"id": "other", "name": "Mismatch"}"#,
        Some(r#"error("must not run")"#),
    );

    // Command ids cannot be hijacked across packages.
    write_package(
        &root,
        "a-owner",
        r#"{"id": "a-owner", "capabilities": ["commands"]}"#,
        Some(
            r#"
            canvelis.commands.register("shared.cmd", "Owner", function()
                return "owner"
            end)
            "#,
        ),
    );
    write_package(
        &root,
        "z-hijacker",
        r#"{"id": "z-hijacker", "capabilities": ["commands"]}"#,
        Some(
            r#"
            local ok, err = pcall(function()
                canvelis.commands.register("shared.cmd", "Hijacker", function()
                    return "hijacker"
                end)
            end)
            assert(not ok, "expected collision error")
            assert(string.find(tostring(err), "already registered"), tostring(err))
            "#,
        ),
    );

    // Notifications are capped (oldest dropped first).
    write_package(
        &root,
        "noisy",
        r#"{"id": "noisy", "capabilities": ["notifications"]}"#,
        Some(
            r#"
            for i = 1, 320 do
                canvelis.ui.toast("toast " .. tostring(i))
            end
            "#,
        ),
    );

    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let packages = summary["packages"].as_array().unwrap();
    let by_id = |id: &str| packages.iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(by_id("keys")["loaded"], true);
    assert_eq!(by_id("cyclic")["loaded"], true);
    assert_eq!(by_id("other")["loaded"], false);
    assert!(by_id("other")["error"]
        .as_str()
        .unwrap()
        .contains("does not match package folder"));
    assert_eq!(by_id("a-owner")["loaded"], true);
    assert_eq!(by_id("z-hijacker")["loaded"], true);
    assert_eq!(by_id("noisy")["loaded"], true);

    // Exact key "g" fires even though "g 1" also exists; pending is cleared.
    assert!(plugins::key_event("g"));
    assert!(!plugins::key_event("1"));
    // Pure prefix sequence still waits for completion.
    assert!(plugins::key_event("h"));
    assert!(plugins::key_event("1"));
    // A mismatched key after a pending prefix starts a fresh sequence.
    assert!(plugins::key_event("h"));
    assert!(plugins::key_event("x"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let key_state = panels
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "keys:state")
        .unwrap();
    assert_eq!(key_state["body"]["text"], "true:nil:true:true");
    let cyclic = panels
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "cyclic:cycle")
        .unwrap();
    assert!(cyclic["body"].is_object() || cyclic["body"].is_array());
    let huge = panels
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "cyclic:huge")
        .unwrap();
    assert_eq!(huge["body"]["children"][0]["text"], "300");

    // Notification cap keeps the newest entries.
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes.len(), 256);
    assert_eq!(notes.first().unwrap(), "toast 65");
    assert_eq!(notes.last().unwrap(), "toast 320");

    // Command collision left the original owner in place.
    assert!(plugins::run_command("shared.cmd"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert!(notes.is_empty());

    // Teardown runs Lua __gc finalizers safely: no deadlock and no state leak.
    let gc_root = temp_root();
    write_package(
        &gc_root,
        "gc",
        r#"{"id": "gc", "capabilities": ["commands", "notifications"]}"#,
        Some(
            r#"
            _G.keep = setmetatable({}, {
                __gc = function()
                    canvelis.ui.toast("stale finalizer toast")
                    canvelis.commands.register("stale.cmd", "Stale", function() end)
                end,
            })
            canvelis.commands.register("gc.live", "Live", function() end)
            "#,
        ),
    );
    let summary: Value = serde_json::from_str(&plugins::init(gc_root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true);
    assert_eq!(plugins::take_notifications(), "[]");
    // Re-init drops the old VM (running its finalizer) and reloads fresh state.
    let summary: Value = serde_json::from_str(&plugins::init(gc_root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true);
    assert_eq!(plugins::take_notifications(), "[]");
    assert!(!plugins::run_command("stale.cmd"));
    assert!(plugins::run_command("gc.live"));

    let _ = fs::remove_dir_all(&gc_root);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn smoke_package_loads_and_works() {
    let _locked = lock_tests();
    let root = temp_root();
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../packages/smoke");
    let target = root.join("packages").join("smoke");
    fs::create_dir_all(&target).unwrap();
    for file in ["manifest.json", "main.lua"] {
        fs::copy(source.join(file), target.join(file)).unwrap();
    }

    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["id"], "smoke");
    assert_eq!(summary["packages"][0]["loaded"], true);
    assert!(summary["packages"][0]["error"].is_null());

    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let panel = &panels[0];
    assert_eq!(panel["id"], "smoke:smoke");
    assert_eq!(panel["title"], "Smoke");
    assert_eq!(panel["body"]["type"], "panel");
    let children = panel["body"]["children"].as_array().unwrap();
    assert_eq!(children.len(), 4);
    assert_eq!(children[0]["type"], "text");
    assert_eq!(children[2]["type"], "button");
    assert_eq!(children[2]["id"], "inc");
    assert_eq!(children[2]["title"], "Increment");
    assert_eq!(children[3]["type"], "list");
    assert_eq!(children[3]["items"].as_array().unwrap().len(), 2);
    assert!(children[1]["text"].as_str().unwrap().contains("Count: 0"));

    let updated: Value = serde_json::from_str(&plugins::panel_event(
        "smoke:smoke",
        r#"{"panel":"smoke:smoke","id":"inc","type":"button","value":null}"#,
    ))
    .unwrap();
    assert!(updated["body"]["children"][1]["text"]
        .as_str()
        .unwrap()
        .contains("Count: 1"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["Smoke (button): count = 1".to_string()]);

    let updated: Value = serde_json::from_str(&plugins::panel_event(
        "smoke:smoke",
        r#"{"panel":"smoke:smoke","id":"alpha","type":"item","value":null}"#,
    ))
    .unwrap();
    assert!(updated["body"]["children"][1]["text"]
        .as_str()
        .unwrap()
        .contains("Count: 2"));
    assert!(updated["body"]["children"][1]["text"]
        .as_str()
        .unwrap()
        .contains("Last action: item alpha"));

    assert!(plugins::run_command("smoke.increment"));
    assert!(plugins::key_event("x"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let text = panels[0]["body"]["children"][1]["text"].as_str().unwrap();
    assert!(text.contains("Count: 4"));
    assert!(text.contains("Last action: key x"));

    // Re-init reads persisted package storage from the smoke package's data dir.
    let _: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let text = panels[0]["body"]["children"][1]["text"].as_str().unwrap();
    assert!(text.contains("Count: 4"));
    assert!(text.contains("Last action: key x"));

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn keys_replace_and_unbind_clear_pending_prefixes() {
    let _locked = lock_tests();
    let root = temp_root();
    write_package(
        &root,
        "keyrepl",
        r#"{"id": "keyrepl", "capabilities": ["storage", "keys", "commands", "ui"]}"#,
        Some(
            r#"
            canvelis.keys.bind("g 1", function()
                canvelis.storage.package.set("which", "first")
            end)
            canvelis.keys.bind("  G   1 ", function()
                canvelis.storage.package.set("which", "second")
            end)
            canvelis.keys.bind("h 1", function()
                canvelis.storage.package.set("h1", true)
            end)
            canvelis.commands.register("kr.rebind", "Rebind", function()
                canvelis.keys.bind("h 2", function()
                    canvelis.storage.package.set("h2", true)
                end)
            end)
            canvelis.commands.register("kr.unbind", "Unbind", function()
                canvelis.storage.package.set("unbind1", canvelis.keys.unbind("G  1"))
            end)
            canvelis.commands.register("kr.unbind_again", "Unbind again", function()
                canvelis.storage.package.set("unbind2", canvelis.keys.unbind("g 1"))
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    local function s(key)
                        return tostring(canvelis.storage.package.get(key))
                    end
                    return {
                        type = "text",
                        text = s("which") .. ":" .. s("h1") .. ":" .. s("h2") .. ":" ..
                            s("unbind1") .. ":" .. s("unbind2"),
                    }
                end,
            })
            "#,
        ),
    );
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true, "{summary}");

    // The second bind of "g 1" replaces the first instead of stacking.
    assert!(plugins::key_event("g"));
    assert!(plugins::key_event("1"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "second:nil:nil:nil:nil");

    // Rebinding clears any pending prefix so a stale first key cannot combine.
    assert!(plugins::key_event("h"));
    assert!(plugins::run_command("kr.rebind"));
    assert!(!plugins::key_event("2"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "second:nil:nil:nil:nil");
    assert!(plugins::key_event("h"));
    assert!(plugins::key_event("2"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "second:nil:true:nil:nil");

    // Unbind removes only this package's binding and reports whether it existed.
    assert!(plugins::run_command("kr.unbind"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "second:nil:true:true:nil");
    assert!(!plugins::key_event("g"));
    assert!(plugins::run_command("kr.unbind_again"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "second:nil:true:true:false");

    // Pending prefixes are also cleared by unbind.
    assert!(plugins::key_event("h"));
    assert!(plugins::run_command("kr.rebind"));
    assert!(plugins::run_command("kr.unbind"));
    // "h 1" still exists so "h" is a prefix, but pending was cleared by bind;
    // pressing "1" alone must not complete the old sequence.
    assert!(!plugins::key_event("1"));
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn host_requests_queue_resolve_callbacks_and_clear_on_init() {
    let _locked = lock_tests();
    let root = temp_root();
    write_package(
        &root,
        "hostpkg",
        r#"{"id": "hostpkg", "capabilities": ["storage", "host", "commands", "ui", "notifications"]}"#,
        Some(
            r#"
            canvelis.storage.package.set("init_id", canvelis.host.request("demo.init", { n = 1, nested = { ok = true } }, function(ok, result)
                canvelis.storage.package.set("cb_ok", ok)
                canvelis.storage.package.set("cb_result", result)
                canvelis.ui.toast("resolved " .. tostring(ok) .. ":" .. tostring(result and result.value))
            end))
            canvelis.commands.register("host.make", "Make", function()
                canvelis.storage.package.set("id2", canvelis.host.request("demo.make", nil, function(ok, result)
                    canvelis.storage.package.set("cb2", { ok = ok, result = result })
                end))
                canvelis.storage.package.set("id3", canvelis.host.request("demo.nocb", {}))
                canvelis.storage.package.set("invalid1", canvelis.host.request("", {}))
                canvelis.storage.package.set("invalid2", canvelis.host.request("k", "not a table"))
                canvelis.storage.package.set("invalid3", canvelis.host.request("k", {}, "not a function"))
                canvelis.storage.package.set("id_err", canvelis.host.request("demo.err", { x = 1 }, function()
                    error("host callback boom")
                end))
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    local function s(key)
                        return tostring(canvelis.storage.package.get(key))
                    end
                    local result = canvelis.storage.package.get("cb_result")
                    local cb2 = canvelis.storage.package.get("cb2") or {}
                    local nested_a = result and result.nested and result.nested.a and result.nested.a[2]
                    return {
                        type = "text",
                        text = s("cb_ok") .. ":" .. tostring(result and result.value) .. ":" .. tostring(nested_a) .. ":" ..
                            s("cb2.ok") .. ":" .. tostring(cb2.ok) .. ":" .. tostring(cb2.result) .. ":" ..
                            s("invalid1") .. ":" .. s("invalid2") .. ":" .. s("invalid3"),
                        id2 = canvelis.storage.package.get("id2"),
                        id3 = canvelis.storage.package.get("id3"),
                        id_err = canvelis.storage.package.get("id_err"),
                    }
                end,
            })
            "#,
        ),
    );
    write_package(
        &root,
        "newcaps",
        r#"{"id": "newcaps", "capabilities": ["storage"]}"#,
        Some(
            r#"
            local function fails(fn)
                local ok, err = pcall(fn)
                assert(not ok, "expected capability error")
                assert(string.find(tostring(err), "capability"), tostring(err))
            end
            fails(function() canvelis.host.request("kind", {}) end)
            fails(function() canvelis.surfaces.selection("pdf") end)
            fails(function() canvelis.canvas.capture_selection() end)
            fails(function() canvelis.canvas.paste_clip_here("") end)
            "#,
        ),
    );

    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let packages = summary["packages"].as_array().unwrap();
    let by_id = |id: &str| packages.iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(by_id("hostpkg")["loaded"], true, "{summary}");
    assert_eq!(by_id("newcaps")["loaded"], true, "{summary}");

    // The init request is queued and drained once with a JSON object payload.
    let requests: Value = serde_json::from_str(&plugins::take_requests()).unwrap();
    let requests = requests.as_array().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0]["package"], "hostpkg");
    assert_eq!(requests[0]["kind"], "demo.init");
    assert_eq!(requests[0]["payload"], serde_json::json!({"n": 1, "nested": {"ok": true}}));
    let init_id = requests[0]["id"].as_i64().unwrap();
    assert_eq!(plugins::take_requests(), "[]");

    // Resolving invokes the callback with (ok, decoded result) and does not render panels.
    assert!(plugins::resolve_request(init_id, true, r#"{"value":42,"nested":{"a":[1,2]}}"#));
    assert!(!plugins::resolve_request(init_id, true, "{}"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert_eq!(notes, vec!["resolved true:42".to_string()]);

    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let state = panels.as_array().unwrap().iter().find(|p| p["id"] == "hostpkg:state").unwrap();
    assert_eq!(state["body"]["text"], "true:42:2:nil:nil:nil:nil:nil:nil");

    // Invalid inputs return nil; payload defaults to {}; callbacks are optional.
    assert!(plugins::run_command("host.make"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let state = panels.as_array().unwrap().iter().find(|p| p["id"] == "hostpkg:state").unwrap();
    assert_eq!(state["body"]["text"], "true:42:2:nil:nil:nil:nil:nil:nil");
    let id2 = state["body"]["id2"].as_i64().unwrap();
    let id3 = state["body"]["id3"].as_i64().unwrap();
    let id_err = state["body"]["id_err"].as_i64().unwrap();
    let queued: Value = serde_json::from_str(&plugins::take_requests()).unwrap();
    let queued = queued.as_array().unwrap();
    assert_eq!(queued.len(), 3);
    let kinds: Vec<&str> = queued.iter().map(|q| q["kind"].as_str().unwrap()).collect();
    assert_eq!(kinds, ["demo.make", "demo.nocb", "demo.err"]);
    assert_eq!(queued[0]["payload"], serde_json::json!({}));
    assert_eq!(queued[1]["payload"], serde_json::json!({}));
    assert_eq!(queued[2]["payload"], serde_json::json!({"x": 1}));
    assert_eq!(plugins::take_requests(), "[]");

    // No callback still acknowledges resolution.
    assert!(plugins::resolve_request(id3, true, "anything"));
    // Error JSON / empty result decodes to nil in Lua.
    assert!(plugins::resolve_request(id2, false, "not json"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let state = panels.as_array().unwrap().iter().find(|p| p["id"] == "hostpkg:state").unwrap();
    assert_eq!(state["body"]["text"], "true:42:2:nil:false:nil:nil:nil:nil");

    // A throwing callback is caught, queued and reported as unresolved.
    assert!(!plugins::resolve_request(id_err, true, "{}"));
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert!(notes[0].contains("host callback boom"), "{notes:?}");

    // Re-init clears pending requests and the outgoing queue.
    assert!(plugins::run_command("host.make"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let state = panels.as_array().unwrap().iter().find(|p| p["id"] == "hostpkg:state").unwrap();
    let stale_id = state["body"]["id2"].as_i64().unwrap();
    let _: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let reloaded: Value = serde_json::from_str(&plugins::take_requests()).unwrap();
    let reloaded = reloaded.as_array().unwrap();
    assert_eq!(reloaded.len(), 1);
    assert_eq!(reloaded[0]["kind"], "demo.init");
    assert_ne!(reloaded[0]["id"].as_i64().unwrap(), stale_id);
    assert_eq!(plugins::take_requests(), "[]");
    assert!(!plugins::resolve_request(stale_id, true, "{}"));
    assert_eq!(plugins::take_notifications(), "[]");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn surface_selections_round_trip_and_clear() {
    let _locked = lock_tests();
    let root = temp_root();
    write_package(
        &root,
        "surf",
        r#"{"id": "surf", "capabilities": ["storage", "commands", "surfaces", "ui"]}"#,
        Some(
            r#"
            canvelis.commands.register("surf.read", "Read", function()
                canvelis.storage.package.set("pdf", canvelis.surfaces.selection("pdf"))
                canvelis.storage.package.set("txt", canvelis.surfaces.selection("text"))
                canvelis.storage.package.set("bad", canvelis.surfaces.selection("bad"))
                canvelis.storage.package.set("str", canvelis.surfaces.selection("str"))
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    local function s(key)
                        return tostring(canvelis.storage.package.get(key))
                    end
                    local pdf = canvelis.storage.package.get("pdf")
                    local str = canvelis.storage.package.get("str")
                    return {
                        type = "text",
                        text = s("txt") .. ":" .. s("bad") .. ":" .. tostring(str) .. ":" ..
                            tostring(pdf and pdf.page) .. ":" .. tostring(pdf and pdf.tabs and pdf.tabs[2]),
                    }
                end,
            })
            "#,
        ),
    );
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true, "{summary}");
    assert!(plugins::run_command("surf.read"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "nil:nil:nil:nil:nil");

    plugins::set_surface_selection("pdf", r#"{"page":3,"tabs":[1,2]}"#);
    plugins::set_surface_selection("bad", "{not json");
    plugins::set_surface_selection("str", r#""hello""#);
    plugins::set_surface_selection("text", "   \n\t ");
    assert!(plugins::run_command("surf.read"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "nil:nil:hello:3:2");

    plugins::set_surface_selection("pdf", r#"{"page":7,"tabs":[3,4]}"#);
    assert!(plugins::run_command("surf.read"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "nil:nil:hello:7:4");

    // Whitespace removes the entry.
    plugins::set_surface_selection("pdf", " ");
    plugins::set_surface_selection("str", "");
    assert!(plugins::run_command("surf.read"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "nil:nil:nil:nil:nil");

    // Re-init clears surface selections.
    plugins::set_surface_selection("pdf", r#"{"page":9}"#);
    let _: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert!(plugins::run_command("surf.read"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "nil:nil:nil:nil:nil");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn storage_tables_and_binary_blobs_round_trip_with_nuls() {
    let _locked = lock_tests();
    let root = temp_root();
    write_package(
        &root,
        "store",
        r#"{"id": "store", "capabilities": ["storage", "commands", "ui"]}"#,
        Some(
            r#"
            canvelis.storage.package.set("table", {
                s = "text",
                n = 12.5,
                i = 42,
                b = false,
                nested = { a = { 1, 2, 3 }, empty = {} },
                arr = { "a", "b", { c = true } },
            })
            canvelis.storage.package.write_blob("bin", "\0\1\0abc\255\254\0")
            canvelis.storage.package.write_blob("empty", "")
            canvelis.commands.register("store.docwrite", "Doc write", function()
                canvelis.storage.document.set("meta", { item = "x", list = { 7, 8 } })
                canvelis.storage.document.write_blob("bin", "\0\2\0")
            end)
            canvelis.commands.register("store.docread", "Doc read", function()
                canvelis.storage.package.set("doc_meta", canvelis.storage.document.get("meta"))
                canvelis.storage.package.set("doc_bin", canvelis.storage.document.read_blob("bin"))
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    local got = canvelis.storage.package.get("table")
                    local bin = canvelis.storage.package.read_blob("bin")
                    local empty = canvelis.storage.package.read_blob("empty")
                    local meta = canvelis.storage.package.get("doc_meta") or {}
                    local docbin = canvelis.storage.package.get("doc_bin") or ""
                    return {
                        type = "text",
                        s = got.s,
                        n = got.n,
                        i = got.i,
                        b = got.b,
                        nested_c = got.nested.a[3],
                        empty_is_table = type(got.nested.empty) == "table",
                        arr2 = got.arr[2],
                        arr3c = got.arr[3].c,
                        bin_len = #bin,
                        bins = { string.byte(bin, 1), string.byte(bin, 2), string.byte(bin, 3),
                            string.byte(bin, 7), string.byte(bin, 8), string.byte(bin, 9) },
                        empty_len = #empty,
                        missing = tostring(canvelis.storage.package.read_blob("missing")),
                        doc_item = tostring(meta.item),
                        doc_list2 = tostring(meta.list and meta.list[2]),
                        doc_bin = { #docbin, string.byte(docbin, 1), string.byte(docbin, 2), string.byte(docbin, 3) },
                    }
                end,
            })
            "#,
        ),
    );
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true, "{summary}");
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let body = &panels[0]["body"];
    assert_eq!(body["s"], "text");
    assert_eq!(body["n"], 12.5);
    assert_eq!(body["i"], 42);
    assert_eq!(body["b"], false);
    assert_eq!(body["nested_c"], 3);
    assert_eq!(body["empty_is_table"], true);
    assert_eq!(body["arr2"], "b");
    assert_eq!(body["arr3c"], true);
    assert_eq!(body["bin_len"], 9);
    assert_eq!(body["bins"], serde_json::json!([0, 1, 0, 255, 254, 0]));
    assert_eq!(body["empty_len"], 0);
    assert_eq!(body["missing"], "nil");
    assert_eq!(body["doc_item"], "nil");

    plugins::set_document(Some("store-doc".to_string()));
    assert!(plugins::run_command("store.docwrite"));
    assert!(plugins::run_command("store.docread"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let body = &panels[0]["body"];
    assert_eq!(body["doc_item"], "x");
    assert_eq!(body["doc_list2"], "8");
    assert_eq!(body["doc_bin"], serde_json::json!([3, 0, 2, 0]));

    // Package storage and blobs persist across re-init.
    let _: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    plugins::set_document(Some("store-doc".to_string()));
    assert!(plugins::run_command("store.docread"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let body = &panels[0]["body"];
    assert_eq!(body["s"], "text");
    assert_eq!(body["bin_len"], 9);
    assert_eq!(body["doc_item"], "x");
    assert_eq!(body["doc_bin"], serde_json::json!([3, 0, 2, 0]));
    plugins::set_document(None);
    let _ = fs::remove_dir_all(&root);
}

fn copy_repo_package(root: &Path, id: &str) {
    let source = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../packages")
        .join(id);
    let target = root.join("packages").join(id);
    fs::create_dir_all(&target).unwrap();
    for name in ["manifest.json", "main.lua"] {
        fs::copy(source.join(name), target.join(name)).unwrap();
    }
}

#[test]
fn demo_packages_load_and_palette_chords_survive_panel_render() {
    let _locked = lock_tests();
    let root = temp_root();
    copy_repo_package(&root, "palette");
    copy_repo_package(&root, "pdf-snippet");
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    let packages = summary["packages"].as_array().unwrap();
    let by_id = |id: &str| packages.iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(by_id("palette")["loaded"], true, "{summary}");
    assert_eq!(by_id("pdf-snippet")["loaded"], true, "{summary}");

    use canvelis_core::api::{self, SelectMode, Tool};
    api::new_canvas();
    api::set_tool(Tool::Draw);
    api::pointer_down(1, 50.0, 50.0, None, 0);
    api::pointer_move(1, 150.0, 120.0, None, 1000);
    api::pointer_up(1, 2000);
    api::set_tool(Tool::Select);
    api::set_select_mode(SelectMode::Rectangle);
    api::pointer_down(2, 20.0, 20.0, None, 3000);
    api::pointer_move(2, 180.0, 160.0, None, 4000);
    api::pointer_up(2, 5000);
    assert!(api::selection_count() > 0);

    // Enter an item key in the palette's field, then add the selected stroke.
    let updated: Value = serde_json::from_str(&plugins::panel_event(
        "palette:palette",
        r#"{"type":"input","id":"itemkey","value":"1"}"#,
    ))
    .unwrap();
    assert_eq!(updated["id"], "palette:palette");
    assert!(plugins::run_command("palette.add"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let palette = panels.as_array().unwrap().iter().find(|p| p["id"] == "palette:palette").unwrap();
    assert_eq!(palette["body"]["children"][1]["id"], "tab_global");
    assert_eq!(api::debug_session_stats().stroke_count, 1);
    assert!(!api::can_paste());

    api::clear_selection();
    // Pressing the leader consumes the key; the Dart host then re-renders the
    // panel. Re-rendering must not rebind unchanged sequences and clear the
    // pending prefix before the second key arrives.
    assert!(plugins::key_event("l"));
    let _: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert!(plugins::key_event("1"));
    assert_eq!(api::debug_session_stats().stroke_count, 2);
    assert!(!api::can_paste());

    // PDF snippet: surface selection -> render request -> add PDF request -> stored record.
    plugins::set_document(Some("demo-doc".to_string()));
    plugins::set_surface_selection(
        "pdf",
        r#"{"embed_id":3,"pages":[{"page":1,"text":"Hello World","rects":[[0.1,0.2,0.5,0.3]]}]}"#,
    );
    let _: Value = serde_json::from_str(&plugins::panel_event(
        "pdf-snippet:pdf-snippet",
        r#"{"type":"button","id":"make"}"#,
    ))
    .unwrap();
    let requests: Value = serde_json::from_str(&plugins::take_requests()).unwrap();
    let requests = requests.as_array().unwrap();
    assert_eq!(requests.len(), 1, "{requests:?}");
    assert_eq!(requests[0]["kind"], "pdf.region_to_pdf");
    let payload = &requests[0]["payload"];
    assert_eq!(payload["embed_id"], 3);
    assert_eq!(payload["page"], 1);
    assert_eq!(payload["dpi"], 200);
    assert_eq!(payload["stem"], "hello-world");
    let close = |a: f64, b: f64| (a - b).abs() < 1e-9;
    assert!(close(payload["box"]["x0"].as_f64().unwrap(), 0.095));
    assert!(close(payload["box"]["y0"].as_f64().unwrap(), 0.195));
    assert!(close(payload["box"]["x1"].as_f64().unwrap(), 0.505));
    assert!(close(payload["box"]["y1"].as_f64().unwrap(), 0.305));

    let region_id = requests[0]["id"].as_i64().unwrap();
    assert!(plugins::resolve_request(
        region_id,
        true,
        r#"{"file_name":"hello-world.pdf"}"#
    ));
    let requests: Value = serde_json::from_str(&plugins::take_requests()).unwrap();
    let requests = requests.as_array().unwrap();
    assert_eq!(requests.len(), 1, "{requests:?}");
    assert_eq!(requests[0]["kind"], "canvas.add_pdf");
    assert_eq!(requests[0]["payload"]["file_name"], "hello-world.pdf");
    assert_eq!(requests[0]["payload"]["name"], "Hello World");
    assert_eq!(requests[0]["payload"]["pages"], serde_json::json!({"first": 0, "count": 1}));
    let add_id = requests[0]["id"].as_i64().unwrap();
    assert!(plugins::resolve_request(add_id, true, r#"{"embed_id":9}"#));

    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    let snippet = panels
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "pdf-snippet:pdf-snippet")
        .unwrap();
    let children = snippet["body"]["children"].as_array().unwrap();
    let list = children.iter().find(|node| node["type"] == "list").unwrap();
    let items = list["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["id"], "goto:9");
    assert_eq!(items[0]["title"], "Hello World");

    plugins::set_document(None);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn canvas_lua_api_captures_and_pastes_clip_blobs() {
    let _locked = lock_tests();
    let root = temp_root();
    write_package(
        &root,
        "cv",
        r#"{"id": "cv", "capabilities": ["canvas", "storage", "commands", "ui", "notifications"]}"#,
        Some(
            r#"
            canvelis.commands.register("cv.capture", "Capture", function()
                local blob = canvelis.canvas.capture_selection()
                canvelis.storage.package.set("capture_type", type(blob))
                if blob then
                    canvelis.storage.package.write_blob("clip", blob)
                    canvelis.storage.package.set("capture_len", #blob)
                end
            end)
            canvelis.commands.register("cv.paste", "Paste", function()
                local blob = canvelis.storage.package.read_blob("clip")
                canvelis.storage.package.set("paste_ok", canvelis.canvas.paste_clip_here(blob))
            end)
            canvelis.commands.register("cv.paste_bad", "Bad paste", function()
                canvelis.storage.package.set("bad_ok", canvelis.canvas.paste_clip_here("\0not\0clip"))
            end)
            canvelis.ui.panel({
                id = "state",
                render = function()
                    local function s(key)
                        return tostring(canvelis.storage.package.get(key))
                    end
                    local len = canvelis.storage.package.get("capture_len")
                    return {
                        type = "text",
                        text = s("capture_type") .. ":" .. tostring(len ~= nil and len > 0) .. ":" .. s("paste_ok") .. ":" .. s("bad_ok"),
                    }
                end,
            })
            "#,
        ),
    );
    let summary: Value = serde_json::from_str(&plugins::init(root.to_str().unwrap())).unwrap();
    assert_eq!(summary["packages"][0]["loaded"], true, "{summary}");

    use canvelis_core::api::{self, SelectMode, Tool};
    api::new_canvas();
    api::set_tool(Tool::Draw);
    api::pointer_down(1, 50.0, 50.0, None, 0);
    api::pointer_move(1, 150.0, 120.0, None, 1000);
    api::pointer_up(1, 2000);
    api::set_tool(Tool::Select);
    api::set_select_mode(SelectMode::Rectangle);
    api::pointer_down(2, 20.0, 20.0, None, 3000);
    api::pointer_move(2, 180.0, 160.0, None, 4000);
    api::pointer_up(2, 5000);
    assert!(api::selection_count() > 0);
    assert!(!api::can_paste());

    assert!(plugins::run_command("cv.capture"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "string:true:nil:nil");
    assert!(!api::can_paste(), "capture must not touch the clipboard");
    assert!(!plugins::take_canvas_edited(), "capture must not report an edit");
    let strokes_before = api::debug_session_stats().stroke_count;
    assert_eq!(strokes_before, 1);

    api::clear_selection();
    assert!(plugins::run_command("cv.paste"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "string:true:true:nil");
    assert!(!api::can_paste(), "paste must not touch the clipboard");
    assert_eq!(api::debug_session_stats().stroke_count, 2);
    assert_eq!(api::selection_count(), 1);
    assert!(plugins::take_canvas_edited(), "paste must report an edit");
    assert!(!plugins::take_canvas_edited(), "the edit flag is consumed once");

    assert!(plugins::run_command("cv.paste_bad"));
    let panels: Value = serde_json::from_str(&plugins::panels()).unwrap();
    assert_eq!(panels[0]["body"]["text"], "string:true:true:false");
    let notes: Vec<String> = serde_json::from_str(&plugins::take_notifications()).unwrap();
    assert!(notes.iter().any(|n| n.contains("canvas paste in package 'cv' failed")), "{notes:?}");
    assert_eq!(api::debug_session_stats().stroke_count, 2);
    assert!(!plugins::take_canvas_edited(), "a failed paste must not report an edit");

    let _ = fs::remove_dir_all(&root);
}
