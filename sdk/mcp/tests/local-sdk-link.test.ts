import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const here = path.dirname(fileURLToPath(import.meta.url));
const sdkInNodeModules = path.join(
  here,
  "..",
  "node_modules",
  "@dynocap",
  "sdk"
);

test("@dynocap/sdk resolves to the local linked build, not a registry copy", () => {
  const stats = fs.lstatSync(sdkInNodeModules);
  assert.equal(
    stats.isSymbolicLink(),
    true,
    "expected node_modules/@dynocap/sdk to be the file: symlink into sdk/typescript used for local development"
  );
  const target = fs.realpathSync(sdkInNodeModules);
  assert.equal(
    target,
    fs.realpathSync(path.join(here, "..", "..", "typescript"))
  );
});
