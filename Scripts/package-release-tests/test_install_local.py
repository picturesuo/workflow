"""Tests for Scripts/install-local.sh.

Intent under test, asked for by the user: the script does not end a running
recording. It replaces WorkFlow.app, which ends the app that is open.

They run the real script in a scratch copy of the repository, with its
/Applications and Trash inside that copy, whose run.sh makes a minimal
WorkFlow.app. The app that is open is a small real program that keeps a file
open the way WorkFlow keeps a recording open. Signing, and the questions about
which Mac this is, are stand-ins.
"""

import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "install-local.sh"

# Opens the file it is built with, for writing or for reading, and waits.
APP = """
#include <fcntl.h>
#include <unistd.h>
int main(void) { if (open(FILE_PATH, FLAGS, 0644) < 0) return 1; for (;;) pause(); }
"""


class InstallLocalTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="workflow install ")).resolve()
        self.addCleanup(shutil.rmtree, self.root)
        self.applications = self.root / "Applications"
        self.installed = self.applications / "WorkFlow.app"
        self.executable = self.installed / "Contents/MacOS/WorkFlow"
        self.executable.parent.mkdir(parents=True)
        self.recording = self.root / "Application Support/temp_recordings/meeting.wav"
        self.recording.parent.mkdir(parents=True)
        self.recording.touch()
        (self.root / "home/.Trash").mkdir(parents=True)

        text = SCRIPT.read_text().replace('"/Applications/', f'"{self.applications}/')
        self.assertNotIn('"/Applications', text)
        (self.root / "Scripts").mkdir()
        script = self.root / "Scripts/install-local.sh"
        script.write_text(text)
        script.chmod(0o755)
        self.tool(self.root / "run.sh", f"""
            touch "{self.root}/built"
            app="{self.root}/build/Build/Products/Release/WorkFlow.app/Contents/MacOS"
            mkdir -p "$app"; echo new > "$app/WorkFlow"
            if [[ -e "{self.root}/start-recording" ]]; then "{self.root}/start-recording"; fi
        """)
        for name, body in {
            "uname": "echo arm64",
            "sw_vers": "echo 14.0",
            "security": "true",
            "codesign": "true",
            "xcodebuild": "true",
        }.items():
            self.tool(self.root / "bin" / name, body)

    def tool(self, path, body):
        path.parent.mkdir(exist_ok=True)
        path.write_text(f"#!/bin/bash\n{body}\n")
        path.chmod(0o755)

    def open_app(self, flags, file=None):
        """Starts the installed app with `file` open, and waits until it is."""
        source = self.root / "app.c"
        source.write_text(APP)
        file = file or self.recording
        subprocess.run(
            ["cc", f'-DFILE_PATH="{file}"', f"-DFLAGS={flags}", "-o", self.executable, source], check=True
        )
        app = subprocess.Popen([self.executable])
        self.addCleanup(app.wait)
        self.addCleanup(app.kill)
        for _ in range(100):
            opened = subprocess.run(["/usr/sbin/lsof", "-p", str(app.pid)], capture_output=True, text=True).stdout
            if file.name in opened:
                return app
            time.sleep(0.05)
        self.fail("The app never opened its file")

    def install(self):
        environment = {
            "PATH": f"{self.root}/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.root / "home"),
            "ZDOTDIR": str(self.root),
        }
        return subprocess.run(
            [self.root / "Scripts/install-local.sh"], env=environment, capture_output=True, text=True, timeout=60
        )

    def test_an_app_that_records_is_left_alone(self):
        app = self.open_app("O_WRONLY")
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("WorkFlow is recording. Stop the recording, then run this again.", result.stderr)
        self.assertIsNone(app.poll(), "The app still records")
        self.assertTrue(self.installed.exists(), "The app is not replaced")
        self.assertFalse((self.root / "built").exists(), "It says so before the build")

    def test_a_recording_started_during_the_build_is_left_alone(self):
        self.open_app("O_WRONLY").kill()
        self.tool(self.root / "start-recording", f"""
            "{self.executable}" > /dev/null 2>&1 &
            echo $! > "{self.root}/pid"
            until /usr/sbin/lsof -p $! | grep -q "{self.recording.name}"; do sleep 0.05; done
        """)
        result = self.install()
        pid = int((self.root / "pid").read_text())
        self.addCleanup(subprocess.run, ["kill", "-9", str(pid)], capture_output=True)
        self.assertTrue((self.root / "built").exists())
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("WorkFlow is recording.", result.stderr)
        os.kill(pid, 0)
        self.assertTrue(self.installed.exists())

    def test_an_app_that_does_not_record_is_replaced(self):
        """It may still read a finished recording, or write its History."""
        history = self.root / "Application Support/recordings.sqlite"
        for flags, file in [("O_RDONLY", self.recording), ("O_RDWR | O_CREAT", history)]:
            with self.subTest(file=file.name):
                app = self.open_app(flags, file)
                result = self.install()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIsNotNone(app.wait(timeout=5))
                self.assertEqual(self.executable.read_text(), "new\n")


if __name__ == "__main__":
    unittest.main()
