#!/usr/bin/env python3
"""Matched first-frame and resident control qualification on an explicit private reference."""
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

candidate = Path(sys.argv[1]).resolve(strict=True)
baseline = Path(os.environ["WAYSPOT_BASELINE"]).resolve(strict=True)
compositor = Path(os.environ["SNOWMAN_COMPOSITOR"]).resolve(strict=True)
snowman = Path(os.environ["SNOWMAN_CLI"]).resolve(strict=True)
scratch = Path(os.environ["WAYSPOT_TEST_SCRATCH"]).resolve(strict=True)
out = Path(os.environ["WAYSPOT_PROOF_DIR"]).resolve(strict=True)
assert compositor.name == "snowman-scene-reference" and snowman.name == "snowman"
assert compositor.parent == snowman.parent
assert not compositor.is_relative_to("/usr/local/bin")
assert out.is_dir() and not (out / "receipt.json").exists()
assert all(x.is_file() and os.access(x, os.X_OK) for x in (candidate, baseline, compositor, snowman))
root = Path(tempfile.mkdtemp(prefix="wp.", dir=scratch))
root.chmod(0o700)
children = []
handles = []


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def start(argv, label):
    handle = (out / (label + ".log")).open("wb")
    handles.append(handle)
    child = subprocess.Popen([str(x) for x in argv], env=env, cwd=root,
                             stdin=subprocess.DEVNULL, stdout=handle, stderr=handle)
    children.append(child)
    return child


def stop(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=3)
    return child.returncode


def log(label):
    return (out / (label + ".log")).read_text(errors="replace")


def wait(predicate, label, child=None, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if child is not None and child.poll() is not None:
            raise AssertionError((label, child.returncode))
        value = predicate()
        if value:
            return value
        time.sleep(.001)
    raise AssertionError(label)


def call(*argv):
    result = subprocess.run([str(x) for x in argv], env=env, cwd=root,
                            capture_output=True, timeout=8, check=True)
    return result.stdout


def sample(child):
    fields = {}
    for line in Path(f"/proc/{child.pid}/smaps_rollup").read_text().splitlines():
        key, _, value = line.partition(":")
        if key in ("Pss", "Rss"):
            fields[key] = int(value.split()[0])
    maps = Path(f"/proc/{child.pid}/maps").read_text()
    assert not any(name in maps for name in ("/libEGL", "/libGLX", "/libnvidia"))
    return fields


def pixels():
    data = call("grim", "-o", output, "-t", "ppm", "-")
    magic, dims, maximum, raw = data.split(b"\n", 3)
    assert magic == b"P6" and maximum == b"255"
    w, h = map(int, dims.split())
    assert (w, h) == (1280, 720), (w, h)
    x0, y0 = (w - 720) // 2, (h - 520) // 2

    def at(x, y):
        offset = ((y0 + y) * w + x0 + x) * 3
        return tuple(raw[offset:offset + 3])

    # Reuse the product's established picker pixel witnesses.
    if (at(2, 2), at(12, 12), at(12, 50)) != ((18, 18, 24), (29, 33, 43), (30, 31, 39)):
        return False
    rows = [at(690, 95 + i * 30) for i in range(14)]
    return ((48, 55, 72) in rows and (24, 24, 30) in rows and
            any(min(at(x, y)) > 200 for y in range(52, 76) for x in range(20, 420)))


def status():
    return json.loads(call(candidate, "resident", "status"))


try:
    for name in ("r", "h", "c", "d", "cache", "state"):
        (root / name).mkdir(mode=0o700)
    runtime = root / "r"
    assert len(str(runtime / "snowman-command-wayland-0.sock")) < 108
    bus = "unix:path=" + str(root / "bus")
    (root / "bus.conf").write_text(
        "<busconfig><type>session</type><listen>" + bus +
        "</listen><auth>EXTERNAL</auth><policy context=\"default\">"
        "<allow send_destination=\"*\" eavesdrop=\"true\"/><allow eavesdrop=\"true\"/>"
        "<allow own=\"*\"/></policy></busconfig>"
    )
    cfg = root / "snowman.json"
    cfg.write_text(json.dumps({
        "schema": "snowman-config/v2",
        "backend": {"driver": "headless", "input": "none", "headless_outputs": 1},
        "session": {"publish_environment": False, "children": []},
    }))
    env = {
        "PATH": str(snowman.parent) + ":/usr/bin:/bin",
        "LANG": "C.UTF-8", "HOME": str(root / "h"),
        "XDG_CONFIG_HOME": str(root / "c"),
        "XDG_DATA_HOME": str(root / "d"),
        "XDG_DATA_DIRS": "/usr/share",
        "XDG_CACHE_HOME": str(root / "cache"),
        "XDG_STATE_HOME": str(root / "state"),
        "XDG_RUNTIME_DIR": str(runtime),
        "WAYLAND_DISPLAY": "wayland-0",
        "XDG_SESSION_DESKTOP": "Snowman",
        "XDG_CURRENT_DESKTOP": "Snowman",
        "DBUS_SESSION_BUS_ADDRESS": bus,
        "CANBERRA_DRIVER": "null",
        "GIO_USE_VFS": "local",
    }
    daemon = start(["dbus-daemon", "--nofork", "--config-file=" + str(root / "bus.conf")], "bus")
    wait(lambda: (root / "bus").is_socket(), "private bus", daemon)
    server = start([compositor, "--config", cfg], "server")
    wait(lambda: (runtime / "snowman-command-wayland-0.sock").is_socket(), "private compositor", server)
    outputs = json.loads(call(snowman, "monitor", "list"))["data"]
    assert len(outputs) == 1, outputs
    output = outputs[0]["name"]
    print("PRIVATE_REFERENCE_READY", output, flush=True)
    samples = {"baseline": [], "candidate": []}
    pair = (("baseline", baseline), ("candidate", candidate))
    # First attach includes real process startup and fresh desktop discovery.
    # Two warmups per binary, followed by alternating order for 12 pairs.
    for i in range(-2, 12):
        for label, binary in (pair if i % 2 == 0 else reversed(pair)):
            name = f"{label}-{i}"
            before = time.monotonic_ns()
            picker = start([binary], name)
            wait(lambda: any(marker in log(name) for marker in ("picker surface first attach", "native picker first attach")), "first attach " + name, picker)
            attach = (time.monotonic_ns() - before) / 1e6
            wait(pixels, "picker pixels " + name, picker)
            if i >= 0:
                samples[label].append({"attach_ms": attach, **sample(picker)})
            assert stop(picker) == 0, (name, log(name)[-1500:])
    summary = {
        label: {
            "count": len(rows),
            "median_attach_ms": statistics.median(x["attach_ms"] for x in rows),
            "p95_attach_ms": sorted(x["attach_ms"] for x in rows)[math.ceil(.95 * len(rows)) - 1],
            "median_pss_kib": statistics.median(x["Pss"] for x in rows),
        } for label, rows in samples.items()
    }
    (out / "attach-samples.json").write_text(json.dumps({"samples": samples, "summary": summary}, indent=2) + "\n")
    print("PICKER_AB", json.dumps(summary), flush=True)
    # A generous absolute/relative tolerance covers private fixture polling
    # noise without hiding a substantive added startup stage.
    old = summary["baseline"]["median_attach_ms"]
    new = summary["candidate"]["median_attach_ms"]
    assert new <= old + max(2.0, old * .1), summary
    resident_cfg = root / "resident config.json"
    resident_cfg.write_text(json.dumps({
        "picker": True, "notifications": False, "tray": False, "wallpaper": None,
    }))
    resident = start([candidate, "resident", resident_cfg], "resident")
    def ready():
        try:
            return status()
        except (subprocess.CalledProcessError, json.JSONDecodeError):
            return False
    state = wait(ready, "resident status", resident)
    assert state["pid"] == resident.pid and not state["picker_visible"], state
    for i in range(4):
        call(candidate, "picker")
        wait(lambda: status()["picker_visible"], "resident summon", resident)
        wait(pixels, "resident picker pixels", resident)
        call(candidate, "picker", "dismiss")
        wait(lambda: not status()["picker_visible"], "resident dismiss", resident)
    assert status()["native_ui_users"] == 0
    assert stop(resident) == 0
    assert "error in client communication" not in log("server")
    receipt = {
        "schema": "wayspot-cli-picker-live/v1", "result": "pass",
        "baseline_sha256": sha(baseline), "candidate_sha256": sha(candidate),
        "compositor_sha256": sha(compositor), "compositor_cli_sha256": sha(snowman),
        "samples": samples, "summary": summary,
        "resident_cycles": 4, "actual_pixels": True,
        "private_runtime": True, "no_physical_session": True,
    }
    (out / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print("CLI_PICKER_LIVE_PASS", json.dumps(summary), flush=True)
finally:
    for child in reversed(children):
        stop(child)
    for handle in handles:
        handle.close()
    shutil.rmtree(root)
