"""Tests for Scripts/perf/field-report.sh.

Intent under test, from a bug: --watch leaves no file behind when it is stopped
with Ctrl-C or a stop signal.

They run the real script and macOS's own `log stream`.
"""

import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "perf/field-report.sh"


class FieldReportTests(unittest.TestCase):
    def files_left_after(self, stop, status):
        """Ends a running --watch with `stop`, and lists the temporary files left."""
        folder = tempfile.mkdtemp(prefix="workflow field report ")
        self.addCleanup(shutil.rmtree, folder)
        script = subprocess.Popen(
            [SCRIPT, "--watch", "600"],
            env={**os.environ, "TMPDIR": folder},
            start_new_session=True,
            # A test run started in the background ignores Ctrl-C, and the script would inherit that.
            preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
            stdout=subprocess.DEVNULL,
        )
        self.addCleanup(subprocess.run, ["pkill", "-KILL", "-g", str(script.pid)])
        deadline = time.monotonic() + 30
        while subprocess.run(["pgrep", "-P", str(script.pid), "-x", "log"], capture_output=True).returncode:
            self.assertLess(time.monotonic(), deadline, "the script never started the log tool")

        stop(script.pid)
        self.assertEqual(script.wait(timeout=30), status)
        return os.listdir(folder)

    # A terminal sends Ctrl-C to the script and everything it started.
    def test_ctrl_c_leaves_no_file(self):
        self.assertEqual(self.files_left_after(lambda pid: os.killpg(pid, signal.SIGINT), status=-signal.SIGINT), [])

    # `kill` with the script's process number reaches the script alone.
    def test_a_stop_signal_leaves_no_file(self):
        self.assertEqual(self.files_left_after(lambda pid: os.kill(pid, signal.SIGTERM), status=-signal.SIGTERM), [])


if __name__ == "__main__":
    unittest.main()
