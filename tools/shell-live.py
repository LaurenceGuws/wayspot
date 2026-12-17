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


def seqpacket_count(descriptors):
    inodes = {x[8:-1] for x in descriptors if x.startswith("socket:[")}
    rows = [fields for line in Path("/proc/net/unix").read_text().splitlines()[1:]
            if len(fields := line.split()) >= 7 and fields[6] in inodes]
    print("RESIDENT_SEQPACKET_ROWS", [fields[4:] for fields in rows if fields[4] == "0005"], flush=True)
    return sum(fields[4] == "0005" and fields[5] == "03" and len(fields) == 7 for fields in rows)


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

    # Pure native declarative state: one generation shared by two real
    # outputs, one local subscriber, and the live picker visibility owner.
    reactive_lua = root / "reactive.lua"
    reactive_lua.write_text("""
return Shell {
 properties={{name="shared",initial=0,min=0,max=1},{name="level",initial=0,min=0,max=1}},
 panels={
  Panel{id=1,output="HEADLESS-2",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
   Label{id=2,width=80,height=64,color=0x303040,bind="shared"},
   Label{id=3,width=80,height=64,color=0x303040,bind="level"},
   Label{id=4,width=100,height=64,color=0x303040,bind="picker_visible"},
   Button{id=5,width=100,height=64,color=0x315070,text="+ shared",adjust={property="shared",delta=1}},
   Button{id=6,width=100,height=64,color=0x315070,text="+ level",adjust={property="level",delta=1}},
   Button{id=7,width=100,height=64,color=0x315070,text="- shared",adjust={property="shared",delta=-1}}
  }},
  Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
   Label{id=2,width=80,height=64,color=0x303040,bind="shared"},
   Button{id=3,width=100,height=64,color=0x315070,text="+ shared",adjust={property="shared",delta=1}},
   Button{id=4,width=100,height=64,color=0x315070,text="- shared",adjust={property="shared",delta=-1}},
   Button{id=5,width=100,height=64,color=0x315070,text="+ level",adjust={property="level",delta=1}}
  }}
 }}
""")
    reactive_config = root / "reactive.json"
    reactive_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(reactive_lua),
    }))

    def crop(name, img, x, y, width, height):
        _, data, w, _ = img
        scale = scales[name]
        x = int(((1280 if name == A else 1024) - 640) / 2 * scale + x * scale)
        y = int(y * scale)
        width, height = int(width * scale), int(height * scale)
        return b"".join(data[(row * w + x) * 3:(row * w + x + width) * 3]
                        for row in range(y, y + height))

    def reactive_count():
        st = status()
        assert st and st["pid"] == resident.pid
        return st["shell_presentations"]

    def shared_pixels(name):
        return crop(name, raw(name), 8, 8, 80, 64)

    def level_pixels():
        return crop(A, raw(A), 96, 8, 80, 64)

    def visibility_pixels():
        return crop(A, raw(A), 184, 8, 100, 64)

    resident = start([resident_bin, "resident", reactive_config], "reactive")
    wait(lambda: state(0, False, False), "reactive panels")
    frame("reactive-initial", A, 10, 60, (48, 48, 64))
    frame("reactive-initial", B, 10, 60, (48, 48, 64))
    # Let the compositor settle its initial density negotiation. The actual
    # output captures and cumulative release-mode presentation count are
    # independent of debug logging.
    time.sleep(.25)
    assert status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    initial_a, initial_b = shared_pixels(A), shared_pixels(B)
    initial_level, hidden = level_pixels(), visibility_pixels()
    initial_counts = reactive_count()
    x = measure(resident.pid)
    time.sleep(2)
    y = measure(resident.pid)
    assert initial_counts == reactive_count()
    facts["reactive_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                              "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}

    click(B, 140, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=true value=1" in log("reactive"), "shared adjustment")
    wait(lambda: shared_pixels(A) != initial_a and shared_pixels(B) != initial_b, "shared label pixels")
    shared_a, shared_b = shared_pixels(A), shared_pixels(B)
    assert initial_level == level_pixels() and hidden == visibility_pixels()
    save("reactive-shared", A)
    save("reactive-shared", B)
    counts_after_shared = reactive_count()
    assert counts_after_shared == initial_counts + 2

    click(B, 140, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=false value=1" in log("reactive"), "bounded no-op")
    time.sleep(.25)
    assert counts_after_shared == reactive_count()
    assert shared_pixels(A) == shared_a and shared_pixels(B) == shared_b

    click(B, 350, 36)
    wait(lambda: "PROPERTY_UPDATE binding=7 changed=true value=1" in log("reactive"), "single subscriber adjustment")
    wait(lambda: level_pixels() != initial_level, "single subscriber label pixels")
    level_one = level_pixels()
    time.sleep(.25)
    assert reactive_count() == counts_after_shared + 1
    assert shared_pixels(A) == shared_a and shared_pixels(B) == shared_b
    assert visibility_pixels() == hidden

    run(resident_bin, "picker")
    wait(lambda: state(1, True, False), "externally summoned picker")
    wait(lambda: visibility_pixels() != hidden, "native picker visibility pixels")
    assert reactive_count() == counts_after_shared + 2
    run(resident_bin, "picker", "dismiss")
    wait(lambda: state(0, False, False), "externally dismissed picker")
    wait(lambda: visibility_pixels() == hidden, "restored picker visibility pixels")
    assert reactive_count() == counts_after_shared + 3

    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1), "reactive one output")
    assert shared_pixels(A) == shared_a and level_pixels() == level_one
    apply(True, True, 1.5)
    wait(lambda: state(0, False, False), "reactive output returned")
    wait(lambda: shared_pixels(B) == shared_b, "shared value survives new output occurrence")
    assert shared_pixels(A) == shared_a
    click(A, 550, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=true value=0" in log("reactive"), "negative adjustment")
    wait(lambda: shared_pixels(A) == initial_a and shared_pixels(B) == initial_b, "shared value restored")
    assert level_pixels() == level_one and status()["shell_lua_bytes"] == 0
    stop(resident)
    assert resident.returncode == 0
    assert log("reactive").count("PANEL_CREATE ") == log("reactive").count("PANEL_RETIRE ") == 3

    resident = start([resident_bin, "resident", reactive_config], "reactive-restart")
    wait(lambda: state(0, False, False), "new reactive generation")
    wait(lambda: shared_pixels(A) == initial_a and level_pixels() == initial_level and shared_pixels(B) == initial_b,
         "new generation resets initial values")
    assert status()["shell_lua_bytes"] == 0
    stop(resident)
    assert resident.returncode == 0
    facts["reactive"] = {"shared_pixels": True, "bounded_no_damage": True, "selective_subscriber": True,
                         "picker_visibility": True, "hotplug_retains_state": True, "restart_resets": True,
                         "negative_adjust": True}
    print("REACTIVE_BINDINGS_PASS", flush=True)

    # Count-driven collection with one startup-only factory. Conditional
    # descendants own neither input nor clock subscriptions while hidden.
    dynamic_lua = root / "dynamic.lua"
    dynamic_lua.write_text("""
local calls=0
local colors={0x704030,0x406070,0x406030}
local items=Repeat{property="count",limit=3,item=function(i)
 calls=calls+1
 return Button{id=100+i,width=64,height=64,color=colors[i],text="Item "..i,
               adjust={property="score",delta=i}}
end}
assert(calls==3)
return Shell{
 properties={{name="count",initial=0,min=0,max=3},
             {name="mode",initial=0,min=0,max=2},
             {name="score",initial=0,min=0,max=20}},
 panels={Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
  Button{id=2,width=48,height=64,color=0x315070,text="-",adjust={property="count",delta=-1}},
  Button{id=3,width=48,height=64,color=0x315070,text="+",adjust={property="count",delta=1}},
  Row{id=4,width=204,height=64,padding=0,gap=4,color=0x202830,children=items},
  Button{id=5,width=64,height=64,color=0x315070,text="Mode",adjust={property="mode",delta=1}},
  Row{id=6,width=156,height=64,padding=0,gap=4,color=0x303020,when={property="mode",at_least=2},children={
   Clock{id=7,width=100,height=64,color=0x24405a},
   Label{id=8,width=48,height=64,color=0x303040,bind="score"}
  }},
  Button{id=9,width=64,height=64,color=0x315070,text="Hide",adjust={property="mode",delta=-2}}
 }}}}
""")
    dynamic_config = root / "dynamic.json"
    dynamic_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(dynamic_lua),
    }))

    def both_pixels(x, y, rgb):
        return all(pixel(name, raw(name), x, y) == rgb for name in (A, B))

    def score_pixels(name):
        return crop(name, raw(name), 508, 8, 48, 64)

    resident = start([resident_bin, "resident", dynamic_config], "dynamic")
    wait(lambda: state(0, False, False), "dynamic panels")
    empty_rgb, first_rgb, second_rgb = (32, 40, 48), (112, 64, 48), (64, 96, 112)
    wait(lambda: both_pixels(130, 60, empty_rgb) and both_pixels(420, 60, (49, 80, 112)),
         "empty collection and collapsed conditional")
    time.sleep(.25)
    assert status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    empty_count = reactive_count()
    click(B, 130, 36)
    time.sleep(.25)
    assert "PROPERTY_UPDATE binding=8" not in log("dynamic")
    assert reactive_count() == empty_count

    click(B, 80, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=true value=1" in log("dynamic"), "one item")
    wait(lambda: both_pixels(130, 60, first_rgb), "first item pixels on both outputs")
    assert both_pixels(198, 60, empty_rgb) and reactive_count() == empty_count + 2
    one_count = reactive_count()
    click(A, 130, 36)
    wait(lambda: "PROPERTY_UPDATE binding=8 changed=true value=1" in log("dynamic"), "hidden label property")
    time.sleep(.25)
    assert reactive_count() == one_count

    click(A, 80, 36)
    wait(lambda: both_pixels(198, 60, second_rgb), "second item pixels on both outputs")
    assert reactive_count() == one_count + 2
    two_count = reactive_count()
    save("dynamic-two", A)
    save("dynamic-two", B)
    click(B, 355, 36)
    wait(lambda: "PROPERTY_UPDATE binding=7 changed=true value=1" in log("dynamic"), "unchanged predicate")
    time.sleep(.25)
    assert reactive_count() == two_count and timers(resident.pid) == 0

    click(B, 355, 36)
    wait(lambda: "PROPERTY_UPDATE binding=7 changed=true value=2" in log("dynamic"), "conditional activated")
    wait(lambda: both_pixels(420, 60, (36, 64, 90)) and both_pixels(590, 60, (49, 80, 112)),
         "clock and shifted button visible")
    wait(lambda: timers(resident.pid) == 1, "single shared clock subscription")
    score_a, score_b = score_pixels(A), score_pixels(B)
    mode_events = log("dynamic").count("PROPERTY_UPDATE binding=7")
    # Old hit coordinates now belong to a non-interactive clock.
    click(B, 420, 36)
    time.sleep(.25)
    assert log("dynamic").count("PROPERTY_UPDATE binding=7") == mode_events
    click(B, 198, 36)
    wait(lambda: "PROPERTY_UPDATE binding=8 changed=true value=3" in log("dynamic"), "second item native action")
    wait(lambda: score_pixels(A) != score_a and score_pixels(B) != score_b, "both score labels updated")
    save("dynamic-expanded", A)
    save("dynamic-expanded", B)
    click(A, 590, 36)
    wait(lambda: both_pixels(420, 60, (49, 80, 112)) and timers(resident.pid) == 0,
         "conditional collapsed and timer retired")
    wait(lambda: both_pixels(590, 60, (23, 32, 42)), "trailing button reflowed")
    click(A, 25, 36)
    wait(lambda: both_pixels(198, 60, empty_rgb), "second item removed")
    click(B, 25, 36)
    wait(lambda: both_pixels(130, 60, empty_rgb), "collection empty")
    score_events = log("dynamic").count("PROPERTY_UPDATE binding=8")
    after_empty = reactive_count()
    click(A, 130, 36)
    time.sleep(.25)
    assert log("dynamic").count("PROPERTY_UPDATE binding=8") == score_events
    assert reactive_count() == after_empty

    click(B, 80, 36)
    wait(lambda: both_pixels(130, 60, first_rgb), "first stable item returned")
    click(A, 80, 36)
    wait(lambda: both_pixels(198, 60, second_rgb), "second stable item returned")
    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1), "dynamic one output")
    assert pixel(A, raw(A), 198, 60) == second_rgb
    apply(True, True, 1.5)
    wait(lambda: state(0, False, False), "dynamic output returned")
    wait(lambda: both_pixels(198, 60, second_rgb), "collection restored on new occurrence")
    time.sleep(.25)
    x = measure(resident.pid)
    count_idle = reactive_count()
    time.sleep(2)
    y = measure(resident.pid)
    assert count_idle == reactive_count() and status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    facts["dynamic_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                             "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}
    stop(resident)
    assert resident.returncode == 0
    assert log("dynamic").count("PANEL_CREATE ") == log("dynamic").count("PANEL_RETIRE ") == 3
    facts["dynamic"] = {"factory_admission_only": True, "empty_grow_shrink": True,
                        "shared_pixels": True, "hidden_input_refused": True, "hidden_label_no_damage": True,
                        "unchanged_predicate_no_damage": True, "reflow_hit_geometry": True,
                        "clock_subscription_retired": True, "hotplug_retains_collection": True}
    print("DYNAMIC_COMPOSITION_PASS", flush=True)

    # Native Snowman watch: real mapped windows, actual text crops and focus
    # receipt. Slot positions are presentation, not window identities.
    windows_lua = root / "windows.lua"
    windows_lua.write_text("""
local calls=0
local items=Windows{limit=2,item=function(i)
 calls=calls+1
 return WindowItem{id=100+i,width=192,height=64,color=0x704030}
end}
assert(calls==2)
return Shell{panels={Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
 Row{id=2,width=400,height=64,padding=0,gap=8,color=0x202830,children=items},
 Button{id=3,width=160,height=64,color=0x315070,text="Applications",action="picker"}
}}}}
""")
    windows_config = root / "windows.json"
    windows_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(windows_lua),
    }))

    def observed():
        return call("desktop", "get", "--mapped")

    def focused():
        return observed()["human"]["focused_window"]

    def win_count(n):
        st = status()
        return st and st["pid"] == resident.pid and st["shell_window_state"] == "active" and st["shell_window_count"] == n

    def window_pixels():
        return tuple(crop(name, raw(name), x, 8, 192, 64) for name in (A, B) for x in (8, 208))

    def quiet_presentations():
        time.sleep(.25)
        return reactive_count()

    def mapped_actor(name, color):
        client = start([actor_bin, name, color], name, True)
        wait(lambda: '"event":"frame_done"' in log(name), name + " frame")
        identity = wait(lambda: next((w["id"] for w in observed()["windows"] if w["title"] == name), None), name + " mapped")
        return client, identity

    assert len(observed()["windows"]) == 1
    resident = start([resident_bin, "resident", windows_config], "windows")
    wait(lambda: state(0, False, False) and win_count(1), "native window watch")
    wait(lambda: both_pixels(18, 60, first_rgb) and both_pixels(218, 60, empty_rgb), "initial one native item")
    assert status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    initial_windows = quiet_presentations()
    alpha, aid = mapped_actor("r11-alpha", "00ff00")
    wait(lambda: win_count(2) and both_pixels(218, 60, first_rgb), "mapped alpha grew both panels")
    assert reactive_count() >= initial_windows + 2
    beta, bid = mapped_actor("r11-beta", "0000ff")
    assert aid != bid and len(observed()["windows"]) == 3
    # Establish an exact ordered prefix, regardless of the compositor's map policy.
    call("window", "focus", aid)
    call("window", "focus", bid)
    wait(lambda: focused() == bid, "beta focused")
    time.sleep(.3)
    assert win_count(2)
    before = window_pixels()
    before_count = quiet_presentations()
    # Rename the second row while its pointer button is held. The changed
    # projection must cancel the old press, even with the same native ID.
    point(B, 228, 36)
    button("down")
    pressed_history = observed()["human"]["recent_window_ids"]
    send(alpha, "meta-title_premap\n")
    wait(lambda: any(w["id"] == aid and w["title"] == "Fresh epoch" for w in observed()["windows"]), "alpha rename")
    wait(lambda: reactive_count() >= before_count + 2 and window_pixels()[1] != before[1] and window_pixels()[3] != before[3], "rename repaints second row on both outputs")
    renamed_count = quiet_presentations()
    before_focus = log("windows").count("window focus applied")
    button("up")
    time.sleep(.25)
    assert observed()["human"]["recent_window_ids"] == pressed_history
    assert log("windows").count("window focus applied") == before_focus
    assert reactive_count() == renamed_count
    before = window_pixels()
    # Fresh click selects the exact second record, not the old slot index.
    click(A, 228, 36)
    wait(lambda: f"window focus applied id={aid}" in log("windows") and focused() == aid, "native alpha focus receipt")
    wait(lambda: all(a != b for a, b in zip(window_pixels(), before)), "MRU reorder pixels on both outputs")
    save("windows-reordered", A)
    save("windows-reordered", B)
    # The third record is beyond the admitted presentation limit. Rename it
    # only after putting beta outside the visible prefix.
    actor_id = next(w["id"] for w in observed()["windows"] if w["title"] == "picker-input")
    call("window", "focus", actor_id)
    call("window", "focus", aid)
    wait(lambda: focused() == aid, "alpha focused with actor second")
    time.sleep(.3)
    before = window_pixels()
    before_count = quiet_presentations()
    send(beta, "meta-title_premap\n")
    wait(lambda: any(w["id"] == bid and w["title"] == "Fresh epoch" for w in observed()["windows"]), "hidden beta rename")
    time.sleep(.25)
    assert reactive_count() == before_count and window_pixels() == before
    # Identical captions now identify two different native windows. Reordering
    # still invalidates their identity, even though the two captions match.
    call("window", "focus", bid)
    wait(lambda: focused() == bid, "beta focused with duplicate caption")
    time.sleep(.3)
    before_count = quiet_presentations()
    click(B, 228, 36)
    wait(lambda: focused() == aid and log("windows").count(f"window focus applied id={aid}") == 2, "duplicate-title exact focus")
    wait(lambda: reactive_count() >= before_count + 2, "duplicate title identity reorder")
    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1) and win_count(2), "watch survives output retirement")
    apply(True, True, 1.5)
    wait(lambda: state(0, False, False) and win_count(2) and both_pixels(218, 60, first_rgb), "watch reused on output return")
    stop(beta)
    wait(lambda: len(observed()["windows"]) == 2 and win_count(2), "beta removed")
    stop(alpha)
    wait(lambda: win_count(1) and both_pixels(218, 60, empty_rgb), "last extra window removed")
    before_focus = log("windows").count("window focus applied")
    before_count = quiet_presentations()
    click(A, 228, 36)
    time.sleep(.25)
    assert log("windows").count("window focus applied") == before_focus and reactive_count() == before_count
    save("windows-shrunk", A)
    save("windows-shrunk", B)
    x = measure(resident.pid)
    before_count = reactive_count()
    time.sleep(2)
    y = measure(resident.pid)
    assert reactive_count() == before_count and status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    # No helper process to keep alive or orphan.
    assert not Path(f"/proc/{resident.pid}/task/{resident.pid}/children").read_text().strip()
    print("WINDOW_IDLE_FDS", y["fds"], flush=True)
    assert seqpacket_count(y["fds"]) == 1
    facts["window_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                            "fds": len(y["fds"]), "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}
    stop(resident)
    assert resident.returncode == 0
    assert log("windows").count("PANEL_CREATE ") == log("windows").count("PANEL_RETIRE ") == 3

    # A non-Snowman session refuses only the window provider, not the static
    # shell or picker. No alternate endpoint, retries, or stale records.
    env["XDG_SESSION_DESKTOP"] = "Hyprland"
    resident = start([resident_bin, "resident", windows_config], "windows-unavailable")
    env["XDG_SESSION_DESKTOP"] = "Snowman"
    wait(lambda: state(0, False, False) and status()["shell_window_state"] == "failed", "unsupported provider isolated")
    wait(lambda: both_pixels(18, 60, empty_rgb) and both_pixels(430, 60, (49, 80, 112)), "static controls survive refusal")
    assert status()["shell_window_count"] == 0
    stop(resident)
    assert resident.returncode == 0
    facts["windows"] = {"native_watch": True, "bounded_growth_shrink": True, "actual_title_pixels": True,
                        "stale_press_refused": True, "verified_focus": True, "duplicate_title_identity": True,
                        "hidden_record_no_damage": True, "output_churn": True, "provider_refusal_contained": True,
                        "no_helper": True}
    print("WINDOW_COLLECTION_PASS", flush=True)

    # Workspace and window records share the exact joined observation.
    # Active workspace colors are output-local, independent of pointer focus.
    workspace_lua = root / "workspaces.lua"
    workspace_lua.write_text("""
local calls=0
local spaces=Workspaces{limit=4,item=function(i)
 calls=calls+1
 return WorkspaceItem{id=100+i,width=56,height=64,color=0x303040,active_color=0x217a50,occupied_color=0x704030}
end}
local windows=Windows{limit=2,item=function(i)
 calls=calls+1
 return WindowItem{id=200+i,width=164,height=64,color=0x406070}
end}
assert(calls==6)
return Shell{panels={Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
 Row{id=2,width=240,height=64,padding=0,gap=4,color=0x202830,children=spaces},
 Row{id=3,width=336,height=64,padding=0,gap=8,color=0x202830,children=windows},
 Button{id=4,width=32,height=64,color=0x315070,text="+",action="picker"}
}}}}
""")
    workspace_config = root / "workspaces.json"
    workspace_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(workspace_lua),
    }))
    active_rgb, occupied_rgb, unoccupied_rgb = (33, 122, 80), (112, 64, 48), (48, 48, 64)

    def workspace_count(n, w):
        st = status()
        return st and st["pid"] == resident.pid and st["shell_workspace_state"] == "active" and st["shell_workspace_count"] == n and st["shell_window_state"] == "active" and st["shell_window_count"] == w

    def projection():
        obs = observed()
        spaces = sorted((w for w in obs["workspaces"] if w["owner"] is None), key=lambda w: w["id"])[:4]
        return obs, spaces

    def workspace_x(i):
        return 18 + 60 * i

    def workspace_style_matches():
        obs, spaces = projection()
        for name in (A, B):
            output = next((m["logical_output_id"] for m in obs["monitors"] if m["name"] == name and m["enabled"]), None)
            img = raw(name)
            for i in range(4):
                if i >= len(spaces):
                    expected = empty_rgb
                else:
                    w = spaces[i]
                    expected = active_rgb if output is not None and w["presented_output_id"] == output else occupied_rgb if w["mapped_window_count"] else unoccupied_rgb
                if pixel(name, img, workspace_x(i), 60) != expected:
                    return False
        return True

    def current_workspace(name):
        obs = observed()
        output = next(m["logical_output_id"] for m in obs["monitors"] if m["name"] == name and m["enabled"])
        return next(w["id"] for w in obs["workspaces"] if w["presented_output_id"] == output)

    assert len(projection()[1]) == 3
    resident = start([resident_bin, "resident", workspace_config], "workspaces")
    wait(lambda: state(0, False, False) and workspace_count(3, 1), "joined provider active")
    wait(workspace_style_matches, "each panel shows its own active workspace")
    assert status()["shell_lua_bytes"] == 0 and timers(resident.pid) == 0
    quiet_presentations()
    time.sleep(.3)
    joined_fds = fds(resident.pid)
    print("WORKSPACE_IDLE_FDS", joined_fds, flush=True)
    assert seqpacket_count(joined_fds) == 1, "both collections use one watch descriptor"
    # Non-watch descriptors may vary (for example transient control clients or
    # closed stdin); the connected unnamed seqpacket count is the invariant.
    save("workspace-initial", A)
    save("workspace-initial", B)
    # An agent-owned managed workspace never enters the human selector.
    old_count = quiet_presentations()
    call("agent", "register", "r12-fixture")
    owned = call("workspace", "create", "--agent", "r12-fixture")["id"]
    wait(lambda: any(w["id"] == owned and w["owner"] is not None for w in observed()["workspaces"]), "owned workspace observed")
    time.sleep(.25)
    assert workspace_count(3, 1) and reactive_count() == old_count and workspace_style_matches()
    assert call("workspace", "remove", owned, "--agent", "r12-fixture")["status"] == "removed"
    call("agent", "remove", "r12-fixture")
    time.sleep(.25)
    assert workspace_count(3, 1) and reactive_count() == old_count and workspace_style_matches()
    a_before, b_before = current_workspace(A), current_workspace(B)
    old_count = quiet_presentations()
    created_workspace = call("workspace", "create")["id"]
    wait(lambda: workspace_count(4, 1) and workspace_style_matches(), "managed workspace appears on both panels")
    assert reactive_count() >= old_count + 2
    # Activate an empty workspace through the A panel. Only A's presentation
    # changes; B keeps its active marker. No invented window selection.
    point(A, workspace_x(3), 36)
    count_before = quiet_presentations()
    button("down")
    button("up")
    wait(lambda: f"workspace focus applied id={created_workspace}" in log("workspaces") and current_workspace(A) == created_workspace, "verified empty workspace focus")
    wait(workspace_style_matches, "new A active marker")
    assert current_workspace(B) == b_before
    assert observed()["human"]["focused_window"] is None
    assert quiet_presentations() == count_before + 1, "output-selective workspace damage"
    save("workspace-selected", A)
    save("workspace-selected", B)

    # Real mapping changes both window rows and workspace occupancy from one
    # joined packet. Then restore the prior workspace before retirement tests.
    extra, extra_id = mapped_actor("r12-occupancy", "22cc77")
    wait(lambda: workspace_count(4, 2) and both_pixels(438, 60, second_rgb) and workspace_style_matches(), "joined window and workspace update")
    save("workspace-occupied", A)
    save("workspace-occupied", B)
    stop(extra)
    wait(lambda: workspace_count(4, 1) and both_pixels(438, 60, empty_rgb) and workspace_style_matches(), "joined shrink")
    obs, spaces = projection()
    prior_index = next(i for i,w in enumerate(spaces) if w["id"] == a_before)
    click(A, workspace_x(prior_index), 36)
    wait(lambda: current_workspace(A) == a_before and workspace_style_matches(), "prior presentation restored")
    # An unowned fifth item is bounded out. Removing the fourth while
    # pressed replaces its exact ID at the same position and cancels the press.
    old_count = quiet_presentations()
    replacement = call("workspace", "create")["id"]
    wait(lambda: any(w["id"] == replacement for w in observed()["workspaces"]), "fifth human workspace")
    time.sleep(.25)
    assert workspace_count(4, 1) and reactive_count() == old_count
    prior_pixels = tuple(crop(name, raw(name), 188, 8, 56, 64) for name in (A,B))
    point(B, workspace_x(3), 36)
    button("down")
    before_actions = log("workspaces").count("workspace focus applied")
    count_before = quiet_presentations()
    assert call("workspace", "remove", created_workspace)["status"] == "removed"
    wait(lambda: reactive_count() >= count_before + 2 and all(crop(name, raw(name),188,8,56,64) != prior_pixels[i] for i,name in enumerate((A,B))), "removed identity replaced at same slot")
    count_before = quiet_presentations()
    button("up")
    time.sleep(.25)
    assert log("workspaces").count("workspace focus applied") == before_actions
    assert current_workspace(B) == b_before and reactive_count() == count_before
    assert call("workspace", "remove", replacement)["status"] == "removed"
    wait(lambda: workspace_count(3, 1) and workspace_style_matches(), "workspace list shrank")
    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1) and workspace_count(3, 1), "shared watch survives one output")
    apply(True, True, 1.5)
    wait(lambda: state(0, False, False) and workspace_count(3, 1) and workspace_style_matches(), "workspace presentation remapped")
    time.sleep(.25)
    x = measure(resident.pid)
    count_before = reactive_count()
    time.sleep(2)
    y = measure(resident.pid)
    assert reactive_count() == count_before and timers(resident.pid) == 0 and status()["shell_lua_bytes"] == 0
    assert not Path(f"/proc/{resident.pid}/task/{resident.pid}/children").read_text().strip()
    facts["workspace_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                               "fds": len(y["fds"]), "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}
    stop(resident)
    assert resident.returncode == 0
    assert log("workspaces").count("PANEL_CREATE ") == log("workspaces").count("PANEL_RETIRE ") == 3
    # Workspace-only subscription does not create a window collection.
    workspace_only = root / "workspace-only.lua"
    workspace_only.write_text(workspace_lua.read_text().replace(' Row{id=3,width=336,height=64,padding=0,gap=8,color=0x202830,children=windows},\n',''))
    workspace_only_config = root / "workspace-only.json"
    workspace_only_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(workspace_only),
    }))
    resident = start([resident_bin, "resident", workspace_only_config], "workspace-only")
    wait(lambda: state(0, False, False) and status()["shell_workspace_state"] == "active" and status()["shell_workspace_count"] == 3, "workspace-only provider")
    assert status()["shell_window_state"] == "disabled" and status()["shell_window_count"] == 0
    wait(workspace_style_matches, "workspace-only actual pixels")
    stop(resident)
    assert resident.returncode == 0
    facts["workspaces"] = {"shared_watch": True, "per_output_active": True, "verified_empty_selection": True,
                           "output_selective_damage": True, "joined_mapping": True, "owned_excluded": True,
                           "bounded_hidden_no_damage": True, "stale_press_refused": True,
                           "growth_shrink": True, "output_churn": True, "workspace_only": True}
    print("WORKSPACE_COLLECTION_PASS", flush=True)

    # R13: natural workspace width and shared remaining window width on both
    # outputs. Redraw follows the same logical rectangles as pointer input.
    flexible_lua = root / "flexible.lua"
    flexible_lua.write_text("""
local spaces=Workspaces{limit=4,item=function(i)
 return WorkspaceItem{id=100+i,width=56,height='fill',color=0x303040,
                      active_color=0x217a50,occupied_color=0x704030}
end}
local windows=Windows{limit=2,item=function(i)
 return WindowItem{id=200+i,width='fill',height='fill',
                   color=(i==1 and 0x406070 or 0x955030)}
end}
return Shell{panels={Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
 Row{id=2,width='fit',height='fill',padding=0,gap=4,color=0x202830,children=spaces},
 Row{id=3,width='fill',height='fill',padding=0,gap=8,color=0x202830,children=windows},
 Button{id=4,width=32,height='fill',color=0x315070,text="+",action="picker"}
}}}}
""")
    flexible_config = root / "flexible.json"
    flexible_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(flexible_lua),
    }))
    root_rgb, fill_first, fill_second = (23,32,42), (64,96,112), (149,80,48)
    resident = start([resident_bin, "resident", flexible_config], "flexible")
    wait(lambda: state(0, False, False) and workspace_count(3, 1), "flexible collections active")
    # Three workspaces occupy 176px; the window takes all 400px left in
    # its row. Cross-axis fill reaches the bottom of the 64px inner area.
    wait(lambda: both_pixels(186, 60, root_rgb) and both_pixels(202, 60, fill_first)
         and both_pixels(590, 69, fill_first) and both_pixels(610, 69, (49,80,112)), "one window fills natural remainder")
    save("flexible-one", A)
    save("flexible-one", B)
    flex_actor, flex_actor_id = mapped_actor("r13-flex", "33bbaa")
    # Remaining 400px minus 8px gap divides into 196px per window.
    wait(lambda: workspace_count(3, 2) and both_pixels(386, 60, fill_first)
         and both_pixels(390, 60, empty_rgb) and both_pixels(398, 60, fill_second)
         and both_pixels(590, 60, fill_second), "two windows share remainder")
    save("flexible-two", A)
    save("flexible-two", B)
    # A new fourth workspace consumes another 60px, reducing each fill
    # child to 166px. Keep the press in the first item through the reflow:
    # same key and pointer position are insufficient after geometry changes.
    point(A, 270, 36)
    button("down")
    focus_before = log("flexible").count("window focus applied")
    flexible_ws = call("workspace", "create")["id"]
    wait(lambda: workspace_count(4, 2) and both_pixels(202, 60, unoccupied_rgb)
         and both_pixels(246, 60, root_rgb) and both_pixels(416, 60, fill_first)
         and both_pixels(420, 60, empty_rgb) and both_pixels(430, 60, fill_second)
         and both_pixels(610, 60, (49,80,112)), "natural growth redistributes both fill children")
    button("up")
    time.sleep(.25)
    assert log("flexible").count("window focus applied") == focus_before
    save("flexible-grown", A)
    save("flexible-grown", B)
    call("window", "focus", flex_actor_id)
    wait(lambda: focused() == flex_actor_id, "exact first window established")
    time.sleep(.25)
    click(A, 270, 36)
    wait(lambda: f"window focus applied id={flex_actor_id}" in log("flexible") and focused() == flex_actor_id,
         "new fill geometry selects exact native window")
    assert call("workspace", "remove", flexible_ws)["status"] == "removed"
    wait(lambda: workspace_count(3, 2) and both_pixels(202,60,fill_first)
         and both_pixels(390,60,empty_rgb) and both_pixels(398,60,fill_second), "natural shrink restores fill widths")
    stop(flex_actor)
    wait(lambda: workspace_count(3, 1) and both_pixels(390,60,fill_first) and both_pixels(590,60,fill_first),
         "single record reclaims all remainder")
    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1) and workspace_count(3, 1), "flexible output retirement")
    apply(True, True, 1.5)
    wait(lambda: state(0, False, False) and workspace_count(3, 1)
         and both_pixels(390,60,fill_first) and both_pixels(590,69,fill_first), "flexible output return")
    time.sleep(.25)
    x = measure(resident.pid)
    presentation_before = reactive_count()
    time.sleep(2)
    y = measure(resident.pid)
    assert reactive_count() == presentation_before and timers(resident.pid) == 0 and status()["shell_lua_bytes"] == 0
    assert seqpacket_count(y["fds"]) == 1
    assert not Path(f"/proc/{resident.pid}/task/{resident.pid}/children").read_text().strip()
    facts["flexible_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                              "fds": len(y["fds"]), "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}
    stop(resident)
    assert resident.returncode == 0
    assert log("flexible").count("PANEL_CREATE ") == log("flexible").count("PANEL_RETIRE ") == 3
    facts["flexible"] = {"natural_width": True, "remaining_width": True, "equal_fill": True,
                         "cross_axis_fill": True, "growth_shrink": True, "stale_press_refused": True,
                         "exact_reflow_hit": True, "output_churn": True, "idle_no_helper": True}
    print("FLEXIBLE_LAYOUT_PASS", flush=True)

    # R14: use actual shaped widths within admitted maxima, not text length
    # estimates. Different DPI outputs each use their own frame painter.
    text_fit_lua = root / "text-fit.lua"
    text_fit_lua.write_text("""
local windows=Windows{limit=1,item=function(i)
 return WindowItem{id=10+i,width='fit',max_width=160,height='fill',color=0x704030}
end}
return Shell{properties={{name='n',initial=9,min=9,max=1000}},panels={
 Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
 Label{id=2,width='fit',max_width=96,height='fill',color=0x314151,text='iiii'},
 Label{id=3,width='fit',max_width=96,height='fill',color=0x315161,text='WWWW'},
 Label{id=4,width='fit',max_width=72,height='fill',inset_x=8,color=0x315171,bind='n'},
 Row{id=5,width='fit',height='fill',padding=0,gap=0,color=0x202830,children=windows},
 Label{id=6,width='fill',height='fill',color=0x405060,text='Remaining'},
 Button{id=7,width=40,height='fill',color=0x315070,text='+',adjust={property='n',delta=991}},
 Button{id=8,width=40,height='fill',color=0x315070,text='-',adjust={property='n',delta=-991}}
 }}}}
""")
    text_fit_config = root / "text-fit.json"
    text_fit_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": False, "wallpaper": None,
        "shell": str(text_fit_lua),
    }))
    text_colors = ((49,65,81), (49,81,97), (49,81,113), (112,64,48), (64,80,96))
    resident = start([resident_bin, "resident", text_fit_config], "text-fit")
    wait(lambda: state(0, False, False) and win_count(1), "intrinsic native window watch")

    def text_bounds(name):
        frame_img = raw(name)
        row_pixels = [pixel(name, frame_img, x, 60) for x in range(640)]
        spans = []
        for rgb in text_colors:
            xs = [i for i, color in enumerate(row_pixels) if color == rgb]
            if not xs or len(xs) != xs[-1] - xs[0] + 1:
                return None
            spans.append((xs[0], len(xs)))
        return spans

    def text_where(predicate):
        bounds = tuple(text_bounds(name) for name in (A,B))
        return bounds if all(bounds) and predicate(bounds) else None

    def shaped_bounds(bounds):
        return all(23 <= b[0][1] < 96 and b[1][1] > b[0][1] + 20
                   and b[1][1] <= 97 and b[4][0] + b[4][1] in (535,536,537)
                   for b in bounds)

    initial_fit = wait(lambda: text_where(shaped_bounds), "same length text has different shaped extent")
    save("text-fit-initial", A)
    save("text-fit-initial", B)
    count_before = quiet_presentations()
    click(A, 564, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=true value=1000" in log("text-fit"), "numeric property grows")
    grown_fit = wait(lambda: text_where(lambda bounds: all(
        b[2][1] > old[2][1] + 15 and b[3][0] > old[3][0] + 15
        and b[4][1] < old[4][1] - 15 for b, old in zip(bounds, initial_fit))),
        "property text reflows both panels and remaining space")
    assert quiet_presentations() == count_before + 2
    save("text-fit-property", A)
    save("text-fit-property", B)
    count_before = quiet_presentations()
    click(B, 564, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=false value=1000" in log("text-fit"), "saturated property")
    assert quiet_presentations() == count_before

    long_title = "wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww"
    fit_actor, fit_actor_id = mapped_actor(long_title, "55bb88")
    call("window", "focus", fit_actor_id)
    wait(lambda: focused() == fit_actor_id, "long title is first native record")
    capped_fit = wait(lambda: text_where(lambda bounds: all(159 <= b[3][1] <= 161 for b in bounds)),
                      "actual capped window text extent")
    save("text-fit-capped", A)
    save("text-fit-capped", B)
    point(A, capped_fit[0][3][0] + 12, 36)
    button("down")
    before_actions = log("text-fit").count("window focus applied")
    send(fit_actor, "meta-title_premap\n")
    wait(lambda: any(w["id"] == fit_actor_id and w["title"] == "Fresh epoch" for w in observed()["windows"]), "rename exact fitted window")
    short_fit = wait(lambda: text_where(lambda bounds: all(
        b[3][1] < old[3][1] - 25 and b[4][1] > old[4][1] + 25
        for b, old in zip(bounds, capped_fit))), "renamed caption shrinks actual geometry")
    save("text-fit-short", A)
    save("text-fit-short", B)
    button("up")
    time.sleep(.25)
    assert log("text-fit").count("window focus applied") == before_actions
    click(A, short_fit[0][3][0] + 12, 36)
    wait(lambda: f"window focus applied id={fit_actor_id}" in log("text-fit") and focused() == fit_actor_id,
         "fresh click uses fitted geometry and verified identity")
    stop(fit_actor)
    wait(lambda: len(observed()["windows"]) == 1 and win_count(1), "fitted mapped record retired")
    click(A, 612, 36)
    wait(lambda: "PROPERTY_UPDATE binding=6 changed=true value=9" in log("text-fit"), "property shrinks")
    wait(lambda: text_where(lambda bounds: bounds == initial_fit), "original native fitted extents restored")

    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1) and win_count(1), "intrinsic output retirement")
    apply(True, True, 1.75)
    wait(lambda: state(0, False, False) and win_count(1) and raw(B)[2:] == (1792,1120), "intrinsic output at new density")
    density_fit = wait(lambda: text_where(shaped_bounds), "actual fitted extents at changed density")
    save("text-fit-density", A)
    save("text-fit-density", B)
    apply(True, True, 1.5)
    wait(lambda: raw(B)[2:] == (1536,960) and text_where(lambda bounds: bounds == initial_fit), "original density fitted geometry restored")
    time.sleep(.25)
    x = measure(resident.pid)
    presentation_before = reactive_count()
    time.sleep(2)
    y = measure(resident.pid)
    assert reactive_count() == presentation_before and timers(resident.pid) == 0 and status()["shell_lua_bytes"] == 0
    assert seqpacket_count(y["fds"]) == 1
    assert not Path(f"/proc/{resident.pid}/task/{resident.pid}/children").read_text().strip()
    facts["text_fit_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                              "fds": len(y["fds"]), "timers": timers(resident.pid), "lua_bytes": status()["shell_lua_bytes"]}
    facts["text_fit_bounds"] = {"initial": initial_fit, "grown": grown_fit, "capped": capped_fit,
                                "short": short_fit, "density": density_fit}
    stop(resident)
    assert resident.returncode == 0
    assert log("text-fit").count("PANEL_CREATE ") == log("text-fit").count("PANEL_RETIRE ") == 3
    facts["text_fit"] = {"shaped_advance": True, "property_growth_shrink": True, "saturation_no_damage": True,
                        "bounded_cap": True, "title_rename_reflow": True, "remaining_space": True,
                        "stale_press_refused": True, "exact_reflow_hit": True, "density_and_hotplug": True,
                        "idle_no_helper": True}
    print("TEXT_INTRINSIC_PASS", flush=True)
    # R15: real SNI registrations and UI pixels on the same private bus.
    tray_lua = root / "tray.lua"
    tray_lua.write_text("""
return Shell{panels={
 Panel{id=1,output="*",width=640,height=80,padding=8,gap=8,color=0x17202a,children={
 Row{id=2,width='fit',height='fill',padding=0,gap=4,color=0x202830,
 children=TrayItems{limit=2,item=function(i)
 return TrayItem{id=10+i,width=44,height='fill',color=0x314151}
 end}},
 Label{id=3,width='fill',height='fill',color=0x405060,text='Remaining'}
 }}}}
""")
    tray_config = root / "tray.json"
    tray_config.write_text(json.dumps({
        "picker": True, "notifications": True, "tray": True, "wallpaper": None,
        "shell": str(tray_lua),
    }))
    resident = start([resident_bin, "resident", tray_config], "tray-panel")
    def tray_state(count, registrations):
        st = status()
        return st and st["shell_tray_count"] == count and st["tray_items"] == registrations and st["shell_tray_state"] == "active"
    wait(lambda: state(0, False, False) and tray_state(0, 0), "empty native tray")
    # Empty fit parent keeps its native minimum; remaining label absorbs item width.
    frame("tray-empty", A, 45, 60, (64, 80, 96))
    svc1, svc2 = "org.kde.StatusNotifierItem-4242-1", "org.kde.StatusNotifierItem-4242-2"
    path1, path2 = root / "tray-action1.txt", root / "tray-action2.txt"
    mock1 = start(["/usr/bin/python3", repo / "tools/mock-sni.py", path1, svc1], "tray-mock1")
    wait(lambda: tray_state(1, 1), "authenticated registration appears")
    # At logical x=25,y=33 the actual SNI pixmap has a green interior.
    green, red = (35, 210, 115), (200, 45, 80)
    frame("tray-green", A, 25, 33, green)
    frame("tray-green", B, 25, 33, green)
    frame("tray-one-reflow", A, 70, 60, (64, 80, 96))
    def act(name, x, y, kind, record, expected):
        record.unlink(missing_ok=True)
        point(name, x, y)
        event("button " + kind + " down", "button_processed")
        event("button " + kind + " up", "button_processed")
        wait(lambda: record.exists() and record.read_text().startswith(expected), expected)
    act(A, 30, 40, "left", path1, "ACTIVATE ")
    act(B, 30, 40, "middle", path1, "SECONDARY ")
    def popup(name, record, x=30):
        record.unlink(missing_ok=True)
        before = log("tray-panel").count("TRAY_POPUP_OPEN ")
        point(name, x, 40)
        event("button right down", "button_processed")
        event("button right up", "button_processed")
        wait(lambda: log("tray-panel").count("TRAY_POPUP_OPEN ") > before, "native popup opened")
        frame("tray-popup", name, 100, 85, (30, 34, 44))
    popup(A, path1)
    click(A, 30, 85)
    wait(lambda: path1.exists() and path1.read_text().startswith("MENU 7 clicked"), "native menu action")
    popup(B, path1)
    click(B, 30, 85)
    wait(lambda: path1.exists() and path1.read_text().startswith("MENU 7 clicked"), "scaled native menu action")
    def menu_mode(mode):
        subprocess.run(["gdbus", "call", "--session", "--dest", svc1, "--object-path", "/TrayMenu",
                        "--method", "org.wayspot.TestFixture.SetMenuMode", mode],
                       env=env, check=True, capture_output=True, timeout=5)
    menu_mode("long")
    popup(A, path1)
    frame("tray-long-menu", A, 100, 380, (30, 34, 44))
    point(A, 30, 85)
    for _ in range(40):
        event("idle-source-axis", "synced")
    click(A, 30, 380)
    wait(lambda: path1.exists() and path1.read_text().startswith("MENU 99 clicked"), "late lazy Quit action")
    popup(B, path1)
    frame("tray-long-scaled", B, 100, 380, (30, 34, 44))
    point(B, 30, 85)
    button("down")
    menu_mode("compact")
    # Wait for the compositor to retire the old bottom viewport pixels.
    wait(lambda: pixel(B, raw(B), 100, 380) != (30, 34, 44), "menu resized on signal")
    button("up")
    time.sleep(.1)
    assert not path1.exists(), "stale menu press authorized replacement row"
    click(B, 30, 85)
    wait(lambda: path1.exists() and path1.read_text().startswith("MENU 99 clicked"), "compact Quit action")
    menu_mode("single")
    popup(A, path1)
    point(A, 30, 85)
    point(A, 500, 200)
    wait(lambda: pixel(A, raw(A), 100, 85) != (30, 34, 44), "pointer exit retires visible popup")
    assert not path1.exists()
    popup(A, path1)
    point(A, 500, 200)
    wait(lambda: pixel(A, raw(A), 100, 85) != (30, 34, 44), "leaving origin before popup entry retires it")
    assert not path1.exists()
    def change(svc, state, color):
        subprocess.run(["gdbus", "call", "--session", "--dest", svc, "--object-path", "/StatusNotifierItem",
                        "--method", "org.wayspot.TestFixture.SetFixtureState", state, color],
                       env=env, check=True, capture_output=True, timeout=5)
    change(svc1, "Active", "red")
    frame("tray-red", A, 25, 33, red)
    frame("tray-red", B, 25, 33, red)
    # Changing only metadata to the same values must not publish extra damage.
    before = status()["shell_presentations"]
    change(svc1, "Active", "red")
    wait(lambda: tray_state(1, 1), "unchanged metadata settled")
    time.sleep(.15)
    assert status()["shell_presentations"] == before
    before_fetch = path1.with_suffix(".fetch-log").read_text()
    subprocess.run(["gdbus", "emit", "--session", "--object-path", "/StatusNotifierItem",
                    "--signal", "org.kde.StatusNotifierItem.NewIcon"],
                   env=env, check=True, capture_output=True, timeout=5)
    time.sleep(.15)
    assert path1.with_suffix(".fetch-log").read_text() == before_fetch
    change(svc1, "Passive", "red")
    wait(lambda: tray_state(0, 1), "passive item removed from projection")
    frame("tray-passive", A, 45, 60, (64, 80, 96))
    change(svc1, "Active", "green")
    wait(lambda: tray_state(1, 1), "active item restored")
    frame("tray-active-again", A, 25, 33, green)
    mock2 = start(["/usr/bin/python3", repo / "tools/mock-sni.py", path2, svc2, "no-menu"], "tray-mock2")
    wait(lambda: tray_state(2, 2), "two admitted tray items")
    frame("tray-two", A, 73, 33, green)
    path2.unlink(missing_ok=True)
    point(A, 30, 40)
    button("down")
    stop(mock1)
    wait(lambda: tray_state(1, 1), "owner loss and compact layout")
    frame("tray-compacted", A, 25, 33, green)
    button("up")
    time.sleep(.25)
    assert not path2.exists(), "stale click reached replacement"
    act(A, 30, 40, "left", path2, "ACTIVATE ")
    act(A, 30, 40, "right", path2, "CONTEXT ")
    # Same service name may be reacquired, but a fresh registration owns it.
    mock1 = start(["/usr/bin/python3", repo / "tools/mock-sni.py", path1, svc1], "tray-mock1-return")
    wait(lambda: tray_state(2, 2), "replacement owner registers")
    frame("tray-owner-return", B, 73, 33, green)
    popup(B, path1, 78)
    run(resident_bin, "picker")
    wait(lambda: state(1, True, False), "picker summons with popup open")
    run(resident_bin, "picker", "dismiss")
    wait(lambda: state(0, False, False), "picker dismiss")
    wait(lambda: pixel(B, raw(B), 100, 85) != (30, 34, 44), "picker retires popup")
    popup(B, path1, 78)
    apply(True, False, 1.5)
    wait(lambda: state(0, False, False, 1), "tray output retired")
    apply(True, True, 1.75)
    wait(lambda: state(0, False, False) and raw(B)[2:] == (1792,1120), "tray output restored at new density")
    frame("tray-density", B, 25, 33, green)
    apply(True, True, 1.5)
    wait(lambda: raw(B)[2:] == (1536,960), "restore density")
    frame("tray-density-restored", B, 73, 33, green)
    # Picker and notification owners remain independent, even with the tray shown.
    run(resident_bin, "picker")
    wait(lambda: state(1, True, False), "picker coexists with tray")
    run(resident_bin, "picker", "dismiss")
    wait(lambda: state(0, False, False), "picker dismiss leaves tray")
    nid = notify("Tray coexists")
    wait(lambda: state(1, False, True), "notification coexists with tray")
    db("CloseNotification", f"uint32 {nid}")
    wait(lambda: state(0, False, False), "notification close leaves tray")
    time.sleep(.25)
    fetches = [p.with_suffix(".fetch-log").read_text() for p in (path1, path2)]
    x = measure(resident.pid)
    present_before = status()["shell_presentations"]
    time.sleep(2)
    y = measure(resident.pid)
    assert status()["shell_presentations"] == present_before and y["cpu_ticks"] == x["cpu_ticks"]
    assert fetches == [p.with_suffix(".fetch-log").read_text() for p in (path1, path2)]
    assert len(list(Path(f"/proc/{resident.pid}/task").iterdir())) == 1 and timers(resident.pid) == 0
    facts["tray_idle"] = {"pss_kib": y["pss_kib"], "idle_ticks": y["cpu_ticks"] - x["cpu_ticks"],
                         "fds": len(y["fds"]), "timers": timers(resident.pid), "fetches": [len(f.splitlines()) for f in fetches],
                         "lua_bytes": status()["shell_lua_bytes"]}
    stop(mock1)
    stop(mock2)
    wait(lambda: tray_state(0, 0), "all tray registrations retired")
    frame("tray-retired", A, 45, 60, (64, 80, 96))
    stop(resident)
    assert resident.returncode == 0
    assert log("tray-panel").count("PANEL_CREATE ") == log("tray-panel").count("PANEL_RETIRE ") == 3
    facts["tray"] = {"native_pixels": True, "all_three_actions": True, "metadata_signal": True,
                     "unchanged_no_damage": True, "forged_signal_ignored": True, "passive_filtered": True, "stale_press_refused": True,
                     "owner_replacement": True, "mixed_density_and_hotplug": True, "picker_notification_coexistence": True,
                     "idle_no_fetch_thread_or_timer": True, "empty_layout": True,
                     "native_popup_two_densities": True, "lazy_late_quit": True, "menu_signal_resize": True,
                     "stale_menu_press_refused": True, "pointer_exit_retirement": True, "origin_exit_retirement": True,
                     "popup_picker_and_output_retirement": True, "context_fallback": True}
    print("NATIVE_TRAY_PASS", flush=True)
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
