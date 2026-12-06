# @dynocap/mcp

An MCP server exposing [DynoCap](https://github.com/baires/dynocap) sandboxes
to any MCP-compatible coding agent. It calls
[`@dynocap/sdk`](https://www.npmjs.com/package/@dynocap/sdk) rather than
speaking the daemon socket itself. Install and prepare the `dynocap` CLI on
the host first — see the
[getting started guide](https://github.com/baires/dynocap/blob/main/docs/tutorials/getting-started.mdx).

Install the release matching your signed CLI on the local Apple Silicon Mac, for example `npm install --global @dynocap/mcp@0.4.0`. Prepare the project runtime with `dynocap doctor --fix .`. Registry-enabled releases use the official MCP Registry name `io.github.baires/dynocap`.

## Connect a client

Version 0.4.0 supports [manual stdio setup](https://dynocap.dev/docs/how-to/configure-mcp-server#manual-setup-for-other-clients). Automatic registration was added after that release. With Node 20+, a signed CLI that includes `integrate`, a prepared runtime, and a matching `dynocap-mcp` launcher on PATH, run the command for your coding client from the project directory:

```sh
dynocap integrate claude  # Claude Code
dynocap integrate codex   # OpenAI Codex (Python 3.11+ required for setup)
dynocap integrate gemini  # Gemini CLI
```

Reopen the client in that project. Repeat the chosen command with `--remove` to disconnect. For checkout build instructions or manual registration in other stdio clients, see the [MCP setup guide](https://dynocap.dev/docs/how-to/configure-mcp-server).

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

Project roots constrain local imports. The MCP server uses the selected DynoCap daemon home for task operations. The client’s own shell and editing tools retain their host permissions.

See the [MCP tools reference](https://github.com/baires/dynocap/blob/main/docs/reference/mcp-tools.mdx)
for the full tool list and their inputs. With a matching build that includes the evaluation tools, you can [test and compare three candidate patches](https://dynocap.dev/docs/how-to/evaluate-candidate-patches#ask-an-mcp-connected-agent-to-evaluate-the-patches).

## Local development

This package depends on `@dynocap/sdk` via `file:../typescript` in this
monorepo so local builds and tests pick up SDK changes immediately. That
dependency is rewritten to the matching published version only inside the
release workflow, right before this package is packed and published — it is
not something to "fix" into an npm workspace or a fixed version locally.

## License

Apache-2.0
