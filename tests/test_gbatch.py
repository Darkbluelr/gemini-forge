#!/usr/bin/env python3
"""Unit tests for gbatch."""

import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

_REPO_GBATCH = Path(__file__).resolve().parent.parent / "bin" / "gbatch"
GBATCH = os.environ.get("GBATCH_BIN") or (
    str(_REPO_GBATCH) if _REPO_GBATCH.is_file() else "/opt/homebrew/bin/gbatch"
)


def _load_gbatch_module():
    loader = importlib.machinery.SourceFileLoader("gbatch_mod", str(_REPO_GBATCH))
    spec = importlib.util.spec_from_loader("gbatch_mod", loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def run_gb(args, *, cwd=None, stdin_text=None):
    argv = [sys.executable, GBATCH, *args] if os.name == "nt" or not os.access(GBATCH, os.X_OK) else [GBATCH, *args]
    return subprocess.run(
        argv,
        cwd=cwd,
        input=stdin_text,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=30,
    )


class TestGBatch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "a.ts").write_text("line1\nexport const alpha = 1;\nline3\nline4\n", encoding="utf-8")
        (self.root / "b.ts").write_text("import { alpha } from './a';\nconsole.log(alpha);\n", encoding="utf-8")
        (self.root / "node_modules").mkdir()
        (self.root / "node_modules" / "ignored.ts").write_text("export const alpha = 999;\n", encoding="utf-8")
        (self.root / "bin.dat").write_bytes(b"\x00\x01\x02binary")

    def tearDown(self):
        self.tmp.cleanup()

    def test_batch_read_ranges_and_binary_skip(self):
        r = run_gb(["read", "a.ts:2-3", "b.ts:1-2", "bin.dat", "missing.ts"], cwd=self.root)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("=== a.ts (L2-3 / 4) ===", r.stdout)
        self.assertIn("2| export const alpha = 1;", r.stdout)
        self.assertIn("=== b.ts (L1-2 / 2) ===", r.stdout)
        self.assertIn("BINARY_SKIPPED", r.stdout)
        self.assertIn("MISSING", r.stdout)

    def test_refs_excludes_node_modules(self):
        r = run_gb(["refs", "alpha", "--scope", "."], cwd=self.root)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("a.ts:2:", r.stdout)
        self.assertIn("b.ts:1:", r.stdout)
        self.assertNotIn("node_modules", r.stdout)

    def test_tree_excludes_node_modules(self):
        r = run_gb(["tree", "--scope", "."], cwd=self.root)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("a.ts", r.stdout)
        self.assertNotIn("node_modules", r.stdout)

    def test_patch_atomic_multi_file_and_create(self):
        spec = {
            "edits": [
                {"path": "a.ts", "target": "alpha = 1", "replacement": "alpha = 42"},
                {
                    "path": "b.ts",
                    "edits": [
                        {"target": "import { alpha }", "replacement": "import { alpha as a }"},
                        {"target": "console.log(alpha)", "replacement": "console.log(a)"},
                    ],
                },
                {"path": "sub/new.ts", "create": True, "content": "export const ok = true;\n"},
            ]
        }
        r = run_gb(["patch"], cwd=self.root, stdin_text=json.dumps(spec))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("[PATCH_OK]", r.stdout)
        self.assertIn("alpha = 42", (self.root / "a.ts").read_text(encoding="utf-8"))
        self.assertIn("console.log(a)", (self.root / "b.ts").read_text(encoding="utf-8"))
        self.assertEqual((self.root / "sub/new.ts").read_text(encoding="utf-8"), "export const ok = true;\n")

    def test_patch_aborts_atomically_on_any_mismatch(self):
        orig_a = (self.root / "a.ts").read_text(encoding="utf-8")
        spec = [
            {"path": "a.ts", "target": "alpha = 1", "replacement": "alpha = 999"},
            {"path": "b.ts", "target": "DOES_NOT_EXIST", "replacement": "x"},
        ]
        r = run_gb(["patch"], cwd=self.root, stdin_text=json.dumps(spec))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("[PATCH_ABORTED]", r.stderr)
        # a.ts MUST remain completely untouched
        self.assertEqual((self.root / "a.ts").read_text(encoding="utf-8"), orig_a)

    def test_patch_refuses_outside_cwd_by_default(self):
        spec = [{"path": "/tmp/gbatch_should_not_exist.txt", "create": True, "content": "x"}]
        r = run_gb(["patch"], cwd=self.root, stdin_text=json.dumps(spec))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Refused path outside cwd", r.stderr)
        self.assertFalse(Path("/tmp/gbatch_should_not_exist.txt").exists())

    def test_check_pass_and_compact_fail(self):
        py = f'"{sys.executable}"'
        r_ok = run_gb(["check", "-c", f"{py} -c \"print('12 passed')\"", "-c", f"{py} -c \"pass\""], cwd=self.root)
        self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
        self.assertIn("[PASS", r_ok.stdout)
        self.assertIn("12 passed", r_ok.stdout)

        fail_cmd = f"{py} -c \"import sys; print('noise\\n'*150 + 'FAIL tests/x.test.ts\\nAssertionError: boom'); sys.exit(1)\""
        r_fail = run_gb(["check", "-c", fail_cmd], cwd=self.root)
        self.assertEqual(r_fail.returncode, 1)
        self.assertIn("[FAIL rc=1", r_fail.stdout)
        self.assertIn("AssertionError: boom", r_fail.stdout)
        self.assertIn("lines omitted", r_fail.stdout)

    def test_check_parallel_default_vs_serial(self):
        import time
        py = f'"{sys.executable}"'
        sleep_p1 = f"{py} -c \"import time; time.sleep(0.55); print('p1')\""
        sleep_p2 = f"{py} -c \"import time; time.sleep(0.55); print('p2')\""
        t0 = time.monotonic()
        r_par = run_gb(["check", "-c", sleep_p1, "-c", sleep_p2], cwd=self.root)
        dt_par = time.monotonic() - t0
        self.assertEqual(r_par.returncode, 0, r_par.stderr)
        self.assertIn("parallel (2 cmds)", r_par.stdout)
        self.assertLess(dt_par, 1.0, f"Expected parallel <1.0s, got {dt_par:.2f}s")

        t1 = time.monotonic()
        r_ser = run_gb(["check", "--serial", "-c", sleep_p1, "-c", sleep_p2], cwd=self.root)
        dt_ser = time.monotonic() - t1
        self.assertEqual(r_ser.returncode, 0, r_ser.stderr)
        self.assertGreaterEqual(dt_ser, 1.05, f"Expected serial >=1.05s, got {dt_ser:.2f}s")

        r_stop = run_gb(["check", "--serial", "-c", f"{py} -c \"import sys; sys.exit(7)\"", "-c", "echo SHOULD_NOT_RUN"], cwd=self.root)
        self.assertEqual(r_stop.returncode, 7)
        self.assertNotIn("SHOULD_NOT_RUN", r_stop.stdout)

    def test_batch_parallel_reads_then_patch_then_check(self):
        import time
        py = f'"{sys.executable}"'
        steps = {
            "steps": [
                {"read": ["a.ts:1-2"]},
                {"refs": {"pattern": "alpha", "scope": "."}},
                {"run": f"{py} -c \"import time; time.sleep(0.5); print('RUN_A')\""},
                {"run": f"{py} -c \"import time; time.sleep(0.5); print('RUN_B')\""},
                {"patch": [{"path": "a.ts", "target": "alpha = 1", "replacement": "alpha = 7"}]},
                {"check": [f"{py} -c \"import pathlib, sys; sys.exit(0 if 'alpha = 7' in pathlib.Path('a.ts').read_text() else 1)\" && {py} -c \"print('1 passed')\""]},
            ]
        }
        t0 = time.monotonic()
        r = run_gb(["batch"], cwd=self.root, stdin_text=json.dumps(steps))
        dt = time.monotonic() - t0
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        out = r.stdout
        # Output stays in step order, every step reported
        for i in range(1, 7):
            self.assertIn(f"=== [{i}] ", out)
        self.assertLess(out.index("=== [1] "), out.index("=== [6] "))
        self.assertIn("export const alpha = 1;", out, "read step must see the pre-patch content")
        self.assertNotIn("node_modules", out)
        self.assertIn("RUN_A", out)
        self.assertIn("RUN_B", out)
        self.assertIn("[PATCH_OK]", out)
        self.assertIn("[PASS", out)
        self.assertIn("[BATCH_DONE", out)
        self.assertIn("alpha = 7", (self.root / "a.ts").read_text(encoding="utf-8"))
        # The two 0.5s run steps share the read-only parallel group
        self.assertLess(dt, 2.5, f"read-only steps should run concurrently, took {dt:.2f}s")

    def test_batch_patch_failure_skips_following_steps(self):
        orig = (self.root / "a.ts").read_text(encoding="utf-8")
        steps = [
            {"patch": [{"path": "a.ts", "target": "DOES_NOT_EXIST", "replacement": "x"}]},
            {"check": ["echo SHOULD_NOT_RUN"]},
        ]
        r = run_gb(["batch"], cwd=self.root, stdin_text=json.dumps(steps))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("[PATCH_ABORTED]", r.stdout)
        self.assertIn("SKIPPED", r.stdout)
        self.assertNotIn("SHOULD_NOT_RUN\n", r.stdout.split("SKIPPED")[0])
        self.assertEqual((self.root / "a.ts").read_text(encoding="utf-8"), orig)

    def test_batch_rejects_bad_schema(self):
        r = run_gb(["batch"], cwd=self.root, stdin_text="{}")
        self.assertEqual(r.returncode, 2)
        self.assertIn("BATCH_SCHEMA_ERROR", r.stderr)
        r2 = run_gb(["batch"], cwd=self.root, stdin_text=json.dumps([{"read": ["a.ts"], "run": "x"}]))
        self.assertNotEqual(r2.returncode, 0)
        self.assertIn("INVALID", r2.stdout)

    def test_image_diagnostics_blank_detection_and_missing_file(self):
        import json
        import struct
        import zlib

        # Generate a minimal valid 32x32 solid-black PNG with pure stdlib
        def make_solid_png(path, w=32, h=32, rgb=(0, 0, 0)):
            def chunk(tag, data):
                return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)
            raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))
            ihdr = struct.pack("!IIBBBBB", w, h, 8, 2, 0, 0, 0)
            png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
            with open(path, "wb") as f:
                f.write(png)

        img_path = os.path.join(self.root, "black.png")
        make_solid_png(img_path, 64, 48, (0, 0, 0))

        r_json = run_gb(["image", img_path, "--json", "--no-ocr"], cwd=self.root)
        self.assertEqual(r_json.returncode, 0, r_json.stderr)
        data = json.loads(r_json.stdout)
        self.assertEqual(len(data), 1)
        self.assertTrue(data[0]["ok"])
        self.assertEqual(data[0]["width"], 64)
        self.assertEqual(data[0]["height"], 48)
        self.assertEqual(data[0]["theme"], "dark")
        self.assertTrue(data[0]["blank_screen"])
        self.assertEqual(data[0]["blank_reason"], "solid_black")

        r_txt = run_gb(["image", img_path], cwd=self.root)
        self.assertEqual(r_txt.returncode, 0, r_txt.stderr)
        self.assertIn("64x48", r_txt.stdout)
        self.assertIn("BLANK(solid_black)", r_txt.stdout)

        r_miss = run_gb(["image", os.path.join(self.root, "nope.png")], cwd=self.root)
        self.assertEqual(r_miss.returncode, 1)
        self.assertIn("ERROR: file not found", r_miss.stdout)

    def test_check_failure_keeps_early_root_cause_hint(self):
        # 300-line failing output: root cause on line 25 does NOT match ERROR_LINE_RE,
        # the assertion appears on line 220. The hint line must survive compaction.
        py = f'"{sys.executable}"'
        script = (
            f"{py} -c \"import sys; "
            "[print(f'setup-{i}') for i in range(1,25)]; "
            "print('[MockServer] port 56432 already in use, skipped mock server'); "
            "[print(f'noise-{i}') for i in range(26,220)]; "
            "print('AssertionError: expected 200, got 503'); "
            "[print(f'teardown-{i}') for i in range(221,301)]; sys.exit(1)\""
        )
        r = run_gb(["check", "-c", script], cwd=self.root)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("port 56432 already in use", r.stdout)
        self.assertIn("AssertionError: expected 200, got 503", r.stdout)
        self.assertIn("teardown-300", r.stdout, "tail must still be kept")
        self.assertNotIn("noise-100\n", r.stdout)

    def test_cross_platform_windows_helpers(self):
        mod = _load_gbatch_module()
        # Drive-letter Windows paths must parse cleanly with and without line ranges
        self.assertEqual(mod._parse_read_spec(r"C:\repo\src\app.ts", 250), (r"C:\repo\src\app.ts", None, None))
        self.assertEqual(mod._parse_read_spec(r"C:\repo\src\app.ts:10-25", 250), (r"C:\repo\src\app.ts", 10, 25))
        self.assertEqual(mod._parse_read_spec(r"C:\repo\src\app.ts:50", 250), (r"C:\repo\src\app.ts", 35, 85))

        # Shell selection for batch `run` steps
        self.assertEqual(mod._shell_run_argv("echo hi", is_windows=False), ["/bin/bash", "-c", "echo hi"])
        win_argv = mod._shell_run_argv("echo hi", is_windows=True)
        self.assertIn("echo hi", win_argv)
        self.assertNotEqual(win_argv[0], "/bin/bash")

        # Pure-Python PNG dimension fallback
        import struct, zlib
        def chunk(tag, data):
            return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        ihdr = struct.pack("!IIBBBBB", 123, 77, 8, 2, 0, 0, 0)
        png_path = self.root / "probe.png"
        png_path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IEND", b""))
        self.assertEqual(mod._probe_image_dimensions_pure(str(png_path)), (123, 77))


@unittest.skipUnless(
    bool(shutil.which("ast-grep")) or any(Path(p).is_file() for p in ("/opt/homebrew/bin/ast-grep", "/usr/local/bin/ast-grep")),
    "ast-grep not installed",
)
class TestGBatchSym(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "svc.py").write_text(
            "class Store:\n    def save(self, x):\n        return helper(x)\n\n\ndef helper(x):\n    return x\n",
            encoding="utf-8",
        )
        (self.root / "use.py").write_text("from svc import helper, Store\nStore().save(helper(1))\n", encoding="utf-8")
        (self.root / "lib.ts").write_text(
            "export function compareVersions(a: string, b: string): number {\n  return a.localeCompare(b);\n}\n"
            "export const toKey = (s: string) => s.trim();\n",
            encoding="utf-8",
        )
        (self.root / "app.ts").write_text(
            "import { compareVersions, toKey } from './lib';\n// compareVersions in a comment is not a call\n"
            "const r = compareVersions('1', '2') + toKey(' a ').length;\n",
            encoding="utf-8",
        )
        (self.root / "node_modules").mkdir()
        (self.root / "node_modules" / "dep.ts").write_text("export function compareVersions() { return 0; }\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_sym_defs_and_calls_across_languages(self):
        r = run_gb(["sym", "helper", "compareVersions", "toKey", "save"], cwd=self.root)
        self.assertEqual(r.returncode, 0, r.stderr)
        out = r.stdout
        self.assertIn("[sym helper] defs=1 calls=2", out)
        self.assertIn("svc.py:6", out)
        self.assertIn("[sym compareVersions] defs=1 calls=1", out, "comment mention must not count as a call")
        self.assertIn("lib.ts:1", out)
        self.assertIn("app.ts:3", out)
        self.assertIn("[sym toKey] defs=1 calls=1", out, "arrow-function const must count as a definition")
        self.assertIn("[sym save] defs=1 calls=1", out, "method definition + member call")
        self.assertNotIn("node_modules", out)

    def test_sym_rejects_non_identifier_and_reports_no_match(self):
        bad = run_gb(["sym", "a.b"], cwd=self.root)
        self.assertEqual(bad.returncode, 2)
        self.assertIn("SYM_BAD_NAME", bad.stderr)
        none = run_gb(["sym", "doesNotExistAnywhere"], cwd=self.root)
        self.assertEqual(none.returncode, 0, none.stderr)
        self.assertIn("NO_MATCH", none.stdout)

    def test_outline_lists_symbols_without_bodies(self):
        r = run_gb(["outline", "svc.py", "lib.ts"], cwd=self.root)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("=== svc.py (3 symbols) ===", r.stdout)
        self.assertIn("class     Store", r.stdout)
        self.assertIn("fn        helper", r.stdout)
        self.assertIn("fn        compareVersions", r.stdout)
        self.assertNotIn("return x", r.stdout)

    def test_batch_runs_sym_and_outline_steps(self):
        steps = [{"sym": {"names": ["helper"], "scope": "."}}, {"outline": ["svc.py"]}]
        r = run_gb(["batch"], cwd=self.root, stdin_text=json.dumps(steps))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("[sym helper] defs=1 calls=2", r.stdout)
        self.assertIn("=== svc.py (3 symbols) ===", r.stdout)
        self.assertIn("ok=2 failed=0", r.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
