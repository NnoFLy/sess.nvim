#!/usr/bin/env python3
"""Run isolated Sess benchmarks and write a JSON report to stdout."""

import argparse
import collections
import json
import math
import os
import platform
import shutil
import statistics
import subprocess
import tempfile
from pathlib import Path

HARNESS = Path(__file__).resolve().parent
PICKER_DEPS = ("telescope", "plenary")


def first_line(command, **kwargs):
    try:
        output = subprocess.check_output(
            command, stderr=subprocess.DEVNULL, text=True, **kwargs
        )
        return output.splitlines()[0] if output else None
    except (OSError, subprocess.SubprocessError):
        return None


def checkout(path, revision):
    git_top = first_line(["git", "rev-parse", "--show-toplevel"], cwd=path)
    if git_top and Path(git_top).resolve() == path:
        head = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=path, text=True
        ).strip()
        status = subprocess.check_output(
            [
                "git",
                "status",
                "--porcelain",
                "--untracked-files=all",
                "--",
                "lua",
                "plugin",
            ],
            cwd=path,
            text=True,
        )
        if revision is not None and revision != head:
            raise ValueError("--revision must match HEAD for a Git checkout")
        return {
            "root": str(path),
            "revision": head,
            "runtime_dirty": bool(status),
            "source": "git",
        }
    if not revision:
        raise ValueError("--revision is required for a repository archive")
    return {
        "root": str(path),
        "revision": revision,
        "runtime_dirty": None,
        "source": "archive",
    }


def summarize(rows):
    metrics = {}
    for key in sorted({key for row in rows for key in row}):
        values = sorted(row[key] for row in rows if key in row)
        metrics[key] = {
            "samples": len(values),
            "median": round(statistics.median(values), 6),
            "p95": round(values[math.ceil(0.95 * len(values)) - 1], 6),
        }
    return metrics


class Benchmark:
    def __init__(self, args, root, nvim):
        self.args, self.root, self.nvim = args, root, nvim
        self.serial = 0
        self.rows = collections.defaultdict(list)
        self.unavailable = {}
        self.cache_files_after_prime = {}
        self.cwd = root / "cwd"
        self.cwd.mkdir()
        self.deps = [
            str(getattr(args, name)) for name in PICKER_DEPS if getattr(args, name)
        ]

    def run(self, case, *, cache=None, store=None, clone=None, **options):
        self.serial += 1
        process = self.root / str(self.serial)
        process.mkdir()
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(
                ("XDG_", "NVIM", "VIM", "GIT_", "LUA_", "LUAJIT_", "TMUX")
            )
        }
        for name, path in {
            "HOME": process / "home",
            "XDG_CONFIG_HOME": process / "config",
            "XDG_DATA_HOME": process / "data",
            "XDG_STATE_HOME": process / "state",
            "XDG_CACHE_HOME": cache or process / "cache",
            "XDG_RUNTIME_DIR": process / "runtime",
            "TMPDIR": process / "tmp",
            "TMUX_TMPDIR": process / "t",
        }.items():
            path.mkdir(mode=0o700, exist_ok=True)
            env[name] = str(path)
        # Do not let external/global Git settings or a live tmux socket enter the fixture.
        env.update(
            GIT_CONFIG_NOSYSTEM="1", GIT_CEILING_DIRECTORIES=str(self.root), LC_ALL="C"
        )
        result = process / "result.json"
        default_store = process / "store"
        if clone:
            shutil.copytree(clone, default_store)
        env["SESS_BENCH_INPUT"] = json.dumps(
            {
                "case": case,
                "repo": str(self.args.repo),
                "deps": self.deps,
                "store": str(store or default_store),
                "result": str(result),
                "projects": str(self.root / "projects"),
                "samples": self.args.samples,
                "loader": cache is not None,
                **options,
            }
        )
        env["SESS_BENCH_SCRIPT"] = str(HARNESS / "scenarios.lua")
        completed = subprocess.run(
            [
                self.nvim,
                "--headless",
                "-u",
                "NONE",
                "-i",
                "NONE",
                "--noplugin",
                "-n",
                "-c",
                "lua dofile(vim.env.SESS_BENCH_SCRIPT)",
            ],
            cwd=self.cwd,
            env=env,
            capture_output=True,
            check=False,
            text=True,
            timeout=self.args.timeout,
        )
        if completed.returncode or not result.is_file():
            raise RuntimeError(
                f"{case} {options} failed:\n{completed.stdout}{completed.stderr}"
            )
        return json.loads(result.read_text())

    def collect(self, prefix, result):
        if "unavailable" in result:
            if any(name.startswith(prefix + "/") for name in self.rows):
                raise RuntimeError(f"{prefix} changed availability during sampling")
            self.unavailable[prefix] = result["unavailable"]
            return False
        for stage, rows in result["stages"].items():
            self.rows[f"{prefix}/{stage}"].extend(rows)
        return True

    def startup(self):
        cases = ["startup", "completion", "command", "picker"]
        modes = (
            ("off", "warm-cache") if self.args.loader == "both" else (self.args.loader,)
        )
        picker_store = self.root / "picker-store"
        if len(self.deps) == 2:
            self.run("seed_catalog", store=picker_store, size=1)
        for mode in modes:
            for case in cases:
                prefix = f"fresh/{mode}/{case}"
                if case == "picker" and len(self.deps) != 2:
                    self.unavailable[prefix] = "provide both --telescope and --plenary"
                    continue
                options = {"clone": picker_store} if case == "picker" else {}
                cache = self.root / f"bytecode-{case}" if mode == "warm-cache" else None
                if (
                    cache is not None
                ):  # Prime this exact scenario, explicitly exclude the primer.
                    result = self.run(case, cache=cache, **options)
                    if "unavailable" in result:
                        self.collect(prefix, result)
                        continue
                    cache_files = sum(
                        1 for path in cache.rglob("*.luac") if path.is_file()
                    )
                    if not cache_files:
                        raise RuntimeError(
                            f"{prefix} did not populate the Neovim bytecode cache"
                        )
                    self.cache_files_after_prime[case] = cache_files
                for _ in range(self.args.samples):
                    if not self.collect(prefix, self.run(case, cache=cache, **options)):
                        break

    def catalog(self):
        for size in (0, 100, 1000):
            store = self.root / f"catalog-{size}"
            self.run("seed_catalog", store=store, size=size)
            self.collect(
                f"warm/catalog/{size}", self.run("catalog", store=store, size=size)
            )

    def switch(self):
        for layout in ("small", "large"):
            store = self.root / f"switch-{layout}"
            self.run("seed_switch", store=store, layout=layout)
            options = {"clone": store, "layout": layout}
            self.collect(
                f"warm/switch/{layout}/active", self.run("switch_active", **options)
            )
            for _ in range(self.args.samples):
                result = self.run("switch_inactive", **options)
                self.collect(f"fresh/switch/{layout}/inactive", result)

    def switch_work(self):
        for layout in ("small", "large"):
            store = self.root / f"switch-work-{layout}"
            self.run("seed_switch", store=store, layout=layout)
            for terminal in (False, True):
                mode = "live-terminal" if terminal else "without-terminal"
                self.collect(
                    f"warm/switch-work/{layout}/{mode}",
                    self.run(
                        "switch_active",
                        clone=store,
                        layout=layout,
                        live_terminal=terminal,
                    ),
                )

    def tools(self):
        self.collect("headless/tools/git", self.run("git_discovery"))
        self.collect("headless/tools/tmux", self.run("tmux_preview"))

    def allocations(self):
        for size in (100, 1000):
            store = self.root / f"allocation-{size}"
            self.run("seed_catalog", store=store, size=size)
            self.collect(
                f"warm/allocations/catalog/{size}",
                self.run("allocations", store=store, size=size),
            )
        self.collect("warm/allocations/active", self.run("allocations"))

    def idle(self):
        for sidebar in (False, True):
            mode = "open-sidebar" if sidebar else "closed-sidebar"
            self.collect(
                f"headless/idle/{mode}",
                self.run("idle", sidebar=sidebar, idle_ms=self.args.idle_ms),
            )
        self.unavailable["headless/idle/notifications"] = (
            "notifications require an attached UI"
        )

    def ui_agents(self):
        for mode, sidebar, notifications, agent in (
            ("sidebar-only", True, False, "steady"),
            ("notifications-only", False, True, "steady"),
            ("both", True, True, "steady"),
            ("no-agent", True, True, "none"),
            ("changing-status", True, True, "changing"),
        ):
            for _ in range(self.args.samples):
                self.collect(
                    f"attached/ui-agents/{mode}",
                    self.run(
                        "ui_agents",
                        sidebar=sidebar,
                        notifications=notifications,
                        agent=agent,
                        idle_ms=self.args.idle_ms,
                    ),
                )

    def runtime(self):
        self.runtime_fixture("five")

    def runtime_busy(self):
        self.runtime_fixture("busy")

    def runtime_save(self):
        self.collect("headless/runtime/save", self.run("runtime_save"))

    def runtime_soak(self):
        self.collect("headless/runtime/soak", self.run("runtime_soak"))

    def runtime_picker(self):
        self.collect("headless/runtime/picker", self.run("runtime_picker"))

    def runtime_fixture(self, fixture):
        store = self.root / f"runtime-{fixture}"
        self.run("runtime_seed", store=store, fixture=fixture)
        modes = ("none", "default", "all") if fixture == "five" else ("all",)
        prefix = f"attached/runtime/{fixture}"
        for mode in modes:
            self.collect(
                f"{prefix}/warm/{mode}/editing",
                self.run(
                    "runtime_ui",
                    clone=store,
                    fixture=fixture,
                    mode=mode,
                    workload="editing",
                    auto_save=True,
                ),
            )
        for auto_save in (True, False):
            mode = "autosave-on" if auto_save else "autosave-off"
            options = {
                "clone": store,
                "fixture": fixture,
                "mode": "all",
                "auto_save": auto_save,
            }
            self.collect(
                f"{prefix}/warm/all/{mode}",
                self.run("runtime_ui", workload="switch", **options),
            )
            for _ in range(self.args.samples):
                self.collect(
                    f"{prefix}/fresh/all/{mode}",
                    self.run("runtime_ui", workload="inactive", **options),
                )

    def work_cases(self):
        self.collect("headless/work/active", self.run("overlapping_snapshots"))
        self.collect("headless/work/sidebar", self.run("sidebar_unchanged"))
        store = self.root / "external-catalog"
        self.run("seed_catalog", store=store, size=1000)
        self.collect(
            "warm/work/external-catalog-edit/1000",
            self.run("external_catalog_edit", store=store, size=1000),
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo",
        type=Path,
        default=HARNESS.parent,
        help="checkout or archive to measure",
    )
    parser.add_argument("--revision", help="revision label required for a Git archive")
    parser.add_argument("--nvim", default=os.environ.get("NVIM_BIN", "nvim"))
    for dep in PICKER_DEPS:
        parser.add_argument(
            f"--{dep}", type=Path, help=f"local {dep}.nvim checkout (optional)"
        )
    parser.add_argument(
        "--suite",
        action="append",
        choices=(
            "startup",
            "catalog",
            "switch",
            "switch-work",
            "idle",
            "ui-agents",
            "runtime",
            "runtime-busy",
            "runtime-save",
            "runtime-soak",
            "runtime-picker",
            "work-cases",
            "tools",
            "allocations",
        ),
        help="repeat to select suites; default: startup and catalog",
    )
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument(
        "--loader",
        choices=("off", "warm-cache", "both"),
        default="both",
        help="bytecode cache mode for startup suite; other suites use off",
    )
    parser.add_argument(
        "--idle-ms", type=int, default=2200, help="duration per idle observation"
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=120,
        help="process timeout in seconds (not a sample)",
    )
    args = parser.parse_args()
    if min(args.samples, args.timeout, args.idle_ms) < 1:
        parser.error("--samples, --timeout, and --idle-ms must be positive")
    if "ui-agents" in (args.suite or []) and args.idle_ms < 1000:
        parser.error("--suite ui-agents requires --idle-ms of at least 1000")
    args.repo = args.repo.resolve()
    if not (args.repo / "plugin/sess.lua").is_file():
        parser.error("--repo must contain plugin/sess.lua")
    for dep in PICKER_DEPS:
        path = getattr(args, dep)
        if path:
            path = path.resolve()
            if not (path / "lua" / dep).is_dir():
                parser.error(f"--{dep} must point to a local {dep}.nvim checkout")
            setattr(args, dep, path)
    nvim = shutil.which(args.nvim)
    if nvim is None:
        parser.error(f"Neovim not found: {args.nvim}")
    nvim = str(Path(nvim).resolve())
    try:
        revision = checkout(args.repo, args.revision)
        with tempfile.TemporaryDirectory(prefix="sess-bench-") as temp:
            root = Path(temp).resolve()
            benchmark = Benchmark(args, root, nvim)
            suites = list(dict.fromkeys(args.suite or ["startup", "catalog"]))
            for suite in suites:
                getattr(benchmark, suite.replace("-", "_"))()
            filesystem = first_line(["stat", "-f", "-c", "%T", str(root)])
            if filesystem is None:
                filesystem = first_line(["stat", "-f", "%T", str(root)])
            report = {
                "schema": 1,
                "checkout": revision,
                "environment": {
                    "os": platform.platform(),
                    "machine": platform.machine(),
                    "nvim_bin": nvim,
                    "nvim": first_line([nvim, "--version"]),
                    "git": first_line(["git", "--version"]),
                    "tmux": first_line(["tmux", "-V"]),
                    "scratch_filesystem": filesystem,
                    "picker_runtime_paths": benchmark.deps,
                    "headless": True,
                    "tmux_socket_root": "isolated per process",
                },
                "parameters": {
                    "suites": suites,
                    "samples": args.samples,
                    "startup_loader": args.loader,
                    "idle_ms": args.idle_ms,
                },
                "cache_files_after_prime": benchmark.cache_files_after_prime,
                "scenarios": {
                    name: summarize(rows) for name, rows in benchmark.rows.items()
                },
                "unavailable": benchmark.unavailable,
            }
            attached_uis = []
            if "ui-agents" in suites:
                attached_uis.append("embedded RPC, 80x24 ext_linegrid (ui-agents)")
            if set(suites) & {"runtime", "runtime-busy"}:
                attached_uis.append(
                    "embedded RPC, 120x40 ext_linegrid (runtime suites)"
                )
            if attached_uis:
                report["environment"]["attached_ui"] = "; ".join(attached_uis)
        print(json.dumps(report, indent=2, sort_keys=True))
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
