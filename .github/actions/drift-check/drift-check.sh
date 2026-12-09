#!/usr/bin/env bash
# drift-check.sh: content-match drift check between main and test.
#
# Replaces the history rule "test must contain main" (backflow) with two
# content rules that do not need main's promotion merge commits to flow back
# into test:
#
#   Rule 1 (content match): the tree of main's tip equals the tree of some
#     commit reachable from test. main never holds content that test has not
#     held.
#   Rule 2 (promotion hygiene): every commit that is on main and not on test is
#     a promotion merge commit: exactly two parents, the second parent is on
#     test, and the merge tree equals the tree of that test commit (the merge
#     added no content of its own). A direct commit, a squash, a rebase, an
#     octopus merge, or a merge from any other branch fails.
#
# Reads only git objects (commits). Needs no trees or blobs, no token, no
# network. Run it inside a clone that has MAIN_REF and TEST_REF with full
# commit history (a treeless fetch is enough).
#
# Env:
#   MAIN_REF          default origin/main
#   TEST_REF          default origin/test. On pull_request events the caller
#                     sets this to the PR merge commit (github.sha, GitHub's
#                     test merge of the PR into its base), so the check answers
#                     "would test contain main's content after this PR merged".
#                     On push, schedule and dispatch it is origin/test.
#   TEST_LABEL        default: "PR merge" when TEST_REF is refs/remotes/origin/drift-pr-merge, else "test"
#   SUBJECT_MODE      warn (default) or fail: what to do when a promotion merge
#                     subject is not "Merge pull request #N from <OWNER>/test"
#   OWNER             repository owner login for the subject check; empty means any owner
#   TEST_BRANCH_NAME  default test (used only for the subject check)
#   MAX_LIST          default 20: how many main-only commits to print
#
# Exit: 0 pass, 1 drift or hygiene failure, 2 usage or infrastructure error
# (unresolvable ref, shallow clone). Never fails open on an error.
set -euo pipefail

MAIN_REF=${MAIN_REF:-origin/main}
TEST_REF=${TEST_REF:-origin/test}
SUBJECT_MODE=${SUBJECT_MODE:-warn}
OWNER=${OWNER:-}
TEST_BRANCH_NAME=${TEST_BRANCH_NAME:-test}
MAX_LIST=${MAX_LIST:-20}
if [ -z "${TEST_LABEL:-}" ]; then
  if [ "$TEST_REF" = "refs/remotes/origin/drift-pr-merge" ]; then TEST_LABEL="PR merge"
  else TEST_LABEL="test"; fi
fi

case "$SUBJECT_MODE" in warn|fail) ;; *) echo "::error title=drift-check usage::SUBJECT_MODE must be warn or fail"; exit 2 ;; esac
case "$MAX_LIST" in ''|*[!0-9]*) echo "::error title=drift-check usage::MAX_LIST must be a number"; exit 2 ;; esac

# Anything that came from git (subjects, names) is untrusted. Strip control
# characters and always print it behind a fixed prefix so a line can never
# start with "::" and be read as a workflow command.
safe() { printf '%s' "$1" | LC_ALL=C tr -d '\000-\010\013-\037\177'; }
line() { printf '  | %s\n' "$(safe "$1")"; }

emit() { # key value -> stdout and GITHUB_OUTPUT
  printf '%s=%s\n' "$1" "$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; fi
}
summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; fi; }

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "::error title=drift-check usage::not inside a git repository"; exit 2
fi
if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  echo "::error title=drift-check shallow clone::history is shallow, so the check cannot tell what is on test. Fetch full commit history (fetch-depth 0, or a treeless fetch)."
  emit result error-shallow; exit 2
fi

main_sha=$(git rev-parse --verify --quiet "$MAIN_REF^{commit}" || true)
test_sha=$(git rev-parse --verify --quiet "$TEST_REF^{commit}" || true)
if [ -z "$main_sha" ] || [ -z "$test_sha" ]; then
  echo "::error title=drift-check ref missing::cannot resolve both refs (main ref resolves: $([ -n "$main_sha" ] && echo yes || echo no); test ref resolves: $([ -n "$test_sha" ] && echo yes || echo no)). A repo with no main or no test is skipped before this script runs, so a missing ref here is an error."
  emit result error-ref; exit 2
fi

# Fail closed: a git error here exits 2 with result=error-git. Without this,
# two failing command substitutions compare equal ("" = "") and pass.
die_git() { echo "::error title=drift-check git error::$1"; emit result error-git; exit 2; }
is_oid() { [[ $1 =~ ^[0-9a-f]{40}$ || $1 =~ ^[0-9a-f]{64}$ ]]; }

# Read a commit's tree id from the commit object. Do not use rev-parse
# "<commit>^{tree}": in a treeless clone it tries to fetch the tree from the remote.
tree_of() { # $1 = commit; prints its tree id; returns non-zero on a git error or a malformed id
  local t
  t=$(git log -1 --format=%T "$1") || return 1
  is_oid "$t" || return 1
  printf '%s\n' "$t"
}

main_tree=$(tree_of "$main_sha") || die_git "could not read the tree of main's tip"
test_tree=$(tree_of "$test_sha") || die_git "could not read the tree of the test-side tip"
emit main_sha "$main_sha"
emit test_sha "$test_sha"
emit main_tree "$main_tree"

# Commits on main that are not on test (normally empty, or the promotion merges
# made since test last absorbed main). Format: sha parent1 parent2 ...
# Capture the output in an assignment so a git failure trips set -e (a process
# substitution does not). An empty output with exit 0 is the normal "no
# main-only commits" case.
if ! only_raw=$(git rev-list --parents "$test_sha..$main_sha"); then
  die_git "git rev-list --parents failed"
fi
only=()
[ -z "$only_raw" ] || mapfile -t only <<<"$only_raw"
emit main_only_count "${#only[@]}"

# ---- Rule 1: content match ---------------------------------------------------
if ! hist_raw=$(git log --format='%H %T' "$test_sha"); then
  die_git "git log over the test-side history failed"
fi
match=$(printf '%s\n' "$hist_raw" | awk -v t="$main_tree" 'NF { n++ } $2 == t && m == "" { m = $1 } END { print m }')
emit matching_test_commit "$match"

# ---- Rule 2: promotion hygiene ----------------------------------------------
viol=()
warns=()
shopt -s nocasematch
if [ -n "$OWNER" ]; then owner_re=$OWNER; else owner_re='[^/]+'; fi
subject_re="^Merge pull request #[0-9]+ from ${owner_re}/${TEST_BRANCH_NAME}\$"
for entry in "${only[@]}"; do
  read -r -a parts <<<"$entry"
  sha=${parts[0]}
  np=$(( ${#parts[@]} - 1 ))
  short=${sha:0:8}
  if [ "$np" -ne 2 ]; then
    viol+=("$short has $np parent(s): not a two-parent promotion merge (direct commit, squash, rebase or octopus merge)")
    continue
  fi
  p2=${parts[2]}
  anc=0
  git merge-base --is-ancestor "$p2" "$test_sha" || anc=$?
  if [ "$anc" -eq 1 ]; then
    viol+=("$short second parent ${p2:0:8} is not on the test side: merged from a branch other than test")
    continue
  elif [ "$anc" -ne 0 ]; then
    die_git "git merge-base --is-ancestor failed (rc=$anc) for $short"
  fi
  merge_tree=$(tree_of "$sha") || die_git "could not read the tree of main-only commit $short"
  parent_tree=$(tree_of "$p2") || die_git "could not read the tree of the test parent of $short"
  if [ "$merge_tree" != "$parent_tree" ]; then
    viol+=("$short merge tree differs from its test parent ${p2:0:8}: the merge added or changed content")
  fi
  subj=$(git log -1 --format=%s "$sha") || die_git "could not read the subject of $short"
  if ! [[ $subj =~ $subject_re ]]; then
    if [ "$SUBJECT_MODE" = fail ]; then
      viol+=("$short subject is not 'Merge pull request #N from ${OWNER:-<owner>}/${TEST_BRANCH_NAME}'")
    else
      warns+=("$short subject is not 'Merge pull request #N from ${OWNER:-<owner>}/${TEST_BRANCH_NAME}'")
    fi
  fi
done
shopt -u nocasematch

# ---- Report ------------------------------------------------------------------
echo "main  ${main_sha:0:12} tree ${main_tree:0:12}"
printf '%-8s %s tree %s\n' "$TEST_LABEL" "${test_sha:0:12}" "${test_tree:0:12}"
echo "commits on main and not on test: ${#only[@]}"
if [ "${#only[@]}" -gt 0 ]; then
  n=0
  for entry in "${only[@]}"; do
    n=$((n + 1)); [ "$n" -gt "$MAX_LIST" ] && { line "... $(( ${#only[@]} - MAX_LIST )) more"; break; }
    sha=${entry%% *}
    line "$(git log -1 --format='%h parents=%p | %s' "$sha")"
  done
fi
for w in "${warns[@]+"${warns[@]}"}"; do echo "::warning title=drift-check promotion subject::$(printf '%s' "$w" | cut -d' ' -f1) has a merge subject that is not the usual GitHub promotion subject (not a failure in warn mode)"; done

fail=0
if [ -z "$match" ]; then
  fail=1
  echo "::error title=drift-check content drift::the tree of main's tip matches no commit on test. main holds content that test has never held."
fi
if [ "${#viol[@]}" -gt 0 ]; then
  fail=1
  echo "::error title=drift-check promotion hygiene::${#viol[@]} commit(s) on main and not on test are not clean promotion merges."
  for v in "${viol[@]}"; do line "$v"; done
fi

if [ "$fail" -eq 0 ]; then
  if [ "${#only[@]}" -eq 0 ]; then res=pass-contained; else res=pass-promoted; fi
  emit result "$res"
  echo "drift-check OK ($res): main's content equals test commit ${match:0:12}."
  summary "drift-check OK ($res): main ${main_sha:0:12} equals test commit ${match:0:12}; ${#only[@]} promotion merge(s) on main not yet on test."
  exit 0
fi

if [ -z "$match" ] && [ "${#viol[@]}" -eq 0 ]; then res=fail-content
elif [ -n "$match" ]; then res=fail-hygiene
else res=fail-content-and-hygiene; fi
emit result "$res"
cat <<'MSG'
Recovery (owner action, never an auto-merge): open a pull request into test that
merges main into test with a merge commit, review it, and merge it by hand in the
web UI. Once test contains main, this check passes again. Do not promote test to
main while this check is red.
MSG
summary "drift-check FAILED ($res): main ${main_sha:0:12}, test ${test_sha:0:12}. Merge main into test by pull request, by hand, then re-run this check."
exit 1
