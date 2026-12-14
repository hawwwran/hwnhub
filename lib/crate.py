#!/usr/bin/env python3
"""The Cargo registry side of publish-crate.sh.

The registry is plain files under cargo/ on gh-pages, read by Cargo's sparse
protocol (https://doc.rust-lang.org/cargo/reference/registry-index.html):

  cargo/config.json                          where the downloads are
  cargo/<prefix>/<name>                      the index: one JSON line per version
  cargo/crates/<name>/<name>-<version>.crate what `cargo package` made

Commands:
  inspect CRATE                     print the crate's name, version and
                                    description as JSON
  add CRATE --index URL --dl-base URL
                                    put the crate into the registry in the
                                    current directory (the gh-pages worktree)
                                    and print what the channel lists for it

A crate's dependencies are read with `cargo metadata` from the manifest inside
the package, the one Cargo itself reads when the crate is used.
"""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from datetime import datetime, timezone
from pathlib import Path

CRATES_IO = "https://github.com/rust-lang/crates.io-index"
ROOT = Path("cargo")
# crates.io's rules: a registry that took more would hold names Cargo's own
# tooling and other file systems trip over.
NAME = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,63}")
WINDOWS_DEVICES = {"con", "prn", "aux", "nul"} | {f"{port}{n}" for port in ("com", "lpt") for n in range(10)}


class Refused(Exception):
    pass


def read_crate(crate):
    """The package's entry in `cargo metadata`, from the manifest in the .crate."""
    with tempfile.TemporaryDirectory() as work:
        try:
            with tarfile.open(crate, "r:gz") as archive:
                tops = {member.name.split("/", 1)[0] for member in archive.getmembers()}
                if len(tops) != 1:
                    raise Refused(f"not a .crate: {len(tops)} top-level folders in it, a package has one")
                archive.extractall(work, filter="data")
        except (tarfile.TarError, OSError) as error:
            raise Refused(f"cannot unpack {crate}: {error}") from error
        manifest = Path(work) / tops.pop() / "Cargo.toml"
        ran = subprocess.run(
            ["cargo", "metadata", "--no-deps", "--offline", "--format-version", "1",
             "--manifest-path", str(manifest)],
            capture_output=True, text=True, cwd=work)
        if ran.returncode != 0:
            raise Refused(f"cargo cannot read the package's manifest:\n{ran.stderr.strip()}")
        packages = json.loads(ran.stdout)["packages"]
    if len(packages) != 1:
        raise Refused(f"the manifest describes {len(packages)} packages, a .crate holds one")
    package = packages[0]
    if Path(crate).name != f'{package["name"]}-{package["version"]}.crate':
        raise Refused(f'the file is named {Path(crate).name}, but holds '
                      f'{package["name"]} {package["version"]}')
    return package


def check_name(name):
    if not NAME.fullmatch(name):
        raise Refused(f"not a crate name this registry takes: {name} (ASCII letters, digits, "
                      f"- and _, a letter first, 64 at most)")
    if name.lower() in WINDOWS_DEVICES:
        raise Refused(f"{name} is a device name on Windows")


def index_path(name):
    lower = name.lower()
    if len(lower) <= 2:
        return ROOT / str(len(lower)) / lower
    if len(lower) == 3:
        return ROOT / "3" / lower[0] / lower
    return ROOT / lower[:2] / lower[2:4] / lower


def crate_path(name, version):
    return ROOT / "crates" / name / f"{name}-{version}.crate"


def index_files():
    return [path for path in ROOT.rglob("*")
            if path.is_file() and path != ROOT / "config.json" and ROOT / "crates" not in path.parents]


def published(name):
    path = index_path(name)
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def dependency(dep, index):
    if dep.get("source") is None:
        raise Refused(f'the dependency {dep["name"]} has no registry: a path or git dependency '
                      f'cannot be published')
    # `cargo metadata` leaves crates.io out; an index line leaves out its own registry.
    registry = dep.get("registry") or CRATES_IO
    if registry == index:
        registry = None
    elif registry != CRATES_IO:
        raise Refused(f'the dependency {dep["name"]} comes from {registry}: only crates.io and '
                      f'this registry are taken')
    return {
        "name": dep["rename"] or dep["name"],
        "req": dep["req"],
        "features": dep["features"],
        "optional": dep["optional"],
        "default_features": dep["uses_default_features"],
        "target": dep["target"],
        "kind": dep["kind"] or "normal",
        "registry": registry,
        "package": dep["name"] if dep["rename"] else None,
    }


def index_line(package, cksum, index):
    # Features that name a dependency with `dep:` or `?/` go in `features2`,
    # which a Cargo from before 1.60 skips instead of failing on.
    plain, namespaced = {}, {}
    for feature, parts in package["features"].items():
        uses_new = any(part.startswith("dep:") or "?/" in part for part in parts)
        (namespaced if uses_new else plain)[feature] = parts
    line = {
        "name": package["name"],
        "vers": package["version"],
        "deps": [dependency(dep, index) for dep in package["dependencies"]],
        "cksum": cksum,
        "features": plain,
        "yanked": False,
        "links": package.get("links"),
        "v": 2,
        "features2": namespaced,
        "pubtime": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    if package.get("rust_version"):
        line["rust_version"] = package["rust_version"]
    return line


def release_order(version):
    """Sorts versions as SemVer does, as far as naming the newest needs."""
    core, _, pre = version.split("+", 1)[0].partition("-")
    numbers = tuple(int(part) for part in core.split("."))
    identifiers = tuple((0, int(part), "") if part.isdigit() else (1, 0, part)
                        for part in pre.split(".")) if pre else ()
    # A release comes after its own pre-releases.
    return numbers, pre == "", identifiers


def add(crate, index, dl_base):
    package = read_crate(crate)
    name, version = package["name"], package["version"]
    check_name(name)
    cksum = hashlib.sha256(Path(crate).read_bytes()).hexdigest()
    line = index_line(package, cksum, index)

    config = {"dl": f"{dl_base}crates/{{crate}}/{{crate}}-{{version}}.crate"}
    config_path = ROOT / "config.json"
    if config_path.exists() and json.loads(config_path.read_text()) != config:
        raise Refused(f"{config_path} names other downloads than {config['dl']}: every "
                      f"Cargo.lock made so far points there")

    same_file = index_path(name)
    for path in index_files():
        if path != same_file and path.name.replace("-", "_") == same_file.name.replace("-", "_"):
            raise Refused(f"{path.name} is published: {name} differs from it only in - and _")
    lines = published(name)
    if lines and lines[0]["name"] != name:
        raise Refused(f'{lines[0]["name"]} is published: {name} differs from it only in case')

    for dep in line["deps"]:
        if dep["registry"] is None and not published(dep["package"] or dep["name"]):
            raise Refused(f'the dependency {dep["package"] or dep["name"]} is not in this '
                          f'registry yet: publish it first')

    # Build metadata does not make a version another one.
    same = [old for old in lines if old["vers"].split("+", 1)[0] == version.split("+", 1)[0]]
    if same and same[0]["cksum"] != cksum:
        raise Refused(f'{name} {same[0]["vers"]} is published with other contents, and a '
                      f'published version is never replaced: this package needs a new version')
    if not same:
        ROOT.mkdir(exist_ok=True)
        config_path.write_text(json.dumps(config, indent=2) + "\n")
        stored = crate_path(name, version)
        stored.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(crate, stored)
        same_file.parent.mkdir(parents=True, exist_ok=True)
        with same_file.open("a") as file:
            file.write(json.dumps(line, separators=(",", ":")) + "\n")
        lines.append(line)

    # A line yanked by hand is not offered as the newest while another is left.
    offered = [old for old in lines if not old["yanked"]] or lines
    newest = max(offered, key=lambda old: release_order(old["vers"]))
    return {
        "name": name,
        "newest": newest["vers"],
        "crate": str(crate_path(name, newest["vers"])),
        "index": str(same_file),
        "added": not same,
        "description": (package.get("description") or "").strip(),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    inspect = commands.add_parser("inspect")
    inspect.add_argument("crate")
    adding = commands.add_parser("add")
    adding.add_argument("crate")
    adding.add_argument("--index", required=True)
    adding.add_argument("--dl-base", required=True)
    args = parser.parse_args()

    try:
        if args.command == "inspect":
            package = read_crate(args.crate)
            check_name(package["name"])
            facts = {"name": package["name"], "version": package["version"]}
        else:
            facts = add(args.crate, args.index, args.dl_base)
    except Refused as refusal:
        print(f"  {refusal}", file=sys.stderr)
        sys.exit(1)
    print(json.dumps(facts))


if __name__ == "__main__":
    main()
