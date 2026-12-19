#!/usr/bin/env python3
"""Qualify the real Wayspot CLI against isolated, non-launching discovery facts."""
import errno
import fcntl
import itertools
import json
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

EXE = Path(sys.argv[1]).resolve(strict=True)
REPO = Path(__file__).resolve().parents[1]
PROMPT = b"WP_CLI_PROMPT> "
BUFFER = b"WP_CLI_BUFFER:"
SHELLS = ("bash", "fish", "zsh", "nu", "pwsh")


def fixture(root):
    for name in ("home", "data", "empty-data", "state", "runtime", "config", "cache", "wallpapers", "wallpapers/Blue Sky", "private", "configs"):
        (root / name).mkdir(mode=0o700)
    marker = root / "home/launch.json"
    recorder = root / "record.py"
    recorder.write_text(
        "import json,os,sys\n"
        "from pathlib import Path\n"
        "Path(os.environ['HOME'], 'launch.json').write_text(json.dumps(sys.argv[1:]))\n"
    )
    entries = {
        "alpha": "Alpha Editor",
        "terminal": "Team Terminal",
        "dup-a": "Duplicate",
        "dup-b": "Duplicate",
        "apps": "apps",
        "danger": "Danger $(printf SUBSTITUTED)",
        "unicode": "Unicode 日本語",
        "quotes": 'Quoted "Editor"',
        "literal-help": "--help",
        "literal-version": "--version",
        "private-helper": "--launch-plan",
        "private-schema": "__cli_describe_v1",
        "private-complete": "__cli_complete_v1",
    }
    directory = root / "data/applications"
    directory.mkdir()
    for identity, name in entries.items():
        (directory / (identity + ".desktop")).write_text(
            f"[Desktop Entry]\nType=Application\nName={name}\n"
            f"Exec=/usr/bin/python3 {recorder} {identity}\n"
        )
    (root / "configs/selected config.json").write_text(
        '{"picker":false,"notifications":false,"tray":false,"wallpaper":"relative"}'
    )
    (root / "public space").mkdir()
    (root / "public space").chmod(0o755)
    env = {
        "PATH": str(EXE.parent) + ":/usr/bin:/bin",
        "HOME": str(root / "home"),
        "XDG_DATA_HOME": str(root / "data"),
        "XDG_DATA_DIRS": str(root / "empty-data"),
        "XDG_STATE_HOME": str(root / "state"),
        "XDG_CONFIG_HOME": str(root / "config"),
        "XDG_CACHE_HOME": str(root / "cache"),
        "XDG_RUNTIME_DIR": str(root / "runtime"),
        "XDG_CURRENT_DESKTOP": "Snowman",
        "XDG_SESSION_DESKTOP": "Snowman",
        "WAYLAND_DISPLAY": "wayspot-no-display",
        "DBUS_SESSION_BUS_ADDRESS": "unix:path=" + str(root / "no-bus"),
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "TERM": "dumb",
        "NO_COLOR": "1",
    }
    return env, marker, recorder


def run(binary, env, root, *args):
    return subprocess.run([binary, *args], cwd=root, env=env, capture_output=True, timeout=8)


def success(result):
    assert result.returncode == 0 and result.stderr == b"", (result.args, result.returncode, result.stdout, result.stderr)
    return result.stdout


def launch_receipt(binary, env, root, marker, args, expected):
    marker.unlink(missing_ok=True)
    success(run(binary, env, root, *args))
    until = time.monotonic() + 4
    while time.monotonic() < until:
        if marker.is_file():
            try:
                assert json.loads(marker.read_text()) == expected
                return
            except json.JSONDecodeError:
                pass
        time.sleep(.002)
    raise AssertionError(("missing launch receipt", args))


def offline(root, env, marker, recorder, baseline):
    help_text = success(run(EXE, env, root, "--help"))
    assert b"Usage:" in help_text and b"omit for the picker" in help_text
    schema = json.loads(success(run(EXE, env, root, "__cli_describe_v1")))
    assert schema["schema"] == "cli-mod/grammar/v1"
    assert schema["limits"]["tokens"] == 64
    assert schema["syntax"]["version_options"] == []
    nodes = {tuple(n["path"][1:]): n for n in schema["commands"]}
    assert nodes[()]["literal_arguments"] and nodes[("apps",)]["literal_arguments"]
    assert nodes[("clipboard",)]["require_child"]
    assert [choice["value"] for choice in nodes[("completion",)]["arguments"][0]["choices"]] == list(SHELLS)
    assert b"--launch-plan" not in json.dumps(schema).encode()
    # Help/discovery must not need a valid HOME or any XDG catalogue.
    no_desktop = dict(env, HOME="not-absolute")
    for path in nodes:
        result = success(run(EXE, no_desktop, root, "help", *path))
        assert b"Usage:" in result, path
    assert success(run(EXE, no_desktop, root, "__cli_describe_v1")) == success(run(EXE, env, root, "__cli_describe_v1"))

    def candidates(*argv):
        records = success(run(EXE, env, root, "__cli_complete_v1", *argv)).decode().splitlines()
        return [line.split("\t", 1)[0] for line in records]

    for args, expected in (
        (("apps", "Alp"), ["Alpha Editor"]),
        (("apps", "alp"), ["Alpha Editor"]),
        (("apps", "Alhpa"), ["Alpha Editor"]),
        (("apps", "Alpha", "Ed"), ["Editor"]),
        (("Alpha", "Ed"), ["Editor"]),
        (("Dup",), ["dup-a.desktop", "dup-b.desktop"]),
        (("dup-a",), ["dup-a.desktop"]),
        (("apps", "Dup"), ["Duplicate"]),
        (("apps", "danger.desktop"), ["danger.desktop"]),
        (("completion", "pw"), ["pwsh"]),
        (("picker", "d"), ["dismiss"]),
        (("notifications", "hist"), ["history"]),
        (("resident", "statu"), ["status"]),
        (("resident", "configs/sel"), ["configs/selected config.json"]),
        (("wallpaper", "rot"), ["rotate"]),
        (("wallpaper", "wallpapers/Bl"), ["wallpapers/Blue Sky/"]),
        (("clipboard", "w"), ["watch"]),
        (("clipboard", "watch", str(root / "priv")), [str(root / "private") + "/"]),
        (("clipboard", "watch", str(root / "private"), ""), []),
        (("clipboard", "watch", "relative"), []),
    ):
        actual = candidates(*args)
        assert actual == expected, (args, actual, expected)
    root_values = candidates("")
    assert all(command in root_values for command in ("apps", "notifications", "completion", "Alpha Editor", "apps.desktop"))
    assert len(root_values) == len(set(root_values))
    assert not set(("--launch-plan", "__cli_describe_v1", "__cli_complete_v1", "Duplicate")) & set(root_values)
    assert candidates("__cli_des") == []
    assert candidates("--launch") == []
    crowded = root / "crowded"
    crowded.mkdir()
    for i in range(257):
        (crowded / f"entry-{i:03}").mkdir()
    over = run(EXE, env, root, "__cli_complete_v1", "wallpaper", "crowded/")
    assert over.returncode == 2 and over.stdout == b"", over
    for args in ((), ("--launch-plan", ""), ("resident", "status", "extra", "")):
        result = run(EXE, env, root, "__cli_complete_v1", *args)
        assert result.returncode == 2 and result.stdout == b"", (args, result)
    assert b"completion\t" in success(run(EXE, no_desktop, root, "__cli_complete_v1", "compl"))
    assert not marker.exists(), "offline discovery executed an application"
    assert "New Arrival" not in candidates("apps", "New")
    (root / "data/applications/new.desktop").write_text(
        f"[Desktop Entry]\nType=Application\nName=New Arrival\nExec=/usr/bin/python3 {recorder} new\n"
    )
    assert candidates("apps", "New") == ["New Arrival"]
    (root / "data/applications/new.desktop").unlink()
    assert "New Arrival" not in candidates("apps", "New"), "discovery must be fresh"

    registration = {
        "bash": "complete -o noquote -o nosort -F _cli_mod_complete_v1 -- wayspot",
        "fish": "complete -c wayspot",
        "zsh": "compdef '_cli_mod_zsh_complete_v1 wayspot' wayspot",
        "nu": 'def "cli-mod complete wayspot"',
        "pwsh": "Register-ArgumentCompleter -Native -CommandName 'wayspot'",
    }
    for shell, spelling in registration.items():
        result = success(run(EXE, no_desktop, root, "completion", shell))
        assert spelling.encode() in result and b"__cli_complete_v1" in result

    # Compare legacy list/ranking bytes and the rejection boundary. Never run
    # a real desktop service or an application outside the fixture.
    lists = [("apps", *tail) for tail in (
        (), ("Alpha",), ("Alpha", "Editor"), ("alp",), ("terminal",),
        ("Duplciate",), ("unicode.desktop",), ("",), ("--help",),
        ("--",), ("-V",), ("a=b",), ("missing",), ("日本語",),
        ("x" * 256,), *[("x",) * n for n in (1, 16, 63)],
    )]
    lists.append(("notifications", "history"))
    invalid = [
        ("completion",), ("completion", "sh"), ("wallpaper",),
        ("clipboard",), ("clipboard", "watch"), ("picker", "unknown"),
        ("notifications", "unknown"), ("tray", "extra"),
        ("wallpaper", "root", "extra"), ("resident", "status", "extra"),
        ("clipboard", "watch", "/private", "{}", "extra"),
        ("apps", *("x",) * 64),
    ]
    for head, tokens in (
        ("picker", ("dismiss", "unknown")),
        ("notifications", ("history", "unknown")),
        ("tray", ("extra", "unknown")),
        ("completion", ("bash", "unknown")),
    ):
        invalid.extend((head, *tail) for tail in itertools.product(tokens, repeat=3))
    invalid = list(dict.fromkeys(invalid))
    for argv in lists:
        actual = success(run(EXE, env, root, *argv))
        if baseline:
            assert actual == success(run(baseline, env, root, *argv)), argv
    for argv in invalid:
        actual = run(EXE, env, root, *argv)
        assert actual.returncode == 2 and actual.stdout == b"", (argv, actual)
        assert actual.stderr.startswith(b"error: ") and actual.stderr.endswith(b"\n"), (argv, actual.stderr)
        if baseline:
            old = run(baseline, env, root, *argv)
            # Preserve admission and status, intentionally improve the old
            # silent stderr contract for human-facing syntax failures.
            assert (actual.returncode, actual.stdout) == (old.returncode, old.stdout), argv
    diagnostics = (
        (("completion",), b"missing required argument SHELL", b"wayspot completion --help"),
        (("completion", "sh"), b"invalid value for SHELL", b"wayspot completion --help"),
        (("clipboard", "watch"), b"missing required argument PRIVATE_DIRECTORY", b"wayspot help clipboard watch"),
        (("apps", *("x",) * 64), b"too many arguments", None),
    )
    for argv, message, hint in diagnostics:
        actual = run(EXE, env, root, *argv)
        assert actual.returncode == 2 and not actual.stdout, (argv, actual)
        assert message in actual.stderr, (argv, actual.stderr)
        if hint is not None:
            assert hint in actual.stderr, (argv, actual.stderr)
    profiles = root / "config/wayspot"
    profiles.mkdir()
    generic = profiles / "resident.json"
    snowman = profiles / "snowman.json"
    explicit = root / "configs/explicit.json"

    def resident(env, expected, *args):
        with subprocess.Popen([EXE, "resident", *args], cwd=root, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                until = time.monotonic() + 4
                while time.monotonic() < until and child.poll() is None:
                    result = run(EXE, env, root, "resident", "status")
                    if result.returncode == 0:
                        status = json.loads(result.stdout)
                        assert status["pid"] == child.pid and status["picker"] is expected, status
                        assert not status["clipboard"], status
                        return
                    time.sleep(.005)
                raise AssertionError(("resident not ready", args))
            finally:
                if child.poll() is None:
                    child.terminate()
                _, stderr = child.communicate(timeout=5)
                assert child.returncode == 0, (args, stderr)

    missing = run(EXE, env, root, "resident")
    assert missing.returncode != 0 and os.fsencode(generic) in missing.stderr
    for config, picker in ((generic, False), (snowman, True), (explicit, False)):
        config.write_text(json.dumps({"picker": picker, "notifications": False, "tray": False}))
    resident(env, True)
    resident(dict(env, XDG_SESSION_DESKTOP="Hyprland"), False)
    resident(env, False, explicit)
    snowman.write_text("not JSON")
    invalid_profile = run(EXE, env, root, "resident")
    assert invalid_profile.returncode != 0 and b"SyntaxError" in invalid_profile.stderr
    snowman.unlink()
    resident(env, False)
    home_config = root / "home/.config/wayspot"
    home_config.mkdir(parents=True)
    (home_config / "resident.json").write_bytes(generic.read_bytes())
    resident(dict(env, XDG_CONFIG_HOME="relative-invalid"), False)
    resident({k: v for k, v in env.items() if k != "XDG_CONFIG_HOME"}, False)

    secret = "not-a-shell-DO-NOT-ECHO"
    actual = run(EXE, env, root, "completion", secret)
    assert actual.returncode == 2 and not actual.stdout and secret.encode() not in actual.stderr
    for argv in (("__cli_complete_v1",), ("__cli_complete_v1", "completion", "sh", ""), ("__cli_describe_v1", "extra")):
        actual = run(EXE, env, root, *argv)
        assert (actual.returncode, actual.stdout, actual.stderr) == (2, b"", b""), (argv, actual)
    for argv in (("Duplicate",), ("missing application",), ("apps", "x" * 257), ("apps", os.fsdecode(b"\xff"))):
        result = run(EXE, env, root, *argv)
        assert result.returncode == 2 and b"Usage:" in result.stdout
        if baseline:
            old = run(baseline, env, root, *argv)
            assert old.returncode == 2 and b"usage:" in old.stdout.lower()
    launches = (
        (("Alpha", "Editor"), ["alpha"]),
        (("alpha.desktop",), ["alpha"]),
        (("dup-a.desktop",), ["dup-a"]),
        (("apps.desktop",), ["apps"]),
        (("--version",), ["literal-version"]),
        (("Danger $(printf SUBSTITUTED)",), ["danger"]),
        (("--launch-plan", "/usr/bin/python3", str(recorder), "two words", "", "--help"), ["two words", "", "--help"]),
    )
    for argv, expected in launches:
        launch_receipt(EXE, env, root, marker, argv, expected)
        if baseline:
            launch_receipt(baseline, env, root, marker, argv, expected)
    marker.unlink(missing_ok=True)
    print(f"PASS Wayspot CLI: {len(nodes)} help scopes, {len(lists)} output cases, {len(invalid)} strict refusals, {len(launches)} exact launch receipts; live discovery and all five registrations", flush=True)


def read_until(fd, marker, timeout=8):
    deadline = time.monotonic() + timeout
    data = bytearray()
    scan = 0
    while marker not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise AssertionError((marker, bytes(data[-1600:])))
        try:
            chunk = os.read(fd, 65536)
        except OSError as exc:
            if exc.errno != errno.EIO:
                raise
            raise AssertionError(("PTY closed", bytes(data[-1600:]))) from exc
        if not chunk:
            raise AssertionError(("PTY EOF", bytes(data[-1600:])))
        data.extend(chunk)
        assert len(data) < 1024 * 1024
        while (index := data.find(b"\x1b[6n", scan)) >= 0:
            os.write(fd, b"\x1b[1;1R")
            scan = index + 4
    return bytes(data)


def native(root, env, marker, shell):
    executable = shutil.which(shell)
    assert executable, f"required shell not installed: {shell}"
    directory = root / ("shell-" + shell)
    directory.mkdir()
    script = directory / ("registration.ps1" if shell == "pwsh" else "registration." + shell)
    script.write_bytes(success(run(EXE, env, root, "completion", shell)))
    path = str(script)
    e = dict(env, TERM="xterm-256color", PS1=PROMPT.decode(), PS2="WP_MORE> ",
             HISTFILE="/dev/null", INPUTRC="/dev/null", POWERSHELL_TELEMETRY_OPTOUT="1",
             XDG_CONFIG_HOME=str(directory / "config"), XDG_CACHE_HOME=str(directory / "cache"))
    setup = None
    if shell == "bash":
        rc = directory / "bashrc"
        rc.write_text("source '" + path + "'\nbind 'set enable-bracketed-paste off'\n")
        flags = ["--noprofile", "--rcfile", str(rc), "-i"]
    elif shell == "fish":
        e["TERM"] = "dumb"
        init = (
            "set -g fish_greeting ''; set -g fish_autosuggestion_enabled 0; "
            "function fish_prompt; printf 'WP_CLI_PROMPT> '; end; "
            "function fish_right_prompt; end; source '" + path + "'"
        )
        flags = ["--no-config", "--private", "-i", "-C", init]
    elif shell == "zsh":
        flags = ["-f", "-i"]
        setup = "autoload -Uz compinit; compinit -D -i; bindkey -e; unsetopt PROMPT_SP AUTO_LIST; source '" + path + "'"
    elif shell == "nu":
        init = (
            "source " + json.dumps(path) + "; "
            '$env.config.completions.external.completer = {|place| if $place.command.0? == "wayspot" { cli-mod complete wayspot $place } else { null }}; '
            '$env.PROMPT_COMMAND = {|| "WP_CLI_PROMPT> "}; $env.PROMPT_COMMAND_RIGHT = {|| ""}; '
            '$env.PROMPT_INDICATOR = ""; $env.config.show_banner = false'
        )
        flags = ["--no-config-file", "--no-history", "--config-home", str(directory / "nu-config"), "-e", init]
    else:
        init = (
            ". '" + path + "'; Import-Module PSReadLine; $PSNativeCommandArgumentPassing='Standard'; "
            "Set-PSReadLineOption -HistorySaveStyle SaveNothing -PredictionSource None -EditMode Emacs -BellStyle None -HistorySavePath '" + str(directory / "history") + "'; "
            "Set-PSReadLineKeyHandler -Key Tab -Function Complete; "
            "Set-PSReadLineKeyHandler -Chord Ctrl+g -ScriptBlock { $line=''; $cursor=0; "
            "[Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line,[ref]$cursor); "
            "[Console]::WriteLine(); [Console]::WriteLine('WP_CLI_BUFFER:' + $line) }; "
            "function prompt { 'WP_CLI_PROMPT> ' }"
        )
        flags = ["-NoLogo", "-NoProfile", "-NoExit", "-Command", init]
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(root)
        os.execve(executable, [executable, *flags], e)
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 160, 0, 0))
        read_until(fd, PROMPT)
        if setup:
            os.write(fd, (setup + "\r").encode())
            read_until(fd, PROMPT)
        cases = (
            ("wayspot Alp", "Alpha Editor", "alpha", None),
            ("wayspot Alpha Ed", "Editor", "alpha", None),
            ("wayspot dup-a", "dup-a.desktop", "dup-a", None),
            ("wayspot Danger", "Danger $(printf SUBSTITUTED)", "danger", None),
            ("wayspot Unicode", "Unicode 日本語", "unicode", None),
            ("wayspot Quoted", 'Quoted "Editor"', "quotes", None),
            ("wayspot alp", "Alpha Editor", "alpha", None),
            ("wayspot apps Alpha Ed", "Editor", None, b"Alpha Editor"),
            ("wayspot resident configs/sel", "configs/selected config.json", None, b"error: WallpaperRootInvalid"),
            ("wayspot wallpaper wallpapers/Bl", "wallpapers/Blue Sky/", None, b"error: WallpaperRootInvalid"),
            ("wayspot clipboard watch " + str(root / "pub"), str(root / "public space") + "/", None, b"error: PrivateClipboardDirectoryRequired"),
        )
        for number, (line, replacement, identity, receipt) in enumerate(cases):
            marker.unlink(missing_ok=True)
            if shell == "nu":
                # Nu renders literal insertion as a JSON quoted string when needed.
                spelling = replacement if replacement.replace("-", "").replace("_", "").isalnum() and replacement.isascii() else json.dumps(replacement, ensure_ascii=False)
                os.write(fd, line.encode() + b"\t")
                read_until(fd, spelling.encode())
                os.write(fd, b"\r")
            elif shell == "pwsh":
                os.write(fd, line.encode() + b"\t\x07")
                output = read_until(fd, BUFFER)
                tail = output.split(BUFFER, 1)[1]
                if b"\n" not in tail:
                    tail += read_until(fd, b"\n")
                assert replacement.encode() in tail.splitlines()[0], (line, tail)
                os.write(fd, b"\r")
            else:
                os.write(fd, line.encode() + b"\t\r")
            # Execute a separate harmless fence after completion. A process
            # receipt proves that literal insertion selected the intended app.
            fence = f"WP_CLI_FENCE_{number}"
            if shell == "pwsh":
                command = f"Write-Output '{fence}'"
            else:
                command = f"echo '{fence}'"
            os.write(fd, (command + "\r").encode())
            output = read_until(fd, fence.encode() + b"\r\n")
            if receipt is not None:
                assert receipt + b"\r\n" in output, (shell, line, output)
                assert not marker.exists(), (shell, line, "unintended launch")
                continue
            until = time.monotonic() + 4
            while time.monotonic() < until:
                if marker.is_file():
                    try:
                        assert json.loads(marker.read_text()) == [identity], (shell, line, marker.read_text())
                        break
                    except json.JSONDecodeError:
                        pass
                time.sleep(.002)
            else:
                raise AssertionError((shell, line, "missing launch receipt"))
        print(f"{shell}: {len(cases)}/{len(cases)} native completion and execution receipts PASS", flush=True)
    finally:
        try:
            os.kill(pid, signal.SIGHUP)
        except ProcessLookupError:
            pass
        os.close(fd)
        os.waitpid(pid, 0)


def main():
    cache = REPO / ".zig-cache"
    cache.mkdir(exist_ok=True)
    baseline = os.environ.get("WAYSPOT_BASELINE")
    baseline = Path(baseline).resolve(strict=True) if baseline else None
    with tempfile.TemporaryDirectory(prefix="cli-contract-", dir=cache) as scratch:
        root = Path(scratch)
        env, marker, recorder = fixture(root)
        if "--native" in sys.argv[2:]:
            for shell in SHELLS:
                native(root, env, marker, shell)
            print("PASS native Wayspot completion: 55/55 actual execution receipts")
        else:
            offline(root, env, marker, recorder, baseline)


if __name__ == "__main__":
    main()
