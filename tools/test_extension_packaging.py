"""Exercise the desktop install rules without starting Flutter or a browser."""
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ASSET_DIR = "integrations/browser-extension/dist"


class ExtensionPackagingTest(unittest.TestCase):
    def install_extension(self, target, config, built):
        with tempfile.TemporaryDirectory(prefix="pdm packaging ") as folder:
            root = Path(folder)
            relative = Path("apps/desktop") / target
            source = root / relative
            source.mkdir(parents=True)
            desktop = ROOT / relative.parent
            cmake = (desktop / target / "CMakeLists.txt").read_text()
            # Run the real extension stanza, isolated from platform libraries and
            # the Flutter targets unrelated to installing extension assets.
            stanza = re.search(r'^include\(".*pdm_extension\.cmake"\)$', cmake, re.M)
            if stanza:
                shutil.copy(desktop / "pdm_extension.cmake", source.parent)
            else:
                stanza = re.search(r'^install\(DIRECTORY "[^\n]*browser-extension/extension".*?\)', cmake, re.M | re.S)
            self.assertIsNotNone(stanza)
            prefix, output = root / "bundle", root / "cmake-build"
            prefix_setup = ""
            if target == "windows":
                # Model Flutter's default target-directory prefix, not a literal
                # override. No compiler or actual executable is needed.
                prefix_rule = re.search(r'^set\(BUILD_BUNDLE_DIR [^\n]*\)\n.*?^endif\(\)', cmake, re.M | re.S)
                self.assertIsNotNone(prefix_rule)
                prefix_setup = (
                    'set(BINARY_NAME fake_app)\n'
                    'add_executable(fake_app IMPORTED)\n'
                    f'set_property(TARGET fake_app PROPERTY IMPORTED_LOCATION "{(prefix / "fake.exe").as_posix()}")\n'
                    + prefix_rule[0] + "\n"
                )
            (source / "CMakeLists.txt").write_text(
                "cmake_minimum_required(VERSION 3.13)\nproject(ExtensionFixture NONE)\n"
                + prefix_setup + stanza[0] + "\n"
            )
            raw = root / "integrations/browser-extension/extension"
            raw.mkdir(parents=True)
            (raw / "manifest.json").write_text("raw source")
            if built:
                dist = root / ASSET_DIR
                (dist / "assets").mkdir(parents=True)
                for file in ("manifest.json", "options.html", "popup.html", "assets/options.js"):
                    (dist / file).write_text(f"built {file}")
            configure = subprocess.run([
                "cmake", "-S", str(source), "-B", str(output), f"-DCMAKE_BUILD_TYPE={config}",
                *([f"-DCMAKE_INSTALL_PREFIX={prefix}"] if target != "windows" else []),
            ], capture_output=True, text=True, timeout=30)
            self.assertEqual(configure.returncode, 0, configure.stdout + configure.stderr)
            install = subprocess.run(["cmake", "--install", str(output), "--config", config, "--component", "Runtime"],
                                     cwd=root, capture_output=True, text=True, timeout=30)
            files = {path.relative_to(prefix).as_posix(): path.read_text() for path in prefix.rglob("*") if path.is_file()}
            return install, files

    def test_release_installs_the_built_extension_at_the_historical_location(self):
        for target in ("linux", "windows"):
            with self.subTest(target=target):
                install, files = self.install_extension(target, "Release", built=True)
                self.assertEqual(install.returncode, 0, install.stderr)
                self.assertEqual(files, {f"extension/{name}": f"built {name}" for name in
                                         ("manifest.json", "options.html", "popup.html", "assets/options.js")})

    def test_debug_without_assets_neither_fails_nor_installs_raw_sources(self):
        install, files = self.install_extension("linux", "Debug", built=False)
        self.assertEqual(install.returncode, 0, install.stderr)
        self.assertEqual(files, {})

    def test_release_without_assets_explains_how_to_build_them(self):
        install, _ = self.install_extension("windows", "Release", built=False)
        self.assertNotEqual(install.returncode, 0)
        self.assertIn("npm run build", install.stderr)

    def test_ci_stages_verified_assets_before_each_desktop_build(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        jobs = dict(re.findall(r"^  ([\w-]+):\n(.*?)(?=^  [\w-]+:\n|\Z)", workflow, re.M | re.S))
        test_job = jobs["test"]
        for step in ("npm ci", "npm test", "npm run build", "actions/upload-artifact@"):
            self.assertIn(step, test_job)
        self.assertLess(test_job.index("npm run build"), test_job.index("actions/upload-artifact@"))
        self.assertIn(f"path: {ASSET_DIR}", test_job)
        self.assertIn("name: browser-extension", test_job)
        for target in ("windows", "linux"):
            with self.subTest(target=target):
                job = jobs[f"build-{target}"]
                self.assertIn("needs: test", job)
                self.assertIn("actions/download-artifact@", job)
                self.assertIn("name: browser-extension", job)
                self.assertLess(job.index(f"path: {ASSET_DIR}"), job.index(f"tools/build_desktop.py {target}"))


if __name__ == "__main__":
    unittest.main()
