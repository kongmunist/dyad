#!/usr/bin/env python3
"""Unit tests for `dyad-agent-stop-hook` transcript extraction & event emission.

Uses synthetic temporary `.jsonl` fixtures only — never reads real sessions or writes live runtime dirs.
"""

import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT_PATH = Path(__file__).resolve().parent / "dyad-agent-stop-hook"


def load_hook_module():
    loader = importlib.machinery.SourceFileLoader("dyad_agent_stop_hook", str(SCRIPT_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


hook = load_hook_module()


class AgentStopHookTests(unittest.TestCase):
    def test_claude_transcript_skips_tools_and_thinking_extracts_last_two_prompts(self):
        with tempfile.TemporaryDirectory() as td:
            projects_dir = Path(td) / "projects"
            proj = projects_dir / "-Users-user-repo"
            proj.mkdir(parents=True)
            tpath = proj / "sess-claude-1.jsonl"
            records = [
                {
                    "type": "user",
                    "message": {"role": "user", "content": "<system-reminder>ignore me</system-reminder>Fix the BLE sleep power draw."},
                },
                {
                    "type": "assistant",
                    "message": {
                        "role": "assistant",
                        "content": [
                            {"type": "thinking", "thinking": "secret internal reasoning"},
                            {"type": "tool_use", "id": "t1", "name": "read_file", "input": {}},
                            {"type": "text", "text": "Checking the nRF52 sleep config now."},
                        ],
                    },
                },
                {
                    "type": "user",
                    "message": {
                        "role": "user",
                        "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "file bytes"}],
                    },
                },
                {
                    "type": "user",
                    "isMeta": True,
                    "message": {"role": "user", "content": "meta hook injection should be skipped"},
                },
                {
                    "type": "user",
                    "message": {
                        "role": "user",
                        "content": [{"type": "text", "text": "Also confirm whether UART0 is suspended before deep sleep."}],
                    },
                },
                {
                    "type": "assistant",
                    "message": {
                        "role": "assistant",
                        "content": [
                            {"type": "thinking", "thinking": "more private reasoning"},
                            {"type": "text", "text": "UART0 was still clocked. I disabled it before sd_app_evt_wait; should I flash board rev C next?"},
                        ],
                    },
                },
            ]
            tpath.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")

            ctx = hook.extract_transcript_context(
                agent="claude",
                payload={},
                session_id="sess-claude-1",
                cwd="/Users/user/repo",
                claude_projects_dir=projects_dir,
            )
            self.assertEqual(ctx["transcriptPath"], str(tpath))
            self.assertIn("Fix the BLE sleep power draw.", ctx["priorContext"])
            self.assertIn("UART0 is suspended", ctx["priorContext"])
            self.assertNotIn("ignore me", ctx["priorContext"])
            self.assertNotIn("meta hook injection", ctx["priorContext"])
            self.assertEqual(
                ctx["lastAnswer"],
                "UART0 was still clocked. I disabled it before sd_app_evt_wait; should I flash board rev C next?",
            )
            self.assertNotIn("reasoning", ctx["lastAnswer"])

    def test_claude_last_prompt_fallback_when_tail_is_only_tool_results(self):
        with tempfile.TemporaryDirectory() as td:
            tpath = Path(td) / "long-claude.jsonl"
            lines = [
                json.dumps({"type": "user", "message": {"role": "user", "content": "Early user prompt outside tail"}}),
            ]
            # Push the early user prompt past the 4KB test tail window with tool_result noise
            for i in range(60):
                lines.append(
                    json.dumps(
                        {
                            "type": "user",
                            "message": {
                                "role": "user",
                                "content": [{"type": "tool_result", "tool_use_id": f"t{i}", "content": "x" * 120}],
                            },
                        }
                    )
                )
            lines.append(
                json.dumps(
                    {
                        "type": "assistant",
                        "message": {"role": "assistant", "content": [{"type": "text", "text": "All 60 checks finished green."}]},
                    }
                )
            )
            lines.append(json.dumps({"type": "last-prompt", "lastPrompt": "Run the full firmware regression suite"}))
            tpath.write_text("\n".join(lines) + "\n", encoding="utf-8")

            prior, answer = hook.parse_claude_transcript(tpath, max_bytes=4096)
            self.assertEqual(prior, "Run the full firmware regression suite")
            self.assertEqual(answer, "All 60 checks finished green.")

    def test_codex_rollout_transcript_extraction_and_dedup(self):
        with tempfile.TemporaryDirectory() as td:
            sessions_dir = Path(td) / "sessions"
            day_dir = sessions_dir / "2026" / "12" / "08"
            day_dir.mkdir(parents=True)
            rollout = day_dir / "rollout-2026-12-08T01-00-00-codex-abc123.jsonl"
            records = [
                {"type": "session_meta", "payload": {"id": "codex-abc123", "cwd": "/Users/user/Projects/dyad"}},
                {
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "role": "user",
                        "content": [{"type": "input_text", "text": "# AGENTS.md instructions for /Users/user\nSystem boilerplate"}],
                    },
                },
                {
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "role": "user",
                        "content": [{"type": "input_text", "text": "<environment_context><cwd>/tmp</cwd></environment_context>"}],
                    },
                },
                {
                    "type": "event_msg",
                    "payload": {"type": "user_message", "message": "Audit FocusHUD memory usage."},
                },
                {
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "role": "user",
                        "content": [{"type": "input_text", "text": "Audit FocusHUD memory usage."}],
                    },
                },
                {
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "role": "assistant",
                        "content": [{"type": "output_text", "text": "Intermediate note."}],
                    },
                },
                {
                    "type": "event_msg",
                    "payload": {
                        "type": "task_complete",
                        "last_agent_message": "Memory stays flat at 24 MB over 10k ticks. Ready to tag release?",
                    },
                },
            ]
            rollout.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")

            ctx = hook.extract_transcript_context(
                agent="codex",
                payload={},
                session_id="codex-abc123",
                cwd="/Users/user/Projects/dyad",
                codex_sessions_dir=sessions_dir,
            )
            self.assertEqual(ctx["transcriptPath"], str(rollout))
            # Duplicate identical user message is collapsed to 1 clean copy
            self.assertEqual(ctx["priorContext"], "Audit FocusHUD memory usage.")
            self.assertEqual(ctx["lastAnswer"], "Memory stays flat at 24 MB over 10k ticks. Ready to tag release?")

    def test_antigravity_transcript_extraction_strips_user_request_tags_and_thinking(self):
        with tempfile.TemporaryDirectory() as td:
            brain_dir = Path(td) / "brain"
            logs = brain_dir / "conv-agy-99" / ".system_generated" / "logs"
            logs.mkdir(parents=True)
            tpath = logs / "transcript.jsonl"
            records = [
                {
                    "step_index": 0,
                    "source": "USER_EXPLICIT",
                    "type": "USER_INPUT",
                    "content": "<USER_REQUEST>\nBuild the calendar availability workflow.\n</USER_REQUEST>",
                },
                {
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "thinking": "internal thoughts only",
                    "tool_calls": [{"name": "run_command"}],
                },
                {
                    "step_index": 2,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "thinking": "final verification thoughts",
                    "content": "Built calendar-avail and quick-translate workflows. All 18 tests pass!",
                },
            ]
            tpath.write_text("\n".join(json.dumps(r) for r in records) + "\n", encoding="utf-8")

            ctx = hook.extract_transcript_context(
                agent="antigravity",
                payload={"conversationId": "conv-agy-99"},
                session_id="conv-agy-99",
                cwd="/Users/user/Downloads",
                agy_brain_dir=brain_dir,
            )
            self.assertEqual(ctx["transcriptPath"], str(tpath))
            self.assertEqual(ctx["priorContext"], "Build the calendar availability workflow.")
            self.assertEqual(ctx["lastAnswer"], "Built calendar-avail and quick-translate workflows. All 18 tests pass!")

    def test_truncation_limits_enforced(self):
        with tempfile.TemporaryDirectory() as td:
            tpath = Path(td) / "big.jsonl"
            long_prompt = "P" * 900
            long_answer = "A" * 3000
            tpath.write_text(
                json.dumps({"type": "user", "message": {"role": "user", "content": long_prompt}})
                + "\n"
                + json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": long_answer}]}})
                + "\n",
                encoding="utf-8",
            )
            prior, answer = hook.parse_claude_transcript(tpath)
            self.assertLessEqual(len(prior), hook.MAX_PRIOR_CONTEXT_CHARS)
            self.assertTrue(prior.endswith("…"))
            self.assertLessEqual(len(answer), hook.MAX_LAST_ANSWER_CHARS)
            self.assertTrue(answer.endswith("…"))

    def test_cli_end_to_end_emits_tmux_and_context_fields(self):
        with tempfile.TemporaryDirectory() as td:
            events_dir = Path(td) / "events"
            tpath = Path(td) / "session.jsonl"
            tpath.write_text(
                json.dumps({"type": "user", "message": {"role": "user", "content": "Ship v1.15.0"}})
                + "\n"
                + json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "Build signed and verified."}]}})
                + "\n",
                encoding="utf-8",
            )
            env = {k: v for k, v in os.environ.items() if k not in ("CAPTAIN_MANAGED", "DYAD_SKIP_HOOK")}
            env["DYAD_AGENT_EVENTS_DIR"] = str(events_dir)
            env["DYAD_DISABLE_GHOSTTY_PROBE"] = "1"
            env["ACTIVITY_TRACKER_IGNORE_NESTED_CHECK"] = "1"
            env["TMUX_PANE"] = "%7"
            env["TMUX"] = "/private/tmp/tmux-501/default,1234,0"
            payload = {
                "cwd": "/Users/user/Projects/dyad",
                "session_id": "cli-e2e-1",
                "transcript_path": str(tpath),
                "reason": "stop",
            }
            res = subprocess.run(
                [sys.executable, str(SCRIPT_PATH), "--agent", "claude"],
                input=json.dumps(payload),
                capture_output=True,
                text=True,
                env=env,
                timeout=5,
            )
            self.assertEqual(res.returncode, 0)
            written = list(events_dir.glob("*.json"))
            self.assertEqual(len(written), 1)
            ev = json.loads(written[0].read_text(encoding="utf-8"))
            self.assertEqual(ev["agent"], "claude")
            self.assertEqual(ev["sessionID"], "cli-e2e-1")
            self.assertEqual(ev["tmuxPane"], "%7")
            self.assertEqual(ev["tmuxSocket"], "/private/tmp/tmux-501/default,1234,0")
            self.assertEqual(ev["priorContext"], "Ship v1.15.0")
            self.assertEqual(ev["lastAnswer"], "Build signed and verified.")
            self.assertEqual(ev["transcriptPath"], str(tpath))

    def test_antigravity_cli_always_outputs_empty_json_object(self):
        with tempfile.TemporaryDirectory() as td:
            env = dict(os.environ)
            env["DYAD_AGENT_EVENTS_DIR"] = td
            env["DYAD_DISABLE_GHOSTTY_PROBE"] = "1"
            res = subprocess.run(
                [sys.executable, str(SCRIPT_PATH), "--agent", "antigravity"],
                input=json.dumps({"terminationReason": "USER_CANCELED"}),
                capture_output=True,
                text=True,
                env=env,
                timeout=5,
            )
            self.assertEqual(res.returncode, 0)
            self.assertEqual(res.stdout.strip(), "{}")
            self.assertEqual(list(Path(td).glob("*.json")), [])

    def test_deep_backward_scan_finds_prior_context_and_iso_timestamps_beyond_128kb(self):
        with tempfile.TemporaryDirectory() as td:
            brain_dir = Path(td) / "brain"
            logs = brain_dir / "conv-deep-1" / ".system_generated" / "logs"
            logs.mkdir(parents=True)
            tpath = logs / "transcript.jsonl"

            lines = [
                json.dumps(
                    {
                        "step_index": 0,
                        "source": "USER_EXPLICIT",
                        "type": "USER_INPUT",
                        "created_at": "2026-12-08T22:15:30.123456789Z",
                        "content": "<USER_REQUEST>Fix the Ghostty split pane reply routing.</USER_REQUEST>",
                    }
                )
            ]
            # Pad > 160 KB of tool output steps so USER_INPUT falls well outside the initial 128 KB tail!
            for i in range(1, 240):
                lines.append(
                    json.dumps(
                        {
                            "step_index": i,
                            "source": "SYSTEM",
                            "type": "GENERIC",
                            "created_at": "2026-12-08T22:16:00Z",
                            "content": "tool-output-chunk-" + ("x" * 700),
                        }
                    )
                )
            lines.append(
                json.dumps(
                    {
                        "step_index": 241,
                        "source": "MODEL",
                        "type": "PLANNER_RESPONSE",
                        "created_at": "2026-12-08T22:18:45.500Z",
                        "content": "Routed replies directly to the exact Ghostty terminal UUID.",
                    }
                )
            )
            tpath.write_text("\n".join(lines) + "\n", encoding="utf-8")
            self.assertGreater(tpath.stat().st_size, 150 * 1024)

            ctx = hook.extract_transcript_context(
                agent="antigravity",
                payload={"conversationId": "conv-deep-1"},
                session_id="conv-deep-1",
                cwd="/Users/user/Downloads",
                agy_brain_dir=brain_dir,
            )
            self.assertEqual(ctx["priorContext"], "Fix the Ghostty split pane reply routing.")
            self.assertEqual(ctx["lastAnswer"], "Routed replies directly to the exact Ghostty terminal UUID.")
            self.assertEqual(ctx["priorContextTsMS"], 1796768130123)
            self.assertEqual(ctx["lastAnswerTsMS"], 1796768325500)

    def test_probe_ghostty_surface_prefers_zero_mutation_and_restores_clean_title(self):
        with tempfile.TemporaryDirectory() as td:
            fake_tty = Path(td) / "ttys999"
            fake_tty.write_bytes(b"")
            cache_path = Path(td) / "tty_cache.json"

            # 1. Unique cwd match resolves WITHOUT touching TTY title at all!
            class UniqueListProc:
                returncode = 0
                stdout = "WIN-1\x1fTAB-2\x1fTERM-UNIQUE\x1f~/project\x1f/tmp/unique_repo\n"

            with patch.object(hook.os.path, "exists", return_value=True), \
                 patch.object(hook.subprocess, "run", return_value=UniqueListProc()), \
                 patch.dict(os.environ, {"DYAD_DISABLE_GHOSTTY_PROBE": "0"}):
                ids = hook.probe_ghostty_surface("ttys999", cwd="/tmp/unique_repo", cache_path=cache_path)

            self.assertEqual(
                ids,
                {"ghosttyWindowID": "WIN-1", "ghosttyTabID": "TAB-2", "ghosttyTerminalID": "TERM-UNIQUE"},
            )
            self.assertEqual(fake_tty.read_bytes(), b"")

            # 2. Ambiguous multi-pane cwd & uncached TTY probes cleanly via OSC 2 ONLY (no CSI 22;2t/23;2t!),
            #    restores previous non-probe title, and caches TTY for future zero-mutation lookups!
            fake_tty2 = Path(td) / "ttys998"
            fake_tty2.write_bytes(b"")
            calls = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                class R:
                    returncode = 0
                    stdout = ""
                r = R()
                if len(calls) == 1:
                    r.stdout = (
                        "WIN-111\x1fTAB-222\x1fTERM-333\x1fdagy\x1f/tmp/shared\n"
                        "WIN-111\x1fTAB-222\x1fTERM-444\x1f__dyad_probe_12_34__\x1f/tmp/shared\n"
                    )
                else:
                    r.stdout = "WIN-111|TAB-222|TERM-333\n"
                return r

            real_open = os.open

            def fake_open(p, f, *args):
                if p == "/dev/ttys998":
                    return real_open(str(fake_tty2), os.O_WRONLY | os.O_TRUNC)
                return real_open(p, f, *args)

            with patch.object(hook.os.path, "exists", return_value=True), \
                 patch.object(hook.os, "open", side_effect=fake_open), \
                 patch.object(hook.subprocess, "run", side_effect=fake_run), \
                 patch.dict(os.environ, {"DYAD_DISABLE_GHOSTTY_PROBE": "0"}):
                ids2 = hook.probe_ghostty_surface("ttys998", cwd="/tmp/shared", cache_path=cache_path)

            self.assertEqual(
                ids2,
                {"ghosttyWindowID": "WIN-111", "ghosttyTabID": "TAB-222", "ghosttyTerminalID": "TERM-333"},
            )
            written = fake_tty2.read_bytes()
            self.assertIn(b"\x1b]2;__dyad_probe_", written)
            self.assertNotIn(b"\x1b[22;2t", written)
            self.assertNotIn(b"\x1b[23;2t", written)
            self.assertTrue(written.endswith(b"\x1b]2;dagy\x07"))

            # 3. Subsequent call on cached ttys998 uses TTY cache with ZERO title write!
            fake_tty2.write_bytes(b"")
            calls.clear()
            with patch.object(hook.os.path, "exists", return_value=True), \
                 patch.object(hook.subprocess, "run", side_effect=fake_run), \
                 patch.dict(os.environ, {"DYAD_DISABLE_GHOSTTY_PROBE": "0"}):
                ids3 = hook.probe_ghostty_surface("ttys998", cwd="/tmp/shared", cache_path=cache_path)
            self.assertEqual(ids3["ghosttyTerminalID"], "TERM-333")
            self.assertEqual(fake_tty2.read_bytes(), b"")
            self.assertEqual(len(calls), 1)

    def test_working_phase_dedup_and_stop_reset(self):
        with tempfile.TemporaryDirectory() as td:
            events_dir = Path(td) / "events"
            busy_dir = Path(td) / "busy"
            script_path = Path(__file__).with_name("dyad-agent-stop-hook")
            env = {k: v for k, v in os.environ.items() if k not in ("CAPTAIN_MANAGED", "DYAD_SKIP_HOOK")}
            env["DYAD_AGENT_EVENTS_DIR"] = str(events_dir)
            env["ACTIVITY_TRACKER_BUSY_STATE_DIR"] = str(busy_dir)
            env["DYAD_DISABLE_GHOSTTY_PROBE"] = "1"

            payload = json.dumps({
                "conversationId": "conv-live-99",
                "cwd": "/Users/user/Downloads",
                "hookEventName": "PreInvocation",
            })

            # 1. First PreInvocation emits ONE working event and outputs `{}` for Antigravity
            r1 = subprocess.run(
                [str(script_path), "--agent", "antigravity", "--phase", "working"],
                input=payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r1.returncode, 0)
            self.assertEqual(r1.stdout.strip(), "{}")
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            ev1 = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(ev1["phase"], "working")
            self.assertEqual(ev1["reason"], "working")
            self.assertEqual(ev1["sessionID"], "conv-live-99")
            files[0].unlink()

            # 2. Repeated PreInvocation inside the same turn is deduped (0 new files, still `{}`)
            r2 = subprocess.run(
                [str(script_path), "--agent", "antigravity", "--phase", "working"],
                input=payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r2.returncode, 0)
            self.assertEqual(r2.stdout.strip(), "{}")
            self.assertEqual(list(events_dir.glob("*.json")), [])

            # 3. Stop clears the busy state and emits a Stop event
            stop_payload = json.dumps({
                "conversationId": "conv-live-99",
                "cwd": "/Users/user/Downloads",
                "terminationReason": "NO_TOOL_CALL",
                "fullyIdle": True,
            })
            r3 = subprocess.run(
                [str(script_path), "--agent", "antigravity"],
                input=stop_payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r3.returncode, 0)
            self.assertEqual(r3.stdout.strip(), "{}")
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            ev_stop = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(ev_stop["phase"], "stop")
            files[0].unlink()

            # 4. Next turn's PreInvocation emits a fresh working event again!
            r4 = subprocess.run(
                [str(script_path), "--agent", "antigravity", "--phase", "working"],
                input=payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r4.returncode, 0)
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            self.assertEqual(json.loads(files[0].read_text(encoding="utf-8"))["phase"], "working")

    def test_internal_codex_background_turn_filter(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as td:
            db_path = Path(td) / "state_5.sqlite"
            con = sqlite3.connect(str(db_path))
            con.execute(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, thread_source TEXT, name TEXT, archived INTEGER, attached_thread_parent_id TEXT)"
            )
            con.execute(
                "INSERT INTO threads VALUES (?, ?, ?, ?, ?)",
                ("real-user-1", "user", "Review acme SEO audit", 0, None),
            )
            con.execute(
                "INSERT INTO threads VALUES (?, ?, ?, ?, ?)",
                ("guardian-1", "guardian_review", "Guardian review", 0, None),
            )
            con.execute(
                "INSERT INTO threads VALUES (?, ?, ?, ?, ?)",
                ("sub-child-1", "user", "Child helper", 0, "real-user-1"),
            )
            con.commit()
            con.close()

            # Real user thread in ChatGPT.app -> KEPT
            self.assertFalse(
                hook.is_internal_codex_background_turn("codex", "real-user-1", "/Users/user/Downloads", "ChatGPT", codex_db_path=db_path)
            )
            # Real user CLI session in Ghostty -> KEPT
            self.assertFalse(
                hook.is_internal_codex_background_turn("codex", "real-user-1", "/Users/user/Downloads", "Ghostty", codex_db_path=db_path)
            )
            # Guardian review thread -> FILTERED
            self.assertTrue(
                hook.is_internal_codex_background_turn("codex", "guardian-1", "/Users/user/Downloads", "ChatGPT", codex_db_path=db_path)
            )
            # Attached child thread -> FILTERED
            self.assertTrue(
                hook.is_internal_codex_background_turn("codex", "sub-child-1", "/Users/user/Downloads", "ChatGPT", codex_db_path=db_path)
            )
            # Ephemeral ChatGPT.app background helper with cwd="/" not in threads -> FILTERED
            self.assertTrue(
                hook.is_internal_codex_background_turn("codex", "01a25faf-ephemeral", "/", "ChatGPT", codex_db_path=db_path)
            )
            # Non-Codex agents are never touched
            self.assertFalse(
                hook.is_internal_codex_background_turn("antigravity", "any-id", "/", "Ghostty", codex_db_path=db_path)
            )

    def test_codex_exec_and_subagent_sources_filtered(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as td:
            db_path = Path(td) / "state_5.sqlite"
            con = sqlite3.connect(str(db_path))
            con.execute(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT, thread_source TEXT, originator TEXT, name TEXT, archived INTEGER, attached_thread_parent_id TEXT)"
            )
            # Real interactive Codex CLI + Desktop threads -> KEPT
            con.execute("INSERT INTO threads VALUES ('cli-1', 'cli', 'user', 'codex-tui', NULL, 0, NULL)")
            con.execute("INSERT INTO threads VALUES ('desk-1', 'vscode', 'user', 'Codex Desktop', 'SEO Audit', 0, NULL)")
            # Batch-style background `codex exec` batch run (thread_source='user', source='exec') -> FILTERED!
            con.execute("INSERT INTO threads VALUES ('exec-batch', 'exec', 'user', 'codex_exec', NULL, 0, NULL)")
            con.execute("INSERT INTO threads VALUES ('exec-notui', 'exec', 'user', NULL, NULL, 0, NULL)")
            # Codex spawned subagent thread -> FILTERED!
            con.execute(
                "INSERT INTO threads VALUES ('sub-spawn-1', '{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"cli-1\",\"depth\":1}}}', 'subagent', NULL, NULL, 0, NULL)"
            )
            con.commit()
            con.close()

            self.assertFalse(hook.is_internal_codex_background_turn("codex", "cli-1", "/Users/user/dev/workbench", "Ghostty", codex_db_path=db_path))
            self.assertFalse(hook.is_internal_codex_background_turn("codex", "desk-1", "/Users/user/Downloads", "ChatGPT", codex_db_path=db_path))
            self.assertTrue(hook.is_internal_codex_background_turn("codex", "exec-batch", "/Users/user/dev/workbench", "Ghostty", codex_db_path=db_path))
            self.assertTrue(hook.is_internal_codex_background_turn("codex", "exec-notui", "/Users/user/dev/workbench", "Codex", codex_db_path=db_path))
            self.assertTrue(hook.is_internal_codex_background_turn("codex", "sub-spawn-1", "/Users/user/dev/workbench", "Ghostty", codex_db_path=db_path))

            # Rollout header fallback when DB row has not flushed yet
            rollout = Path(td) / "rollout-exec.jsonl"
            rollout.write_text('{"type":"event_msg","payload":{"type":"task_started","turn_attribution":{"turn_trigger":"exec"}}}\n', encoding="utf-8")
            self.assertTrue(
                hook.is_internal_codex_background_turn(
                    "codex", "unflushed-exec-id", "/Users/user/dev/workbench", "Ghostty",
                    codex_db_path=db_path, payload={"transcript_path": str(rollout)},
                )
            )

    def test_claude_background_and_wrapped_cli_filters(self):
        # Wrapped / versioned non-interactive CLI invocations
        self.assertTrue(hook.is_non_interactive_cli_command("node /opt/bin/codex -o /tmp/out.txt exec 'audit workspace'"))
        self.assertTrue(hook.is_non_interactive_cli_command("/Users/user/.codex/bin/codex-aarch64-apple-darwin -m gpt-6.2 e audit"))
        self.assertTrue(hook.is_non_interactive_cli_command("claude --sdk-url https://example.com"))
        self.assertFalse(hook.is_non_interactive_cli_command("node /opt/bin/codex --dangerously-bypass-approvals-and-sandbox"))

        # Claude subagents & sdk-cli transcripts
        self.assertTrue(hook.is_claude_background_turn("claude", {"agent_id": "sub-123"}))
        self.assertTrue(hook.is_claude_background_turn("claude", {"isSidechain": True}))
        self.assertTrue(hook.is_claude_background_turn("claude", {"transcript_path": "/Users/user/.claude/projects/x/subagents/agent-1.jsonl"}))
        with tempfile.TemporaryDirectory() as td:
            sdk_tr = Path(td) / "sdk.jsonl"
            sdk_tr.write_text('{"type":"system","entrypoint":"sdk-cli","isSidechain":false}\n', encoding="utf-8")
            cli_tr = Path(td) / "cli.jsonl"
            cli_tr.write_text('{"type":"system","entrypoint":"cli","isSidechain":false}\n', encoding="utf-8")
            self.assertTrue(hook.is_claude_background_turn("claude", {"transcript_path": str(sdk_tr)}))
            self.assertFalse(hook.is_claude_background_turn("claude", {"transcript_path": str(cli_tr)}))

        # Antigravity payload subagent flags
        self.assertTrue(hook.is_antigravity_subagent("antigravity", "unflushed-id", payload={"parentConversationId": "parent-1"}))
        self.assertTrue(hook.is_antigravity_subagent("antigravity", "unflushed-id", payload={"isSubagent": True}))
        self.assertFalse(hook.is_antigravity_subagent("antigravity", "unflushed-id", payload={}))

    def test_non_interactive_and_nested_agent_subprocess_filter(self):
        # One-shot non-interactive invocations are always filtered
        self.assertTrue(hook.is_non_interactive_cli_command("codex exec -m gpt-6.2-astra -s read-only -"))
        self.assertTrue(hook.is_non_interactive_cli_command("/usr/local/bin/codex -c model_reasoning_effort=high exec audit"))
        self.assertTrue(hook.is_non_interactive_cli_command("claude -p 'summarize this'"))
        self.assertTrue(hook.is_non_interactive_cli_command("agy --print 'check status'"))
        # Interactive invocations & app-server daemons are KEPT
        self.assertFalse(hook.is_non_interactive_cli_command("codex --dangerously-bypass-approvals-and-sandbox"))
        self.assertFalse(hook.is_non_interactive_cli_command("/Users/user/.codex/bin/codex app-server --managed-daemon"))
        self.assertFalse(hook.is_non_interactive_cli_command("codex exec-server --concurrent-requests 32"))
        self.assertFalse(hook.is_non_interactive_cli_command("agy --dangerously-skip-permissions"))

        # Nested child CLI agent (e.g. codex spawned by agy) -> FILTERED
        self.assertTrue(hook.is_nested_agent_subprocess([
            (36140, "ttys009", "codex exec -m gpt-6.2-astra -"),
            (3736, "ttys004", "agy --dangerously-skip-permissions"),
            (889, "ttys004", "-/bin/zsh"),
            (718, "??", "/Applications/Ghostty.app/Contents/MacOS/ghostty"),
        ]))
        self.assertTrue(hook.is_nested_agent_subprocess([
            (40001, "ttys009", "codex --dangerously-bypass-approvals-and-sandbox"),
            (3736, "ttys004", "agy --dangerously-skip-permissions"),
            (718, "??", "/Applications/Ghostty.app/Contents/MacOS/ghostty"),
        ]))
        # Normal interactive CLI in Ghostty and Desktop ChatGPT app-server -> KEPT
        self.assertFalse(hook.is_nested_agent_subprocess([
            (20473, "ttys010", "codex --dangerously-bypass-approvals-and-sandbox"),
            (20407, "ttys010", "-/bin/zsh"),
            (718, "??", "/Applications/Ghostty.app/Contents/MacOS/ghostty"),
        ]))
        self.assertFalse(hook.is_nested_agent_subprocess([
            (91680, "??", "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex app-server"),
            (91589, "??", "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"),
        ]))

    def test_antigravity_subagent_filter(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as td:
            db_path = Path(td) / "conversation_summaries.db"
            con = sqlite3.connect(str(db_path))
            con.execute(
                "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, parent_conversation_id TEXT, nesting_depth INTEGER)"
            )
            con.execute("CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT)")
            con.execute("INSERT INTO conversation_summaries VALUES ('root-1', '', 0)")
            con.execute("INSERT INTO conversation_summaries VALUES ('sub-1', 'root-1', 1)")
            con.execute("INSERT INTO conversation_parents VALUES ('sub-2', 'root-1')")
            con.commit()
            con.close()

            self.assertFalse(hook.is_antigravity_subagent("antigravity", "root-1", agy_db_path=db_path))
            self.assertTrue(hook.is_antigravity_subagent("antigravity", "sub-1", agy_db_path=db_path))
            self.assertTrue(hook.is_antigravity_subagent("antigravity", "sub-2", agy_db_path=db_path))
            self.assertFalse(hook.is_antigravity_subagent("codex", "sub-1", agy_db_path=db_path))

    def test_waiting_on_question_pretooluse_and_posttooluse_lifecycle(self):
        with tempfile.TemporaryDirectory() as td:
            events_dir = Path(td) / "events"
            busy_dir = Path(td) / "busy"
            script_path = Path(__file__).with_name("dyad-agent-stop-hook")
            env = {k: v for k, v in os.environ.items() if k not in ("CAPTAIN_MANAGED", "DYAD_SKIP_HOOK")}
            env["DYAD_AGENT_EVENTS_DIR"] = str(events_dir)
            env["ACTIVITY_TRACKER_BUSY_STATE_DIR"] = str(busy_dir)
            env["DYAD_DISABLE_GHOSTTY_PROBE"] = "1"
            env["ACTIVITY_TRACKER_IGNORE_NESTED_CHECK"] = "1"

            # 1. Antigravity PreToolUse on ask_question -> emits {"decision":"allow"} and writes phase=waiting event
            pre_payload = json.dumps({
                "conversationId": "conv-q-1",
                "cwd": "/Users/user/Downloads",
                "hookEventName": "PreToolUse",
                "toolCall": {
                    "id": "tc-1",
                    "name": "ask_question",
                    "args": {
                        "questions": [{"question": "Should we ship the release now?"}]
                    },
                },
            })
            r1 = subprocess.run(
                [str(script_path), "--agent", "antigravity", "--phase", "waiting"],
                input=pre_payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r1.returncode, 0)
            self.assertEqual(json.loads(r1.stdout.strip()), {"decision": "allow"})
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            ev_wait = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(ev_wait["phase"], "waiting")
            self.assertEqual(ev_wait["reason"], "ask_question")
            self.assertEqual(ev_wait["lastAnswer"], "Should we ship the release now?")
            files[0].unlink()

            # 2. Antigravity PostToolUse on ask_question -> emits {} and writes phase=working to immediately clear pill
            post_payload = json.dumps({
                "conversationId": "conv-q-1",
                "cwd": "/Users/user/Downloads",
                "hookEventName": "PostToolUse",
                "toolCall": {"id": "tc-1", "name": "ask_question", "args": {}},
            })
            r2 = subprocess.run(
                [str(script_path), "--agent", "antigravity", "--phase", "working"],
                input=post_payload, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r2.returncode, 0)
            self.assertEqual(r2.stdout.strip(), "{}")
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            ev_work = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(ev_work["phase"], "working")
            files[0].unlink()

            # 3. Claude Code Notification: unrelated notification_type is ignored; permission_prompt emits waiting
            ignored_notif = json.dumps({
                "session_id": "claude-q-1",
                "cwd": "/Users/user/Downloads",
                "hook_event_name": "Notification",
                "notification_type": "auth_success",
                "message": "Signed in",
            })
            r3 = subprocess.run(
                [str(script_path), "--agent", "claude", "--phase", "waiting"],
                input=ignored_notif, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r3.returncode, 0)
            self.assertEqual(list(events_dir.glob("*.json")), [])

            perm_notif = json.dumps({
                "session_id": "claude-q-1",
                "cwd": "/Users/user/Downloads",
                "hook_event_name": "PermissionRequest",
                "tool_name": "Bash",
                "tool_input": {"command": "rm -rf build"},
            })
            r4 = subprocess.run(
                [str(script_path), "--agent", "claude", "--phase", "waiting"],
                input=perm_notif, text=True, capture_output=True, env=env, check=False,
            )
            self.assertEqual(r4.returncode, 0)
            files = sorted(events_dir.glob("*.json"))
            self.assertEqual(len(files), 1)
            ev_perm = json.loads(files[0].read_text(encoding="utf-8"))
            self.assertEqual(ev_perm["phase"], "waiting")
            self.assertEqual(ev_perm["reason"], "permission")
            self.assertIn("rm -rf build", ev_perm["lastAnswer"])

    def test_probe_ghostty_surface_without_tty(self):
        fake_live = [
            {"ghosttyWindowID": "W1", "ghosttyTabID": "T1", "ghosttyTerminalID": "TERM-1", "title": "/Users/user/Downloads", "cwd": "/Users/user/Downloads"},
            {"ghosttyWindowID": "W1", "ghosttyTabID": "T2", "ghosttyTerminalID": "TERM-2", "title": "Explain beta invite flow | Downloads", "cwd": "/Users/user/Downloads"},
            {"ghosttyWindowID": "W2", "ghosttyTabID": "T3", "ghosttyTerminalID": "TERM-3", "title": "dagy", "cwd": "/Users/user/unique-repo"},
        ]
        with patch.object(hook, "_list_ghostty_terminals", return_value=fake_live), \
             patch.dict(os.environ, {"DYAD_DISABLE_GHOSTTY_PROBE": "0"}):
            # Exact title match disambiguates shared cwd
            res = hook.probe_ghostty_surface_without_tty(cwd="/Users/user/Downloads", window_title="Explain beta invite flow")
            self.assertEqual(res["ghosttyTerminalID"], "TERM-2")
            # Unique cwd match succeeds even with generic title
            res2 = hook.probe_ghostty_surface_without_tty(cwd="/Users/user/unique-repo", window_title="dagy")
            self.assertEqual(res2["ghosttyTerminalID"], "TERM-3")
            # Ambiguous shared cwd with generic title returns empty (never guesses!)
            res3 = hook.probe_ghostty_surface_without_tty(cwd="/Users/user/Downloads", window_title="codex")
            self.assertEqual(res3, {})

    def test_captain_managed_env_skips_all_phases_while_preserving_antigravity_stdout(self):
        script_path = Path(__file__).with_name("dyad-agent-stop-hook")
        with tempfile.TemporaryDirectory() as td:
            events_dir = Path(td) / "events"
            base_env = {
                k: v for k, v in os.environ.items()
                if k not in ("CAPTAIN_MANAGED", "DYAD_SKIP_HOOK")
            }
            base_env.update({
                "DYAD_AGENT_EVENTS_DIR": str(events_dir),
                "DYAD_DISABLE_GHOSTTY_PROBE": "1",
                "ACTIVITY_TRACKER_IGNORE_NESTED_CHECK": "1",
                "TERM_PROGRAM": "ghostty",
            })

            # 1. With CAPTAIN_MANAGED=1: skip working, waiting, and stop across Claude/Codex/Antigravity,
            #    while Antigravity still receives its expected JSON response on stdout.
            managed_env = dict(base_env, CAPTAIN_MANAGED="1")
            cases = [
                (["--agent", "claude", "--phase", "working"], {"session_id": "m-1", "cwd": "/Users/user/repo"}, ""),
                (["--agent", "claude", "--phase", "waiting"], {"session_id": "m-1", "cwd": "/Users/user/repo", "hook_event_name": "PermissionRequest"}, ""),
                (["--agent", "codex"], {"session_id": "m-2", "cwd": "/Users/user/repo"}, ""),
                (["--agent", "antigravity", "--phase", "working"], {"conversationId": "m-3", "cwd": "/Users/user/repo"}, "{}"),
                (["--agent", "antigravity", "--phase", "waiting"], {"conversationId": "m-3", "cwd": "/Users/user/repo", "hookEventName": "PreToolUse"}, '{"decision":"allow"}'),
                (["--agent", "antigravity"], {"conversationId": "m-3", "cwd": "/Users/user/repo"}, "{}"),
            ]
            for extra_args, payload, expected_stdout in cases:
                res = subprocess.run(
                    [str(script_path), *extra_args],
                    input=json.dumps(payload),
                    text=True,
                    capture_output=True,
                    env=managed_env,
                    check=False,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout.strip(), expected_stdout)
            self.assertEqual(list(events_dir.glob("*.json")) if events_dir.exists() else [], [])

            # 2. Without CAPTAIN_MANAGED: normal terminal runs still emit events cleanly.
            res_ok = subprocess.run(
                [str(script_path), "--agent", "antigravity"],
                input=json.dumps({"conversationId": "real-term-1", "cwd": "/Users/user/repo", "title": "Real session"}),
                text=True,
                capture_output=True,
                env=base_env,
                check=False,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            self.assertEqual(res_ok.stdout.strip(), "{}")
            emitted = list(events_dir.glob("*.json"))
            self.assertEqual(len(emitted), 1)
            ev = json.loads(emitted[0].read_text(encoding="utf-8"))
            self.assertEqual(ev["sessionID"], "real-term-1")


if __name__ == "__main__":
    unittest.main()
