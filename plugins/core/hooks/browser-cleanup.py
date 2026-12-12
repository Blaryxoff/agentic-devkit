import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
from typing import NamedTuple


class Process(NamedTuple):
    pid: int
    parent: int
    started: str
    command: str


LAUNCHER = ["npm", "exec", "chrome-devtools-mcp@latest"]
STANDARD_FLAGS = {"--headless", "--isolated", "--pageIdRouting", "--experimentalPageIdRouting"}
CHROME_EXECUTABLES = {"Google Chrome", "Chromium", "chrome", "chromium", "google-chrome", "chrome-headless-shell"}


def process_table():
    output = subprocess.check_output(["ps", "-ww", "-axo", "pid=,ppid=,lstart=,command="], text=True, errors="replace")
    processes = {}
    for line in output.splitlines():
        parts = line.split(maxsplit=7)
        if len(parts) == 8:
            pid, parent = map(int, parts[:2])
            processes[pid] = Process(pid, parent, " ".join(parts[2:7]), parts[7].rstrip())
    return processes


def terminal_owner(processes, hook_pid):
    current = processes.get(hook_pid)
    while current and current.parent != current.pid:
        args = current.command.split()
        name = Path(args[0]).name
        if name in {"codex", "claude", "grok"} and {"app-server", "mcp-server", "acp"}.intersection(args[1:]):
            return None
        if name == "codex":
            if len(args) > 1 and (args[1] == "exec" or "--no-daemon" in args[1:]):
                return current
            return None
        if name in {"claude", "grok"}:
            return current
        current = processes.get(current.parent)
    return None


def owned_browser(processes, hook_pid, temp):
    owner = terminal_owner(processes, hook_pid)
    if owner is None:
        return None
    launchers = []
    for process in processes.values():
        if process.parent != owner.pid:
            continue
        args = process.command.split()
        if args[:3] == LAUNCHER and "--isolated" in args[3:] and STANDARD_FLAGS.issuperset(args[3:]):
            launchers.append(process)
    if len(launchers) != 1:
        return None
    launcher = launchers[0]
    servers = [p for p in processes.values() if p.parent == launcher.pid and p.command == "chrome-devtools-mcp"]
    if len(servers) != 1:
        return None
    server = servers[0]
    paths = "|".join(re.escape(path) for path in {str(temp), str(temp.resolve())})
    profile = rf" --user-data-dir=(?:{paths})/puppeteer_dev_chrome_profile-[A-Za-z0-9]+(?: |$)"
    browsers = [
        p for p in processes.values()
        if p.parent == server.pid
        and " --type=" not in p.command
        and re.search(r" --remote-debugging-pipe(?: |$)", p.command)
        and re.search(profile, p.command)
    ]
    if len(browsers) == 1:
        return owner, launcher, server, browsers[0]
    return None


def cleanup():
    hook_pid = os.getpid()
    temp = Path(tempfile.gettempdir())
    owned = owned_browser(process_table(), hook_pid, temp)
    if owned is None:
        return
    browser = owned[-1]
    executable = subprocess.check_output(["ps", "-p", str(browser.pid), "-o", "comm="], text=True).strip()
    if Path(executable).name not in CHROME_EXECUTABLES:
        return
    if owned_browser(process_table(), hook_pid, temp) == owned:
        os.kill(browser.pid, signal.SIGTERM)


if __name__ == "__main__":
    try:
        cleanup()
    except (OSError, subprocess.CalledProcessError):
        pass
