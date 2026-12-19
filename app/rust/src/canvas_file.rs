#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileStamp {
    pub dev: u64,
    pub ino: u64,
    pub size: u64,
    pub mtime_sec: i64,
    pub mtime_nsec: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CanvasHandle {
    pub path: String,
    pub stamp: FileStamp,
    pub mode: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OpenedCanvas {
    pub bytes: Vec<u8>,
    pub handle: CanvasHandle,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OpenError {
    NotFound,
    Denied,
    Other(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CreateError {
    Exists,
    Unsupported,
    Failed(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SaveOutcome {
    Saved(CanvasHandle),
    Gone,
    Replaced,
    Modified,
    ReadOnly,
    Conflict,
    Unsupported,
    Failed(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RenameError {
    Taken,
    Invalid,
    Unsupported,
    Failed(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MovePathError {
    Exists,
    NotFound,
    Unsupported,
    Failed(String),
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::collections::HashSet;
    use std::ffi::CString;
    use std::fs::{self, File, OpenOptions};
    use std::io::{self, Read, Write};
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    use std::os::unix::io::AsRawFd;
    use std::path::{Path, PathBuf};
    use std::sync::{Mutex, OnceLock};

    fn active_tokens() -> &'static Mutex<HashSet<String>> {
        static ACTIVE: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
        ACTIVE.get_or_init(|| Mutex::new(HashSet::new()))
    }

    struct ActiveTokenGuard(String);

    impl ActiveTokenGuard {
        fn enter(token: &str) -> Self {
            active_tokens()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(token.to_string());
            Self(token.to_string())
        }
    }

    impl Drop for ActiveTokenGuard {
        fn drop(&mut self) {
            active_tokens()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&self.0);
        }
    }

    fn is_token_active(token: &str) -> bool {
        active_tokens()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(token)
    }

    const RENAME_NOREPLACE: u32 = 1;
    const RENAME_EXCHANGE: u32 = 2;

    #[derive(Clone, Copy)]
    pub(super) struct Caps {
        pub(super) exchange: bool,
        pub(super) noreplace: bool,
        pub(super) link: bool,
    }

    impl Default for Caps {
        fn default() -> Self {
            Self { exchange: true, noreplace: true, link: true }
        }
    }

    #[derive(Clone, Copy, PartialEq, Eq)]
    pub(super) enum SavePoint {
        Journaled,
        Exchanged,
        BeforeRollback,
        Aside,
        MovedIn,
    }

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub(super) enum SaveMechanism {
        Exchange,
        TwoStepNoreplace,
        TwoStepLink,
    }

    #[derive(Debug)]
    pub(super) enum MoveResult {
        Ok,
        Exists,
        NotFound,
        Unsupported,
        Failed(String),
    }

    struct JournalEntry {
        token: String,
        target: String,
        new_path: String,
        old_path: String,
        old_id: Option<(u64, u64)>,
        new_id: (u64, u64),
        conflict: bool,
    }

    fn path_cstring(path: &Path) -> Result<CString, i32> {
        CString::new(path.as_os_str().as_bytes()).map_err(|_| libc::EINVAL)
    }

    fn renameat2(a: &Path, b: &Path, flags: u32, caps: Caps) -> Result<(), i32> {
        if (flags == RENAME_EXCHANGE && !caps.exchange) || (flags == RENAME_NOREPLACE && !caps.noreplace) {
            return Err(libc::EINVAL);
        }
        let ca = path_cstring(a)?;
        let cb = path_cstring(b)?;
        let rc = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                libc::AT_FDCWD,
                ca.as_ptr(),
                libc::AT_FDCWD,
                cb.as_ptr(),
                flags as libc::c_uint,
            )
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error().raw_os_error().unwrap_or(libc::EIO))
        }
    }

    fn plain_rename(a: &Path, b: &Path) -> io::Result<()> {
        let ca = CString::new(a.as_os_str().as_bytes())
            .map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
        let cb = CString::new(b.as_os_str().as_bytes())
            .map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
        let rc = unsafe { libc::rename(ca.as_ptr(), cb.as_ptr()) };
        if rc == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    fn is_unsupported_link_errno(code: i32) -> bool {
        matches!(
            code,
            libc::EPERM | libc::EOPNOTSUPP | libc::EMLINK | libc::EXDEV | libc::ENOSYS
        )
    }

    pub(super) fn move_noreplace(a: &Path, b: &Path, caps: Caps) -> (MoveResult, Option<SaveMechanism>) {
        match renameat2(a, b, RENAME_NOREPLACE, caps) {
            Ok(()) => return (MoveResult::Ok, Some(SaveMechanism::TwoStepNoreplace)),
            Err(libc::EEXIST) => return (MoveResult::Exists, None),
            Err(libc::ENOENT) => return (MoveResult::NotFound, None),
            Err(libc::EINVAL | libc::ENOSYS) => {}
            Err(code) => return (MoveResult::Failed(io::Error::from_raw_os_error(code).to_string()), None),
        }
        if !caps.link {
            return (MoveResult::Unsupported, None);
        }
        match fs::hard_link(a, b) {
            Ok(()) => {
                if let Err(err) = fs::remove_file(a) {
                    let _ = fs::remove_file(b);
                    return (MoveResult::Failed(err.to_string()), None);
                }
                (MoveResult::Ok, Some(SaveMechanism::TwoStepLink))
            }
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => (MoveResult::Exists, None),
            Err(err) if err.kind() == io::ErrorKind::NotFound => (MoveResult::NotFound, None),
            Err(err) if err.raw_os_error().is_some_and(is_unsupported_link_errno) => {
                (MoveResult::Unsupported, None)
            }
            Err(err) => (MoveResult::Failed(err.to_string()), None),
        }
    }

    fn random_token() -> io::Result<String> {
        let mut raw = [0u8; 8];
        let mut urandom = File::open("/dev/urandom")?;
        urandom.read_exact(&mut raw)?;
        let mut out = String::with_capacity(16);
        for byte in raw {
            out.push_str(&format!("{byte:02x}"));
        }
        Ok(out)
    }

    fn stamp_from_meta(meta: &fs::Metadata) -> (FileStamp, u32) {
        (
            FileStamp {
                dev: meta.dev(),
                ino: meta.ino(),
                size: meta.size(),
                mtime_sec: meta.mtime(),
                mtime_nsec: meta.mtime_nsec(),
            },
            meta.mode() & 0o7777,
        )
    }

    fn lstat_stamp(path: &Path) -> io::Result<Option<(FileStamp, u32)>> {
        match fs::symlink_metadata(path) {
            Ok(meta) => Ok(Some(stamp_from_meta(&meta))),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(err) => Err(err),
        }
    }

    fn ident(path: &Path) -> io::Result<Option<(u64, u64)>> {
        Ok(lstat_stamp(path)?.map(|(s, _)| (s.dev, s.ino)))
    }

    fn same_id(a: &FileStamp, b: &FileStamp) -> bool {
        a.dev == b.dev && a.ino == b.ino
    }

    fn is_writable(path: &Path) -> bool {
        let Ok(c_path) = path_cstring(path) else {
            return false;
        };
        unsafe { libc::access(c_path.as_ptr(), libc::W_OK) == 0 }
    }

    fn fsync_dir(dir: &Path) -> io::Result<()> {
        let opened = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY)
            .open(dir)?;
        opened.sync_all()
    }

    fn write_exclusive(
        path: &Path,
        bytes: &[u8],
        mode: u32,
        preserve_exact_mode: bool,
    ) -> io::Result<(u64, u64)> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(path)?;
        if let Err(err) = (|| -> io::Result<()> {
            file.write_all(bytes)?;
            if preserve_exact_mode {
                let rc = unsafe { libc::fchmod(file.as_raw_fd(), mode as libc::mode_t) };
                if rc != 0 {
                    let err = io::Error::last_os_error();
                    if !matches!(
                        err.raw_os_error(),
                        Some(libc::EOPNOTSUPP | libc::ENOSYS | libc::EINVAL)
                    ) {
                        return Err(err);
                    }
                }
            }
            file.sync_all()?;
            Ok(())
        })() {
            drop(file);
            let _ = fs::remove_file(path);
            return Err(err);
        }
        let meta = file.metadata()?;
        Ok((meta.dev(), meta.ino()))
    }

    fn sidecar_paths(target: &Path, token: &str) -> Option<(PathBuf, PathBuf)> {
        let parent = target.parent()?;
        let name = target.file_name()?.to_str()?;
        let new_path = parent.join(format!(".{name}.canvelis-{token}.new"));
        let old_path = parent.join(format!(".{name}.canvelis-{token}.old"));
        Some((new_path, old_path))
    }

    fn json_escape(value: &str) -> String {
        let mut out = String::with_capacity(value.len() + 2);
        out.push('"');
        for ch in value.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                c => out.push(c),
            }
        }
        out.push('"');
        out
    }

    fn encode_journal(entry: &JournalEntry) -> String {
        let old_id = match entry.old_id {
            Some((d, i)) => format!("[{d},{i}]"),
            None => "null".to_string(),
        };
        format!(
            "{{\"token\":{},\"target\":{},\"new\":{},\"old\":{},\"old_id\":{},\"new_id\":[{},{}],\"conflict\":{}}}",
            json_escape(&entry.token),
            json_escape(&entry.target),
            json_escape(&entry.new_path),
            json_escape(&entry.old_path),
            old_id,
            entry.new_id.0,
            entry.new_id.1,
            entry.conflict
        )
    }

    fn skip_ws(bytes: &[u8], i: &mut usize) {
        while *i < bytes.len() && bytes[*i].is_ascii_whitespace() {
            *i += 1;
        }
    }

    fn parse_json_str(bytes: &[u8], i: &mut usize) -> Option<String> {
        skip_ws(bytes, i);
        if *i >= bytes.len() || bytes[*i] != b'"' {
            return None;
        }
        *i += 1;
        let mut out = String::new();
        while *i < bytes.len() {
            let b = bytes[*i];
            if b == b'"' {
                *i += 1;
                return Some(out);
            }
            if b == b'\\' {
                *i += 1;
                if *i >= bytes.len() {
                    return None;
                }
                match bytes[*i] {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000c}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let hex = std::str::from_utf8(bytes.get(*i + 1..*i + 5)?).ok()?;
                        let code = u32::from_str_radix(hex, 16).ok()?;
                        out.push(char::from_u32(code)?);
                        *i += 4;
                    }
                    _ => return None,
                }
                *i += 1;
            } else {
                let rest = std::str::from_utf8(&bytes[*i..]).ok()?;
                let ch = rest.chars().next()?;
                out.push(ch);
                *i += ch.len_utf8();
            }
        }
        None
    }

    fn parse_json_u64(bytes: &[u8], i: &mut usize) -> Option<u64> {
        skip_ws(bytes, i);
        let start = *i;
        while *i < bytes.len() && bytes[*i].is_ascii_digit() {
            *i += 1;
        }
        if *i == start {
            return None;
        }
        std::str::from_utf8(&bytes[start..*i]).ok()?.parse().ok()
    }

    fn parse_json_pair(bytes: &[u8], i: &mut usize) -> Option<(u64, u64)> {
        skip_ws(bytes, i);
        if bytes.get(*i) != Some(&b'[') {
            return None;
        }
        *i += 1;
        let a = parse_json_u64(bytes, i)?;
        skip_ws(bytes, i);
        if bytes.get(*i) != Some(&b',') {
            return None;
        }
        *i += 1;
        let b = parse_json_u64(bytes, i)?;
        skip_ws(bytes, i);
        if bytes.get(*i) != Some(&b']') {
            return None;
        }
        *i += 1;
        Some((a, b))
    }

    fn parse_json_opt_pair(bytes: &[u8], i: &mut usize) -> Option<Option<(u64, u64)>> {
        skip_ws(bytes, i);
        if bytes.get(*i..*i + 4) == Some(b"null") {
            *i += 4;
            return Some(None);
        }
        parse_json_pair(bytes, i).map(Some)
    }

    fn parse_json_bool(bytes: &[u8], i: &mut usize) -> Option<bool> {
        skip_ws(bytes, i);
        if bytes.get(*i..*i + 4) == Some(b"true") {
            *i += 4;
            Some(true)
        } else if bytes.get(*i..*i + 5) == Some(b"false") {
            *i += 5;
            Some(false)
        } else {
            None
        }
    }

    fn decode_journal(raw: &str) -> Option<JournalEntry> {
        let bytes = raw.as_bytes();
        let mut i = 0;
        skip_ws(bytes, &mut i);
        if bytes.get(i) != Some(&b'{') {
            return None;
        }
        i += 1;
        let mut token = None;
        let mut target = None;
        let mut new_path = None;
        let mut old_path = None;
        let mut old_id: Option<Option<(u64, u64)>> = None;
        let mut new_id = None;
        let mut conflict = None;
        loop {
            skip_ws(bytes, &mut i);
            if bytes.get(i) == Some(&b'}') {
                break;
            }
            let key = parse_json_str(bytes, &mut i)?;
            skip_ws(bytes, &mut i);
            if bytes.get(i) != Some(&b':') {
                return None;
            }
            i += 1;
            match key.as_str() {
                "token" => token = Some(parse_json_str(bytes, &mut i)?),
                "target" => target = Some(parse_json_str(bytes, &mut i)?),
                "new" => new_path = Some(parse_json_str(bytes, &mut i)?),
                "old" => old_path = Some(parse_json_str(bytes, &mut i)?),
                "old_id" => old_id = Some(parse_json_opt_pair(bytes, &mut i)?),
                "new_id" => new_id = Some(parse_json_pair(bytes, &mut i)?),
                "conflict" => conflict = Some(parse_json_bool(bytes, &mut i)?),
                _ => return None,
            }
            skip_ws(bytes, &mut i);
            match bytes.get(i) {
                Some(&b',') => i += 1,
                Some(&b'}') => {
                    break;
                }
                _ => return None,
            }
        }
        Some(JournalEntry {
            token: token?,
            target: target?,
            new_path: new_path?,
            old_path: old_path?,
            old_id: old_id?,
            new_id: new_id?,
            conflict: conflict.unwrap_or(false),
        })
    }

    fn journal_write(journal_dir: &Path, entry: &JournalEntry) -> io::Result<()> {
        fs::create_dir_all(journal_dir)?;
        let final_path = journal_dir.join(format!("{}.json", entry.token));
        let tmp_path = journal_dir.join(format!("{}.json.tmp", entry.token));
        let encoded = encode_journal(entry);
        let mut file = File::create(&tmp_path)?;
        file.write_all(encoded.as_bytes())?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp_path, &final_path)?;
        fsync_dir(journal_dir)
    }

    fn journal_clear(journal_dir: &Path, token: &str) {
        let path = journal_dir.join(format!("{token}.json"));
        let _ = fs::remove_file(path);
        let _ = fsync_dir(journal_dir);
    }

    pub fn open(path: &Path) -> Result<OpenedCanvas, OpenError> {
        let real_path = fs::canonicalize(path).map_err(map_open_error)?;
        let path_str = real_path
            .to_str()
            .ok_or_else(|| OpenError::Other("path is not valid UTF-8".into()))?
            .to_string();
        let mut file = File::open(&real_path).map_err(map_open_error)?;
        let meta = file.metadata().map_err(map_open_error)?;
        if meta.is_dir() {
            return Err(OpenError::Other("path is a directory".into()));
        }
        let mut bytes = Vec::with_capacity(meta.size() as usize);
        file.read_to_end(&mut bytes).map_err(map_open_error)?;
        let (stamp, mode) = stamp_from_meta(&meta);
        Ok(OpenedCanvas {
            bytes,
            handle: CanvasHandle { path: path_str, stamp, mode },
        })
    }

    fn map_open_error(err: io::Error) -> OpenError {
        match err.kind() {
            io::ErrorKind::NotFound => OpenError::NotFound,
            io::ErrorKind::PermissionDenied => OpenError::Denied,
            _ => OpenError::Other(err.to_string()),
        }
    }

    pub fn create(path: &Path, bytes: &[u8], journal_dir: &Path) -> Result<CanvasHandle, CreateError> {
        create_inner(path, bytes, journal_dir, Caps::default(), &mut |_| {})
    }

    pub(super) fn create_inner<F: FnMut(SavePoint)>(
        path: &Path,
        bytes: &[u8],
        journal_dir: &Path,
        caps: Caps,
        hook: &mut F,
    ) -> Result<CanvasHandle, CreateError> {
        let raw_parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| CreateError::Failed("invalid file name".into()))?;
        let real_parent = fs::canonicalize(raw_parent).map_err(|e| CreateError::Failed(e.to_string()))?;
        let target = real_parent.join(name);
        let target_str = target
            .to_str()
            .ok_or_else(|| CreateError::Failed("path is not valid UTF-8".into()))?
            .to_string();

        match fs::symlink_metadata(&target) {
            Ok(_) => return Err(CreateError::Exists),
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(err) => return Err(CreateError::Failed(err.to_string())),
        }

        let token = random_token().map_err(|e| CreateError::Failed(e.to_string()))?;
        let _active_guard = ActiveTokenGuard::enter(&token);
        let (new_path, old_path) = sidecar_paths(&target, &token)
            .ok_or_else(|| CreateError::Failed("invalid target path".into()))?;
        let new_id = write_exclusive(&new_path, bytes, 0o644, false)
            .map_err(|e| CreateError::Failed(e.to_string()))?;

        let entry = JournalEntry {
            token: token.clone(),
            target: target_str.clone(),
            new_path: new_path.to_string_lossy().into_owned(),
            old_path: old_path.to_string_lossy().into_owned(),
            old_id: None,
            new_id,
            conflict: false,
        };
        if let Err(err) = journal_write(journal_dir, &entry) {
            let _ = fs::remove_file(&new_path);
            return Err(CreateError::Failed(err.to_string()));
        }
        hook(SavePoint::Journaled);

        let (res, _) = move_noreplace(&new_path, &target, caps);
        match res {
            MoveResult::Ok => {
                let _ = fsync_dir(&real_parent);
                journal_clear(journal_dir, &token);
                let Some((stamp, mode)) = lstat_stamp(&target)
                    .map_err(|e| CreateError::Failed(e.to_string()))?
                else {
                    return Err(CreateError::Failed("created file vanished".into()));
                };
                Ok(CanvasHandle { path: target_str, stamp, mode })
            }
            MoveResult::Exists => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                Err(CreateError::Exists)
            }
            MoveResult::Unsupported => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                Err(CreateError::Unsupported)
            }
            MoveResult::NotFound => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                Err(CreateError::Failed("target directory vanished".into()))
            }
            MoveResult::Failed(msg) => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                Err(CreateError::Failed(msg))
            }
        }
    }

    pub fn save(handle: &CanvasHandle, bytes: &[u8], journal_dir: &Path) -> SaveOutcome {
        save_inner(handle, bytes, journal_dir, Caps::default(), &mut |_| {}).0
    }

    pub(super) fn save_inner<F: FnMut(SavePoint)>(
        handle: &CanvasHandle,
        bytes: &[u8],
        journal_dir: &Path,
        caps: Caps,
        hook: &mut F,
    ) -> (SaveOutcome, Option<SaveMechanism>) {
        let target = Path::new(&handle.path);
        let Some(parent) = target.parent() else {
            return (SaveOutcome::Failed("invalid handle path".into()), None);
        };

        let existing = match lstat_stamp(target) {
            Ok(Some((stamp, _))) => stamp,
            Ok(None) => return (SaveOutcome::Gone, None),
            Err(err) => return (SaveOutcome::Failed(err.to_string()), None),
        };
        if !same_id(&existing, &handle.stamp) {
            return (SaveOutcome::Replaced, None);
        }
        if existing != handle.stamp {
            return (SaveOutcome::Modified, None);
        }
        if !is_writable(target) {
            return (SaveOutcome::ReadOnly, None);
        }

        let token = match random_token() {
            Ok(t) => t,
            Err(err) => return (SaveOutcome::Failed(err.to_string()), None),
        };
        let _active_guard = ActiveTokenGuard::enter(&token);
        let Some((new_path, old_path)) = sidecar_paths(target, &token) else {
            return (SaveOutcome::Failed("invalid handle path".into()), None);
        };
        let new_id = match write_exclusive(&new_path, bytes, handle.mode, true) {
            Ok(id) => id,
            Err(err) => return (SaveOutcome::Failed(err.to_string()), None),
        };

        let mut entry = JournalEntry {
            token: token.clone(),
            target: handle.path.clone(),
            new_path: new_path.to_string_lossy().into_owned(),
            old_path: old_path.to_string_lossy().into_owned(),
            old_id: Some((handle.stamp.dev, handle.stamp.ino)),
            new_id,
            conflict: false,
        };
        if let Err(err) = journal_write(journal_dir, &entry) {
            let _ = fs::remove_file(&new_path);
            return (SaveOutcome::Failed(err.to_string()), None);
        }
        hook(SavePoint::Journaled);

        match renameat2(&new_path, target, RENAME_EXCHANGE, caps) {
            Err(libc::ENOENT) => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (SaveOutcome::Gone, Some(SaveMechanism::Exchange));
            }
            Ok(()) => {
                hook(SavePoint::Exchanged);
                let swapped = lstat_stamp(&new_path);
                if matches!(swapped, Ok(Some((ref stamp, _))) if *stamp == handle.stamp) {
                    let _ = fs::remove_file(&new_path);
                    let _ = fsync_dir(parent);
                    journal_clear(journal_dir, &token);
                    return (
                        finish_saved(target, handle.mode),
                        Some(SaveMechanism::Exchange),
                    );
                }
                hook(SavePoint::BeforeRollback);
                let _ = renameat2(&new_path, target, RENAME_EXCHANGE, caps);
                let target_id = ident(target).ok().flatten();
                if target_id != Some(new_id)
                    && ident(&new_path).ok().flatten() == Some(new_id)
                {
                    let same_inode = target_id == Some((handle.stamp.dev, handle.stamp.ino));
                    let _ = fs::remove_file(&new_path);
                    journal_clear(journal_dir, &token);
                    return (
                        rollback_outcome(same_inode),
                        Some(SaveMechanism::Exchange),
                    );
                }
                entry.conflict = true;
                let _ = journal_write(journal_dir, &entry);
                return (SaveOutcome::Conflict, Some(SaveMechanism::Exchange));
            }
            Err(libc::EINVAL | libc::ENOSYS) => {}
            Err(code) => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (
                    SaveOutcome::Failed(io::Error::from_raw_os_error(code).to_string()),
                    None,
                );
            }
        }

        // Two-step path: first probe non-overwriting moves using only our own sidecar.
        let probe_path = PathBuf::from(format!("{}.probe", new_path.to_string_lossy()));
        let (probe_res, mechanism) = move_noreplace(&new_path, &probe_path, caps);
        match probe_res {
            MoveResult::Ok => {
                let (back_res, _) = move_noreplace(&probe_path, &new_path, caps);
                if !matches!(back_res, MoveResult::Ok) {
                    let _ = fs::remove_file(&probe_path);
                    let _ = fs::remove_file(&new_path);
                    journal_clear(journal_dir, &token);
                    return (SaveOutcome::Failed("sidecar probe rollback failed".into()), mechanism);
                }
            }
            MoveResult::Unsupported => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (SaveOutcome::Unsupported, None);
            }
            MoveResult::Exists | MoveResult::NotFound => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (SaveOutcome::Failed("unexpected sidecar probe state".into()), None);
            }
            MoveResult::Failed(msg) => {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (SaveOutcome::Failed(msg), None);
            }
        }

        if let Err(err) = plain_rename(target, &old_path) {
            let _ = fs::remove_file(&new_path);
            journal_clear(journal_dir, &token);
            let outcome = if err.kind() == io::ErrorKind::NotFound {
                SaveOutcome::Gone
            } else {
                SaveOutcome::Failed(err.to_string())
            };
            return (outcome, mechanism);
        }
        hook(SavePoint::Aside);

        let moved = lstat_stamp(&old_path);
        if !matches!(moved, Ok(Some((ref stamp, _))) if *stamp == handle.stamp) {
            let same_inode =
                matches!(moved, Ok(Some((ref stamp, _))) if same_id(stamp, &handle.stamp));
            let (back_res, _) = move_noreplace(&old_path, target, caps);
            if matches!(back_res, MoveResult::Ok) {
                let _ = fs::remove_file(&new_path);
                journal_clear(journal_dir, &token);
                return (rollback_outcome(same_inode), mechanism);
            }
            entry.conflict = true;
            let _ = journal_write(journal_dir, &entry);
            return (SaveOutcome::Conflict, mechanism);
        }

        let (move_in_res, _) = move_noreplace(&new_path, target, caps);
        if !matches!(move_in_res, MoveResult::Ok) {
            entry.conflict = true;
            let _ = journal_write(journal_dir, &entry);
            return (SaveOutcome::Conflict, mechanism);
        }
        hook(SavePoint::MovedIn);

        let _ = fs::remove_file(&old_path);
        let _ = fsync_dir(parent);
        journal_clear(journal_dir, &token);
        (finish_saved(target, handle.mode), mechanism)
    }

    fn rollback_outcome(same_inode: bool) -> SaveOutcome {
        if same_inode {
            SaveOutcome::Modified
        } else {
            SaveOutcome::Replaced
        }
    }

    fn finish_saved(target: &Path, fallback_mode: u32) -> SaveOutcome {
        match lstat_stamp(target) {
            Ok(Some((stamp, mode))) => SaveOutcome::Saved(CanvasHandle {
                path: target.to_string_lossy().into_owned(),
                stamp,
                mode: if mode == 0 { fallback_mode } else { mode },
            }),
            Ok(None) => SaveOutcome::Failed("saved file vanished before restamp".into()),
            Err(err) => SaveOutcome::Failed(err.to_string()),
        }
    }

    pub fn recover(journal_dir: &Path) -> Vec<String> {
        recover_inner(journal_dir, Caps::default())
    }

    pub(super) fn recover_inner(journal_dir: &Path, caps: Caps) -> Vec<String> {
        let mut names = match fs::read_dir(journal_dir) {
            Ok(entries) => entries
                .filter_map(|e| e.ok())
                .filter_map(|e| e.file_name().into_string().ok())
                .filter(|name| name.ends_with(".json"))
                .collect::<Vec<_>>(),
            Err(_) => return Vec::new(),
        };
        names.sort();

        let mut log = Vec::new();
        for name in names {
            if let Some(token) = name.strip_suffix(".json") {
                if is_token_active(token) {
                    log.push(format!("skipped_active:{token}"));
                    continue;
                }
            }
            let entry_path = journal_dir.join(&name);
            let Ok(raw) = fs::read_to_string(&entry_path) else {
                log.push(format!("unreadable_entry:{name}"));
                continue;
            };
            let Some(entry) = decode_journal(&raw) else {
                log.push(format!("corrupt_entry:{name}"));
                continue;
            };
            if is_token_active(&entry.token) {
                log.push(format!("skipped_active:{}", entry.token));
                continue;
            }
            if entry.conflict {
                log.push(format!("kept_conflict:{}", entry.token));
                continue;
            }
            let target = Path::new(&entry.target);
            let new_path = Path::new(&entry.new_path);
            let old_path = Path::new(&entry.old_path);
            let Some(parent) = target.parent() else {
                log.push(format!("kept_unavailable:{}", entry.token));
                continue;
            };
            if fs::metadata(parent).is_err() {
                log.push(format!("kept_unavailable:{}", entry.token));
                continue;
            }
            let (Ok(t), Ok(n), Ok(o)) = (ident(target), ident(new_path), ident(old_path)) else {
                log.push(format!("kept_unavailable:{}", entry.token));
                continue;
            };

            let Some(old_id) = entry.old_id else {
                if t == Some(entry.new_id) {
                    log.push("finished_create".into());
                } else if n == Some(entry.new_id) {
                    let _ = fs::remove_file(new_path);
                    let _ = fsync_dir(parent);
                    log.push("drop_unused_create".into());
                } else {
                    log.push("drop_unused_create".into());
                }
                journal_clear(journal_dir, &entry.token);
                continue;
            };

            if t == Some(entry.new_id) {
                if n == Some(old_id) {
                    let _ = fs::remove_file(new_path);
                    let _ = fsync_dir(parent);
                    log.push("drop_old_after_exchange".into());
                }
                if o == Some(old_id) {
                    let _ = fs::remove_file(old_path);
                    let _ = fsync_dir(parent);
                    log.push("drop_old_after_two_step".into());
                }
                if n.is_some() && n != Some(old_id) {
                    if renameat2(new_path, target, RENAME_EXCHANGE, caps).is_ok()
                        && ident(new_path).ok().flatten() == Some(entry.new_id)
                    {
                        let _ = fs::remove_file(new_path);
                        let _ = fsync_dir(parent);
                        log.push("rolled_back_foreign".into());
                    } else {
                        log.push(format!("left:{}", entry.token));
                        continue;
                    }
                }
            } else if t.is_none() && o == Some(old_id) && n == Some(entry.new_id) {
                if matches!(move_noreplace(new_path, target, caps).0, MoveResult::Ok) {
                    let _ = fs::remove_file(old_path);
                    let _ = fsync_dir(parent);
                    log.push("finished_two_step".into());
                } else {
                    log.push(format!("left:{}", entry.token));
                    continue;
                }
            } else if t.is_none() && o == Some(old_id) && n.is_none() {
                if matches!(move_noreplace(old_path, target, caps).0, MoveResult::Ok) {
                    let _ = fsync_dir(parent);
                    log.push("restored_previous".into());
                } else {
                    log.push(format!("left:{}", entry.token));
                    continue;
                }
            } else if t.is_none() && o.is_some() && o != Some(old_id) {
                if matches!(move_noreplace(old_path, target, caps).0, MoveResult::Ok) {
                    if ident(new_path).ok().flatten() == Some(entry.new_id) {
                        let _ = fs::remove_file(new_path);
                    }
                    let _ = fsync_dir(parent);
                    log.push("restored_foreign".into());
                } else {
                    log.push(format!("left:{}", entry.token));
                    continue;
                }
            } else if n == Some(entry.new_id) {
                let _ = fs::remove_file(new_path);
                let _ = fsync_dir(parent);
                log.push("drop_unused_new".into());
            }

            journal_clear(journal_dir, &entry.token);
        }
        log
    }

    pub fn rename(handle: &CanvasHandle, new_name: &str) -> Result<CanvasHandle, RenameError> {
        rename_inner(handle, new_name, Caps::default())
    }

    pub fn rename_path(path: &Path, new_name: &str) -> Result<CanvasHandle, RenameError> {
        let raw_parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(RenameError::Invalid)?;
        let real_parent = fs::canonicalize(raw_parent).map_err(|e| RenameError::Failed(e.to_string()))?;
        let target = real_parent.join(name);
        let target_str = target
            .to_str()
            .ok_or_else(|| RenameError::Failed("path is not valid UTF-8".into()))?
            .to_string();
        let Some((stamp, mode)) = lstat_stamp(&target).map_err(|e| RenameError::Failed(e.to_string()))? else {
            return Err(RenameError::Failed("canvas file not found".into()));
        };
        rename(&CanvasHandle { path: target_str, stamp, mode }, new_name)
    }

    pub(super) fn rename_inner(
        handle: &CanvasHandle,
        new_name: &str,
        caps: Caps,
    ) -> Result<CanvasHandle, RenameError> {
        let trimmed = new_name.trim();
        if trimmed.is_empty()
            || trimmed == "."
            || trimmed == ".."
            || trimmed.starts_with('.')
            || new_name.contains('/')
            || new_name.contains('\\')
            || new_name.contains('\0')
        {
            return Err(RenameError::Invalid);
        }

        let target = Path::new(&handle.path);
        let parent = target
            .parent()
            .ok_or_else(|| RenameError::Failed("invalid handle path".into()))?;
        match lstat_stamp(target) {
            Ok(Some((stamp, _))) if stamp == handle.stamp => {}
            Ok(Some(_)) => {
                return Err(RenameError::Failed("canvas file changed before rename".into()));
            }
            Ok(None) => {
                return Err(RenameError::Failed("canvas file is no longer at its path".into()));
            }
            Err(err) => return Err(RenameError::Failed(err.to_string())),
        }

        let dest = parent.join(trimmed);
        let dest_str = dest
            .to_str()
            .ok_or_else(|| RenameError::Failed("destination path is not valid UTF-8".into()))?
            .to_string();
        if dest == target {
            return Ok(handle.clone());
        }

        let same_existing = match lstat_stamp(&dest) {
            Ok(Some((dest_stamp, _))) if same_id(&dest_stamp, &handle.stamp) => true,
            Ok(Some(_)) => return Err(RenameError::Taken),
            Ok(None) => false,
            Err(err) => return Err(RenameError::Failed(err.to_string())),
        };

        if same_existing {
            let token = random_token().map_err(|e| RenameError::Failed(e.to_string()))?;
            let sidecar = parent.join(format!(".{new_name}.canvelis-{token}.ren"));
            match move_noreplace(target, &sidecar, caps).0 {
                MoveResult::Ok => {}
                MoveResult::Unsupported => return Err(RenameError::Unsupported),
                MoveResult::Exists | MoveResult::NotFound => {
                    return Err(RenameError::Failed("unable to stage case-only rename".into()));
                }
                MoveResult::Failed(msg) => return Err(RenameError::Failed(msg)),
            }
            match move_noreplace(&sidecar, &dest, caps).0 {
                MoveResult::Ok => {
                    let _ = fsync_dir(parent);
                    let Some((stamp, mode)) = lstat_stamp(&dest)
                        .map_err(|e| RenameError::Failed(e.to_string()))?
                    else {
                        return Err(RenameError::Failed("renamed file vanished".into()));
                    };
                    return Ok(CanvasHandle { path: dest_str, stamp, mode });
                }
                MoveResult::Exists => {
                    let _ = move_noreplace(&sidecar, target, caps);
                    return Err(RenameError::Taken);
                }
                MoveResult::Unsupported => {
                    let _ = move_noreplace(&sidecar, target, caps);
                    return Err(RenameError::Unsupported);
                }
                MoveResult::NotFound => {
                    let _ = move_noreplace(&sidecar, target, caps);
                    return Err(RenameError::Failed("staged file vanished".into()));
                }
                MoveResult::Failed(msg) => {
                    let _ = move_noreplace(&sidecar, target, caps);
                    return Err(RenameError::Failed(msg));
                }
            }
        }

        match move_noreplace(target, &dest, caps).0 {
            MoveResult::Ok => {
                let _ = fsync_dir(parent);
                let Some((stamp, mode)) = lstat_stamp(&dest)
                    .map_err(|e| RenameError::Failed(e.to_string()))?
                else {
                    return Err(RenameError::Failed("renamed file vanished".into()));
                };
                Ok(CanvasHandle { path: dest_str, stamp, mode })
            }
            MoveResult::Exists => Err(RenameError::Taken),
            MoveResult::Unsupported => Err(RenameError::Unsupported),
            MoveResult::NotFound => Err(RenameError::Failed("canvas file vanished".into())),
            MoveResult::Failed(msg) => Err(RenameError::Failed(msg)),
        }
    }

    pub fn move_noreplace_path(from: &Path, to: &Path) -> Result<(), MovePathError> {
        if path_cstring(from).is_err() || path_cstring(to).is_err() {
            return Err(MovePathError::Failed("path contains an invalid null byte".into()));
        }
        match lstat_stamp(from) {
            Ok(Some(_)) => {}
            Ok(None) => return Err(MovePathError::NotFound),
            Err(err) => return Err(MovePathError::Failed(err.to_string())),
        }
        match lstat_stamp(to) {
            Ok(Some(_)) => return Err(MovePathError::Exists),
            Ok(None) => {}
            Err(err) => return Err(MovePathError::Failed(err.to_string())),
        }
        match move_noreplace(from, to, Caps::default()).0 {
            MoveResult::Ok => {
                if let Some(parent) = from.parent().filter(|p| !p.as_os_str().is_empty()) {
                    let _ = fsync_dir(parent);
                }
                if let Some(parent) = to.parent().filter(|p| !p.as_os_str().is_empty()) {
                    let _ = fsync_dir(parent);
                }
                Ok(())
            }
            MoveResult::Exists => Err(MovePathError::Exists),
            MoveResult::NotFound => Err(MovePathError::NotFound),
            MoveResult::Unsupported => Err(MovePathError::Unsupported),
            MoveResult::Failed(msg) => Err(MovePathError::Failed(msg)),
        }
    }
}

#[cfg(target_os = "linux")]
pub use linux::{create, move_noreplace_path, open, recover, rename, rename_path, save};

#[cfg(not(target_os = "linux"))]
mod fallback {
    use super::*;
    use std::path::Path;

    pub fn open(_path: &Path) -> Result<OpenedCanvas, OpenError> {
        Err(OpenError::Other("canvas_file is Linux-only".into()))
    }

    pub fn create(_path: &Path, _bytes: &[u8], _journal_dir: &Path) -> Result<CanvasHandle, CreateError> {
        Err(CreateError::Unsupported)
    }

    pub fn save(_handle: &CanvasHandle, _bytes: &[u8], _journal_dir: &Path) -> SaveOutcome {
        SaveOutcome::Unsupported
    }

    pub fn recover(_journal_dir: &Path) -> Vec<String> {
        Vec::new()
    }

    pub fn rename(_handle: &CanvasHandle, _new_name: &str) -> Result<CanvasHandle, RenameError> {
        Err(RenameError::Unsupported)
    }

    pub fn rename_path(_path: &Path, _new_name: &str) -> Result<CanvasHandle, RenameError> {
        Err(RenameError::Unsupported)
    }

    pub fn move_noreplace_path(_from: &Path, _to: &Path) -> Result<(), MovePathError> {
        Err(MovePathError::Unsupported)
    }
}

#[cfg(not(target_os = "linux"))]
pub use fallback::{create, move_noreplace_path, open, recover, rename, rename_path, save};

pub(crate) fn save_path(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::fs;
    use std::io::Write;

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".tmp");
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = match options.open(&tmp) {
        Err(err)
            if err.kind() == std::io::ErrorKind::AlreadyExists
                && fs::symlink_metadata(&tmp)?.is_file() =>
        {
            tmp.push(format!(".{}", std::process::id()));
            options.open(&tmp)?
        }
        result => result?,
    };
    let result = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::linux::{create_inner, recover_inner, save_inner, Caps, SavePoint};
    use super::*;
    use std::collections::BTreeMap;
    use std::fs;
    use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};

    use crate::api::{save_canvas, SaveStatus, SaveTarget};

    #[test]
    fn path_save_creates_parents_and_replaces_only_after_writing_the_temp() {
        let sb = Sandbox::new("path");
        let file = sb.folder.join("missing/nested/work.cnvl");
        let tmp = file.with_extension("cnvl.tmp");
        let target = || SaveTarget::Path { path: file.display().to_string() };
        let first = save_canvas(target(), vec![1; 16]);
        assert_eq!(first.status, SaveStatus::Saved);
        assert!(first.handle.is_none());
        let original = fs::read(&file).unwrap();
        assert_eq!(crate::document::parse(&original).unwrap().canvas_id, vec![1; 16]);
        assert!(!tmp.exists());

        symlink(&file, &tmp).unwrap();
        assert_eq!(save_canvas(target(), vec![2; 16]).status, SaveStatus::Failed);
        assert_eq!(fs::read(&file).unwrap(), original);
        fs::remove_file(&tmp).unwrap();
        let old = fs::File::open(&file).unwrap();
        assert_eq!(save_canvas(target(), vec![2; 16]).status, SaveStatus::Saved);
        assert_ne!(old.metadata().unwrap().ino(), file.metadata().unwrap().ino());
        assert_eq!(crate::document::parse(&fs::read(&file).unwrap()).unwrap().canvas_id, vec![2; 16]);
        assert!(!tmp.exists());

        fs::write(&tmp, b"interrupted").unwrap();
        assert_eq!(save_canvas(target(), vec![3; 16]).status, SaveStatus::Saved);
        assert_eq!(crate::document::parse(&fs::read(&file).unwrap()).unwrap().canvas_id, vec![3; 16]);
        assert_eq!(fs::read(&tmp).unwrap(), b"interrupted");
        assert_eq!(snapshot(file.parent().unwrap()).len(), 2);

        let directory = sb.folder.join("missing");
        let invalid = SaveTarget::Path { path: directory.display().to_string() };
        assert_eq!(save_canvas(invalid, vec![4; 16]).status, SaveStatus::Failed);
        assert!(directory.is_dir());
        assert!(!sb.folder.join("missing.tmp").exists());
    }

    #[test]
    fn canvas_create_and_save_require_the_journal_and_reject_stale_handles() {
        let sb = Sandbox::new("save-canvas");
        let file = sb.folder.join("work.cnvl");
        let journal_dir = sb.journal.display().to_string();
        let create = || SaveTarget::Create {
            path: file.display().to_string(),
            journal_dir: journal_dir.clone(),
        };
        let first = save_canvas(create(), vec![1; 16]);
        assert_eq!(first.status, SaveStatus::Saved);
        let handle = first.handle.unwrap();
        let target = || SaveTarget::Save { handle: handle.clone(), journal_dir: journal_dir.clone() };
        let original = fs::read(&file).unwrap();
        assert_eq!(save_canvas(create(), vec![2; 16]).status, SaveStatus::Replaced);
        fs::remove_dir(&sb.journal).unwrap();
        fs::write(&sb.journal, b"blocked").unwrap();
        assert_eq!(save_canvas(target(), vec![2; 16]).status, SaveStatus::Failed);
        assert_eq!(fs::read(&file).unwrap(), original);
        fs::remove_file(&sb.journal).unwrap();

        let second = save_canvas(target(), vec![2; 16]);
        assert_eq!(second.status, SaveStatus::Saved);
        assert_ne!(second.handle.unwrap(), handle);
        assert_eq!(save_canvas(target(), vec![3; 16]).status, SaveStatus::Replaced);
        assert_eq!(crate::document::parse(&fs::read(file).unwrap()).unwrap().canvas_id, vec![2; 16]);
        assert!(snapshot(&sb.journal).is_empty());
    }

    static SEQ: AtomicU64 = AtomicU64::new(0);

    struct Sandbox {
        root: PathBuf,
        folder: PathBuf,
        elsewhere: PathBuf,
        journal: PathBuf,
    }

    impl Sandbox {
        fn new(label: &str) -> Self {
            let id = SEQ.fetch_add(1, Ordering::Relaxed);
            let root = std::env::temp_dir().join(format!(
                "canvelis-cf-{label}-{}-{id}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&root);
            let folder = root.join("folder");
            let elsewhere = root.join("elsewhere");
            let journal = root.join("appdata/journal");
            fs::create_dir_all(&folder).unwrap();
            fs::create_dir_all(&elsewhere).unwrap();
            Self { root, folder, elsewhere, journal }
        }
    }

    impl Drop for Sandbox {
        fn drop(&mut self) {
            if let Ok(entries) = fs::read_dir(&self.root) {
                for entry in entries.flatten() {
                    let _ = fs::set_permissions(entry.path(), fs::Permissions::from_mode(0o700));
                }
            }
            let _ = fs::set_permissions(&self.folder, fs::Permissions::from_mode(0o700));
            let _ = fs::set_permissions(&self.root, fs::Permissions::from_mode(0o700));
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    const MODES: [(&str, Caps); 3] = [
        ("exchange", Caps { exchange: true, noreplace: true, link: true }),
        ("two_step_noreplace", Caps { exchange: false, noreplace: true, link: true }),
        ("two_step_link", Caps { exchange: false, noreplace: false, link: true }),
    ];

    fn decoys() -> [(&'static str, &'static [u8]); 5] {
        [
            ("x.cnvl.canvelis-old", b"USER-A"),
            ("x.cnvl.canvelis-new", b"USER-B"),
            ("canvas.cnvl.tmp", b"USER-C"),
            (".x.cnvl.canvelis-0123456789abcdef.new", b"USER-D"),
            (".x.cnvl.canvelis-0123456789abcdef.old", b"USER-E"),
        ]
    }

    fn snapshot(dir: &Path) -> BTreeMap<String, Vec<u8>> {
        let mut map = BTreeMap::new();
        if !dir.exists() {
            return map;
        }
        for entry in fs::read_dir(dir).unwrap() {
            let entry = entry.unwrap();
            if entry.file_type().unwrap().is_file() {
                map.insert(
                    entry.file_name().to_string_lossy().into_owned(),
                    fs::read(entry.path()).unwrap(),
                );
            }
        }
        map
    }

    #[test]
    fn open_handles_missing_denied_normal_and_symlink() {
        let sb = Sandbox::new("open");
        assert_eq!(open(&sb.folder.join("missing.cnvl")), Err(OpenError::NotFound));

        let denied = sb.folder.join("denied.cnvl");
        fs::write(&denied, b"secret").unwrap();
        fs::set_permissions(&denied, fs::Permissions::from_mode(0o000)).unwrap();
        assert_eq!(open(&denied), Err(OpenError::Denied));
        fs::set_permissions(&denied, fs::Permissions::from_mode(0o600)).unwrap();

        let real = sb.elsewhere.join("real.cnvl");
        fs::write(&real, b"v0").unwrap();
        let link_path = sb.folder.join("alias.cnvl");
        symlink(&real, &link_path).unwrap();

        let opened = open(&link_path).unwrap();
        assert_eq!(opened.bytes, b"v0");
        assert_eq!(opened.handle.path, fs::canonicalize(&real).unwrap().to_string_lossy());

        let SaveOutcome::Saved(h1) = save(&opened.handle, b"v1", &sb.journal) else {
            panic!("expected saved");
        };
        assert!(fs::symlink_metadata(&link_path).unwrap().file_type().is_symlink());
        assert_eq!(fs::read(&real).unwrap(), b"v1");
        assert_eq!(open(&link_path).unwrap().handle, h1);
    }

    #[test]
    fn create_never_overwrites_and_respects_unsupported() {
        let sb = Sandbox::new("create");
        let target = sb.folder.join("fresh.cnvl");
        let handle = create(&target, b"first", &sb.journal).unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"first");
        assert_eq!(handle.path, fs::canonicalize(&target).unwrap().to_string_lossy());

        assert_eq!(create(&target, b"clobber", &sb.journal), Err(CreateError::Exists));
        assert_eq!(fs::read(&target).unwrap(), b"first");

        let blocked = sb.folder.join("blocked.cnvl");
        let no_caps = Caps { exchange: false, noreplace: false, link: false };
        assert_eq!(
            create_inner(&blocked, b"none", &sb.journal, no_caps, &mut |_| {}),
            Err(CreateError::Unsupported)
        );
        assert!(!blocked.exists());
        assert_eq!(snapshot(&sb.folder).len(), 1);
    }

    #[test]
    fn save_outcomes_across_all_paths() {
        for (name, caps) in MODES {
            let sb = Sandbox::new(&format!("outcomes-{name}"));
            let target = sb.folder.join("x.cnvl");

            let h0 = create_inner(&target, b"v0", &sb.journal, caps, &mut |_| {}).unwrap();
            let SaveOutcome::Saved(h1) = save_inner(&h0, b"v1", &sb.journal, caps, &mut |_| {}).0 else {
                panic!("{name}: first save failed");
            };
            let SaveOutcome::Saved(h2) = save_inner(&h1, b"v2", &sb.journal, caps, &mut |_| {}).0 else {
                panic!("{name}: second save failed");
            };
            assert_eq!(fs::read(&target).unwrap(), b"v2");
            // Stale first handle must fail closed against h2.
            assert!(matches!(
                save_inner(&h0, b"stale", &sb.journal, caps, &mut |_| {}).0,
                SaveOutcome::Replaced | SaveOutcome::Modified
            ));
            assert_eq!(fs::read(&target).unwrap(), b"v2");

            // Moved/renamed -> Gone, nothing created at old path.
            let moved = sb.elsewhere.join("moved.cnvl");
            fs::rename(&target, &moved).unwrap();
            assert_eq!(save_inner(&h2, b"lost", &sb.journal, caps, &mut |_| {}).0, SaveOutcome::Gone);
            assert!(!target.exists());
            fs::rename(&moved, &target).unwrap();

            // Deleted -> Gone.
            fs::remove_file(&target).unwrap();
            assert_eq!(save_inner(&h2, b"deleted", &sb.journal, caps, &mut |_| {}).0, SaveOutcome::Gone);
            assert!(!target.exists());

            // Replaced -> Replaced, foreign file byte-identical.
            let h_rep = create_inner(&target, b"orig", &sb.journal, caps, &mut |_| {}).unwrap();
            let other = sb.elsewhere.join("other.cnvl");
            fs::write(&other, b"FOREIGN").unwrap();
            fs::rename(&other, &target).unwrap();
            assert_eq!(save_inner(&h_rep, b"overwrite", &sb.journal, caps, &mut |_| {}).0, SaveOutcome::Replaced);
            assert_eq!(fs::read(&target).unwrap(), b"FOREIGN");

            // Edited in place -> Modified.
            let h_mod = open(&target).unwrap().handle;
            fs::write(&target, b"FOREIGN-EDITED").unwrap();
            assert_eq!(save_inner(&h_mod, b"clobber", &sb.journal, caps, &mut |_| {}).0, SaveOutcome::Modified);
            assert_eq!(fs::read(&target).unwrap(), b"FOREIGN-EDITED");

            // Read-only file in writable folder -> ReadOnly, and mode 0600 preserved on normal save.
            let h_ro = open(&target).unwrap().handle;
            fs::set_permissions(&target, fs::Permissions::from_mode(0o444)).unwrap();
            assert_eq!(save_inner(&h_ro, b"ro", &sb.journal, caps, &mut |_| {}).0, SaveOutcome::ReadOnly);
            assert_eq!(fs::read(&target).unwrap(), b"FOREIGN-EDITED");
            fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
            let h_600 = open(&target).unwrap().handle;
            assert_eq!(h_600.mode, 0o600);
            let SaveOutcome::Saved(h_after_600) = save_inner(&h_600, b"v600", &sb.journal, caps, &mut |_| {}).0 else {
                panic!("{name}: 0600 save failed");
            };
            assert_eq!(h_after_600.mode, 0o600);
            assert_eq!(fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o600);

            // Read-only folder -> Failed, file untouched.
            fs::set_permissions(&sb.folder, fs::Permissions::from_mode(0o500)).unwrap();
            assert!(matches!(
                save_inner(&h_after_600, b"rodir", &sb.journal, caps, &mut |_| {}).0,
                SaveOutcome::Failed(_)
            ));
            fs::set_permissions(&sb.folder, fs::Permissions::from_mode(0o700)).unwrap();
            assert_eq!(fs::read(&target).unwrap(), b"v600");

            // No exchange/noreplace/link -> Unsupported with no extra files left.
            let no_caps = Caps { exchange: false, noreplace: false, link: false };
            assert_eq!(save_inner(&h_after_600, b"unsup", &sb.journal, no_caps, &mut |_| {}).0, SaveOutcome::Unsupported);
            assert_eq!(snapshot(&sb.folder), BTreeMap::from([("x.cnvl".into(), b"v600".to_vec())]));
            assert_eq!(snapshot(&sb.journal), BTreeMap::new());
        }
    }

    #[test]
    fn exchange_rollback_race_reports_conflict_and_keeps_all_files() {
        let sb = Sandbox::new("rollback-race");
        let caps = MODES[0].1;
        let target = sb.folder.join("x.cnvl");
        let h0 = create_inner(&target, b"ORIG", &sb.journal, caps, &mut |_| {}).unwrap();

        let moved_orig = sb.elsewhere.join("orig.cnvl");
        let x_file = sb.elsewhere.join("X");
        fs::write(&x_file, b"X-DATA").unwrap();
        let y_file = sb.elsewhere.join("Y");
        fs::write(&y_file, b"Y-DATA").unwrap();

        let mut swapped_x = false;
        let mut swapped_y = false;
        let mut hook = |pt: SavePoint| {
            if pt == SavePoint::Journaled && !swapped_x {
                swapped_x = true;
                fs::rename(&target, &moved_orig).unwrap();
                fs::rename(&x_file, &target).unwrap();
            } else if pt == SavePoint::BeforeRollback && !swapped_y {
                swapped_y = true;
                fs::rename(&y_file, &target).unwrap();
            }
        };

        let (outcome, _) = save_inner(&h0, b"NEW", &sb.journal, caps, &mut hook);
        assert!(swapped_x && swapped_y);
        assert_eq!(outcome, SaveOutcome::Conflict);
        let dir_contents = snapshot(&sb.folder);
        assert_eq!(dir_contents.len(), 2);
        assert_eq!(fs::read(&moved_orig).unwrap(), b"ORIG");
        assert_eq!(fs::read(&target).unwrap(), b"X-DATA");
        assert!(dir_contents.values().any(|v| v == b"Y-DATA"));

        // Recovery leaves conflict entry and all files untouched.
        let log = recover_inner(&sb.journal, caps);
        assert_eq!(log.len(), 1);
        assert!(log[0].starts_with("kept_conflict:"));
        assert_eq!(snapshot(&sb.folder), dir_contents);
    }

    #[test]
    fn mid_save_in_place_edit_reports_modified_and_replace_reports_replaced() {
        for (name, caps) in MODES {
            let sb = Sandbox::new(&format!("mid-edit-{name}"));
            let target = sb.folder.join("x.cnvl");
            let h0 = create_inner(&target, b"ORIG", &sb.journal, caps, &mut |_| {}).unwrap();

            let mut edited = false;
            let (outcome, _) = save_inner(&h0, b"OURS", &sb.journal, caps, &mut |pt| {
                if pt == SavePoint::Journaled && !edited {
                    edited = true;
                    let mut f = fs::OpenOptions::new()
                        .write(true)
                        .truncate(true)
                        .open(&target)
                        .unwrap();
                    std::io::Write::write_all(&mut f, b"IN-PLACE-EDIT").unwrap();
                }
            });
            assert!(edited);
            assert_eq!(outcome, SaveOutcome::Modified, "{name} should report Modified");
            assert_eq!(fs::read(&target).unwrap(), b"IN-PLACE-EDIT");
            assert_eq!(snapshot(&sb.folder), BTreeMap::from([("x.cnvl".into(), b"IN-PLACE-EDIT".to_vec())]));
            assert!(snapshot(&sb.journal).is_empty());

            let h1 = open(&target).unwrap().handle;
            let foreign = sb.elsewhere.join("foreign.cnvl");
            fs::write(&foreign, b"FOREIGN").unwrap();
            let mut swapped = false;
            let (rep_outcome, _) = save_inner(&h1, b"OURS-2", &sb.journal, caps, &mut |pt| {
                if pt == SavePoint::Journaled && !swapped {
                    swapped = true;
                    fs::rename(&foreign, &target).unwrap();
                }
            });
            assert!(swapped);
            assert_eq!(rep_outcome, SaveOutcome::Replaced, "{name} should report Replaced");
            assert_eq!(fs::read(&target).unwrap(), b"FOREIGN");
            assert!(snapshot(&sb.journal).is_empty());
        }
    }

    pub(crate) mod recovery {
        use super::*;

        fn plant_decoys(dir: &Path) -> BTreeMap<&'static str, &'static [u8]> {
            let mut expected = BTreeMap::new();
            for (name, bytes) in decoys() {
                fs::write(dir.join(name), bytes).unwrap();
                expected.insert(name, bytes);
            }
            expected
        }

        fn check_decoys(dir: &Path, expected: &BTreeMap<&'static str, &'static [u8]>) {
            for (name, bytes) in expected {
                assert_eq!(fs::read(dir.join(name)).unwrap(), *bytes, "decoy {name} altered");
            }
        }

        #[test]
        fn decoys_with_missing_target_stay_untouched() {
            let sb = Sandbox::new("rec-decoys");
            let expected = plant_decoys(&sb.folder);
            assert!(recover(&sb.journal).is_empty());
            check_decoys(&sb.folder, &expected);
            assert_eq!(snapshot(&sb.folder).len(), expected.len());
        }

        #[test]
        fn all_crash_points_recover_completely_across_modes() {
            let crash_matrix: [(&str, Caps, &[SavePoint]); 3] = [
                ("exchange", MODES[0].1, &[SavePoint::Journaled, SavePoint::Exchanged]),
                (
                    "two_step_noreplace",
                    MODES[1].1,
                    &[SavePoint::Journaled, SavePoint::Aside, SavePoint::MovedIn],
                ),
                (
                    "two_step_link",
                    MODES[2].1,
                    &[SavePoint::Journaled, SavePoint::Aside, SavePoint::MovedIn],
                ),
            ];
            let mut tested = 0;
            for (mode_name, caps, points) in crash_matrix {
                for &crash_at in points {
                    let sb = Sandbox::new(&format!("crash-{mode_name}"));
                    let expected_decoys = plant_decoys(&sb.folder);
                    let target = sb.folder.join("x.cnvl");
                    let h0 = create_inner(&target, b"OLD", &sb.journal, caps, &mut |_| {}).unwrap();
                    let crashed = std::cell::Cell::new(false);
                    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        let mut hook = |pt: SavePoint| {
                            if pt == crash_at {
                                crashed.set(true);
                                panic!("simulated crash");
                            }
                        };
                        save_inner(&h0, b"NEW", &sb.journal, caps, &mut hook)
                    }));
                    assert!(result.is_err() && crashed.get());

                    let log = recover_inner(&sb.journal, caps);
                    assert!(!log.is_empty(), "{mode_name} left empty recovery log");
                    let content = fs::read(&target).unwrap();
                    assert!(content == b"OLD" || content == b"NEW");
                    check_decoys(&sb.folder, &expected_decoys);
                    assert_eq!(snapshot(&sb.folder).len(), expected_decoys.len() + 1);
                    assert!(snapshot(&sb.journal).is_empty());
                    tested += 1;
                }
            }
            assert_eq!(tested, 8);
        }

        #[test]
        fn interrupted_create_and_unavailable_folder_recovery() {
            let sb = Sandbox::new("rec-unavail");
            let caps = MODES[0].1;
            let expected_decoys = plant_decoys(&sb.folder);

            // Interrupted create drops unused sidecar and keeps decoys.
            let target = sb.folder.join("created.cnvl");
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut hook = |pt: SavePoint| {
                    if pt == SavePoint::Journaled {
                        panic!("crash during create");
                    }
                };
                let _ = create_inner(&target, b"CREATED", &sb.journal, caps, &mut hook);
            }));
            assert!(res.is_err());
            assert_eq!(recover_inner(&sb.journal, caps), vec!["drop_unused_create"]);
            assert!(!target.exists());
            check_decoys(&sb.folder, &expected_decoys);
            assert!(snapshot(&sb.journal).is_empty());

            // Simulate an entry for an unplugged mount/folder: journal entry kept until folder returns.
            let usb_dir = sb.root.join("usb");
            fs::create_dir_all(&usb_dir).unwrap();
            let usb_file = usb_dir.join("note.cnvl");
            let h_usb = create_inner(&usb_file, b"USB-OLD", &sb.journal, caps, &mut |_| {}).unwrap();
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut hook = |pt: SavePoint| {
                    if pt == SavePoint::Exchanged {
                        panic!("crash on usb");
                    }
                };
                save_inner(&h_usb, b"USB-NEW", &sb.journal, caps, &mut hook)
            }));
            let usb_parked = sb.root.join("usb-unplugged");
            fs::rename(&usb_dir, &usb_parked).unwrap();

            let skipped = recover_inner(&sb.journal, caps);
            assert_eq!(skipped.len(), 1);
            assert!(skipped[0].starts_with("kept_unavailable:"));
            assert_eq!(snapshot(&sb.journal).len(), 1);

            fs::rename(&usb_parked, &usb_dir).unwrap();
            let done = recover_inner(&sb.journal, caps);
            assert_eq!(done, vec!["drop_old_after_exchange"]);
            assert_eq!(fs::read(&usb_file).unwrap(), b"USB-NEW");
            assert!(snapshot(&sb.journal).is_empty());
        }

        #[test]
        fn crash_during_rollback_and_escaped_paths_recover() {
            let sb = Sandbox::new("rec-rollback-escape");
            let caps = MODES[0].1;
            let expected_decoys = plant_decoys(&sb.folder);
            let target = sb.folder.join("my \"quoted\"\\canvas.cnvl");
            let h0 = create_inner(&target, b"OURS", &sb.journal, caps, &mut |_| {}).unwrap();
            let foreign = sb.elsewhere.join("foreign.cnvl");
            fs::write(&foreign, b"FOREIGN").unwrap();

            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut swapped = false;
                let mut hook = |pt: SavePoint| {
                    if pt == SavePoint::Journaled && !swapped {
                        swapped = true;
                        fs::rename(&foreign, &target).unwrap();
                    } else if pt == SavePoint::BeforeRollback {
                        panic!("crash right before rollback");
                    }
                };
                save_inner(&h0, b"NEW", &sb.journal, caps, &mut hook)
            }));
            assert!(res.is_err());

            let log = recover_inner(&sb.journal, caps);
            assert_eq!(log, vec!["rolled_back_foreign"]);
            assert_eq!(fs::read(&target).unwrap(), b"FOREIGN");
            assert_eq!(snapshot(&sb.folder).len(), expected_decoys.len() + 1);
            check_decoys(&sb.folder, &expected_decoys);
            assert!(snapshot(&sb.journal).is_empty());
        }

        #[test]
        fn recovery_skips_in_flight_save_and_create() {
            for (mode_name, caps) in MODES {
                let sb = Sandbox::new(&format!("rec-active-{mode_name}"));

                let stale_target = sb.folder.join("stale.cnvl");
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let mut hook = |pt: SavePoint| {
                        if pt == SavePoint::Journaled {
                            panic!("simulated crash");
                        }
                    };
                    let _ = create_inner(&stale_target, b"STALE", &sb.journal, caps, &mut hook);
                }));
                assert_eq!(snapshot(&sb.journal).len(), 1);

                let created_path = sb.folder.join("created.cnvl");
                let mut create_log = Vec::new();
                let h_created = create_inner(
                    &created_path,
                    b"CREATED",
                    &sb.journal,
                    caps,
                    &mut |pt| {
                        if pt == SavePoint::Journaled {
                            create_log = recover_inner(&sb.journal, caps);
                        }
                    },
                )
                .unwrap_or_else(|e| panic!("{mode_name} create failed during recovery: {e:?}"));
                assert_eq!(fs::read(&created_path).unwrap(), b"CREATED");
                assert!(create_log.iter().any(|entry| entry.starts_with("skipped_active:")));
                assert!(create_log.iter().any(|entry| entry == "drop_unused_create"));
                assert!(!stale_target.exists());
                assert!(snapshot(&sb.journal).is_empty());

                let mut save_logs = Vec::new();
                let (outcome, _) = save_inner(&h_created, b"UPDATED", &sb.journal, caps, &mut |pt| {
                    if matches!(pt, SavePoint::Journaled | SavePoint::Exchanged | SavePoint::Aside) {
                        save_logs.push(recover_inner(&sb.journal, caps));
                    }
                });
                assert!(
                    matches!(outcome, SaveOutcome::Saved(_)),
                    "{mode_name} save failed during recovery: {outcome:?}"
                );
                assert_eq!(fs::read(&created_path).unwrap(), b"UPDATED");
                assert_eq!(save_logs.len(), 2);
                for log in &save_logs {
                    assert!(log.iter().any(|entry| entry.starts_with("skipped_active:")));
                }
                assert!(snapshot(&sb.journal).is_empty());
            }
        }
    }

    pub(crate) mod rename {
        use super::super::linux::{move_noreplace, rename_inner, MoveResult};
        use super::*;

        #[test]
        fn ten_rename_cases_and_save_after_rename() {
            let sb = Sandbox::new("rename");
            let file_a = sb.folder.join("alpha.cnvl");
            let file_taken = sb.folder.join("taken.cnvl");
            let h0 = create(&file_a, b"ALPHA-DATA", &sb.journal).unwrap();
            create(&file_taken, b"TAKEN-DATA", &sb.journal).unwrap();

            // 1-6: invalid names refused, original intact.
            for bad in ["", "   ", ".", "..", ".hidden.cnvl", "sub/name.cnvl", "bad\0name.cnvl"] {
                assert_eq!(rename(&h0, bad), Err(RenameError::Invalid));
                assert_eq!(fs::read(&file_a).unwrap(), b"ALPHA-DATA");
            }

            // 7: taken name refused, both files intact.
            assert_eq!(rename(&h0, "taken.cnvl"), Err(RenameError::Taken));
            assert_eq!(fs::read(&file_a).unwrap(), b"ALPHA-DATA");
            assert_eq!(fs::read(&file_taken).unwrap(), b"TAKEN-DATA");

            // 8: unsupported without no-replace or hard links.
            let no_caps = Caps { exchange: false, noreplace: false, link: false };
            assert_eq!(rename_inner(&h0, "beta.cnvl", no_caps), Err(RenameError::Unsupported));

            // 9: case-only rename works (both on case-sensitive and case-insensitive FS).
            let h1 = rename(&h0, "Alpha.cnvl").unwrap();
            assert!(!file_a.exists());
            let file_cap = sb.folder.join("Alpha.cnvl");
            assert_eq!(fs::read(&file_cap).unwrap(), b"ALPHA-DATA");

            // 10: regular rename via link fallback + saving after rename writes to new path only.
            let link_only = Caps { exchange: false, noreplace: false, link: true };
            let h2 = rename_inner(&h1, "Beta.cnvl", link_only).unwrap();
            assert!(!file_cap.exists());
            let file_b = sb.folder.join("Beta.cnvl");
            assert_eq!(fs::read(&file_b).unwrap(), b"ALPHA-DATA");

            let SaveOutcome::Saved(h3) = save(&h2, b"BETA-EDITED", &sb.journal) else {
                panic!("save after rename failed");
            };
            assert!(!file_a.exists() && !file_cap.exists());
            assert_eq!(fs::read(&file_b).unwrap(), b"BETA-EDITED");
            assert_eq!(h3.path, fs::canonicalize(&file_b).unwrap().to_string_lossy());

            // 11: path-based rename for closed list entries.
            let h4 = rename_path(&file_b, "Gamma.cnvl").unwrap();
            assert!(!file_b.exists());
            assert_eq!(fs::read(sb.folder.join("Gamma.cnvl")).unwrap(), b"BETA-EDITED");
            assert_eq!(h4.stamp, open(&sb.folder.join("Gamma.cnvl")).unwrap().handle.stamp);
        }

        #[test]
        fn link_fallback_removes_new_link_when_unlinking_source_fails() {
            let sb = Sandbox::new("link-rollback");
            let ro_dir = sb.folder.join("ro_dir");
            fs::create_dir_all(&ro_dir).unwrap();
            let a = ro_dir.join("orig.cnvl");
            fs::write(&a, b"KEEP").unwrap();
            let b = sb.elsewhere.join("dest.cnvl");

            fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o500)).unwrap();
            let link_only = Caps { exchange: false, noreplace: false, link: true };
            let (res, _) = move_noreplace(&a, &b, link_only);
            fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o700)).unwrap();

            assert!(matches!(res, MoveResult::Failed(_)), "{res:?}");
            assert_eq!(fs::read(&a).unwrap(), b"KEEP");
            assert!(!b.exists(), "duplicate link {b:?} must be rolled back");
        }

        #[test]
        fn move_noreplace_and_directory_rename_preserve_existing_entries() {
            let sb = Sandbox::new("move-noreplace-path");
            let sub_a = sb.folder.join("Physics");
            let sub_b = sb.folder.join("Archive");
            fs::create_dir_all(&sub_a).unwrap();
            fs::create_dir_all(&sub_b).unwrap();
            fs::write(sub_a.join("Waves.cnvl"), b"WAVES").unwrap();
            fs::write(sub_b.join("Existing.cnvl"), b"KEEP").unwrap();

            for bad in [" .hidden", "bad\\name"] {
                assert_eq!(rename_path(&sub_a, bad), Err(RenameError::Invalid));
            }

            rename_path(&sub_a, "Science").unwrap();
            let science = sb.folder.join("Science");
            assert!(!sub_a.exists());
            assert_eq!(fs::read(science.join("Waves.cnvl")).unwrap(), b"WAVES");

            let moved_file = sub_b.join("Waves.cnvl");
            move_noreplace_path(&science.join("Waves.cnvl"), &moved_file).unwrap();
            assert!(!science.join("Waves.cnvl").exists());
            assert_eq!(fs::read(&moved_file).unwrap(), b"WAVES");

            let collision_file = sb.folder.join("Extra.cnvl");
            fs::write(&collision_file, b"NEW").unwrap();
            assert_eq!(
                move_noreplace_path(&collision_file, &sub_b.join("Existing.cnvl")),
                Err(MovePathError::Exists)
            );
            assert_eq!(fs::read(&collision_file).unwrap(), b"NEW");
            assert_eq!(fs::read(sub_b.join("Existing.cnvl")).unwrap(), b"KEEP");

            let dest_dir = sub_b.join("Science");
            move_noreplace_path(&science, &dest_dir).unwrap();
            assert!(!science.exists());
            assert!(dest_dir.is_dir());

            let extra_dir = sb.folder.join("ScienceDup");
            fs::create_dir_all(&extra_dir).unwrap();
            assert_eq!(move_noreplace_path(&extra_dir, &dest_dir), Err(MovePathError::Exists));
            assert_eq!(
                move_noreplace_path(&sb.folder.join("Missing.cnvl"), &sub_b.join("Missing.cnvl")),
                Err(MovePathError::NotFound)
            );
        }
    }
}
