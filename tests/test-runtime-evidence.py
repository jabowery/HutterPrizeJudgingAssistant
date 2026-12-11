"""Interrupt tiny real Docker runs; no enwik9, calibration or cache eviction.

Uses an already-built hutter-prize-judging:ubuntu-24.04 image.
"""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest


REPO = Path(__file__).resolve().parents[1]
IMAGE = os.environ.get("HPJA_TEST_IMAGE", "hutter-prize-judging:ubuntu-24.04")
NOTICE = "press Ctrl-C to terminate it."


class RuntimeEvidence(unittest.TestCase):
    def exercise(self, phase, action):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            entry = root / "entry"
            work = root / "work"
            results = root / "results"
            entry.mkdir()
            work.mkdir()
            reference = root / "enwik9"
            reference.write_text("x\n")
            (entry / "entry.env").write_text(
                "ENTRY_FORMAT=self-extracting\nEXECUTION_PLATFORM=linux-x86_64\n"
                "QUALIFICATION_OS=ubuntu-24.04\nSOURCE_PACKAGE=source.tar.gz\n"
                "COMPRESSOR=comp9\nCOMPRESSOR_FORMAT=executable\n"
                "COMPRESSOR_ARGUMENTS=comp9.args\nARCHIVE=archive9\n"
                "ARCHIVE_FORMAT=executable\nDECOMPRESSED_OUTPUT=data9\n"
            )
            (entry / "comp9.args").touch()
            exe = entry / ("comp9" if phase == "compression" else "archive9")
            out = "archive9" if phase == "compression" else "data9"
            exe.write_text(
                "#!/bin/sh\nprintf 'entrant stdout\\n'\nprintf 'entrant stderr\\n' >&2\n"
                '[ ! -r /work/report/.transcript ] || exit 42\n'
                + (f"printf 'x\\n' > {out}\n" if action == "complete"
                   else f"while [ ! -f finish ]; do :; done\nprintf 'x\\n' > {out}\n" if action in ("late", "hup", "pause")
                   else "while :; do :; done\n")
            )
            exe.chmod(0o755)
            args = ["--work-root", work, "--results", results,
                    "--expected-size", "2", "--disk-limit-bytes", "10000000",
                    "--image", IMAGE, "--disk-poll-seconds", "1", "--time-limit-seconds",
                    "15" if action == "complete" else "1"]
            if phase == "compression":
                cmd = [REPO / "compress-entry.sh", *args, entry, exe, reference]
            else:
                cmd = [REPO / "qualify-archive.sh", "--skip-build",
                       "--skip-storage-preflight", *args, entry, reference]
            console = root / "terminal"
            with console.open("wb") as stream:
                proc = subprocess.Popen(cmd, stdout=stream, stderr=stream, start_new_session=True)
            cid = None
            try:
                if action == "complete":
                    self.assertEqual(proc.wait(timeout=25), 0, console.read_text())
                    directory = next(results.rglob("container.log")).parent
                    self.assertEqual((directory / "container-exit-code").read_text(), "0\n")
                    self.assertFalse((directory / "interruption.env").exists())
                else:
                    deadline = time.monotonic() + 20
                    while NOTICE not in console.read_text():
                        self.assertIsNone(proc.poll(), console.read_text())
                        self.assertLess(time.monotonic(), deadline, console.read_text())
                        time.sleep(.02)
                    directory = next(results.rglob("container.log")).parent
                    self.assertIn(NOTICE, (directory / "container.log").read_text())
                    self.assertFalse((directory / "container-exit-code").exists())
                    cid = (directory / "container-id").read_text().strip()
                    if action in ("late", "hup", "pause"):
                        if action == "pause":
                            # Simulate a trusted supervisor request, never fill the host disk.
                            subprocess.run(["docker", "exec", cid, "/bin/sh", "-ec",
                                            "echo pause > /work/report/storage-guard"], check=True)
                            deadline = time.monotonic() + 10
                            while "reason=work_filesystem_at_risk" not in console.read_text():
                                self.assertIsNone(proc.poll())
                                self.assertLess(time.monotonic(), deadline)
                                time.sleep(.1)
                            self.assertEqual(subprocess.check_output(
                                ["docker", "inspect", "--format", "{{.State.Status}}", cid],
                                text=True).strip(), "paused")
                            subprocess.run(["docker", "unpause", cid], check=True)
                        if action == "hup":
                            proc.send_signal(signal.SIGHUP)
                            self.assertEqual(subprocess.check_output(
                                ["docker", "inspect", "--format", "{{.State.Running}}", cid],
                                text=True).strip(), "true")
                        next(work.glob("hutter-compress-*/run")).joinpath("finish").touch()
                    elif action == "remove":
                        subprocess.run(["docker", "rm", "-f", cid], check=True)
                    elif action == "int":
                        os.killpg(proc.pid, signal.SIGINT)  # terminal foreground group
                    else:
                        proc.send_signal({"term": signal.SIGTERM, "hup": signal.SIGHUP,
                                          "kill": signal.SIGKILL}[action])
                    rc = proc.wait(timeout=20)
                    self.assertNotEqual(rc, 0)
                    self.assertEqual((directory / "container.log").read_text().count(NOTICE), 1)
                    if action in ("late", "hup", "pause"):
                        self.assertIn("status=FAIL_TIME\n", (directory / "compression.env").read_text())
                        self.assertEqual((directory / "archive9").read_bytes(), reference.read_bytes())
                        self.assertEqual((directory / "container-exit-code").read_text(), "0\n")
                        self.assertFalse((directory / "interruption.env").exists())
                    elif action == "kill":
                        # No shell trap could have run. Remove the container as
                        # well: neither the transcript nor the raw reports depend on it.
                        subprocess.run(["docker", "rm", "-f", cid], check=True)
                    elif action == "remove":
                        self.assertFalse((directory / "report").exists(), "reports not handed back")
                    else:
                        self.assertIn("signal=" + action.upper(),
                                      (directory / "interruption.env").read_text())
                        self.assertEqual((directory / "container-exit-code").read_text(), "137\n")
                        self.assertNotEqual(subprocess.run(["docker", "inspect", cid],
                                            capture_output=True).returncode, 0)
                report = directory / "report"
                if report.exists():
                    # A hard-killed host worker cannot hand ownership back.
                    # Read as container root, with only the evidence mounted read-only.
                    def read(name):
                        return subprocess.check_output(
                            ["docker", "run", "--rm", "--network", "none", "--read-only",
                             "--cap-drop", "ALL", "--cap-add", "DAC_READ_SEARCH",
                             "-v", f"{report}:/report:ro", IMAGE, "cat", "/report/" + name],
                            text=True)
                else:
                    def read(name):
                        return (directory / name).read_text()
                self.assertEqual(read("stdout.log"), "entrant stdout\n")
                self.assertEqual(read("stderr.log"), "entrant stderr\n")
                self.assertIn("root-invocation", read("execution-events.tsv"))
                self.assertEqual(read("time_limit_exceeded").strip(),
                                 "no" if action == "complete" else "yes")
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=20)
                if cid is None:
                    record = next(results.rglob("container-id"), None)
                    if record:
                        cid = record.read_text().strip()
                if cid:
                    subprocess.run(["docker", "rm", "-f", cid], capture_output=True)
                # Only this test's private scratch tree. Includes protected files
                # deliberately left behind by abrupt death.
                subprocess.run(["docker", "run", "--rm", "--network", "none",
                                "-v", f"{root}:/work", IMAGE, "/usr/local/bin/clean-work"],
                               check=True)

    def test_evidence(self):
        for phase, action in [("decompression", "int"), ("compression", "term"),
                              ("compression", "hup"), ("compression", "pause"), ("compression", "kill"),
                              ("decompression", "remove"), ("compression", "late"), ("compression", "complete"),
                              ("decompression", "complete")]:
            with self.subTest(phase=phase, action=action):
                self.exercise(phase, action)


if __name__ == "__main__":
    unittest.main()
