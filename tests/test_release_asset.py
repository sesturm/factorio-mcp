"""Decision logic of the release workflow's zip jobs (scripts/release_asset.py):
which release to repair, whether its mod zip must be (re)built and uploaded,
which broken assets to delete first, and the check of the built zip."""

from __future__ import annotations

import importlib.util
import json
import sys
import zipfile
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "release_asset.py"
_spec = importlib.util.spec_from_file_location("release_asset", SCRIPT)
ra = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = ra  # dataclasses look the module up
_spec.loader.exec_module(ra)

ASSET = "factorio-mcp_0.4.0.zip"


def asset(name=ASSET, state="uploaded", size=1234, id=7):
    return {"id": id, "name": name, "state": state, "size": size}


# --- which release ---------------------------------------------------------


def test_target_defaults_to_the_manifest_version():
    assert ra.target("", "0.4.0") == ("v0.4.0", "0.4.0", "factorio-mcp_0.4.0.zip", False)


def test_target_takes_an_explicit_tag():
    assert ra.target("v0.3.9", "0.4.0") == ("v0.3.9", "0.3.9", "factorio-mcp_0.3.9.zip", True)


@pytest.mark.parametrize("bad", ["0.4.0", "v0.4", "v0.4.0-beta.1", "v0.4.0; rm -rf /", "V0.4.0", " v0.4.0", "v0.4.0\n"])
def test_target_rejects_malformed_tags(bad):
    with pytest.raises(ra.PlanError):
        ra.target(bad, "0.4.0")


def test_target_rejects_a_malformed_manifest_version():
    with pytest.raises(ra.PlanError):
        ra.target("", "0.4")


# --- upload decision -------------------------------------------------------


def test_no_release_for_the_manifest_version_means_nothing_to_do():
    plan = ra.decide(None, ASSET, explicit=False)
    assert plan.upload is False and plan.delete == []


def test_no_release_for_an_explicit_tag_is_an_error():
    with pytest.raises(ra.PlanError):
        ra.decide(None, ASSET, explicit=True)


def test_complete_asset_is_kept():
    plan = ra.decide({"assets": [asset()]}, ASSET, explicit=False)
    assert plan.upload is False and plan.delete == []


def test_missing_asset_is_uploaded():
    plan = ra.decide({"assets": [asset(name="other.zip")]}, ASSET, explicit=False)
    assert plan.upload is True and plan.delete == []


@pytest.mark.parametrize(
    "broken",
    [asset(state="starter", size=0, id=11), asset(state="open", size=500, id=11), asset(state="uploaded", size=0, id=11)],
)
def test_incomplete_asset_is_deleted_and_uploaded_again(broken):
    plan = ra.decide({"assets": [broken, asset(name="other.zip", id=3)]}, ASSET, explicit=False)
    assert plan.upload is True and plan.delete == [11]


def test_unreadable_asset_entry_is_not_trusted_as_complete():
    plan = ra.decide({"assets": [{"id": 5, "name": ASSET}]}, ASSET, explicit=False)
    assert plan.upload is True and plan.delete == [5]


def test_asset_entry_without_id_cannot_be_deleted():
    with pytest.raises(ra.PlanError):
        ra.decide({"assets": [{"name": ASSET, "state": "starter", "size": 0}]}, ASSET, explicit=False)


def test_release_without_asset_list_is_an_error():
    with pytest.raises(ra.PlanError):
        ra.decide({"name": "v0.4.0"}, ASSET, explicit=False)


# --- zip check -------------------------------------------------------------


def make_zip(tmp_path, name, folder, version):
    path = tmp_path / name
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(f"{folder}/info.json", '{"name": "factorio-mcp", "version": "%s"}' % version)
    return path


def test_verify_accepts_a_matching_zip(tmp_path):
    ra.verify_zip(make_zip(tmp_path, "factorio-mcp_0.4.0.zip", "factorio-mcp_0.4.0", "0.4.0"), "0.4.0")


@pytest.mark.parametrize(
    "name, folder, version",
    [
        ("factorio-mcp_0.3.9.zip", "factorio-mcp_0.4.0", "0.4.0"),  # wrong file name
        ("factorio-mcp_0.4.0.zip", "factorio-mcp_0.4.0", "0.3.9"),  # wrong manifest inside
        ("factorio-mcp_0.4.0.zip", "factorio-mcp_0.3.9", "0.4.0"),  # wrong folder, no manifest found
    ],
)
def test_verify_rejects_mismatches(tmp_path, name, folder, version):
    with pytest.raises(ra.PlanError):
        ra.verify_zip(make_zip(tmp_path, name, folder, version), "0.4.0")


def test_verify_accepts_the_real_package(tmp_path):
    from factorio_mcp.cli import MOD_DIR, package_mod

    version = json.loads((MOD_DIR / "info.json").read_text(encoding="utf-8"))["version"]
    ra.verify_zip(package_mod(tmp_path), version)


# --- plan command against a fake API ---------------------------------------


@pytest.fixture
def fake_api():
    import http.server
    import threading

    answers = {}

    class Handler(http.server.BaseHTTPRequestHandler):
        def _answer(self, method):
            assert self.headers["Authorization"] == "Bearer read-token"
            answers.setdefault("log", []).append((method, self.path))
            code, body = answers.get((method, self.path), answers.get(self.path, (404, {"message": "Not Found"})))
            data = json.dumps(body).encode() if body is not None else b""
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self._answer("GET")

        def do_DELETE(self):
            self._answer("DELETE")

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{server.server_port}", answers
    server.shutdown()


def run_plan(monkeypatch, tmp_path, api, input_tag="", manifest_version="0.4.0"):
    manifest = tmp_path / "info.json"
    manifest.write_text(json.dumps({"version": manifest_version}))
    out = tmp_path / "out.txt"
    out.write_text("")
    monkeypatch.setenv("GITHUB_API_URL", api)
    monkeypatch.setenv("GITHUB_REPOSITORY", "owner/repo")
    monkeypatch.setenv("GH_TOKEN", "read-token")
    monkeypatch.setenv("GITHUB_OUTPUT", str(out))
    monkeypatch.setenv("INPUT_TAG", input_tag)
    rc = ra.main(["plan", str(manifest)])
    outputs = dict(line.split("=", 1) for line in out.read_text().splitlines())
    return rc, outputs


def test_plan_without_release_uploads_nothing(monkeypatch, tmp_path, fake_api):
    api, _ = fake_api
    rc, outputs = run_plan(monkeypatch, tmp_path, api)
    assert rc == 0 and outputs["upload"] == "false" and outputs["tag"] == "v0.4.0"


def test_plan_replaces_a_starter_asset(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers["/repos/owner/repo/releases/tags/v0.4.0"] = (200, {"assets": [asset(state="starter", size=0, id=42)]})
    rc, outputs = run_plan(monkeypatch, tmp_path, api)
    assert rc == 0
    # The plan only says that there is work; asset ids are re-read by the publisher.
    assert outputs == {"upload": "true", "tag": "v0.4.0", "version": "0.4.0", "asset": ASSET}


def test_plan_repairs_an_explicit_older_release(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers["/repos/owner/repo/releases/tags/v0.3.9"] = (200, {"assets": []})
    rc, outputs = run_plan(monkeypatch, tmp_path, api, input_tag="v0.3.9")
    assert rc == 0 and outputs["upload"] == "true" and outputs["asset"] == "factorio-mcp_0.3.9.zip"


def test_plan_fails_for_an_explicit_tag_without_release(monkeypatch, tmp_path, fake_api):
    api, _ = fake_api
    rc, outputs = run_plan(monkeypatch, tmp_path, api, input_tag="v0.3.9")
    assert rc == 1 and outputs == {}


def test_plan_fails_on_server_errors(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers["/repos/owner/repo/releases/tags/v0.4.0"] = (500, {"message": "boom"})
    rc, outputs = run_plan(monkeypatch, tmp_path, api)
    assert rc == 1 and outputs == {}


# --- payload check: zip == mod tree at the tag, byte for byte ---------------


def mod_tree(tmp_path):
    root = tmp_path / "tree" / "mod" / "factorio-mcp"
    (root / "scripts").mkdir(parents=True)
    (root / "info.json").write_text('{"name": "factorio-mcp", "version": "0.4.0"}')
    (root / "control.lua").write_text("require('scripts.compat')\n")
    (root / "scripts" / "compat.lua").write_bytes(b"return {}\n")
    return root


def zip_of(tmp_path, root, top="factorio-mcp_0.4.0", extra=None, skip=None, change=None):
    path = tmp_path / "factorio-mcp_0.4.0.zip"
    with zipfile.ZipFile(path, "w") as z:
        for f in sorted(root.rglob("*")):
            if not f.is_file():
                continue
            rel = f.relative_to(root).as_posix()
            if rel == skip:
                continue
            data = f.read_bytes()
            if rel == change:
                data = data[:-1] + bytes([data[-1] ^ 1])
            z.writestr(f"{top}/{rel}", data)
        if extra:
            z.writestr(f"{top}/{extra}", b"x")
    return path


def test_payload_matching_zip_passes(tmp_path):
    root = mod_tree(tmp_path)
    ra.verify_payload(zip_of(tmp_path, root), root, "0.4.0")


@pytest.mark.parametrize(
    "kwargs",
    [
        {"extra": "scripts/evil.lua"},
        {"skip": "scripts/compat.lua"},
        {"change": "control.lua"},
        {"top": "factorio-mcp_0.3.9"},
        {"top": "other"},
    ],
    ids=["extra file", "missing file", "changed byte", "wrong version folder", "wrong top folder"],
)
def test_payload_mismatch_fails(tmp_path, kwargs):
    root = mod_tree(tmp_path)
    with pytest.raises(ra.PlanError):
        ra.verify_payload(zip_of(tmp_path, root, **kwargs), root, "0.4.0")


def test_payload_directory_entry_counts_as_extra(tmp_path):
    root = mod_tree(tmp_path)
    path = zip_of(tmp_path, root)
    with zipfile.ZipFile(path, "a") as z:
        z.writestr("factorio-mcp_0.4.0/scripts/", b"")
    with pytest.raises(ra.PlanError):
        ra.verify_payload(path, root, "0.4.0")


def test_payload_of_the_real_package_matches_the_mod_dir(tmp_path):
    from factorio_mcp.cli import MOD_DIR, package_mod

    version = json.loads((MOD_DIR / "info.json").read_text(encoding="utf-8"))["version"]
    ra.verify_payload(package_mod(tmp_path), MOD_DIR, version)


def test_payload_cli(tmp_path):
    root = mod_tree(tmp_path)
    good = zip_of(tmp_path, root)
    assert ra.main(["verify-payload", str(good), str(root), "0.4.0"]) == 0
    bad = zip_of(tmp_path, root, change="info.json")
    assert ra.main(["verify-payload", str(bad), str(root), "0.4.0"]) == 1


# --- just-in-time publish decision -------------------------------------------

RELEASE = "/repos/owner/repo/releases/tags/v0.4.0"


def run_prepare(monkeypatch, tmp_path, api, tag="v0.4.0", asset_name=ASSET):
    out = tmp_path / "prep.txt"
    out.write_text("")
    monkeypatch.setenv("GITHUB_API_URL", api)
    monkeypatch.setenv("GITHUB_REPOSITORY", "owner/repo")
    monkeypatch.setenv("GH_TOKEN", "read-token")
    monkeypatch.setenv("GITHUB_OUTPUT", str(out))
    rc = ra.main(["prepare-upload", tag, asset_name])
    outputs = dict(line.split("=", 1) for line in out.read_text().splitlines())
    return rc, outputs


def deletes(answers):
    return [path for method, path in answers.get("log", []) if method == "DELETE"]


def test_prepare_deletes_an_incomplete_asset_it_reads_now(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers[RELEASE] = (200, {"assets": [asset(state="starter", size=0, id=42), asset(name="x.zip", id=1)]})
    answers[("DELETE", "/repos/owner/repo/releases/assets/42")] = (204, None)
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 0 and outputs == {"upload": "true"}
    assert deletes(answers) == ["/repos/owner/repo/releases/assets/42"]


def test_prepare_keeps_a_zip_that_completed_during_the_build(monkeypatch, tmp_path, fake_api):
    # The plan saw no complete zip; by publishing time another upload finished it.
    api, answers = fake_api
    answers[RELEASE] = (200, {"assets": [asset(id=42)]})
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 0 and outputs == {"upload": "false"}
    assert deletes(answers) == []


def test_prepare_uploads_when_nothing_is_attached(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers[RELEASE] = (200, {"assets": []})
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 0 and outputs == {"upload": "true"}
    assert deletes(answers) == []


def test_prepare_treats_an_asset_already_gone_as_deleted(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers[RELEASE] = (200, {"assets": [asset(state="starter", size=0, id=42)]})
    # no DELETE answer configured: 404
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 0 and outputs == {"upload": "true"}


def test_prepare_fails_on_other_delete_errors(monkeypatch, tmp_path, fake_api):
    api, answers = fake_api
    answers[RELEASE] = (200, {"assets": [asset(state="starter", size=0, id=42)]})
    answers[("DELETE", "/repos/owner/repo/releases/assets/42")] = (403, {"message": "Forbidden"})
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 1 and outputs == {}


def test_prepare_fails_when_the_release_is_gone(monkeypatch, tmp_path, fake_api):
    api, _ = fake_api
    rc, outputs = run_prepare(monkeypatch, tmp_path, api)
    assert rc == 1 and outputs == {}


@pytest.mark.parametrize("tag, name", [("v0.4", ASSET), ("v0.4.0", "evil.zip"), ("v0.4.0", "factorio-mcp_0.3.9.zip")])
def test_prepare_rejects_malformed_arguments(monkeypatch, tmp_path, fake_api, tag, name):
    api, answers = fake_api
    rc, _ = run_prepare(monkeypatch, tmp_path, api, tag=tag, asset_name=name)
    assert rc == 1 and "log" not in answers


def test_delete_assets_rejects_malformed_ids(monkeypatch, fake_api):
    api, answers = fake_api
    monkeypatch.setenv("GITHUB_API_URL", api)
    monkeypatch.setenv("GITHUB_REPOSITORY", "owner/repo")
    monkeypatch.setenv("GH_TOKEN", "read-token")
    with pytest.raises(ra.PlanError):
        ra.delete_assets(["4x"])
    assert "log" not in answers


# --- older tags: the mod tree is data, the verifier is the workflow's ----------


def test_payload_check_needs_nothing_from_the_tagged_tree_but_the_mod(tmp_path):
    # A tag from before release_asset.py existed has only its mod tree to offer.
    root = mod_tree(tmp_path)
    assert not (tmp_path / "tree" / "scripts").exists()
    assert ra.main(["verify-payload", str(zip_of(tmp_path, root)), str(root), "0.4.0"]) == 0
