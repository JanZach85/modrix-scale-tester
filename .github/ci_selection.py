"""Print a local plan for two commits. No test execution or network access.

    python -B .github/ci_selection.py --local origin/master HEAD

Run on a clean checkout of the reported head with dependencies ready. This
covers Flutter tests only. Platform, serial device and release checks stay separate.
"""
import json
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], timeout=15)


def plan(changes, inventory):
    tests = sorted(set(inventory))
    changed = {path for status, path in changes}
    narrow = (0 < len(changes) <= 40 and all(status == "M" for status, _ in changes)
              and changed < set(tests)
              and all(re.fullmatch(r"test/[A-Za-z0-9_/-]+_test\.dart", path) for path in changed))
    commands = [["flutter", "analyze"]]
    if tests:
        # Either one full suite or one targeted invocation. Never run both.
        commands.append(["flutter", "test"] + (sorted(changed) if narrow else []))
    return {"scope": "targeted" if narrow else "full" if tests else "no tracked Flutter tests",
            "local_argv": commands, "tracked_tests": len(tests)}


def main():
    if len(sys.argv) != 4 or sys.argv[1] != "--local":
        raise SystemExit(__doc__)
    base, head = [git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()
                  for ref in sys.argv[2:]]
    paths = git("ls-tree", "-r", "--name-only", "-z", head, "--", "test/").split(b"\0")
    tests = [path.decode() for path in paths if path.endswith(b"_test.dart")]
    raw = git("diff", "--no-ext-diff", "--no-renames", "--name-status", "-z", base, head, "--")
    fields = raw.decode().split("\0")
    if fields[-1] or len(fields) % 2 != 1:
        raise SystemExit("Incomplete diff. Run all checks.")
    changes = list(zip(fields[::2], fields[1::2]))
    print(json.dumps({"base": base, "head": head, **plan(changes, tests)}))


if __name__ == "__main__":
    main()
