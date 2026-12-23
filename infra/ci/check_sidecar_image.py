#!/usr/bin/env python3
"""Fails when the builder sidecar's image does not contain exactly the npm packages it loads (BCHAT-070).

    python infra/ci/check_sidecar_image.py <image>
    python infra/ci/check_sidecar_image.py --self-test

The whole file system of the image is read (docker export; nothing in the image is run), so a package counts wherever it lies: pnpm's
store, the base image's npm, a copied folder. `require('x')` failing proves nothing: pnpm hides packages that are present. The expected
names are in builders/sidecar/runtime-packages.txt.
"""
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
LIST = os.path.join(ROOT, "builders", "sidecar", "runtime-packages.txt")
OWN = "repo/builders/sidecar/package.json"  # the sidecar itself


def expected():
    with open(LIST, encoding="utf-8") as f:
        return {line.strip() for line in f if line.strip() and not line.startswith("#")}


def packages(tar):
    """Package name -> paths of every package.json in the archive that describes a package. Raises when one cannot be read."""
    found = {}
    for member in tar:
        path = member.name.removeprefix("./")
        if os.path.basename(path) != "package.json" or not (member.isfile() or member.islnk()) or path == OWN:
            continue
        data = json.loads(tar.extractfile(member).read().decode("utf-8-sig"))
        # The folder is the name for a package.json without one; {"type": "module"} inside a package's dist is not a package.
        parts = os.path.dirname(path).split("/")
        folder = "/".join(parts[-2:]) if len(parts) > 1 and parts[-2].startswith("@") else parts[-1]
        installed = path.endswith(f"node_modules/{folder}/package.json")
        if installed or (data.get("name") and data.get("version")):
            found.setdefault(data.get("name") or folder, []).append("/" + path)
    return found


def compare(found, want):
    errors = [f"unexpected package {name}: {', '.join(sorted(paths)[:3])}" for name, paths in sorted(found.items()) if name not in want]
    return errors + [f"{name} is on the list but not in the image" for name in sorted(want - set(found))]


def read_image(image):
    container = subprocess.run(["docker", "create", image], capture_output=True, text=True, check=True).stdout.strip()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "image.tar")
            subprocess.run(["docker", "export", "-o", path, container], check=True)
            with tarfile.open(path) as tar:
                return packages(tar)
    finally:
        subprocess.run(["docker", "rm", container], capture_output=True, check=False)


def self_test():
    def archive(files):
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w") as tar:
            for name, text in files.items():
                info = tarfile.TarInfo(name)
                info.size = len(text)
                tar.addfile(info, io.BytesIO(text.encode()))
        raw.seek(0)
        return tarfile.open(fileobj=raw)

    store = "repo/node_modules/.pnpm/"
    good = {
        OWN: '{"name":"builders","version":"0.0.0"}',
        store + "a@1/node_modules/a/package.json": '{"name":"a","version":"1.0.0"}',
        store + "a@1/node_modules/a/dist/esm/package.json": '{"type":"module"}',
        store + "@s+b@1/node_modules/@s/b/package.json": '{"name":"@s/b","version":"1.0.0"}',
    }
    want = {"a", "@s/b"}
    check = lambda files: compare(packages(archive(files)), want)
    assert not check(good), "the expected packages must pass"
    for path, text in {
        store + "sharp@1/node_modules/sharp/package.json": '{"name":"sharp","version":"1.0.0"}',
        "usr/local/lib/node_modules/npm/node_modules/cross-spawn/package.json": '{"name":"cross-spawn","version":"7.0.6"}',
        "opt/yarn-v1/package.json": '{"name":"yarn","version":"1.0.0"}',
        "repo/node_modules/@x/unnamed/package.json": "{}",
        "somewhere/builders/package.json": '{"name":"builders","version":"0.0.0"}',
    }.items():
        assert len(check({**good, path: text})) == 1, f"not caught: {path}"
    assert check({k: v for k, v in good.items() if "/a/" not in k}), "a missing package must fail"
    print("self-test passed")
    return 0


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    if sys.argv[1] == "--self-test":
        return self_test()
    found = read_image(sys.argv[1])
    errors = compare(found, expected())
    for e in errors:
        print(f"ERROR: {e}")
    print(f"{len(found)} npm packages in {sys.argv[1]}" + ("" if errors else ", all expected"))
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
