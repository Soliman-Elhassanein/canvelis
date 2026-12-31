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
