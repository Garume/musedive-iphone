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
index = ["WireGuard dependencies resolved from OnDevice/Native/Cargo.lock. DeviceHub notices are bundled separately.",
         "Source: https://github.com/Garume/musedive-iphone/tree/main/OnDevice/Loopback", ""]
nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
pending = [next(p["id"] for p in metadata["packages"] if p["name"] == "musedive-loopback")]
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
    if not files:
        raise RuntimeError(f"No license files found for {package['name']} {package['version']}")
    target = destination / f"{package['name']}-{package['version']}"
    target.mkdir(exist_ok=True)
    for source in files:
        if source.is_dir():
            shutil.copytree(source, target / source.name, dirs_exist_ok=True)
        else:
            shutil.copyfile(source, target / source.name)
    index.append(f"{package['name']} {package['version']}: {package.get('license')}; {package.get('repository')}")
(destination / "README.txt").write_text("\n".join(index) + "\n")
print(f"Bundled licenses for {len(index) - 3} packages")
