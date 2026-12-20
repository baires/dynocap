// Loaded only in the test build of the bundled extension. Exercise public
// VS Code APIs in the launched window, including document save and the PTY.
const activate = exports.activate;
exports.activate = function (context) {
  const result = activate(context);
  setTimeout(async () => {
    const assert = require("node:assert/strict");
    const fs = require("node:fs");
    const { workspace, commands, Uri } = require("vscode");
    const output = session.home + "/check";
    try {
      const root = workspace.workspaceFolders[0].uri;
      assert.equal(root.scheme, "vscode-vfs");
      assert.equal(root.authority, session.id);
      assert.equal(workspace.isTrusted, false, "workspace was trusted");
      assert.equal(session.network, "none");
      const file = (name) => Uri.joinPath(root, name);
      if (fs.existsSync(output)) {
        const existing = await workspace.fs.readFile(file("hello.txt"));
        assert.equal(Buffer.from(existing).toString(), "guest original\n");
        await workspace.fs.writeFile(
          file("reattached.txt"),
          Buffer.from("second window\n")
        );
        fs.writeFileSync(output, "reattached");
        return;
      }
      const entries = (await workspace.fs.readDirectory(root)).map(
        ([name]) => name
      );
      assert.ok(entries.includes("hello.txt"));
      assert.ok(!entries.includes(".vscode"));
      const doc = await workspace.openTextDocument(file("hello.txt"));
      assert.equal(doc.getText(), "original\n");
      const editor = await vscode.window.showTextDocument(doc);
      assert.ok(
        await editor.edit((edit) =>
          edit.insert(new vscode.Position(0, 0), "guest ")
        )
      );
      assert.ok(await doc.save());
      assert.equal(
        Buffer.from(await workspace.fs.readFile(doc.uri)).toString(),
        "guest original\n"
      );
      await workspace.fs.createDirectory(file("new"));
      const bytes = Buffer.alloc(512 * 1024, 255);
      await workspace.fs.writeFile(file("new/bytes"), bytes);
      await workspace.fs.rename(file("new/bytes"), file("new/moved"));
      assert.deepEqual(
        Buffer.from(await workspace.fs.readFile(file("new/moved"))),
        bytes
      );
      await assert.rejects(
        workspace.fs.writeFile(
          file("new/large"),
          Buffer.alloc(bytes.length + 1)
        )
      );
      await workspace.fs.delete(file("new/moved"), { useTrash: false });
      await workspace.fs.delete(file("new"), { useTrash: false });
      await assert.rejects(
        workspace.fs.readFile(file(".vscode/settings.json"))
      );
      await assert.rejects(
        workspace.fs.readFile(
          root.with({ authority: "another", path: "/hello.txt" })
        )
      );
      await require("node:util").promisify(
        require("node:child_process").execFile
      )(session.binary, [
        "--home",
        session.home,
        "exec",
        "--no-input",
        session.id,
        "--",
        "sh",
        "-ec",
        "echo private > /tmp/private; ln -s /tmp/private escape; ln -s /etc through; mkfifo pipe; touch original-link; ln original-link hardlink",
      ]);
      for (const name of ["escape", "through/passwd", "pipe", "hardlink"]) {
        await assert.rejects(workspace.fs.readFile(file(name)));
        await assert.rejects(
          workspace.fs.writeFile(file(name), Buffer.from("denied"))
        );
      }
      async function runInTerminal(terminal, command) {
        await terminal.processId;
        await new Promise((resolve) => setTimeout(resolve, 750));
        terminal.sendText(
          'test "$(uname -s)" = Linux || exit 1; ' + command + "; exit"
        );
        for (let i = 0; i < 100 && terminal.exitStatus === undefined; i++) {
          await new Promise((resolve) => setTimeout(resolve, 100));
        }
        assert.equal(
          terminal.exitStatus?.code,
          0,
          "guest terminal did not exit cleanly"
        );
        assert.equal(
          workspace.isTrusted,
          false,
          "opening a terminal changed workspace trust"
        );
      }
      await runInTerminal(
        await commands.executeCommand("dynocap.shell"),
        "uname -s > os.txt; pwd > cwd.txt; ls /sys/class/net > interfaces.txt"
      );
      await runInTerminal(
        vscode.window.createTerminal("Default profile"),
        'test -z "$DYNOCAP_EDITOR_SENTINEL" && echo isolated > env.txt'
      );
      const read = async (name) =>
        Buffer.from(await workspace.fs.readFile(file(name)))
          .toString()
          .trim();
      assert.equal(await read("os.txt"), "Linux");
      assert.equal(await read("env.txt"), "isolated");
      assert.match(await read("cwd.txt"), /^\/(workspace|work\/project)$/);
      assert.equal(await read("interfaces.txt"), "lo");
      fs.writeFileSync(output, "ok");
    } catch (e) {
      fs.writeFileSync(output, e.stack || String(e));
    } finally {
      await commands.executeCommand("workbench.action.quit");
    }
  }, 1500);
  return result;
};
