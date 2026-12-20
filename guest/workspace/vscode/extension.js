const vscode = require("vscode");
const { execFile } = require("node:child_process");
const session = require("./session.json");
const { FileSystemError: ErrorFS, FileType, FileChangeType: Change } = vscode;
const limit = 512 * 1024;
const args = ["--home", session.home];

// Opening a wide directory can generate many simultaneous stat calls.
// Bound the number of local CLI processes and pending guest operations.
let slots = 4;
const waiting = [];
async function invoke(command, input) {
  if (slots > 0) slots--;
  else {
    if (waiting.length >= 256)
      throw ErrorFS.Unavailable("Editor busy. Retry the operation.");
    await new Promise((resolve) => waiting.push(resolve));
  }
  try {
    restricted();
    return await runCLI(command, input);
  } finally {
    if (waiting.length) waiting.shift()();
    else slots++;
  }
}

function runCLI(command, input) {
  return new Promise((resolve, reject) => {
    const proc = execFile(
      session.binary,
      [...args, ...command],
      {
        cwd: "/",
        maxBuffer: 1024 * 1024,
        timeout: input ? 15000 : 0,
      },
      (error, stdout) => {
        if (!error) {
          try {
            return resolve(JSON.parse(stdout));
          } catch {}
        }
        reject(
          ErrorFS.Unavailable(
            "Check the task with dynocap inspect. It may be busy, stopped or expired."
          )
        );
      }
    );
    proc.stdin?.on("error", () => {});
    proc.stdin?.end(input);
  });
}

function allowed(name) {
  return (
    typeof name === "string" &&
    name.length > 0 &&
    name !== "." &&
    name !== ".." &&
    !/[\/\\\x00-\x1f\x7f]/u.test(name) &&
    !/^\.(git|vscode|vscode-insiders)$/i.test(name)
  );
}

// VS Code can implicitly trust custom schemes. Use its virtual workspace
// scheme with a fresh authority, and fail closed if trust ever changes.
function restricted() {
  if (vscode.workspace.isTrusted) {
    throw ErrorFS.NoPermissions(
      "DynoCap requires Restricted Mode. Reattach in a fresh window."
    );
  }
}

function relative(uri) {
  restricted();
  if (
    uri.scheme !== "vscode-vfs" ||
    uri.authority !== session.id ||
    uri.query ||
    uri.fragment ||
    !uri.path.startsWith("/")
  )
    throw ErrorFS.NoPermissions(uri);
  if (uri.path === "/") return ".";
  const parts = uri.path.slice(1).split("/");
  if (!parts.every(allowed)) throw ErrorFS.FileNotFound(uri);
  return parts.join("/");
}

async function request(op, uri, fields) {
  const response = await invoke(
    ["_editor", session.id],
    JSON.stringify({ op, path: relative(uri), ...fields })
  );
  if (!response || typeof response !== "object" || Array.isArray(response)) {
    throw ErrorFS.Unavailable(uri);
  }
  switch (response.error) {
    case undefined:
      if (
        !["list", "read", "stat"].includes(op) &&
        Object.keys(response).length
      ) {
        throw ErrorFS.Unavailable(uri);
      }
      return response;
    case "exists":
      throw ErrorFS.FileExists(uri);
    case "missing":
      throw ErrorFS.FileNotFound(uri);
    case "large":
      throw ErrorFS.Unavailable(
        "File exceeds 512 KiB or directory exceeds 10,000 entries."
      );
    case "nonempty":
      throw ErrorFS.NoPermissions("Only empty directories can be removed.");
    default:
      throw ErrorFS.NoPermissions(uri);
  }
}

const type = (directory) => (directory ? FileType.Directory : FileType.File);
function filesystem(events) {
  const notify = (uri, type) => events.fire([{ uri, type }]);
  return {
    onDidChangeFile: events.event,
    watch() {
      return new vscode.Disposable(() => {});
    },
    async stat(uri) {
      const { directory, size, ctime, mtime } = await request("stat", uri);
      if (
        typeof directory !== "boolean" ||
        ![size, ctime, mtime].every(Number.isSafeInteger)
      )
        throw ErrorFS.Unavailable(uri);
      return { type: type(directory), size, ctime, mtime };
    },
    async readDirectory(uri) {
      const { entries } = await request("list", uri);
      if (!Array.isArray(entries) || entries.length > 10000)
        throw ErrorFS.Unavailable(uri);
      return entries.map((entry) => {
        if (
          !Array.isArray(entry) ||
          !allowed(entry[0]) ||
          typeof entry[1] !== "boolean"
        )
          throw ErrorFS.Unavailable(uri);
        return [entry[0], type(entry[1])];
      });
    },
    async readFile(uri) {
      const { data } = await request("read", uri);
      if (typeof data !== "string") throw ErrorFS.Unavailable(uri);
      const bytes = Buffer.from(data, "base64");
      if (bytes.length > limit || bytes.toString("base64") !== data)
        throw ErrorFS.Unavailable(uri);
      return bytes;
    },
    async writeFile(uri, content, options) {
      if (content.byteLength > limit)
        throw ErrorFS.Unavailable("Save limit is 512 KiB.");
      await request("write", uri, {
        data: Buffer.from(content).toString("base64"),
        create: options.create,
        overwrite: options.overwrite,
      });
      notify(uri, Change.Changed);
    },
    async createDirectory(uri) {
      await request("mkdir", uri);
      notify(uri, Change.Created);
    },
    async rename(uri, destination, options) {
      await request("rename", uri, {
        target: relative(destination),
        overwrite: options.overwrite,
      });
      notify(uri, Change.Deleted);
      notify(destination, Change.Created);
    },
    async delete(uri) {
      await request("delete", uri);
      notify(uri, Change.Deleted);
    },
  };
}

exports.activate = function (context) {
  const events = new vscode.EventEmitter();
  const status = vscode.window.createStatusBarItem(
    vscode.StatusBarAlignment.Left,
    1000
  );
  const shell = () => {
    restricted();
    const terminal = vscode.window.createTerminal({
      name: "DynoCap · " + session.name,
      shellPath: session.binary,
      shellArgs: [...args, "shell", session.id],
      cwd: "/",
      strictEnv: true,
      env: { TERM: "xterm-256color" },
    });
    terminal.show();
    return terminal;
  };
  let finished = false;
  const pending = () =>
    vscode.workspace.textDocuments.some(
      (doc) => doc.uri.scheme === "vscode-vfs" && doc.isDirty
    ) || vscode.window.terminals.length;
  const finish = async () => {
    restricted();
    if (pending()) {
      return vscode.window.showWarningMessage(
        "Save your files and close terminals before exporting."
      );
    }
    const confirm = await vscode.window.showWarningMessage(
      "Export saved changes and destroy " +
        session.name +
        "? This stops the sandbox for all clients.",
      { modal: true },
      "Export and Stop"
    );
    if (confirm !== "Export and Stop" || pending()) return;
    const result = await invoke(["finish", session.id, "--json"]);
    finished = true;
    tick();
    if (result.sensitivePaths?.length) {
      vscode.window.showWarningMessage(
        "Review " +
          result.sensitivePaths.length +
          " sensitive changes before applying the patch in " +
          result.resultDirectory
      );
    } else {
      vscode.window.showInformationMessage(
        "Exported for review to " + result.resultDirectory
      );
    }
  };
  let warned = Infinity;
  const tick = () => {
    const seconds = Math.ceil(session.deadline - Date.now() / 1000);
    const time = finished
      ? "exported"
      : seconds <= 0
        ? "expired"
        : Math.floor(seconds / 60) + "m " + (seconds % 60) + "s";
    status.text =
      "$(shield) " + session.name + " · " + session.network + " · " + time;
    if (!finished && seconds > 0 && seconds <= 300 && seconds < warned) {
      warned = seconds > 60 ? 61 : 0;
      vscode.window
        .showWarningMessage(
          "DynoCap expires in " +
            time +
            ". Save and export before your edits are discarded.",
          "Export and Stop"
        )
        .then((answer) => {
          if (answer) return vscode.commands.executeCommand("dynocap.finish");
        });
    }
  };
  status.command = "dynocap.shell";
  status.tooltip =
    "Open the guest terminal. Use DynoCap: Export and Stop before expiry.";
  const timer = setInterval(tick, 1000);
  context.subscriptions.push(
    events,
    status,
    new vscode.Disposable(() => clearInterval(timer)),
    vscode.workspace.registerFileSystemProvider(
      "vscode-vfs",
      filesystem(events),
      {
        isCaseSensitive: true,
      }
    ),
    vscode.window.onDidCloseTerminal(() => {
      if (!finished)
        vscode.commands.executeCommand(
          "workbench.files.action.refreshFilesExplorer"
        );
    }),
    vscode.workspace.onDidGrantWorkspaceTrust(() => {
      vscode.window.showErrorMessage(
        "DynoCap has blocked file access. Reattach in Restricted Mode."
      );
    }),
    vscode.commands.registerCommand("dynocap.shell", shell),
    vscode.commands.registerCommand("dynocap.finish", finish)
  );
  tick();
  status.show();
};
