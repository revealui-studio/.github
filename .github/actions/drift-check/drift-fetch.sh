#!/usr/bin/env bash
# drift-fetch.sh: fetch main and test commit history (no trees, no blobs) into a
# fresh scratch repository, and report which of the two branches exist.
#
# A branch that is absent on the remote is reported, not treated as an error
# (a fresh repo has no test, or no main, and there is nothing to compare). Any
# other failure (network, auth, server error) exits 1: the caller must fail
# the check rather than pass it.
#
# Env:
#   REMOTE_URL     required, for example https://github.com/OWNER/REPO.git
#   WORKDIR        required, an empty or absent directory to create the scratch repo in
#   TOKEN          optional token with contents: read; sent as an HTTP header, never printed
#   MAIN_BRANCH    default main
#   TEST_BRANCH    default test
#   FETCH_RETRIES  default 3
#   FETCH_SLEEP    default 5 (seconds, multiplied by the attempt number)
#   PR_NUMBER      optional, digits only, read by the composite from github.ref
#                  (refs/pull/N/merge) on pull_request events. Used only to
#                  select the pull_request path and for log lines.
#   EXPECTED_PR_MERGE_SHA  required when PR_NUMBER is set: github.sha, which on
#                  a pull_request run is the PR's last merge commit (GitHub's
#                  test merge of the PR into its base). It is fetched by exact
#                  sha into refs/remotes/origin/drift-pr-merge, so a later move
#                  of refs/pull/N/merge does not change what is evaluated. The
#                  commit must have exactly two parents. Any failure is an
#                  error (exit 1 or 2), never a fallback to the PR head or to
#                  origin/test. No webhook payload field is read.
# Outputs (stdout and GITHUB_OUTPUT): present_main, present_test, workdir, skip_result
# (skip-empty, skip-no-main, skip-no-test, or empty when both branches exist),
# pr_merge_fetched (true or false), pr_merge_sha (empty when not fetched)
set -euo pipefail

: "${REMOTE_URL:?REMOTE_URL is required}"
: "${WORKDIR:?WORKDIR is required}"
MAIN_BRANCH=${MAIN_BRANCH:-main}
TEST_BRANCH=${TEST_BRANCH:-test}
RETRIES=${FETCH_RETRIES:-3}
SLEEP=${FETCH_SLEEP:-5}

emit() {
  printf '%s=%s\n' "$1" "$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; fi
}

# Auth through environment config (not argv), scoped to this one URL.
git_auth() {
  if [ -n "${TOKEN:-}" ]; then
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="http.${REMOTE_URL}.extraheader" \
    GIT_CONFIG_VALUE_0="Authorization: basic ${AUTH_B64}" \
    GIT_TERMINAL_PROMPT=0 git "$@"
  else
    GIT_TERMINAL_PROMPT=0 git "$@"
  fi
}
AUTH_B64=""
if [ -n "${TOKEN:-}" ]; then
  AUTH_B64=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
  echo "::add-mask::${AUTH_B64}"
fi

mkdir -p "$WORKDIR"
if [ -n "$(ls -A "$WORKDIR" 2>/dev/null)" ]; then
  echo "::error title=drift-fetch::WORKDIR is not empty"; exit 2
fi
git init -q "$WORKDIR"
cd "$WORKDIR"
git remote add origin "$REMOTE_URL"

present() { # $1 = branch; prints yes or no; exit 1 on an infrastructure error
  local attempt rc
  for attempt in $(seq 1 "$RETRIES"); do
    rc=0
    git_auth ls-remote --exit-code --heads origin "refs/heads/$1" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) echo yes; return 0 ;;
      2) echo no; return 0 ;;
    esac
    [ "$attempt" -lt "$RETRIES" ] && sleep "$((attempt * SLEEP))"
  done
  echo "::error title=drift-fetch ls-remote::could not query the remote for branch '$1' (rc=$rc). Failing instead of reporting the branch as absent." >&2
  return 1
}

pm=$(present "$MAIN_BRANCH")
pt=$(present "$TEST_BRANCH")
emit present_main "$([ "$pm" = yes ] && echo true || echo false)"
emit present_test "$([ "$pt" = yes ] && echo true || echo false)"
emit workdir "$WORKDIR"
if [ "$pm" = no ] && [ "$pt" = no ]; then emit skip_result skip-empty
elif [ "$pm" = no ]; then emit skip_result skip-no-main
elif [ "$pt" = no ]; then emit skip_result skip-no-test
else emit skip_result ""; fi

specs=()
[ "$pm" = yes ] && specs+=("+refs/heads/${MAIN_BRANCH}:refs/remotes/origin/${MAIN_BRANCH}")
[ "$pt" = yes ] && specs+=("+refs/heads/${TEST_BRANCH}:refs/remotes/origin/${TEST_BRANCH}")
if [ "${#specs[@]}" -eq 0 ]; then
  echo "neither $MAIN_BRANCH nor $TEST_BRANCH exists on the remote: nothing to fetch"
else

ok=0
for attempt in $(seq 1 "$RETRIES"); do
  if git_auth fetch -q --no-tags --filter=tree:0 origin "${specs[@]}"; then ok=1; break; fi
  echo "::warning title=drift-fetch::fetch attempt $attempt/$RETRIES failed"
  [ "$attempt" -lt "$RETRIES" ] && sleep "$((attempt * SLEEP))"
done
if [ "$ok" -ne 1 ]; then
  echo "::error title=drift-fetch::could not fetch $MAIN_BRANCH and $TEST_BRANCH after $RETRIES attempts"; exit 1
fi
[ "$pm" = yes ] && git rev-parse --verify -q "refs/remotes/origin/${MAIN_BRANCH}^{commit}" >/dev/null
[ "$pt" = yes ] && git rev-parse --verify -q "refs/remotes/origin/${TEST_BRANCH}^{commit}" >/dev/null
echo "fetched commit history for: $([ "$pm" = yes ] && echo "$MAIN_BRANCH ")$([ "$pt" = yes ] && echo "$TEST_BRANCH")"
fi

# ---- optional: the pull request merge commit (pull_request events) ------------
# On pull_request events the composite sets PR_NUMBER (from github.ref) and
# EXPECTED_PR_MERGE_SHA (github.sha). The merge commit is GitHub's test merge
# of the PR into its base branch (what test would be after the merge), so a PR
# branched before the last promotion is not turned red. It is fetched by exact
# sha, on its own. If the sha is empty or malformed the script exits 2; if the
# commit cannot be fetched, is not the expected commit, or does not have
# exactly two parents, it exits 1. There is no fallback to the PR head and
# none to origin/test.
PR_NUMBER=${PR_NUMBER:-}
if [ -z "$PR_NUMBER" ]; then
  emit pr_merge_fetched false
  emit pr_merge_sha ""
  exit 0
fi
case "$PR_NUMBER" in
  *[!0-9]*|0*) echo "::error title=drift-fetch usage::PR_NUMBER must be a positive integer"; exit 2 ;;
esac
EXPECTED_PR_MERGE_SHA=${EXPECTED_PR_MERGE_SHA:-}
case "$EXPECTED_PR_MERGE_SHA" in
  '') echo "::error title=drift-fetch::no merge commit sha (github.sha) on the pull_request event: malformed event. Failing closed; no fallback to the PR head or to origin/test."; exit 2 ;;
  *[!0-9a-f]*) echo "::error title=drift-fetch usage::EXPECTED_PR_MERGE_SHA is not a lowercase hex sha"; exit 2 ;;
esac
if [ "${#EXPECTED_PR_MERGE_SHA}" -ne 40 ] && [ "${#EXPECTED_PR_MERGE_SHA}" -ne 64 ]; then
  echo "::error title=drift-fetch usage::EXPECTED_PR_MERGE_SHA has an unexpected length"; exit 2
fi

ok=0
for attempt in $(seq 1 "$RETRIES"); do
  if git_auth fetch -q --no-tags --filter=tree:0 origin "+${EXPECTED_PR_MERGE_SHA}:refs/remotes/origin/drift-pr-merge"; then ok=1; break; fi
  echo "::warning title=drift-fetch::PR merge commit fetch attempt $attempt/$RETRIES failed"
  [ "$attempt" -lt "$RETRIES" ] && sleep "$((attempt * SLEEP))"
done
if [ "$ok" -ne 1 ]; then
  echo "::error title=drift-fetch::could not fetch the PR merge commit ${EXPECTED_PR_MERGE_SHA:0:12} of #${PR_NUMBER} by sha after $RETRIES attempts. Failing closed; no fallback to the PR head or to origin/test. If this is a re-run of an old run, GitHub may no longer serve that merge commit; start a new workflow run (push or close and reopen the PR). A re-run keeps the same github.sha."
  exit 1
fi
pr_merge_sha=$(git rev-parse --verify -q "refs/remotes/origin/drift-pr-merge^{commit}") || {
  echo "::error title=drift-fetch::the PR merge commit of #${PR_NUMBER} was fetched but does not resolve to a commit"; exit 1; }
if [ "$pr_merge_sha" != "$EXPECTED_PR_MERGE_SHA" ]; then
  echo "::error title=drift-fetch::fetched object is ${pr_merge_sha:0:12}, not the expected PR merge commit ${EXPECTED_PR_MERGE_SHA:0:12}. Failing closed."
  exit 1
fi
parents=$(git log -1 --format=%P "$pr_merge_sha") || {
  echo "::error title=drift-fetch::could not read the parents of the PR merge commit ${pr_merge_sha:0:12}"; exit 2; }
# shellcheck disable=SC2086 # parents are hex object ids separated by spaces
set -- $parents
nparents=$#
if [ "$nparents" -ne 2 ]; then
  echo "::error title=drift-fetch::PR merge commit ${pr_merge_sha:0:12} of #${PR_NUMBER} has $nparents parent(s), expected exactly 2 (base tip and PR head). Failing closed."
  exit 1
fi
emit pr_merge_fetched true
emit pr_merge_sha "$pr_merge_sha"
echo "fetched PR merge commit of #${PR_NUMBER} by sha: ${pr_merge_sha:0:12} (2 parents)"
