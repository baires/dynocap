#!/usr/bin/env python3
"""Real-VM developer journey: follows the README quick start (`dynocap help`) with the release CLI.

Uses an isolated home, an existing guest image (--images), and the fixture project in
testdata/journey-project. Runtime preparation is seeded from --cache; missing verified inputs are
downloaded. The `deps` sandbox needs internet access to registry.npmjs.org.

Checks, in quick-start order: doctor before and after doctor --fix, an explicitly networked install,
finish publishing the npm cache, an offline sandbox with no network that installs from that cache,
tests, piped input, exit status, Ctrl-C, the command deadline, an interactive shell (editing,
resize, Ctrl-C of a child, host terminal restoration), ls/inspect/logs, diff, finish, applying the
patch to a matching copy, an unchanged source checkout, and cleanup with rm and rm --purge.
TTL warnings and expiry, creation cancellation, and NAT are covered by test-terminal-macos.py and
test-isolation-macos.py.
"""
import argparse
import hashlib
import importlib.util
import json
import os
import pathlib
import platform
import shlex
import shutil
import signal
import subprocess
import tarfile
import tempfile
import time

import sys

sys.dont_write_bytecode = True  # Importing the terminal checks must not leave scripts/__pycache__.
SCRIPTS = pathlib.Path(__file__).resolve().parent
REPO = SCRIPTS.parent
spec = importlib.util.spec_from_file_location("terminal_checks", SCRIPTS / "test-terminal-macos.py")
terminal_checks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(terminal_checks)
Session = terminal_checks.Session


def tree_digest(root):
    """Content, mode, and symlink digest of every file under root, including .git."""
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root).as_posix()
        info = path.lstat()
        digest.update(f"{relative}\0{info.st_mode}\0".encode())
        if path.is_symlink():
            digest.update(os.readlink(path).encode())
        elif path.is_file():
            digest.update(path.read_bytes())
    return digest.hexdigest()


def check_client_registrations(prefix, project, scratch):
    # Exercise project registration with the same signed CLI, daemon and runtime.
    client_project = scratch / "client-project"
    shutil.copytree(project, client_project)
    launcher = scratch / "bin" / "dynocap-mcp"
    launcher.parent.mkdir()
    launcher.write_text("#!/bin/sh\nexec node " + shlex.quote(str(REPO / "sdk/mcp/dist/bin.js")) + " \"$@\"\n")
    launcher.chmod(0o755)
    client_env = {**os.environ, "PATH": str(launcher.parent) + os.pathsep + os.environ["PATH"]}
    (client_project / "answer.txt").write_text("41\n")
    for client in ("claude", "codex", "gemini"):
        for _ in range(2):
            subprocess.run(prefix + ["integrate", client], cwd=client_project,
                           env=client_env, check=True, timeout=60)
        if client == "codex":
            import tomllib
            settings = tomllib.loads((client_project / ".codex/config.toml").read_text())
            server = settings["mcp_servers"]["dynocap"]
        else:
            filename = ".mcp.json" if client == "claude" else ".gemini/settings.json"
            server = json.loads((client_project / filename).read_text())["mcpServers"]["dynocap"]
        registered = tree_digest(client_project)
        subprocess.run(["node", REPO / "sdk/mcp/tests/journey/project-registration.mjs",
                        client_project, json.dumps(server)], env=client_env, check=True, timeout=300)
        assert tree_digest(client_project) == registered
        for _ in range(2):
            subprocess.run(prefix + ["integrate", client, "--remove"], cwd=client_project,
                           env=client_env, check=True, timeout=60)
    print("PASS: project registration and removal for Claude Code, Codex, and Gemini CLI", flush=True)


def check_evaluation_baseline(cli, project, scratch, runtime):
    fixture = scratch / "evaluation"
    fixture.mkdir()
    source = fixture / "project"
    shutil.copytree(project, source)
    patch = fixture / "candidate.patch"
    patch.write_bytes(b"--- a/NOTES.md\n+++ b/NOTES.md\n@@ -1 +1 @@\n-untracked notes\n+candidate\n")
    manifest = {"schemaVersion": 1, "project": "project", "runtime": runtime,
                "command": ["npm", "test"], "candidates": [{"name": "first", "patch": patch.name}],
                "deadlineSeconds": 30, "concurrency": 1}
    (fixture / "evaluation.json").write_text(json.dumps(manifest))
    before = tree_digest(source)
    receipt = json.loads(cli("baseline", "evaluation/evaluation.json", "--json").stdout)
    assert receipt["schemaVersion"] == 1 and receipt["id"].startswith("task-")
    output = pathlib.Path(receipt["directory"])
    assert json.loads((output / "baseline.json").read_text()) == receipt
    assert tree_digest(source) == before
    patch_hash = hashlib.sha256(patch.read_bytes()).hexdigest()
    assert receipt["patchDigests"] == {"first": patch_hash}
    saved = json.loads((output / "evaluation.json").read_text())
    assert saved["command"] == manifest["command"] and saved["runtime"] == runtime
    assert saved["concurrency"] == 1 and saved["deadlineSeconds"] == 30
    # A second capture with a missing input must roll back without touching the first.
    patch.unlink()
    failed = cli("baseline", "evaluation/evaluation.json", "--json", check=False)
    assert failed.returncode and not failed.stdout
    assert [entry["id"] for entry in json.loads(cli("ls", "--json").stdout)] == [receipt["id"]]
    patch.write_text("different patch")
    shutil.rmtree(source)
    assert hashlib.sha256((output / saved["candidates"][0]["patch"]).read_bytes()).hexdigest() == patch_hash
    for filename, field in [("workspace.tar", "workspaceSHA256"), ("history.tar", "historySHA256")]:
        assert hashlib.sha256((output / filename).read_bytes()).hexdigest() == receipt[field]
    with tarfile.open(output / "workspace.tar") as archive:
        assert archive.extractfile("NOTES.md").read() == b"untracked notes\n"
        assert b"// uncommitted on the host" in archive.extractfile("index.js").read()
    assert cli("exec", receipt["id"], "--", "true", check=False).returncode != 0
    assert json.loads(cli("ps", "--json").stdout) == []
    cli("rm", receipt["id"], "--purge")
    assert not output.exists()
    print("PASS: frozen offline baseline preserves local edits, history and candidate bytes after source removal", flush=True)


def check_candidate_forks(cli, prefix, project, scratch, runtime):
    fixture = scratch / "fork-evaluation"
    fixture.mkdir()
    names = ["first", "second", "third", "cancelled"]
    candidates = []
    for name in names:
        patch = fixture / (name + ".patch")
        patch.write_text(f"--- a/NOTES.md\n+++ b/NOTES.md\n@@ -1 +1 @@\n-untracked notes\n+{name}\n")
        candidates.append({"name": name, "patch": patch.name})
    manifest = fixture / "evaluation.json"
    manifest.write_text(json.dumps({"schemaVersion": 1, "project": str(project), "runtime": runtime,
                                    "candidates": candidates, "command": ["sh", "-ec",
                                        "test ! -e sibling-marker; touch sibling-marker; sleep 8; cat NOTES.md"],
                                    "deadlineSeconds": 30, "concurrency": 2}))
    before = tree_digest(project)
    baseline = json.loads(cli("baseline", str(manifest), "--json").stdout)
    children = {}
    disk = pathlib.Path(baseline["directory"]) / "frozen-workspace.ext4"
    assert disk.is_file(), "expected APFS fixture to retain the frozen workspace disk"

    def launch(name):
        children[name] = subprocess.Popen(prefix + ["fork", baseline["id"], name, "--json"],
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def running():
        return {entry["name"] for entry in json.loads(cli("ls", "--json").stdout) if entry["phase"] == "running"}

    def wait_running(expected):
        for _ in range(100):
            if expected <= running():
                return
            time.sleep(0.1)
        raise AssertionError(f"forks did not start: {running()}")

    try:
        launch("first")
        launch("second")
        wait_running({"first", "second"})
        launch("third")
        launch("cancelled")
        time.sleep(0.5)
        assert all(child.poll() is None for child in children.values()), "queued candidate exited early"
        assert "third" not in running() and "cancelled" not in running()
        cli("rm", "cancelled", "--force")
        _, error = children["cancelled"].communicate(timeout=15)
        assert children["cancelled"].returncode and "cancelled" in error, error
        cli("rm", "first", "--force")
        wait_running({"third"})
        _, error = children["first"].communicate(timeout=15)
        assert children["first"].returncode, error
        for name in ("second", "third"):
            child = children[name]
            stdout, stderr = child.communicate(timeout=60)
            assert child.returncode == 0, stderr
            result = json.loads(stdout)
            assert result["schemaVersion"] == 1 and result["outcome"] == "passed", result
            assert result["exitCode"] == 0 and result["baseline"] == baseline["id"], result
            assert result["workspaceMode"] == "copy-on-write", result
            output = pathlib.Path(result["logs"]["verification"])
            assert output.is_file() and output.read_text().strip() == name, result
            assert pathlib.Path(result["resultDirectory"], "result.json").is_file()
            cli("rm", result["id"], "--purge")
        assert tree_digest(project) == before

        # Crash with a candidate running and use the normal startup path to recover.
        launch("second")
        wait_running({"second"})
        daemon_home = pathlib.Path(prefix[2])
        identity = json.loads((daemon_home / "daemon.json").read_text())
        os.kill(identity["pid"], signal.SIGKILL)
        child = children["second"]
        child.communicate(timeout=30)
        assert child.returncode != 0
        entries = json.loads(cli("ls", "--json").stdout)
        interrupted = next(entry for entry in entries if entry["name"] == "second")
        assert interrupted["phase"] == "interrupted", interrupted
        assert not (daemon_home / "tasks" / interrupted["id"] / "workspace.ext4").exists()
        assert disk.is_file()
        cli("rm", interrupted["id"], "--purge")
        cli("rm", baseline["id"], "--purge")
    finally:
        for child in children.values():
            if child.poll() is None:
                child.terminate()
                child.communicate(timeout=15)
    print("PASS: two offline candidates run concurrently, queued and running forks cancel, siblings and host stay independent", flush=True)


def check_candidate_results(cli, project, scratch, runtime):
    fixture = scratch / "result-evaluation"
    fixture.mkdir()
    command = ["sh", "-c",
               "if grep -qx pass NOTES.md; then echo pass; exit 0; "
               "elif grep -qx fail NOTES.md; then echo fail; exit 3; "
               "elif grep -qx slow NOTES.md; then sleep 30; "
               "else echo other; exit 2; fi"]

    def notes_patch(text):
        return f"--- a/NOTES.md\n+++ b/NOTES.md\n@@ -1 +1 @@\n-untracked notes\n+{text}\n"

    specs = [
        ("pass", notes_patch("pass"), "passed"),
        ("fail", notes_patch("fail"), "check_failed"),
        ("rejected", "not a unified diff\n", "patch_rejected"),
        ("slow", notes_patch("slow"), "timeout"),
        ("broken", notes_patch("pass"), "infrastructure_failure"),
    ]
    candidates = []
    for name, body, _ in specs:
        patch = fixture / (name + ".patch")
        patch.write_text(body)
        candidates.append({"name": name, "patch": patch.name})
    manifest = fixture / "evaluation.json"
    manifest.write_text(json.dumps({
        "schemaVersion": 1, "project": str(project), "runtime": runtime, "candidates": candidates,
        "command": command, "deadlineSeconds": 2, "concurrency": 1}))
    before = tree_digest(project)
    baseline = json.loads(cli("baseline", str(manifest), "--json").stdout)
    seen = set()
    durations = {}
    try:
        for name, _, outcome in specs:
            if name == "broken":
                archive = pathlib.Path(baseline["directory"]) / "workspace.tar"
                archive.write_bytes(archive.read_bytes() + b"\n")
            started = time.monotonic()
            result = json.loads(cli("fork", baseline["id"], name, "--json", timeout=90).stdout)
            durations[name] = time.monotonic() - started
            assert result["schemaVersion"] == 1 and result["outcome"] == outcome, result
            assert result["baseline"] == baseline["id"] and result["name"] == name, result
            assert result["runtime"] == runtime and result["command"] == command, result
            assert result["patchDigest"] == baseline["patchDigests"][name], result
            assert result["durationMS"] >= 0, result
            assert abs(result["expiresAtUnix"] - (time.time() + 7 * 86400)) < 180, result
            saved = json.loads(pathlib.Path(result["resultDirectory"], "result.json").read_text())
            assert saved == result, saved
            listed = {entry["name"]: entry for entry in json.loads(cli("ls", "--json").stdout)}
            assert listed[name]["resultDirectory"] == result["resultDirectory"], listed[name]
            assert listed[name]["resultExpiresAtUnix"] == result["expiresAtUnix"], listed[name]
            assert not (pathlib.Path(result["resultDirectory"]).parent / "workspace.ext4").exists()
            seen.add(outcome)
            if outcome == "passed":
                assert result["exitCode"] == 0 and result["message"] is None, result
                assert pathlib.Path(result["logs"]["verification"]).read_text().strip() == "pass"
                assert listed[name]["phase"] == "completed"
            elif outcome == "check_failed":
                assert result["exitCode"] == 3 and result["message"] is None, result
                assert pathlib.Path(result["logs"]["verification"]).read_text().strip() == "fail"
                assert listed[name]["phase"] == "failed"
            elif outcome == "patch_rejected":
                assert result["exitCode"] not in (0, 124) and result["logs"]["verification"] is None, result
                assert pathlib.Path(result["logs"]["patch"]).is_file()
            elif outcome == "timeout":
                assert result["exitCode"] == 124 and result["message"] is None, result
                assert durations["slow"] < durations["pass"] + 20, durations
            else:
                assert result["exitCode"] is None and result["logs"]["patch"] is None, result
                assert result["logs"]["verification"] is None and "digest" in result["message"], result
            applied = outcome in ("passed", "check_failed", "timeout")
            assert result["patchApplied"] is applied and result["sensitivePaths"] == [], result
            retained = pathlib.Path(result["resultDirectory"]) / "candidate.patch"
            assert retained.is_file() and hashlib.sha256(retained.read_bytes()).hexdigest() == result["patchDigest"], result
        assert seen == {"passed", "check_failed", "patch_rejected", "timeout", "infrastructure_failure"}
        assert tree_digest(project) == before
    finally:
        for entry in json.loads(cli("ls", "--json").stdout):
            cli("rm", entry["id"], "--purge", check=False)
    print("PASS: candidate results distinguish pass, check failure, rejected patch, timeout, and infrastructure failure", flush=True)


def check_candidate_selection(cli, project, scratch, runtime):
    fixture = scratch / "compare-evaluation"
    fixture.mkdir()
    command = ["sh", "-c", "grep -qx pass NOTES.md"]
    notes = "--- a/NOTES.md\n+++ b/NOTES.md\n@@ -1 +1 @@\n-untracked notes\n+{text}\n"
    risky = notes.format(text="pass") + (
        "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n"
        "new file mode 100644\n--- /dev/null\n+++ b/.github/workflows/ci.yml\n@@ -0,0 +1 @@\n+name: ci\n")
    specs = [("good", notes.format(text="pass")), ("bad", notes.format(text="fail")), ("risky", risky)]
    candidates = []
    for name, body in specs:
        patch = fixture / (name + ".patch")
        patch.write_text(body)
        candidates.append({"name": name, "patch": patch.name})
    manifest = fixture / "evaluation.json"
    manifest.write_text(json.dumps({
        "schemaVersion": 1, "project": str(project), "runtime": runtime, "candidates": candidates,
        "command": command, "deadlineSeconds": 30, "concurrency": 1}))
    before = tree_digest(project)
    baseline = json.loads(cli("baseline", str(manifest), "--json").stdout)
    results = {}
    try:
        for name, _ in specs:
            results[name] = json.loads(cli("fork", baseline["id"], name, "--json", timeout=180).stdout)
            assert not (pathlib.Path(results[name]["resultDirectory"]).parent / "workspace.ext4").exists()
        assert results["good"]["outcome"] == "passed" and results["good"]["exitCode"] == 0, results["good"]
        assert results["bad"]["outcome"] == "check_failed" and results["bad"]["exitCode"] == 1, results["bad"]
        assert results["risky"]["outcome"] == "passed", results["risky"]
        assert [item["path"] for item in results["risky"]["sensitivePaths"]] == [".github/workflows/ci.yml"], results["risky"]
        comparison = json.loads(cli("compare", "good", "bad", "risky", "--json").stdout)
        assert comparison["schemaVersion"] == 1 and comparison["export"] is None, comparison
        assert [item["name"] for item in comparison["candidates"]] == ["good", "bad", "risky"], comparison
        assert [item["outcome"] for item in comparison["candidates"]] == ["passed", "check_failed", "passed"], comparison
        risky_summary = comparison["candidates"][2]
        assert risky_summary["sensitivePaths"][0]["path"] == ".github/workflows/ci.yml", risky_summary
        selected = json.loads(cli("compare", "good", "bad", "risky", "--select", "good", "--json").stdout)
        export = selected["export"]
        assert export["hostCheckout"] == "unchanged" and export["name"] == "good", export
        assert export["patchDigest"] == results["good"]["patchDigest"], export
        patch = pathlib.Path(export["patch"])
        assert patch.name == "changes.patch" and hashlib.sha256(patch.read_bytes()).hexdigest() == export["patchDigest"]
        assert "git apply" in export["applyCommand"] and export["patch"] in export["applyCommand"], export
        assert not (pathlib.Path(results["bad"]["resultDirectory"]) / "changes.patch").exists()
        assert not (pathlib.Path(results["risky"]["resultDirectory"]) / "changes.patch").exists()
        assert tree_digest(project) == before
        partial = patch.parent / "export.partial"
        partial.mkdir()
        (partial / "changes.patch").write_text("interrupted\n")
        patch.unlink()
        retried = json.loads(cli("compare", "good", "--select", "good", "--json").stdout)
        retried_patch = pathlib.Path(retried["export"]["patch"])
        assert hashlib.sha256(retried_patch.read_bytes()).hexdigest() == results["good"]["patchDigest"]
        assert not partial.exists()
        assert tree_digest(project) == before
    finally:
        for entry in json.loads(cli("ls", "--json").stdout):
            cli("rm", entry["id"], "--purge", check=False)
    print("PASS: compare explains three candidates and exports only the selected patch", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fork-only", action="store_true", help="stop after the real-guest candidate queue check")
    parser.add_argument("--results-only", action="store_true", help="stop after the real-guest candidate result check")
    parser.add_argument("--compare-only", action="store_true", help="stop after the real-guest candidate comparison check")
    parser.add_argument("--baseline-only", action="store_true", help="stop after the real-guest evaluation baseline check")
    parser.add_argument("--runtime", default="node:24", help="Node runtime selection to prepare and use")
    parser.add_argument("--binary", type=pathlib.Path, default=REPO / ".build/release/dynocap")
    parser.add_argument("--images", type=pathlib.Path, default=pathlib.Path.home() / ".dynocap/images")
    parser.add_argument("--cache", type=pathlib.Path, default=pathlib.Path.home() / ".dynocap/cache",
                        help="verified inputs copied into the isolated home before runtime preparation")
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("requires a virtualization-capable Mac and an entitled binary")
    arch = "aarch64" if platform.machine() == "arm64" else "x86_64"
    image = args.images.resolve() / arch
    for name in ("kernel", "initrd"):
        if not (image / name).is_file():
            parser.error(f"missing {image / name}; build an image first")
    binary = str(args.binary.resolve())

    with tempfile.TemporaryDirectory(prefix="dynocap-journey-", dir="/tmp") as scratch:
        scratch = pathlib.Path(scratch)
        home = scratch / "home"
        (home / "images").mkdir(parents=True)
        (home / "images" / arch).symlink_to(image, target_is_directory=True)
        if args.cache.is_dir():
            shutil.copytree(args.cache, home / "cache")
        prefix = [binary, "--home", str(home)]

        def cli(*arguments, check=True, timeout=60, cwd=scratch):
            started = time.monotonic()
            result = subprocess.run(prefix + list(arguments), capture_output=True, text=True, timeout=timeout,
                                    cwd=cwd, stdin=subprocess.DEVNULL)
            result.seconds = time.monotonic() - started
            if check and result.returncode:
                raise AssertionError(f"{arguments}: exit {result.returncode}\n{result.stdout}\n{result.stderr}")
            return result

        # The developer's project: committed history plus uncommitted work, which clone imports.
        project = scratch / "project"
        shutil.copytree(REPO / "testdata/journey-project", project)
        git = ["git", "-c", "user.name=Journey", "-c", "user.email=journey@example.invalid"]
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=project, check=True)
        subprocess.run(git + ["add", "-A"], cwd=project, check=True)
        subprocess.run(git + ["commit", "-q", "-m", "fixture"], cwd=project, check=True)
        with (project / "index.js").open("a") as source:
            source.write("// uncommitted on the host\n")
        (project / "NOTES.md").write_text("untracked notes\n")
        baseline = scratch / "baseline"
        shutil.copytree(project, baseline, symlinks=True)
        before = tree_digest(project)

        try:
            doctor = cli("doctor", "--runtime", args.runtime, "--json", check=False)
            report = json.loads(doctor.stdout)
            assert doctor.returncode == 1 and report["ok"] is False and doctor.stderr == "", doctor
            errors = {check["id"]: check for check in report["checks"] if check["status"] == "error"}
            assert set(errors) == {"runtime"}, errors
            assert errors["runtime"]["fix"] == "prepare-runtime", errors
            assert "doctor --fix" in errors["runtime"]["recovery"], errors
            print("PASS: doctor exits 1 before preparation, with only the runtime check failing and "
                  "`doctor --fix` as the recovery", flush=True)

            prepared = cli("doctor", "--fix", "--runtime", args.runtime, timeout=1200, cwd=REPO)
            assert "Preparing runtime" in prepared.stderr, prepared.stderr
            assert "Required checks passed." in prepared.stdout, prepared.stdout
            assert json.loads(cli("doctor", "--runtime", args.runtime, "--json").stdout)["ok"] is True
            print(f"PASS: doctor --fix ({prepared.seconds:.0f}s) prepares and verifies the runtime; doctor then exits 0", flush=True)

            check_evaluation_baseline(cli, project, scratch, args.runtime)
            if args.baseline_only:
                return
            if not args.results_only and not args.compare_only:
                check_candidate_forks(cli, prefix, project, scratch, args.runtime)
            if args.fork_only:
                return
            if not args.compare_only:
                check_candidate_results(cli, project, scratch, args.runtime)
            if args.results_only:
                return
            check_candidate_selection(cli, project, scratch, args.runtime)
            if args.compare_only:
                return
            if args.runtime == "node:24":
                check_client_registrations(prefix, project, scratch)

            deps = cli("clone", "./project", "deps", "--runtime", args.runtime, "--network", "filtered", timeout=300)
            assert "Network: filtered" in deps.stdout and "Booting the sandbox" in deps.stderr, deps
            install = cli("exec", "deps", "--timeout", "300", "--", "npm", "ci", timeout=330)
            assert "added 1 package" in install.stdout, install.stdout
            cli("finish", "deps", timeout=300)
            caches = list((home / "dependency-cache").glob("*.tar"))
            assert len(caches) == 1, caches
            print(f"PASS: --network filtered sandbox installs with npm ci ({install.seconds:.0f}s); "
                  "finish saves the npm cache", flush=True)

            demo = cli("clone", "./project", "demo", "--runtime", args.runtime, timeout=300)
            assert "Network: none" in demo.stdout, demo.stdout
            interfaces = cli("exec", "demo", "--", "sh", "-c",
                             'for i in /sys/class/net/*; do [ -e "$i/device" ] && echo nic; done; true')
            assert "nic" not in interfaces.stdout, interfaces.stdout
            reach = cli("exec", "demo", "--", "node", "-e",
                        "require('https').get('https://registry.npmjs.org/', () => process.exit(0))"
                        ".on('error', e => { console.error(e.code); process.exit(3) })", check=False)
            assert reach.returncode == 3, reach
            offline = cli("exec", "demo", "--", "npm", "ci", "--offline", timeout=120)
            assert "added 1 package" in offline.stdout, offline.stdout
            tests = cli("exec", "demo", "--", "npm", "test", timeout=120)
            # Node 22 prints TAP summaries (# pass); Node 24's default reporter prints ℹ pass.
            assert any(f"{mark} pass 2" in tests.stdout and f"{mark} fail 0" in tests.stdout for mark in ("#", "ℹ")), tests.stdout
            print("PASS: default sandbox has no NIC and cannot reach the registry; npm ci --offline uses the "
                  "saved cache; npm test passes", flush=True)

            counted = subprocess.run(prefix + ["exec", "demo", "--", "wc", "-c"], input=b"abc\n" * 50000,
                                     capture_output=True, timeout=60, cwd=scratch)
            assert counted.returncode == 0 and counted.stdout.strip() == b"200000", counted
            failed = cli("exec", "demo", "--", "sh", "-c", "echo out; echo err >&2; exit 7", check=False)
            assert (failed.returncode, failed.stdout, failed.stderr) == (7, "out\n", "err\n"), failed
            deadline = cli("exec", "demo", "--timeout", "2", "--", "sleep", "30", check=False)
            assert deadline.returncode == 124 and "timed out after 2s" in deadline.stderr, deadline
            interrupted = subprocess.Popen(prefix + ["exec", "demo", "--", "sh", "-c", "echo ready; sleep 30"],
                                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert interrupted.stdout.readline() == b"ready\n"
            interrupted.send_signal(signal.SIGINT)
            assert interrupted.wait(timeout=10) == 130
            assert cli("exec", "demo", "--", "echo", "usable").stdout == "usable\n"
            print("PASS: 200 KB piped stdin, separate streams with exit 7, deadline exit 124, Ctrl-C exit 130; "
                  "sandbox stays usable", flush=True)

            shell = Session(prefix, ["shell", "demo"], rows=30, cols=100)
            shell.read_until("# ")
            assert shell.is_raw()
            shell.type("PS1='journey$ '\r")
            shell.read_until("journey$ ")

            def say(line, expect):
                shell.output = b""
                shell.type(line + "\r")
                shell.read_until(expect + "\r\njourney$ ")

            say('[ "$(pwd -P)" = "$(readlink -f /workspace)" ] && echo in-workspace', "in-workspace")
            say("echo '// edited in the shell' >> index.js && tail -n 1 index.js", "// edited in the shell")
            shell.resize(40, 120)
            time.sleep(0.5)
            say("stty size", "40 120")
            shell.output = b""
            shell.type("sleep 30\r")
            time.sleep(1.5)
            shell.type("\x03")
            shell.read_until("journey$ ", timeout=10)
            # A bare exit would return the interrupted sleep's status (130), as in any POSIX shell.
            shell.type("exit 0\r")
            assert shell.finish() == 0, shell.text
            assert "left the shell; demo is still running" in shell.text, shell.text
            print("PASS: shell opens in /workspace, edits a file, resizes, survives Ctrl-C of a child, "
                  "and restores the host terminal", flush=True)

            listed = {entry["name"]: entry for entry in json.loads(cli("ls", "--json").stdout)}
            assert listed["demo"]["phase"] == "running" and listed["demo"]["network"] == "none", listed
            assert listed["deps"]["phase"] == "completed" and listed["deps"]["resultDirectory"], listed
            assert "demo" in cli("ls").stdout
            inspected = json.loads(cli("inspect", "demo", "--json").stdout)
            assert inspected["sandboxExpiresAtUnix"] and inspected["resultExpiresAtUnix"], inspected
            assert inspected["sandboxExpiresAtUnix"] < inspected["resultExpiresAtUnix"], inspected
            rows = [line.split() for line in cli("logs", "demo", "--list").stdout.splitlines()[1:]]
            formats = [row[7] for row in rows]
            assert formats.count("terminal") == 1 and "separate" in formats, rows
            # The COMMAND column is the program name; the second npm run is `npm test`, after `npm ci --offline`.
            test_run = [row[0] for row in rows if row[8] == "npm"][1]
            assert rows[int(test_run)][8:] == ["npm"] and [row[8] for row in rows].count("/bin/sh") == 1, rows
            replay = cli("logs", "demo", "--exec", test_run)
            assert replay.stdout == tests.stdout, (replay.stdout, tests.stdout)
            print("PASS: ls, inspect, and logs report the sandbox, independent deadlines, and replay "
                  "the npm test output exactly", flush=True)

            patch = cli("diff", "demo").stdout
            assert "+// edited in the shell" in patch and "node_modules" not in patch, patch
            assert "+// uncommitted on the host" not in patch, "imported uncommitted work is the baseline"
            finished = json.loads(cli("finish", "demo", "--json", timeout=300).stdout)
            # The journey ran failing commands on purpose (exit 7, the deadline, Ctrl-C), so the phase is failed;
            # finish still exports.
            assert finished["sandbox"] == "stopped" and finished["phase"] == "failed", finished
            assert finished["priorCommandFailure"] is True, finished
            assert finished["hostCheckout"] == "unchanged", finished
            assert pathlib.Path(finished["patch"]).read_text() == patch
            applied = subprocess.run(["sh", "-c", finished["applyCommand"]], cwd=baseline, capture_output=True, text=True)
            assert applied.returncode == 0, applied
            assert (baseline / "index.js").read_text().endswith("// uncommitted on the host\n// edited in the shell\n")
            assert tree_digest(project) == before, "the source checkout changed"
            print("PASS: diff and finish export the shell edit; the printed git apply command applies to a matching "
                  "copy; the source checkout is unchanged", flush=True)

            assert cli("rm", "demo").stdout == "removed demo\n"
            cli("rm", "deps")
            assert pathlib.Path(finished["resultDirectory"]).is_dir(), "rm keeps the published result"
            for entry in json.loads(cli("ls", "--json").stdout):
                cli("rm", entry["id"], "--purge")
            assert not pathlib.Path(finished["resultDirectory"]).exists()
            assert json.loads(cli("ls", "--json").stdout) == []
            vms = list((home / "vms").iterdir()) if (home / "vms").exists() else []
            assert vms == [], vms
            print("PASS: rm releases names and keeps results; rm --purge deletes them; nothing is left running",
                  flush=True)
        except BaseException:
            log = home / "daemon.log"
            if log.exists():
                print(log.read_text()[-20000:])
            raise
        finally:
            subprocess.run(["pkill", "-f", f"{binary} --home {home} daemon"], check=False)


if __name__ == "__main__":
    main()
