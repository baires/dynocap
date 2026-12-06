import assert from "node:assert/strict";
import test from "node:test";

import {
  captureBaseline,
  compareCandidates,
  forkCandidate,
} from "../src/index.ts";
import { fakeDaemon } from "./daemon.ts";

test("baseline, fork, and compare use the daemon operations and keep paths in the task root", async () => {
  const daemon = await fakeDaemon();
  try {
    const baseline = await captureBaseline("evaluation.json", {
      home: daemon.home,
    });
    assert.equal(daemon.runs[0]?.op, "baseline");
    assert.equal(
      daemon.runs[0]?.manifestPath?.toString().endsWith("/evaluation.json"),
      true
    );
    assert.equal(baseline.id, "task-baseline");
    assert.equal(baseline.directory.startsWith(`${daemon.home}/tasks/`), true);

    const good = await forkCandidate(baseline.id, "good", {
      home: daemon.home,
    });
    assert.equal(daemon.runs.at(-1)?.op, "fork");
    assert.equal(daemon.runs.at(-1)?.id, baseline.id);
    assert.equal(daemon.runs.at(-1)?.name, "good");
    assert.equal(good.outcome, "passed");
    assert.equal(
      good.logs.verification?.startsWith(`${daemon.home}/tasks/`),
      true
    );

    const risky = await forkCandidate(baseline.id, "risky", {
      home: daemon.home,
    });
    assert.equal(risky.sensitivePaths[0]?.path, ".github/workflows/ci.yml");

    const compared = await compareCandidates(["good", "bad", "risky"], {
      home: daemon.home,
    });
    assert.equal(daemon.runs.at(-1)?.op, "compare");
    assert.deepEqual(daemon.runs.at(-1)?.argv, ["good", "bad", "risky"]);
    assert.equal(Object.hasOwn(daemon.runs.at(-1) ?? {}, "name"), false);
    assert.equal(compared.export, null);
    assert.deepEqual(
      compared.candidates.map((candidate) => candidate.outcome),
      ["passed", "check_failed", "passed"]
    );

    const selected = await compareCandidates(["good", "bad", "risky"], {
      home: daemon.home,
      select: "good",
    });
    assert.equal(daemon.runs.at(-1)?.name, "good");
    assert.equal(selected.export?.hostCheckout, "unchanged");
    assert.equal(selected.export?.patch.endsWith("/changes.patch"), true);
    assert.equal(
      selected.export?.patch.startsWith(`${daemon.home}/tasks/`),
      true
    );
  } finally {
    await daemon.close();
  }
});

test("evaluation paths outside the daemon task root are refused", async () => {
  const daemon = await fakeDaemon({ escapeEvaluationPaths: true });
  try {
    await assert.rejects(
      captureBaseline("evaluation.json", { home: daemon.home }),
      /outside the daemon task root/
    );
    await assert.rejects(
      forkCandidate("task-baseline", "good", { home: daemon.home }),
      /outside the daemon task root/
    );
    await assert.rejects(
      compareCandidates(["good"], { home: daemon.home, select: "good" }),
      /outside the daemon task root/
    );
  } finally {
    await daemon.close();
  }
});
