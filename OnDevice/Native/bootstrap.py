"""Apply an exact, pinned native dependency graph. Refuse unknown local edits."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
SDK = ROOT / ".build/cell-use"
HUB = SDK / ".build/devicehub"


def run(*args, cwd=HUB):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    contract = json.loads((HERE / "dependencies.json").read_text())
    original = json.loads((SDK / "dependencies.json").read_text())["deviceHub"]
    HUB.parent.mkdir(exist_ok=True)
    if not HUB.exists():
        run("git", "clone", "--no-checkout", original["repository"], str(HUB), cwd=ROOT)
        run("git", "checkout", "--detach", contract["revision"])
    if run("git", "rev-parse", "HEAD") != contract["revision"]:
        raise RuntimeError("Unexpected DeviceHub revision; preserve the checkout and inspect it.")
    patch = HERE / "devicehub.patch"
    if digest(patch) != contract["patchSHA256"]:
        raise RuntimeError("DeviceHub patch checksum differs.")
    expected = contract["files"]
    changed = set(run("git", "diff", "HEAD", "--name-only").splitlines())
    # Include new patch files, whether or not git's intent-to-add index exists.
    changed.update(run("git", "ls-files", "--others", "--exclude-standard").splitlines())
    if changed and not (changed == set(expected) and all((HUB / f).is_file() and digest(HUB / f) == h for f, h in expected.items())):
        base = original["probePatch"]
        if changed != set(base["files"]) or not all(digest(HUB / f) == h["after"] for f, h in base["files"].items()):
            raise RuntimeError("DeviceHub contains unknown edits. No automatic overwrite.")
        run("git", "apply", "--reverse", str(SDK / base["path"]))
        changed = set()
    if not changed:
        run("git", "apply", "--check", str(patch))
        run("git", "apply", str(patch))
        (HUB / "Vendor/patches/idevice-device-hub.patch").write_bytes((HERE / "idevice.patch").read_bytes())
    if not all(digest(HUB / f) == h for f, h in expected.items()):
        raise RuntimeError("Native dependency content differs from the recorded contract.")
    subprocess.run([sys.executable, str(HUB / "BuildSupport/bootstrap_idevice.py")], check=True)
    print("MuseDive native source graph verified.")


if __name__ == "__main__":
    main()
