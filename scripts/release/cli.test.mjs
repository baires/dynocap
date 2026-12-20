import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

// Exercise the actual release scripts without granting the test publishing access.
function release(t) {
  const dir = mkdtempSync(join(tmpdir(), "dynocap-release-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, "Sources/DynoCapCore"), { recursive: true });
  writeFileSync(
    join(dir, "Sources/DynoCapCore/Support.swift"),
    'public static let version = "1.10.0"\n'
  );
  const git = (...args) =>
    execFileSync("git", args, {
      cwd: dir,
      encoding: "utf8",
      env: { PATH: process.env.PATH, HOME: dir, GIT_CONFIG_NOSYSTEM: "1" },
    }).trim();
  git("init", "-q");
  git("add", "Sources");
  git(
    "-c",
    "user.name=Test",
    "-c",
    "user.email=test@example.org",
    "-c",
    "commit.gpgsign=false",
    "commit",
    "-qm",
    "version"
  );
  const sha = git("rev-parse", "HEAD");
  writeFileSync(
    join(dir, "gh"),
    `#!/bin/bash
set -eu
echo "$*" >> "$RUNNER_TEMP/calls"
case "$*" in
  "release list "*) echo '[{"tagName":"v1.10.0"},{"tagName":"v1.8.0"},{"tagName":"v1.9.0"}]' ;;
  "attestation verify "*) exit "$VERIFY_STATUS" ;;
  "api "*matching-refs*) echo "$REFS" ;;
  "api "*commits*) echo "$RELEASE_SHA" ;;
  "release download "*|"release create "*|"release upload "*) ;;
  *) exit 2 ;;
esac
`,
    { mode: 0o755 }
  );
  mkdirSync(join(dir, "dist"));
  for (const name of [
    "dynocap-v1.10.0-darwin-arm64.tar.gz",
    "dynocap-darwin-arm64.tar.gz",
  ]) {
    const digest = createHash("sha256").update("archive").digest("hex");
    writeFileSync(join(dir, "dist", name), "archive");
    writeFileSync(
      join(dir, "dist", name + ".sha256"),
      digest + "  " + name + "\n"
    );
  }
  const env = {
    PATH: dir + ":" + process.env.PATH,
    RUNNER_TEMP: dir,
    GITHUB_OUTPUT: join(dir, "outputs"),
    GITHUB_EVENT_NAME: "pull_request",
    GITHUB_REPOSITORY: "example/dynocap",
    RELEASE_SHA: sha,
    RELEASE_TITLE: "chore: release v1.10.0",
    RELEASE_TAG: "v1.10.0",
    REFS: "[]",
    VERIFY_STATUS: "0",
  };
  function run(step, overrides = {}) {
    return spawnSync("bash", [resolve("scripts/release/" + step + "-cli.sh")], {
      cwd: dir,
      encoding: "utf8",
      env: { ...env, ...overrides },
    });
  }
  return {
    dir,
    sha,
    run,
    read: (name) => readFileSync(join(dir, name), "utf8"),
  };
}

test("merge verifies the prior archive and creates the release at the merged SHA with all assets", (t) => {
  const { dir, sha, run, read } = release(t);
  const prep = run("prepare");
  assert.equal(prep.status, 0, prep.stderr);
  assert.equal(
    read("outputs"),
    "tag=v1.10.0\narchive=" + dir + "/dynocap-v1.9.0-darwin-arm64.tar.gz\n"
  );
  const publish = run("publish");
  assert.equal(publish.status, 0, publish.stderr);
  const calls = read("calls");
  assert.match(
    calls,
    /attestation verify .*--signer-workflow example\/dynocap\/\.github\/workflows\/release.yml/
  );
  assert.ok(calls.includes("release create v1.10.0 --target " + sha));
  assert.equal(
    calls
      .trim()
      .split("\n")
      .at(-1)
      .split(" ")
      .filter((arg) => arg.startsWith("dynocap-")).length,
    4
  );
});

test("wrong version, untrusted archives, existing tags and tampered files fail closed", (t) => {
  const { dir, run, read } = release(t);
  assert.notEqual(
    run("prepare", { RELEASE_TITLE: "chore: release v1.9.0" }).status,
    0
  );
  assert.notEqual(run("prepare", { VERIFY_STATUS: "1" }).status, 0);
  assert.doesNotMatch(read("outputs"), /archive=/);
  assert.notEqual(
    run("publish", { REFS: '[{"ref":"refs/tags/v1.10.0"}]' }).status,
    0
  );
  writeFileSync(join(dir, "dist/dynocap-darwin-arm64.tar.gz"), "corrupt");
  assert.notEqual(run("publish").status, 0);
  assert.doesNotMatch(read("calls"), /release (create|upload)/);
});

test("manual publication requires the matching tag and never overwrites assets", (t) => {
  const { run, read } = release(t);
  const env = { GITHUB_EVENT_NAME: "release", GITHUB_REF_NAME: "v1.10.0" };
  assert.notEqual(
    run("prepare", { ...env, GITHUB_REF_NAME: "v1.9.0" }).status,
    0
  );
  assert.equal(run("prepare", env).status, 0);
  assert.equal(run("publish", env).status, 0);
  assert.match(read("calls"), /release upload v1.10.0 /);
  assert.doesNotMatch(read("calls"), /release create|--clobber/);
});
