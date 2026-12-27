use std::{path::Path, process::Command};

#[test]
fn rerouting_keeps_capture_and_interruption_preserves_queued_samples() {
    let out = Path::new(env!("OUT_DIR"));
    let binary = out.join("notifications").with_extension(std::env::consts::EXE_EXTENSION);
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let source = root.join("tests/notifications.c");
    let include = root.join("../../../vendor/miniaudio");
    let mut build = if cfg!(target_env = "msvc") {
        let mut cl = Command::new("cl");
        cl.args(["/std:c11", "/I"]).arg(include).arg(source).arg("/Fe:notifications.exe");
        cl
    } else {
        let mut cc = Command::new("cc");
        cc.arg("-I").arg(include).arg(source).arg("-o").arg(&binary);
        if cfg!(unix) {
            cc.args(["-pthread", "-lm", "-ldl"]);
        }
        cc
    };
    assert!(build.current_dir(out).status().unwrap().success());
    assert!(Command::new(binary).status().unwrap().success());
}
