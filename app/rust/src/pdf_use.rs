use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::Path;
use std::time::Duration;

const RECENT: Duration = Duration::from_secs(24 * 60 * 60);

pub(crate) fn unused(root: &Path, folder: &Path) -> io::Result<Vec<String>> {
    let mut spare = Vec::new();
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let Ok(name) = entry.file_name().into_string() else { continue; };
        let about = entry.metadata()?;
        let old = about.modified()?.elapsed().is_ok_and(|age| age > RECENT);
        if about.is_file() && old && copy_mark(&name).is_some() { spare.push(name); }
    }
    if spare.is_empty() { return Ok(spare); }
    let mut used = HashSet::new();
    collect_used(root, &mut used)?;
    spare.retain(|name| copy_mark(name).is_some_and(|mark| !used.contains(mark)));
    spare.sort();
    Ok(spare)
}

fn copy_mark(name: &str) -> Option<&str> {
    if let Some(key) = name.strip_prefix("Recording ").and_then(|s| s.strip_suffix(".opus")) {
        return (key.len() == 16 && key.bytes().all(|byte| byte.is_ascii_hexdigit())).then_some(key);
    }
    let (_, mark) = name.strip_suffix(".pdf")?.rsplit_once(' ')?;
    (mark.len() == 8 && mark.bytes().all(|byte| byte.is_ascii_hexdigit())).then_some(mark)
}

fn collect_used(folder: &Path, used: &mut HashSet<String>) -> io::Result<()> {
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            collect_used(&entry.path(), used)?;
        } else if kind.is_file() {
            let named = entry.path().extension().is_some_and(|end| end.eq_ignore_ascii_case("cnvl"));
            let mut file = File::open(entry.path())?;
            let mut bytes = Vec::new();
            file.by_ref().take(6).read_to_end(&mut bytes)?;
            if !named && !canvas_format::is_canvas(&bytes) || canvas_format::is_before_pdfs(&bytes) { continue; }
            file.read_to_end(&mut bytes)?;
            let links = canvas_format::copied_media(&bytes).map_err(io::Error::other)?;
            used.extend(links.iter().filter_map(|link| copy_mark(link)).map(String::from));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::SystemTime;

    use canvas_editor::Session;
    use canvas_model::pdf::{PageRange, PdfLink};

    struct Place(PathBuf);

    impl Place {
        fn new(test: &str) -> Self {
            let root = std::env::temp_dir().join(format!("canvelis-pdf-use-{}-{test}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(root.join("PDFs")).unwrap();
            Self(root)
        }
        fn pdf(&self, name: &str, days: u64) {
            let path = self.0.join("PDFs").join(name);
            fs::write(&path, b"book").unwrap();
            File::options().write(true).open(path).unwrap()
                .set_modified(SystemTime::now() - Duration::from_secs(days * 24 * 60 * 60 + 60)).unwrap();
        }
        fn unused(&self) -> io::Result<Vec<String>> { unused(&self.0, &self.0.join("PDFs")) }
    }

    impl Drop for Place {
        fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
    }

    fn canvas_with(link: &str) -> Vec<u8> {
        let mut session = Session::default();
        session.add_pdf("Book", PdfLink::Copy { file_name: link.into() }, vec![PageRange { first: 0, count: 1 }], [0.0, 0.0, 400.0, 400.0]).unwrap();
        saved(&session)
    }

    fn saved(session: &Session) -> Vec<u8> {
        canvas_format::serialize(&session.snapshot(), &session.view.camera, &[7; 16]).unwrap()
    }

    #[test]
    fn only_old_copies_that_no_canvas_uses_are_unused() {
        let place = Place::new("unused");
        for name in ["Live 0000aaaa.pdf", "Trashed 0000bbbb.pdf", "Spare 0000cccc.pdf", "mine.pdf"] { place.pdf(name, 2); }
        place.pdf("Fresh 0000dddd.pdf", 0);
        fs::create_dir_all(place.0.join("Notes")).unwrap();
        fs::create_dir_all(place.0.join(".canvelis-trash/items/1")).unwrap();
        fs::write(place.0.join("Notes/a.cnvl"), canvas_with("Live 0000aaaa.pdf")).unwrap();
        fs::write(place.0.join(".canvelis-trash/items/1/b.cnvl"), canvas_with("Trashed 0000bbbb.pdf")).unwrap();
        fs::write(place.0.join("old.cnvl"), saved(&Session::default())).unwrap();
        assert_eq!(place.unused().unwrap(), ["Spare 0000cccc.pdf"]);
    }

    #[test]
    fn sound_copies_follow_the_same_grace_and_trashed_canvas_rule() {
        let place = Place::new("sounds");
        let mut session = Session::default();
        session.set_viewport(800.0, 600.0);
        let id = session.add_recorder().unwrap();
        assert!(session.set_sound(id, 11, 48000));
        fs::create_dir_all(place.0.join(".canvelis-trash/items/1")).unwrap();
        fs::write(place.0.join(".canvelis-trash/items/1/a.cnvl"), saved(&session)).unwrap();
        for key in [11, 12] { place.pdf(&canvas_format::sound_name(key), 2); }
        place.pdf(&canvas_format::sound_name(13), 0);
        place.pdf("my.opus", 3);
        assert_eq!(place.unused().unwrap(), [canvas_format::sound_name(12)]);
    }

    #[test]
    fn a_canvas_that_cannot_be_read_keeps_every_copy() {
        let place = Place::new("unreadable");
        place.pdf("Spare 0000cccc.pdf", 2);
        let mut newer = canvas_with("Other 0000eeee.pdf");
        newer[4] = 200;
        for bytes in [&newer[..], &newer[..3], b""] {
            fs::write(place.0.join("a.cnvl"), bytes).unwrap();
            assert!(place.unused().is_err());
        }
        fs::remove_file(place.0.join("a.cnvl")).unwrap();
        assert_eq!(place.unused().unwrap().len(), 1);
    }
}
