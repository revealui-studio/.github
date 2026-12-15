'use strict';

const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { CHECK_NAME, evaluatePull, headShasForEvent, run } = require('./promotion-gate-publisher.cjs');

const REPO_ID = 1001;
const FORK_ID = 2002;
const SHA = 'a'.repeat(40);
const OTHER = 'b'.repeat(40);

function pull(overrides) {
  const base = {
    number: 7,
    state: 'open',
    base: { ref: 'main', repo: { id: REPO_ID } },
    head: { ref: 'test', sha: SHA, repo: { id: REPO_ID } },
  };
  const out = { ...base, ...overrides };
  if (overrides && overrides.head) out.head = { ...base.head, ...overrides.head };
  if (overrides && overrides.base) out.base = { ...base.base, ...overrides.base };
  return out;
}

function fakeGithub(world) {
  const created = [];
  const calls = [];
  const github = {
    paginate: async (fn, params) => {
      calls.push(['paginate', params]);
      if (world.listError) throw new Error(world.listError);
      return world.pulls.filter((p) => p.state === params.state && p.base.ref === params.base);
    },
    rest: {
      pulls: { list: 'pulls.list' },
      git: {
        getRef: async (params) => {
          calls.push(['getRef', params]);
          if (world.refError) throw new Error(world.refError);
          return { data: { object: { sha: world.testTip } } };
        },
      },
      repos: {
        compareCommitsWithBasehead: async (params) => {
          calls.push(['compare', params]);
          if (world.compareError) throw new Error(world.compareError);
          return { data: { behind_by: world.behindBy, ahead_by: 3, status: 'ahead' } };
        },
      },
      checks: {
        create: async (params) => {
          created.push(params);
          return { data: { id: created.length } };
        },
      },
    },
  };
  return { github, created, calls };
}

function ctx(eventName, payload) {
  return {
    eventName,
    repo: { owner: 'revealui-studio', repo: 'leak-scan-canary' },
    payload: { repository: { id: REPO_ID }, ...payload },
  };
}

function relay(headSha, extra) {
  return ctx('workflow_run', { workflow_run: { id: 99, event: 'pull_request', head_sha: headSha, ...(extra || {}) } });
}

const core = { info() {}, setFailed(message) { core.failed = message; } };

async function go(world, context) {
  const fake = fakeGithub(world);
  const result = await run({ github: fake.github, context, core });
  return { ...fake, result };
}

const green = () => ({ pulls: [pull()], testTip: SHA, behindBy: 0 });

describe('promotion-gate publisher', () => {
  it('posts success for test at its tip, same repo, containing all of main', async () => {
    const { created } = await go(green(), relay(SHA));
    assert.equal(created.length, 1);
    assert.equal(created[0].name, CHECK_NAME);
    assert.equal(created[0].head_sha, SHA);
    assert.equal(created[0].conclusion, 'success');
  });

  it('stays red for a non-test branch PR that edits the gate (leak-scan-canary proof case)', async () => {
    // The PR's own workflow edits never run here; only its API data is read.
    const world = { pulls: [pull({ head: { ref: 'canary/edit-gate' } })], testTip: OTHER, behindBy: 0 };
    const { created } = await go(world, relay(SHA));
    assert.equal(created.length, 1);
    assert.equal(created[0].conclusion, 'failure');
    assert.ok(created[0].output.summary.includes('canary/edit-gate'));
  });

  it('fails a fork PR whose branch is named test', async () => {
    const world = { pulls: [pull({ head: { repo: { id: FORK_ID } } })], testTip: SHA, behindBy: 0 };
    const { created } = await go(world, relay(SHA));
    assert.equal(created[0].conclusion, 'failure');
    assert.ok(created[0].output.summary.includes('fork'));
  });

  it('fails a PR whose head repository was deleted', async () => {
    const world = { pulls: [pull({ head: { repo: null } })], testTip: SHA, behindBy: 0 };
    const { created } = await go(world, relay(SHA));
    assert.equal(created[0].conclusion, 'failure');
  });

  it('fails when test is behind main', async () => {
    const world = { ...green(), behindBy: 2 };
    const { created } = await go(world, relay(SHA));
    assert.equal(created[0].conclusion, 'failure');
    assert.ok(created[0].output.summary.includes('behind'));
  });

  it('fails when the head is not the current tip of test', async () => {
    const world = { ...green(), testTip: OTHER };
    const { created } = await go(world, relay(SHA));
    assert.equal(created[0].conclusion, 'failure');
    assert.ok(created[0].output.summary.includes('current tip'));
  });

  it('fails every PR at a head SHA when any one of them is not from test', async () => {
    const world = { ...green(), pulls: [pull(), pull({ number: 8, head: { ref: 'evil' } })] };
    const { created } = await go(world, relay(SHA));
    assert.equal(created.length, 1);
    assert.equal(created[0].conclusion, 'failure');
  });

  it('posts nothing for a relay from a PR into test', async () => {
    const world = { ...green(), pulls: [pull({ base: { ref: 'test' } })] };
    const { created } = await go(world, relay(SHA));
    assert.equal(created.length, 0);
  });

  it('posts nothing for a relay whose head has no open PR into main', async () => {
    const { created } = await go(green(), relay(OTHER));
    assert.equal(created.length, 0);
  });

  it('fails closed on a compare or ref API error once a PR is known', async () => {
    for (const key of ['compareError', 'refError']) {
      const world = { ...green(), [key]: 'HTTP 502' };
      const { created } = await go(world, relay(SHA));
      assert.equal(created.length, 1, key);
      assert.equal(created[0].conclusion, 'failure', key);
      assert.ok(created[0].output.summary.includes('failing closed'), key);
    }
  });

  it('throws (job fails, check stays missing) when listing PRs fails', async () => {
    const fake = fakeGithub({ ...green(), listError: 'HTTP 500' });
    await assert.rejects(run({ github: fake.github, context: relay(SHA), core }));
    assert.equal(fake.created.length, 0);
  });

  it('re-evaluates every open PR into main on push to main', async () => {
    const world = { ...green(), behindBy: 1 };
    const { created } = await go(world, ctx('push', { ref: 'refs/heads/main' }));
    assert.equal(created.length, 1);
    assert.equal(created[0].conclusion, 'failure');
  });

  it('ignores pull_request events, pushes to other branches and odd relay runs', async () => {
    for (const context of [
      ctx('pull_request', { pull_request: pull() }),
      ctx('pull_request_target', { pull_request: pull() }),
      ctx('push', { ref: 'refs/heads/test' }),
      relay('not-a-sha'),
      ctx('workflow_run', { workflow_run: { id: 1, event: 'push', head_sha: SHA } }),
    ]) {
      const { created, calls } = await go(green(), context);
      assert.equal(created.length, 0);
      assert.equal(calls.length, 0);
    }
  });

  it('fails when the event has no repository id', async () => {
    const context = relay(SHA);
    context.payload.repository = {};
    const { created } = await go(green(), context);
    assert.equal(created.length, 0);
    assert.ok(core.failed);
  });

  it('never reads pull request contents or checks out code', async () => {
    const { calls } = await go(green(), relay(SHA));
    const kinds = calls.map((c) => c[0]).sort();
    assert.deepEqual(kinds, ['compare', 'getRef', 'paginate']);
  });
});

describe('evaluatePull and headShasForEvent', () => {
  it('passes the clean case and lists each problem otherwise', () => {
    const facts = { headSha: SHA, testTip: SHA, behindBy: 0, repoId: REPO_ID };
    assert.deepEqual(evaluatePull(pull(), facts), []);
    const bad = evaluatePull(pull({ head: { ref: 'x', repo: { id: FORK_ID } }, base: { ref: 'test' } }), { ...facts, behindBy: 1, testTip: OTHER });
    assert.ok(bad.length >= 4);
  });

  it('reads the relay head SHA only from workflow_run pull_request events', () => {
    assert.deepEqual(headShasForEvent(relay(SHA)).shas, [SHA]);
    assert.deepEqual(headShasForEvent(ctx('push', { ref: 'refs/heads/main' })).shas, null);
    assert.deepEqual(headShasForEvent(ctx('pull_request', {})).shas, []);
  });
});
