#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from unittest.mock import patch

root = Path(sys.argv[1])
helper = root / "bin/devkit-browser-policy"
module = runpy.run_path(str(helper))

def command(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], stderr=subprocess.PIPE).decode().strip()

def commit(repo):
    command(repo, "add", "--all")
    command(repo, "-c", "user.name=Policy Test", "-c", "user.email=qa@example.invalid",
            "commit", "--quiet", "-m", "policy fixture")
    return command(repo, "rev-parse", "HEAD")

with tempfile.TemporaryDirectory() as directory:
    repo = Path(directory) / "devkit"
    repo.mkdir()
    command(repo, "init", "--quiet")
    for name, sections in module["SOURCES"].items():
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        content = "\n\n".join(f"## {section}. Test\nCanonical version one {section}" for section in sections) if sections else "Canonical version one\n"
        path.write_text(content)
    first = commit(repo)
    output = Path(directory) / "run"
    output.mkdir()
    args = [sys.executable, str(helper), "--root", str(repo), "--output-dir", str(output)]
    result = subprocess.run(args, capture_output=True, text=True, check=True)
    policy = (output / "qa-policy.md").read_text()
    manifest = json.loads((output / "qa-policy.json").read_text())
    assert result.stdout == policy
    assert manifest["revision"] == first
    assert manifest["policy_sha256"] == hashlib.sha256(policy.encode()).hexdigest()
    for name, digest in manifest["sources"].items():
        assert digest == hashlib.sha256((repo / name).read_bytes()).hexdigest()
    assert all(path.stat().st_mode & 0o777 == 0o600 for path in output.iterdir())

    changed = repo / "plugins/core/conduct/runtime-qa-evidence.md"
    changed.write_text("Uncommitted policy must not leak\n")
    assert module["snapshot"](repo)[0] == policy
    second = commit(repo)
    latest, current = module["snapshot"](repo)
    assert current["revision"] == second != first
    assert "Uncommitted policy must not leak" in latest
    assert (output / "qa-policy.md").read_text() == policy
    retry = subprocess.run(args, capture_output=True, text=True)
    assert retry.returncode != 0 and retry.stdout == ""
    assert (output / "qa-policy.md").read_text() == policy

    missing = repo / "plugins/core/conduct/browser-qa-rules.md"
    missing.write_text("## 7. Test\nRequired section six missing\n## 9. Test\nSafety\n")
    commit(repo)
    fresh = Path(directory) / "blocked"
    fresh.mkdir()
    blocked = subprocess.run(args[:-1] + [str(fresh)], capture_output=True, text=True)
    assert blocked.returncode != 0 and blocked.stdout == ""
    assert "Missing canonical browser sections: 5, 6" in blocked.stderr
    assert not list(fresh.iterdir())
    missing.unlink()
    commit(repo)
    absent = subprocess.run(args[:-1] + [str(fresh)], capture_output=True, text=True)
    assert absent.returncode != 0 and absent.stdout == ""
    assert not list(fresh.iterdir())

print("browser policy tests passed")

cleanup = runpy.run_path(str(root / "plugins/core/hooks/browser-cleanup.py"))
process = cleanup["Process"]
owned_browser = cleanup["owned_browser"]
temp = Path("/tmp")
profile = " --user-data-dir=/tmp/puppeteer_dev_chrome_profile-a1b2c3"
chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome --remote-debugging-pipe"
processes = {
    10: process(10, 1, "owner start", "codex --no-daemon -p work"),
    11: process(11, 10, "hook start", "python3 browser-cleanup.py"),
    12: process(12, 10, "launcher start", "npm exec chrome-devtools-mcp@latest --isolated"),
    13: process(13, 12, "mcp start", "chrome-devtools-mcp"),
    14: process(14, 13, "browser start", chrome + profile + " about:blank"),
    15: process(15, 14, "helper start", chrome + profile + " --type=renderer"),
    16: process(16, 1, "user browser start", chrome),
    20: process(20, 1, "peer start", "grok"),
    21: process(21, 20, "peer launcher start", "npm exec chrome-devtools-mcp@latest --headless --isolated"),
    22: process(22, 21, "peer mcp start", "chrome-devtools-mcp"),
    23: process(23, 22, "peer browser start", chrome + profile.replace("a1b2c3", "d4e5f6")),
}
assert owned_browser(processes, 11, temp)[-1].pid == 14
for owner in ("claude", "grok", "codex exec"):
    variant = processes | {10: processes[10]._replace(command=owner)}
    assert owned_browser(variant, 11, temp)[-1].pid == 14
for variant in (
    processes | {10: processes[10]._replace(command="codex app-server --no-daemon")},
    processes | {10: processes[10]._replace(command="codex")},
    processes | {12: processes[12]._replace(command="npm exec chrome-devtools-mcp@latest --isolated --browserUrl=custom")},
    processes | {14: processes[14]._replace(command=chrome + " --user-data-dir=/tmp/persistent-profile")},
    processes | {17: process(17, 10, "other launch start", processes[12].command)},
    {pid: p for pid, p in processes.items() if pid != 14},
):
    assert owned_browser(variant, 11, temp) is None

action = cleanup["cleanup"]
changed = processes | {14: processes[14]._replace(started="reused PID")}
for snapshots, expected in (([processes, processes], 1), ([processes, changed], 0)):
    with patch.dict(action.__globals__, {"process_table": lambda: snapshots.pop(0)}), \
        patch("os.getpid", return_value=11), patch("tempfile.gettempdir", return_value=str(temp)), \
        patch("subprocess.check_output", return_value=chrome.split(" --")[0]), patch("os.kill") as kill:
        action()
    assert kill.call_count == expected
    if expected:
        kill.assert_called_once_with(14, cleanup["signal"].SIGTERM)

print("browser cleanup ownership tests passed")
PY
