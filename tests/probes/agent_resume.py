#!/usr/bin/env python3
"""Exercise native agent recovery in disposable tmux and provider stores.

Exit with status 2 when any requested provider coverage is unavailable.
"""

import argparse
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread

REPO = Path(__file__).resolve().parents[2]
ASSETS = REPO / "integrations" / "agent-resume"
OWNER = "agent-recovery-probe"
SERVER = "sess-agent-probe"

EDITOR = """
vim.opt.runtimepath:prepend(vim.env.SESS_PROBE_REPO)
vim.o.shell = "/bin/sh"
local api = require("sess.api")
local terminals = require("sess.terminal.operations")
local tmux = require("sess.terminal.tmux")
local function run()
    local owner, cwd = vim.env.SESS_PROBE_OWNER, vim.env.SESS_PROBE_PROJECT
    assert(require("sess").setup({
        store_path = vim.env.SESS_PROBE_STORE,
        auto_save = false,
        smart_auto_load = "none",
        integrations = { tmux = { server = vim.env.SESS_PROBE_SERVER, agent_resume = true } },
    }))
    if vim.env.SESS_PROBE_ACTION == "create" then
        local existing = require("sess.storage").exists(owner)
        if existing then
            assert(api.session.load(owner))
        else
            assert(api.session.create(cwd, { id = owner }))
        end
        local ok, err, pane = terminals.create("")
        assert(ok, err)
        return assert(pane)
    end
    assert(api.session.load(owner))
    if vim.env.SESS_PROBE_ACTION == "live" then
        return assert(tmux.discover(owner, true))
    end
    local rows, err, warnings = terminals.list()
    assert(rows, err)
    if vim.env.SESS_PROBE_ACTION == "list" then
        return { rows = rows, warnings = warnings }
    end
    for _, row in ipairs(rows) do
        if row.id == vim.env.SESS_PROBE_SELECTION and row.recovery == "resume" then
            local ok, resume_err, pane = terminals.act("resume", row, function()
                error("Resume requested additional confirmation")
            end)
            assert(ok, resume_err)
            return assert(pane)
        end
    end
    error("Resume choice missing: " .. vim.inspect({ rows = rows, warnings = warnings }))
end
local ok, result = xpcall(run, debug.traceback)
if ok then
    vim.fn.writefile({ vim.json.encode(result) }, vim.env.SESS_PROBE_RESULT)
    vim.cmd("qa!")
else
    io.stderr:write(result .. "\\n")
    vim.cmd("cquit 1")
end
"""

PI_AUDIT = """
import { appendFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
    pi.on("session_start", (event, ctx) => {
        if (!ctx.hasUI) return;
        const manager = ctx.sessionManager;
        appendFileSync(process.env.SESS_PROBE_PI_AUDIT!, JSON.stringify({
            pane: process.env.TMUX_PANE,
            reason: event.reason,
            id: manager.getSessionId(),
            path: manager.getSessionFile() ?? null,
            cwd: manager.getCwd(),
        }) + "\\n");
    });
}
"""


class ProbeError(RuntimeError):
    pass


class SkipProbe(RuntimeError):
    pass


def wait_for(check, reason, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        found = check()
        if found:
            return found
        time.sleep(0.1)
    raise ProbeError(reason)


class Probe:
    def __init__(self, root):
        self.root = root
        self.project = root / "project"
        self.home = root / "home"
        self.pi_audit = root / "pi-events.jsonl"
        self.editor = root / "editor.lua"
        self.result = root / "result.json"
        self.ledger = root / "store" / "agent-recovery.json"
        for directory in (self.project, self.home, root / "tmux"):
            directory.mkdir()
        self.editor.write_text(EDITOR)
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.home),
            "LANG": "C.UTF-8",
            "TERM": "xterm-256color",
            "TMUX_TMPDIR": str(root / "tmux"),
            "PI_OFFLINE": "1",
            "PI_CODING_AGENT_DIR": str(root / "pi-config"),
            "PI_CODING_AGENT_SESSION_DIR": str(root / "pi-sessions"),
            "CODEX_HOME": str(root / "codex"),
            "OPENAI_API_KEY": "sess-disposable-probe",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "ALL_PROXY": "http://127.0.0.1:9",
            "NO_PROXY": "localhost,127.0.0.1",
            "SESS_PROBE_OWNER": OWNER,
            "SESS_PROBE_PROJECT": str(self.project),
            "SESS_PROBE_REPO": str(REPO),
            "SESS_PROBE_SERVER": SERVER,
            "SESS_PROBE_STORE": str(root / "store"),
            "SESS_PROBE_RESULT": str(self.result),
            "SESS_PROBE_PI_AUDIT": str(self.pi_audit),
        }
        env.update(
            {
                f"XDG_{key}_HOME": str(root / key.lower())
                for key in ("CONFIG", "DATA", "CACHE", "STATE")
            }
        )
        # The managed Pi launcher consults XDG_DATA_HOME for its Node runtime.
        user_data = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
        managed_node = user_data / "pi-node" / "current" / "bin"
        if (managed_node / "node").is_file():
            env["PATH"] = str(managed_node) + os.pathsep + env["PATH"]
        self.env = env

    def run(self, args, *, check=True, input_text=None, extra_env=None):
        result = subprocess.run(
            args,
            cwd=self.project,
            env={**self.env, **(extra_env or {})},
            input=input_text,
            capture_output=True,
            text=True,
            timeout=20,
            check=False,
        )
        if check and result.returncode:
            raise ProbeError(
                f"{shlex.join(args)} exited {result.returncode}: {result.stderr}{result.stdout}"
            )
        return result

    def tmux(self, *args, check=True):
        return self.run(["tmux", "-f", "/dev/null", "-L", SERVER, *args], check=check)

    def close(self):
        self.tmux("kill-server", check=False)

    def edit(self, action, selection="", **extra):
        self.run(
            [
                "nvim",
                "--headless",
                "-u",
                str(self.editor),
                "--noplugin",
                "-i",
                "NONE",
                "-n",
            ],
            extra_env={
                "SESS_PROBE_ACTION": action,
                "SESS_PROBE_SELECTION": selection,
                **extra,
            },
        )
        return json.loads(self.result.read_text())

    def type_line(self, pane, command):
        self.tmux("send-keys", "-t", pane, "-l", command)
        # TUIs briefly buffer bursts of characters as pasted text.
        time.sleep(0.25)
        self.tmux("send-keys", "-t", pane, "Enter")

    def capture(self, pane):
        return self.tmux("capture-pane", "-p", "-t", pane).stdout

    def wait_text(self, pane, text):
        try:
            wait_for(lambda: text in self.capture(pane), f"expected {text!r} in {pane}")
        except ProbeError as error:
            raise ProbeError(f"{error}: {self.capture(pane)}") from error

    def lose_server(self):
        pid = int(self.tmux("display-message", "-p", "#{pid}").stdout)
        os.kill(pid, signal.SIGKILL)

        # tmux can leave its socket pathname behind after SIGKILL.
        def exited():
            status = Path(f"/proc/{pid}/stat")
            try:
                return status.read_text().rsplit(")", 1)[1].split()[0] in ("Z", "X")
            except FileNotFoundError:
                return True

        wait_for(exited, "isolated tmux server did not exit")

    def choices(self):
        return self.edit("list")

    def entry(self, logical):
        return json.loads(self.ledger.read_text())["entries"][logical]

    def eligible(self, expected, provider):
        def match():
            result = self.choices()
            rows = {r["id"]: r for r in result["rows"] if r.get("recovery") == "resume"}
            if not all(logical in rows for logical in expected):
                return False
            for logical, reference in expected.items():
                actual = rows[logical]["agent"]
                assert actual["provider"] == provider, actual
                assert actual["cwd"] == str(self.project), actual
                assert actual["reference"] == reference, actual
            assert set(rows) == set(expected), rows
            return rows

        try:
            return wait_for(
                match,
                f"{provider} references did not become eligible after server loss",
            )
        except ProbeError as error:
            raise ProbeError(f"{error}: {self.choices()}") from error

    def pi_events(self):
        if not self.pi_audit.is_file():
            return []
        contents = self.pi_audit.read_text()
        return [
            json.loads(line)
            for line in contents.splitlines(keepends=True)
            if line.endswith("\n")
        ]

    def pi_event(self, pane, *, start=0, reason=None, session=None):
        return wait_for(
            lambda: next(
                (
                    event
                    for event in self.pi_events()[start:]
                    if event["pane"] == pane
                    and (reason is None or event["reason"] == reason)
                    and (session is None or event["id"] == session)
                ),
                None,
            ),
            f"Pi emitted no {reason or 'session_start'} event for {pane}",
        )


def pi_fixture(project, directory, path=None, session=None):
    session = session or str(uuid.uuid4())
    path = path or directory / f"{session}.jsonl"
    header = {
        "type": "session",
        "version": 3,
        "id": session,
        "timestamp": "2026-01-01T00:00:00.000Z",
        "cwd": str(project),
    }
    message = {
        "type": "message",
        "id": "00000001",
        "parentId": None,
        "timestamp": header["timestamp"],
        "message": {
            "role": "user",
            "content": [{"type": "text", "text": "Disposable Pi fixture"}],
            "timestamp": 1767225600000,
        },
    }
    name = {
        "type": "session_info",
        "id": "00000002",
        "parentId": message["id"],
        "timestamp": header["timestamp"],
        "name": f"probe-{session[:8]}",
    }
    path.write_text("".join(json.dumps(obj) + "\n" for obj in (header, message, name)))
    return {"id": session, "path": str(path)}


def verify_pi(probe):
    config = Path(probe.env["PI_CODING_AGENT_DIR"]) / "extensions"
    config.mkdir(parents=True)
    (config.parent / "settings.json").write_text(
        json.dumps({"radiusIntroShown": True}) + "\n"
    )
    shutil.copyfile(ASSETS / "pi.ts", config / "sess-agent-resume.ts")
    (config / "probe-audit.ts").write_text(PI_AUDIT)
    directory = Path(probe.env["PI_CODING_AGENT_SESSION_DIR"])
    directory.mkdir()
    first = pi_fixture(probe.project, directory)
    primary, secondary, ephemeral = [probe.edit("create") for _ in range(3)]

    probe.type_line(primary["pane"], shlex.join(["pi", "--session", first["path"]]))
    probe.pi_event(primary["pane"], reason="startup", session=first["id"])
    probe.type_line(secondary["pane"], "pi")
    lazy = probe.pi_event(secondary["pane"], reason="startup")
    assert Path(lazy["path"]).parent == directory, lazy
    assert not Path(lazy["path"]).exists(), lazy
    second = pi_fixture(probe.project, directory, Path(lazy["path"]), lazy["id"])

    probe.type_line(ephemeral["pane"], "pi --no-session")
    transient = probe.pi_event(ephemeral["pane"], reason="startup")
    assert transient["path"] is None, transient

    # A reload is a provider runtime replacement inside the same process.
    probe.type_line(primary["pane"], "/reload")
    probe.pi_event(primary["pane"], reason="reload", session=first["id"])
    probe.wait_text(primary["pane"], "Reloaded keybindings")
    probe.type_line(primary["pane"], "/new")
    new = probe.pi_event(primary["pane"], reason="new")
    assert new["id"] != first["id"] and not Path(new["path"]).is_file(), new
    probe.wait_text(primary["pane"], "New session started")
    wait_for(
        lambda: (
            probe.entry(primary["id"]).get("agent", {}).get("reference", {}).get("id")
            == new["id"]
        ),
        "Sess did not accept the Pi /new report",
    )
    probe.type_line(primary["pane"], "/resume")
    probe.wait_text(primary["pane"], "Resume Session")
    name = f"probe-{first['id'][:8]}"
    probe.tmux("send-keys", "-t", primary["pane"], "-l", name)
    probe.wait_text(primary["pane"], f"› {name}")
    probe.tmux("send-keys", "-t", primary["pane"], "Enter")
    probe.pi_event(primary["pane"], reason="resume", session=first["id"])
    probe.wait_text(primary["pane"], "Resumed session")
    probe.type_line(primary["pane"], "/fork")
    probe.wait_text(primary["pane"], "Fork from Message")
    probe.tmux("send-keys", "-t", primary["pane"], "Enter")
    fork = probe.pi_event(primary["pane"], reason="fork")
    assert fork["id"] != first["id"] and Path(fork["path"]).parent == directory, fork
    active = {"id": fork["id"], "path": fork["path"]}
    if not Path(active["path"]).is_file():
        pi_fixture(probe.project, directory, Path(active["path"]), active["id"])
    try:
        wait_for(
            lambda: (
                probe.entry(primary["id"]).get("agent", {}).get("reference") == active
            ),
            "Sess did not accept the Pi fork report",
        )
    except ProbeError as error:
        raise ProbeError(f"{error}: {probe.capture(primary['pane'])}") from error

    # Every editor has quit before the native processes emit these reports.
    probe.lose_server()
    expected = {primary["id"]: active, secondary["id"]: second}
    probe.eligible(expected, "pi")
    assert probe.edit("live") == [], "loading a Sess session launched a replacement"

    offset = len(probe.pi_events())
    replacement = probe.edit("resume", primary["id"])
    resumed = probe.pi_event(
        replacement["pane"], start=offset, reason="startup", session=active["id"]
    )
    assert resumed["path"] == active["path"], resumed
    assert resumed["cwd"] == str(probe.project), resumed
    wait_for(
        lambda: probe.entry(primary["id"])["state"] == "active",
        "Pi replacement report was not accepted",
    )

    # The replacement can itself be recovered after a new verified report.
    probe.lose_server()
    probe.eligible(expected, "pi")
    offset = len(probe.pi_events())
    replacement = probe.edit("resume", primary["id"])
    probe.pi_event(
        replacement["pane"], start=offset, reason="startup", session=active["id"]
    )
    wait_for(
        lambda: probe.entry(primary["id"])["state"] == "active",
        "Pi replacement report was not accepted",
    )
    probe.tmux("send-keys", "-t", replacement["pane"], "C-d")
    wait_for(
        lambda: (
            probe.tmux(
                "display-message", "-p", "-t", replacement["pane"], "#{pane_dead}"
            ).stdout.strip()
            == "1"
        ),
        "Pi did not exit cleanly",
    )
    wait_for(
        lambda: probe.entry(primary["id"])["state"] == "ended",
        "Pi clean exit was not recorded",
    )
    probe.lose_server()
    probe.eligible({secondary["id"]: second}, "pi")

    Path(second["path"]).unlink()
    assert not any(row.get("recovery") == "resume" for row in probe.choices()["rows"])
    pi_fixture(probe.project, directory, Path(second["path"]))
    assert not any(row.get("recovery") == "resume" for row in probe.choices()["rows"])
    print(
        "PASS Pi native recovery, same-cwd terminals, /reload, /new, /resume, /fork, ephemeral, lazy and missing/replaced files, and clean exit"
    )


class LocalResponses(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(self.path)
        if self.path != "/v1/responses" or "Disposable Sess probe" not in json.dumps(
            request.get("input")
        ):
            self.send_error(400)
            return
        item = {
            "id": "msg_sess_probe",
            "type": "message",
            "role": "assistant",
            "status": "completed",
            "content": [
                {
                    "type": "output_text",
                    "text": "Local probe response",
                    "annotations": [],
                }
            ],
        }
        events = [
            {
                "type": "response.output_item.added",
                "output_index": 0,
                "item": {**item, "content": [], "status": "in_progress"},
            },
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {
                "type": "response.completed",
                "response": {
                    "id": "resp_sess_probe",
                    "status": "completed",
                    "usage": {
                        "input_tokens": 1,
                        "input_tokens_details": {"cached_tokens": 0},
                        "output_tokens": 1,
                        "output_tokens_details": {"reasoning_tokens": 0},
                        "total_tokens": 2,
                    },
                },
            },
        ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in events:
            self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())


def codex_config(probe, port):
    config = Path(probe.env["CODEX_HOME"])
    config.mkdir()
    (config / "config.toml").write_text(f"""
check_for_update_on_startup = false
model_provider = "sess-probe"
model = "gpt-5"
project_root_markers = []

[model_providers.sess-probe]
name = "Sess probe"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
request_max_retries = 0
stream_max_retries = 0
""")
    hooks = json.loads((ASSETS / "codex.json").read_text())
    for groups in hooks["hooks"].values():
        for group in groups:
            for handler in group["hooks"]:
                handler["command"] = (
                    handler["command"].replace(
                        "SESS_REPORT", shlex.quote(str(ASSETS / "report"))
                    )
                    + " 2>> "
                    + shlex.quote(str(probe.root / "codex-hook-errors"))
                )
    (config / "hooks.json").write_text(json.dumps(hooks))


def verify_codex(probe):
    if any(
        (Path("/etc/codex") / name).exists()
        for name in ("config.toml", "requirements.toml", "hooks.json")
    ):
        raise SkipProbe(
            "system Codex configuration is present; disposable hook trust cannot be isolated"
        )
    with HTTPServer(("127.0.0.1", 0), LocalResponses) as server:
        server.requests = []
        codex_config(probe, server.server_port)
        worker = Thread(target=server.serve_forever)
        worker.start()
        try:
            codex_recovery(probe, server)
        finally:
            server.shutdown()
            worker.join(timeout=5)


def codex_recovery(probe, server):
    original = probe.edit("create")
    pane, logical = original["pane"], original["id"]
    probe.tmux("resize-window", "-t", pane, "-x", "120", "-y", "35")
    probe.type_line(pane, "codex --no-daemon")
    probe.wait_text(pane, "Trust all and continue")
    probe.wait_text(pane, "2 hooks are new or changed")
    probe.tmux("send-keys", "-t", pane, "Down", "Enter")
    probe.wait_text(pane, "To get started")
    probe.type_line(pane, "Disposable Sess probe")
    probe.wait_text(pane, "Local probe response")
    try:
        saved = wait_for(
            lambda: probe.entry(logical).get("agent"),
            "Sess did not accept the live Codex SessionStart report",
        )
    except ProbeError as error:
        log = probe.root / "codex-hook-errors"
        detail = log.read_text() if log.exists() else "Codex did not invoke the hook"
        raise ProbeError(f"{error}: {detail or probe.capture(pane)}") from error
    session = saved["reference"]["id"]
    assert "/v1/responses" in server.requests, server.requests

    probe.lose_server()
    probe.eligible({logical: {"id": session}}, "codex")
    initial_requests = list(server.requests)
    replacement = probe.edit("resume", logical)
    pane = replacement["pane"]
    probe.tmux("resize-window", "-t", pane, "-x", "120", "-y", "35")
    probe.wait_text(pane, "OpenAI Codex")
    probe.type_line(pane, "/status")
    probe.wait_text(pane, "Session status")
    probe.tmux("send-keys", "-t", pane, "Right", "Right")
    probe.wait_text(pane, session)
    assert server.requests == initial_requests, server.requests
    assert probe.entry(logical)["state"] in ("reserved", "active"), probe.entry(logical)
    print(
        "PASS Codex native SessionStart capture via loopback and exact Sess recovery without a prompt"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("provider", nargs="*", metavar="PROVIDER")
    options = parser.parse_args()
    providers = options.provider or ("claude", "codex", "pi")
    if any(provider not in ("claude", "codex", "pi") for provider in providers):
        parser.error("supported providers are claude, codex, and pi")
    if not sys.platform.startswith("linux") or not all(
        shutil.which(x) for x in ("nvim", "tmux")
    ):
        print("SKIP native provider probes require Linux, Neovim, and tmux")
        return 2
    failed, skipped = False, False
    for provider in providers:
        if not shutil.which(provider):
            print(f"SKIP {provider}: executable unavailable")
            skipped = True
            continue
        if provider == "claude":
            print(
                "SKIP claude: native probe requires an isolated disposable Claude Code conversation and available authentication"
            )
            skipped = True
            continue
        with tempfile.TemporaryDirectory(prefix=f"sess-{provider}-probe-") as directory:
            probe = Probe(Path(directory))
            try:
                {"pi": verify_pi, "codex": verify_codex}[provider](probe)
            except SkipProbe as error:
                print(f"SKIP {provider}: {error}")
                skipped = True
            except (
                ProbeError,
                OSError,
                subprocess.SubprocessError,
                AssertionError,
            ) as error:
                print(f"FAIL {provider}: {error}", file=sys.stderr)
                failed = True
            finally:
                probe.close()
    return 1 if failed else 2 if skipped else 0


if __name__ == "__main__":
    sys.exit(main())
