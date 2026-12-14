#!/usr/bin/env bash
# Exercises the backflow stall guard and the fallback contract embedded in
# the reusable workflow: the fallback opens the PR into test and stops, and
# never merges it or enables auto-merge. The predicate stays inline there for the same reason
# as the exemption predicate: the caller checkout is not the pinned policy.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
wf="$root/.github/workflows/backflow-reusable.yml"

predicate=$(mktemp)
trap 'rm -f "$predicate"' EXIT
awk '
  /^[[:space:]]*# BEGIN backflow stall predicate$/,/^[[:space:]]*# END backflow stall predicate$/ {
    sub(/^[[:space:]]*/, "")
    print
  }
' "$wf" > "$predicate"

if ! grep -q 'backflow_pr_stalled()' "$predicate"; then
  echo "stall predicate markers missing from workflow" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$predicate"

python3 - "$wf" <<'PY'
import re
import sys
import yaml

path = sys.argv[1]
text = open(path, encoding="utf-8").read()

# New text must not add em or en dashes. Scan only the stall guard, the
# fallback tail and the stall_hours input.
chunks = []
for start_key, end_key in (
    ("      stall_hours:", "    secrets:"),
    ("          # Open and stop.", "  # Required-check name"),
    ("# ## Stall guard", "on:"),
):
    start = text.find(start_key)
    end = text.find(end_key, start)
    if start < 0 or end < 0:
        raise SystemExit(f"section missing: {start_key!r}")
    chunks.append(text[start:end])
for ch, name in (("\u2014", "em dash"), ("\u2013", "en dash")):
    if any(ch in c for c in chunks):
        raise SystemExit(f"new stall guard text contains an {name}")

doc = yaml.safe_load(text)
inputs = doc[True]["workflow_call"]["inputs"]
stall = inputs.get("stall_hours")
if not stall or stall.get("type") != "number" or stall.get("required") is not False:
    raise SystemExit("stall_hours must be an optional number input")
if stall.get("default") != 12:
    raise SystemExit("stall_hours default must stay 12")

land = doc["jobs"]["backflow"]
cond = " ".join(str(land.get("if", "")).split())
for event in ("push", "schedule", "workflow_dispatch"):
    if f"github.event_name == '{event}'" not in cond:
        raise SystemExit(f"land job must run on {event}")
if "pull_request" in cond:
    raise SystemExit("land job must not run on pull_request")

steps = land["steps"]
names = [s.get("name", "") for s in steps]
guard = [s for s in steps if s.get("name", "").startswith("Stall guard")]
if len(guard) != 1:
    raise SystemExit("exactly one Stall guard step expected")
guard = guard[0]
if names.index(guard["name"]) != len(steps) - 1:
    raise SystemExit("Stall guard must be the last land step")
if "always()" not in str(guard.get("if", "")):
    raise SystemExit("Stall guard must run even after a failed step")
if "inputs.stall_hours" not in str(guard.get("env", {}).get("STALL_HOURS", "")):
    raise SystemExit("Stall guard must read inputs.stall_hours")
if not re.search(r'if \[ "\$stalled" -ne 0 \]; then\s+exit 1', guard["run"]):
    raise SystemExit("Stall guard must fail the run on a stalled PR")

fallback = [s for s in steps if s.get("name", "").startswith("Fallback")]
if len(fallback) != 1:
    raise SystemExit("fallback step not found")
run = fallback[0]["run"]
# The fallback must never merge a PR or enable auto-merge (comments excluded).
code = "\n".join(l for l in run.splitlines() if not l.lstrip().startswith("#"))
for bad in ("gh pr merge", "--auto", "enablePullRequestAutoMerge",
            "autoMergeRequest", "allow_auto_merge"):
    if bad in code:
        raise SystemExit(f"fallback must not merge or enable auto-merge (found {bad!r})")
if "gh pr create" not in code:
    raise SystemExit("fallback must still open the backflow PR")
tail = run[run.find("# Open and stop."):]
if "# Open and stop." not in run:
    raise SystemExit("fallback tail marker '# Open and stop.' missing")
if 'echo "Backflow fallback PR #$prnum: $prurl"' not in tail:
    raise SystemExit("fallback must print the backflow PR URL and stop")
# The stall comment must not tell anyone to turn on auto-merge. It tells
# the reader to merge the fallback PR by hand in the web UI.
guard_code = "\n".join(
    l for l in guard["run"].splitlines() if not l.lstrip().startswith("#")
)
for bad in ("Allow auto-merge", "enable Settings", "land by themselves"):
    if bad in guard_code:
        raise SystemExit(f"stall comment must not suggest turning on auto-merge (found {bad!r})")
if "merge this fallback PR by hand in the web UI" not in guard_code:
    raise SystemExit("stall comment must say to merge the fallback PR by hand in the web UI")
print("stall guard and fallback open-and-stop contract ok")
PY

fail=0
check() {
  local expect="$1"
  shift
  local actual="no"
  if backflow_pr_stalled "$@"; then
    actual="yes"
  fi
  if [ "$actual" != "$expect" ]; then
    echo "FAIL stalled expected $expect got $actual :: $*" >&2
    fail=1
  else
    echo "ok stalled=$expect :: $*"
  fi
}
check_hours() {
  local expect="$1" actual="no"
  if backflow_stall_hours_valid "$2"; then
    actual="yes"
  fi
  if [ "$actual" != "$expect" ]; then
    echo "FAIL hours expected $expect got $actual :: '$2'" >&2
    fail=1
  else
    echo "ok hours=$expect :: '$2'"
  fi
}

now=1764400000
h=3600

# Within the limit, at the limit, and just over it.
check no "$((now - 1 * h))" "$now" 12
check no "$((now - 12 * h))" "$now" 12
check yes "$((now - 12 * h - 1))" "$now" 12
# The 2026-11-22 case: a week old with the default limit.
check yes "$((now - 7 * 24 * h))" "$now" 12
check no "$((now - 7 * 24 * h))" "$now" 720

# Broken input fails closed (counts as stalled).
check yes "" "$now" 12
check yes "invalid" "$now" 12
check yes "$now" "" 12
check yes "$((now - h))" "$now" 0
check yes "$((now - h))" "$now" "abc"
check yes "$((now - h))" "$now" "1.5"
# A creation time in the future means a broken clock or field.
check yes "$((now + h))" "$now" 12

check_hours yes 1
check_hours yes 12
check_hours yes 720
check_hours no 0
check_hours no 721
check_hours no ""
check_hours no "-1"
check_hours no "12h"
check_hours no "1000"
# shellcheck disable=SC2016 # literal command substitution text is the input
check_hours no '$(id)'

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "stall guard predicate ok"
