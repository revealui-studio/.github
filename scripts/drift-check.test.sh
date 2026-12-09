#!/usr/bin/env bash
# Local simulation of the drift check against throwaway git repositories.
# Covers the algorithm (drift-check.sh) and the treeless fetch (drift-fetch.sh).
# Needs only git and bash. Exit 0 when every case behaves as expected.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ACT="$HERE/../.github/actions/drift-check"
CHECK="$ACT/drift-check.sh"
FETCH="$ACT/drift-fetch.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=sim GIT_AUTHOR_EMAIL=sim@example.invalid
export GIT_COMMITTER_NAME=sim GIT_COMMITTER_EMAIL=sim@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0
unset GITHUB_OUTPUT GITHUB_STEP_SUMMARY

pass=0; fail=0; n=0
ok()   { pass=$((pass + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; }
expect() { # name expected_rc expected_result [extra env as VAR=VAL ...]
  local name=$1 erc=$2 eres=$3; shift 3
  local out rc res
  out=$(env MAIN_REF=main TEST_REF=test OWNER=acme "$@" bash "$CHECK" 2>&1); rc=$?
  res=$(printf '%s\n' "$out" | sed -n 's/^result=//p' | tail -1)
  LAST_OUT=$out
  if [ "$rc" = "$erc" ] && [ "$res" = "$eres" ]; then ok "$name (rc=$rc result=$res)"
  else bad "$name: expected rc=$erc result=$eres, got rc=$rc result=$res"; printf '%s\n' "$out" | sed 's/^/        /'; fi
}
new() { # fresh working repo named $1, main with two commits; cd into it
  n=$((n + 1)); W="$T/r$n"; mkdir -p "$W"; cd "$W" && git init -q -b main . && git config commit.gpgsign false
  echo base > a.txt; git add a.txt; git commit -qm "base 1"
  echo more >> a.txt; git commit -qam "base 2"
}
c() { echo "$2" >> "$1"; git add "$1"; git commit -qm "${3:-$2}"; }          # commit
promote() { git checkout -q main; git merge -q --no-ff test -m "${1:-Merge pull request #1 from acme/test}"; }
tree() { git rev-parse "$1^{tree}"; }

echo "== algorithm cases"

new; git branch test
expect "01 fresh repo: main and test at the same commit" 0 pass-contained

new; git checkout -q -b test; c t.txt t1; c t.txt t2; c t.txt t3; git checkout -q main
expect "02 test ahead of main (normal, never promoted)" 0 pass-contained

new; git checkout -q -b test; c t.txt t1; c t.txt t2; promote "Merge pull request #1 from acme/test"
[ "$(tree main)" = "$(tree test)" ] && ok "03a promotion merge tree equals the test tree" || bad "03a promotion merge tree differs from test"
expect "03 first promotion: main has a merge commit test does not" 0 pass-promoted

git checkout -q test; c t.txt t3; c t.txt t4; promote "Merge pull request #2 from acme/test"; git checkout -q test; c t.txt t5
[ "$(tree main)" = "$(tree test~1)" ] && ok "04a second promotion tree equals the promoted test commit" || bad "04a second promotion tree differs"
expect "04 two promotions on main, test already ahead again" 0 pass-promoted

new; git checkout -q -b test; c t.txt t1; git checkout -q main; c a.txt direct "hotfix straight to main"
expect "05 non-promotion commit on main (content drift and hygiene)" 1 fail-content-and-hygiene
git checkout -q test; git merge -q --no-ff main -m "Merge main into test (manual recovery PR)"
expect "05r recovery: test absorbs main by merge, check passes again" 0 pass-contained

new; git checkout -q -b test; c t.txt t1; git checkout -q -b hotfix main; c h.txt h1; git checkout -q main; git merge -q --no-ff hotfix -m "Merge pull request #7 from acme/ci/hotfix"
expect "06 branch merged straight into main (second parent not on test)" 1 fail-content-and-hygiene

new; git checkout -q -b test; c t.txt t1; c t.txt t2; git checkout -q main; git merge -q --squash test; git commit -qm "promote test (squash)"
[ "$(tree main)" = "$(tree test)" ] && ok "07a squash leaves identical trees" || bad "07a trees differ"
expect "07 squash promotion: equal trees, different history" 1 fail-hygiene

new; git checkout -q -b test; c t.txt t1; c t.txt t2; git checkout -q main; GIT_COMMITTER_DATE="2031-01-01T00:00:00Z" git cherry-pick test~1 test >/dev/null
[ "$(tree main)" = "$(tree test)" ] && ok "08a cherry-pick leaves identical trees" || bad "08a trees differ"
expect "08 rebase or cherry-pick promotion: equal trees, different history" 1 fail-hygiene

new; git checkout -q -b test; c t.txt t1; git checkout -q --orphan main2; git rm -rfq .; git checkout -q test -- .; git commit -qm "root with the exact tree of test"; git branch -D main -q; git branch -m main2 main
[ "$(tree main)" = "$(tree test)" ] && ok "09a orphan main has test's exact tree" || bad "09a trees differ"
expect "09 empty tree diff but unrelated history" 1 fail-hygiene

new; git checkout -q -b test; c t.txt t1; git checkout -q main; git merge -q --no-ff --no-commit test; echo extra > x.txt; git add x.txt; git commit -qm "Merge pull request #1 from acme/test"
expect "10 evil merge: promotion subject but the merge adds content" 1 fail-content-and-hygiene

new; git checkout -q -b test; c t.txt t1; git checkout -q -b other main; c o.txt o1; git checkout -q main; git merge -q --no-ff -m "octopus" test other
expect "11 octopus merge into main" 1 fail-content-and-hygiene

new; git checkout -q -b test; c t.txt t1; promote "Promote test to main"
expect "12 promotion subject is not GitHub's, warn mode" 0 pass-promoted
[[ "$LAST_OUT" == *"::warning title=drift-check promotion subject"* ]] && ok "12a warning annotation emitted" || bad "12a no warning annotation"
expect "12b same history, SUBJECT_MODE=fail" 1 fail-hygiene SUBJECT_MODE=fail

new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #3 from evil/test"
expect "13 subject names another owner, warn mode" 0 pass-promoted
expect "13b subject names another owner, SUBJECT_MODE=fail" 1 fail-hygiene SUBJECT_MODE=fail
expect "13c OWNER unset accepts any owner in fail mode" 0 pass-promoted SUBJECT_MODE=fail OWNER=

new; git checkout -q -b test; c t.txt "hotfix applied to test first"; promote "Merge pull request #4 from acme/test"
expect "14 hotfix goes to test first, then is promoted" 0 pass-promoted

new; git checkout -q -b test; c t.txt t1; git checkout -q main; printf 'x\n' > inj.txt; git add inj.txt
git commit -qm "$(printf '::error::pwned\n::set-output name=x::y\n%%0A::stop-commands::tok')"
expect "15 hostile commit subject" 1 fail-content-and-hygiene
if printf '%s\n' "$LAST_OUT" | grep -n 'pwned\|set-output\|stop-commands' | grep -v '^[0-9]*:  | ' >/dev/null; then bad "15a hostile text appears outside a prefixed line"; else ok "15a hostile text only appears behind the '  | ' prefix"; fi
if printf '%s\n' "$LAST_OUT" | grep -E '^::(error|warning|notice)' | grep -v 'title=drift-check' >/dev/null; then bad "15b unexpected workflow command"; else ok "15b only the script's own annotations start with ::"; fi

new; git checkout -q -b test; c t.txt t1; promote; git checkout -q test
SH="$T/shallow$n"; git clone -q --depth 1 "file://$W" "$SH" 2>/dev/null; (cd "$SH" && git branch -q main origin/main 2>/dev/null; git branch -q test origin/test 2>/dev/null)
out=$(cd "$SH" && env MAIN_REF=origin/main TEST_REF=origin/test bash "$CHECK" 2>&1); rc=$?
if [ "$rc" = 2 ] && [[ "$out" == *"result=error-shallow"* ]]; then ok "16 shallow clone fails closed (rc=2 error-shallow)"; else bad "16 shallow clone: rc=$rc"; printf '%s\n' "$out" | sed 's/^/        /'; fi

new; git branch test
out=$(env MAIN_REF=nope TEST_REF=test bash "$CHECK" 2>&1); rc=$?
[ "$rc" = 2 ] && ok "17 unresolvable ref fails closed (rc=2)" || bad "17 unresolvable ref: rc=$rc"

new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #1 from acme/test"
for i in 1 2 3; do git checkout -q test; c t.txt "t-more-$i"; promote "Merge pull request #$((i + 1)) from acme/test"; done
git checkout -q test; c t.txt final
expect "18 four promotions in a row with test ahead" 0 pass-promoted

new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #1 from acme/test"; git checkout -q main; c a.txt "direct after promotion"
expect "19 clean promotion followed by a direct commit" 1 fail-content-and-hygiene

# promotion-gate style: PR head checked out detached at test's tip, MAIN_REF is origin/main
new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #1 from acme/test"; git checkout -q test; c t.txt t2; git checkout -q --detach test
expect "20 promotion-gate invocation (TEST_REF=HEAD on a detached PR head)" 0 pass-promoted TEST_REF=HEAD
git checkout -q main; c a.txt "direct commit on main" ; git checkout -q --detach test
expect "20b promotion-gate invocation blocked by a direct commit on main" 1 fail-content-and-hygiene TEST_REF=HEAD

echo "== H1/N1: pull_request events evaluate the PR merge ref (refs/pull/N/merge)"

# main has a direct commit and its revert, so main's tree equals a test commit
# but main's history is not a clean promotion (Security's reproduction shape).
drifted() {
  new; git checkout -q -b test; c t.txt t1; git checkout -q main
  c a.txt "hotfix straight to main"; git revert --no-edit HEAD >/dev/null
}
# publish GitHub's test merge of <branch> into test as refs/pull/<n>/merge
mkmerge() { # pr number, branch
  git checkout -q -B "merge-$1" test
  git merge -q --no-ff "$2" -m "Merge $2 into test (test merge for PR $1)" >/dev/null 2>&1 || true
  git update-ref "refs/pull/$1/merge" "merge-$1"
}
mkrecovery() { git checkout -q -b recovery test; git merge -q --no-ff main -m "Merge main into test (recovery PR)"; }
mkfeature()  { git checkout -q -b feature test; c f.txt feat "feature work"; }

drifted; mkrecovery; mkfeature
mkmerge 7 recovery; mkmerge 8 feature
expect "21a drift, test branch only: red (push event, origin/test)" 1 fail-hygiene TEST_REF=test
expect "21b drift, recovery PR merge ref: green" 0 pass-contained TEST_REF=refs/pull/7/merge
expect "22a drift, feature PR merge ref: red" 1 fail-hygiene TEST_REF=refs/pull/8/merge

# N1: a feature PR branched before the last promotion. main = promotion of T1,
# test = T0, T1, T2. PR 10 branched from T0; PR 11 branched from the test tip.
new; git checkout -q -b test; c t.txt T0; T0=$(git rev-parse HEAD); c t.txt T1; promote "Merge pull request #1 from acme/test"
git checkout -q test; c t.txt T2
git checkout -q -b stale "$T0"; c s.txt stale "stale feature, branched before the promotion"
git checkout -q -b fresh test; c fr.txt fresh "fresh feature, branched from the test tip"
mkmerge 10 stale; mkmerge 11 fresh
expect "24a N1: stale feature PR head alone is red (the old head-based evaluation)" 1 fail-content-and-hygiene TEST_REF=stale
expect "24b N1: stale feature PR merge ref is green" 0 pass-promoted TEST_REF=refs/pull/10/merge
expect "24c N1: fresh feature PR merge ref is green" 0 pass-promoted TEST_REF=refs/pull/11/merge
expect "24d N1: push event view (origin/test) is green" 0 pass-promoted TEST_REF=test

echo "== M1: git failures must fail closed"
REALGIT=$(command -v git)
SHIM="$T/shim"; mkdir -p "$SHIM"
cat > "$SHIM/git" <<'SH'
#!/usr/bin/env bash
# fail when the arguments contain all words in SHIM_FAIL (space separated)
if [ -n "${SHIM_FAIL:-}" ]; then
  hit=1
  for w in $SHIM_FAIL; do
    found=0; for a in "$@"; do [ "$a" = "$w" ] && found=1; done
    [ "$found" = 1 ] || hit=0
  done
  [ "$hit" = 1 ] && { echo "shim: injected git failure" >&2; exit 128; }
fi
exec "$REALGIT" "$@"
SH
chmod +x "$SHIM/git"; export REALGIT

drifted
expect "M1-0 baseline, no shim: red (fail-hygiene)" 1 fail-hygiene
expect "M1-1 shim makes git rev-list --parents fail" 2 error-git PATH="$SHIM:$PATH" SHIM_FAIL="rev-list --parents"
expect "M1-2 shim makes git log fail" 2 error-git PATH="$SHIM:$PATH" SHIM_FAIL="log"
# a main-only merge commit whose second parent is on test: the ancestor test runs
new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #1 from acme/test"; git checkout -q test
expect "M1-3a baseline: green (pass-promoted)" 0 pass-promoted
expect "M1-3b same, shim makes git merge-base --is-ancestor fail" 2 error-git PATH="$SHIM:$PATH" SHIM_FAIL="merge-base --is-ancestor"
expect "M1-3c same, shim makes git rev-list --parents fail" 2 error-git PATH="$SHIM:$PATH" SHIM_FAIL="rev-list --parents"

# a promotion on main that test lacks: the Rule 2 tree comparison runs
new; git checkout -q -b test; c t.txt t1; promote "Merge pull request #1 from acme/test"; git checkout -q test; c t.txt t2
expect "M1-4 baseline promotion on main: green (pass-promoted)" 0 pass-promoted
expect "M1-5 same, shim makes git log fail (tree reads)" 2 error-git PATH="$SHIM:$PATH" SHIM_FAIL="log"

echo "== H1/N1/N3 end to end: the composite's own step scripts (step-fetch.sh, step-compare.sh)"
# Origin 1 (drifted main): merge refs for recovery PR #7 and feature PR #8
drifted; mkrecovery; mkfeature
mkmerge 7 recovery; mkmerge 8 feature
EO="$T/eo$n.git"; git clone -q --bare "$W" "$EO"
git -C "$EO" config uploadpack.allowFilter true
git -C "$EO" fetch -q "$W" "+refs/pull/7/merge:refs/pull/7/merge" "+refs/pull/8/merge:refs/pull/8/merge"
M7=$(git -C "$EO" rev-parse refs/pull/7/merge); M8=$(git -C "$EO" rev-parse refs/pull/8/merge)
ONEP=$(git -C "$EO" rev-parse refs/heads/test)   # a plain commit, 1 parent

# Origin 2 (N1 stale PR): promotion on main, stale PR #10, fresh PR #11
new; git checkout -q -b test; c t.txt T0; T0=$(git rev-parse HEAD); c t.txt T1; promote "Merge pull request #1 from acme/test"
git checkout -q test; c t.txt T2
git checkout -q -b stale "$T0"; c s.txt stale "stale feature, branched before the promotion"
git checkout -q -b fresh test; c fr.txt fresh "fresh feature, branched from the test tip"
mkmerge 10 stale; mkmerge 11 fresh
SO="$T/so$n.git"; git clone -q --bare "$W" "$SO"
git -C "$SO" config uploadpack.allowFilter true
git -C "$SO" fetch -q "$W" "+refs/pull/10/merge:refs/pull/10/merge" "+refs/pull/11/merge:refs/pull/11/merge"
M10=$(git -C "$SO" rev-parse refs/pull/10/merge); M11=$(git -C "$SO" rev-parse refs/pull/11/merge)

# extract the two run: blocks from action.yml, dedented by 8 spaces
extract() { # step name -> file
  awk -v want="    - name: $1" '
    $0 == want { inb = 1; next }
    inb && /^    - name: / { exit }
    inb && /^      run: \|$/ { inrun = 1; next }
    inrun { sub(/^        /, ""); print }
  ' "$ACT/action.yml"
}
extract "Fetch main and test commit history" > "$T/step-fetch.sh"
extract "Compare main with test" > "$T/step-compare.sh"
[ -s "$T/step-fetch.sh" ] && [ -s "$T/step-compare.sh" ] && ok "E0 extracted both step scripts from action.yml" || bad "E0 could not extract step scripts"

e2e() { # name event github_ref(e.g. refs/pull/7/merge) github_sha(merge commit) expected_rc expected_result [origin]
  local name=$1 ev=$2 prn=$3 msha=$4 erc=$5 eres=$6 org=${7:-$EO}
  local wd="$T/e2e$n-$RANDOM" fo go crc res out
  fo="$T/fo$RANDOM"; go="$T/go$RANDOM"; : > "$fo"; : > "$go"
  out=$(env ACTION_PATH="$ACT" REMOTE_URL="file://$org" WORKDIR="$wd" EVENT_NAME="$ev" GITHUB_REF_IN="$prn" PR_MERGE_SHA_IN="$msha" \
        FETCH_RETRIES=1 FETCH_SLEEP=0 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always \
        GITHUB_OUTPUT="$fo" bash "$T/step-fetch.sh" 2>&1); local frc=$?
  if [ $frc -ne 0 ]; then
    if [ "$erc" = "$frc" ]; then ok "$name (fetch step rc=$frc)"; else bad "$name: fetch step rc=$frc expected $erc"; printf '%s\n' "$out" | sed 's/^/        /'; fi
    return
  fi
  local ph; ph=$(sed -n 's/^pr_merge_fetched=//p' "$fo" | tail -1)
  out=$(env ACTION_PATH="$ACT" WORKDIR="$wd" MAIN_REF=origin/main TEST_BRANCH=test TEST_BRANCH_NAME=test OWNER=acme \
        EVENT_NAME="$ev" PR_MERGE_FETCHED="$ph" GITHUB_OUTPUT="$go" bash "$T/step-compare.sh" 2>&1); crc=$?
  res=$(printf '%s\n' "$out" | sed -n 's/^result=//p' | tail -1)
  if [ "$crc" = "$erc" ] && [ "$res" = "$eres" ]; then ok "$name (rc=$crc result=$res)"
  else bad "$name: expected rc=$erc result=$eres, got rc=$crc result=$res"; printf '%s\n' "$out" | sed 's/^/        /'; fi
}
e2e "E1 pull_request, recovery PR #7 merge ref: green" pull_request "refs/pull/7/merge" "$M7" 0 pass-contained
e2e "E2 pull_request, feature PR #8 merge ref while main drifted: red" pull_request "refs/pull/8/merge" "$M8" 1 fail-hygiene
e2e "E3 push event: origin/test, red (as before)" push "" "" 1 fail-hygiene
e2e "E4 schedule event: origin/test, red (as before)" schedule "" "" 1 fail-hygiene
e2e "E5 workflow_dispatch event: origin/test, red (as before)" workflow_dispatch "" "" 1 fail-hygiene
e2e "E6 pull_request with no PR number: fails closed" pull_request "" "" 2 ""
e2e "E7 pull_request with a non-numeric PR number: fails closed" pull_request "refs/pull/7;x/merge" "$M7" 2 ""
e2e "E8 O2: github.sha is a well-formed sha that is absent on the remote: fails closed" pull_request "refs/pull/7/merge" "0123456789abcdef0123456789abcdef01234567" 1 ""
e2e "E9 N1: pull_request, stale feature PR #10 (branched before the promotion) merge ref: green" pull_request "refs/pull/10/merge" "$M10" 0 pass-promoted "$SO"
e2e "E10 N1: pull_request, fresh feature PR #11 merge ref: green" pull_request "refs/pull/11/merge" "$M11" 0 pass-promoted "$SO"
e2e "E11 O2: github.sha names a commit with 1 parent (not a merge): fails closed" pull_request "refs/pull/7/merge" "$ONEP" 1 ""
e2e "E12 O3: github.sha empty (malformed event; a conflicting PR does not start pull_request runs): fails closed" pull_request "refs/pull/7/merge" "" 2 ""
e2e "E13 N3: event merge sha not hex: fails closed" pull_request "refs/pull/7/merge" "xyz" 2 ""

# fork PR: the merge ref is served by the base repository
FORK2="$T/fork2$n.git"; git clone -q --bare "$SO" "$FORK2"
BASE2="$T/base2$n.git"; git clone -q --bare "$SO" "$BASE2"
git -C "$BASE2" update-ref -d refs/pull/10/merge
git -C "$FORK2" fetch -q "$SO" "+refs/pull/10/merge:refs/pull/10/merge"   # bare clone does not copy refs/pull/*
git -C "$BASE2" fetch -q "$FORK2" "+refs/pull/10/merge:refs/pull/10/merge"
if git -C "$BASE2" rev-parse -q --verify refs/pull/10/merge >/dev/null && ! git -C "$BASE2" rev-parse -q --verify refs/pull/11/merge >/dev/null; then ok "E14pre fork setup: base repo serves refs/pull/10/merge for the fork PR"; else bad "E14pre fork setup wrong"; fi
e2e "E14 fork PR #10 (merge ref served by the base repo): green" pull_request "refs/pull/10/merge" "$M10" 0 pass-promoted "$BASE2"

echo "== O1/O2: fetch the PR merge commit by exact sha (github.sha); moved ref, null payload, wrong parent count"
# moved ref: the run starts with merge commit A (github.sha = A). Then test
# advances and GitHub recomputes refs/pull/20/merge to B. Fetching by sha must
# still evaluate A.
new; git checkout -q -b test; c t.txt T0; T0=$(git rev-parse HEAD); c t.txt T1; promote "Merge pull request #1 from acme/test"
git checkout -q test; c t.txt T2
git checkout -q -b stale "$T0"; c s.txt stale "stale feature"
mkmerge 20 stale
MO="$T/mo$n.git"; git clone -q --bare "$W" "$MO"; git -C "$MO" fetch -q "$W" "+refs/pull/20/merge:refs/pull/20/merge"
A=$(git -C "$MO" rev-parse refs/pull/20/merge)
git checkout -q test; c t.txt T3 "test advanced after the run started"
git checkout -q -B merge-20 test; git merge -q --no-ff stale -m "recomputed test merge for PR 20" >/dev/null 2>&1 || true
git update-ref refs/pull/20/merge merge-20
git -C "$MO" fetch -q "$W" "+refs/pull/20/merge:refs/pull/20/merge" "+refs/heads/test:refs/heads/test" "+$A:refs/keep/old-merge-A"   # keep A reachable
B=$(git -C "$MO" rev-parse refs/pull/20/merge)
[ "$A" != "$B" ] && ok "O1pre moved ref setup: refs/pull/20/merge moved from ${A:0:8} to ${B:0:8} after the run started" || bad "O1pre moved ref setup: ref did not move"
e2e "O1a moved ref: run started at A, refs/pull/20/merge now B: evaluates A, green" pull_request "refs/pull/20/merge" "$A" 0 pass-promoted "$MO"
e2e "O1b moved ref: the newer merge commit B on its own run: green" pull_request "refs/pull/20/merge" "$B" 0 pass-promoted "$MO"
# null payload: the step scripts read only github.sha and github.ref; there is no
# payload field to be null. Static check of the composite inputs, then a run.
if grep -q 'default: [$]{{ github.sha }}' "$ACT/action.yml" && ! grep -q 'merge_commit_sha\|pull_request.number' "$ACT/action.yml" "$T/step-fetch.sh"; then
  ok "O1c null payload: action.yml takes github.sha and github.ref; no pull_request.merge_commit_sha or .number anywhere"
else bad "O1c null payload: action.yml still reads a payload field"; fi
e2e "O1d null payload (opened): github.sha present, payload not used: green" pull_request "refs/pull/20/merge" "$A" 0 pass-promoted "$MO"
# github.ref shapes
e2e "O1e github.ref is the PR head ref form refs/pull/20/head: fails closed" pull_request "refs/pull/20/head" "$A" 2 ""
e2e "O1f github.ref is a branch refs/heads/test on a pull_request event: fails closed" pull_request "refs/heads/test" "$A" 2 ""
e2e "O1g github.ref with a leading zero PR number refs/pull/020/merge: fails closed" pull_request "refs/pull/020/merge" "$A" 2 ""
e2e "O1h github.ref with a trailing newline: fails closed" pull_request "refs/pull/20/merge"$'\n' "$A" 2 ""
e2e "O1i github.ref with an embedded newline: fails closed" pull_request "$(printf 'refs/pull/20/merge\nrefs/pull/21/merge')" "$A" 2 ""
# wrong parent count: 1 parent (plain commit) and 3 parents (octopus merge)
ONEP2=$(git -C "$MO" rev-parse refs/heads/test)
git checkout -q -b oct1 test; c o1.txt o1 "octopus side 1"
git checkout -q -b oct2 test; c o2.txt o2 "octopus side 2"
git checkout -q test; git merge -q --no-ff oct1 oct2 -m "octopus merge" >/dev/null 2>&1 || true
OCT=$(git rev-parse HEAD); git -C "$MO" fetch -q "$W" "+refs/heads/test:refs/heads/test"
NP=$(git -C "$MO" log -1 --format=%P "$OCT" | wc -w)
[ "$NP" = 3 ] && ok "O2pre octopus setup: commit ${OCT:0:8} has 3 parents" || bad "O2pre octopus setup: $NP parents"
e2e "O2a github.sha names a commit with 1 parent: fails closed" pull_request "refs/pull/20/merge" "$ONEP2" 1 ""
e2e "O2b github.sha names an octopus merge (3 parents): fails closed" pull_request "refs/pull/20/merge" "$OCT" 1 ""

echo "== fetch cases (treeless fetch, absent branches, errors)"
mkorigin() { # name; origin with allowFilter, main and test per $2 $3 (yes/no)
  n=$((n + 1)); O="$T/o$n.git"; git init -q --bare -b main "$O"; git -C "$O" config uploadpack.allowFilter true; git -C "$O" config uploadpack.allowAnySHA1InWant true
  local s="$T/s$n"; git init -q -b main "$s"; (cd "$s" && git config commit.gpgsign false && echo 1 > f && git add f && git commit -qm one && echo 2 >> f && git commit -qam two)
  [ "$2" = yes ] && git -C "$s" push -q "$O" main:main
  if [ "$3" = yes ]; then (cd "$s" && git checkout -q -b test && echo 3 >> f && git commit -qam three && git push -q "$O" test:test); fi
}
fetchrun() { # origin dir -> sets FOUT FRC; WD is the scratch dir
  WD="$T/wd$n"; rm -rf "$WD"
  FOUT=$(env REMOTE_URL="file://$1" WORKDIR="$WD" FETCH_RETRIES=1 FETCH_SLEEP=0 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always "${@:2}" bash "$FETCH" 2>&1); FRC=$?
}

mkorigin x yes yes; fetchrun "$O"
if [ "$FRC" = 0 ] && [[ "$FOUT" == *"present_main=true"* && "$FOUT" == *"present_test=true"* && "$FOUT" == *"skip_result="$'\n'* ]]; then ok "F1 both branches present"; else bad "F1: rc=$FRC"; printf '%s\n' "$FOUT" | sed 's/^/        /'; fi
types=$(git -C "$WD" cat-file --batch-all-objects --batch-check='%(objecttype)' | sort -u | tr '\n' ' ')
[ "$types" = "commit " ] && ok "F1a treeless: only commit objects were fetched" || bad "F1a object types: $types"
git -C "$WD" remote set-url origin "file:///nonexistent/never"
out=$(cd "$WD" && env MAIN_REF=origin/main TEST_REF=origin/test bash "$CHECK" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "F1b algorithm runs on the treeless repo with the remote unreachable (no lazy fetch needed)" || { bad "F1b rc=$rc"; printf '%s\n' "$out" | sed 's/^/        /'; }

mkorigin x yes no; fetchrun "$O"
[ "$FRC" = 0 ] && [[ "$FOUT" == *"present_test=false"* && "$FOUT" == *"skip_result=skip-no-test"* ]] && ok "F2 no test branch: skip-no-test, rc 0" || { bad "F2 rc=$FRC"; printf '%s\n' "$FOUT" | sed 's/^/        /'; }

mkorigin x no yes; fetchrun "$O"
[ "$FRC" = 0 ] && [[ "$FOUT" == *"present_main=false"* && "$FOUT" == *"skip_result=skip-no-main"* ]] && ok "F3 no main branch: skip-no-main, rc 0" || { bad "F3 rc=$FRC"; printf '%s\n' "$FOUT" | sed 's/^/        /'; }

mkorigin x no no; fetchrun "$O"
[ "$FRC" = 0 ] && [[ "$FOUT" == *"skip_result=skip-empty"* ]] && ok "F4 empty remote: skip-empty, rc 0" || { bad "F4 rc=$FRC"; printf '%s\n' "$FOUT" | sed 's/^/        /'; }

n=$((n + 1)); fetchrun "$T/does-not-exist.git"
[ "$FRC" = 1 ] && [[ "$FOUT" == *"::error title=drift-fetch ls-remote"* ]] && ok "F5 unreachable remote fails closed (rc=1), not skip" || { bad "F5 rc=$FRC"; printf '%s\n' "$FOUT" | sed 's/^/        /'; }

mkorigin x yes yes; fetchrun "$O" TOKEN=SECRETTOKEN123456
if [[ "$FOUT" == *SECRETTOKEN123456* ]]; then bad "F6 raw token appears in output"; else ok "F6 raw token never printed"; fi
[[ "$FOUT" == *"::add-mask::"* ]] && ok "F6a derived header is masked" || bad "F6a no add-mask line"

echo "== R4-H1: every yml file must parse as YAML"
# Layout: in the .github repository this script is scripts/drift-check.test.sh, so
# "$HERE/.." is the repository root. In the box draft folder it is
# dotgithub/scripts/, so "$HERE/.." is dotgithub/ and ../caller-example also exists.
# Parser: PyYAML if some python3 can import it (PYYAML=/path/to/python overrides),
# else mikefarah yq, else ruby (Psych). Hosted ubuntu runners have yq and ruby.
# If no parser is found this step fails (it never silently skips).
ROOT_A="$(cd "$HERE/.." && pwd)"
YAML_TOOL=""; YAML_BIN=""
for cand in "${PYYAML:-}" python3; do
  [ -n "$cand" ] && command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import yaml' >/dev/null 2>&1 && { YAML_TOOL=py; YAML_BIN=$cand; break; }
done
if [ -z "$YAML_TOOL" ] && command -v yq >/dev/null 2>&1 && yq --version 2>&1 | grep -q 'mikefarah/yq'; then YAML_TOOL=yq; YAML_BIN=yq; fi
if [ -z "$YAML_TOOL" ] && command -v ruby >/dev/null 2>&1 && ruby -ryaml -e 'exit 0' >/dev/null 2>&1; then YAML_TOOL=ruby; YAML_BIN=ruby; fi
yaml_parses() { # file; exit 0 when the file is valid YAML
  case "$YAML_TOOL" in
    py)   "$YAML_BIN" -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$1" ;;
    yq)   yq e '.' "$1" ;;
    ruby) ruby -ryaml -e 'Psych.parse_file(ARGV[0])' "$1" ;;
  esac
}
ymls=()
while IFS= read -r f; do ymls+=("$f"); done < <(
  {
    find "$ROOT_A/.github" -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null
    if [ -d "$ROOT_A/../caller-example" ]; then find "$ROOT_A/../caller-example" -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null; fi
  } | sort)
if [ -z "$YAML_TOOL" ]; then bad "Y0 no YAML parser found (need python3 with PyYAML, mikefarah yq, or ruby)"
elif [ "${#ymls[@]}" -eq 0 ]; then bad "Y0 no yml files found under $ROOT_A/.github"
else
  echo "YAML parser: $YAML_TOOL ($YAML_BIN)"
  for f in "${ymls[@]}"; do
    rel=${f#"$ROOT_A"/}
    if yout=$(yaml_parses "$f" 2>&1); then ok "Y YAML parses: $rel"
    else bad "Y YAML does not parse: $rel"; printf '%s\n' "$yout" | tail -3 | sed 's/^/        /'; fi
  done
  # negative control: the rev-4 broken shape (a real line break inside the bash pattern) must be rejected
  neg="$T/neg-action.yml"
  q=$(printf '\047')
  {
    printf "runs:\n  steps:\n    - run: |\n        case \"\$x\" in\n"
    printf "          *\$%s\n%s*) echo bad ;;\n        esac\n" "$q" "$q"
  } > "$neg"
  if yaml_parses "$neg" >/dev/null 2>&1; then bad "Yneg negative control parsed (parser does not catch the R4-H1 break)"
  else ok "Yneg negative control (literal newline inside the pattern) is rejected by the parser"; fi
fi

echo
echo "cases passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
