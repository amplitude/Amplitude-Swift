import { createHash } from "node:crypto";
import { appendFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const repository = "amplitude/Amplitude-Swift";
const repositoryId = 558997893;
const repo = `/repos/${repository}`;
const publisher = "amplitude/sdk-publisher";
const publicWorkflow = `${repository}/.github/workflows/publisher-release.yml`;
const files = ["CHANGELOG.md", "Sources/Amplitude/Constants.swift"];
const assetNames = ["AmplitudeSwift.xcframework.zip", "AmplitudeSwiftNoUIKit.xcframework.zip"];
const shaPattern = /^[0-9a-f]{40}$/;
const passing = new Set(["success", "neutral", "skipped"]);
const requiredWorkflows = [".github/workflows/unit-test.yml", ".github/workflows/lint.yml"];
const runUrl = (runId) => `https://github.com/${publisher}/actions/runs/${runId}`;

function githubApi(token) {
  return async (path, { method = "GET", body, missing = false } = {}) => {
    const url = path.startsWith("https://") ? path : `https://api.github.com${path}`;
    const binary = Buffer.isBuffer(body);
    const response = await fetch(url, {
      method,
      redirect: "error",
      headers: {
        Accept: "application/vnd.github+json",
        Authorization: `Bearer ${token}`,
        "X-GitHub-Api-Version": "2022-11-28",
        ...(body === undefined ? {} : { "Content-Type": binary ? "application/zip" : "application/json" }),
      },
      body: body === undefined || binary ? body : JSON.stringify(body),
      signal: AbortSignal.timeout(binary ? 600_000 : 30_000),
    });
    if (missing && response.status === 404) return null;
    if (!response.ok) {
      throw new Error(`GitHub ${method} ${url} returned HTTP ${response.status}: ${(await response.text()).slice(0, 300)}`);
    }
    return response.status === 204 ? null : response.json();
  };
}

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

function validAssets(assets) {
  return Array.isArray(assets) && same(assets.map((asset) => asset?.name), assetNames) &&
    assets.every((asset) => Object.keys(asset).length === 2 && /^[0-9a-f]{64}$/.test(asset.sha256));
}

function checkPlan(plan, { final = false } = {}) {
  assert(
    plan?.schemaVersion === 1 && plan.repositoryId === repositoryId && plan.lane === "main" &&
      shaPattern.test(plan.sourceSha) && shaPattern.test(plan.prepareWorkflowSha) && shaPattern.test(plan.preparedTreeSha) &&
      /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(plan.version) && plan.tag === `v${plan.version}` &&
      ["patch", "minor", "major"].includes(plan.releaseType) && typeof plan.notes === "string" && plan.notes.trim() !== "" &&
      same(plan.files, files) &&
      (!final || (Number.isSafeInteger(plan.releasePr) && plan.releasePr > 0 && validAssets(plan.assets))),
    "Invalid Amplitude-Swift release plan.",
  );
  return plan;
}

async function readAssets(dir, assets) {
  const bytes = new Map();
  for (const { name, sha256 } of assets) {
    const data = await readFile(join(dir, name));
    assert(createHash("sha256").update(data).digest("hex") === sha256, `${name} does not match its planned sha256.`);
    bytes.set(name, data);
  }
  return bytes;
}

const branchName = (plan) => `sdk-publisher/v${plan.version}/${plan.sourceSha.slice(0, 12)}`;
const title = (plan) => `chore(release): ${plan.version}`;

async function assertSourceTip(api, plan) {
  const main = await api(`${repo}/git/ref/heads/main`);
  assert(main.object?.sha === plan.sourceSha, "main has moved since this release was planned. Run prepare again.");
}

async function branchHead(api, plan, branch) {
  const ref = await api(`${repo}/git/ref/heads/${branch}`, { missing: true });
  if (!ref) return null;
  const commit = await api(`${repo}/git/commits/${ref.object.sha}`);
  assert(
    commit.tree.sha === plan.preparedTreeSha && same(commit.parents.map((parent) => parent.sha), [plan.sourceSha]),
    `Branch ${branch} holds a different commit, for example from a prepare on another UTC day. ` +
      "Delete the branch, which closes its PR, and run prepare again.",
  );
  return commit.sha;
}

function pullRequestBody(plan, runId) {
  const rows = [
    ["Source SHA", `\`${plan.sourceSha}\``],
    ["Workflow SHA", `\`${plan.prepareWorkflowSha}\``],
    ["Prepare run", runUrl(runId)],
    ...plan.assets.map(({ name, sha256 }) => [`\`${name}\``, `sha256 \`${sha256}\``]),
  ];
  const note =
    "> [!IMPORTANT]\n" +
    "> Prepare opens this PR as a draft and marks it ready once it has saved the release plan, so never mark it ready " +
    "by hand. Merge it as the next change on `main`, once its checks pass, and run publish right after. " +
    "If the prepare run failed, or `main` moves first, do not update this branch: publish checks that the merge has " +
    "the source SHA as its only parent. Delete the branch, which closes this PR, and run prepare again.";
  return `${note}\n\n${plan.notes.trim()}\n\n| | |\n| --- | --- |\n${rows.map((row) => `| ${row.join(" | ")} |`).join("\n")}\n`;
}

export async function prepare({ api, draftDir, assetsDir, runId }) {
  assert(Number.isSafeInteger(runId), "Expected a numeric run ID.");
  const draft = checkPlan(JSON.parse(await readFile(join(draftDir, "plan.json"), "utf8")));
  const assets = JSON.parse(await readFile(join(assetsDir, "assets.json"), "utf8"));
  assert(validAssets(assets), "Invalid assets.json.");
  await readAssets(assetsDir, assets);
  const { schemaVersion, sourceSha, prepareWorkflowSha, lane, preparedTreeSha, version, tag, releaseType, notes } = draft;
  const plan = {
    schemaVersion, repositoryId, releasePr: null, sourceSha, prepareWorkflowSha, lane, preparedTreeSha,
    version, tag, releaseType, notes, files, assets,
  };

  await assertSourceTip(api, plan);
  const branch = branchName(plan);
  // One prepare run per release PR: the run that opens the PR is the only one whose plan names it, so publish
  // binds to it through `releasePr`. Closed PRs stay listed under their head branch, so only open ones count.
  const [open] = await api(`${repo}/pulls?state=open&head=amplitude:${encodeURIComponent(branch)}`);
  assert(
    !open,
    `Pull request #${open?.number} already holds this release from an earlier prepare. Publish with the run that opened it, ` +
      "or delete the branch, which closes the PR, and run prepare again.",
  );
  if (!(await branchHead(api, plan, branch))) {
    const source = await api(`${repo}/git/commits/${sourceSha}`);
    const entries = [];
    for (const path of files) {
      const content = (await readFile(join(draftDir, path))).toString("base64");
      const blob = await api(`${repo}/git/blobs`, { method: "POST", body: { content, encoding: "base64" } });
      entries.push({ path, mode: "100644", type: "blob", sha: blob.sha });
    }
    const tree = await api(`${repo}/git/trees`, { method: "POST", body: { base_tree: source.tree.sha, tree: entries } });
    assert(tree.sha === preparedTreeSha, `GitHub built tree ${tree.sha}, but the plan expects ${preparedTreeSha}.`);
    const commit = await api(`${repo}/git/commits`, {
      method: "POST",
      body: { message: title(plan), tree: tree.sha, parents: [sourceSha] },
    });
    await assertSourceTip(api, plan);
    await api(`${repo}/git/refs`, { method: "POST", body: { ref: `refs/heads/${branch}`, sha: commit.sha } });
  }
  await assertSourceTip(api, plan);
  const pr = await api(`${repo}/pulls`, {
    method: "POST",
    body: { title: title(plan), head: branch, base: "main", body: pullRequestBody(plan, runId), draft: true },
  });
  return { ...plan, releasePr: pr.number };
}

// A draft cannot be merged, so a prepare that fails before its last step, which runs this, leaves nothing to merge
// by mistake. REST cannot undraft a pull request.
export async function ready({ api, releasePr }) {
  assert(Number.isSafeInteger(releasePr), "Expected a numeric PR number.");
  const pr = await api(`${repo}/pulls/${releasePr}`);
  const { data, errors } = await api("/graphql", {
    method: "POST",
    body: {
      query: "mutation($id: ID!) { markPullRequestReadyForReview(input: { pullRequestId: $id }) { pullRequest { isDraft } } }",
      variables: { id: pr.node_id },
    },
  });
  assert(
    !errors && data?.markPullRequestReadyForReview?.pullRequest?.isDraft === false,
    `Could not mark pull request #${releasePr} ready for review: ${JSON.stringify(errors)}`,
  );
}

export async function verify({ api, plan, releasePr, prepareRunId, runId, workflowSha, assetsDir }) {
  checkPlan(plan, { final: true });
  assert([releasePr, prepareRunId, runId].every(Number.isSafeInteger), "Expected numeric PR, prepare run and run IDs.");
  // Read attempt 1: the run endpoint reports the latest attempt, and a rerun must not void a successful prepare.
  const [prepareRun, thisRun] = await Promise.all([
    api(`/repos/${publisher}/actions/runs/${prepareRunId}/attempts/1`),
    api(`/repos/${publisher}/actions/runs/${runId}`),
  ]);
  const pinned = (run) =>
    run.referenced_workflows?.some((entry) => entry.path === `${publicWorkflow}@${workflowSha}` && entry.sha === workflowSha);
  assert(shaPattern.test(workflowSha) && pinned(thisRun), "This run does not use the public workflow at job.workflow_sha.");
  assert(
    prepareRun.repository?.full_name === publisher && prepareRun.head_repository?.full_name === publisher &&
      prepareRun.event === "workflow_dispatch" && prepareRun.head_branch === "main" && prepareRun.run_attempt === 1 &&
      prepareRun.status === "completed" && prepareRun.conclusion === "success" && prepareRun.path === thisRun.path &&
      pinned(prepareRun),
    `Run ${prepareRunId} is not a successful first-attempt prepare from the same caller and workflow revision.`,
  );
  assert(
    plan.releasePr === releasePr && plan.prepareWorkflowSha === workflowSha,
    "The plan is for another pull request or workflow revision.",
  );

  const pr = await api(`${repo}/pulls/${releasePr}`);
  assert(
    pr.merged === true && pr.base.ref === "main" && pr.base.repo.id === repositoryId && pr.head.repo?.id === repositoryId &&
      pr.head.ref === branchName(plan) && shaPattern.test(pr.merge_commit_sha),
    `Pull request #${releasePr} is not the merged release PR for ${plan.tag}.`,
  );
  // prepare never reuses an open PR, so the run that opened this one started before it existed.
  assert(
    Date.parse(pr.created_at) >= Date.parse(prepareRun.run_started_at),
    `Pull request #${releasePr} was opened before run ${prepareRunId} started, so that run did not open it.`,
  );
  const [main, merge, checks, workflowRuns] = await Promise.all([
    api(`${repo}/branches/main`),
    api(`${repo}/git/commits/${pr.merge_commit_sha}`),
    api(`${repo}/commits/${pr.head.sha}/check-runs?per_page=100`),
    api(`${repo}/actions/runs?head_sha=${pr.head.sha}&per_page=100`),
  ]);
  assert(main.protected === true, "Amplitude-Swift main is not protected.");
  assert(
    same(merge.parents.map((parent) => parent.sha), [plan.sourceSha]) && merge.tree.sha === plan.preparedTreeSha,
    "The merge commit must have the source SHA as its only parent and the prepared tree.",
  );
  assert(
    checks.total_count > 0 && checks.total_count === checks.check_runs.length &&
      checks.check_runs.every((run) => run.status === "completed" && passing.has(run.conclusion)),
    `Checks on the release PR head ${pr.head.sha} are missing, pending or failed.`,
  );
  for (const path of requiredWorkflows) {
    const [latest] = workflowRuns.workflow_runs
      .filter((run) => run.path === path && run.head_sha === pr.head.sha)
      .sort((a, b) => b.id - a.id);
    assert(
      latest?.status === "completed" && latest.conclusion === "success",
      `${path} has not succeeded on the release PR head ${pr.head.sha}.`,
    );
  }
  await readAssets(assetsDir, plan.assets);
  return pr.merge_commit_sha;
}

function assertReleaseAssets(release, plan, message) {
  const actual = release.assets.map(({ name, digest }) => ({ name, sha256: digest?.replace(/^sha256:/, "") }));
  const byName = (a, b) => a.name.localeCompare(b.name);
  assert(same(actual.sort(byName), [...plan.assets].sort(byName)), message);
}

export async function publish({ api, plan, mergeSha, assetsDir }) {
  checkPlan(plan, { final: true });
  assert(shaPattern.test(mergeSha), "Expected the merge commit SHA.");
  const bytes = await readAssets(assetsDir, plan.assets);

  const tag = await api(`${repo}/git/ref/tags/${plan.tag}`, { missing: true });
  if (tag) {
    assert(tag.object.type === "commit" && tag.object.sha === mergeSha, `Tag ${plan.tag} exists at another commit.`);
  } else {
    await api(`${repo}/git/refs`, { method: "POST", body: { ref: `refs/tags/${plan.tag}`, sha: mergeSha } });
  }

  // The by-tag endpoint hides drafts, so look the release up in the list.
  const releases = (await api(`${repo}/releases?per_page=100`)).filter((release) => release.tag_name === plan.tag);
  assert(releases.length <= 1, `More than one release uses ${plan.tag}.`);
  let [release] = releases;
  release ??= await api(`${repo}/releases`, {
    method: "POST",
    body: { tag_name: plan.tag, target_commitish: mergeSha, name: plan.tag, body: plan.notes, draft: true },
  });
  if (release.draft) {
    for (const { name, sha256 } of plan.assets) {
      const existing = release.assets.find((asset) => asset.name === name);
      if (existing?.digest === `sha256:${sha256}`) continue;
      if (existing) await api(`${repo}/releases/assets/${existing.id}`, { method: "DELETE" });
      await api(`https://uploads.github.com${repo}/releases/${release.id}/assets?name=${encodeURIComponent(name)}`, {
        method: "POST",
        body: bytes.get(name),
      });
    }
    release = await api(`${repo}/releases/${release.id}`);
    assertReleaseAssets(release, plan, `Draft release ${plan.tag} has assets other than the plan's.`);
    // Reset the metadata too: an existing draft may have been created or edited by hand.
    release = await api(`${repo}/releases/${release.id}`, {
      method: "PATCH",
      body: { name: plan.tag, body: plan.notes, prerelease: false, draft: false, make_latest: "true" },
    });
  }
  assertReleaseAssets(
    release,
    plan,
    `Published release ${plan.tag} has assets that differ from the plan. Releases are immutable: publish a new patch release.`,
  );
}

async function writeOutput(name, value) {
  console.log(`${name}=${value}`);
  if (process.env.GITHUB_OUTPUT) await appendFile(process.env.GITHUB_OUTPUT, `${name}=${value}\n`);
}

async function main() {
  const { positionals, values } = parseArgs({
    allowPositionals: true,
    options: Object.fromEntries(
      ["draft", "assets", "out", "plan", "release-pr", "prepare-run-id", "workflow-sha", "merge-sha"].map((name) => [name, { type: "string" }]),
    ),
  });
  const id = (value) => (/^[1-9]\d{0,14}$/.test(value ?? "") ? Number(value) : Number.NaN);
  const readJson = async (path) => JSON.parse(await readFile(path, "utf8"));
  const [command] = positionals;
  assert(process.env.GH_TOKEN, "GH_TOKEN is required.");
  const api = githubApi(process.env.GH_TOKEN);

  if (command === "prepare") {
    const runId = id(process.env.GITHUB_RUN_ID);
    const plan = await prepare({ api, draftDir: values.draft, assetsDir: values.assets, runId });
    await mkdir(dirname(resolve(values.out)), { recursive: true });
    await writeFile(values.out, `${JSON.stringify(plan, null, 2)}\n`);
    await writeOutput("release_pr", plan.releasePr);
  } else if (command === "ready") {
    await ready({ api, releasePr: id(values["release-pr"]) });
  } else if (command === "verify") {
    const mergeSha = await verify({
      api,
      plan: await readJson(values.plan),
      releasePr: id(values["release-pr"]),
      prepareRunId: id(values["prepare-run-id"]),
      runId: id(process.env.GITHUB_RUN_ID),
      workflowSha: values["workflow-sha"],
      assetsDir: values.assets,
    });
    await writeOutput("merge_sha", mergeSha);
  } else if (command === "publish") {
    await publish({ api, plan: await readJson(values.plan), mergeSha: values["merge-sha"], assetsDir: values.assets });
  } else {
    throw new Error("Usage: github.mjs prepare|ready|verify|publish [options]");
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await main().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
