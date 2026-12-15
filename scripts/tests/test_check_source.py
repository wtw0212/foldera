"""Each rule must accept the repository and catch the mistake it exists for."""
import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest


ROOT = Path(__file__).parents[2]
spec = importlib.util.spec_from_file_location("check_source", ROOT / "scripts/check-source.py")
check_source = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_source)


class CheckSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for folder in ("Foldera", "FolderaTests"):
            shutil.copytree(ROOT / folder, self.root / folder, ignore=shutil.ignore_patterns("*.xcassets"))
        shutil.copy2(ROOT / "project.yml", self.root)

    def problems(self, name=None, source=""):
        if name:
            (self.root / name).write_text(source)
        return [f"{place} {reason}" for place, reason in check_source.check(self.root)]

    def test_the_repository_passes(self):
        self.assertEqual(self.problems(), [])

    def test_text_without_a_translation(self):
        found = self.problems("Foldera/New.swift", 'let a = 1\nlet b = L10n.text(\n    "Never translated")\n')
        self.assertEqual(len(found), 1)
        self.assertIn("Foldera/New.swift:2 \"Never translated\"", found[0])

    def test_hard_coded_interface_text(self):
        for source in ('Text("Hello")', 'alert.messageText = "Hello"', 'menu.add("Hello", symbol: "x") {}', 'Text("\\(count) items")'):
            with self.subTest(source=source):
                self.assertEqual(len(self.problems("Foldera/New.swift", source)), 1)

    def test_values_and_example_addresses_are_not_interface_text(self):
        for source in ('Text("\\(title) (\\(drives.count))")', 'TextField("", text: $a, prompt: Text("server.example.com"))'):
            with self.subTest(source=source):
                self.assertEqual(self.problems("Foldera/New.swift", source), [])

    def test_unit_tests_using_the_real_clipboard(self):
        self.assertEqual(len(self.problems("FolderaTests/New.swift", "NSPasteboard.general.clearContents()")), 1)

    def test_a_language_missing_from_one_list(self):
        (self.root / "Foldera/Resources/ja.lproj").mkdir()
        self.assertIn("languages differ", self.problems()[0])


if __name__ == "__main__":
    unittest.main()
