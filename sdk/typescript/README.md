# @dynocap/sdk

TypeScript client for [DynoCap](https://github.com/baires/dynocap), the local
daemon that owns Linux sandboxes on a Mac. This package is a thin client over
the daemon's Unix socket; it does not run sandboxes itself. Install and
prepare the `dynocap` CLI on the host first — see the
[getting started guide](https://github.com/baires/dynocap/blob/main/docs/tutorials/getting-started.mdx).

## Install

```sh
npm install @dynocap/sdk
```

Requires Node 20+ and a compatible signed DynoCap CLI on the same Mac. Use an SDK version that matches the CLI release. Prepare the host with `dynocap doctor --fix`.

## Usage

```ts
import { Sandbox } from "@dynocap/sdk";

const sandbox = await Sandbox.create({ name: "demo" });
const result = await sandbox.exec(["echo", "hello from Linux"]);
console.log(result.stdout, result.exitCode);
await sandbox.destroy();
```

For a project working directory with lifecycle, TTL, and result export, use
`Task` instead of a raw `Sandbox`:

```ts
import { Task } from "@dynocap/sdk";

const task = await Task.start({ projectPath: "." });
await task.exec("npm test");
const result = await task.finish();
console.log(result.resultDirectory);
```

See the [SDK API reference](https://github.com/baires/dynocap/blob/main/docs/reference/sdk-api.mdx)
for the full surface. With a matching build that includes the evaluation APIs, you can [test and compare three candidate patches](https://dynocap.dev/docs/how-to/evaluate-candidate-patches#run-the-same-evaluation-through-the-sdk).

## Local development

This package is normally installed as part of this monorepo, where
`sdk/mcp` depends on it via `file:../typescript` so changes here are picked
up immediately by local MCP builds and tests, without needing a published
version. That sibling dependency is rewritten to a real published version
only inside the release workflow, right before `@dynocap/mcp` is packed and
published — it is not something to "fix" into an npm workspace or a fixed
version locally.

## License

Apache-2.0
