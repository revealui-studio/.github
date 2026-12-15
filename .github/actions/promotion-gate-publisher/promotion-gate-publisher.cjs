'use strict';

/**
 * promotion-gate publisher (audit R4).
 *
 * Runs from a trusted workflow (workflow_run of the caller's unprivileged
 * PR Event Relay, or push to main), never from a pull request's own tree. It
 * never checks out, builds or runs pull request code: every input comes from
 * the GitHub API. It posts a check run named exactly "promotion-gate" on the
 * head SHA of every open pull request into main that the event concerns:
 *
 *   success only when, for every open PR into main at that head SHA:
 *     - base.ref is main and the base repository is this repository
 *     - head.ref is test and the head repository is this repository (no fork)
 *     - the head SHA is the current tip of refs/heads/test
 *     - compare main...head has behind_by 0 (test contains all of main)
 *   failure otherwise, including on any API error once a PR is known.
 *
 * A relay for a PR into test (no open PR into main at that SHA) posts nothing.
 */

const CHECK_NAME = 'promotion-gate';
const BASE_BRANCH = 'main';
const HEAD_BRANCH = 'test';
const HEX = '0123456789abcdef';

function isFullSha(value) {
  if (typeof value !== 'string' || value.length !== 40) return false;
  for (const ch of value) {
    if (!HEX.includes(ch)) return false;
  }
  return true;
}

/**
 * Policy for one pull request, from API data only. Returns a list of
 * problems; empty means the PR passes.
 */
function evaluatePull(pull, facts) {
  const problems = [];
  const repoId = facts.repoId;
  if (!pull || typeof pull !== 'object') return ['pull request data is missing'];
  const base = pull.base || {};
  const head = pull.head || {};
  if (pull.state !== 'open') problems.push('pull request is not open');
  if (base.ref !== BASE_BRANCH) problems.push('base is ' + String(base.ref) + ', not ' + BASE_BRANCH);
  if (!base.repo || base.repo.id !== repoId) problems.push('base repository is not this repository');
  if (head.ref !== HEAD_BRANCH) {
    problems.push('head branch is ' + String(head.ref) + ', not ' + HEAD_BRANCH + ' (feature branches merge into test first)');
  }
  if (!head.repo || head.repo.id !== repoId) problems.push('head repository is not this repository (fork or deleted)');
  if (head.sha !== facts.headSha) problems.push('head SHA changed during evaluation');
  if (facts.testTip !== facts.headSha) {
    problems.push('head ' + facts.headSha.slice(0, 8) + ' is not the current tip of ' + HEAD_BRANCH + ' (' + String(facts.testTip).slice(0, 8) + ')');
  }
  if (facts.behindBy !== 0) {
    problems.push(HEAD_BRANCH + ' is ' + String(facts.behindBy) + ' commit(s) behind ' + BASE_BRANCH + '; backflow main into test with a merge commit (not squash)');
  }
  return problems;
}

async function listOpenMainPulls(github, owner, repo) {
  return github.paginate(github.rest.pulls.list, {
    owner,
    repo,
    state: 'open',
    base: BASE_BRANCH,
    per_page: 100,
  });
}

async function readFacts(github, owner, repo, headSha, repoId) {
  const ref = await github.rest.git.getRef({ owner, repo, ref: 'heads/' + HEAD_BRANCH });
  const testTip = ref && ref.data && ref.data.object ? ref.data.object.sha : '';
  const cmp = await github.rest.repos.compareCommitsWithBasehead({
    owner,
    repo,
    basehead: BASE_BRANCH + '...' + headSha,
    per_page: 1,
  });
  const behindBy = cmp && cmp.data && Number.isSafeInteger(cmp.data.behind_by) ? cmp.data.behind_by : -1;
  return { headSha, testTip, behindBy, repoId };
}

async function publish(github, owner, repo, headSha, conclusion, title, summary) {
  await github.rest.checks.create({
    owner,
    repo,
    name: CHECK_NAME,
    head_sha: headSha,
    status: 'completed',
    conclusion,
    output: { title, summary: summary.slice(0, 60000) },
  });
}

/** Head SHAs this event concerns. */
function headShasForEvent(context) {
  const payload = (context && context.payload) || {};
  if (context && context.eventName === 'workflow_run') {
    const wr = payload.workflow_run;
    if (!wr || wr.event !== 'pull_request') return { shas: [], note: 'relay run is not a pull_request event' };
    if (!isFullSha(wr.head_sha)) return { shas: [], note: 'relay run head SHA is not a full SHA' };
    return { shas: [wr.head_sha], note: 'relay run ' + String(wr.id) };
  }
  if (context && context.eventName === 'push') {
    if (payload.ref !== 'refs/heads/' + BASE_BRANCH) return { shas: [], note: 'push is not to ' + BASE_BRANCH };
    return { shas: null, note: 'push to ' + BASE_BRANCH + ': re-evaluate every open PR into ' + BASE_BRANCH };
  }
  return { shas: [], note: 'unsupported event ' + String(context && context.eventName) + ' (this gate never runs on pull_request)' };
}

async function run({ github, context, core }) {
  const owner = context.repo.owner;
  const repo = context.repo.repo;
  const repository = (context.payload && context.payload.repository) || {};
  const repoId = repository.id;
  if (!Number.isSafeInteger(repoId) || repoId <= 0) {
    core.setFailed('repository id is missing from the event; nothing posted');
    return { posted: [] };
  }
  const { shas, note } = headShasForEvent(context);
  core.info('promotion-gate publisher: ' + note);
  if (Array.isArray(shas) && shas.length === 0) return { posted: [] };

  const pulls = await listOpenMainPulls(github, owner, repo);
  const bySha = new Map();
  for (const pull of pulls) {
    const sha = pull && pull.head ? pull.head.sha : '';
    if (!isFullSha(sha)) continue;
    if (Array.isArray(shas) && !shas.includes(sha)) continue;
    if (!bySha.has(sha)) bySha.set(sha, []);
    bySha.get(sha).push(pull);
  }
  if (bySha.size === 0) {
    core.info('no open pull request into ' + BASE_BRANCH + ' at this head; nothing posted');
    return { posted: [] };
  }

  const posted = [];
  for (const [headSha, group] of bySha) {
    let conclusion = 'failure';
    let title = 'promotion-gate failed';
    const lines = [];
    try {
      const facts = await readFacts(github, owner, repo, headSha, repoId);
      let ok = true;
      for (const pull of group) {
        const problems = evaluatePull(pull, facts);
        if (problems.length === 0) {
          lines.push('PR #' + String(pull.number) + ': ok (test at ' + headSha.slice(0, 8) + ', contains all of main)');
        } else {
          ok = false;
          for (const problem of problems) lines.push('PR #' + String(pull.number) + ': ' + problem);
        }
      }
      if (ok) {
        conclusion = 'success';
        title = 'test promotes cleanly into main';
      }
    } catch (err) {
      lines.push('API error, failing closed: ' + (err && err.message ? err.message : String(err)));
    }
    await publish(github, owner, repo, headSha, conclusion, title, lines.join('\n'));
    core.info(CHECK_NAME + ' ' + conclusion + ' on ' + headSha + '\n' + lines.join('\n'));
    posted.push({ headSha, conclusion, lines });
  }
  return { posted };
}

module.exports = {
  CHECK_NAME,
  evaluatePull,
  headShasForEvent,
  isFullSha,
  run,
};
