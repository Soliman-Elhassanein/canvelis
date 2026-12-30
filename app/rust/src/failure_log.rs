use sha2::{Digest, Sha256};
use std::backtrace::Backtrace;
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::panic::{self, PanicHookInfo};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, TryLockError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const LIMIT: usize = 1 << 20;
const KEPT_WHEN_FULL: usize = LIMIT / 2;
const REPEAT_AFTER: Duration = Duration::from_secs(60);
const MOST_FRAMES: usize = 100;
const LONGEST_FRAME: usize = 200;
const LOCK_TRIES: usize = 100;
const LOCK_PAUSE: Duration = Duration::from_millis(10);

struct Recent {
    failures: BTreeMap<String, Instant>,
    history: Vec<(PathBuf, String)>,
}

fn turn() -> Option<MutexGuard<'static, Recent>> {
    static RECENT: Mutex<Recent> = Mutex::new(Recent { failures: BTreeMap::new(), history: Vec::new() });
    for _ in 0..LOCK_TRIES {
        match RECENT.try_lock() {
            Ok(recent) => return Some(recent),
            Err(TryLockError::Poisoned(poisoned)) => return Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => std::thread::sleep(LOCK_PAUSE),
        }
    }
    None
}

pub(crate) fn write(path: &Path, head: &str, body: &str) {
    let Some(mut recent) = turn() else { return };
    if body.starts_with("Live ") {
        if recent.history.len() == 3 {
            recent.history.remove(0);
        }
        recent.history.push((path.to_owned(), body.to_owned()));
        let _ = append(path, &format!("{head}\n{body}\n\n"));
        return;
    }
    recent.failures.retain(|_, written| written.elapsed() < REPEAT_AFTER);
    let key = body.split_once("\nLive ").map_or(body, |(failure, _)| failure);
    if recent.failures.contains_key(key) {
        return;
    }
    let mut entry = format!("{head}\n{body}");
    if body.starts_with("Rust panic") {
        for (source, summary) in &recent.history {
            if source == path {
                entry.push('\n');
                entry.push_str(summary);
            }
        }
    }
    entry.push_str("\n\n");
    if append(path, &entry).is_ok() {
        recent.failures.insert(key.to_owned(), Instant::now());
    }
}

fn append(path: &Path, entry: &str) -> io::Result<()> {
    if let Some(folder) = path.parent() {
        fs::create_dir_all(folder)?;
    }
    let size = fs::metadata(path).map_or(0, |found| found.len() as usize);
    if entry.len() > LIMIT {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    if size > LIMIT - entry.len() {
        drop_oldest(path, KEPT_WHEN_FULL.min(LIMIT - entry.len()))?;
    }
    OpenOptions::new().create(true).append(true).open(path)?.write_all(entry.as_bytes())
}

fn drop_oldest(path: &Path, keep: usize) -> io::Result<()> {
    let log = fs::read(path)?;
    let from = log.len().saturating_sub(keep);
    let start = log[from..].windows(2).position(|pair| pair == b"\n\n").map_or(log.len(), |at| from + at + 2);
    let spare = path.with_extension(format!("{}.tmp", std::process::id()));
    let replaced = fs::write(&spare, &log[start..]).and_then(|()| fs::rename(&spare, path));
    if replaced.is_err() {
        let _ = fs::remove_file(&spare);
    }
    replaced
}

pub(crate) fn log_panics(path: PathBuf, about: String) {
    let before = panic::take_hook();
    panic::set_hook(Box::new(move |info| {
        let since = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let body = if about.ends_with(" [redacted-v2]") {
            let mut body = String::from("Rust panic");
            if let Some(at) = info.location() {
                let digest = Sha256::digest(source_file(at.file()).as_bytes());
                let id: String = digest[..6].iter().map(|byte| format!("{byte:02x}")).collect();
                body.push_str(&format!("\n#0 (app:{id}:{}:{})", at.line(), at.column()));
            }
            body
        } else {
            describe(info)
        };
        write(&path, &format!("{} {about}", utc(since.as_secs())), &body);
        before(info);
    }));
}

fn describe(info: &PanicHookInfo) -> String {
    let place = info.location().map(|at| format!(" at {}:{}:{}", source_file(at.file()), at.line(), at.column()));
    let literal = info.payload().downcast_ref::<&'static str>().map(|text| format!(": {}", text.replace('\n', " ")));
    let mut body = format!("Rust panic{}{}", place.unwrap_or_default(), literal.unwrap_or_default());
    let trace = Backtrace::force_capture().to_string();
    for frame in trace.lines().filter(|line| !line.trim_start().starts_with("at ")).take(MOST_FRAMES) {
        body.push('\n');
        body.extend(frame.chars().take(LONGEST_FRAME));
    }
    body
}

fn source_file(file: &str) -> String {
    let file = file.replace('\\', "/");
    match file.rsplit_once("/src/") {
        Some((folders, inner)) => format!("{}/src/{inner}", folders.rsplit('/').next().unwrap_or_default()),
        None if file.starts_with("src/") => file,
        None => file.rsplit('/').next().unwrap_or_default().to_owned(),
    }
}

fn utc(seconds: u64) -> String {
    let (days, time) = (seconds / 86_400 + 719_468, seconds % 86_400);
    let (era, day) = (days / 146_097, days % 146_097);
    let year = (day - day / 1_460 + day / 36_524 - day / 146_096) / 365;
    let day = day - (365 * year + year / 4 - year / 100);
    let shifted = (5 * day + 2) / 153;
    let month = if shifted < 10 { shifted + 3 } else { shifted - 9 };
    format!(
        "{:04}-{month:02}-{:02}T{:02}:{:02}:{:02}Z",
        year + era * 400 + u64::from(month <= 2),
        day - (153 * shifted + 2) / 5 + 1,
        time / 3_600,
        time / 60 % 60,
        time % 60,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("canvelis-failure-log-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        fs::create_dir_all(&folder).unwrap();
        folder
    }

    #[test]
    fn a_full_log_drops_its_oldest_entries_and_stays_within_the_limit() {
        let folder = folder("limit");
        let path = folder.join("failures.log");
        let filler = "x".repeat(990);
        for entry in 0..2_500 {
            append(&path, &format!("entry {entry}\n{filler}\n\n")).unwrap();
            assert!(fs::metadata(&path).unwrap().len() <= 1 << 20, "over the limit after entry {entry}");
        }
        let log = fs::read_to_string(&path).unwrap();
        let entries: Vec<&str> = log.split_terminator("\n\n").collect();
        let first: usize = entries[0].lines().next().unwrap().strip_prefix("entry ").unwrap().parse().unwrap();
        assert!(first > 0 && entries.len() >= 490, "{first} {}", entries.len());
        for (at, entry) in entries.iter().enumerate() {
            assert_eq!(*entry, format!("entry {}\n{filler}", first + at));
        }
        assert_eq!(first + entries.len(), 2_500);
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 1, "no spare file stays behind");
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn a_large_entry_cannot_push_the_rotated_log_past_one_mib() {
        let folder = folder("large");
        let path = folder.join("failures.log");
        append(&path, &"old\n\n".repeat(190_000)).unwrap();
        append(&path, &"x".repeat(800_000)).unwrap();
        assert!(fs::metadata(&path).unwrap().len() <= 1 << 20);
        assert!(fs::read_to_string(&path).unwrap().ends_with(&"x".repeat(800_000)));
        assert!(append(&path, &"x".repeat((1 << 20) + 1)).is_err());
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn failures_from_many_threads_stay_whole_even_while_the_log_is_cut() {
        let folder = folder("threads");
        let path = folder.join("failures.log");
        append(&path, &format!("{}\n\n", "old\n".repeat(249_000).trim_end())).unwrap();
        std::thread::scope(|scope| {
            for thread in 0..8 {
                let path = &path;
                scope.spawn(move || {
                    for entry in 0..50 {
                        write(path, "head", &format!("{thread} {entry} {}", "y".repeat(500)));
                    }
                });
            }
        });
        let log = fs::read_to_string(&path).unwrap();
        let mut found: Vec<&str> = log.split_terminator("\n\n").filter(|entry| entry.starts_with("head")).collect();
        found.sort();
        found.dedup();
        assert_eq!(found.len(), 400);
        assert!(found.iter().all(|entry| entry.ends_with(&"y".repeat(500))));
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn the_same_failure_over_and_over_is_written_once_a_minute() {
        let folder = folder("repeat");
        let path = folder.join("failures.log");
        write(&path, "first", "the cause");
        for _ in 0..1_000 {
            write(&path, "later", "every frame after it");
        }
        assert_eq!(fs::read_to_string(&path).unwrap(), "first\nthe cause\n\nlater\nevery frame after it\n\n");
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn panics_retain_recent_live_entries_without_bypassing_repeat_suppression() {
        let folder = folder("timings");
        let path = folder.join("failures.log");
        for i in 1..=4 {
            write(&path, "time", &format!("Live {i}"));
        }
        write(&path, "panic", "Rust panic at example");
        write(&path, "time", "Live 5");
        write(&path, "again", "Rust panic at example");
        let log = fs::read_to_string(&path).unwrap();
        assert!(log.contains("panic\nRust panic at example\nLive 2\nLive 3\nLive 4\n\n"));
        assert!(!log.contains("again"));
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn a_log_that_cannot_be_written_is_left_alone() {
        let folder = folder("broken");
        fs::write(folder.join("file"), "").unwrap();
        write(&folder.join("file/failures.log"), "head", "the folder is a file");
        fs::create_dir(folder.join("failures.log")).unwrap();
        write(&folder.join("failures.log"), "head", "the log is a folder");
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 2);
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn source_files_lose_the_folders_they_were_built_in() {
        for (file, kept) in [
            ("src/api.rs", "src/api.rs"),
            ("crates/canvas_editor/src/tools/pen.rs", "canvas_editor/src/tools/pen.rs"),
            ("/home/Jane Doe/.cargo/registry/src/index-1/wgpu-29.0/src/lib.rs", "wgpu-29.0/src/lib.rs"),
            (r"C:\Users\Jane Doe\.cargo\registry\src\index-1\wgpu-29.0\src\lib.rs", "wgpu-29.0/src/lib.rs"),
            ("/home/سليمان/build.rs", "build.rs"),
        ] {
            assert_eq!(source_file(file), kept);
        }
    }

    #[test]
    fn times_are_written_as_utc_dates() {
        for (seconds, date) in [
            (0, "1970-01-01T00:00:00Z"),
            (951_827_696, "2000-02-29T12:34:56Z"),
            (1_798_761_599, "2026-12-31T23:59:59Z"),
            (4_107_542_400, "2100-03-01T00:00:00Z"),
        ] {
            assert_eq!(utc(seconds), date);
        }
    }
}
