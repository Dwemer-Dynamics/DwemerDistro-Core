"""Focused checks for bin/ddistro_component's validation and selection rules.

Runs anywhere with Python 3 and touches no distro state:
    python3 tests/test_ddistro_component.py
"""
import copy
import importlib.machinery
import importlib.util
import os
import sys
import types
import unittest

# pwd/fcntl exist only on Unix; the code under test here never calls them.
for _name in ("pwd", "fcntl"):
    sys.modules.setdefault(_name, types.ModuleType(_name)) if os.name == "nt" else None

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_loader = importlib.machinery.SourceFileLoader("ddistro_component", os.path.join(ROOT, "bin", "ddistro_component"))
_spec = importlib.util.spec_from_loader(_loader.name, _loader)
mod = importlib.util.module_from_spec(_spec)
_loader.exec_module(mod)

MANIFEST = {
    "schema_version": 1, "id": "parakeet", "python": "3.11", "venv": "venv",
    "variants": {"cu130": {"lock": "locks/cu130.txt"}, "cu128": {"lock": "locks/cu128.txt"},
                 "cpu": {"lock": "locks/cpu.txt"}},
    "modes": {"gpu": {"start": "start-gpu.sh", "variants": ["cu130", "cu128"]},
              "cpu": {"start": "start-cpu.sh", "variants": ["cpu"]}},
    "default_mode": {"gpu": "gpu", "cpu": "cpu"},
    "smoke": ["-c", "import fastapi"],
    "models": [{"url": "https://example.invalid/m.nemo", "sha256": "a" * 64, "size": 10,
                "dest": "models/m.nemo", "modes": ["gpu"]}],
    "port": 8022, "health": "/health", "data": ["models"],
}
SOURCE = {"repo": "https://github.com/Dwemer-Dynamics/parakeet-api-server", "commit": "b" * 40,
          "root": "/home/dwemer/parakeet-api-server", "manifest_sha256": "c" * 64}


class ManifestTests(unittest.TestCase):
    def check(self, change):
        manifest = copy.deepcopy(MANIFEST)
        change(manifest)
        with self.assertRaises(mod.ComponentError):
            mod.validate_manifest(manifest, "parakeet")

    def test_valid_manifest(self):
        self.assertEqual(mod.validate_manifest(copy.deepcopy(MANIFEST), "parakeet")["id"], "parakeet")

    def test_rejects_bad_manifests(self):
        self.check(lambda m: m.update(id="xtts"))
        self.check(lambda m: m.update(unknown=1))
        self.check(lambda m: m.update(python="2.7"))
        self.check(lambda m: m.update(venv="../escape"))
        self.check(lambda m: m.update(venv="/home/dwemer/.."))
        self.check(lambda m: m["variants"].update(cu999={"lock": "x.txt"}))
        self.check(lambda m: m["variants"]["cpu"].update(lock="/etc/passwd"))
        self.check(lambda m: m["modes"]["gpu"].update(variants=["cu118"]))
        self.check(lambda m: m.update(default_mode={"gpu": "missing", "cpu": "cpu"}))
        self.check(lambda m: m.update(apt=["bad name"]))
        self.check(lambda m: m["models"][0].update(url="http://insecure"))
        self.check(lambda m: m["models"][0].update(dest="models/../../x"))
        self.check(lambda m: m["models"][0].update(extract="tar.bz2"))
        self.check(lambda m: m.update(smoke="python -c x"))
        self.check(lambda m: m.update(port=80))
        self.check(lambda m: m["modes"]["cpu"].pop("start"))
        self.check(lambda m: m["modes"]["cpu"].update(links={"config.yaml": "../outside.yaml"}))
        self.check(lambda m: m["modes"]["cpu"].update(links={"start.sh": "start-cpu.sh"}))
        self.check(lambda m: m.update(package="yes"))
        self.check(lambda m: m.update(port_file=".port"))
        self.check(lambda m: m.update(port_file="../.port", legacy_port=8020))
        self.check(lambda m: m.update(legacy_port=8020))
        self.check(lambda m: m.update(web_link={"name": "../www", "target": "web"}))
        self.check(lambda m: m.update(web_link={"name": "Panel", "target": "/etc"}))

    def test_package_and_port_file(self):
        manifest = copy.deepcopy(MANIFEST)
        manifest.update(package=True, port_file=".dwemerdistro-port", legacy_port=8020,
                        web_link={"name": "OmniVoice", "target": "web"})
        self.assertTrue(mod.validate_manifest(manifest, "parakeet")["package"])

    def test_mode_with_links_only(self):
        manifest = copy.deepcopy(MANIFEST)
        manifest["modes"]["cpu"] = {"links": {"config.yaml": "config-cpu.yaml"}, "variants": ["cpu"]}
        self.assertIn("links", mod.validate_manifest(manifest, "parakeet")["modes"]["cpu"])

    def test_duplicate_keys_rejected(self):
        with self.assertRaises(mod.ComponentError):
            mod.parse_json(b'{"id": "a", "id": "b"}', "test")


class SourcesTests(unittest.TestCase):
    def check(self, change):
        entry = dict(SOURCE)
        change(entry)
        with self.assertRaises(mod.ComponentError):
            mod.validate_sources({"schema_version": 1, "components": {"parakeet": entry}})

    def test_valid_sources(self):
        data = {"schema_version": 1, "components": {"parakeet": dict(SOURCE)}}
        self.assertIn("parakeet", mod.validate_sources(data))

    def test_rejects_bad_sources(self):
        self.check(lambda e: e.update(repo="https://github.com/someone/else"))
        self.check(lambda e: e.update(commit="main"))
        self.check(lambda e: e.update(root="/home/dwemer/.."))
        self.check(lambda e: e.update(root="/etc/parakeet"))
        self.check(lambda e: e.update(manifest_sha256="short"))


class SelectionTests(unittest.TestCase):
    def test_channels_follow_driver_and_capability(self):
        self.assertEqual(mod.available_channels(((616, 92), (8, 9))), ["cu130", "cu128", "cu126", "cpu"])
        self.assertEqual(mod.available_channels(((575, 0), (12, 0))), ["cu128", "cpu"])
        self.assertEqual(mod.available_channels(((560, 0), (8, 6))), ["cpu"])
        self.assertEqual(mod.available_channels(((535, 0), (6, 1))), ["cu118", "cpu"])
        self.assertEqual(mod.available_channels(((581, 0), (6, 1))), ["cu126", "cu118", "cpu"])
        self.assertEqual(mod.available_channels(None), ["cpu"])

    def test_choose_mode_and_variant(self):
        manifest = mod.validate_manifest(copy.deepcopy(MANIFEST), "parakeet")
        self.assertEqual(mod.choose(manifest, None, ["cu130", "cu128", "cpu"]), ("gpu", "cu130"))
        self.assertEqual(mod.choose(manifest, None, ["cpu"]), ("cpu", "cpu"))
        self.assertEqual(mod.choose(manifest, "cpu", ["cu130", "cpu"]), ("cpu", "cpu"))
        with self.assertRaises(mod.ComponentError):
            mod.choose(manifest, "gpu", ["cpu"])
        with self.assertRaises(mod.ComponentError):
            mod.choose(manifest, "deepspeed", ["cu130", "cpu"])
        # A GPU this mode's variants do not cover falls back to the CPU default unless the mode was asked for.
        manifest["modes"]["gpu"]["variants"] = ["cu130"]
        self.assertEqual(mod.choose(manifest, None, ["cu128", "cpu"]), ("cpu", "cpu"))
        with self.assertRaises(mod.ComponentError):
            mod.choose(manifest, "gpu", ["cu128", "cpu"])

    def test_paths_stay_inside_the_component(self):
        self.assertEqual(mod.inside("/home/dwemer/x", "models/a"), "/home/dwemer/x/models/a")
        with self.assertRaises(mod.ComponentError):
            mod.inside("/home/dwemer/x", "../y")
        with self.assertRaises(mod.ComponentError):
            mod.remove_tree("/home/dwemer")


if __name__ == "__main__":
    unittest.main()
