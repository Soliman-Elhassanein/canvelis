use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

use sha2::{Digest, Sha256};

use crate::api::PdfCopyProblem::{self, *};

const CHUNK: usize = 1 << 20;
const MAX_STEM_BYTES: usize = 150;

pub(crate) fn copy(source: &Path, folder: &Path) -> Result<String, PdfCopyProblem> {
    let mark = fingerprint(source).map_err(|_| CannotRead)?;
    if let Some(name) = already_copied(source, folder, &mark).map_err(|_| CannotRead)? {
        return Ok(name);
    }
    fs::create_dir_all(folder).map_err(write_problem)?;
    let part = Part::new(folder);
    let mark = write_copy(source, &part.0)?;
    let name = reserve_name(folder, &stem(source), &mark).map_err(write_problem)?;
    let target = folder.join(&name);
    fs::rename(&part.0, &target).map_err(|error| {
        let _ = fs::remove_file(&target);
        write_problem(error)
    })?;
    Ok(name)
}

struct Part(PathBuf);

impl Part {
    fn new(folder: &Path) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        Self(folder.join(format!(".canvelis-{}-{}.tmp", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))))
    }
}

impl Drop for Part {
    fn drop(&mut self) { let _ = fs::remove_file(&self.0); }
}

fn write_problem(error: io::Error) -> PdfCopyProblem {
    if matches!(error.kind(), ErrorKind::StorageFull | ErrorKind::QuotaExceeded) { NoSpace } else { CannotWrite }
}

fn short(hash: Sha256) -> String {
    hash.finalize().iter().take(4).map(|byte| format!("{byte:02x}")).collect()
}

fn fingerprint(source: &Path) -> io::Result<String> {
    let mut hash = Sha256::new();
    each_chunk(source, |bytes| { hash.update(bytes); Ok(()) })?;
    Ok(short(hash))
}

fn each_chunk(source: &Path, mut use_chunk: impl FnMut(&[u8]) -> io::Result<()>) -> io::Result<()> {
    let mut file = File::open(source)?;
    let mut chunk = vec![0; CHUNK];
    loop {
        match file.read(&mut chunk)? {
            0 => return Ok(()),
            size => use_chunk(&chunk[..size])?,
        }
    }
}

fn write_copy(source: &Path, part: &Path) -> Result<String, PdfCopyProblem> {
    let mut out = OpenOptions::new().write(true).create_new(true).open(part).map_err(write_problem)?;
    let mut hash = Sha256::new();
    let mut failed_write = None;
    each_chunk(source, |bytes| {
        hash.update(bytes);
        out.write_all(bytes).map_err(|error| {
            failed_write = Some(write_problem(error));
            io::Error::from(ErrorKind::Other)
        })
    }).map_err(|_| failed_write.unwrap_or(CannotRead))?;
    out.sync_all().map_err(write_problem)?;
    Ok(short(hash))
}

fn already_copied(source: &Path, folder: &Path, mark: &str) -> io::Result<Option<String>> {
    let Ok(entries) = fs::read_dir(folder) else { return Ok(None); };
    let ending = format!(" {mark}.pdf");
    let mut names: Vec<String> = entries.flatten()
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| name.ends_with(&ending))
        .collect();
    names.sort();
    for name in names {
        if starts_with(&folder.join(&name), source)? { return Ok(Some(name)); }
    }
    Ok(None)
}

fn starts_with(copy: &Path, source: &Path) -> io::Result<bool> {
    let Ok(copy) = File::open(copy) else { return Ok(false); };
    let mut copy = BufReader::with_capacity(CHUNK, copy);
    let mut seen = vec![0; CHUNK];
    let mut same = true;
    each_chunk(source, |bytes| {
        same = same && copy.read_exact(&mut seen[..bytes.len()]).is_ok() && seen[..bytes.len()] == *bytes;
        Ok(())
    })?;
    Ok(same)
}

fn stem(source: &Path) -> String {
    let name = source.file_stem().unwrap_or_default().to_string_lossy();
    let safe: String = name.chars()
        .map(|c| if c.is_control() || r#"<>:"/\|?*"#.contains(c) { '_' } else { c })
        .collect();
    let safe = safe.trim().trim_start_matches('.');
    let safe = safe[..safe.floor_char_boundary(MAX_STEM_BYTES)].trim();
    if safe.is_empty() { "PDF".into() } else { safe.into() }
}

fn reserve_name(folder: &Path, stem: &str, mark: &str) -> io::Result<String> {
    let mut name = format!("{stem} {mark}.pdf");
    for number in 2.. {
        match OpenOptions::new().write(true).create_new(true).open(folder.join(&name)) {
            Err(error) if error.kind() == ErrorKind::AlreadyExists => name = format!("{stem} {number} {mark}.pdf"),
            made => return made.map(|_| name),
        }
    }
    unreachable!("some number is free")
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Place(PathBuf);

    impl Place {
        fn new(test: &str) -> Self {
            let root = std::env::temp_dir().join(format!("canvelis-pdf-copy-{}-{test}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            Self(root)
        }
        fn folder(&self) -> PathBuf { self.0.join("PDFs") }
        fn source(&self, name: &str, bytes: &[u8]) -> PathBuf {
            let path = self.0.join(name);
            fs::write(&path, bytes).unwrap();
            path
        }
        fn copies(&self) -> Vec<String> {
            let mut names: Vec<_> = fs::read_dir(self.folder()).unwrap()
                .map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
            names.sort();
            names
        }
    }

    impl Drop for Place {
        fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
    }

    #[test]
    fn a_copy_has_the_same_bytes_and_leaves_the_original_alone() {
        let place = Place::new("same");
        let bytes: Vec<u8> = (0..CHUNK * 2 + 7).map(|i| (i % 251) as u8).collect();
        let source = place.source("Physics.pdf", &bytes);
        let name = copy(&source, &place.folder()).unwrap();
        assert!(name.starts_with("Physics ") && name.ends_with(".pdf") && name.len() == "Physics 12345678.pdf".len());
        assert_eq!(fs::read(place.folder().join(&name)).unwrap(), bytes);
        assert_eq!(fs::read(&source).unwrap(), bytes);
        assert_eq!(place.copies(), [name]);
    }

    #[test]
    fn the_same_book_uses_its_copy_again_after_marks_and_under_another_name() {
        let place = Place::new("again");
        let first = copy(&place.source("Physics.pdf", b"book"), &place.folder()).unwrap();
        OpenOptions::new().append(true).open(place.folder().join(&first)).unwrap().write_all(b" marks").unwrap();
        assert_eq!(copy(&place.source("Download (1).pdf", b"book"), &place.folder()).unwrap(), first);
        assert_eq!(place.copies(), [first]);
    }

    #[test]
    fn a_copy_whose_start_changed_is_not_used_again() {
        let place = Place::new("changed");
        let source = place.source("Physics.pdf", b"book");
        let first = copy(&source, &place.folder()).unwrap();
        for changed in [&b"boom marks"[..], b"bo"] {
            fs::write(place.folder().join(&first), changed).unwrap();
            let next = copy(&source, &place.folder()).unwrap();
            assert_eq!(next, first.replace("Physics ", "Physics 2 "));
            assert_eq!(fs::read(place.folder().join(&next)).unwrap(), b"book");
            assert_eq!(fs::read(place.folder().join(&first)).unwrap(), changed);
        }
    }

    #[test]
    fn copies_made_at_the_same_time_never_overwrite_each_other() {
        let place = Place::new("race");
        let books: Vec<_> = (0..8).map(|n| place.source(&format!("{n}.pdf"), &vec![7; CHUNK])).collect();
        let folder = place.folder();
        let names: Vec<_> = std::thread::scope(|scope| {
            let copies: Vec<_> = books.iter().map(|book| scope.spawn(|| copy(book, &folder).unwrap())).collect();
            copies.into_iter().map(|copy| copy.join().unwrap()).collect()
        });
        for name in place.copies() {
            assert!(names.contains(&name));
            assert_eq!(fs::read(folder.join(name)).unwrap().len(), CHUNK);
        }
    }

    #[test]
    fn a_failed_copy_leaves_nothing_behind() {
        let place = Place::new("failed");
        assert_eq!(copy(&place.0.join("gone.pdf"), &place.folder()), Err(CannotRead));
        let blocked = place.source("a file", b"");
        assert_eq!(copy(&place.source("Physics.pdf", b"book"), &blocked), Err(CannotWrite));
        assert!(!place.folder().exists());
    }

    #[test]
    fn copy_names_are_allowed_on_every_platform() {
        assert_eq!(stem(Path::new("/a/What: is <this>?.pdf")), "What_ is _this__");
        assert_eq!(stem(Path::new("/a/..hidden.pdf")), "hidden");
        assert_eq!(stem(Path::new("/a/  .pdf")), "PDF");
        let long = "é".repeat(100);
        assert_eq!(stem(Path::new(&format!("/a/{long}.pdf"))), "é".repeat(75));
    }
}
