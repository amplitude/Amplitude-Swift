import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { prepare, publish, ready, verify } from "./github.mjs";

const SOURCE = "a".repeat(40);
const TREE = "b".repeat(40);
const WORKFLOW = "c".repeat(40);
const MERGE = "d".repeat(40);
const HEAD = "e".repeat(40);
const BRANCH = `sdk-publisher/v1.20.4/${SOURCE.slice(0, 12)}`;
const repo = "/repos/amplitude/Amplitude-Swift";
const runs = "/repos/amplitude/sdk-publisher/actions/runs";
const zips = { "AmplitudeSwift.xcframework.zip": "uikit zip", "AmplitudeSwiftNoUIKit.xcframework.zip": "no uikit zip" };
const digest = (data) => createHash("sha256").update(data).digest("hex");
const assets = Object.entries(zips).map(([name, data]) => ({ name, sha256: digest(data) }));
const draft = {
  schemaVersion: 1,
  repositoryId: 558997893,
  sourceSha: SOURCE,
  prepareWorkflowSha: WORKFLOW,
  lane: "main",
  preparedTreeSha: TREE,
  version: "1.20.4",
  tag: "v1.20.4",
  releaseType: "patch",
  notes: "## 1.20.4\n\n### Bug Fixes\n\n* a fix\n",
  files: ["CHANGELOG.md", "Sources/Amplitude/Constants.swift"],
};
const plan = { ...draft, releasePr: 512, assets };
const runLink = (runId) => `https://github.com/amplitude/sdk-publisher/actions/runs/${runId}`;

async function directories(t) {
  const root = await mkdtemp(join(tmpdir(), "github-test-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const draftDir = join(root, "draft");
  const assetsDir = join(root, "assets");
  await mkdir(join(draftDir, "Sources/Amplitude"), { recursive: true });
  await mkdir(assetsDir);
  await writeFile(join(draftDir, "plan.json"), JSON.stringify(draft));
  await writeFile(join(draftDir, "CHANGELOG.md"), "changelog");
  await writeFile(join(draftDir, "Sources/Amplitude/Constants.swift"), "constants");
  await writeFile(join(assetsDir, "assets.json"), JSON.stringify(assets));
  for (const [name, data] of Object.entries(zips)) await writeFile(join(assetsDir, name), data);
  return { draftDir, assetsDir };
}

// An in-memory GitHub with just the endpoints the release scripts use.
function fakeGitHub() {
  let next = 0;
  const id = () => (++next).toString(16).padStart(40, "0");
  const state = {
    main: SOURCE,
    protected: true,
    builtTree: TREE,
    refs: new Map(),
    commits: new Map([[SOURCE, { sha: SOURCE, tree: { sha: "f".repeat(40) }, parents: [] }]]),
    pulls: [],
    releases: [],
    runs: new Map(),
    attempts: new Map(),
    checks: new Map(),
    workflowRuns: [],
    writes: [],
  };
  const pull = (number) => state.pulls.find((pr) => pr.number === Number(number));
  const release = (releaseId) => state.releases.find((item) => item.id === Number(releaseId));
  const routes = [
    ["GET", /^\/repos\/amplitude\/Amplitude-Swift\/git\/ref\/heads\/main$/, () => ({ object: { sha: state.main, type: "commit" } })],
    ["GET", /\/git\/ref\/(.+)$/, ([ref]) => state.refs.get(ref) && { ref: `refs/${ref}`, object: state.refs.get(ref) }],
    ["GET", /\/git\/commits\/(\w+)$/, ([sha]) => state.commits.get(sha)],
    ["POST", /\/git\/blobs$/, () => ({ sha: id() })],
    ["POST", /\/git\/trees$/, () => ({ sha: state.builtTree })],
    ["POST", /\/git\/commits$/, (_, body) => {
      const commit = { sha: id(), tree: { sha: body.tree }, parents: body.parents.map((sha) => ({ sha })) };
      state.commits.set(commit.sha, commit);
      return commit;
    }],
    ["POST", /\/git\/refs$/, (_, body) => {
      const ref = body.ref.replace(/^refs\//, "");
      if (state.refs.has(ref)) throw new Error("HTTP 422: Reference already exists");
      state.refs.set(ref, { sha: body.sha, type: "commit" });
      return { ref: body.ref };
    }],
    ["GET", /\/pulls\?state=open&head=amplitude:(.+)$/, ([head]) =>
      state.pulls.filter((pr) => pr.state === "open" && pr.head.ref === decodeURIComponent(head))],
    ["POST", /\/pulls$/, (_, body) => {
      const head = { ref: body.head, sha: state.refs.get(`heads/${body.head}`).sha, repo: { id: 558997893 } };
      const number = 512 + state.pulls.length;
      const pr = {
        number, node_id: `PR_${number}`, state: "open", draft: body.draft ?? false, title: body.title, body: body.body, head,
        base: { ref: body.base, repo: { id: 558997893 } },
      };
      state.pulls.push(pr);
      return pr;
    }],
    ["PATCH", /\/pulls\/(\d+)$/, ([number], body) => Object.assign(pull(number), body)],
    ["GET", /\/pulls\/(\d+)$/, ([number]) => pull(number)],
    ["POST", /^\/graphql$/, (_, body) => {
      const pr = state.pulls.find((item) => item.node_id === body.variables.id);
      if (state.readyError) return { data: { markPullRequestReadyForReview: null }, errors: [{ message: state.readyError }] };
      pr.draft = false;
      return { data: { markPullRequestReadyForReview: { pullRequest: { isDraft: false } } } };
    }],
    ["GET", /\/branches\/main$/, () => ({ name: "main", protected: state.protected })],
    ["GET", /\/commits\/(\w+)\/check-runs\?per_page=100$/, ([sha]) => {
      const checkRuns = state.checks.get(sha) ?? [];
      return { total_count: checkRuns.length, check_runs: checkRuns };
    }],
    ["GET", /\/actions\/runs\/(\d+)$/, ([runId]) => state.runs.get(Number(runId))],
    ["GET", /\/actions\/runs\/(\d+)\/attempts\/1$/, ([runId]) => state.attempts.get(Number(runId))],
    ["GET", /^\/repos\/amplitude\/Amplitude-Swift\/actions\/runs\?head_sha=(\w+)&per_page=100$/, ([sha]) => {
      const workflowRuns = state.workflowRuns.filter((run) => run.head_sha === sha);
      return { total_count: workflowRuns.length, workflow_runs: workflowRuns };
    }],
    ["GET", /\/releases\?per_page=100$/, () => state.releases],
    ["POST", /\/releases$/, (_, body) => {
      const created = { id: state.releases.length + 1, ...body, assets: [] };
      state.releases.push(created);
      return created;
    }],
    ["GET", /\/releases\/(\d+)$/, ([releaseId]) => release(releaseId)],
    ["PATCH", /\/releases\/(\d+)$/, ([releaseId], body) => Object.assign(release(releaseId), body)],
    ["DELETE", /\/releases\/assets\/(\d+)$/, ([assetId]) => {
      for (const item of state.releases) item.assets = item.assets.filter((asset) => asset.id !== Number(assetId));
      return null;
    }],
    ["POST", /^https:\/\/uploads\.github\.com\/repos\/amplitude\/Amplitude-Swift\/releases\/(\d+)\/assets\?name=(.+)$/,
      ([releaseId, name], body) => {
        const asset = { id: ++next, name: decodeURIComponent(name), digest: `sha256:${digest(body)}` };
        release(releaseId).assets.push(asset);
        return asset;
      }],
  ];
  const api = async (path, { method = "GET", body, missing = false } = {}) => {
    if (method !== "GET") state.writes.push({ method, path, body });
    for (const [verb, pattern, handler] of routes) {
      const match = verb === method && path.match(pattern);
      if (!match) continue;
      const result = handler(match.slice(1), body);
      if (result === undefined) {
        if (missing) return null;
        throw new Error(`GitHub ${method} ${path} returned HTTP 404`);
      }
      return structuredClone(result);
    }
    throw new Error(`Unexpected ${method} ${path}`);
  };
  return { api, state };
}

test("prepare opens a release PR whose commit GitHub builds and signs", async (t) => {
  const { api, state } = fakeGitHub();
  const result = await prepare({ api, ...(await directories(t)), runId: 9 });

  assert.deepEqual(Object.keys(result), [
    "schemaVersion", "repositoryId", "releasePr", "sourceSha", "prepareWorkflowSha", "lane", "preparedTreeSha",
    "version", "tag", "releaseType", "notes", "files", "assets",
  ]);
  assert.deepEqual(result, plan);
  const head = state.refs.get(`heads/${BRANCH}`).sha;
  assert.deepEqual(state.commits.get(head), { sha: head, tree: { sha: TREE }, parents: [{ sha: SOURCE }] });
  const commitRequest = state.writes.find((write) => write.path === `${repo}/git/commits`).body;
  assert.deepEqual(Object.keys(commitRequest).sort(), ["message", "parents", "tree"]);
  const [pr] = state.pulls;
  assert.equal(pr.title, "chore(release): 1.20.4");
  assert.equal(pr.base.ref, "main");
  assert.equal(pr.draft, true);
  assert.ok(pr.body.startsWith("> [!IMPORTANT]\n> Prepare opens this PR as a draft"));
  assert.ok(pr.body.includes(`\n\n${draft.notes.trim()}\n\n`));
  for (const text of [SOURCE, WORKFLOW, runLink(9), ...assets.map((asset) => asset.sha256)]) assert.ok(pr.body.includes(text));
});

test("prepare refuses a release that already has an open PR", async (t) => {
  const { api, state } = fakeGitHub();
  const dirs = await directories(t);
  await prepare({ api, ...dirs, runId: 1 });
  const writes = state.writes.length;
  const body = state.pulls[0].body;
  assert.equal(state.pulls[0].draft, true);
  await assert.rejects(prepare({ api, ...dirs, runId: 2 }), /#512 already holds this release/);
  assert.equal(state.writes.length, writes);
  assert.equal(state.pulls[0].body, body);
});

test("prepare reuses a branch left without a PR", async (t) => {
  const { api, state } = fakeGitHub();
  const dirs = await directories(t);
  await prepare({ api, ...dirs, runId: 1 });
  state.pulls.length = 0; // the earlier run created the branch but not the PR
  const writes = state.writes.length;
  const again = await prepare({ api, ...dirs, runId: 2 });
  assert.equal(again.releasePr, 512);
  assert.deepEqual(state.writes.slice(writes).map(({ method, path }) => `${method} ${path}`), [`POST ${repo}/pulls`]);
  assert.ok(state.pulls[0].body.includes(runLink(2)));
});

test("prepare opens a new PR after the earlier one was closed and its branch deleted", async (t) => {
  const { api, state } = fakeGitHub();
  const dirs = await directories(t);
  await prepare({ api, ...dirs, runId: 1 });
  state.pulls[0].state = "closed";
  state.refs.delete(`heads/${BRANCH}`);
  const again = await prepare({ api, ...dirs, runId: 2 });
  assert.equal(again.releasePr, 513);
  assert.deepEqual(state.pulls.map((pr) => pr.state), ["closed", "open"]);
});

test("ready marks the draft release PR ready for review", async (t) => {
  const { api, state } = fakeGitHub();
  await prepare({ api, ...(await directories(t)), runId: 1 });
  await ready({ api, releasePr: 512 });
  assert.equal(state.pulls[0].draft, false);
});

test("ready fails when GitHub does not mark the PR ready", async (t) => {
  const { api, state } = fakeGitHub();
  await prepare({ api, ...(await directories(t)), runId: 1 });
  state.readyError = "Resource not accessible by integration";
  await assert.rejects(ready({ api, releasePr: 512 }), /#512 ready for review: .*Resource not accessible by integration/);
  assert.equal(state.pulls[0].draft, true);
});

test("prepare refuses to write when main moved", async (t) => {
  const { api, state } = fakeGitHub();
  state.main = "9".repeat(40);
  await assert.rejects(prepare({ api, ...(await directories(t)), runId: 1 }), /main has moved/);
  assert.deepEqual(state.writes, []);
});

test("prepare refuses a tree that differs from the plan", async (t) => {
  const { api, state } = fakeGitHub();
  state.builtTree = "9".repeat(40);
  await assert.rejects(prepare({ api, ...(await directories(t)), runId: 1 }), /expects/);
  assert.equal(state.refs.size, 0);
});

test("prepare refuses zips that differ from assets.json", async (t) => {
  const { api, state } = fakeGitHub();
  const dirs = await directories(t);
  await writeFile(join(dirs.assetsDir, "AmplitudeSwift.xcframework.zip"), "tampered");
  await assert.rejects(prepare({ api, ...dirs, runId: 1 }), /sha256/);
  assert.deepEqual(state.writes, []);
});

function mergedRelease() {
  const github = fakeGitHub();
  const { state } = github;
  const run = (id) => ({
    id,
    path: ".github/workflows/amplitude-swift.yml",
    repository: { full_name: "amplitude/sdk-publisher" },
    head_repository: { full_name: "amplitude/sdk-publisher" },
    event: "workflow_dispatch",
    head_branch: "main",
    run_attempt: 1,
    run_started_at: "2026-12-16T10:00:00Z",
    status: "completed",
    conclusion: "success",
    referenced_workflows: [
      { path: `amplitude/Amplitude-Swift/.github/workflows/publisher-release.yml@${WORKFLOW}`, sha: WORKFLOW, ref: WORKFLOW },
    ],
  });
  state.runs.set(100, run(100));
  state.attempts.set(100, run(100));
  state.runs.set(200, { ...run(200), status: "in_progress", conclusion: null });
  state.commits.set(MERGE, { sha: MERGE, tree: { sha: TREE }, parents: [{ sha: SOURCE }] });
  state.checks.set(HEAD, [
    { name: "Unit Test", status: "completed", conclusion: "success" },
    { name: "Lint", status: "completed", conclusion: "success" },
    { name: "Release tooling", status: "completed", conclusion: "skipped" },
  ]);
  const workflowRun = (id, path, conclusion = "success") => ({ id, path, head_sha: HEAD, status: "completed", conclusion });
  state.workflowRuns.push(workflowRun(1, ".github/workflows/unit-test.yml"), workflowRun(2, ".github/workflows/lint.yml"));
  state.pulls.push({
    number: 512,
    state: "closed",
    merged: true,
    merge_commit_sha: MERGE,
    created_at: "2026-12-16T10:15:00Z",
    head: { ref: BRANCH, sha: HEAD, repo: { id: 558997893 } },
    base: { ref: "main", repo: { id: 558997893 } },
  });
  return github;
}

const verifyArgs = { plan, releasePr: 512, prepareRunId: 100, runId: 200, workflowSha: WORKFLOW };

test("verify returns the merge SHA of an approved release", async (t) => {
  const { api } = mergedRelease();
  const { assetsDir } = await directories(t);
  assert.equal(await verify({ api, ...verifyArgs, assetsDir }), MERGE);
});

test("verify accepts a successful prepare that was re-run later", async (t) => {
  const { api, state } = mergedRelease();
  Object.assign(state.runs.get(100), { run_attempt: 2, conclusion: "failure" });
  const { assetsDir } = await directories(t);
  assert.equal(await verify({ api, ...verifyArgs, assetsDir }), MERGE);
});

test("verify judges a required workflow by its latest run", async (t) => {
  const { api, state } = mergedRelease();
  state.workflowRuns.push({ id: 0, path: ".github/workflows/unit-test.yml", head_sha: HEAD, status: "completed", conclusion: "failure" });
  const { assetsDir } = await directories(t);
  assert.equal(await verify({ api, ...verifyArgs, assetsDir }), MERGE);
});

test("verify rejects releases that were not approved as planned", async (t) => {
  const { assetsDir } = await directories(t);
  const cases = {
    "first prepare attempt failed": (state) => { state.attempts.get(100).conclusion = "failure"; },
    "prepare run came from another caller": (state) => { state.attempts.get(100).path = ".github/workflows/other.yml"; },
    "prepare run used another workflow revision": (state) => { state.attempts.get(100).referenced_workflows[0].sha = HEAD; },
    "PR was opened before the prepare run started": (state) => { state.pulls[0].created_at = "2026-12-16T09:59:59Z"; },
    "PR is not merged": (state) => { state.pulls[0].merged = false; },
    "PR came from another branch": (state) => { state.pulls[0].head.ref = "feature"; },
    "main is not protected": (state) => { state.protected = false; },
    "merge commit has two parents": (state) => { state.commits.get(MERGE).parents.push({ sha: HEAD }); },
    "merge tree differs": (state) => { state.commits.get(MERGE).tree.sha = HEAD; },
    "a check failed": (state) => { state.checks.get(HEAD)[0].conclusion = "failure"; },
    "a check is still running": (state) => { state.checks.get(HEAD)[0].status = "in_progress"; },
    "no checks ran": (state) => { state.checks.set(HEAD, []); },
    "Unit Test did not run": (state) => { state.workflowRuns = state.workflowRuns.filter((run) => !run.path.endsWith("unit-test.yml")); },
    "Unit Test failed": (state) => { state.workflowRuns[0].conclusion = "failure"; },
    "Lint was skipped": (state) => { state.workflowRuns[1].conclusion = "skipped"; },
    "latest Unit Test run failed": (state) => {
      state.workflowRuns.push({ id: 3, path: ".github/workflows/unit-test.yml", head_sha: HEAD, status: "completed", conclusion: "failure" });
    },
  };
  for (const [name, mutate] of Object.entries(cases)) {
    await t.test(name, async () => {
      const { api, state } = mergedRelease();
      mutate(state);
      await assert.rejects(verify({ api, ...verifyArgs, assetsDir }));
    });
  }
  await t.test("plan is for another PR", async () => {
    await assert.rejects(verify({ api: mergedRelease().api, ...verifyArgs, releasePr: 513, assetsDir }));
  });
  await t.test("a zip differs from the plan", async () => {
    await writeFile(join(assetsDir, "AmplitudeSwiftNoUIKit.xcframework.zip"), "tampered");
    await assert.rejects(verify({ api: mergedRelease().api, ...verifyArgs, assetsDir }), /sha256/);
  });
});

function publishedAssets(state) {
  return state.releases[0].assets.map(({ name, digest: value }) => ({ name, sha256: value.replace("sha256:", "") }));
}

test("publish tags the merge commit and publishes a release with the planned zips", async (t) => {
  const { api, state } = fakeGitHub();
  const { assetsDir } = await directories(t);
  await publish({ api, plan, mergeSha: MERGE, assetsDir });

  assert.deepEqual(state.refs.get("tags/v1.20.4"), { sha: MERGE, type: "commit" });
  const [release] = state.releases;
  assert.equal(release.draft, false);
  assert.equal(release.make_latest, "true");
  assert.equal(release.name, "v1.20.4");
  assert.equal(release.body, plan.notes);
  assert.deepEqual(publishedAssets(state), assets);
});

test("publish run again after success changes nothing", async (t) => {
  const { api, state } = fakeGitHub();
  const { assetsDir } = await directories(t);
  await publish({ api, plan, mergeSha: MERGE, assetsDir });
  const writes = state.writes.length;
  await publish({ api, plan, mergeSha: MERGE, assetsDir });
  assert.equal(state.writes.length, writes);
});

test("publish completes a partial draft", async (t) => {
  const { api, state } = fakeGitHub();
  const { assetsDir } = await directories(t);
  state.refs.set("tags/v1.20.4", { sha: MERGE, type: "commit" });
  state.releases.push({
    id: 7,
    tag_name: "v1.20.4",
    name: "hand-made draft",
    body: "stale notes",
    prerelease: true,
    draft: true,
    assets: [{ id: 70, name: "AmplitudeSwift.xcframework.zip", digest: `sha256:${digest("partial")}` }],
  });
  await publish({ api, plan, mergeSha: MERGE, assetsDir });
  assert.equal(state.releases[0].draft, false);
  assert.equal(state.releases[0].name, "v1.20.4");
  assert.equal(state.releases[0].body, plan.notes);
  assert.equal(state.releases[0].prerelease, false);
  assert.deepEqual(publishedAssets(state).sort((a, b) => a.name.localeCompare(b.name)), assets);
});

test("publish refuses a tag at another commit", async (t) => {
  const { api, state } = fakeGitHub();
  const { assetsDir } = await directories(t);
  state.refs.set("tags/v1.20.4", { sha: HEAD, type: "commit" });
  await assert.rejects(publish({ api, plan, mergeSha: MERGE, assetsDir }), /another commit/);
  assert.deepEqual(state.writes, []);
});

test("publish refuses a published release whose zips differ", async (t) => {
  const { api, state } = fakeGitHub();
  const { assetsDir } = await directories(t);
  state.refs.set("tags/v1.20.4", { sha: MERGE, type: "commit" });
  state.releases.push({
    id: 7,
    tag_name: "v1.20.4",
    draft: false,
    assets: assets.map(({ name }, index) => ({ id: index, name, digest: `sha256:${digest("other")}` })),
  });
  await assert.rejects(publish({ api, plan, mergeSha: MERGE, assetsDir }), /new patch release/);
  assert.deepEqual(state.writes, []);
});
