import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { dynocapBaseline, dynocapCompare, dynocapFork } from "../src/tools.ts";
import { fakeDaemon } from "../../typescript/tests/daemon.ts";

const PATCH = "PATCH_BODY_SHOULD_STAY_ON_DISK";
const LOG = "LOG_BODY_SHOULD_STAY_ON_DISK";

test("mcp evaluates three patches, compares them, and exports only the selection", async () => {
  const daemon = await fakeDaemon();
  const root = await fs.realpath(
    await fs.mkdtemp(path.join(os.tmpdir(), "dynocap-eval-"))
  );
  const outside = await fs.realpath(
    await fs.mkdtemp(path.join(os.tmpdir(), "dynocap-eval-out-"))
  );
  try {
    const project = path.join(root, "app");
    await fs.mkdir(project);
    await fs.writeFile(path.join(root, "good.patch"), `${PATCH} good\n`);
    await fs.writeFile(path.join(root, "bad.patch"), `${PATCH} bad\n`);
    await fs.writeFile(path.join(root, "risky.patch"), `${PATCH} risky\n`);
    const manifest = path.join(root, "evaluation.json");
    await fs.writeFile(
      manifest,
      JSON.stringify({
        schemaVersion: 1,
        project,
        candidates: ["good", "bad", "risky"].map((name) => ({
          name,
          patch: `${name}.patch`,
        })),
        command: ["sh", "test.sh"],
        runtime: "node:24",
        deadlineSeconds: 30,
        concurrency: 1,
      })
    );
    const logs = path.join(daemon.home, "tasks", "task-good", "result");
    await fs.mkdir(logs, { recursive: true });
    await fs.writeFile(path.join(logs, "verification.stdout"), LOG);
    const options = { home: daemon.home, roots: [root] };

    const captured = await dynocapBaseline(manifest, options);
    assert.equal(captured.isError, undefined);
    const baseline = JSON.parse(captured.content[0].text) as { id: string };
    assert.equal(baseline.id, "task-baseline");
    assert.equal(captured.content[0].text.includes(PATCH), false);

    const outcomes: string[] = [];
    for (const name of ["good", "bad", "risky"]) {
      const evaluated = await dynocapFork(
        { baseline: baseline.id, name },
        options
      );
      assert.equal(evaluated.isError, undefined);
      const result = JSON.parse(evaluated.content[0].text) as {
        outcome: string;
        logs: { verification: string | null };
        sensitivePaths: { path: string }[];
      };
      outcomes.push(result.outcome);
      assert.equal(evaluated.content[0].text.includes(PATCH), false);
      assert.equal(evaluated.content[0].text.includes(LOG), false);
      assert.equal(
        result.logs.verification?.startsWith(`${daemon.home}/tasks/`),
        true
      );
      if (name === "risky")
        assert.equal(
          result.sensitivePaths[0]?.path,
          ".github/workflows/ci.yml"
        );
    }
    assert.deepEqual(outcomes, ["passed", "check_failed", "passed"]);

    const compared = await dynocapCompare(
      { names: ["good", "bad", "risky"] },
      options
    );
    assert.equal(compared.isError, undefined);
    const comparison = JSON.parse(compared.content[0].text) as {
      candidates: { outcome: string }[];
      export: unknown;
    };
    assert.deepEqual(
      comparison.candidates.map((candidate) => candidate.outcome),
      ["passed", "check_failed", "passed"]
    );
    assert.equal(comparison.export, null);
    assert.equal(compared.content[0].text.includes(PATCH), false);
    assert.equal(compared.content[0].text.includes(LOG), false);

    const selected = await dynocapCompare(
      { names: ["good", "bad", "risky"], select: "good" },
      options
    );
    const choice = JSON.parse(selected.content[0].text) as {
      export: { patch: string; hostCheckout: string; applyCommand: string };
    };
    assert.equal(choice.export.hostCheckout, "unchanged");
    assert.equal(choice.export.patch.endsWith("changes.patch"), true);
    assert.match(choice.export.applyCommand, /git apply/);
    assert.equal(selected.content[0].text.includes(PATCH), false);
    assert.deepEqual(
      daemon.runs.filter((run) => run.op === "fork").map((run) => run.name),
      ["good", "bad", "risky"]
    );

    const outsideManifest = path.join(outside, "evaluation.json");
    await fs.writeFile(outsideManifest, "{}");
    const escaped = await dynocapBaseline(outsideManifest, options);
    assert.equal(escaped.isError, true);
    assert.match(escaped.content[0].text, /outside the MCP project roots/);
    await fs.writeFile(
      manifest,
      JSON.stringify({
        schemaVersion: 1,
        project: outside,
        candidates: [{ name: "good", patch: "good.patch" }],
        command: ["true"],
        runtime: "node:24",
        deadlineSeconds: 30,
        concurrency: 1,
      })
    );
    const before = daemon.runs.length;
    const redirected = await dynocapBaseline(manifest, options);
    assert.equal(redirected.isError, true);
    assert.match(redirected.content[0].text, /outside the MCP project roots/);
    assert.equal(daemon.runs.length, before);
  } finally {
    await daemon.close();
    await fs.rm(root, { recursive: true, force: true });
    await fs.rm(outside, { recursive: true, force: true });
  }
});
