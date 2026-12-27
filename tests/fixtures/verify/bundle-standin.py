# Stands in for verify/bundle/bundle.py in tests/verify-driver.sh, where a stage
# must fail, hang or be killed on demand. It checks nothing. The "bundle" is a
# plan that says what to do:
#   {"check": <action>, "apply": <action>, "covered": [...], "cross_engine": "..."}
# <action> is an exit code, "hang", "kill", "nothing" (exit 0, but none of the
# files that the stage must leave) or, for check, "no-covered" (only that file is
# missing). It records its calls next to itself.
import json
import os
import shutil
import signal
import sys
import time

stage, bundle, _, *paths = sys.argv[1:]
here = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(here, "calls"), "a", encoding="utf-8") as calls:
    print(json.dumps({"argv": sys.argv[1:], "env": sorted(os.environ), "cwd": os.listdir("."),
                      "flags": [sys.flags.isolated, sys.flags.dont_write_bytecode]}), file=calls)
print("VFXCANARY", file=sys.stderr)
with open(bundle, encoding="utf-8") as file:
    plan = json.load(file)
action = plan[stage]
if action == "hang":
    time.sleep(600)
elif action == "kill":
    os.kill(os.getpid(), signal.SIGKILL)
elif action == "nothing":
    sys.exit(0)
elif stage == "check":
    if action != "no-covered":
        with open(os.path.join(paths[0], "covered.json"), "w", encoding="utf-8") as file:
            json.dump(plan["covered"], file)
    with open(os.path.join(paths[0], "cross_engine"), "w", encoding="utf-8") as file:
        print(plan["cross_engine"], file=file)
    if action == "no-covered":
        sys.exit(0)
else:
    shutil.copytree(paths[0], paths[1], symlinks=True)
sys.exit(action)
