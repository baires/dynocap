# @dynocap/mcp

An MCP server exposing [DynoCap](https://github.com/baires/dynocap) sandboxes
to any MCP-compatible coding agent (Claude Code, and others). It calls
[`@dynocap/sdk`](https://www.npmjs.com/package/@dynocap/sdk) rather than
speaking the daemon socket itself. Install and prepare the `dynocap` CLI on
the host first — see the
[getting started guide](https://github.com/baires/dynocap/blob/main/docs/tutorials/getting-started.mdx).

## Install

```sh
npx @dynocap/mcp
```

or register it with your MCP client's own configuration, pointing at
`dynocap-mcp` (installed via `npm install -g @dynocap/mcp`, or run through
`npx`). Requires Node 20+ and a running `dynocap` daemon on the host.

## Configuration

The server reads its policy from environment variables set by the MCP
client, not from command-line flags:

| Variable                     | Effect                                                                                                                          |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `DYNOCAP_MCP_ROOTS`          | `PATH`-delimiter-separated list of directories a task's `projectPath` may be under. Defaults to the server's working directory. |
| `DYNOCAP_MCP_GIT_HOSTS`      | Comma-separated list of hosts a `repositoryUrl` may name. Defaults to `github.com`, `gitlab.com`, `bitbucket.org`.              |
| `DYNOCAP_MCP_ALLOW_NAT`      | Set to `1` to let a caller request unrestricted outbound networking for a sandbox.                                              |
| `DYNOCAP_MCP_ALLOW_FILTERED` | Set to `1` to let a caller request filtered networking (a runtime's package registry, plus a task's Git host).                  |
| `DYNOCAP_MCP_ALLOW_SSH_KEY`  | Set to `1` to let a caller name an SSH key file for a Git clone.                                                                |

Everything a sandbox does happens inside the guest; only configured project
roots, Git hosts, and (if allowed) one SSH key path are ever read from the
host.

See the [MCP tools reference](https://github.com/baires/dynocap/blob/main/docs/reference/mcp-tools.mdx)
for the full tool list and their inputs.

## Local development

This package depends on `@dynocap/sdk` via `file:../typescript` in this
monorepo so local builds and tests pick up SDK changes immediately. That
dependency is rewritten to the matching published version only inside the
release workflow, right before this package is packed and published — it is
not something to "fix" into an npm workspace or a fixed version locally.

## License

Apache-2.0
