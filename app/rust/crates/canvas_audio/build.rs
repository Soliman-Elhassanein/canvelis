fn main() {
    let vendor = "../../../vendor/miniaudio";
    println!("cargo:rerun-if-changed={vendor}/miniaudio.h");
    println!("cargo:rerun-if-changed=device.c");
    let mut device = cc::Build::new();
    let mut build = cc::Build::new();
    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap();
    if os == "ios" || os == "macos" {
        device.define("MA_NO_RUNTIME_LINKING", None);
        if os == "ios" {
            device.flag("-x").flag("objective-c");
        }
        for framework in ["CoreFoundation", "CoreAudio", "AudioToolbox", "AVFoundation"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
    if os == "android" {
        println!("cargo:rustc-link-lib=dl");
        build.define("HAVE_ALLOCA_H", None);
    }
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        for lib in [&mut device, &mut build] {
            lib.flag("/std:c11").define("_CRT_SECURE_NO_WARNINGS", None);
        }
    }
    device.include(vendor).file("device.c").compile("canvelis_audio");

    let opus = std::path::Path::new("../../../vendor/opus");
    let ogg = "../../../vendor/ogg";
    println!("cargo:rerun-if-changed={ogg}");
    println!("cargo:rerun-if-changed=codec.c");
    build.define("OPUS_BUILD", None).define("USE_ALLOCA", None);
    for dir in ["include", "celt", "silk", "silk/float", "src"] {
        let path = opus.join(dir);
        println!("cargo:rerun-if-changed={}", path.display());
        build.include(&path);
        let mut files: Vec<_> = path.read_dir().unwrap().map(|entry| entry.unwrap().path())
            .filter(|p| p.extension().is_some_and(|ext| ext == "c")).collect();
        files.sort();
        build.files(files);
    }
    build.include(format!("{ogg}/include")).file(format!("{ogg}/src/framing.c"))
        .file("codec.c").compile("canvelis_codec");
}
