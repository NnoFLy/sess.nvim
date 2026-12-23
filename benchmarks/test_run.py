import json
import subprocess
import sys
import unittest
from pathlib import Path

from run import summarize


class BenchmarkReportTests(unittest.TestCase):
    def test_summary_uses_nearest_rank_p95_and_observed_sample_counts(self):
        rows = [{"elapsed_ms": value} for value in range(1, 31)]
        rows[-1]["optional_calls"] = 1
        self.assertEqual(
            summarize(rows),
            {
                "elapsed_ms": {"samples": 30, "median": 15.5, "p95": 29},
                "optional_calls": {"samples": 1, "median": 1, "p95": 1},
            },
        )

    def test_fresh_core_stages_are_sampled_without_optional_picker(self):
        report = json.loads(
            subprocess.check_output(
                [
                    sys.executable,
                    str(Path(__file__).with_name("run.py")),
                    "--samples",
                    "1",
                    "--suite",
                    "startup",
                    "--loader",
                    "off",
                ],
                text=True,
                timeout=30,
            )
        )
        stages = report["scenarios"]
        self.assertEqual(
            set(stages),
            {
                "fresh/off/startup/registration",
                "fresh/off/startup/setup",
                "fresh/off/startup/registration_plus_setup",
                "fresh/off/completion/first",
                "fresh/off/completion/through_first",
                "fresh/off/command/first_sidebar",
                "fresh/off/command/through_first_sidebar",
            },
        )
        for metrics in stages.values():
            self.assertEqual(metrics["elapsed_ms"]["samples"], 1)
            self.assertEqual(metrics["sess_modules"]["samples"], 1)
        self.assertIn("fresh/off/picker", report["unavailable"])

    def test_runtime_replay_and_save_profile(self):
        report = json.loads(
            subprocess.check_output(
                [
                    sys.executable,
                    str(Path(__file__).with_name("run.py")),
                    "--samples",
                    "1",
                    "--suite",
                    "runtime",
                    "--suite",
                    "runtime-save",
                ],
                text=True,
                timeout=45,
            )
        )
        self.assertIn("120x40", report["environment"]["attached_ui"])
        scenarios = report["scenarios"]
        runtime = "attached/runtime/five"
        for mode in ("none", "default", "all"):
            for action in ("type", "scroll", "buffer", "tab"):
                metrics = scenarios[f"{runtime}/warm/{mode}/editing/{action}"]
                self.assertEqual(metrics["first_usable_ms"]["samples"], 1)
                self.assertEqual(metrics["next_key_ms"]["samples"], 1)
        for mode in ("autosave-on", "autosave-off"):
            current = scenarios[f"{runtime}/warm/all/{mode}/current-selection"]
            switch = scenarios[f"{runtime}/warm/all/{mode}/alternate-next"]
            self.assertEqual(current["snapshot_save_calls"]["median"], 0)
            self.assertEqual(switch["snapshot_save_calls"]["median"], 1)
        save = "headless/runtime/save"
        for case, writes in (
            ("unchanged", 1),
            ("exit_auto_save_on", 1),
            ("exit_auto_save_off", 0),
        ):
            self.assertEqual(
                scenarios[f"{save}/{case}"]["replace_calls"]["median"], writes
            )

    def test_ui_agents_and_work_cases_measure_disposable_fixtures(self):
        report = json.loads(
            subprocess.check_output(
                [
                    sys.executable,
                    str(Path(__file__).with_name("run.py")),
                    "--samples",
                    "1",
                    "--suite",
                    "ui-agents",
                    "--suite",
                    "work-cases",
                    "--idle-ms",
                    "1000",
                ],
                text=True,
                timeout=45,
            )
        )
        self.assertIn("embedded RPC", report["environment"]["attached_ui"])
        self.assertEqual(
            report["environment"]["tmux_socket_root"], "isolated per process"
        )
        scenarios = report["scenarios"]
        for mode in (
            "sidebar-only",
            "notifications-only",
            "both",
            "no-agent",
            "changing-status",
        ):
            metrics = scenarios[f"attached/ui-agents/{mode}/observation"]
            for name in (
                "agent_snapshot_queries",
                "snapshot_async_requests",
                "rows_build_active_calls",
                "buf_set_lines_calls",
                "max_tick_lateness_ms",
            ):
                self.assertEqual(metrics[name]["samples"], 1)
            change = int(mode == "changing-status")
            self.assertEqual(metrics["status_updates"]["median"], change)
            self.assertEqual(metrics["sess_notifications"]["median"], change)
        for mode in ("sequential", "overlap"):
            prefix = f"headless/work/active/{mode}"
            self.assertEqual(scenarios[f"{prefix}/timing"]["elapsed_ms"]["samples"], 1)
            work = scenarios[f"{prefix}/work"]
            self.assertEqual(work["snapshot_async_requests"]["median"], 2)
            self.assertEqual(work["agent_snapshot_queries"]["samples"], 1)
        sidebar = "headless/work/sidebar"
        self.assertEqual(scenarios[f"{sidebar}/refresh"]["elapsed_ms"]["samples"], 1)
        work = scenarios[f"{sidebar}/work"]
        self.assertEqual(work["rows_build_active_calls"]["median"], 0)
        self.assertEqual(work["buf_set_lines_calls"]["median"], 0)
        catalog = "warm/work/external-catalog-edit/1000"
        self.assertEqual(scenarios[f"{catalog}/list"]["elapsed_ms"]["samples"], 1)
        self.assertEqual(
            scenarios[f"{catalog}/list_work"]["uv_read_calls"]["samples"], 1
        )
        self.assertEqual(
            scenarios[f"{catalog}/list_work"]["storage_list_calls"]["median"], 1
        )
