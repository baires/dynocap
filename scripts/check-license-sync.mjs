#!/usr/bin/env node
// Fails if any published package's LICENSE copy has drifted from the root
// LICENSE. npm cannot reach outside a package directory into its tarball, so
// each publishable package keeps its own byte-identical copy.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const source = fs.readFileSync(path.join(root, "LICENSE"), "utf8");
const copies = ["sdk/typescript/LICENSE", "sdk/mcp/LICENSE"];

const drifted = copies.filter(
  (relative) => fs.readFileSync(path.join(root, relative), "utf8") !== source
);

if (drifted.length > 0) {
  console.error(
    `LICENSE drifted from root in: ${drifted.join(", ")}\nCopy the root LICENSE over each path above.`
  );
  process.exit(1);
}
