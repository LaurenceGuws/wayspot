import os, subprocess, tempfile, time, json, hashlib, shutil, re, sys
from pathlib import Path

# Explicit isolated source-built Wayland acceptance gate, never the login GPU or bus.
repo = Path(__file__).resolve().parent.parent
resident_bin = Path(sys.argv[1]).resolve(strict=True)
compositor = Path(os.environ["SNOWMAN_COMPOSITOR"]).resolve(strict=True)
cli = Path(os.environ["SNOWMAN_CLI"]).resolve(strict=True)
actor_bin = Path(os.environ["SNOWMAN_SIM_CLIENT"]).resolve(strict=True)
ref = cli.parent
assert (
    compositor.name == "snowman-scene-reference"
    and cli.name == "snowman"
    and actor_bin.name == "snowman-sim-client"
)
assert compositor.parent == ref == actor_bin.parent
assert all(
    x.is_file() and os.access(x, os.X_OK)
    for x in (resident_bin, compositor, cli, actor_bin)
)
assert not any(
    x.is_relative_to("/usr/local/bin")
    or x.is_relative_to(Path.home() / ".local/bin")
    or x.is_relative_to("/usr/bin")
    for x in (resident_bin, compositor, cli, actor_bin)
)
out = Path(os.environ["WAYSPOT_PROOF_DIR"]).resolve(strict=True)
assert out.is_dir() and not (out / "receipt.json").exists()
scratch = Path(os.environ["WAYSPOT_TEST_SCRATCH"]).resolve(strict=True)
assert scratch.is_dir()
root = Path(tempfile.mkdtemp(prefix="shell-fixture.", dir=out))
for name in ("h", "c", "data", "cache", "state"):
    (root / name).mkdir(mode=0o700)
runtime = Path(tempfile.mkdtemp(prefix="wsp-sh.", dir=scratch))
import atexit

atexit.register(shutil.rmtree, runtime, ignore_errors=True)
assert len(str(runtime / "snowman-command-wayland-0.sock")) < 108
mode = "product"
A = "HEADLESS-2"
B = "HEADLESS-1"
path = root / "panel.lua"
config = root / "snowman.json"
config.write_text(
    json.dumps(
        {
            "schema": "snowman-config/v2",
            "backend": {"driver": "headless", "input": "none", "headless_outputs": 2},
            "session": {"publish_environment": False, "children": []},
            "private": {"second_seat": True, "display_control": True},
            "workspaces": {"initial_count": 3},
            "layout": {"default_mode": "monocle"},
            "outputs": [
                {
                    "name": A,
                    "mode": {"width": 1280, "height": 720, "refresh_mhz": 60000},
                    "scale": {"numerator": 1, "denominator": 1},
                    "at": {"x": 0, "y": 0},
                },
                {
                    "name": B,
                    "mode": {"width": 1536, "height": 960, "refresh_mhz": 60000},
                    "scale": {"numerator": 3, "denominator": 2},
                    "at": {"x": 1280, "y": 0},
                },
            ],
        }
    )
)
resident_config = root / "resident.json"
v1 = """local function panel(output, background, button)
 return Panel {
 output=output,id=1,width=640,height=80,padding=8,gap=8,color=background,
 children={
  Column{id=2,width=230,height=64,padding=4,gap=4,color=0x243040,children={
   Clock{id=10,width=222,height=24,color=0x24405a},
   Label{id=11,width=222,height=24,color=0x3f4650,bind="picker_receipt"}
  }},
  Row{id=3,width=380,height=64,padding=4,gap=8,color=0x222236,children={
   Button{id=20,width=160,height=56,color=0x315070,text="Applications",action="picker"},
   Button{id=21,width=180,height=56,color=button,text="Count 0",on_click=function(n) return {text="Count "..n,color=0x217a50} end}
  }}
 }
 }
end
return Shell{panels={
 panel("HEADLESS-2",0x17202a,0x704030),
 panel("*",0x303020,0x6040b0)
}}
"""


def write(src):
    t = path.with_suffix(".new")
    t.write_text(src)
    t.replace(path)


picker = (repo / "src/picker/picker-variant.lua").read_text()
notification = (repo / "src/notifications/notification.lua").read_text()
unified = (
    "local picker=(function()\n"
    + picker
    + "\nend)()\nlocal notification=(function()\n"
    + notification
    + "\nend)()\n"
    + v1
)
unified = unified.rstrip()[:-1] + ",picker=picker,notification=notification}\n"
write(unified)
resident_config.write_text(
    json.dumps(
        {
            "picker": True,
            "notifications": True,
            "tray": False,
            "wallpaper": None,
            "shell": str(path),
        }
    )
)
(root / "empty").mkdir(exist_ok=True)
apps = root / "data/applications"
apps.mkdir(exist_ok=True)
marker = root / "launched.txt"
marker.unlink(missing_ok=True)
probe = root / "launch.py"
probe.write_text(
    "from pathlib import Path\nimport sys\nPath("
    + repr(str(marker))
    + ").write_text(sys.argv[1])\n"
)
for i, name in [(i, f"{i:02} Item") for i in range(18)] + [(99, "99 Alpha")]:
    (apps / f"{i}.desktop").write_text(
        f"[Desktop Entry]\nType=Application\nName={name}\nExec=/usr/bin/python3 {probe} {i}\nTerminal=false\n"
    )

env = {
    "PATH": str(ref) + ":/usr/bin:/bin",
    "LANG": "C.UTF-8",
    "TZ": "Africa/Johannesburg",
    "HOME": str(root / "h"),
    "XDG_CONFIG_HOME": str(root / "c"),
    "XDG_DATA_HOME": str(root / "data"),
    "XDG_DATA_DIRS": str(root / "empty"),
    "XDG_CACHE_HOME": str(root / "cache"),
    "XDG_STATE_HOME": str(root / "state"),
    "XDG_RUNTIME_DIR": str(runtime),
    "WAYLAND_DISPLAY": "wayland-0",
    "XDG_SESSION_DESKTOP": "Snowman",
    "XDG_CURRENT_DESKTOP": "Snowman",
    "DBUS_SESSION_BUS_ADDRESS": "unix:path=" + str(runtime / "bus"),
    "CANBERRA_DRIVER": "null",
    "GIO_USE_VFS": "local",
    "NO_AT_BRIDGE": "1",
    "GTK_A11Y": "none",
    "GSETTINGS_BACKEND": "memory",
}
children = []
files = []


def start(argv, name, control=False):
    f = (out / (name + ".log")).open("wb")
    files.append(f)
    p = subprocess.Popen(
        list(map(str, argv)),
        env=env,
        stdin=subprocess.PIPE if control else subprocess.DEVNULL,
        stdout=f,
        stderr=f,
    )
    children.append(p)
    return p


def stop(p):
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)
    children.remove(p)


def log(name):
    return (out / (name + ".log")).read_text(errors="replace")


def wait(fn, what, timeout=8):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        r = fn()
        if r:
            return r
        for p in children:
            if p.poll() is not None:
                raise RuntimeError(f"process {p.pid} exited: {p.returncode}: {what}")
        time.sleep(0.025)
    raise RuntimeError("timeout: " + what)


def send(p, cmd):
    p.stdin.write(cmd.encode())
    p.stdin.flush()


def event(command, kind):
    needle = '"event":"' + kind + '"'
    before = log("actor").count(needle)
    send(actor, command + "\n")
    wait(lambda: log("actor").count(needle) > before, command)


def point(name, x, y):
    base = 320 if name == A else 1280 + 192
    event(f"point {base + x} {y} 2304 720", "motion_processed")


def button(state):
    event("button left " + state, "button_processed")


def click(name, x, y):
    point(name, x, y)
    button("down")
    button("up")


def call(*args):
    q = subprocess.run(
        [str(ref / "snowman"), *map(str, args)],
        env=env,
        capture_output=True,
        text=True,
        timeout=6,
    )
    with (out / "cli.jsonl").open("a") as f:
        f.write(
            json.dumps(
                {
                    "args": list(map(str, args)),
                    "code": q.returncode,
                    "stdout": q.stdout,
                    "stderr": q.stderr,
                }
            )
            + "\n"
        )
    assert q.returncode == 0, (args, q.stderr, q.stdout)
    result = json.loads(q.stdout)
    assert result["ok"], result
    return result["data"]


def apply(a, b, bs=1.75):
    monitors = call("monitor", "list")
    heads = []
    for m in monitors:
        enabled = a if m["name"] == A else b
        assert m["name"] in (A, B), m
        h = {"id": m["id"], "enabled": enabled}
        if enabled:
            if m["name"] == A:
                h.update(
                    custom_mode={"width": 1280, "height": 720, "refresh_mhz": 60000},
                    scale=1,
                    at={"x": 0, "y": 0},
                )
            else:
                h.update(
                    custom_mode={
                        "width": int(1024 * bs),
                        "height": int(640 * bs),
                        "refresh_mhz": 60000,
                    },
                    scale=bs,
                    at={"x": 1280, "y": 0},
                )
        heads.append(h)
    f = root / "change.json"
    f.write_text(
        json.dumps(
            {
                "schema": "snowman-display-config/v1",
                "display_revision": call("desktop", "status")["display_revision"],
                "heads": heads,
            }
        )
    )
    assert call("display", "test", f)["status"] == "tested"
    assert call("display", "apply", f)["status"] == "applied"
    scales[B] = bs


scales = {A: 1, B: 1.5}


def raw(name):
    b = subprocess.check_output(
        ["grim", "-o", name, "-s", str(scales[name]), "-t", "ppm", "-"],
        env=env,
        timeout=5,
        stderr=subprocess.PIPE,
    )
    magic, dims, m, data = b.split(b"\n", 3)
    w, h = map(int, dims.split())
    assert magic == b"P6" and m == b"255" and len(data) == w * h * 3
    return b, data, w, h


def pixel(name, img, x, y):
    _, data, w, h = img
    s = scales[name]
    x = int(((1280 if name == A else 1024) - 640) / 2 * s + x * s)
    y = int(y * s)
    return tuple(data[(y * w + x) * 3 : (y * w + x) * 3 + 3])


def save(label, name, img=None):
    img = raw(name) if img is None else img
    (out / (label + "-" + name + ".ppm")).write_bytes(img[0])
    return img


def frame(label, name, x, y, rgb):
    def check():
        img = raw(name)
        return img if pixel(name, img, x, y) == rgb else None

    return save(label, name, wait(check, label + " " + name))


def ticks(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().split(") ", 1)[1].split()
    return int(fields[11]) + int(fields[12])


def pss(pid):
    return int(
        next(
            x.split()[1]
            for x in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines()
            if x.startswith("Pss:")
        )
    )


def fds(pid):
    result = []
    for x in Path(f"/proc/{pid}/fd").iterdir():
        try:
            result.append(os.readlink(x))
        except FileNotFoundError:
            pass
    return sorted(result)


def timers(pid):
    return sum("timerfd" in x for x in fds(pid))


def measure(pid):
    return {
        "pss_kib": pss(pid),
        "cpu_ticks": ticks(pid),
        "fds": fds(pid),
        "shm_maps": [
            x
            for x in Path(f"/proc/{pid}/maps").read_text().splitlines()
            if "memfd:" in x
        ],
    }


def receipt(s):
    wait(lambda: s in log("resident"), s)


def created(name):
    return [
        (int(g), int(o), int(i))
        for g, o, i in re.findall(
            r"PANEL_CREATE output="
            + name
            + r" global=(\d+) occurrence=(\d+) surface_id=(\d+)",
            log("resident"),
        )
    ]


def retired(name):
    return [
        (int(g), int(o), int(i))
        for g, o, i in re.findall(
            r"PANEL_RETIRE output="
            + name
            + r" global=(\d+) occurrence=(\d+) surface_id=(\d+)",
            log("resident"),
        )
    ]


def status():
    q = subprocess.run(
        [str(resident_bin), "resident", "status"],
        env=env,
        capture_output=True,
        text=True,
        timeout=5,
    )
    return json.loads(q.stdout) if q.returncode == 0 else None


def occurrence(name):
    values = created(name)
    if not values:
        return None
    g, o, i = values[-1]
    return {"global": g, "occurrence": o, "surface_id": i}


def same_surface(name, before):
    assert occurrence(name) == before and (
        before["global"],
        before["occurrence"],
        before["surface_id"],
    ) not in retired(name)


def run(*argv):
    return subprocess.run(
        list(map(str, argv)),
        env=env,
        capture_output=True,
        text=True,
        timeout=6,
        check=True,
    ).stdout


def db(*args):
    return run(
        "gdbus",
        "call",
        "--session",
        "--dest",
        "org.freedesktop.Notifications",
        "--object-path",
        "/org/freedesktop/Notifications",
        "--method",
        "org.freedesktop.Notifications." + args[0],
        *args[1:],
    )


def notify(summary, replaces=0):
    return int(
        re.search(
            r"uint32 (\d+)",
            db(
                "Notify",
                "R7",
                f"uint32 {replaces}",
                "",
                summary,
                "Body from actual D-Bus",
                "@as []",
                "@a{sv} {'suppress-sound': <true>}",
                "int32 30000",
            ),
        ).group(1)
    )


def closed(n, r):
    wait(
        lambda: re.search(
            r"NotificationClosed \(uint32 " + str(n) + r", uint32 " + str(r) + r"\)",
            log("signals"),
        ),
        f"close {n}/{r}",
    )


def key(k):
    event("key-" + k, "key_processed")


def actual_pixel(name, img, x, y):
    _, data, w, h = img
    s = scales[name]
    x = int(x * s)
    y = int(y * s)
    return tuple(data[(y * w + x) * 3 : (y * w + x) * 3 + 3])


def banner():
    for name in (A, B):
        img = raw(name)
        w = 1280 if name == A else 1024
        if actual_pixel(name, img, w - 35, 119) == (18, 18, 24):
            return name, img


def picker_frame():
    for name in (A, B):
        img = raw(name)
        w, h = (1280, 720) if name == A else (1024, 640)
        x = (w - 720) // 2
        y = (h - 520) // 2
        if actual_pixel(name, img, x + 2, y + 50) == (36, 48, 64) and actual_pixel(
            name, img, x + 8, y + 4
        ) == (29, 33, 43):
            return name, img


def state(n, pick, banner_visible, panels=2):
    s = status()
    return (
        s
        and s["pid"] == resident.pid
        and s["native_ui_users"] == n
        and s["picker_visible"] == pick
        and s["notification_visible"] == banner_visible
        and s["panel_registry"]
        and s["shell_panel_state"] == "active"
        and s["shell_panels"] == panels
        and s
    )


def counts():
    return {
        "opened": log("resident").count("native UI connection opened"),
        "retired": log("resident").count("native UI connection retired"),
        "panels_created": log("resident").count("PANEL_CREATE "),
        "panels_retired": log("resident").count("PANEL_RETIRE "),
    }


facts = {
    "sha256": {
        x.name: hashlib.sha256(x.read_bytes()).hexdigest()
        for x in (resident_bin, compositor, cli, actor_bin)
    }
}
try:
    busconf = root / "bus.conf"
    busconf.write_text(
        "<busconfig><type>session</type><listen>"
        + env["DBUS_SESSION_BUS_ADDRESS"]
        + '</listen><auth>EXTERNAL</auth><policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>'
    )
    bus = start(["dbus-daemon", "--nofork", "--config-file", busconf], "bus")
    wait(lambda: (runtime / "bus").is_socket(), "private bus")
    server = start([ref / "snowman-scene-reference", "--config", config], "server")
    wait(
        lambda: (runtime / "snowman-command-wayland-0.sock").is_socket(),
        "private socket",
    )
    assert isinstance(call("desktop", "status")["display_revision"], int)
    actor = start([ref / "snowman-sim-client", "picker-input", "ff0000"], "actor", True)
    wait(lambda: '"event":"frame_done"' in log("actor"), "actor frame")
    event("input", "input_ready")
    baseline = root / "baseline.json"
    baseline.write_text(
        json.dumps(
            {"picker": True, "notifications": True, "tray": False, "wallpaper": None}
        )
    )
    base = start([resident_bin, "resident", baseline], "baseline")
    wait(lambda: (s := status()) and s["pid"] == base.pid, "baseline resident")
    x = measure(base.pid)
    time.sleep(2)
    y = measure(base.pid)
    facts["baseline"] = {
        "pss_kib": y["pss_kib"],
        "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
        "fds": len(y["fds"]),
        "shm_maps": len(y["shm_maps"]),
    }
    stop(base)
    assert base.returncode == 0
    # Actual shipped callback-free configuration: one resident, native action,
    # no retained Lua allocator bytes before or during picker presentation.
    static_config = root / "static.json"
    static_config.write_text(
        json.dumps(
            {
                "picker": True,
                "notifications": True,
                "tray": False,
                "wallpaper": None,
                "shell": str(repo / "assets/examples/shell.lua"),
            }
        )
    )
    resident = start([resident_bin, "resident", static_config], "static")
    wait(lambda: state(0, False, False), "static panels")
    wait(lambda: "lua_bytes=0" in log("static"), "zero VM admission")
    wait(
        lambda: actual_pixel(A, raw(A), 810, 35) == (49, 80, 112),
        "static button pixels",
    )
    assert status()["shell_lua_bytes"] == 0
    # 440px panel centered on the 1280px output: the action is at x=746.
    event("point 746 24 2304 720", "motion_processed")
    button("down")
    button("up")
    wait(lambda: state(1, True, False), "static shell action")
    assert status()["shell_lua_bytes"] == 0
    key("escape")
    wait(lambda: state(0, False, False), "static picker retirement")
    stop(resident)
    assert resident.returncode == 0
    assert (
        log("static").count("native UI connection opened")
        == log("static").count("native UI connection retired")
        == 1
    )
    facts["static_vm_bytes"] = 0
    invalid = root / "invalid.lua"
    invalid.write_text(unified.rstrip()[:-1] + ",bad=true}\n")
    bad = root / "invalid.json"
    bad.write_text(
        json.dumps(
            {
                "picker": True,
                "notifications": True,
                "tray": False,
                "wallpaper": None,
                "shell": str(invalid),
            }
        )
    )
    q = subprocess.run(
        [resident_bin, "resident", bad],
        env=env,
        capture_output=True,
        text=True,
        timeout=5,
    )
    (out / "invalid.log").write_text(q.stdout + q.stderr)
    assert q.returncode != 0 and "shell generation admitted" not in q.stderr
    bad.write_text(
        json.dumps(
            {
                "picker": False,
                "notifications": True,
                "tray": False,
                "wallpaper": None,
                "shell": str(path),
            }
        )
    )
    q = subprocess.run(
        [resident_bin, "resident", bad],
        env=env,
        capture_output=True,
        text=True,
        timeout=5,
    )
    (out / "disabled.log").write_text(q.stdout + q.stderr)
    assert q.returncode != 0 and "shell generation admitted" not in q.stderr
    fifo = root / "fifo.lua"
    os.mkfifo(fifo, 0o600)
    bad.write_text(
        json.dumps(
            {
                "picker": True,
                "notifications": True,
                "tray": False,
                "wallpaper": None,
                "shell": str(fifo),
            }
        )
    )
    q = subprocess.run(
        [resident_bin, "resident", bad],
        env=env,
        capture_output=True,
        text=True,
        timeout=3,
    )
    (out / "fifo.log").write_text(q.stdout + q.stderr)
    assert q.returncode != 0 and "ResidentConfigNotRegularFile" in q.stderr
    resident = start([resident_bin, "resident", resident_config], "resident")
    wait(lambda: state(0, False, False), "both panel roles")
    wait(lambda: occurrence(A) and occurrence(B), "both panel occurrences")
    a = frame("initial", A, 590, 63, (112, 64, 48))
    b = frame("initial", B, 590, 63, (96, 64, 176))
    initial = {A: occurrence(A), B: occurrence(B)}
    assert (a[2], a[3]) == (1280, 720) and (b[2], b[3]) == (1536, 960)
    assert counts()["opened"] == 1 and timers(resident.pid) == 1
    x = measure(resident.pid)
    time.sleep(2)
    y = measure(resident.pid)
    facts["unified_idle"] = {
        "pss_kib": y["pss_kib"],
        "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
        "fds": len(y["fds"]),
        "shm_maps": len(y["shm_maps"]),
        "timers": timers(resident.pid),
    }
    click(B, 480, 36)
    receipt(
        "ACTION_PASS output="
        + B
        + " occurrence="
        + str(initial[B]["occurrence"])
        + " generation=1 key=21 count=1"
    )
    b = frame("local-action", B, 590, 63, (33, 122, 80))
    assert pixel(A, raw(A), 590, 63) == (112, 64, 48)
    signals = start(
        [
            "stdbuf",
            "-oL",
            "gdbus",
            "monitor",
            "--session",
            "--dest",
            "org.freedesktop.Notifications",
        ],
        "signals",
    )
    wait(lambda: "Monitoring" in log("signals"), "signals")
    nid = notify("Shell composed notification")
    wait(lambda: state(1, False, True), "banner alongside panels")
    bn, bi = wait(banner, "banner pixels")
    save("banner", bn, bi)
    click(A, 300, 36)
    receipt("PANEL_PICKER_RECEIPT accepted=true enabled=true")
    wait(lambda: state(2, True, True), "all three roles visible")
    pn, pi = wait(picker_frame, "variant picker pixels")
    save("picker", pn, pi)
    facts["visible"] = {
        "pss_kib": pss(resident.pid),
        "roles": state(2, True, True),
        "shm_maps": len(measure(resident.pid)["shm_maps"]),
    }
    # Pointer is directed to another panel while the picker owns its keyboard role.
    click(A, 480, 36)
    receipt(
        "ACTION_PASS output="
        + A
        + " occurrence="
        + str(initial[A]["occurrence"])
        + " generation=1 key=21 count=1"
    )
    assert state(2, True, True)
    key("a")
    key("enter")
    wait(
        lambda: marker.exists() and marker.read_text() == "99",
        "actual synthetic launch",
    )
    wait(lambda: state(1, False, True), "picker retires only")
    db("CloseNotification", f"uint32 {nid}")
    closed(nid, 3)
    wait(lambda: state(0, False, False), "banner retires only")
    print("COEXISTENCE_PASS", mode, flush=True)
    nid = notify("Shell second")
    wait(lambda: state(1, False, True), "second banner")
    assert notify("Shell replaced", nid) == nid
    run(resident_bin, "picker")
    wait(lambda: state(2, True, True), "second concurrent roles")
    bn, bi = wait(banner, "replaced banner")
    # Far right, outside the picker and panel; banner itself owns the click.
    xx = (1280 if bn == A else 1280 + 1024) - 35
    event(f"point {xx} 119 2304 720", "motion_processed")
    button("down")
    button("up")
    closed(nid, 2)
    wait(lambda: state(1, True, False), "banner dismissed, picker survives")
    key("escape")
    wait(lambda: state(0, False, False), "picker escape")
    print("INDEPENDENT_INPUT_PASS", mode, flush=True)
    apply(True, True, 1.75)
    wait(lambda: raw(B)[2:] == (1792, 1120), "fractional change")
    same_surface(B, initial[B])
    same_surface(A, initial[A])
    frame("density", B, 590, 63, (33, 122, 80))
    apply(True, False)
    wait(lambda: state(0, False, False, 1), "one panel")
    apply(True, True)
    wait(lambda: state(0, False, False), "two panels return")
    wait(lambda: len(created(B)) == 2, "new occurrence")
    frame("returned", B, 590, 63, (96, 64, 176))
    same_surface(A, initial[A])
    apply(False, False)
    wait(lambda: state(0, False, False, 0), "zero panels")
    wait(
        lambda: (
            timers(resident.pid) == 0 and len(measure(resident.pid)["shm_maps"]) == 0
        ),
        "zero output resource retirement",
    )
    apply(True, True)
    wait(lambda: state(0, False, False), "restored two panels")
    wait(lambda: timers(resident.pid) == 1, "clock restored")
    assert counts()["opened"] == 1
    # Deliberately lose the isolated compositor with all roles active.
    nid = notify("Shell display loss")
    wait(lambda: state(1, False, True), "banner before display loss")
    run(resident_bin, "picker")
    wait(lambda: state(2, True, True), "all roles before display loss")
    stop(actor)
    stop(server)

    def failed():
        st = status()
        return (
            st
            and st["pid"] == resident.pid
            and st["shell_panel_state"] == "failed"
            and st["shell_panels"] == 0
            and not st["panel_registry"]
            and not st["picker_visible"]
            and not st["notification_visible"]
            and st["native_ui_users"] == 0
            and st["shell_lua_bytes"] == 0
        )

    wait(failed, "shared display loss contained")
    wait(
        lambda: (
            timers(resident.pid) == 0 and len(measure(resident.pid)["shm_maps"]) == 0
        ),
        "failed role cleanup",
    )
    db("CloseNotification", f"uint32 {nid}")
    closed(nid, 3)
    nid = notify("D-Bus survives graphics failure")
    db("CloseNotification", f"uint32 {nid}")
    closed(nid, 3)
    assert failed()
    facts["disconnect_contained"] = True
    stop(resident)
    assert resident.returncode == 0
    facts["lifetime"] = counts()
    assert (
        counts()["opened"] == counts()["retired"] == 1
        and counts()["panels_created"] == counts()["panels_retired"]
    )
    # Startup with no compositor still serves logical notification operations.
    resident = start([resident_bin, "resident", resident_config], "missing-display")
    wait(failed, "missing display contained")

    def bus_owned():
        q = subprocess.run(
            [
                "gdbus",
                "call",
                "--session",
                "--dest",
                "org.freedesktop.DBus",
                "--object-path",
                "/org/freedesktop/DBus",
                "--method",
                "org.freedesktop.DBus.NameHasOwner",
                "org.freedesktop.Notifications",
            ],
            env=env,
            capture_output=True,
            text=True,
            timeout=3,
        )
        return q.returncode == 0 and "true" in q.stdout

    wait(bus_owned, "notification bus owned without display")
    nid = notify("Missing compositor")
    db("CloseNotification", f"uint32 {nid}")
    assert failed()
    stop(resident)
    assert resident.returncode == 0
    facts["missing_display_contained"] = True
    facts["invalid_rejected"] = True
    facts["fifo_rejected"] = True
    facts["runtime_retired"] = True
    print("TOPOLOGY_AND_LIFETIME_PASS", mode, facts["lifetime"], flush=True)
finally:
    for q in children[::-1]:
        stop(q)
    for f in files:
        f.close()
    shutil.rmtree(runtime, ignore_errors=True)
    atexit.unregister(shutil.rmtree)
(out / "receipt.json").write_text(json.dumps(facts, indent=2))
