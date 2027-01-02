import json
import subprocess
from pathlib import Path

app = Path(__file__).resolve().parents[1] / "app"
metadata = json.loads(subprocess.check_output(
    ["cargo", "metadata", "--locked", "--format-version", "1"], cwd=app / "rust"
))
project = (app.parent / "LICENSE").read_text()
apache = (app / "vendor/wgpu-hal/LICENSE.APACHE").read_text()
entries = {project.strip(): ["Canvelis"]}
miniaudio = (app / "vendor/miniaudio/miniaudio.h").read_text()
notice = miniaudio[miniaudio.rindex("Copyright 2026 David Reid"):miniaudio.rindex("*/")]
entries[notice.strip()] = ["miniaudio 0.11.26"]
for library, version in [("opus", "1.6.1"), ("ogg", "1.3.6")]:
    entries[(app / "vendor" / library / "COPYING").read_text().strip()] = [f"lib{library} {version}"]
for package in metadata["packages"]:
    root = Path(package["manifest_path"]).parent
    name = f"{package['name']} {package['version']}"
    if package["name"] == "lua-src":
        header, = root.glob("lua-5.4.*/lua.h")
        source = header.read_text()
        start = source.rindex("* Copyright (C)")
        notice = source[start:source.index("\n***", start)]
        entries["\n".join(line[2:] for line in notice.splitlines())] = ["Lua " + header.parent.name.removeprefix("lua-")]
    texts = [
        file.read_text().strip() for file in sorted(root.iterdir())
        if file.name.lower().startswith(("license", "copying", "unlicense", "notice")) and file.is_file()
    ]
    if root.is_relative_to(app / "rust"):
        texts = [project]
    if not texts:
        declared = package["license"]
        if "Apache-2.0" in declared.split(" OR "):
            texts = [apache]
        elif declared == "MIT":
            texts = [package["repository"] + "\n\n" + project[project.index("Permission is hereby granted"):]]
        else:
            raise ValueError(name)
    for text in texts:
        normalized = "\n".join(line.rstrip() for line in text.strip().splitlines())
        entries.setdefault(normalized, []).append(name)

separator = "\n" + "-" * 80 + "\n"
(app / "NOTICES").write_text(separator.join(
    "\n".join(names) + "\n\n" + text for text, names in entries.items()
) + "\n")
