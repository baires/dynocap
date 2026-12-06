import fs from "node:fs/promises";
import path from "node:path";

import { SandboxError } from "./lib/errors.ts";
import { resolveHome } from "./lib/paths.ts";
import { taskOperation } from "./lib/tasks.ts";

type HomeOptions = { home?: string };

export type SensitivePath = { path: string; kind: string; reason: string };

export type EvaluationBaseline = {
  schemaVersion: number;
  id: string;
  directory: string;
  workspaceSHA256: string;
  historySHA256: string | null;
  runtimeDigest: string;
  patchDigests: Record<string, string>;
  expiresAtUnix: number;
};

export type CandidateLogs = {
  patch: string | null;
  verification: string | null;
};

export type CandidateResult = {
  schemaVersion: number;
  id: string;
  baseline: string;
  name: string;
  patchDigest: string;
  runtime: string;
  command: string[];
  outcome: string;
  exitCode: number | null;
  patchApplied: boolean;
  durationMS: number;
  sensitivePaths: SensitivePath[];
  logs: CandidateLogs;
  resultDirectory: string;
  expiresAtUnix: number;
  workspaceMode: string | null;
  message: string | null;
};

export type CandidateSummary = {
  name: string;
  id: string;
  baseline: string;
  outcome: string;
  exitCode: number | null;
  durationMS: number;
  patchApplied: boolean;
  patchDigest: string;
  sensitivePaths: SensitivePath[];
  resultDirectory: string;
  expiresAtUnix: number;
};

export type CandidateExport = {
  name: string;
  id: string;
  outcome: string;
  patch: string;
  patchDigest: string;
  applyCommand: string;
  sensitivePaths: SensitivePath[];
  hostCheckout: string;
  resultDirectory: string;
  expiresAtUnix: number;
};

export type CandidateComparison = {
  schemaVersion: number;
  candidates: CandidateSummary[];
  export: CandidateExport | null;
};

/** Capture an immutable baseline from an evaluation manifest. The manifest path is sent to the daemon. */
export async function captureBaseline(
  manifestPath: string,
  options: HomeOptions = {}
): Promise<EvaluationBaseline> {
  const home = resolveHome(options.home);
  const value = await taskOperation(home, {
    op: "baseline",
    manifestPath: path.resolve(manifestPath),
  });
  return readBaseline(value, home);
}

/** Evaluate one named candidate from a retained baseline. The guest is destroyed before this returns. */
export async function forkCandidate(
  baseline: string,
  name: string,
  options: HomeOptions = {}
): Promise<CandidateResult> {
  const home = resolveHome(options.home);
  const value = await taskOperation(home, { op: "fork", id: baseline, name });
  return readResult(value, home);
}

/**
 * Compare retained candidate results. `select` exports that candidate's verified patch into its
 * result directory and does not modify the host checkout.
 */
export async function compareCandidates(
  names: readonly string[],
  options: HomeOptions & { select?: string } = {}
): Promise<CandidateComparison> {
  if (names.length === 0)
    throw new SandboxError("daemon", "compare requires at least one candidate");
  const home = resolveHome(options.home);
  const value = await taskOperation(home, {
    op: "compare",
    argv: [...names],
    ...(options.select === undefined ? {} : { name: options.select }),
  });
  return readComparison(value, home);
}

async function readBaseline(
  value: unknown,
  home: string
): Promise<EvaluationBaseline> {
  const body = record(value, "baseline");
  const digests = body.patchDigests;
  if (
    !digests ||
    typeof digests !== "object" ||
    Array.isArray(digests) ||
    !Object.values(digests).every((item) => typeof item === "string")
  ) {
    throw new SandboxError("daemon", "invalid baseline response");
  }
  return {
    schemaVersion: version(body),
    id: text(body, "id"),
    directory: await confine(home, text(body, "directory")),
    workspaceSHA256: text(body, "workspaceSHA256"),
    historySHA256: textOrNull(body, "historySHA256"),
    runtimeDigest: text(body, "runtimeDigest"),
    patchDigests: digests as Record<string, string>,
    expiresAtUnix: integer(body, "expiresAtUnix"),
  };
}

async function readResult(
  value: unknown,
  home: string
): Promise<CandidateResult> {
  const body = record(value, "candidate result");
  const command = body.command;
  if (
    !Array.isArray(command) ||
    !command.every((item) => typeof item === "string")
  ) {
    throw new SandboxError("daemon", "invalid candidate result");
  }
  const logs = record(body.logs, "candidate logs");
  return {
    schemaVersion: version(body),
    id: text(body, "id"),
    baseline: text(body, "baseline"),
    name: text(body, "name"),
    patchDigest: text(body, "patchDigest"),
    runtime: text(body, "runtime"),
    command,
    outcome: text(body, "outcome"),
    exitCode: integerOrNull(body, "exitCode"),
    patchApplied: flag(body, "patchApplied"),
    durationMS: integer(body, "durationMS"),
    sensitivePaths: findings(body.sensitivePaths),
    logs: {
      patch: await confineOptional(home, logs.patch),
      verification: await confineOptional(home, logs.verification),
    },
    resultDirectory: await confine(home, text(body, "resultDirectory")),
    expiresAtUnix: integer(body, "expiresAtUnix"),
    workspaceMode: textOrNull(body, "workspaceMode"),
    message: textOrNull(body, "message"),
  };
}

async function readComparison(
  value: unknown,
  home: string
): Promise<CandidateComparison> {
  const body = record(value, "comparison");
  if (!Array.isArray(body.candidates))
    throw new SandboxError("daemon", "invalid comparison");
  const candidates: CandidateSummary[] = [];
  for (const item of body.candidates) {
    const candidate = record(item, "candidate summary");
    candidates.push({
      name: text(candidate, "name"),
      id: text(candidate, "id"),
      baseline: text(candidate, "baseline"),
      outcome: text(candidate, "outcome"),
      exitCode: integerOrNull(candidate, "exitCode"),
      durationMS: integer(candidate, "durationMS"),
      patchApplied: flag(candidate, "patchApplied"),
      patchDigest: text(candidate, "patchDigest"),
      sensitivePaths: findings(candidate.sensitivePaths),
      resultDirectory: await confine(home, text(candidate, "resultDirectory")),
      expiresAtUnix: integer(candidate, "expiresAtUnix"),
    });
  }
  return {
    schemaVersion: version(body),
    candidates,
    export: body.export === null ? null : await readExport(body.export, home),
  };
}

async function readExport(
  value: unknown,
  home: string
): Promise<CandidateExport> {
  const body = record(value, "candidate export");
  return {
    name: text(body, "name"),
    id: text(body, "id"),
    outcome: text(body, "outcome"),
    patch: await confine(home, text(body, "patch")),
    patchDigest: text(body, "patchDigest"),
    applyCommand: text(body, "applyCommand"),
    sensitivePaths: findings(body.sensitivePaths),
    hostCheckout: text(body, "hostCheckout"),
    resultDirectory: await confine(home, text(body, "resultDirectory")),
    expiresAtUnix: integer(body, "expiresAtUnix"),
  };
}

async function confine(home: string, value: string): Promise<string> {
  if (!path.isAbsolute(value))
    throw new SandboxError("daemon", "host path is not absolute");
  const root = await taskRoot(home);
  const lexical = path.resolve(value);
  if (!inside(root, lexical))
    throw new SandboxError(
      "daemon",
      `host path is outside the daemon task root: ${lexical}`
    );
  try {
    const real = await fs.realpath(lexical);
    if (!inside(root, real))
      throw new SandboxError(
        "daemon",
        `host path is outside the daemon task root: ${real}`
      );
    return real;
  } catch (error) {
    if (error instanceof SandboxError) throw error;
    return lexical;
  }
}

async function confineOptional(
  home: string,
  value: unknown
): Promise<string | null> {
  if (value === null) return null;
  if (typeof value !== "string")
    throw new SandboxError("daemon", "invalid host path");
  return confine(home, value);
}

async function taskRoot(home: string): Promise<string> {
  const lexical = path.resolve(home, "tasks");
  try {
    return await fs.realpath(lexical);
  } catch {
    return lexical;
  }
}

function inside(root: string, candidate: string): boolean {
  const relative = path.relative(root, candidate);
  return (
    relative !== "" &&
    relative !== ".." &&
    !relative.startsWith(`..${path.sep}`) &&
    !path.isAbsolute(relative)
  );
}

function record(value: unknown, label: string): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new SandboxError("daemon", `invalid ${label}`);
  return value as Record<string, unknown>;
}

function version(body: Record<string, unknown>): number {
  if (body.schemaVersion !== 1)
    throw new SandboxError("daemon", "unsupported evaluation schema");
  return 1;
}

function text(body: Record<string, unknown>, key: string): string {
  const value = body[key];
  if (typeof value !== "string")
    throw new SandboxError("daemon", `invalid evaluation field ${key}`);
  return value;
}

function textOrNull(body: Record<string, unknown>, key: string): string | null {
  const value = body[key];
  if (value === null) return null;
  if (typeof value !== "string")
    throw new SandboxError("daemon", `invalid evaluation field ${key}`);
  return value;
}

function integer(body: Record<string, unknown>, key: string): number {
  const value = body[key];
  if (typeof value !== "number" || !Number.isInteger(value))
    throw new SandboxError("daemon", `invalid evaluation field ${key}`);
  return value;
}

function integerOrNull(
  body: Record<string, unknown>,
  key: string
): number | null {
  if (body[key] === null) return null;
  return integer(body, key);
}

function flag(body: Record<string, unknown>, key: string): boolean {
  const value = body[key];
  if (typeof value !== "boolean")
    throw new SandboxError("daemon", `invalid evaluation field ${key}`);
  return value;
}

function findings(value: unknown): SensitivePath[] {
  if (!Array.isArray(value))
    throw new SandboxError("daemon", "invalid sensitive paths");
  return value.map((item) => {
    const finding = record(item, "sensitive path");
    return {
      path: text(finding, "path"),
      kind: text(finding, "kind"),
      reason: text(finding, "reason"),
    };
  });
}
