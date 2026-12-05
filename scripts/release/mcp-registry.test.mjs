import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  releaseManifest,
  validate,
  verifiedPackageVersion,
} from "./mcp-registry.mjs";

const read = (file) =>
  JSON.parse(readFileSync(new URL("../../sdk/mcp/" + file, import.meta.url)));
const manifest = read("server.json");
const pkg = read("package.json");

test("manifest pins the owned npm package and stdio launch", () => {
  validate(manifest, pkg, pkg.version);
  for (const change of [
    { mcpName: undefined },
    { name: "@other/mcp" },
    { version: "99.0.0" },
  ]) {
    assert.throws(() => validate(manifest, { ...pkg, ...change }, pkg.version));
  }
});

test("an exact lookup must resolve the expected launch and active release", () => {
  assert.equal(
    verifiedPackageVersion({ server: manifest }, manifest),
    pkg.version
  );
  for (const change of [
    { version: "99.0.0" },
    { identifier: "@other/mcp" },
    { transport: { type: "streamable-http" } },
    { packageArguments: [{ type: "positional", value: "other" }] },
  ]) {
    const server = {
      ...manifest,
      packages: [{ ...manifest.packages[0], ...change }],
    };
    assert.throws(() => verifiedPackageVersion({ server }, manifest));
  }
  assert.throws(() =>
    verifiedPackageVersion(
      {
        server: manifest,
        _meta: {
          "io.modelcontextprotocol.registry/official": { status: "deprecated" },
        },
      },
      manifest
    )
  );
});

test("a new tag updates both manifest versions and must already exist on npm", () => {
  const version = "1.2.3";
  const release = releaseManifest({ ...pkg, version }, version);
  assert.equal(release.version, version);
  assert.equal(release.packages[0].version, version);
  assert.throws(() => releaseManifest(pkg, version));
});
