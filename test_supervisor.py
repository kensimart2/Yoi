from __future__ import annotations

import json
import sys
import threading
import time
import unittest
import urllib.request
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

import keep_alive
import main as supervisor_main


class SupervisorControlTest(unittest.TestCase):
    def test_keep_alive_standalone_toggle_and_restart_payloads(self) -> None:
        keep_alive.clear_logs()
        keep_alive.register_control_handlers()
        keep_alive.update_bot_state(
            bot_enabled=True,
            bot_state="starting",
            restart_count=0,
            bot_pid=1234,
        )

        stopped = keep_alive._invoke_control("toggle", False)
        self.assertFalse(stopped["bot_enabled"])
        self.assertEqual(stopped["bot_state"], "stopped")
        self.assertIsNone(stopped["bot_pid"])

        started = keep_alive._invoke_control("toggle", True)
        self.assertTrue(started["bot_enabled"])
        self.assertEqual(started["bot_state"], "starting")

        restarted = keep_alive._invoke_control("restart")
        self.assertTrue(restarted["bot_enabled"])
        self.assertEqual(restarted["bot_state"], "restarting")
        self.assertEqual(restarted["restart_count"], 1)

    def test_bot_supervisor_lifecycle_with_real_subprocess(self) -> None:
        keep_alive.clear_logs()
        sup = supervisor_main.BotSupervisor(keep_alive)
        keep_alive.register_control_handlers(
            on_toggle=sup.toggle,
            on_start=sup.start,
            on_stop=sup.stop,
            on_restart=sup.restart,
        )

        worker = threading.Thread(target=sup.run_forever, daemon=True)
        worker.start()
        try:
            deadline = time.time() + 10.0
            pid_1 = None
            while time.time() < deadline:
                payload = keep_alive._status_payload()
                if payload["bot_pid"] is not None:
                    pid_1 = payload["bot_pid"]
                    break
                time.sleep(0.15)
            self.assertIsNotNone(pid_1, "Bot subprocess did not spawn")

            off_payload = sup.toggle(False)
            self.assertFalse(off_payload["bot_enabled"])
            self.assertEqual(off_payload["bot_state"], "stopped")
            self.assertIsNone(off_payload["bot_pid"])

            on_payload = sup.toggle(True)
            self.assertTrue(on_payload["bot_enabled"])
            deadline = time.time() + 10.0
            pid_2 = None
            while time.time() < deadline:
                payload = keep_alive._status_payload()
                if payload["bot_pid"] is not None:
                    pid_2 = payload["bot_pid"]
                    break
                time.sleep(0.15)
            self.assertIsNotNone(pid_2, "Bot subprocess did not respawn after toggle ON")

            restarted = sup.restart()
            self.assertGreaterEqual(restarted["restart_count"], 1)
            deadline = time.time() + 10.0
            pid_3 = None
            while time.time() < deadline:
                payload = keep_alive._status_payload()
                if payload["bot_pid"] is not None and payload["bot_pid"] != pid_2:
                    pid_3 = payload["bot_pid"]
                    break
                time.sleep(0.15)
            self.assertIsNotNone(pid_3, "Bot subprocess did not receive new PID after restart")
        finally:
            sup.request_shutdown()
            worker.join(timeout=5)

    def test_write_discord_token_to_dotenv_preserves_other_keys(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            env_file = Path(tmp) / ".env"
            env_file.write_text('DISCORD_TOKEN=""\nPORT="3000"\nLOG_LEVEL="INFO"\n', encoding="utf-8")

            supervisor_main.write_discord_token_to_dotenv("test_token_abc123", env_path=env_file)
            content = env_file.read_text(encoding="utf-8")
            self.assertIn('DISCORD_TOKEN="test_token_abc123"', content)
            self.assertIn('PORT="3000"', content)
            self.assertIn('LOG_LEVEL="INFO"', content)

            with self.assertRaises(ValueError):
                supervisor_main.write_discord_token_to_dotenv("bad\nline", env_path=env_file)

    def test_resolve_token_metadata_priority(self) -> None:
        tok, src = supervisor_main.resolve_token_metadata(
            dotenv_values={"DISCORD_TOKEN": "from_dotenv"},
            external_env={"DISCORD_TOKEN": "from_secret"},
        )
        self.assertEqual((tok, src), ("from_dotenv", "dotenv"))

        tok2, src2 = supervisor_main.resolve_token_metadata(
            dotenv_values={"DISCORD_TOKEN": ""},
            external_env={"DISCORD_TOKEN": "from_secret"},
        )
        self.assertEqual((tok2, src2), ("from_secret", "secrets"))

        tok3, src3 = supervisor_main.resolve_token_metadata(
            dotenv_values={"DISCORD_TOKEN": ""},
            external_env={},
        )
        self.assertEqual((tok3, src3), ("", "none"))

    def test_bot_control_state_persistence(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            state_file = Path(tmp) / ".bot_control_state.json"
            self.assertTrue(supervisor_main.load_control_state(state_file))

            sup1 = supervisor_main.BotSupervisor(keep_alive, state_path=state_file)
            sup1.toggle(False)
            self.assertFalse(supervisor_main.load_control_state(state_file))

            sup2 = supervisor_main.BotSupervisor(keep_alive, state_path=state_file)
            self.assertFalse(sup2._desired_enabled)

            sup2.toggle(True)
            self.assertTrue(supervisor_main.load_control_state(state_file))


if __name__ == "__main__":
    unittest.main()
