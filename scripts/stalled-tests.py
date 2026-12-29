#!/usr/bin/env python3
"""stalled-tests.py [--only] LOG: the failed screen tests whose only errors are that Xcode got no answer in time, one per line.
With --only it prints nothing, and succeeds when every failed test is one of those."""
import re, sys

STALL = re.compile(r"Timed out while|Failed to terminate|Failed to launch|Failed to get launch progress|failed to complete in time")

def tests(log):
    failed = set(re.findall(r"Test Case '-\[NETSSHUITests\.(\w+ \w+)\]' failed", log))
    errors = {t: [] for t in failed}
    for test, text in re.findall(r"error: -\[NETSSHUITests\.(\w+ \w+)\] : (.*)", log):
        errors.setdefault(test, []).append(text)
    stalled = {t for t, e in errors.items() if e and all(STALL.search(x) for x in e)}
    return failed | set(errors), stalled

if __name__ == "__main__":
    failed, stalled = tests(open(sys.argv[-1], errors="replace").read())
    if sys.argv[1] == "--only": sys.exit(0 if failed and failed == stalled else 1)
    print("\n".join(t.replace(" ", "/") for t in sorted(stalled)))
