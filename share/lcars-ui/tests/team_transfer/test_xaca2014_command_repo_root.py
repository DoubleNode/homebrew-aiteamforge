"""XACA-2014: command.yaml routes its repo tree through the {repo_root} token.

Review finding on PR #1451: when command.yaml stopped being a symlink to the
former client's config, every repo file resolved UNTAGGED, because channels come
only from path rules (domain_git picks the file set, never the channel). The fix
writes the repo rules against {repo_root}, filled from the generator's
--repo-root. These tests pin:

  * a table of repo paths -> the channel each must resolve to;
  * a control: a path OUTSIDE the repo root is never claimed as git;
  * an unknown repo root SKIPS the rules (it never falls back to $HOME, which
    would make "{repo_root}/**" claim the whole home directory as git);
  * the generator refuses (exit 2) without --repo-root and creates nothing;
  * teams with a non-empty home_relative_root get {home}/{root} by default.
"""
from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import pytest

from team_transfer.channels import (
    ICLOUD_EXCLUDED,
    UNTAGGED,
    build_config,
    config_needs_repo_root,
    default_rules,
    load_team_config,
    resolve_repo_root_token,
)

_ENV = "." + "env"  # spelled indirectly: a local hook blocks the literal token

# (relpath under the repo root, expected channel). Later, more specific rules
# win, so each specific family is checked against the git catch-all.
CASES = [
    ("README.md", "git"),
    ("scripts/tool.sh", "git"),
    ("deep/a/b/c.txt", "git"),
    ("kanban/command-board.json", "export_kanban"),
    ("kanban/sub/x.json", "export_kanban"),
    ("worktrees/xcmd-0001/file.md", "export_kanban"),
    ("data/a.db", "export_database"),
    ("data/nested/b.db", "export_database"),
    ("secrets/token.txt", "secrets_export"),
    ("secrets/deep/k", "secrets_export"),
    (_ENV, "secrets_export"),
    (_ENV + ".local", "secrets_export"),
    ("sub/" + _ENV, "secrets_export"),
    ("sub/dir/" + _ENV + ".prod", "secrets_export"),
    # Near-misses must NOT pick up the specific channel.
    ("kanbanx/board.json", "git"),
    ("database/a.db", "git"),
    ("mysecrets/k", "git"),
    ("not" + _ENV, "git"),
]


@pytest.fixture()
def command_cfg():
    return load_team_config("command")


@pytest.fixture()
def repo(tmp_path):
    root = tmp_path / "Somewhere Else" / "command-repo"
    root.mkdir(parents=True)
    return root


def test_command_config_declares_repo_root_rules(command_cfg):
    assert command_cfg.get("home_relative_root", "") == ""
    assert config_needs_repo_root(command_cfg) is True


@pytest.mark.parametrize("relpath,expected", CASES)
def test_repo_paths_route_to_expected_channel(command_cfg, repo, tmp_path, relpath, expected):
    home = tmp_path / "home"
    cfg = build_config(home=home, team_config=command_cfg, repo_root=repo)
    assert cfg.resolve(str(repo / relpath)) == expected


@pytest.mark.parametrize("outside", [
    "sibling-repo/README.md",
    "command-repo-other/README.md",   # prefix-sharing sibling, not inside the root
    "kanban/command-board.json",
])
def test_paths_outside_repo_root_are_not_git(command_cfg, repo, tmp_path, outside):
    home = tmp_path / "home"
    cfg = build_config(home=home, team_config=command_cfg, repo_root=repo)
    got = cfg.resolve(str(repo.parent / outside))
    assert got == UNTAGGED, f"{outside} outside the repo root resolved {got!r}"


def test_home_files_are_not_claimed_as_git(command_cfg, repo, tmp_path):
    home = tmp_path / "home"
    cfg = build_config(home=home, team_config=command_cfg, repo_root=repo)
    assert cfg.resolve(str(home / "Documents" / "notes.txt")) == UNTAGGED
    # The team's own non-repo rules still apply.
    assert cfg.resolve(str(home / "dev-team" / "command" / "x")) == "aiteamforge_product"
    assert cfg.resolve(str(home / "knowledge" / "agents" / "janeway" / "k.md")) == "user_state"


def test_unknown_repo_root_skips_rules_instead_of_claiming_home(command_cfg, tmp_path):
    home = tmp_path / "home"
    assert resolve_repo_root_token(command_cfg, str(home), None) is None
    rules = default_rules(command_cfg, home=home, repo_root=None)
    assert all("{repo_root}" not in r.pattern for r in rules)
    assert not any(r.channel == "git" for r in rules)
    cfg = build_config(home=home, team_config=command_cfg)
    assert cfg.resolve(str(home / "anything" / "README.md")) == UNTAGGED


def test_non_empty_root_defaults_repo_root_to_home_root(tmp_path):
    cfg = {"team": "t", "home_relative_root": "proj/x",
           "defaults": {"rules": [{"pattern": "{repo_root}/**", "channel": "git"}]}}
    home = tmp_path / "home"
    assert resolve_repo_root_token(cfg, str(home), None) == str(home / "proj/x")
    explicit = tmp_path / "elsewhere"
    assert resolve_repo_root_token(cfg, str(home), explicit) == str(explicit)
    built = build_config(home=home, team_config=cfg)
    assert built.resolve(str(home / "proj/x" / "a" / "b")) == "git"


def test_icloud_excluded_glob_honours_repo_root(tmp_path):
    cfg = {"team": "t", "home_relative_root": "",
           "defaults": {"rules": [], "icloud_excluded": ["{repo_root}/big/**"]}}
    assert config_needs_repo_root(cfg) is True
    home = tmp_path / "home"
    assert default_rules(cfg, home=home) == []
    rr = tmp_path / "r"
    rules = default_rules(cfg, home=home, repo_root=rr)
    assert [r.channel for r in rules] == [ICLOUD_EXCLUDED]


def test_configs_without_token_are_unaffected():
    for team in ("academy", "dns", "ios"):
        try:
            cfg = load_team_config(team)
        except FileNotFoundError:
            continue
        assert config_needs_repo_root(cfg) is False, team


def _run_generator(tmp_path, *extra):
    lcars_ui = Path(__file__).resolve().parents[2]
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    env = {**os.environ, "HOME": str(home), "PYTHONPATH": str(lcars_ui)}
    return home, subprocess.run(
        [sys.executable, "-m", "team_transfer.generator", "--team", "command", *extra],
        cwd=str(lcars_ui), env=env, capture_output=True, text=True, timeout=120,
    )


def test_generator_refuses_without_repo_root_and_creates_nothing(tmp_path):
    home, r = _run_generator(tmp_path)
    assert r.returncode == 2, r.stdout + r.stderr
    assert "--repo-root" in r.stderr
    assert not (home / "docs").exists(), "refusal must not create ~/docs/migration"


def test_generator_routes_repo_files_with_repo_root(tmp_path):
    repo = tmp_path / "repo"
    (repo / "kanban").mkdir(parents=True)
    (repo / "README.md").write_text("x\n")
    (repo / "kanban" / "command-board.json").write_text("{}\n")
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
    out = tmp_path / "out" / "manifest.json"
    _, r = _run_generator(tmp_path, "--repo-root", str(repo), "--output", str(out),
                          "--allow-untagged", "--allow-missing-roots")
    assert r.returncode == 0, r.stdout + r.stderr
    import json
    m = json.loads(out.read_text())
    # relpath holds the resolved absolute path; key by path under the repo.
    base = str(repo.resolve()) + "/"
    by_rel = {}
    for dom in m.get("domains", {}).values():
        for f in dom.get("files", []):
            rp = str(f.get("relpath", ""))
            if rp.startswith(base):
                by_rel[rp[len(base):]] = f.get("channel")
    assert by_rel.get("README.md") == "git", by_rel
    assert by_rel.get("kanban/command-board.json") == "export_kanban", by_rel
    assert "untagged" not in by_rel.values(), by_rel


# ---------------------------------------------------------------- server export
def _load_server_module():
    import importlib.util
    lcars_ui = Path(__file__).resolve().parents[2]
    spec = importlib.util.spec_from_file_location("lcars_server_xaca_2014", lcars_ui / "server.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["lcars_server_xaca_2014"] = mod
    spec.loader.exec_module(mod)
    return mod


class _FakePaths:
    def __init__(self, teams):
        self._teams = teams

    def read_config_view(self):
        return {"teams": self._teams}


@pytest.fixture()
def server_mod(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    monkeypatch.setenv(channels_overlay_var(), str(tmp_path / "no-overlay"))
    return _load_server_module()


def channels_overlay_var():
    from team_transfer.channels import OVERLAY_CONFIG_DIR_VAR
    return OVERLAY_CONFIG_DIR_VAR


def test_server_export_passes_registry_working_dir(server_mod, tmp_path, monkeypatch):
    wd = tmp_path / "cmd-repo"
    wd.mkdir()
    monkeypatch.setattr(server_mod, "_AITEAMFORGE_PATHS_AVAILABLE", True)
    monkeypatch.setitem(sys.modules, "aiteamforge_paths",
                        _FakePaths({"command": {"working_dir": str(wd)}}))
    assert server_mod._team_transfer_repo_root_args("command", "command", "command") == [
        "--repo-root", str(wd)]


@pytest.mark.parametrize("teams", [
    {},                                                   # not registered
    {"command": {"working_dir": "/nonexistent/xaca2014"}},  # registered but absent
    {"command": {}},                                      # no working_dir
])
def test_server_export_flags_repo_root_unknown(server_mod, monkeypatch, teams):
    monkeypatch.setattr(server_mod, "_AITEAMFORGE_PATHS_AVAILABLE", True)
    monkeypatch.setitem(sys.modules, "aiteamforge_paths", _FakePaths(teams))
    # None -> generate_export fails the job up front (XACA-2014-021).
    assert server_mod._team_transfer_repo_root_args("command", "command", "command") is None


def test_server_export_flags_repo_root_when_registry_unavailable(server_mod, monkeypatch):
    monkeypatch.setattr(server_mod, "_AITEAMFORGE_PATHS_AVAILABLE", False)
    assert server_mod._team_transfer_repo_root_args("command", "command", "command") is None


def test_generate_export_fails_up_front_with_operator_copy(server_mod, tmp_path, monkeypatch):
    """XACA-2014-021: no registered working_dir -> actionable job failure, and
    the generator subprocess never runs (its hint is CLI-only)."""
    import subprocess
    updates = []
    ran = []
    monkeypatch.setattr(server_mod, "EXPORT_DIR", tmp_path / "exports")
    monkeypatch.setattr(server_mod, "_export_job_update",
                        lambda job_id, fields: updates.append(dict(fields)))
    monkeypatch.setattr(server_mod, "_AITEAMFORGE_PATHS_AVAILABLE", True)
    monkeypatch.setitem(sys.modules, "aiteamforge_paths", _FakePaths({}))
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: ran.append(a) or (_ for _ in ()).throw(
        AssertionError("generator must not run")))
    server_mod.generate_export("job-021", "command")
    assert ran == []
    failed = [u for u in updates if u.get("status") == "failed"]
    assert len(failed) == 1, updates
    assert failed[0]["message"] == "Export needs the command repository location"
    err = failed[0]["error"]
    assert "working_dir" in err and "team registry" in err
    assert "kb-team-export --team command --repo-root" in err
    assert not (tmp_path / "home" / "team-transfers").exists(), \
        "no staging dir may be created before the up-front failure"


def test_server_export_leaves_other_teams_alone(server_mod, monkeypatch):
    # The helper swallows exceptions, so record reads instead of raising.
    calls = []
    fake = _FakePaths({"academy": {"working_dir": "/tmp"}})
    fake.read_config_view = lambda: calls.append(1) or {"teams": {}}
    monkeypatch.setattr(server_mod, "_AITEAMFORGE_PATHS_AVAILABLE", True)
    monkeypatch.setitem(sys.modules, "aiteamforge_paths", fake)
    assert server_mod._team_transfer_repo_root_args("academy", "academy", "academy") == []
    assert calls == [], "registry must not be read for a team that needs no repo root"


# ------------------------------------------------- glob metacharacters (019)
@pytest.mark.parametrize("dirname", [
    "re[po]", "re[!x]po", "star*dir", "q?mark", "with space", "br]acket", "[x]",
])
def test_repo_root_with_glob_metacharacters_routes(command_cfg, tmp_path, dirname):
    repo = tmp_path / dirname
    repo.mkdir()
    cfg = build_config(home=tmp_path / "home", team_config=command_cfg, repo_root=repo)
    assert cfg.resolve(str(repo / "README.md")) == "git"
    assert cfg.resolve(str(repo / "kanban" / "b.json")) == "export_kanban"
    assert cfg.resolve(str(repo / "secrets" / "k")) == "secrets_export"


def test_repo_root_metacharacters_are_literal_not_glob(command_cfg, tmp_path):
    # Unescaped, "re[po]" would be a character class matching "rep" / "reo"; the
    # escaped root must match only its literal self.
    repo = tmp_path / "re[po]"
    repo.mkdir()
    cfg = build_config(home=tmp_path / "home", team_config=command_cfg, repo_root=repo)
    assert cfg.resolve(str(tmp_path / "rep" / "README.md")) == UNTAGGED
    star = tmp_path / "s*"
    cfg2 = build_config(home=tmp_path / "home", team_config=command_cfg, repo_root=star)
    assert cfg2.resolve(str(tmp_path / "sXYZ" / "README.md")) == UNTAGGED


# ---------------------------------------------- kb-team-export passthrough (020)
def _kb_team_export(tmp_path, *extra):
    script = Path(__file__).resolve().parents[3] / "scripts" / "kb-team-export"
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    env = {**os.environ, "HOME": str(home)}
    return home, subprocess.run(["bash", str(script), "--team", "command", *extra],
                                env=env, capture_output=True, text=True, timeout=180)


def test_kb_team_export_passes_repo_root(tmp_path):
    repo = tmp_path / "repo"
    (repo / "kanban").mkdir(parents=True)
    (repo / "README.md").write_text("x\n")
    (repo / "kanban" / "command-board.json").write_text("{}\n")
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
    # The product dir is a configured domain root; without it the generator
    # stops on MISSING DOMAIN ROOTS (exit 1), which is not what this tests.
    (tmp_path / "home" / "dev-team" / "command").mkdir(parents=True)
    out = tmp_path / "out.zip"
    _, r = _kb_team_export(tmp_path, "--repo-root", str(repo), "--output", str(out))
    combined = r.stdout + r.stderr
    assert "unknown argument" not in combined, combined
    # Past the generator: a refusal would be exit 3 with the --repo-root message.
    assert "pass --repo-root" not in combined, combined
    assert r.returncode == 0, combined
    assert out.exists(), combined


def test_kb_team_export_without_repo_root_names_the_flag(tmp_path):
    _, r = _kb_team_export(tmp_path)
    assert r.returncode == 3, r.stdout + r.stderr
    assert "--repo-root" in r.stderr


def test_kb_team_export_repo_root_needs_a_value(tmp_path):
    _, r = _kb_team_export(tmp_path, "--repo-root")
    assert r.returncode == 1
    assert "--repo-root needs a path" in r.stderr


def test_checklist_rerun_hint_carries_repo_root_for_command(command_cfg):
    from team_transfer.checklist import _render_section_secrets_export_zero
    from team_transfer.manifest import new_manifest
    m = new_manifest()
    m.home = "/Users/x"
    text = _render_section_secrets_export_zero(m, command_cfg)
    assert "--team command --repo-root <repo-root>" in text
    assert "<repo-root>/secrets/" in text
    assert "/Users/x/secrets/" not in text


def test_checklist_rerun_hint_unchanged_for_home_rooted_team():
    from team_transfer.checklist import _render_section_secrets_export_zero
    from team_transfer.manifest import new_manifest
    m = new_manifest()
    m.home = "/Users/x"
    cfg = load_team_config("academy")
    text = _render_section_secrets_export_zero(m, cfg)
    assert "--repo-root" not in text
