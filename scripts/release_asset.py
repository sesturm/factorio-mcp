#!/usr/bin/env python3
"""Decisions for the mod zip on GitHub releases (.github/workflows/release.yml).

    release_asset.py plan MANIFEST     which release, and does its zip need (re)uploading?
    release_asset.py verify ZIP VERSION    is ZIP factorio-mcp_VERSION.zip with that manifest?
    release_asset.py verify-payload ZIP MOD_DIR VERSION
                                           does ZIP hold exactly MOD_DIR's files, byte for byte,
                                           under factorio-mcp_VERSION/?
    release_asset.py delete-assets [ID ...]    delete release assets (GH_TOKEN needs
                                           contents: write); one already gone (404) is fine

`plan` reads INPUT_TAG (optional, "vX.Y.Z" from a manual run; empty = the version in
MANIFEST), looks the release up with GH_TOKEN (read access is enough) and writes the
step outputs upload, tag, version, asset and delete (ids of broken same-named assets)
to GITHUB_OUTPUT. A same-named asset counts as present only when GitHub reports it
complete (state "uploaded") and non-empty; anything else is deleted and uploaded again.

Standard library only. Exit code 1 with a message on any doubt.
"""
from __future__ import annotations

import json
import os
import re
import sys
import urllib.error
import urllib.request
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

NAME = "factorio-mcp"
_VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")


class PlanError(Exception):
    pass


@dataclass
class Plan:
    upload: bool
    delete: list[int] = field(default_factory=list)
    reason: str = ""


def target(input_tag: str, manifest_version: str) -> tuple[str, str, str, bool]:
    """(tag, version, asset name, explicit) for the release to check."""
    if input_tag:
        if not (input_tag.startswith("v") and _VERSION.fullmatch(input_tag[1:])):
            raise PlanError(f"tag {input_tag!r} is not of the form vX.Y.Z")
        version, explicit = input_tag[1:], True
    else:
        if not _VERSION.fullmatch(manifest_version):
            raise PlanError(f"manifest version {manifest_version!r} is not of the form X.Y.Z")
        version, explicit = manifest_version, False
    return f"v{version}", version, f"{NAME}_{version}.zip", explicit


def _complete(a: dict) -> bool:
    size = a.get("size")
    return a.get("state") == "uploaded" and isinstance(size, int) and size > 0


def decide(release: dict | None, asset: str, explicit: bool) -> Plan:
    """`release` is the API object of the release, None if it does not exist."""
    if release is None:
        if explicit:
            raise PlanError("there is no GitHub release for the requested tag")
        return Plan(False, reason="no GitHub release for this version yet; nothing to attach")
    assets = release.get("assets")
    if not isinstance(assets, list):
        raise PlanError("the release has no readable asset list")
    same = [a for a in assets if isinstance(a, dict) and a.get("name") == asset]
    if any(_complete(a) for a in same):
        return Plan(False, reason=f"{asset} is already attached and complete")
    delete = []
    for a in same:
        if not isinstance(a.get("id"), int):
            raise PlanError(f"an incomplete {asset} has no readable id, so it cannot be replaced")
        delete.append(a["id"])
    if delete:
        return Plan(True, delete, f"{asset} is attached but incomplete; replacing it")
    return Plan(True, reason=f"{asset} is missing; building it")


def verify_zip(path: Path | str, version: str) -> None:
    path = Path(path)
    expected = f"{NAME}_{version}"
    if path.name != f"{expected}.zip":
        raise PlanError(f"{path.name} is not {expected}.zip")
    try:
        with zipfile.ZipFile(path) as z:
            found = json.loads(z.read(f"{expected}/info.json"))["version"]
    except (OSError, KeyError, ValueError, zipfile.BadZipFile) as e:
        raise PlanError(f"{path.name}: cannot read {expected}/info.json ({e})") from None
    if found != version:
        raise PlanError(f"{path.name} contains manifest version {found}, expected {version}")


def verify_payload(path: Path | str, mod_dir: Path | str, version: str) -> None:
    """The zip must contain exactly the files of `mod_dir` (the mod tree at the release
    tag) under factorio-mcp_VERSION/, with identical bytes: no extra entry (directory
    entries included), no missing file, no changed byte."""
    verify_zip(path, version)
    path, mod_dir = Path(path), Path(mod_dir)
    top = f"{NAME}_{version}/"
    expected = {
        top + f.relative_to(mod_dir).as_posix(): f
        for f in sorted(mod_dir.rglob("*"))
        if f.is_file()
    }
    if not expected:
        raise PlanError(f"{mod_dir} has no files")
    try:
        with zipfile.ZipFile(path) as z:
            names = z.namelist()
            problems = []
            if len(names) != len(set(names)):
                problems.append("duplicate entries")
            extra = sorted(set(names) - set(expected))
            missing = sorted(set(expected) - set(names))
            if extra:
                problems.append("extra: " + ", ".join(extra))
            if missing:
                problems.append("missing: " + ", ".join(missing))
            changed = [n for n in sorted(set(names) & set(expected)) if z.read(n) != expected[n].read_bytes()]
            if changed:
                problems.append("changed: " + ", ".join(changed))
    except (OSError, zipfile.BadZipFile) as e:
        raise PlanError(f"{path.name}: cannot read ({e})") from None
    if problems:
        raise PlanError(f"{path.name} does not match {mod_dir}: " + "; ".join(problems))


def delete_assets(ids: list[str]) -> None:
    """Delete release assets by id. Replay-safe: an asset that is already gone (404, e.g.
    deleted by an earlier attempt of the same plan) counts as deleted; any other error fails."""
    for i in ids:
        if not re.fullmatch(r"[0-9]+", i):
            raise PlanError(f"bad asset id {i!r}")
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    for i in ids:
        req = urllib.request.Request(
            f"{api}/repos/{os.environ['GITHUB_REPOSITORY']}/releases/assets/{i}",
            method="DELETE",
            headers={"Authorization": f"Bearer {os.environ['GH_TOKEN']}", "Accept": "application/vnd.github+json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=30):
                print(f"Deleted incomplete asset {i}.")
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise PlanError(f"deleting asset {i} failed with HTTP {e.code}") from None
            print(f"Asset {i} is already gone.")
        except (urllib.error.URLError, TimeoutError) as e:
            raise PlanError(f"deleting asset {i} failed: {e}") from None


def _get_release(tag: str) -> dict | None:
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    url = f"{api}/repos/{os.environ['GITHUB_REPOSITORY']}/releases/tags/{tag}"
    req = urllib.request.Request(url, headers={
        "Authorization": f"Bearer {os.environ['GH_TOKEN']}",
        "Accept": "application/vnd.github+json",
    })
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise PlanError(f"looking up release {tag} failed with HTTP {e.code}") from None
    except (urllib.error.URLError, TimeoutError, ValueError) as e:
        raise PlanError(f"looking up release {tag} failed: {e}") from None


def _plan(manifest: str) -> None:
    manifest_version = str(json.loads(Path(manifest).read_text(encoding="utf-8"))["version"])
    tag, version, asset, explicit = target(os.environ.get("INPUT_TAG", ""), manifest_version)
    plan = decide(_get_release(tag), asset, explicit)
    print(f"Release {tag}: {plan.reason}.")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        out.write(f"upload={'true' if plan.upload else 'false'}\n")
        out.write(f"tag={tag}\nversion={version}\nasset={asset}\n")
        out.write(f"delete={' '.join(str(i) for i in plan.delete)}\n")


def main(argv: list[str]) -> int:
    try:
        if len(argv) == 2 and argv[0] == "plan":
            _plan(argv[1])
        elif argv and argv[0] == "delete-assets":
            delete_assets(argv[1:])
        elif len(argv) == 4 and argv[0] == "verify-payload":
            verify_payload(argv[1], argv[2], argv[3])
            print(f"{argv[1]}: exactly the files of {argv[2]}, byte for byte")
        elif len(argv) == 3 and argv[0] == "verify":
            verify_zip(argv[1], argv[2])
            print(f"{argv[1]}: name and manifest version {argv[2]} OK")
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except PlanError as e:
        print(f"::error::{e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
