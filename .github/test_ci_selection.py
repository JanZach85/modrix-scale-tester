"""Run with python -B .github/test_ci_selection.py."""
from pathlib import Path
import runpy
import unittest

plan = runpy.run_path(str(Path(__file__).with_name("ci_selection.py")))["plan"]
A = "test/widget_test.dart"
B = "test/localization_test.dart"


class Selection(unittest.TestCase):
    def test_no_phantom_suite(self):
        self.assertEqual(plan([], [])["local_argv"], [["flutter", "analyze"]])

    def test_subset_runs_once(self):
        result = plan([("M", A)] * 2, [A, B])
        self.assertEqual(result["local_argv"], [["flutter", "analyze"], ["flutter", "test", A]])

    def test_full_without_duplicate_subset(self):
        for changes in ([], [("M", A), ("M", B)], [("M", A), ("M", "lib/main.dart")],
                        [("A", B)], [("M", A)] * 41, [("D", A)], [("R", A)]):
            self.assertEqual(plan(changes, [A, B])["local_argv"][-1], ["flutter", "test"])
        self.assertEqual(plan([("M", A)], [A])["scope"], "full")


if __name__ == "__main__":
    unittest.main()
