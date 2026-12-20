#!/usr/bin/env python3
"""Exercise the signed CLI, an isolated daemon, a Linux task and real VS Code."""
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
BIN = ROOT / ".build/release/dynocap"


def check(scratch):
    home = scratch / "home"
    project = scratch / "example"
    project.mkdir()
    (project / "hello.txt").write_text("original\n")
    (project / ".vscode").mkdir()
    (project / ".vscode/settings.json").write_text('{"terminal.integrated.defaultProfile.osx":"zsh"}')
    # Embed an E2E driver alongside the real extension in a temporary companion.
    # No test hooks or configurable script locations in the shipping CLI.
    binary = scratch / "dynocap"
    shutil.copy2(BIN, binary)
    shutil.copy2(BIN.parent / "dynocap-mkruntime", scratch)
    source = ROOT / "guest/workspace/vscode/extension.js"
    instrumented = scratch / "extension.js"
    instrumented.write_text(source.read_text() + "\n" + (ROOT / "scripts/test-code-vscode.cjs").read_text())
    overlay = scratch / "overlay.json"
    overlay.write_text(json.dumps({"Replace": {str(source): str(instrumented)}}))
    subprocess.run(["go", "build", "-overlay", overlay, "-o", scratch / "dynocap-workspace",
                    "./workspace"], cwd=ROOT / "guest", check=True)
    prefix = [str(binary), "--home", str(home)]

    def cli(*args, status=0, **options):
        result = subprocess.run(prefix + list(args), capture_output=True, timeout=120, **options)
        assert status is None or result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
        return result.stdout

    assert b"--attach" in cli("code", "--help")
    for args in (("--attach", "test", "--ttl", "900"), ("--attach", "test", "--network", "nat"),
                 ("--attach", "test", "."), (".", "--ssh-key", "key"), (".", "--json")):
        cli("code", *args, status=2)
    assert not home.exists()
    cache = pathlib.Path(os.getenv("DYNOCAP_TEST_CACHE", pathlib.Path.home() / ".dynocap/cache"))
    if cache.is_dir():
        shutil.copytree(cache, home / "cache", ignore=shutil.ignore_patterns("*.ext4"))

    def window(*options):
        with subprocess.Popen(prefix + ["code", *options], env={**os.environ, "DYNOCAP_EDITOR_SENTINEL": "private"}) as process:
            try:
                process.wait(timeout=60)
            except subprocess.TimeoutExpired:
                for log in home.glob("editor-*/data/logs/**/*.log"):
                    if log.name in ("main.log", "exthost.log", "renderer.log"):
                        print(log, log.read_text()[-1800:])
                subprocess.run(["pkill", "-f", f"{home}/editor-"], check=False)
                raise
            assert process.returncode == 0
        assert not list(home.glob("editor-*")), "temporary profile was retained"
        return (home / "check").read_text()

    try:
        cli("doctor", "--fix", str(project))
        message = window(str(project), "--name", "test")
        if message != "ok":
            print(cli("logs", "test", "--list"))
            print(cli("logs", "test", status=None))
        assert message == "ok", message
        task = json.loads(cli("inspect", "test", "--json"))
        reply = cli("_editor", task["id"], input=b'{"op":"read","path":"hello.txt"}')
        assert json.loads(reply)["data"] == "Z3Vlc3Qgb3JpZ2luYWwK"
        print("VS Code document, save, guest terminal and isolation passed")
        logs = cli("logs", "test", "--list")
        assert logs.count(b"terminal") == 2 and len(logs.splitlines()) == 4, logs
        assert b"guest original" not in cli("logs", "test")
        assert cli("exec", "test", "--", "cat", "/tmp/private") == b"private\n"
        for path in ["../home", "/etc/passwd", ".git/config", "through/passwd", "escape"]:
            req = json.dumps({"op": "read", "path": path}).encode()
            assert "error" in json.loads(cli("_editor", task["id"], input=req)), path
        cli("exec", "test", "--", "rm", "escape", "through", "pipe", "original-link", "hardlink")
        message = window("--attach", "test")
        assert message == "reattached", message
        again = json.loads(cli("inspect", "test", "--json"))
        assert again["id"] == task["id"]
        assert again["sandboxExpiresAtUnix"] == task["sandboxExpiresAtUnix"]
        assert again["network"] == "none"
        diff = cli("diff", "test")
        assert b"guest original" in diff and b"second window" in diff
        result = json.loads(cli("finish", "test", "--json"))
        assert result["sandbox"] == "stopped" and result["hostCheckout"] == "unchanged"
        assert result["resultExpiresAtUnix"] == task["resultExpiresAtUnix"]
        assert (project / "hello.txt").read_text() == "original\n"
        assert not (project / "reattached.txt").exists()
        subprocess.run(["git", "apply", "--check", result["patch"]], cwd=project, check=True)
        cli("code", "--attach", "test", status=1)
        cli("rm", "test")
        cli("clone", str(project), "test", "--ttl", "5")
        cli("_editor", task["id"], input=b'{"op":"read","path":"hello.txt"}', status=1)
        short = json.loads(cli("inspect", "test", "--json"))
        deadline = short["sandboxExpiresAtUnix"]
        while time.time() < deadline - 1:
            cli("_editor", short["id"], input=b'{"op":"stat","path":"."}')
            time.sleep(.2)
        time.sleep(max(0, deadline - time.time()) + .1)
        cli("_editor", short["id"], input=b'{"op":"read","path":"hello.txt"}', status=1)
        cli("code", "--attach", "test", status=1)
        print("PASS: reattach, fixed deadline, verified export, checkout isolation, name reuse and expiry")
    finally:
        subprocess.run(["pkill", "-f", f"{binary} --home {home} daemon"], check=False)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dc-code-", dir="/private/tmp") as directory:
        check(pathlib.Path(directory))
