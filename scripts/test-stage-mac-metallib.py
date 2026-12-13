#!/usr/bin/env python3
"""Focused, disposable checks for the ManifoldMac post-build staging phase."""

import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("stage-mac-metallib.sh")


class StageMacMetallibTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shader_fixture = tempfile.TemporaryDirectory(prefix="manifold signed shader ")
        cls.addClassCleanup(cls.shader_fixture.cleanup)
        directory = Path(cls.shader_fixture.name)
        source = directory / "fixture.metal"
        source.write_text("""#include <metal_stdlib>
using namespace metal;
kernel void fixture(device float *values [[buffer(0)]], uint index [[thread_position_in_grid]]) {
    values[index] *= 2;
}
""")
        intermediate = directory / "fixture.air"
        cls.real_metallib = directory / "fixture.metallib"
        for command in (
            ["/usr/bin/xcrun", "-sdk", "macosx", "metal", "-c", str(source), "-o", str(intermediate)],
            ["/usr/bin/xcrun", "-sdk", "macosx", "metallib", str(intermediate), "-o", str(cls.real_metallib)],
        ):
            result = subprocess.run(command, capture_output=True, text=True, timeout=60)
            if result.returncode:
                raise RuntimeError(f"Metal fixture compilation failed: {result.stderr}")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="manifold metallib test ")
        self.addCleanup(self.temporary.cleanup)
        self.products = Path(self.temporary.name) / "Build Products"
        self.resources = self.products / "Manifold.app/Contents/Resources"
        self.executables = self.products / "Manifold.app/Contents/MacOS"
        self.source = self.resources / "manifold-mlx_ManifoldMLX.bundle/Contents/Resources/mlx.metallib"
        self.source.parent.mkdir(parents=True)
        self.executables.mkdir(parents=True)
        self.source.write_bytes(b"unsigned metallib fixture")
        self.source.chmod(0o644)
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "PLATFORM_NAME": "macosx",
            "TARGET_NAME": "ManifoldMac",
            "WRAPPER_NAME": "Manifold.app",
            "TARGET_BUILD_DIR": str(self.products),
            "UNLOCALIZED_RESOURCES_FOLDER_PATH": "Manifold.app/Contents/Resources",
            "EXECUTABLE_FOLDER_PATH": "Manifold.app/Contents/MacOS",
            "CODE_SIGNING_ALLOWED": "NO",
        }

    def run_stage(self, **overrides):
        return subprocess.run(
            [str(SCRIPT)],
            env={**self.env, **overrides},
            capture_output=True,
            text=True,
            check=False,
            timeout=30,
        )

    def assert_staged(self):
        source = self.source.read_bytes()
        source_mode = stat.S_IMODE(self.source.stat().st_mode)
        self.assertTrue(source_mode & stat.S_IROTH)
        for path in (self.resources / "mlx.metallib", self.executables / "mlx.metallib"):
            self.assertEqual(path.read_bytes(), source)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), source_mode)

    def test_unsigned_build_stages_identical_bytes_and_repairs_stale_copy(self):
        self.assertEqual(self.run_stage().returncode, 0)
        self.assert_staged()
        (self.resources / "mlx.metallib").chmod(0o600)
        (self.executables / "mlx.metallib").write_bytes(b"bad bytes with same length"[: len(self.source.read_bytes())])
        self.assertEqual(self.run_stage().returncode, 0)
        self.assert_staged()

    def test_missing_source_fails_closed(self):
        self.source.unlink()
        result = self.run_stage()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing or empty", result.stderr)
        self.assertFalse((self.executables / "mlx.metallib").exists())

    def test_empty_source_fails_closed(self):
        self.source.write_bytes(b"")
        self.assertNotEqual(self.run_stage().returncode, 0)
        self.assertFalse((self.resources / "mlx.metallib").exists())

    def test_malformed_environment_fails_before_writing(self):
        for override in (
            {"PLATFORM_NAME": "iphoneos"},
            {"TARGET_NAME": "Manifold"},
            {"UNLOCALIZED_RESOURCES_FOLDER_PATH": "../../outside"},
            {"CODE_SIGNING_ALLOWED": "MAYBE"},
            {"CODE_SIGNING_ALLOWED": "YES"},
        ):
            with self.subTest(override=override):
                self.assertNotEqual(self.run_stage(**override).returncode, 0)
                self.assertFalse((self.resources / "mlx.metallib").exists())

    def test_destination_symlink_fails_without_touching_target(self):
        outside = Path(self.temporary.name) / "outside"
        outside.write_bytes(b"keep")
        (self.resources / "mlx.metallib").symlink_to(outside)
        result = self.run_stage()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(outside.read_bytes(), b"keep")

    def test_failed_second_copy_fails_build(self):
        (self.executables / "mlx.metallib").mkdir()
        result = self.run_stage()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unsafe existing destination", result.stderr)

    def test_real_metallib_is_signed_before_both_copies(self):
        shutil.copyfile(self.real_metallib, self.source)
        result = self.run_stage(CODE_SIGNING_ALLOWED="YES", EXPANDED_CODE_SIGN_IDENTITY="-")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_staged()
        for path in (self.source, self.resources / "mlx.metallib", self.executables / "mlx.metallib"):
            verify = subprocess.run(["/usr/bin/codesign", "--verify", str(path)], capture_output=True, text=True, timeout=30)
            self.assertEqual(verify.returncode, 0, verify.stderr)
        before = self.source.read_bytes()
        self.assertEqual(self.run_stage(CODE_SIGNING_ALLOWED="YES", EXPANDED_CODE_SIGN_IDENTITY="-").returncode, 0)
        self.assertEqual(self.source.read_bytes(), before)
        self.assert_staged()

    def test_incremental_signed_build_repairs_unsigned_identical_copies(self):
        shutil.copyfile(self.real_metallib, self.source)
        self.assertEqual(self.run_stage().returncode, 0)
        before = self.source.read_bytes()
        result = self.run_stage(CODE_SIGNING_ALLOWED="YES", EXPANDED_CODE_SIGN_IDENTITY="-")
        self.assertEqual(result.returncode, 0, result.stderr)
        # Generic Metal-library signatures live in extended attributes: signing
        # leaves the payload bytes unchanged, including the unsigned copies.
        self.assertEqual(self.source.read_bytes(), before)
        self.assert_staged()
        for path in (self.resources / "mlx.metallib", self.executables / "mlx.metallib"):
            verify = subprocess.run(["/usr/bin/codesign", "--verify", str(path)], capture_output=True, text=True, timeout=30)
            self.assertEqual(verify.returncode, 0, verify.stderr)

    def test_signing_failure_does_not_stage(self):
        shutil.copyfile(self.real_metallib, self.source)
        result = self.run_stage(CODE_SIGNING_ALLOWED="YES", EXPANDED_CODE_SIGN_IDENTITY="not-a-real-certificate")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not sign", result.stderr)
        self.assertFalse((self.resources / "mlx.metallib").exists())
        self.assertFalse((self.executables / "mlx.metallib").exists())


if __name__ == "__main__":
    unittest.main()
