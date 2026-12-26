import sys
import zipfile
from pathlib import Path

markers = {
    "libcanvelis_core.so": (
        "web_blocking_load", "web_blocking_check", "web_blocking_css",
        "! Title: EasyList", "! Title: EasyPrivacy", "! Youtube Shorts",
    ),
    "libapp.so": (
        "Block ads", "Block known third-party trackers", "Hide YouTube Shorts",
        "Website blocking", "website-blocking.json",
    ),
}


def inspect(files, direct):
    seen = {name: set() for name in markers}
    errors = []
    for path, read in files:
        name = Path(path).name
        if name in markers:
            seen[name].add(str(Path(path).parent))
            data = read()
            if not data.startswith(b"\x7fELF"):
                errors.append(f"{path} is not ELF")
            for marker in markers[name]:
                if (marker.encode() in data) != direct:
                    errors.append(f"{path} {'missing' if direct else 'contains'} {marker}")
        elif name in ("easylist.txt", "easyprivacy.txt", "yt-shorts.txt") and not direct:
            errors.append(f"Packaged list {path}")
    if not all(seen.values()) or len(set(map(frozenset, seen.values()))) != 1:
        errors.append(f"Missing or unmatched libraries {seen}")
    if errors:
        raise SystemExit("\n".join(errors))
    print("Checked", *sorted(seen["libapp.so"]))


if __name__ == "__main__":
    artifact = Path(sys.argv[1])
    direct = sys.argv[2:] == ["--direct"]
    if artifact.is_dir():
        inspect(((p, p.read_bytes) for p in artifact.rglob("*.so")), direct)
    else:
        with zipfile.ZipFile(artifact) as archive:
            inspect(((p, lambda: archive.read(p)) for p in archive.namelist()), direct)
