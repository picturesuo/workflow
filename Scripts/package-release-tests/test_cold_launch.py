"""Tests for Scripts/perf/cold-launch.sh.

Intent under test, from a bug: the script deletes its own work folder also when
a launch fails or the script is stopped.

They run the real script. The app is only an Info.plist, because `open`, which
would launch it, is a stand-in that fails or stops the script instead. So is
`xcrun`, which compiles a helper that only a launched app needs.
"""

import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "perf/cold-launch.sh"


class ColdLaunchTests(unittest.TestCase):
    def work_folders_after(self, launch, status):
        """Runs the script with `launch` in place of `open`, and lists the work folders left."""
        root = Path(tempfile.mkdtemp(prefix="workflow cold launch ")).resolve()
        self.addCleanup(shutil.rmtree, root)
        for folder in ("bin", "tmp", "WorkFlow.app/Contents"):
            (root / folder).mkdir(parents=True)
        identifier = f"com.picturesuo.WorkFlow.fmtest.perf{os.getpid()}"
        with open(root / "WorkFlow.app/Contents/Info.plist", "wb") as plist:
            plistlib.dump({"CFBundleIdentifier": identifier}, plist)
        for name, body in {"open": f'ls "$TMPDIR" > "{root}/at-launch"\n{launch}', "xcrun": "true"}.items():
            (root / "bin" / name).write_text(f"#!/bin/bash\n{body}\n")
            (root / "bin" / name).chmod(0o755)

        script = subprocess.run(
            [SCRIPT, root / "WorkFlow.app", identifier, root / "results.jsonl", "1"],
            env={
                **os.environ,
                "PATH": f"{root}/bin:{os.environ['PATH']}",
                "TMPDIR": f"{root}/tmp",
                "WF_PERF_ALLOW_STANDALONE_LAUNCH": "1",
            },
            start_new_session=True,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(script.returncode, status, script.stderr)
        self.assertRegex((root / "at-launch").read_text(), r"^workflow-cold-launch\.\w+\n$")
        return os.listdir(root / "tmp")

    def test_a_failed_launch_leaves_no_work_folder(self):
        self.assertEqual(self.work_folders_after("exit 1", status=1), [])

    # `kill 0` signals the script and everything it started, as Ctrl-C does.
    def test_ctrl_c_leaves_no_work_folder(self):
        self.assertEqual(self.work_folders_after("kill -INT 0", status=130), [])

    def test_a_stop_signal_leaves_no_work_folder(self):
        self.assertEqual(self.work_folders_after("kill -TERM 0", status=143), [])


if __name__ == "__main__":
    unittest.main()
