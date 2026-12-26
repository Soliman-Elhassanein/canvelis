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
        "Website blocking", "website-blocking.json", "canvelis/web_blocking",
    ),
}


def inspect(files, direct):
    seen = {name: set() for name in markers}
    errors = []
    filters = set()
    dex = set()
    android = ("canvelis/web_blocking", "canvelisStyle", "com/canvelis/canvelis/WebFilter;")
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
        elif name == "libweb_filter.so":
            filters.add(str(Path(path).parent))
            if not direct or b"Java_com_canvelis_canvelis_WebFilter_blocked" not in read():
                errors.append(f"Unexpected filter library {path}")
        elif name.endswith(".dex"):
            data = read()
            dex.update(marker for marker in android if marker.encode() in data)
        elif name in ("easylist.txt", "easyprivacy.txt", "yt-shorts.txt") and not direct:
            errors.append(f"Packaged list {path}")
    if direct and filters != seen["libapp.so"]:
        errors.append(f"Missing or unmatched filter libraries {filters}")
    if dex != (set(android) if direct else set()):
        errors.append(f"Unexpected Android blocking markers {dex}")
    if not all(seen.values()) or len(set(map(frozenset, seen.values()))) != 1:
        errors.append(f"Missing or unmatched libraries {seen}")
    if errors:
        raise SystemExit("\n".join(errors))
    print("Checked", *sorted(seen["libapp.so"]))


if __name__ == "__main__":
    artifact = Path(sys.argv[1])
    direct = sys.argv[2:] == ["--direct"]
    if artifact.is_dir():
        inspect(((p, p.read_bytes) for p in artifact.rglob("*") if p.is_file()), direct)
    else:
        with zipfile.ZipFile(artifact) as archive:
            inspect(((p, lambda: archive.read(p)) for p in archive.namelist()), direct)
