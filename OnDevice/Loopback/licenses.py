"""Bundle WireGuard's resolved licenses. DeviceHub carries its own notices."""
import json
import shutil
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[2]
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--locked", "--format-version", "1",
    "--manifest-path", str(root / "OnDevice/Native/Cargo.toml")
], text=True))
destination = root / ".build/loopback/Loopback-Licenses"
destination.mkdir(parents=True, exist_ok=True)
index = ["Native dependencies resolved from OnDevice/Native/Cargo.lock. DeviceHub notices are bundled separately.",
         "Source: https://github.com/Garume/musedive-iphone/tree/main/OnDevice/Loopback", ""]
nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
pending = [next(p["id"] for p in metadata["packages"] if p["name"] == "musedive-native")]
included = set()
while pending:
    item = pending.pop()
    if item not in included:
        included.add(item)
        pending.extend(nodes[item]["dependencies"])
for package in sorted(metadata["packages"], key=lambda p: (p["name"], p["version"])):
    if package["source"] is None or package["id"] not in included:
        continue
    folder = Path(package["manifest_path"]).parent
    files = [p for p in folder.iterdir() if p.name.upper().startswith(("LICENSE", "LICENCE", "COPYRIGHT", "NOTICE", "COPYING"))]
    if package.get("license_file"):
        extra = folder / package["license_file"]
        if extra.exists() and extra not in files:
            files.append(extra)
    # The published boringtun crate omits its workspace-root BSD license.
    # Preserve the license from its .cargo_vcs_info.json commit, recorded below.
    if package["name"] == "boringtun" and package["version"] == "0.7.1" and not files:
        files.append(root / "OnDevice/Loopback/licenses/boringtun-0.7.1.txt")
    target = destination / f"{package['name']}-{package['version']}"
    target.mkdir(exist_ok=True)
    if not files:
        # These pinned crates declare MIT but omit a standalone license file in
        # both the published crate and its recorded source commit. Preserve the
        # actual manifests/source notices, and include the declared MIT terms.
        reviewed = {("jktcp", "0.1.6"), ("ns-keyed-archive", "0.1.5"),
                    ("plist-macro", "0.1.6"), ("r-efi", "5.3.0"), ("r-efi", "6.0.0")}
        if (package["name"], package["version"]) not in reviewed or "MIT" not in package.get("license", ""):
            raise RuntimeError(f"No license files found for {package['name']} {package['version']}")
        terms = (root / ".build/cell-use/.build/devicehub/Licenses/idevice-MIT.txt").read_text()
        terms = terms[terms.index("Permission is hereby granted"):]
        notice = (f"{package['name']} {package['version']}\nSource: {package.get('repository')}\n"
                  f"Authors in package metadata: {', '.join(package.get('authors', []))}\n"
                  f"Declared license: {package.get('license')}\n"
                  "The pinned upstream archive has no standalone license file. Its source and manifests\n"
                  "are retained here to preserve their notices. The declared MIT terms follow.\n\n")
        (target / "LICENSE.txt").write_text(notice + terms)
        for name in ["Cargo.toml", "Cargo.toml.orig", ".cargo_vcs_info.json", "AUTHORS", "README.md"]:
            if (folder / name).is_file(): shutil.copyfile(folder / name, target / name)
        if (folder / "src").is_dir(): shutil.copytree(folder / "src", target / "src", dirs_exist_ok=True)
    for source in files:
        if source.is_dir():
            shutil.copytree(source, target / source.name, dirs_exist_ok=True)
        else:
            shutil.copyfile(source, target / source.name)
    index.append(f"{package['name']} {package['version']}: {package.get('license')}; {package.get('repository')}")
(destination / "README.txt").write_text("\n".join(index) + "\n")
print(f"Bundled licenses for {len(index) - 3} packages")
