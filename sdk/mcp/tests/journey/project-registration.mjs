import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";

const [project, registration] = process.argv.slice(2);
const { command, env } = JSON.parse(registration);
const client = new Client({ name: "dynocap-journey", version: "1" });
const transport = new StdioClientTransport({
  command,
  cwd: project,
  env: { PATH: process.env.PATH, ...env },
});

async function call(name, args) {
  const result = await client.callTool({ name, arguments: args });
  const text = result.content[0].text;
  assert.ok(!result.isError, text);
  return text;
}

try {
  await client.connect(transport);
  const { id } = JSON.parse(
    await call("dynocap_task_start", { projectPath: project })
  );
  const exec = (command) => call("dynocap_task_exec", { name: id, command });
  const check = 'test "$(cat answer.txt)" = 42';
  assert.match(await exec(check), /^exit 1\n/);
  assert.match(await exec("echo 42 > answer.txt"), /^exit 0\n/);
  assert.match(await exec(check), /^exit 0\n/);
  assert.match(await call("dynocap_diff", { name: id }), /answer\.txt/);
  const { patch } = JSON.parse(await call("dynocap_task_finish", { id }));
  assert.match(await readFile(patch, "utf8"), /\+42/);
} finally {
  await client.close();
}
