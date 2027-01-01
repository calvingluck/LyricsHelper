"""Analyses the whole library for the Mashup Finder: one recipe per song (songmap.py), several
songs at once. Resumable: songs whose recipe is up to date are skipped, and songs that failed
are not retried until their file or the analysis version changes. Reads the song files only; never changes them.
Usage: <demucs-venv>/bin/python -I mashup_scan.py [--workers N] [--limit N]
Progress: Mashup/scan.json. Stops cleanly when Mashup/scan.stop appears or on SIGTERM; waits on
battery power.

Left out: copy-protected files, video, spoken word, and anything over 15 minutes (sets, whole
albums in one file): none of them are mashup material."""
import contextlib, io, json, multiprocessing as mp, os, signal, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
APP = os.path.expanduser("~/Library/Application Support/LyricsHelper")
MASHUP = os.path.join(APP, "Mashup")
PROGRESS = os.path.join(MASHUP, "scan.json")
FAILED = os.path.join(MASHUP, "scan-failed.json")
STOP = os.path.join(MASHUP, "scan.stop")
MAX_SECONDS = 15 * 60


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save(path, data):
    with open(path + ".tmp", "w") as f:
        json.dump(data, f)
    os.replace(path + ".tmp", path)


def wanted(s):
    p = s["path"]
    return (bool(p) and not p.lower().endswith(".m4p") and "audio" in s["kind"].lower()
            and "protected" not in s["kind"].lower() and "spoken" not in s["genre"].lower()
            and 30 <= (s["duration"] or 0) <= MAX_SECONDS and os.path.exists(p))


def analyse(song):
    """In a worker process. Returns (pid, file's mtime, error or None, seconds)."""
    import songmap
    t0 = time.time()
    try:
        mtime = int(os.stat(song["path"]).st_mtime)
        with contextlib.redirect_stdout(io.StringIO()):
            songmap.build(song["pid"], song=song)
        return song["pid"], mtime, None, time.time() - t0
    except (Exception, SystemExit) as e:
        return song["pid"], 0, f"{type(e).__name__}: {e}"[:300], time.time() - t0


def init_worker():
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    os.nice(10)


def on_ac():
    return "AC Power" in subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout


def up_to_date(song, version):
    """A cheap check, without hashing: version, size, mtime, and the .lrc not newer."""
    import songmap
    path = os.path.join(songmap.RECIPES, song["pid"] + ".json")
    try:
        with open(path) as f:
            head = f.read(4000)
        st, src = os.stat(song["path"]), head.split('"analysis"')[0]
        if f'"recipe_version": {version},' not in src or f'"size": {st.st_size},' not in src \
                or f'"mtime": {int(st.st_mtime)},' not in src:
            return False
        lrc = songmap.find_lrc(song)
        return not lrc or os.path.getmtime(lrc) < os.path.getmtime(path)
    except OSError:
        return False


def main():
    import songmap
    args = sys.argv[1:]
    workers = int(args[args.index("--workers") + 1]) if "--workers" in args else 3
    limit = int(args[args.index("--limit") + 1]) if "--limit" in args else None
    os.makedirs(songmap.RECIPES, exist_ok=True)
    prev = load(PROGRESS, {})
    if prev.get("pid") and not prev.get("finished"):
        ps = subprocess.run(["ps", "-o", "command=", "-p", str(prev["pid"])], capture_output=True, text=True).stdout
        if "mashup_scan" in ps:
            raise SystemExit("A scan is already running.")
    if os.path.exists(STOP):
        os.remove(STOP)
    songs = [s for s in load(os.path.join(APP, "library.json"), {"songs": []})["songs"] if wanted(s)]
    failed = load(FAILED, {})
    todo = []
    for s in songs:
        f = failed.get(s["pid"])
        if f and f.get("version") == songmap.RECIPE_VERSION and f["mtime"] == int(os.stat(s["path"]).st_mtime):
            continue
        if not up_to_date(s, songmap.RECIPE_VERSION):
            todo.append(s)
    todo.sort(key=lambda s: songmap.find_lrc(s) is None)   # songs with synced lyrics first
    todo = todo[:limit]
    by_pid = {s["pid"]: s for s in todo}
    state = dict(pid=os.getpid(), started=time.strftime("%Y-%m-%d %H:%M:%S"), songs=len(songs),
                 total=len(todo), done=0, failed=0, waiting=None)
    save(PROGRESS, state)
    stopping = []
    signal.signal(signal.SIGTERM, lambda *_: stopping.append(1))

    def feed():
        for s in todo:
            yield s

    t0, it, running = time.time(), feed(), []
    with mp.get_context("spawn").Pool(workers, init_worker, maxtasksperchild=200) as pool:
        more = True
        while more or running:
            if os.path.exists(STOP):
                stopping.append(1)
            if stopping:
                more = False
            wait = None if on_ac() else "on battery"
            while more and not wait and len(running) < workers * 2:
                s = next(it, None)
                if s is None:
                    more = False
                    break
                running.append(pool.apply_async(analyse, (s,)))
            for r in [r for r in running if r.ready()]:
                running.remove(r)
                pid, _, err, _ = r.get()
                state["done"] += 1
                if err:
                    state["failed"] += 1
                    s = by_pid[pid]
                    failed[pid] = dict(mtime=int(os.stat(s["path"]).st_mtime) if os.path.exists(s["path"]) else 0,
                                       path=s["path"], error=err, version=songmap.RECIPE_VERSION)
                    save(FAILED, failed)
                else:
                    failed.pop(pid, None)
            state.update(waiting=wait, seconds=round(time.time() - t0))
            save(PROGRESS, state)
            time.sleep(1)
    state["finished"] = time.strftime("%Y-%m-%d %H:%M:%S")
    state["stopped"] = bool(stopping)
    save(PROGRESS, state)
    if os.path.exists(STOP):
        os.remove(STOP)


if __name__ == "__main__":
    main()
