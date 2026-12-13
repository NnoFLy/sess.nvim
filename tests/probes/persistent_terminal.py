#!/usr/bin/env python3
"""Disposable PTY probes for ADR 0001. See docs/adr/0001-feasibility.md."""

import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import shlex
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time


ROOT = Path(__file__).resolve().parents[2]
NVIM = shutil.which(os.environ.get("NVIM_BIN", "nvim"))


def run(argv, env=None, check=True):
    result = subprocess.run(argv, env=env, text=True, capture_output=True, timeout=5)
    if check and result.returncode:
        raise RuntimeError(f"{shlex.join(map(str, argv))}: {result.stderr or result.stdout}")
    return result


def until(read, matches=bool):
    deadline = time.monotonic() + 5
    while True:
        value = read()
        if matches(value):
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for condition; last value: {value!r}")
        time.sleep(0.03)


class Fixture:
    def __init__(self, path):
        self.path = path
        self.socket = path / "managed"
        self.outer = path / "outer"
        self.editors = []
        self.env = os.environ.copy()
        for key in ("TMUX", "TMUX_PANE", "NVIM", "NVIM_LISTEN_ADDRESS", "VIM", "VIMRUNTIME"):
            self.env.pop(key, None)
        self.env.update(
            HOME=str(path),
            XDG_CONFIG_HOME=str(path / "config"),
            XDG_DATA_HOME=str(path / "data"),
            XDG_STATE_HOME=str(path / "state"),
            XDG_CACHE_HOME=str(path / "cache"),
            TERM="xterm-256color",
            TMUX_TMPDIR=str(path),
            SESS_PROBE_SOCKET=str(self.socket),
            SESS_PROBE_REPO=str(ROOT),
            SESS_PROBE_CWD=str(path),
        )
        self.config = path / "tmux.conf"
        self.config.write_text(
            "set -g status off\n"
            "set -g prefix None\n"
            "set -g window-size smallest\n"
            "set -g history-limit 80\n"
            "set -g remain-on-exit on\n"
            "set -g default-shell /bin/sh\n"
        )
        self.tmux("new-session", "-d", "-s", "work", "-x", "90", "-y", "27", "/bin/sh")

    def tmux(self, *args, outer=False, check=True):
        sock = self.outer if outer else self.socket
        config = "/dev/null" if outer else self.config
        return run(["tmux", "-S", sock, "-f", config, *args], self.env, check).stdout

    def pane(self, fmt):
        return self.tmux("display-message", "-p", "-t", "work:0.0", fmt).strip()

    def capture(self, *args, check=True):
        return self.tmux("capture-pane", "-p", "-t", "work:0.0", *args, check=check)

    def clients(self):
        return self.tmux("list-clients", "-F", "#{client_width}x#{client_height}").splitlines()

    def editor(self, name, cols=75, rows=23, nested=False):
        editor = Editor(self, name, cols, rows, nested)
        self.editors.append(editor)
        until(editor.ready)
        return editor

    def close(self):
        try:
            for editor in self.editors:
                editor.close()
        finally:
            self.tmux("kill-server", outer=True, check=False)
            self.tmux("kill-server", check=False)


class Editor:
    def __init__(self, fixture, name, cols, rows, nested):
        self.address = fixture.path / (name + ".sock")
        self.log = fixture.path / (name + ".jsonl")
        self.env = dict(fixture.env, SESS_PROBE_LOG=str(self.log))
        argv = [
            NVIM, "-u", "NONE", "-i", "NONE", "--noplugin", "-n", "--listen", self.address,
            "--cmd", "set nomore",
            "-S", ROOT / "tests/probes/persistent_terminal.lua",
        ]
        self.process = None
        if nested:
            command = "exec env " + shlex.join(
                [f"SESS_PROBE_LOG={self.log}", *map(str, argv)]
            )
            fixture.tmux(
                "new-session", "-d", "-n", "sentinel", "-x", str(cols), "-y", str(rows),
                "-s", "unrelated", "sleep 60", outer=True,
            )
            self.outer_pane = fixture.tmux(
                "new-window", "-P", "-F", "#{pane_id}",
                "-t", "unrelated:", "-n", "editor", command, outer=True,
            ).strip()
            self.fixture = fixture
        else:
            self.master, slave = pty.openpty()
            os.set_blocking(self.master, False)
            self.set_size(cols, rows)
            try:
                self.process = subprocess.Popen(
                    argv, env=self.env, stdin=slave, stdout=slave, stderr=slave,
                    start_new_session=True,
                )
            finally:
                os.close(slave)

    def set_size(self, cols, rows):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        if self.process:
            self.process.send_signal(signal.SIGWINCH)

    def drain(self):
        output = bytearray()
        if self.process:
            while True:
                try:
                    output.extend(os.read(self.master, 65536))
                except BlockingIOError:
                    break
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
        return bytes(output)

    def ready(self):
        self.drain()
        return self.address.exists() and self.eval("terminal_probe ~= nil")

    def eval(self, expression):
        self.drain()
        quoted = "'" + f"vim.json.encode({expression})".replace("'", "''") + "'"
        result = run([NVIM, "--server", self.address, "--remote-expr", f"luaeval({quoted})"], self.env)
        return json.loads(result.stdout or result.stderr)

    def call(self, method, *args):
        values = ", ".join(json.dumps(arg, ensure_ascii=False) for arg in args)
        return self.eval(f"terminal_probe.{method}({values})")

    def send_keys(self, keys, check=True):
        run([NVIM, "--server", self.address, "--remote-send", keys], self.env, check)

    def quit(self, check=True):
        self.send_keys("<Esc>:qa!<CR>", check)

    def close(self):
        if self.process:
            if self.process.poll() is None:
                self.process.kill()
            self.process.wait(timeout=5)
            os.close(self.master)
        else:
            def pane_open():
                panes = self.fixture.tmux("list-panes", "-a", "-F", "#{pane_id}", outer=True)
                return self.outer_pane in panes.splitlines()

            if pane_open():
                self.quit(check=False)
                until(lambda: not pane_open())


def lines_with(editor, marker):
    return until(lambda: editor.call("lines"), lambda lines: any(marker in line for line in lines))


def open_history(fixture, editor, pattern):
    before = (fixture.clients(), fixture.pane("#{pane_width}x#{pane_height}"))
    expected = re.findall(pattern, fixture.capture("-e", "-S", "-"))
    buffer = editor.call("open_history")
    actual = until(
        lambda: re.findall(pattern, "\n".join(editor.call("history_lines", buffer))),
        lambda markers: markers == expected,
    )
    assert (fixture.clients(), fixture.pane("#{pane_width}x#{pane_height}")) == before
    return buffer, actual


def history(fixture):
    first = fixture.editor("first")
    assert first.call("attach", True)["client"] == -1
    first.call("send", "stty -echo; printf 'READY\\n'")
    lines_with(first, "READY")
    cwd = fixture.path / "changed cwd"
    cwd.mkdir()
    first.call(
        "send", f"cd {shlex.quote(str(cwd))}; "
        "i=1; while [ \"$i\" -le 150 ]; do "
        "printf '\\033[31;1mH%03d\\033[0m \\033[4mUNDER\\033[0m PLAIN\\n' \"$i\"; "
        "if [ $((i%4)) -eq 0 ]; then sleep .025; fi; "
        "i=$((i+1)); done; printf 'LIVE_READY\\n'",
    )
    lines_with(first, "LIVE_READY")
    pane_pid = fixture.pane("#{pane_pid}")
    attrs = first.call("attributes")
    assert attrs and len(set(attrs)) == 3, attrs
    first_yank = first.call("yank", "H100")
    retained = fixture.capture("-e", "-S", "-")
    assert "H001" not in retained and "H100" in retained
    assert "\x1b[" in retained and "UNDER" in retained
    print(
        f"tmux before handoff: {len(re.findall(r'H[0-9]{3}', retained))} history markers with SGR; "
        f"first editor live styles={attrs}, H100 yank={first_yank!r}"
    )
    snapshot, markers = open_history(fixture, first, r"H[0-9]{3}")
    assert "H100" in markers and "H001" not in markers
    inspection = first.call("inspect_history", "H100")
    assert inspection["text"] == "H100 UNDER PLAIN\n", inspection
    assert len(set(inspection["attrs"])) == 3, inspection
    first.call("send", "printf 'SNAPSHOT_NEW\\n'")
    until(lambda: fixture.capture("-S", "-"), lambda capture: "\nSNAPSHOT_NEW\n" in capture)
    fresh, new_markers = open_history(fixture, first, r"H[0-9]{3}|SNAPSHOT_NEW")
    assert fresh != snapshot and new_markers[-1] == "SNAPSHOT_NEW"
    assert re.findall(r"H[0-9]{3}|SNAPSHOT_NEW", "\n".join(first.call("history_lines", snapshot))) == markers
    print(f"separate styled history: {len(markers)} markers matched; native H100 yank and three styles verified")

    first.call(
        "send", "i=1; while [ \"$i\" -le 45 ]; do "
        "printf 'W%03d\\n' \"$i\"; i=$((i+1)); sleep .06; done; printf 'W_DONE\\n'",
    )
    until(lambda: fixture.capture("-S", "-"), lambda text: "\nW003\n" in text)
    first.process.kill()
    assert first.process.wait(timeout=5) == -signal.SIGKILL
    second = fixture.editor("second", cols=53, rows=17, nested=True)
    nested_state = second.call("attach", False)
    assert nested_state["nested"]
    until(fixture.clients, lambda clients: len(clients) == 1)
    lines_with(second, "W_DONE")
    assert fixture.pane("#{pane_pid}") == pane_pid
    second.call("send", "printf 'QUESTION_OK '; pwd")

    def matching_screen():
        screen = [line.rstrip() for line in fixture.capture().splitlines()]
        lines = second.call("lines")
        if any(f"QUESTION_OK {cwd}" in line for line in lines):
            if [line.rstrip() for line in lines[-len(screen):]] == screen:
                return lines
        return None

    second_lines = until(matching_screen)
    recovered = re.findall(r"^W[0-9]{3}$", "\n".join(second_lines), re.MULTILINE)
    server_wave = re.findall(r"^W[0-9]{3}$", fixture.capture("-S", "-"), re.MULTILINE)
    assert len(server_wave) == 45 and len(set(server_wave)) == 45
    print(
        f"nested reconnect with inherited TMUX: H100 yank={second.call('yank', 'H100')!r}; "
        f"wave {len(recovered)}/45, duplicates={len(recovered) - len(set(recovered))}, "
        f"missing={sorted(set(server_wave) - set(recovered))}; live screen, PID and cwd matched"
    )
    assert any("QUESTION_OK" in line for line in second_lines)

    third = fixture.editor("third", cols=78, rows=25)
    third.call("attach", True)
    third_lines = lines_with(third, "QUESTION_OK")
    assert not any("H100" in line for line in third_lines)
    sizes = until(fixture.clients, lambda clients: len(clients) == 2)
    small = until(lambda: fixture.pane("#{pane_width}x#{pane_height}"), lambda size: size == "53x16")
    print(f"shared: clients={sizes}, pane={small}; later view cannot find H100")
    third.set_size(42, 14)
    until(lambda: fixture.pane("#{pane_width}x#{pane_height}"), lambda size: size == "42x13")
    third.quit()
    assert third.process.wait(timeout=5) == 0
    until(lambda: fixture.pane("#{pane_width}x#{pane_height}"), lambda size: size == "53x16")
    print("shared: resizing smaller client shrank pane, its exit restored remaining client's size")
    assert fixture.tmux(
        "list-windows", "-t", "unrelated", "-F", "#{window_name}", outer=True
    ).splitlines() == ["sentinel", "editor"]

    peer = fixture.editor("peer", cols=68, rows=21)
    peer.call("attach", True)
    lines_with(peer, "QUESTION_OK")
    fixture.tmux("resize-window", "-t", "unrelated:editor", "-x", "49", "-y", "16", outer=True)
    until(lambda: fixture.pane("#{pane_width}x#{pane_height}"), lambda size: size == "49x15")
    second.call("send", "printf 'COMPLETED_MARKER\\n'; exit 37")
    assert until(lambda: fixture.pane("#{pane_dead}:#{pane_dead_status}"), lambda state: state == "1:37")
    for editor in (second, peer):
        lines_with(editor, "COMPLETED_MARKER")
    completed = fixture.editor("completed")
    completed.call("attach", True)
    lines_with(completed, "COMPLETED_MARKER")
    second.quit()
    until(lambda: fixture.pane("#{pane_width}x#{pane_height}"), lambda size: size == "68x20")
    print("shared: resized and closed nested editor; only its own view detached")
    print("completed: both views and a fresh attachment can see the final marker; tmux exit status=37")
    _, completed_markers = open_history(fixture, completed, r"W[0-9]{3}|COMPLETED_MARKER")
    assert completed_markers[-1] == "COMPLETED_MARKER" and "W001" in completed_markers


def deletion(fixture):
    actions = {
        "bdelete": [None],
        "bunload": [None],
        "bwipeout": [None],
        "bdelete!": [None, "BufWinLeave", "BufUnload", "BufDelete", "BufWipeout"],
        "bunload!": [None, "BufUnload"],
        "bwipeout!": [None, "BufWinLeave", "BufUnload", "BufDelete", "BufWipeout"],
        "api": [None],
        "api-force": [None, "BufWinLeave", "BufUnload", "BufDelete", "BufWipeout"],
        "api-unload-force": [None, "BufUnload"],
        "api-hidden-force": [None, "BufUnload", "BufDelete", "BufWipeout"],
        "wipe-on-hide": [None, "BufWinLeave", "BufUnload"],
        "enew": [None, "BufWinLeave"],
        "switch": [None],
        "unload": ["Sess prompt", None],
    }
    editor = fixture.editor("deletion")
    result_file = Path(str(editor.log) + ".result")
    pid = fixture.pane("#{pane_pid}")
    editor.call("attach", True)
    until(fixture.clients)
    editor.call("send", "stty -echo; printf 'DELETE_RETAINED\\n'")
    lines_with(editor, "DELETE_RETAINED")
    before = editor.call("state")
    for key in (b"c", b"y"):
        editor.drain()
        os.write(editor.master, b":confirm bdelete\r")
        prompt = bytearray()

        def read_prompt():
            prompt.extend(editor.drain())
            return bytes(prompt[-200:])

        until(read_prompt, lambda text: b"(C)ancel:" in text)
        os.write(editor.master, key)
        if key == b"c":
            assert editor.call("state") == before
        else:
            until(lambda: editor.call("state"), lambda state: not state["valid"])
        assert fixture.pane("#{pane_pid}:#{pane_dead}") == f"{pid}:0"
    print(":confirm bdelete: Cancel preserved view and client; Yes removed both, workload survived")

    for action, cancellations in actions.items():
        for cancel in cancellations:
            if action == "unload" and cancel:
                assert editor.call("setup_session")
            editor.call("attach", True)
            until(fixture.clients, lambda clients: len(clients) == 1)
            result_file.unlink(missing_ok=True)
            args = (action, cancel) if cancel else (action,)
            editor.call("queue_action", *args)
            output = bytearray()

            def read_result():
                terminal_output = editor.drain()
                output.extend(terminal_output)
                if b"Press ENTER" in terminal_output:
                    os.write(editor.master, b"\r")
                return result_file.read_text() if result_file.exists() else ""

            try:
                outcome = json.loads(until(read_result))
            except AssertionError as exc:
                raise AssertionError(f"{action} {cancel}: {output[-1800:]!r}") from exc
            assert outcome["ok"], outcome
            result = outcome["result"]
            before, after = result["before"], result["after"]
            unchanged = all(before[key] == after[key] for key in before)
            if cancel and cancel != "Sess prompt":
                assert any(entry["event"] == cancel for entry in result["events"]) or action == "wipe-on-hide"
            if action == "unload" and cancel:
                assert unchanged and not result["ok"], result
            if action == "unload" and not cancel:
                assert not after["valid"] and result["ok"], result
            events = " ".join(
                entry["event"] + ("+" if entry["displayed"] else "-")
                for entry in result["events"]
            )
            message = result.get("error", "")
            error = next(
                (token for token in ("E89", "PROBE_CANCEL", "unload cancelled") if token in message),
                message.split("\n")[0],
            )
            assert fixture.pane("#{pane_pid}:#{pane_dead}") == f"{pid}:0"
            assert "DELETE_RETAINED" in fixture.capture("-S", "-")
            print(
                f"{action:16} {cancel or '-':12} unchanged={str(unchanged):5} "
                f"valid/loaded/listed={int(after['valid'])}{int(after['loaded'])}{int(after['listed'])} "
                f"client={after['client']:3} events={events} {error}"
            )
    editor.call("attach", True)
    assert editor.call("watch")
    editor.quit()
    assert editor.process.wait(timeout=5) == 0
    assert fixture.pane("#{pane_pid}:#{pane_dead}") == f"{pid}:0"
    events = [json.loads(line)["event"] for line in editor.log.read_text().splitlines()]
    print(f"quit events={events}; workload survived")


def stop(fixture):
    first = fixture.editor("first")
    second = fixture.editor("second", cols=52, rows=18, nested=True)
    first.call("attach", True)
    second.call("attach", True)
    first.call(
        "send", "stty -echo; trap 'printf \"STOPPED_MARKER\\n\"; exit 42' TERM; "
        "i=1; while [ \"$i\" -le 45 ]; do printf 'RETAIN%02d\\n' \"$i\"; i=$((i+1)); done; "
        "printf 'STOP_READY\\n'; while :; do sleep .1; done",
    )
    for editor in (first, second):
        lines_with(editor, "STOP_READY")
    pane_id, pane_pid = fixture.pane("#{pane_id} #{pane_pid}").split()
    until(fixture.clients, lambda clients: len(clients) == 2)
    os.kill(int(pane_pid), signal.SIGTERM)
    until(lambda: fixture.pane("#{pane_dead}:#{pane_dead_status}"), lambda state: state == "1:42")
    assert fixture.pane("#{pane_id}") == pane_id
    for editor in (first, second):
        lines_with(editor, "STOPPED_MARKER")
    assert "RETAIN01" in fixture.capture("-S", "-")
    reopened = fixture.editor("reopened")
    reopened.call("attach", True)
    lines_with(reopened, "STOPPED_MARKER")
    fixture.tmux("kill-pane", "-t", pane_id)
    for editor in (first, second, reopened):
        until(lambda: editor.call("state")["client"], lambda code: code != -1)
    assert not fixture.capture("-S", "-", check=False)
    print("stop: same pane retained with status 42 and output across editors; kill-pane removed it")


def confirm(editor, action, key):
    result = Path(str(editor.log) + ".result")
    result.unlink(missing_ok=True)
    editor.call("queue_confirmation", action)
    output = bytearray()

    def prompt():
        output.extend(editor.drain())
        return bytes(output[-300:])

    until(prompt, lambda text: b"persistent terminal?" in text and b"]ancel:" in text)
    os.write(editor.master, key)
    return until(lambda: result.read_text().strip() if result.exists() else "") == "1"


def session_processes(leader):
    rows = run(["ps", "-A", "-o", "pid=", "-o", "sid=", "-o", "stat="]).stdout.splitlines()
    return sorted(int(pid) for pid, sid, state in map(str.split, rows) if int(sid) == leader and "Z" not in state)


def stop_workload(fixture, pipeline):
    first = fixture.editor("first")
    second = fixture.editor("second", cols=52, rows=18, nested=True)
    first.call("attach", True)
    second.call("attach", True)
    first.call(
        "send", "stty -echo; "
        "i=1; while [ \"$i\" -le 55 ]; do printf 'RETAIN%02d\\n' \"$i\"; i=$((i+1)); done; "
        "printf 'STOP_READY\\n'",
    )
    lines_with(first, "STOP_READY")
    leader = int(fixture.pane("#{pane_pid}"))
    pane = fixture.pane("#{pane_id}")
    command = "sh -c 'printf JOB_READY; sleep 60 & wait' | cat" if pipeline else "printf JOB_READY; sleep 60"
    first.call("send", command)
    for editor in (first, second):
        lines_with(editor, "JOB_READY")
    processes = until(lambda: session_processes(leader), lambda pids: len(pids) >= (4 if pipeline else 2))
    state = first.call("state")
    assert not confirm(first, "Stop", b"c")
    assert first.call("state") == state and session_processes(leader) == processes
    assert confirm(first, "Stop", b"s")
    for pid in processes:
        if pid != leader:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
    until(lambda: session_processes(leader), lambda pids: pids == [leader])
    os.kill(leader, signal.SIGTERM)
    # Interactive shells may ignore SIGTERM.
    try:
        os.kill(leader, signal.SIGKILL)
    except ProcessLookupError:
        pass
    status = until(lambda: fixture.pane("#{pane_dead}:#{pane_dead_status}:#{pane_dead_signal}"),
                   lambda value: value.startswith("1:") and value != "1::")
    assert fixture.pane("#{pane_id}") == pane and not session_processes(leader)
    for editor in (first, second):
        lines_with(editor, "Pane is dead")
        _, markers = open_history(fixture, editor, r"RETAIN[0-9]{2}|JOB_READY")
        assert markers[0] == "RETAIN01" and markers[-1] == "JOB_READY"
    assert not confirm(first, "Remove", b"c")
    assert fixture.pane("#{pane_id}") == pane
    assert confirm(first, "Remove", b"r")
    fixture.tmux("kill-pane", "-t", pane)
    for editor in (first, second):
        until(lambda: editor.call("state")["client"], lambda code: code != -1)
    assert not fixture.capture("-S", "-", check=False)
    workload = "pipeline" if pipeline else "foreground job"
    print(f"{workload}: confirmed stop ended {len(processes)} processes; both editors retained {pane} ({status}) and its history")
    print("cancel preserved view/client/processes; separate confirmed removal disconnected both clients and removed history")


def plugin(fixture):
    client = ["tmux", "-L", "default"]

    def tmux(*args):
        return run([*client, *args], fixture.env).stdout

    def pane():
        return tmux("list-panes", "-a", "-F", "#{pane_id}|#{pane_pid}|#{pane_dead}|#{pane_dead_signal}|#{pane_width}x#{pane_height}").strip().split("|")

    def choose(editor, action, prompt, key):
        result = Path(str(editor.log) + ".result")
        result.unlink(missing_ok=True)
        editor.call("queue_terminal_action", action)
        output = bytearray()

        def read():
            output.extend(editor.drain())
            return bytes(output[-500:])

        until(read, lambda text: prompt in text and b"]ancel:" in text)
        os.write(editor.master, key)
        response = json.loads(until(lambda: result.read_text() if result.exists() else ""))
        assert response["ok"], response

    try:
        first = fixture.editor("first")
        assert first.call("setup_plugin", True)["client"] == -1
        first.call("send", "stty -echo; printf 'PLUGIN_READY\\n'")
        lines_with(first, "PLUGIN_READY")
        original = pane()
        second = fixture.editor("second", cols=54, rows=18, nested=True)
        assert second.call("setup_plugin", False)["nested"]
        lines_with(second, "PLUGIN_READY")
        until(pane, lambda state: state[-1] == "54x17")

        closed = fixture.editor("closed")
        assert closed.call("setup_plugin", False)["client"] == -1
        closed.quit()
        assert closed.process.wait(timeout=5) == 0
        assert pane()[:2] == original[:2]

        first.process.kill()
        assert first.process.wait(timeout=5) == -signal.SIGKILL
        third = fixture.editor("third", cols=75, rows=22)
        assert third.call("setup_plugin", False)["client"] == -1
        assert pane()[:2] == original[:2]
        third.call("send", "printf 'RECONNECTED '; pwd")
        lines_with(second, "RECONNECTED " + str(fixture.path))
        third.call("send", "sh -c 'printf PIPE_ACTIVE; sleep 60 & wait' | cat")
        lines_with(second, "PIPE_ACTIVE")
        leader = int(original[1])
        processes = until(lambda: session_processes(leader), lambda pids: len(pids) >= 4)
        before = third.call("state")
        choose(third, 3, b"Stop this persistent terminal workload?", b"c")
        assert third.call("state") == before and pane()[:3] == original[:3]
        choose(third, 4, b"This also ends its running workload.", b"c")
        assert session_processes(leader) == processes
        choose(third, 3, b"Stop this persistent terminal workload?", b"s")
        until(pane, lambda state: state[:1] == original[:1] and state[2:4] == ["1", "9"])
        assert not session_processes(leader)
        for editor in (second, third):
            until(lambda: editor.eval(
                'require("sess.terminal.views").agent_workload(vim.api.nvim_get_current_buf(), '
                'vim.b.terminal_job_id) == false'
            ))
            assert editor.call("state")["displayed"]
        second.send_keys("i")
        until(lambda: second.eval("vim.api.nvim_get_mode().mode") == "t")
        second.eval("(function() vim.api.nvim_feedkeys('z', 'n', false); return true end)()")
        second.send_keys("<C-\\><C-N>")
        until(lambda: second.eval("vim.api.nvim_get_mode().mode") == "nt")
        assert second.call("state")["displayed"]
        for editor, key in ((second, "<CR>"), (third, "x")):
            assert editor.call("state")["displayed"]
            editor.send_keys("i")
            until(lambda: editor.eval("vim.api.nvim_get_mode().mode") == "t")
            editor.send_keys(key)
            until(lambda: editor.call("state"), lambda state: not state["valid"] and state["client"] != -1)
        assert "PLUGIN_READY" in tmux("capture-pane", "-p", "-e", "-S", "-", "-t", original[0])
        choose(third, 2, b"Remove this terminal and its retained history?", b"r")
        assert run([*client, "list-panes", "-a"], fixture.env, check=False).returncode
        print("plugin: both views stayed open after Stop and closed on local keypresses; tmux kept history until Remove")

        completed_buf = third.eval(
            "(function() vim.cmd([[vert Sess term printf 'FAST OUTPUT\\n'; exit 7]]); "
            "return vim.api.nvim_get_current_buf() end)()"
        )
        until(lambda: third.eval(
            f'vim.api.nvim_buf_get_lines({completed_buf}, 0, -1, false)'
        ), lambda lines: any("FAST OUTPUT" in line for line in lines))
        third.send_keys("i")
        until(lambda: third.eval("vim.api.nvim_get_mode().mode") == "t")
        third.send_keys("<CR>")
        until(lambda: not third.eval(f"vim.api.nvim_buf_is_valid({completed_buf})"))
        assert pane()[2] == "1"
        print("plugin: an immediate exit left its output in the requested split until Enter")
    finally:
        run([*client, "kill-server"], fixture.env, check=False)


def mouse_gesture(fixture):
    """Measure ownership at the real TUI/tmux boundary, not via key notation."""
    client = ["tmux", "-L", "default"]

    def tmux(*args):
        return run([*client, *args], fixture.env).stdout.strip()

    press = b"\x1b[<0;6;5M"
    click_release = b"\x1b[<0;6;5m"
    drag = b"\x1b[<32;14;6M"
    release = b"\x1b[<0;14;6m"

    try:
        editor = fixture.editor("mouse")
        editor.call("setup_plugin", True)
        live_win, live_buf = editor.eval(r"""(function()
            vim.o.mouse = 'a'
            vim.o.mousetime = 0
            vim.cmd.startinsert()
            return {vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()}
        end)()""")
        until(lambda: editor.eval("vim.fn.mode()") == "t")

        def pane_mode():
            return tmux("display-message", "-p", "#{pane_in_mode}")

        def current_buffer():
            return editor.eval("vim.api.nvim_get_current_buf()")

        editor.call(
            "send", r"stty -echo; clear; printf '\033[5;1HABCDEORIGINAL\033[6;1Habcdefghijklmno\n'; "
            r"read done; printf 'SHELL READY\n'",
        )
        lines_with(editor, "ABCDEORIGINAL")
        os.write(editor.master, press + click_release)
        until(lambda: editor.eval("vim.fn.getmousepos().screencol") == 6)
        assert current_buffer() == live_buf and pane_mode() == "0"
        print("plain click: live buffer unchanged, tmux pane_in_mode=0", flush=True)

        os.write(editor.master, press + drag + release)
        until(pane_mode, lambda mode: mode == "1")
        assert current_buffer() == live_buf
        tmux("send-keys", "-X", "cancel")
        until(pane_mode, lambda mode: mode == "0")
        tmux("send-keys", "Enter")
        lines_with(editor, "SHELL READY")
        print("native ordinary fast drag: tmux entered copy mode; live buffer unchanged", flush=True)

        expected = press + drag + release
        app = (
            "import os, select, time, tty; tty.setraw(0); "
            "os.write(1, b'\\x1b[?1002h\\x1b[?1006h\\r\\nGESTURE READY\\r\\n'); "
            "data = b''; deadline = time.monotonic() + 2; "
            f"exec('while len(data) < {len(expected)} and select.select([0], [], [], "
            "max(0, deadline - time.monotonic()))[0]: data += os.read(0, 64)'); "
            "os.write(1, b'\\x1b[?1002l\\x1b[?1006l\\r\\nGESTURE BYTES:' + data.hex().encode() + b'\\r\\n')"
        )

        def app_reports():
            return [line.partition("GESTURE BYTES:")[2] for line in editor.call("lines") if "GESTURE BYTES:" in line]

        def start_app(label):
            command = shlex.quote(app.replace("GESTURE READY", label))
            editor.call("send", f'saved=$(stty -g); python3 -c {command}; stty "$saved"')
            lines_with(editor, label)
            assert tmux("display-message", "-p", "#{mouse_any_flag}") == "1"

        start_app("BURST READY")
        os.write(editor.master, expected)
        received = until(app_reports)[0]
        assert current_buffer() == live_buf and pane_mode() == "0"
        print(f"mouse-aware application, burst: received={received}, injected={expected.hex()}", flush=True)

        start_app("PACED READY")
        for event, pos in ((press, [6, 5]), (drag, [14, 6]), (release, None)):
            os.write(editor.master, event)
            if pos:
                until(lambda: editor.eval("{vim.fn.getmousepos().screencol, vim.fn.getmousepos().screenrow}") == pos)
        reports = until(app_reports, lambda values: len(values) == 2)
        assert reports[-1] == expected.hex(), reports
        print(f"mouse-aware application, individually processed: received={reports[-1]}", flush=True)

        # Observe what a buffer-local interception would actually see. Start the
        # real capture on drag, but deliberately hold delivery until after release.
        editor.eval(r"""(function()
            local p = terminal_probe
            local tmux = require('sess.terminal.tmux')
            p.gesture = {}
            for _, key in ipairs({'LeftMouse', 'LeftDrag', 'LeftRelease'}) do
                vim.keymap.set('t', '<' .. key .. '>', function()
                    local mouse = vim.fn.getmousepos()
                    table.insert(p.gesture, {key, mouse.screencol, mouse.screenrow})
                    if key == 'LeftDrag' then
                        local win = vim.api.nvim_get_current_win()
                        local buf = vim.api.nvim_get_current_buf()
                        local record = assert(require('sess.terminal.operations').list())[1]
                        if p.bad_capture then record.pid = record.pid + 1 end
                        tmux.capture_scrollback_async(record, function(content, err, anchor)
                            p.deliver_gesture = function()
                                return {content ~= nil, err or '',
                                    win == vim.api.nvim_get_current_win() and buf == vim.api.nvim_get_current_buf(),
                                    anchor ~= nil}
                            end
                        end)
                    end
                end, {buffer = true})
            end
            return true
        end)()""")

        def held_gesture(start=press):
            editor.eval("(function() terminal_probe.gesture = {}; "
                        "terminal_probe.deliver_gesture = nil; return true end)()")
            os.write(editor.master, start + drag + release)
            events = until(lambda: editor.eval("terminal_probe.gesture"), lambda value: len(value) == 3)
            assert [event[0] for event in events] == ["LeftMouse", "LeftDrag", "LeftRelease"], events
            until(lambda: editor.eval("terminal_probe.deliver_gesture ~= nil"))
            assert pane_mode() == "0", "test interception leaked a native drag to tmux"
            return events

        events = held_gesture()
        outcome = editor.call("deliver_gesture")
        assert outcome == [True, "", True, True], outcome
        print(f"intercepted burst before capture delivery: {events}; capture={outcome}", flush=True)

        other_events = held_gesture(b"\x1b[<0;8;5M")
        print(f"intercepted burst with a different press cell (8,5): {other_events}; "
              f"same trace={other_events == events}", flush=True)
        editor.eval("(function() vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, "
                    "{split='right', win=0}); return true end)()")
        stale = editor.call("deliver_gesture")
        assert stale == [True, "", False, True], stale
        editor.eval(f"(function() vim.api.nvim_set_current_win({live_win}); vim.cmd.startinsert(); return true end)()")
        until(lambda: editor.eval("vim.fn.mode()") == "t")
        editor.eval("(function() terminal_probe.bad_capture = true; return true end)()")
        held_gesture()
        failed = editor.call("deliver_gesture")
        assert not failed[0] and "changed or has completed" in failed[1] and failed[2] and not failed[3], failed
        assert current_buffer() == live_buf
        print(f"held stale and target-guard-rejected captures: stale={stale}, failed={failed}", flush=True)
    finally:
        run([*client, "kill-server"], fixture.env, check=False)


def scrollback(fixture):
    client = ["tmux", "-L", "default"]

    def tmux(*args):
        return run([*client, *args], fixture.env).stdout

    def enter(editor):
        if editor.eval("vim.fn.mode()") != "t":
            editor.send_keys("i")
        until(lambda: editor.eval("vim.fn.mode()") == "t")

    def buffer(editor):
        return editor.eval("vim.api.nvim_get_current_buf()")

    def keyboard_history(editor, live, key="<C-\\><C-N>"):
        editor.send_keys(key)
        return until(lambda: buffer(editor), lambda current: current != live)

    def visible_output(editor, marker):
        return until(
            lambda: editor.eval("vim.api.nvim_buf_get_lines(0, 0, -1, false)"),
            lambda lines: any(marker in line for line in lines),
        )

    def session(editor, action):
        editor.eval(f"(function() assert(require('sess.api').session.{action}); return true end)()")

    try:
        first = fixture.editor("first")
        first.call("setup_plugin", True)
        first.call("send", "stty -echo; printf 'EARLY MARKER\\n'; seq 70; printf 'READY MARKER\\n'")
        lines_with(first, "READY MARKER")
        first.quit()
        assert first.process.wait(timeout=5) == 0

        editor = fixture.editor("reconnected")
        editor.eval(r"""(function()
            vim.o.eventignore = "CursorHold"
            terminal_probe.closed_buffers = {}
            vim.api.nvim_create_autocmd("TermClose", {
                callback = function(event)
                    table.insert(terminal_probe.closed_buffers, event.buf)
                end,
            })
            for _, key in ipairs({ "<M-[>", "<C-M-[>" }) do
                vim.keymap.set("t", key, "<C-\\><C-N>", { remap = true })
            end
            vim.api.nvim_create_autocmd("TermOpen", {
                callback = function(event)
                    vim.bo[event.buf].bufhidden = "wipe"
                    local function start()
                        vim.schedule(function()
                            if vim.api.nvim_get_current_buf() == event.buf then
                                vim.cmd.startinsert()
                            end
                        end)
                    end
                    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
                        buffer = event.buf,
                        callback = start,
                    })
                    start()
                end,
            })
            return true
        end)()""")
        editor.call("setup_plugin", False)
        live = buffer(editor)
        window = editor.eval("vim.api.nvim_get_current_win()")
        clients = tmux("list-clients", "-F", "#{client_pid}")
        editor.eval("(function() vim.o.mouse = 'a'; return true end)()")
        until(lambda: editor.eval("vim.fn.mode()") == "t")
        editor.eval(r"""(function()
            vim.o.number = true
            vim.o.relativenumber = true
            vim.o.signcolumn = "yes:2"
            vim.o.foldcolumn = "2"
            vim.wo.number = false
            vim.wo.relativenumber = false
            vim.wo.signcolumn = "no"
            vim.wo.foldcolumn = "0"
            vim.wo.winhighlight = "Normal:NormalFloat"
            return true
        end)()""")
        live_text_width = editor.eval("vim.api.nvim_win_get_width(0) - vim.fn.getwininfo()[1].textoff")
        pane_width = int(tmux("display-message", "-p", "#{pane_width}").strip())
        wrapped_token = "WRAPλTOKEN"
        editor.call(
            "send",
            "printf '\\033[31m%s\\033[0m\\n' "
            + "x" * (pane_width - 4)
            + wrapped_token
            + "; seq 16; printf 'WRAP READY\\n'",
        )
        lines_with(editor, "WRAP READY")
        history = keyboard_history(editor, live, "<M-[>")
        visible_output(editor, "EARLY MARKER")
        assert editor.eval("vim.api.nvim_get_current_win()") == window
        assert editor.eval("vim.fn.mode()") == "n"
        assert editor.eval("vim.o.eventignore") == "CursorHold"
        assert tmux("list-clients", "-F", "#{client_pid}") == clients
        bottom = editor.eval("vim.fn.line('w0')")
        assert bottom > 1
        assert not any(wrapped_token in line for line in editor.call("history_lines", history))
        assert editor.eval("vim.api.nvim_win_get_width(0) - vim.fn.getwininfo()[1].textoff") == live_text_width
        assert editor.eval("vim.wo.winhighlight") == "Normal:NormalFloat"
        assert not editor.eval("vim.wo.number") and not editor.eval("vim.wo.relativenumber")
        assert editor.eval("vim.wo.signcolumn") == "no" and editor.eval("vim.wo.foldcolumn") == "0"
        editor.send_keys("gg/WRAP READY<CR>")
        until(lambda: editor.eval("vim.fn.getline('.')"), lambda line: "WRAP READY" in line)
        editor.set_size(pane_width + 25, 23)
        visible_output(editor, wrapped_token)
        until(lambda: editor.eval("vim.fn.getline('.')"), lambda line: "WRAP READY" in line)
        assert buffer(editor) == history
        editor.send_keys(f"gg/{wrapped_token}<CR>yy")
        until(lambda: wrapped_token in editor.eval("vim.fn.getreg('\"')"))
        styled, plain = editor.eval("""(function()
            vim.cmd.nohlsearch()
            vim.cmd.normal({ args = { "zt" }, bang = true })
            vim.cmd.redraw()
            local function attr(line)
                local pos = vim.fn.screenpos(0, line, 1)
                assert(pos.row > 0 and pos.col > 0)
                return vim.fn.screenattr(pos.row, pos.col)
            end
            local line = vim.fn.line(".")
            return { attr(line), attr(line + 1) }
        end)()""")
        assert styled != plain
        editor.send_keys("gg/EARLY MARKER<CR>yy")
        until(lambda: "EARLY MARKER" in editor.eval("vim.fn.getreg('\"')"))

        session(editor, "load('pty')")
        assert buffer(editor) == history
        assert tmux("list-clients", "-F", "#{client_pid}") == clients
        editor.call("send", "printf 'OUTPUT WHILE BROWSING\\n'")
        lines_with(editor, "OUTPUT WHILE BROWSING")
        assert not any("OUTPUT WHILE BROWSING" in line for line in editor.call("history_lines", history))
        editor.send_keys(":startinsert<CR>")
        until(lambda: buffer(editor) == live and editor.eval("vim.fn.mode()") == "t")
        assert not editor.eval(f"vim.api.nvim_buf_is_valid({history})")
        assert history not in editor.eval("terminal_probe.closed_buffers")

        os.write(editor.master, b"\x1b[<64;6;5M")
        wheel_history = until(lambda: buffer(editor), lambda current: current != live)
        visible_output(editor, "OUTPUT WHILE BROWSING")
        tail = editor.eval("vim.fn.line('w0')")
        editor.send_keys("G")
        until(lambda: editor.eval("vim.fn.line('w0')") > tail)
        enter(editor)
        assert buffer(editor) == live
        assert not editor.eval(f"vim.api.nvim_buf_is_valid({wheel_history})")
        editor.send_keys("printf 'TYPED AFTER HISTORY\\n'<CR>")
        lines_with(editor, "TYPED AFTER HISTORY")

        os.write(editor.master, b"\x1b[91;7u")  # CSI-u encoding of Ctrl-Alt-[
        history = until(lambda: buffer(editor), lambda current: current != live)
        visible_output(editor, "TYPED AFTER HISTORY")
        assert editor.eval("""(function()
            local terminals = require("sess.terminal.operations")
            assert(terminals.act("open", assert(terminals.list())[1]))
            return true
        end)()""")
        assert buffer(editor) == live
        assert not editor.eval(f"vim.api.nvim_buf_is_valid({history})")

        # Print across a physical wrap, stop at a chosen cell, and leave the
        # rows below it blank. A tab immediately after the wide glyph lets us
        # exercise both a cell within the glyph and one within the tab gap.
        pane_width = int(tmux("display-message", "-p", "#{pane_width}").strip())

        def anchor_command(cell, pending="read release", prepare=""):
            enter(editor)
            editor.call(
                "send",
                prepare + rf"printf '\033[2J\033[6;1H%s界\tTABMARK\033[7;{cell + 1}H' "
                + "x" * pane_width + "; " + pending,
            )
            until(lambda: tmux("display-message", "-p", "#{cursor_x},#{cursor_y}").strip(),
                  lambda coords: coords == f"{cell},6")
            assert "界\tTABMARK" in tmux("capture-pane", "-p").splitlines()[6]

        def check_anchor(byte_column):
            until(
                lambda: editor.eval('{vim.fn.getline("."), vim.fn.col("."), vim.fn.winline()}'),
                lambda cursor: cursor == ["界      TABMARK", byte_column, 7],
            )

        anchor_command(1)
        keyboard_history(editor, live)
        check_anchor(1)  # second display cell of 界, first byte of the character
        keyboard_top = editor.eval("vim.fn.line('w0')")
        enter(editor)
        os.write(editor.master, b"\x1b[<64;6;5M")
        until(lambda: buffer(editor), lambda current: current != live)
        until(lambda: editor.eval("vim.fn.line('w0')"), lambda top: top == keyboard_top - 3)
        enter(editor)
        editor.send_keys("<CR>")

        anchor_command(5)
        keyboard_history(editor, live)
        check_anchor(7)  # sixth cell: three glyph bytes followed by four spaces
        enter(editor)
        editor.send_keys("<CR>")

        for text, cell, captured_row, rendered_row, byte_column in (
            ("1️⃣X", 1, "1️⃣X", "1️⃣X", 1),
            ("x" * (pane_width - 2) + r"\tZ", pane_width - 1,
             "x" * (pane_width - 2) + "\tZ", "x" * (pane_width - 2) + " Z", pane_width),
        ):
            enter(editor)
            editor.call("send", rf"printf '\033[2J\033[7;1H{text}\033[7;{cell + 1}H'; read release")
            until(lambda: tmux("display-message", "-p", "#{cursor_x},#{cursor_y}").strip(),
                  lambda coords: coords == f"{cell},6")
            assert tmux("capture-pane", "-p").splitlines()[6] == captured_row
            keyboard_history(editor, live)
            until(lambda: editor.eval('{vim.fn.getline("."), vim.fn.col("."), vim.fn.winline()}'),
                  lambda cursor: cursor == [rendered_row, byte_column, 7])
            enter(editor)
            editor.send_keys("<CR>")

        anchor_command(
            pane_width - 2,
            pending=r'''read release; kill "$writer"; wait "$writer" 2>/dev/null; '''
            r"printf '\033[13;1HNEWER OUTPUT'",
            prepare=r"(i=0; while :; do i=$((i+1)); "
            r'''printf '\0337\033[12;1HACTIVE %05d\0338' "$i"; sleep 0.05; done) & writer=$!; ''',
        )
        lines_with(editor, "ACTIVE ")
        assert editor.eval("""(function()
            local tmux = require("sess.terminal.tmux")
            terminal_probe.capture = tmux.capture_scrollback_async
            tmux.capture_scrollback_async = function(record, callback)
                terminal_probe.capture(record, function(content, err, anchor)
                    terminal_probe.deliver = function() callback(content, err, anchor) end
                end)
            end
            terminal_probe.system = vim.system
            terminal_probe.snapshot_requests = {}
            vim.system = function(args, ...)
                local request = table.concat(args, " ")
                if request:find("capture-pane", 1, true) or request:find("cursor_x", 1, true)
                    or request:find("cursor_y", 1, true) then
                    table.insert(terminal_probe.snapshot_requests, request)
                end
                return terminal_probe.system(args, ...)
            end
            return true
        end)()""")
        editor.send_keys("<C-\\><C-N>")
        until(lambda: editor.eval("terminal_probe.deliver ~= nil"))
        requests = editor.eval("""(function()
            vim.system = terminal_probe.system
            return terminal_probe.snapshot_requests
        end)()""")
        assert len(requests) == 1, requests
        assert all(part in requests[0] for part in (
            "if-shell -F", "#{cursor_x}", "#{cursor_y}", "capture-pane -p -S",
            "capture-pane -p -e -J", "SESS_TARGET_CHANGED_",
        )), requests
        assert buffer(editor) == live
        tmux("send-keys", "Enter")
        lines_with(editor, "NEWER OUTPUT")
        editor.eval("(function() terminal_probe.deliver(); return true end)()")
        snapshot = until(lambda: buffer(editor), lambda current: current != live)
        check_anchor(len("界      TABMARK".encode()))  # clamp past end to the K
        snapshot_lines = editor.call("history_lines", snapshot)
        assert any("ACTIVE " in line for line in snapshot_lines)
        assert not any("NEWER OUTPUT" in line for line in snapshot_lines)

        # Resuming terminal input while an actual snapshot is pending must
        # cancel it, even if the user goes back to Normal mode before delivery.
        enter(editor)
        editor.eval("(function() terminal_probe.deliver = nil; return true end)()")
        editor.send_keys("<C-\\><C-N>")
        until(lambda: editor.eval("terminal_probe.deliver ~= nil"))
        enter(editor)
        assert editor.eval(r"""(function()
            vim.cmd.stopinsert()
            vim.schedule(terminal_probe.deliver)
            require("sess.terminal.tmux").capture_scrollback_async = terminal_probe.capture
            return true
        end)()""")
        until(lambda: editor.eval("vim.fn.mode()") == "n")
        assert buffer(editor) == live

        neighbor, row, col = editor.eval(r"""(function()
            local api = vim.api
            local buf = api.nvim_create_buf(false, true)
            api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(string.rep("neighbor\n", 120), "\n"))
            local win = api.nvim_open_win(buf, false, { split = "right", win = 0 })
            api.nvim_win_set_cursor(win, { 120, 0 })
            local pos = vim.fn.win_screenpos(win)
            return { win, pos[1] + 4, pos[2] + 5 }
        end)()""")
        enter(editor)
        topline = f"vim.fn.getwininfo({neighbor})[1].topline"
        before = editor.eval(topline)
        os.write(editor.master, f"\x1b[<64;{col};{row}M".encode())
        until(lambda: editor.eval(topline) < before)
        assert buffer(editor) == live and editor.eval("vim.fn.mode()") == "t"
        editor.eval(f"(function() vim.api.nvim_win_close({neighbor}, true); return true end)()")

        editor.call(
            "send",
            r"saved=$(stty -g); stty raw -echo; printf '\033[?1000h\033[?1006hAPP READY\r\n'; "
            r"dd bs=1 count=10 2>/dev/null | od -An -tx1; "
            r"""printf '\033[?1000l\033[?1006l'; stty "$saved" """,
        )
        lines_with(editor, "APP READY")
        os.write(editor.master, b"\x1b[<64;6;5M")
        lines_with(editor, "1b 5b 3c 36 34 3b 36 3b 35 4d")
        assert buffer(editor) == live and editor.eval("vim.fn.mode()") == "t"

        assert editor.eval("""(function()
            local tmux = require("sess.terminal.tmux")
            local log = require("sess.log")
            terminal_probe.capture = tmux.capture_scrollback_async
            terminal_probe.warn = log.warn
            tmux.capture_scrollback_async = function(_, callback)
                callback(nil, "injected capture failure")
            end
            log.warn = function(message) terminal_probe.warning = message end
            return true
        end)()""")
        editor.send_keys("<C-\\><C-N>")
        until(lambda: editor.eval("vim.fn.mode()") == "n")
        assert buffer(editor) == live
        assert "injected capture failure" in editor.eval("terminal_probe.warning")
        assert editor.eval("""(function()
            require("sess.terminal.tmux").capture_scrollback_async = terminal_probe.capture
            require("sess.log").warn = terminal_probe.warn
            return true
        end)()""")
        enter(editor)
        history = keyboard_history(editor, live)
        visible_output(editor, "APP READY")
        session(editor, "save()")
        assert editor.eval(f"vim.api.nvim_buf_is_valid({history})") and buffer(editor) == history

        # Ordinary interactive shells are removed on exit. Exercise unload
        # retention while this shell is running; completed explicit commands
        # have separate coverage in persistent_terminal_completion.lua.
        marker = "SESS_UNLOAD_OUTPUT_7291"
        editor.call("send", "printf '%s%s\\n' 'SESS_UNLOAD_' 'OUTPUT_7291'")
        until(lambda: marker in tmux("capture-pane", "-p", "-S", "-").splitlines())
        assert editor.eval(f"vim.fn.jobwait({{ vim.b[{live}].terminal_job_id }}, 0)[1]") == -1
        assert buffer(editor) == history
        session(editor, "unload(nil, { confirm = function(request) "
                "assert(request.kind == 'persistent_terminals' and request.operation == 'unload'); "
                "return 'stop' end })")
        for removed in (history, live):
            assert not editor.eval(f"vim.api.nvim_buf_is_valid({removed})")
        assert marker in tmux("capture-pane", "-p", "-S", "-").splitlines()
        print("scrollback: retained history, native motions, live input, mouse passthrough, save and unload passed")
    finally:
        run([*client, "kill-server"], fixture.env, check=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    probes = {
        "history": history, "deletion": deletion, "stop": stop,
        "stop-foreground": lambda fixture: stop_workload(fixture, False),
        "stop-pipeline": lambda fixture: stop_workload(fixture, True),
        "plugin": plugin, "scrollback": scrollback, "mouse-gesture": mouse_gesture,
    }
    parser.add_argument("probe", choices=probes)
    args = parser.parse_args()
    if not NVIM:
        parser.error("set NVIM_BIN to the supported stable Neovim executable")
    print(run([NVIM, "--version"]).stdout.splitlines()[0], run(["tmux", "-V"]).stdout.strip())
    with tempfile.TemporaryDirectory(prefix="sess-term-") as directory:
        fixture = Fixture(Path(directory))
        try:
            probes[args.probe](fixture)
        finally:
            fixture.close()


if __name__ == "__main__":
    main()
