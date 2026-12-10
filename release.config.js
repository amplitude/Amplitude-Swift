const { readFile, writeFile } = require("node:fs/promises");
const { join } = require("node:path");

async function updateSdkVersion(_config, { cwd, nextRelease: { version } }) {
  const sourcePath = "Sources/Amplitude/Constants.swift";
  const path = join(cwd, sourcePath);
  const source = await readFile(path, "utf8");
  const versionPattern = /(^[ \t]*static let SDK_VERSION = ")[^"\r\n]+(")/gm;

  if ([...source.matchAll(versionPattern)].length !== 1) {
    throw new Error(`Expected exactly one SDK_VERSION assignment in ${sourcePath}`);
  }

  const updated = source.replace(versionPattern, (_match, prefix, suffix) => `${prefix}${version}${suffix}`);
  if (updated === source) {
    throw new Error(`SDK_VERSION already equals ${version} in ${sourcePath}`);
  }

  await writeFile(path, updated);
}

module.exports = {
  "branches": ["main", "1.1.x"],
  "plugins": [
    ["@semantic-release/commit-analyzer", {
      "preset": "angular",
      "parserOpts": {
        "noteKeywords": ["BREAKING CHANGE", "BREAKING CHANGES", "BREAKING"]
      }
    }],
    ["@semantic-release/release-notes-generator", {
      "preset": "angular",
    }],
    ["@semantic-release/changelog", {
      "changelogFile": "CHANGELOG.md"
    }],
    [
      "@semantic-release/github", {
        "assets": [
          { "path": ".build/artifacts/AmplitudeSwift.xcframework.zip" },
          { "path": ".build/artifacts/AmplitudeSwiftNoUIKit.xcframework.zip" },
        ]
    }],
    { prepare: updateSdkVersion },
    ["@semantic-release/git", {
      "assets": ["Sources/Amplitude/Constants.swift", "CHANGELOG.md"],
      "message": "chore(release): ${nextRelease.version} [skip ci]\n\n${nextRelease.notes}"
    }],
  ],
}
