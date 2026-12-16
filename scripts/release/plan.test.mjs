import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { planRelease } from "./plan.mjs";

const workflowSha = "f".repeat(40);
const changelog = "## [1.0.0](https://github.com/amplitude/Amplitude-Swift/compare/v0.9.0...v1.0.0) (2026-01-01)\n\n* first\n";
const constants = (version) =>
  `public struct Constants {\n    static let SDK_LIBRARY = "amplitude-swift"\n    static let SDK_VERSION = "${version}"\n}\n`;

async function fixture(t, messages) {
  const root = await mkdtemp(join(tmpdir(), "plan-test-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const repo = join(root, "repo");
  await mkdir(join(repo, "Sources/Amplitude"), { recursive: true });
  await writeFile(join(root, "gitconfig"), "");
  const env = {
    ...process.env,
    GIT_CONFIG_GLOBAL: join(root, "gitconfig"),
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_AUTHOR_NAME: "Test",
    GIT_AUTHOR_EMAIL: "test@example.com",
    GIT_COMMITTER_NAME: "Test",
    GIT_COMMITTER_EMAIL: "test@example.com",
  };
  const git = (...args) => execFileSync("git", args, { cwd: repo, env }).toString().trim();
  git("init", "-q", "-b", "main");
  await writeFile(join(repo, "CHANGELOG.md"), changelog);
  await writeFile(join(repo, "Sources/Amplitude/Constants.swift"), constants("1.0.0"));
  git("add", ".");
  git("commit", "-q", "-m", "chore(release): 1.0.0");
  git("tag", "v1.0.0");
  for (const message of messages) git("commit", "-q", "--allow-empty", "-m", message);
  return { repo, git, sourceSha: git("rev-parse", "HEAD") };
}

test("plans a patch release and applies the old release edits", async (t) => {
  const { repo, git, sourceSha } = await fixture(t, ["chore: tidy", "fix: drop empty events"]);
  const plan = await planRelease({ cwd: repo, sourceSha, workflowSha });

  assert.equal(plan.version, "1.0.1");
  assert.equal(plan.tag, "v1.0.1");
  assert.equal(plan.releaseType, "patch");
  assert.match(plan.notes, /^## \[1\.0\.1\]\(https:\/\/github\.com\/amplitude\/Amplitude-Swift\/compare\/v1\.0\.0\.\.\.v1\.0\.1\)/);
  assert.match(plan.notes, /### Bug Fixes\n\n\* drop empty events/);
  assert.equal(await readFile(join(repo, "CHANGELOG.md"), "utf8"), `${plan.notes.trim()}\n\n${changelog}`);
  assert.equal(await readFile(join(repo, "Sources/Amplitude/Constants.swift"), "utf8"), constants("1.0.1"));
  git("add", "-A");
  assert.deepEqual(plan, {
    schemaVersion: 1,
    repositoryId: 558997893,
    sourceSha,
    prepareWorkflowSha: workflowSha,
    lane: "main",
    preparedTreeSha: git("write-tree"),
    version: "1.0.1",
    tag: "v1.0.1",
    releaseType: "patch",
    notes: plan.notes,
    files: ["CHANGELOG.md", "Sources/Amplitude/Constants.swift"],
  });
});

test("reads commit-analyzer options from release.config.js", async (t) => {
  const { repo, sourceSha } = await fixture(t, ["fix: rename option\n\nBREAKING: the old option is gone"]);
  const plan = await planRelease({ cwd: repo, sourceSha, workflowSha });
  assert.equal(plan.version, "2.0.0");
  assert.equal(plan.releaseType, "major");
});

test("returns no plan and edits nothing without releasable commits", async (t) => {
  const { repo, git, sourceSha } = await fixture(t, ["chore: tidy", "test: cover more"]);
  assert.equal(await planRelease({ cwd: repo, sourceSha, workflowSha }), null);
  assert.equal(git("status", "--porcelain"), "");
});

test("refuses a checkout that is not at the source SHA", async (t) => {
  const { repo, git } = await fixture(t, ["fix: one"]);
  await assert.rejects(planRelease({ cwd: repo, sourceSha: git("rev-parse", "HEAD~1"), workflowSha }), /not at the source SHA/);
});

test("stops when a merged release was never published", async (t) => {
  const { repo, git } = await fixture(t, ["fix: one"]);
  await writeFile(join(repo, "Sources/Amplitude/Constants.swift"), constants("1.0.1"));
  git("commit", "-q", "-am", "chore(release): 1.0.1");
  await assert.rejects(
    planRelease({ cwd: repo, sourceSha: git("rev-parse", "HEAD"), workflowSha }),
    /v1\.0\.1 is already on main but has no tag/,
  );
  assert.equal(git("status", "--porcelain"), "");
});
