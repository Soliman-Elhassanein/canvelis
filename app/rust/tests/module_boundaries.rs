use std::fs;
use std::path::{Path, PathBuf};

const ROOT: &str = "canvelis_core";

const TABLE: &[(&str, &[&str], &[&str])] = &[
    ("canvas_audio", &[], &[]),
    ("canvas_extensions", &[], &["mlua", "serde", "serde_json"]),
    ("canvas_model", &[], &["num-bigint", "num-traits", "sha2"]),
    ("canvas_format", &["canvas_model"], &[]),
    ("canvas_editor", &["canvas_model"], &[]),
    ("canvas_render", &["canvas_model"], &[]),
    ("canvas_mesh", &["canvas_model", "canvas_render"], &[]),
    ("canvas_export", &["canvas_model", "canvas_format"], &["harfrust", "jpeg-encoder", "skrifa"]),
    ("canvas_vello", &[], &[
        "vello_cpu", "vello_gpu", "wgpu", "pollster", "ash",
        "objc2", "objc2-core-foundation", "objc2-io-surface", "objc2-metal",
        "windows", "windows-core",
    ]),
];

const PURE: &[&str] = &["canvas_extensions", "canvas_model", "canvas_format", "canvas_editor", "canvas_render"];
const PURE_TOKENS: &[&str] = &["std::fs", "std::net", "std::thread", "std::process", "flutter_rust_bridge"];
const UNGUARDED: &[&str] = &["canvas_model", "canvas_format"];
const GUARD_TOKENS: &[&str] = &["Mutex", "RwLock"];

const EDITOR: &str = "crates/canvas_editor/src";
const FEATURES: &[(&str, &str)] = &[
    ("embeds/", "embeds"),
    ("tools/eraser.rs", "eraser"),
    ("tools/pen.rs", "pen"),
    ("tools/select.rs", "select"),
];
const KIND_FREE: &str = "embeds/placing.rs";
const KIND_WORDS: &[&str] = &["EmbedContent", "asset", "asset_id", "images", "pdf"];

fn allowed(krate: &str) -> Option<(&'static [&'static str], &'static [&'static str])> {
    TABLE.iter().find(|(name, ..)| *name == krate).map(|(_, inner, outer)| (*inner, *outer))
}

fn homes(dep: &str) -> Vec<&'static str> {
    let mut homes: Vec<&str> = TABLE
        .iter()
        .filter(|(_, inner, outer)| inner.contains(&dep) || outer.contains(&dep))
        .map(|(name, ..)| *name)
        .collect();
    homes.push(ROOT);
    homes
}

fn dependencies(manifest: &str) -> Vec<(String, usize)> {
    let mut deps = Vec::new();
    let mut in_table = false;
    for (i, raw) in manifest.lines().enumerate() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if let Some(header) = line.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
            let header = header.trim();
            in_table = header == "dependencies" || (header.starts_with("target.") && header.ends_with(".dependencies"));
            if let Some(name) = header.strip_prefix("dependencies.") {
                deps.push((name.trim().to_string(), i + 1));
            }
            continue;
        }
        if !in_table || line.is_empty() {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else { continue };
        let key = key.trim().split('.').next().unwrap_or("").trim().trim_matches('"');
        let renamed = value.split_once("package").and_then(|(_, rest)| rest.split('"').nth(1));
        deps.push((renamed.unwrap_or(key).to_string(), i + 1));
    }
    deps
}

fn edge_errors(krate: &str, manifest_path: &str, manifest: &str) -> Vec<String> {
    let Some((inner, outer)) = allowed(krate) else {
        return vec![format!(
            "{manifest_path}: crate `{krate}` is not in the module boundary table; add its row before adding the crate"
        )];
    };
    let workspace: Vec<&str> = TABLE.iter().map(|(name, ..)| *name).chain([ROOT]).collect();
    dependencies(manifest)
        .into_iter()
        .filter(|(dep, _)| {
            let dep = dep.as_str();
            if workspace.contains(&dep) { !inner.contains(&dep) } else { !outer.contains(&dep) }
        })
        .map(|(dep, line)| {
            format!(
                "{manifest_path}:{line}: forbidden edge `{krate} -> {dep}`; `{krate}` may depend on {:?} (workspace) and {:?} (external). Code that needs `{dep}` belongs in one of {:?}",
                inner,
                outer,
                homes(&dep),
            )
        })
        .collect()
}

fn source_errors(krate: &str, file: &str, source: &str) -> Vec<String> {
    let mut tokens: Vec<&str> = Vec::new();
    if PURE.contains(&krate) {
        tokens.extend(PURE_TOKENS);
    }
    if UNGUARDED.contains(&krate) {
        tokens.extend(GUARD_TOKENS);
    }
    let mut errors = Vec::new();
    let mut depth = 0;
    for (i, raw) in source.lines().enumerate() {
        let code = raw.split("//").next().unwrap_or("");
        let grouped = std_group(code, &mut depth);
        for token in &tokens {
            let named = token.strip_prefix("std::").is_some_and(|m| grouped.iter().any(|g| g == m));
            if code.contains(token) || named {
                errors.push(format!(
                    "{file}:{}: `{krate}` uses forbidden `{token}`; files, network, threads, processes, the bridge and locks belong in `{ROOT}`",
                    i + 1
                ));
            }
        }
    }
    errors
}

fn std_group(code: &str, depth: &mut usize) -> Vec<String> {
    let members = if *depth > 0 {
        code
    } else if let Some((_, rest)) = code.split_once("std::{") {
        *depth = 1;
        rest
    } else {
        return Vec::new();
    };
    *depth = (*depth + members.matches('{').count()).saturating_sub(members.matches('}').count());
    members.split([',', '{', '}']).map(|part| part.trim().split("::").next().unwrap_or("").to_string()).collect()
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            rust_files(&path, out);
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
}

fn workspace_crates() -> Vec<(String, PathBuf)> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("crates");
    let mut crates: Vec<(String, PathBuf)> = match fs::read_dir(&dir) {
        Ok(entries) => entries
            .flatten()
            .filter(|e| e.path().join("Cargo.toml").is_file())
            .map(|e| (e.file_name().to_string_lossy().into_owned(), e.path()))
            .collect(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(err) => panic!("cannot list {}: {err}", dir.display()),
    };
    crates.sort();
    crates
}

fn words(code: &str) -> impl Iterator<Item = &str> {
    code.split(|c: char| !c.is_alphanumeric() && c != '_').filter(|word| !word.is_empty())
}

fn feature_errors(file: &str, source: &str) -> Vec<String> {
    let mut errors = Vec::new();
    let own = FEATURES.iter().find(|(place, _)| file.starts_with(place)).map(|(_, state)| *state);
    if own.is_none() && file.starts_with("tools/") && file != "tools/mod.rs" {
        errors.push(format!("{file}: this tool is not in the feature table; add its row with the state it owns"));
    }
    let mut in_state = false;
    for (i, line) in source.lines().enumerate() {
        let mut fail = |rule: String| errors.push(format!("{file}:{}: {rule}", i + 1));
        if line.starts_with("pub struct ") && line.contains("State {") {
            in_state = true;
        } else if line.starts_with('}') {
            in_state = false;
        } else if in_state && line.trim_start().starts_with("pub") {
            fail("live state fields stay private; add a method that says what the caller needs".into());
        }
        if file == KIND_FREE {
            if let Some(word) = words(line).find(|word| KIND_WORDS.contains(word)) {
                fail(format!("`{word}` belongs to one kind of embed; moving, pinning and layers work the same for every kind"));
            }
        }
        let Some(own) = own else { continue };
        if words(line).any(|word| word == "Interaction") {
            fail(format!("a feature reaches only its own state, `interaction.{own}`, never the whole `Interaction`"));
        }
        for (_, other) in FEATURES.iter().filter(|(_, state)| *state != own) {
            let paths = [format!("interaction.{other}"), format!("tools::{other}"), format!("super::{other}")];
            if paths.iter().any(|path| line.match_indices(path.as_str()).any(|(at, _)| {
                !line[at + path.len()..].starts_with(|c: char| c.is_alphanumeric() || c == '_')
            })) {
                fail(format!("`{own}` reaches into the live state of `{other}`; call a `Session` method that `{other}` provides"));
            }
        }
    }
    errors
}

#[test]
fn editor_features_keep_to_their_own_live_state() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join(EDITOR);
    let mut files = Vec::new();
    rust_files(&root, &mut files);
    let names: Vec<String> =
        files.iter().map(|file| file.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/")).collect();
    for (place, _) in FEATURES {
        assert!(names.iter().any(|name| name.starts_with(place)), "no file at {place}");
    }
    assert!(names.iter().any(|name| name == KIND_FREE), "no file at {KIND_FREE}");
    let errors: Vec<String> = files.iter().zip(&names)
        .flat_map(|(file, name)| feature_errors(name, &fs::read_to_string(file).unwrap()))
        .collect();
    assert!(errors.is_empty(), "feature boundaries broken:\n{}", errors.join("\n"));
}

#[test]
fn reaching_into_another_feature_fails_naming_both() {
    let source = "self.interaction.eraser.gesture = None;\nself.interaction.select.reset();\nself.interaction.selection();\n";
    let errors = feature_errors("tools/eraser.rs", source);
    assert_eq!(errors.len(), 1, "{errors:?}");
    assert!(errors[0].starts_with("tools/eraser.rs:2: `eraser` reaches into the live state of `select`"), "{}", errors[0]);
    assert_eq!(feature_errors("embeds/clips.rs", source).len(), 2);
    assert_eq!(feature_errors("tools/pen.rs", "let Interaction { eraser, .. } = &self.interaction;\n").len(), 1);
    assert_eq!(feature_errors("tools/pen.rs", "use super::eraser::EraserState;\n").len(), 1);
    assert!(feature_errors("session.rs", source).is_empty(), "the core may ask every feature");
}

#[test]
fn open_state_fields_new_tools_and_kinds_in_shared_moving_code_fail() {
    let state = "pub struct PenState {\n    stroke: u8,\n    pub page: u64,\n}\npub struct Tools {\n    pub tool: u8,\n}\n";
    let errors = feature_errors("tools/pen.rs", state);
    assert_eq!(errors.len(), 1, "{errors:?}");
    assert!(errors[0].starts_with("tools/pen.rs:3: live state fields stay private"), "{}", errors[0]);
    assert!(feature_errors("tools/ruler.rs", "")[0].contains("not in the feature table"));
    let kinds = "let EmbedContent::Image { asset_id } = e.content;\nlet place = &e.place;\n";
    assert_eq!(feature_errors(KIND_FREE, kinds).len(), 1);
    assert!(feature_errors("embeds/mod.rs", kinds).is_empty());
}

#[test]
fn workspace_crates_follow_the_boundary_table() {
    let mut errors = Vec::new();
    for (name, dir) in workspace_crates() {
        let path = dir.join("Cargo.toml");
        let manifest = fs::read_to_string(&path).unwrap();
        errors.extend(edge_errors(&name, &path.display().to_string(), &manifest));
    }
    assert!(errors.is_empty(), "module boundaries broken:\n{}", errors.join("\n"));
}

#[test]
fn inner_crates_keep_files_threads_bridge_and_locks_out() {
    let mut errors = Vec::new();
    for (name, dir) in workspace_crates() {
        let mut files = Vec::new();
        rust_files(&dir.join("src"), &mut files);
        for file in files {
            let source = fs::read_to_string(&file).unwrap();
            errors.extend(source_errors(&name, &file.display().to_string(), &source));
        }
    }
    assert!(errors.is_empty(), "module boundaries broken:\n{}", errors.join("\n"));
}

#[test]
fn only_the_shared_start_makes_gpu_instances() {
    let mut files = Vec::new();
    rust_files(Path::new("crates/canvas_vello/src"), &mut files);
    let making: Vec<_> = files
        .iter()
        .filter(|file| {
            let source = fs::read_to_string(file).unwrap();
            source.contains("Instance::new(") || source.contains("Instance::default(")
        })
        .map(|file| file.file_name().unwrap())
        .collect();
    assert_eq!(making, ["instance.rs"], "start the GPU through `instance::start`; two starts at once crash the Vulkan loader");
}

#[test]
fn a_forbidden_edge_fails_naming_both_crates_and_the_home() {
    let manifest = "[package]\nname = \"canvas_editor\"\n\n[dependencies]\ncanvas_model = { path = \"../canvas_model\" }\ncanvas_mesh = { path = \"../canvas_mesh\" }\n";
    let errors = edge_errors("canvas_editor", "crates/canvas_editor/Cargo.toml", manifest);
    assert_eq!(errors.len(), 1, "{errors:?}");
    assert!(errors[0].starts_with("crates/canvas_editor/Cargo.toml:6: forbidden edge `canvas_editor -> canvas_mesh`"), "{}", errors[0]);
    assert!(errors[0].contains(&format!("{:?}", ["canvelis_core"])), "{}", errors[0]);
}

#[test]
fn renamed_target_and_table_dependencies_are_edges_too() {
    let manifest = "[dependencies]\nmesh = { package = \"canvas_mesh\", path = \"../canvas_mesh\" }\n\n[dependencies.canvelis_core]\npath = \"../..\"\n\n[target.'cfg(unix)'.dependencies]\nlibc = \"0.2\"\n\n[dev-dependencies]\ncanvas_mesh = { path = \"../canvas_mesh\" }\n";
    let found: Vec<String> = dependencies(manifest).into_iter().map(|(dep, _)| dep).collect();
    assert_eq!(found, ["canvas_mesh", "canvelis_core", "libc"]);
    let errors = edge_errors("canvas_render", "Cargo.toml", manifest);
    assert_eq!(errors.len(), 3, "{errors:?}");
    assert!(errors[1].contains("`canvas_render -> canvelis_core`"), "{}", errors[1]);
}

#[test]
fn allowed_edges_and_an_unknown_crate() {
    let manifest = "[dependencies]\ncanvas_model = { path = \"../canvas_model\" }\ncanvas_format.path = \"../canvas_format\"\njpeg-encoder = \"=0.6.1\"\n";
    assert!(edge_errors("canvas_export", "Cargo.toml", manifest).is_empty());
    let errors = edge_errors("canvas_unknown", "crates/canvas_unknown/Cargo.toml", "");
    assert!(errors[0].contains("`canvas_unknown` is not in the module boundary table"), "{errors:?}");
}

#[test]
fn a_forbidden_token_fails_naming_file_line_and_home() {
    let source = "use std::sync::Arc;\n// std::fs in a comment is fine\nuse std::{collections::HashMap, fs};\nstatic LOCK: std::sync::Mutex<u8> = std::sync::Mutex::new(0);\nuse std::{\n    sync::{atomic::AtomicU8, Arc},\n    thread,\n};\nfn net() {}\n";
    let errors = source_errors("canvas_model", "crates/canvas_model/src/lib.rs", source);
    assert_eq!(errors.len(), 3, "{errors:?}");
    assert!(errors[2].starts_with("crates/canvas_model/src/lib.rs:7: `canvas_model` uses forbidden `std::thread`"), "{}", errors[2]);
    assert!(errors[0].starts_with("crates/canvas_model/src/lib.rs:3: `canvas_model` uses forbidden `std::fs`"), "{}", errors[0]);
    assert!(errors[1].starts_with("crates/canvas_model/src/lib.rs:4: `canvas_model` uses forbidden `Mutex`"), "{}", errors[1]);
    assert!(errors[1].ends_with("belong in `canvelis_core`"), "{}", errors[1]);
    assert_eq!(source_errors("canvas_editor", "x.rs", source).len(), 2, "the editor may hold locks");
    assert!(source_errors("canvas_mesh", "x.rs", source).is_empty(), "the mesh producer is not scanned");
}

#[test]
fn extensions_can_only_request_host_operations() {
    let manifest = "[dependencies]\ncanvas_model = {}\ncanvas_editor = {}\nflutter_rust_bridge = {}";
    assert_eq!(edge_errors("canvas_extensions", "Cargo.toml", manifest).len(), 3);
    assert_eq!(source_errors("canvas_extensions", "lib.rs", "use std::{fs, net, process};").len(), 3);
}
