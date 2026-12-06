---
name: dynocap
description: >
  Run work in a local DynoCap Linux sandbox on macOS. Use when the user wants a
  disposable guest, a copied project, a verified patch, or to run untrusted
  commands, tests, or installs away from the host checkout; when several
  candidate patches need the same check run against one frozen baseline so
  the results can be compared and one exported; or when the user asks to
  connect their coding client to DynoCap. Also fires when the DynoCap CLI,
  @dynocap/sdk, or DynoCap MCP tools (dynocap_task_start, dynocap_task_exec,
  dynocap_diff, dynocap_task_finish, dynocap_baseline, dynocap_fork,
  dynocap_compare) are available.
license: Apache-2.0
compatibility: >
  macOS 13 or newer with Virtualization.framework; project tasks need Apple
  Silicon. Needs the dynocap CLI on PATH or the DynoCap MCP server connected.
---

# DynoCap

DynoCap is a local Linux sandbox on a Mac. One daemon per DynoCap home owns the sandboxes. The CLI, the TypeScript SDK, and the MCP server all talk to that daemon. There is no host directory mount and no network device unless the user asks for one.

## When to use it

Use a task when the work is a project: tests, installs, refactors, or an agent edit that should come back as a patch. Use evaluation (below) when several candidate patches need the same check against one frozen starting point. Use a raw sandbox (`dynocap run`) only for a command that does not need the project tree.

Do not use Docker, a host bind mount, or the user's checkout as the place untrusted commands run.

## Walk a project task through to a result

For “test this without touching my Mac,” use the connected MCP tools, or the corresponding CLI commands below. The daemon imports the host project into a disposable workspace and attaches a prepared, read-only runtime. The client's ordinary shell and editor still operate on the host.

1. **Start** with `dynocap_task_start` and the absolute `projectPath` (CLI: `dynocap clone SOURCE NAME`). Use the default `none` network mode. Keep the returned task ID and runtime for the rest of the work.
2. **Exec** with `dynocap_task_exec` using that ID as `name` (CLI: `dynocap exec NAME -- COMMAND`). Discover and run the project's check in `/workspace`. Record the exit code. If a fix was requested, edit through an exec in that same workspace and rerun the same check. For a test-only request, report the observed failure.
3. **Diff** with `dynocap_diff` using the task ID as `name` (CLI: `dynocap diff NAME`). Read the patch and sensitive-path findings. If the patch includes unintended edits, correct them inside the task and repeat the check and diff. An empty diff is expected for a test-only run.
4. **Finish** with `dynocap_task_finish` using the task ID as `id` (CLI: `dynocap finish NAME`) before the TTL expires, including after a failed check. A successful finish publishes the verified result on the host and destroys the sandbox. If finish fails, report the error and resolve it before claiming an export.

Report the guest command and exit code, the change or empty diff, any sensitive-path findings, and the host patch path returned by finish. If an earlier exec failed, the finished task can have phase `failed` even after a passing rerun. Report both the phase and the final check’s exit code. Identify any actions taken directly on the Mac. Leave application of the patch to the developer. Result retention starts at task creation.

## Evaluate competing patches

Use this when the user has several candidate patches for the same project and wants the same check run against each from one identical starting point, so the outcomes are comparable. This is a separate flow from a project task: nothing here mutates the host checkout, and no patch is chosen until the user agrees.

Progress:

- [ ] Write an evaluation manifest (JSON): `project`, one or more `candidates` (`name` + `patch` file path, names unique), the `command` array to run in each guest, `runtime`, `deadlineSeconds`, `concurrency`.
- [ ] Capture one baseline: `dynocap_baseline` with the manifest path (CLI: `dynocap baseline MANIFEST --json`). Keep the returned baseline ID.
- [ ] Fork each candidate by name against that baseline ID: `dynocap_fork` (CLI: `dynocap fork BASELINE_ID NAME --json`). Independent guests; safe to submit concurrently.
- [ ] Compare all candidate names: `dynocap_compare` (CLI: `dynocap compare NAME... --json`). Report each `outcome` — `passed`, `check_failed`, `patch_rejected`, `timeout`, or `infrastructure_failure` — and any sensitive-path findings. These are distinct: a failing check is never reported as a rejected patch or a timeout.
- [ ] Only if the user chooses a passed candidate, re-run compare with `select: NAME` (CLI: `--select NAME`) to export that one verified patch. Report the exported patch path and its sensitive-path findings. Leave applying it to the user.

A manifest, project, and patches outside the server's configured roots will be refused; keep them together under one directory the server can see. For MCP, read full log bodies or the complete record from the paths in the response (capped at 64 KiB) rather than assuming the inline summary is everything.

## Gotchas

- Apple Silicon and macOS 13 or newer for project tasks. The raw sandbox also documents Intel.
- Offline is the default. `filtered` is HTTPS to that runtime's registry only. `nat` is open outbound. Ask before either.
- The workspace is a copy. Never tell the user their checkout was edited. `finish` exports a patch; the user applies it.
- TTL starts at creation, includes boot, and activity does not extend it. Default is 30 minutes. Unexported work is discarded at expiry — finish or export before it runs out, not after.
- A baseline capture freezes its inputs: later edits to the project files or patches on the host do not change what a candidate forks against. Capture again to pick up new edits.
- The daemon admits a bounded number of candidates at once (two, as of this writing) across all baselines; extra forks queue in submission order rather than failing.
- `compare` reads a retained result, not a live guest — it still works after `fork` already destroyed the sandbox, and it never boots one itself.
- `@dynocap/sdk` and `@dynocap/mcp` ship in this repository. For a released CLI, use the matching published npm versions.
- The install lines are `brew install baires/tap/dynocap` and `npx skills add baires/dynocap`. That Homebrew command trusts the formula. Mention `brew trust --formula baires/tap/dynocap` only when the user wants the short name `dynocap` for a later upgrade, or when Homebrew asks for it. If `dynocap` is not on `PATH`, say so and point at that tap. A source build (`./scripts/build-macos.sh`) is the fallback from a checkout.

## CLI

```sh
dynocap clone ./project demo
dynocap exec demo -- npm test
dynocap diff demo
dynocap finish demo
```

`doctor --fix` prepares the guest image and the runtime the project already uses: `package.json` is `node:24`, `pyproject.toml` (or `uv.lock`, `requirements.txt`) is `python:3.14`, `go.mod` is `go:1.27`, otherwise `shell:1`. `clone` does not prepare a runtime by itself.

`clone` is offline unless you pass `--network filtered` or `--network nat`. After a filtered install is finished, a later clone with the same lockfile can install with no network device.

If start reports a missing prerequisite, run `dynocap doctor ./project` on the host. Review its suggested repair with the user before downloading inputs.

Also: `dynocap shell NAME`, `dynocap ls`, `dynocap inspect NAME`, `dynocap logs NAME`. Discard a live guest with `dynocap rm NAME --force`. Delete a kept result with `dynocap rm NAME --purge`.

Evaluation, one baseline then one fork per candidate:

```sh
dynocap baseline evaluation.json --json > baseline.json
dynocap fork "$(jq -er .id baseline.json)" CANDIDATE_NAME --json
dynocap compare NAME... --select WINNER --json
```

Every flag and the manifest schema are in `dynocap help`, `dynocap baseline --help`, and [the CLI reference](https://dynocap.dev/docs/reference/cli/commands).

## MCP

Use the connected DynoCap tools for guest work. If they are missing and the user asked to run a task, use the CLI workflow above. If the user asked to connect a client, run `dynocap integrate claude` (Claude Code), `dynocap integrate codex` (OpenAI Codex), or `dynocap integrate gemini` (Gemini CLI) on the Mac from the intended project. Setup needs `dynocap-mcp` on PATH. For a missing launcher, use the [checkout setup guide](https://dynocap.dev/docs/how-to/configure-mcp-server).

Follow the doctor diagnostics if setup fails. Reopen the client in the project and verify it exposes `dynocap_task_start`. To disconnect, repeat the command with `--remove`. Only commands submitted through the guest execution tools run in Linux. The client’s own shell and editor still act on the host.

| Tool                                                              | Use                                                                                                  |
| ----------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `dynocap_task_start`                                              | Copy a local project or clone a repository into a task.                                              |
| `dynocap_task_exec`                                               | Run one command in `/workspace`. Read stdout, stderr, and the exit code.                             |
| `dynocap_diff`                                                    | Read the verified patch before keeping anything.                                                     |
| `dynocap_task_finish`                                             | Export the patch and logs, then destroy the guest.                                                   |
| `dynocap_baseline`                                                | Capture an offline baseline. The manifest, project, and patches must stay inside the server roots.   |
| `dynocap_fork`                                                    | Evaluate one candidate. Read the outcome. Logs and the patch are paths, not inline text.             |
| `dynocap_compare`                                                 | Compare retained results. `select` exports one verified patch and does not change the host checkout. |
| `dynocap_ls`                                                      | List tasks.                                                                                          |
| `dynocap_rm`                                                      | Release a name. `force` discards a live guest. `purge` deletes a kept result.                        |
| `dynocap_run` / `dynocap_exec` / `dynocap_ps` / `dynocap_destroy` | A raw guest with no project workspace.                                                               |

`network` defaults to `none`. The server refuses `filtered` unless `DYNOCAP_MCP_ALLOW_FILTERED=1`, and refuses `nat` unless `DYNOCAP_MCP_ALLOW_NAT=1`. Do not tell the user to set those unless they asked for network.

The server is local. After a build it is `node sdk/mcp/dist/bin.js`, or the `dynocap-mcp` bin from that package. It speaks MCP over stdio.

## SDK

Use this when writing a program, not when the MCP tools are already available.

```ts
import { Task } from "@dynocap/sdk";

const task = await Task.start({
  name: "demo",
  projectPath: "./project",
  network: "none",
  ttlSeconds: 1800,
});

const result = await task.exec("npm test");
const preview = await task.diff();
const finished = await task.finish();
```

`Task.start` talks to `~/.dynocap/daemon.sock` (mode `0600`). `result.exitCode` is the guest status. `finished.resultDirectory` identifies the host result directory containing `changes.patch`. The guest is gone after `finish`.

Evaluation has its own functions: `captureBaseline(manifestPath)`, `forkCandidate(baselineId, name)`, `compareCandidates(names, { select })`. Full signatures and return types are in [the SDK reference](https://dynocap.dev/docs/reference/sdk-api#candidate-evaluation).

Use the matching `@dynocap/sdk` release, or link `file:./sdk/typescript` when testing checkout changes. A raw guest, with no project copy, is the `Sandbox` class: `Sandbox.create`, `exec`, `destroy`.

## Words

Say sandbox, task, daemon, runtime, workspace, and result. A task is a sandbox with a copied project. A result is what `finish` keeps after the guest is destroyed. The TTL is not a timeout, and the workspace is not the host checkout.

For evaluation: a baseline is the one frozen starting point; a candidate is one named patch forked against it; an outcome is its classification (`passed`, `check_failed`, `patch_rejected`, `timeout`, `infrastructure_failure`), not a pass/fail boolean.
