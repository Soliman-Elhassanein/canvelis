use std::fs;
use std::path::PathBuf;

use canvelis_core::api::{lua_answer, lua_cancel, lua_close, lua_inspect, lua_load, lua_start};

struct Folder(PathBuf);

impl Drop for Folder {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

#[test]
fn an_approved_package_can_be_stopped_reloaded_and_removed() {
    let folder = Folder(std::env::temp_dir().join(format!("canvelis-lua-{}", std::process::id())));
    fs::create_dir(&folder.0).unwrap();
    let path = || folder.0.to_str().unwrap().to_owned();
    let entry = folder.0.join("main.lua");
    let manifest = folder.0.join("manifest.json");
    let json = r#"{"id":"test.tools","name":"Tools","api":1,"version":"1","entry":"main.lua"}"#;
    fs::write(&manifest, json).unwrap();
    assert_eq!(lua_inspect(path()).unwrap_err().problem, "missing");
    let source = "canvelis.command{id='go',title='Go',run=function() canvelis.map.selection() end}";
    fs::write(&entry, source).unwrap();
    let approved = lua_inspect(path()).unwrap().digest;
    fs::write(&entry, "error('changed')").unwrap();
    assert_eq!(lua_load(path(), approved.clone()).unwrap_err().problem, "changed");
    fs::write(&entry, source).unwrap();
    fs::write(&manifest, json.replace("Tools", "Other")).unwrap();
    assert_eq!(lua_load(path(), approved.clone()).unwrap_err().problem, "changed");
    fs::write(&manifest, json).unwrap();
    for _ in 0..10 {
        let loaded = lua_load(path(), approved.clone()).unwrap();
        let handle = loaded.handle;
        let start = |call| lua_start(handle, call, "go".into(), false);
        let first = start(2).unwrap().unwrap();
        lua_cancel(handle, 2);
        let next = start(3).unwrap().unwrap();
        let answer = |id| lua_answer(handle, id, "ready".into(), None, None);
        assert_eq!(answer(first.id).unwrap_err().problem, "cancelled");
        assert!(answer(next.id).unwrap().is_none());
        let last = start(4).unwrap().unwrap();
        lua_close(handle);
        lua_close(handle);
        assert_eq!(answer(last.id).unwrap_err().problem, "closed");
        assert_eq!(start(5).unwrap_err().problem, "closed");
    }
    let mut loaded = std::thread::scope(|scope| {
        let jobs: Vec<_> = (0..20)
            .map(|_| scope.spawn(|| lua_load(path(), approved.clone())))
            .collect();
        jobs.into_iter()
            .filter_map(|job| match job.join().unwrap() {
                Ok(offer) => Some(offer.handle),
                Err(fault) => {
                    assert_eq!(fault.problem, "memory");
                    None
                }
            })
            .collect::<Vec<_>>()
    });
    assert_eq!(loaded.len(), 16);
    lua_close(loaded.pop().unwrap());
    fs::write(&entry, "error('startup')").unwrap();
    let bad = lua_inspect(path()).unwrap().digest;
    assert_eq!(lua_load(path(), bad).unwrap_err().problem, "script");
    fs::write(&entry, source).unwrap();
    lua_close(lua_load(path(), approved).unwrap().handle);
    for handle in loaded {
        lua_close(handle);
    }
    #[cfg(unix)]
    {
        let link = folder.0.join("alias");
        std::os::unix::fs::symlink(&folder.0, &link).unwrap();
        assert_eq!(lua_inspect(format!("{}/", link.display())).unwrap_err().problem, "missing");
        fs::rename(&manifest, folder.0.join("original.json")).unwrap();
        std::os::unix::fs::symlink("original.json", &manifest).unwrap();
        assert_eq!(lua_inspect(path()).unwrap_err().problem, "missing");
        fs::remove_file(&manifest).unwrap();
        fs::write(&manifest, json).unwrap();
        fs::rename(&entry, folder.0.join("other.lua")).unwrap();
        std::os::unix::fs::symlink("other.lua", &entry).unwrap();
        assert_eq!(lua_inspect(path()).unwrap_err().problem, "missing");
    }
}
