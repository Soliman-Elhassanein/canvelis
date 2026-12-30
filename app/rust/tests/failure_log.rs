use std::fs;
use std::process::Command;

use canvelis_core::api::{log_panics, write_failure};

const CHILD: &str = "CANVELIS_FAILURE_LOG_CHILD";

extern "C" fn ends_the_process() {
    panic!("could not draw {}", std::env::var(CHILD).unwrap());
}

#[test]
fn a_panic_that_kills_the_app_is_in_the_log_without_its_message() {
    if let Ok(path) = std::env::var(CHILD) {
        log_panics(path, "1.2.3 linux".into());
        let _ = std::thread::spawn(|| panic!("words from the code")).join();
        ends_the_process();
        return;
    }
    let folder = std::env::temp_dir().join(format!("canvelis-panic-{}", std::process::id()));
    let path = folder.join("Jane Doe/رسم سري.cnvl");
    let child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "a_panic_that_kills_the_app_is_in_the_log_without_its_message"])
        .env(CHILD, &path)
        .output()
        .unwrap();
    assert!(!child.status.success());
    assert_eq!(child.status.code(), None, "the child is ended by the abort, not by a failed test");
    write_failure(path.to_str().unwrap().into(), "after a restart".into(), "next".into());

    let log = fs::read_to_string(&path).unwrap();
    let entries: Vec<&str> = log.split_terminator("\n\n").collect();
    assert!(entries[0].contains("Z 1.2.3 linux\nRust panic at failure_log.rs:"), "{log}");
    assert!(entries[0].contains(": words from the code\n"), "{log}");
    assert!(entries[1].contains("Z 1.2.3 linux\nRust panic at failure_log.rs:9:5\n"), "{log}");
    assert!(entries[1].contains("ends_the_process"), "the stack trace names the function: {log}");
    assert_eq!(*entries.last().unwrap(), "after a restart\nnext");
    for private in ["Jane", "رسم", "cnvl", "could not draw", "/home", "/rustc"] {
        assert!(!log.contains(private), "{private} is in {log}");
    }
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn tagged_panic_reports_keep_only_the_hashed_location() {
    if let Ok(path) = std::env::var(CHILD) {
        log_panics(path, "1.2.3 linux [redacted-v2]".into());
        let _ = std::thread::spawn(|| panic!("unreviewed literal")).join();
        return;
    }
    let path = std::env::temp_dir().join(format!("canvelis-tagged-{}.log", std::process::id()));
    let child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "tagged_panic_reports_keep_only_the_hashed_location"])
        .env(CHILD, &path)
        .output()
        .unwrap();
    assert!(child.status.success());
    let log = fs::read_to_string(&path).unwrap();
    assert!(log.contains("[redacted-v2]\nRust panic\n#0 (app:"));
    assert!(!log.contains("unreviewed literal"));
    assert!(!log.contains("failure_log.rs"));
    fs::remove_file(path).unwrap();
}
