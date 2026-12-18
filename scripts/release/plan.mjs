import { execFile } from "node:child_process";
import { appendFile, copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { parseArgs, promisify } from "node:util";

import changelog from "@semantic-release/changelog";
import semanticRelease from "semantic-release";

const exec = promisify(execFile);
const { plugins } = createRequire(import.meta.url)("../../release.config.js");
const repositoryUrl = "https://github.com/amplitude/Amplitude-Swift.git";
const files = ["CHANGELOG.md", "Sources/Amplitude/Constants.swift"];
const shaPattern = /^[0-9a-f]{40}$/;

function assert(condition, message) {
  if (!condition) throw new Error(message);
}

function pluginEntry(name) {
  const matches = plugins.filter((plugin) => Array.isArray(plugin) && plugin[0] === name);
  assert(matches.length === 1, `release.config.js must configure ${name} exactly once.`);
  return matches[0];
}

function updateSdkVersion(context) {
  const matches = plugins.filter((plugin) => typeof plugin?.prepare === "function");
  assert(matches.length === 1, "release.config.js must have exactly one inline prepare step.");
  return matches[0].prepare({}, context);
}

async function git(cwd, args, env) {
  const { stdout } = await exec("git", args, { cwd, env, maxBuffer: 64 * 1024 * 1024 });
  return stdout.trim();
}

// semantic-release checks push access even in dry-run, and reads the CI branch from the
// environment. Point it at a local mirror whose main is the source SHA, with no CI variables.
async function analyze(cwd, sourceSha, scratch, env) {
  const mirror = join(scratch, "mirror.git");
  const clone = join(scratch, "clone");
  await git(scratch, ["clone", "--quiet", "--mirror", "--no-hardlinks", "--", cwd, mirror], env);
  await git(mirror, ["update-ref", "refs/heads/main", sourceSha], env);
  await git(scratch, ["clone", "--quiet", "--no-checkout", "--branch", "main", "--", mirror, clone], env);
  await git(clone, ["config", `url.${pathToFileURL(mirror).href}.insteadOf`, repositoryUrl], env);
  await writeFile(join(clone, ".releaserc.json"), "{}\n");
  return semanticRelease(
    {
      dryRun: true,
      ci: false,
      branches: ["main"],
      repositoryUrl,
      plugins: [pluginEntry("@semantic-release/commit-analyzer"), pluginEntry("@semantic-release/release-notes-generator")],
    },
    { cwd: clone, env },
  );
}

export async function planRelease({ cwd, sourceSha, workflowSha }) {
  assert(shaPattern.test(sourceSha ?? "") && shaPattern.test(workflowSha ?? ""), "Expected full source and workflow SHAs.");
  const scratch = await mkdtemp(join(tmpdir(), "amplitude-swift-plan-"));
  try {
    const gitconfig = join(scratch, "gitconfig");
    await writeFile(gitconfig, "");
    const env = {
      PATH: process.env.PATH,
      GIT_CONFIG_GLOBAL: gitconfig,
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_TERMINAL_PROMPT: "0",
      GIT_ALLOW_PROTOCOL: "file",
    };
    assert((await git(cwd, ["rev-parse", "--show-prefix"], env)) === "", "Run from the source checkout root.");
    assert((await git(cwd, ["rev-parse", "HEAD"], env)) === sourceSha, "The checkout is not at the source SHA.");
    assert((await git(cwd, ["rev-parse", "--is-shallow-repository"], env)) === "false", "Planning needs full history and tags.");
    assert((await git(cwd, ["status", "--porcelain", "--", ...files], env)) === "", "Release files must match the source SHA.");

    const result = await analyze(cwd, sourceSha, scratch, env);
    if (!result?.nextRelease) return null;
    const { nextRelease } = result;
    assert(nextRelease.gitTag === `v${nextRelease.version}`, `Unexpected tag ${nextRelease.gitTag}.`);
    // A merged release PR that was never published leaves its version on main without a tag, so the same version
    // comes up again. Stop here with the way out instead of failing later in updateSdkVersion.
    const sdkVersion = /^[ \t]*static let SDK_VERSION = "([^"\r\n]+)"/m.exec(await readFile(join(cwd, files[1]), "utf8"))?.[1];
    assert(
      sdkVersion !== nextRelease.version,
      `${nextRelease.gitTag} is already on main but has no tag. Publish its release PR, or revert its release commit, ` +
        "then plan again.",
    );

    // Dry-run skips prepare steps, so apply the same ones the old release flow ran.
    const context = { cwd, nextRelease, logger: console };
    await changelog.prepare(pluginEntry("@semantic-release/changelog")[1], context);
    await updateSdkVersion(context);

    const index = { ...env, GIT_INDEX_FILE: join(scratch, "index") };
    await git(cwd, ["read-tree", sourceSha], index);
    await git(cwd, ["add", "--", ...files], index);
    return {
      schemaVersion: 1,
      repositoryId: 558997893,
      sourceSha,
      prepareWorkflowSha: workflowSha,
      lane: "main",
      preparedTreeSha: await git(cwd, ["write-tree"], index),
      version: nextRelease.version,
      tag: nextRelease.gitTag,
      releaseType: nextRelease.type,
      notes: nextRelease.notes,
      files,
    };
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}

async function main() {
  const { values } = parseArgs({
    options: { "source-sha": { type: "string" }, "workflow-sha": { type: "string" }, out: { type: "string" } },
  });
  assert(values.out, "Usage: plan.mjs --source-sha SHA --workflow-sha SHA --out DIR");
  const cwd = process.cwd();
  const plan = await planRelease({ cwd, sourceSha: values["source-sha"], workflowSha: values["workflow-sha"] });
  let summary = "No release: no relevant commits since the last release.\n";
  if (plan) {
    const out = resolve(values.out);
    for (const file of plan.files) {
      await mkdir(dirname(join(out, file)), { recursive: true });
      await copyFile(join(cwd, file), join(out, file));
    }
    await writeFile(join(out, "plan.json"), `${JSON.stringify(plan, null, 2)}\n`);
    summary = `Release ${plan.tag} (${plan.releaseType}) from ${plan.sourceSha}, tree ${plan.preparedTreeSha}\n\n${plan.notes}\n`;
  }
  console.log(summary);
  if (process.env.GITHUB_STEP_SUMMARY) await appendFile(process.env.GITHUB_STEP_SUMMARY, summary);
  if (process.env.GITHUB_OUTPUT) await appendFile(process.env.GITHUB_OUTPUT, `release=${Boolean(plan)}\n`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await main().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
