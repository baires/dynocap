import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

const readJson = (file) => JSON.parse(readFileSync(file, "utf8"));
const template = readJson(
  new URL("../../sdk/mcp/server.json", import.meta.url)
);
const local = readJson(new URL("../../sdk/mcp/package.json", import.meta.url));

export function validate(manifest, npm, version) {
  assert.equal(manifest.name, "io.github.baires/dynocap");
  assert.equal(
    manifest.name,
    npm.mcpName,
    "npm mcpName must match the registry name"
  );
  assert.equal(manifest.version, version);
  assert.equal(npm.version, version);
  assert.ok(npm.bin?.["dynocap-mcp"], "missing dynocap-mcp executable");
  assert.deepEqual(manifest.packages, [
    {
      registryType: "npm",
      registryBaseUrl: "https://registry.npmjs.org",
      identifier: npm.name,
      version,
      runtimeHint: "npx",
      transport: { type: "stdio" },
    },
  ]);
  assert.equal(manifest.remotes, undefined);
}

export function releaseManifest(npm, version) {
  const manifest = structuredClone(template);
  manifest.version = version;
  manifest.packages[0].version = version;
  validate(manifest, npm, version);
  return manifest;
}

export function verifiedPackageVersion(record, expected) {
  const server = record.server;
  const status =
    record._meta?.["io.modelcontextprotocol.registry/official"]?.status;
  if (status !== undefined) assert.equal(status, "active");
  validate(server, { ...local, version: expected.version }, expected.version);
  for (const key of [
    "name",
    "title",
    "description",
    "repository",
    "websiteUrl",
  ]) {
    assert.deepEqual(server[key], expected[key], `registry mismatch: ${key}`);
  }
  return server.packages[0].version;
}

async function getJson(url, allowMissing = false) {
  const res = await fetch(url, { signal: AbortSignal.timeout(30000) });
  if (allowMissing && res.status === 404) return null;
  if (!res.ok) throw new Error(`GET ${url}: ${res.status}`);
  return res.json();
}

async function main([mode, version, file]) {
  validate(template, local, local.version);
  if (mode === "check") return;
  assert.match(version, /^\d+\.\d+\.\d+$/);
  if (mode === "prepare") {
    const npm = await getJson(
      `https://registry.npmjs.org/${encodeURIComponent(local.name)}/${version}`
    );
    const manifest = releaseManifest(npm, version);
    writeFileSync(file, JSON.stringify(manifest, null, 2) + "\n");
    return;
  }
  assert.ok(["lookup", "verify"].includes(mode));
  const expected = readJson(file);
  const url = `https://registry.modelcontextprotocol.io/v0.1/servers/${encodeURIComponent(expected.name)}/versions/${version}`;
  for (let attempt = 0; attempt < 12; attempt++) {
    const record = await getJson(url, true);
    if (record !== null) {
      console.log(verifiedPackageVersion(record, expected));
      return;
    }
    if (mode === "lookup") return; // Empty stdout means publish this version.
    if (attempt < 11) await delay(5000);
  }
  throw new Error(`No registry entry at ${url}`);
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(process.argv[1]).href
) {
  await main(process.argv.slice(2));
}
