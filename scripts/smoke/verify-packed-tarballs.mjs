#!/usr/bin/env node
// Installs @dynocap/sdk (and, unless --sdk-only, @dynocap/mcp) into a
// scratch project outside this checkout and proves they work there: the
// SDK's type declarations resolve and compile, and the MCP package's stdio
// binary answers initialize and tools/list. Nothing under the scratch
// node_modules may be a symlink back into this repository.
//
// Usage:
//   node scripts/smoke/verify-packed-tarballs.mjs --tarballs <sdk.tgz> [mcp.tgz]
//   node scripts/smoke/verify-packed-tarballs.mjs --registry <sdk-version> [mcp-version]
//   node scripts/smoke/verify-packed-tarballs.mjs --tarballs --sdk-only <sdk.tgz>
//   node scripts/smoke/verify-packed-tarballs.mjs --registry --sdk-only <sdk-version>
//
// --tarballs installs the given packed .tgz file(s) directly (run this
// locally before the first public publish). --registry installs the given
// version(s) from the real npm registry (run this in CI right after
// publish). --sdk-only skips @dynocap/mcp entirely — use it right after
// publishing the SDK, before @dynocap/mcp has been published in the same
// release.
//
// For --tarballs with both packages, pack @dynocap/mcp with its
// @dynocap/sdk dependency already rewritten to a version or path the SDK
// tarball actually satisfies (the release workflow rewrites it to the exact
// published version; locally you can point it at the SDK tarball's own path
// with `npm pkg set dependencies.@dynocap/sdk=file:/abs/path/to/dynocap-sdk-X.Y.Z.tgz`
// before `npm pack`). A tarball still declaring dependencies.@dynocap/sdk as
// file:../typescript is not installable outside this checkout and will fail
// here on purpose — that is the mistake this script exists to catch.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const checkout = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  ".."
);

function usage() {
  throw new Error(
    "node scripts/smoke/verify-packed-tarballs.mjs --tarballs SDK.tgz [MCP.tgz]\n" +
      "node scripts/smoke/verify-packed-tarballs.mjs --registry SDK_VERSION [MCP_VERSION]\n" +
      "Add --sdk-only before the version/tarball arguments to skip @dynocap/mcp."
  );
}

const rawArgs = process.argv.slice(2);
const mode = rawArgs[0];
const sdkOnly = rawArgs[1] === "--sdk-only";
const [first, second] = rawArgs.slice(sdkOnly ? 2 : 1);
if ((mode !== "--tarballs" && mode !== "--registry") || !first) usage();
if (!sdkOnly && !second) usage();

const sdkSource =
  mode === "--tarballs" ? path.resolve(first) : `@dynocap/sdk@${first}`;
const mcpSource = sdkOnly
  ? undefined
  : mode === "--tarballs"
    ? path.resolve(second)
    : `@dynocap/mcp@${second}`;

if (mode === "--tarballs") {
  for (const tarball of [sdkSource, mcpSource].filter(Boolean)) {
    if (!fs.existsSync(tarball))
      throw new Error(`tarball not found: ${tarball}`);
  }
}

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "dynocap-smoke-"));
console.log(`scratch project: ${scratch}`);

function run(command, args, options = {}) {
  console.log(`+ ${command} ${args.join(" ")}`);
  execFileSync(command, args, {
    cwd: scratch,
    stdio: "inherit",
    ...options,
  });
}

function assertNoRepoSymlink(packageName) {
  const target = path.join(scratch, "node_modules", "@dynocap", packageName);
  const resolved = fs.realpathSync(target);
  const relativeToCheckout = path.relative(checkout, resolved);
  const insideCheckout =
    relativeToCheckout !== "" &&
    !relativeToCheckout.startsWith(`..${path.sep}`) &&
    relativeToCheckout !== ".." &&
    !path.isAbsolute(relativeToCheckout);
  if (insideCheckout) {
    throw new Error(
      `node_modules/@dynocap/${packageName} resolved into this checkout (${resolved}); it must install from ${mode === "--tarballs" ? "the packed tarball" : "the registry"} only`
    );
  }
}

async function verifyMcpStdio() {
  const { Client } = await import(
    path.join(
      scratch,
      "node_modules",
      "@modelcontextprotocol",
      "sdk",
      "dist",
      "esm",
      "client",
      "index.js"
    )
  );
  const { StdioClientTransport } = await import(
    path.join(
      scratch,
      "node_modules",
      "@modelcontextprotocol",
      "sdk",
      "dist",
      "esm",
      "client",
      "stdio.js"
    )
  );
  const bin = path.join(scratch, "node_modules", ".bin", "dynocap-mcp");
  if (!fs.existsSync(bin)) throw new Error(`missing installed bin: ${bin}`);
  const transport = new StdioClientTransport({ command: bin, args: [] });
  const client = new Client({
    name: "verify-packed-tarballs",
    version: "0.0.0",
  });
  await client.connect(transport);
  const tools = await client.listTools();
  if (!Array.isArray(tools.tools) || tools.tools.length === 0) {
    throw new Error("tools/list returned no tools");
  }
  console.log(`tools/list: ${tools.tools.map((tool) => tool.name).join(", ")}`);
  await client.close();
}

function writeTypedConsumer() {
  const consumerDir = path.join(scratch, "consumer");
  fs.mkdirSync(consumerDir);
  fs.writeFileSync(
    path.join(consumerDir, "package.json"),
    JSON.stringify({ type: "module" }, null, 2)
  );
  fs.writeFileSync(
    path.join(consumerDir, "tsconfig.json"),
    JSON.stringify(
      {
        compilerOptions: {
          target: "ES2022",
          module: "Node16",
          moduleResolution: "Node16",
          strict: true,
          noEmit: true,
          skipLibCheck: true,
          types: ["node"],
        },
        include: ["index.ts"],
      },
      null,
      2
    )
  );
  fs.writeFileSync(
    path.join(consumerDir, "index.ts"),
    [
      'import { Sandbox, SandboxError } from "@dynocap/sdk";',
      "",
      "export async function run(): Promise<void> {",
      '  const sandbox = await Sandbox.create({ name: "smoke" });',
      "  const result = await sandbox.exec(['echo', 'hi']);",
      "  const exitCode: number = result.exitCode;",
      "  const error: SandboxError | undefined = undefined;",
      "  void exitCode;",
      "  void error;",
      "  void sandbox;",
      "}",
      "",
    ].join("\n")
  );
  return consumerDir;
}

run("npm", ["init", "-y"]);
// Installed one at a time, not together: @dynocap/mcp must resolve its own
// declared dependency on @dynocap/sdk unaided. Installing both tarballs in
// one command would let npm's flat node_modules paper over a broken or
// unrewritten dependency spec in the packed MCP manifest.
run("npm", ["install", sdkSource]);
if (mcpSource) run("npm", ["install", mcpSource]);
run("npm", ["install", "--no-save", "typescript@^7.0.2", "@types/node@^20"]);

assertNoRepoSymlink("sdk");
if (mcpSource) assertNoRepoSymlink("mcp");

const consumerDir = writeTypedConsumer();
run(path.join(scratch, "node_modules", ".bin", "tsc"), ["-p", "."], {
  cwd: consumerDir,
});

if (mcpSource) await verifyMcpStdio();

console.log(
  mcpSource
    ? `PASS: ${sdkSource} and ${mcpSource} verified from a clean consumer`
    : `PASS: ${sdkSource} verified from a clean consumer`
);
fs.rmSync(scratch, { recursive: true, force: true });
