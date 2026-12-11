"""Lyrics Helper background worker: readable song files only, one song at a time, at
background priority (run under `taskpolicy -b`). Resumable: progress is kept in status.json.

Stages, in order:
  align      songs with plain lyrics stored in Music and no .lrc: place the known words on the
             recording and write "Song.lrc" beside the song ([re:LyricsHelper align]), only if
             at least 75% of the lines were found; otherwise listed as low-confidence.
  transcribe a trial of 15 songs with no lyrics at all: draft "Song.lrc" marked
             [re:LyricsHelper transcribed]; no more until the user has reviewed the trial.
  check      timing check of existing .lrc files: REPORT ONLY (never changes them).
Never touches an existing .lrc while writing (only creates new ones), never copy-protected
songs (those are learned while the user listens), and pauses on battery, while the Mac is
busy, or while the pause file exists (menu → Pause).

Usage: worker.py [--stage align|transcribe|check] [--limit N]"""
import json, os, random, re, subprocess, sys, tempfile, time, traceback
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import align, anchor

SUPPORT = os.path.expanduser("~/Library/Application Support/LyricsHelper")
STATUS = os.path.join(SUPPORT, "status.json")
PROGRESS = os.path.join(SUPPORT, "worker.json")
PAUSE = os.path.join(SUPPORT, "worker.pause")
LOG = os.path.join(SUPPORT, "worker.log")
LIBRARY = os.path.join(SUPPORT, "library.json")
LYRICS_FOLDER = os.path.join(SUPPORT, "Lyrics")
MIN_PLACED = 0.75
TRIAL = 15
INSTRUMENTAL = 0.05          # Demucs vocal share below this: no singing (cello 0.003, songs 0.4–0.6)


def demucs_ok():
    return os.path.exists(align.DEMUCS_PY)


def log(msg):
    with open(LOG, "a") as f:
        f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")


def save_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=1, ensure_ascii=False)
    os.replace(tmp, path)


def music_running():
    return subprocess.run(["pgrep", "-x", "Music"], capture_output=True).returncode == 0


def refresh_library():
    """Re-export the library when Music is open (never launches Music); else use the last copy."""
    if music_running():
        r = subprocess.run(["osascript", "-l", "JavaScript", os.path.join(HERE, "library.js"), LIBRARY],
                           capture_output=True, text=True)
        log("library: " + (r.stdout.strip() or r.stderr.strip()))
    return json.load(open(LIBRARY))


def remove_from_needs(pids):
    """Take songs that now have lyrics out of the "Needs Lyrics" playlist (only if Music is open)."""
    if not pids or not music_running():
        return False
    r = subprocess.run(["osascript", "-l", "JavaScript", os.path.join(HERE, "needs_remove.js")] + pids,
                       capture_output=True, text=True)
    log("needs-lyrics removal: " + (r.stdout.strip() or r.stderr.strip()))
    return r.returncode == 0


def safe(s):
    return s.replace("/", "_").replace(":", "_").strip()


def existing_lrc(song):
    c = []
    if song["path"]:
        c.append(os.path.splitext(song["path"])[0] + ".lrc")
    c.append(os.path.join(LYRICS_FOLDER, f"{safe(song['artist'])} - {safe(song['name'])}.lrc"))
    return next((p for p in c if os.path.exists(p)), None)


def readable(song):
    p = song["path"]
    return bool(p) and not p.lower().endswith(".m4p") and os.path.exists(p) and "audio" in song["kind"].lower()


def write_new_lrc(song, text):
    """Creates Song.lrc beside the song; never replaces a file that appeared meanwhile."""
    dest = os.path.splitext(song["path"])[0] + ".lrc"
    if os.path.exists(dest):
        return None
    tmp = dest + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.link(tmp, dest)            # fails if dest exists: no overwrite race
    os.remove(tmp)
    return dest


def wait_until_ok(progress):
    """Pauses while on battery, while the Mac is busy, or while paused from the menu."""
    while True:
        reason = None
        if os.path.exists(PAUSE):
            reason = "paused"
        elif "AC Power" not in subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout:
            reason = "on battery"
        elif os.getloadavg()[0] > os.cpu_count() * 0.75:
            reason = "Mac is busy"
        if not reason:
            if progress.get("waiting"):
                progress.pop("waiting"); save_json(PROGRESS, progress)
            return
        if progress.get("waiting") != reason:
            progress["waiting"] = reason; save_json(PROGRESS, progress)
            log("waiting: " + reason)
        time.sleep(30)


def main():
    args = sys.argv[1:]
    only = args[args.index("--stage") + 1] if "--stage" in args else None
    limit = int(args[args.index("--limit") + 1]) if "--limit" in args else None
    os.makedirs(SUPPORT, exist_ok=True)
    status = json.load(open(STATUS)) if os.path.exists(STATUS) else {}
    lib = refresh_library()
    songs = lib["songs"]
    needs = set(lib["needsLyrics"])
    originals = json.load(open(os.path.join(SUPPORT, "Originals", "index.json"))) \
        if os.path.exists(os.path.join(SUPPORT, "Originals", "index.json")) else {}
    adjusted = {os.path.realpath(p) for p in originals}

    plan = []
    if only in (None, "align"):
        plan += [("align", s) for s in songs if readable(s) and s["pid"] in needs and s["lyrics"].strip()
                 and not existing_lrc(s) and (s["pid"] not in status or (
                     demucs_ok() and status[s["pid"]].get("state") == "low-confidence"
                     and not status[s["pid"]].get("vocals_tried")))]
    if only in (None, "transcribe"):
        pool = [s for s in songs if readable(s) and s["pid"] in needs and not s["lyrics"].strip()
                and s["genre"] != "Classical" and not existing_lrc(s) and s["pid"] not in status]
        done_trial = sum(1 for v in status.values() if v.get("method") == "transcribe")
        random.seed(1)
        by_artist = {}
        for s in random.sample(pool, len(pool)):
            by_artist.setdefault(s["artist"], s)          # one song per artist for variety
        plan += [("transcribe", s) for s in list(by_artist.values())[:max(0, TRIAL - done_trial)]]
    if only in (None, "check"):
        plan += [("check", s) for s in songs if readable(s) and existing_lrc(s)
                 and os.path.realpath(existing_lrc(s)) not in adjusted
                 and s["pid"] not in status and "LyricsHelper" not in open(existing_lrc(s), errors="ignore").read(4000)]
    if limit:
        plan = plan[:limit]

    totals = {}
    for stage, _ in plan:
        totals[stage] = totals.get(stage, 0) + 1
    progress = dict(pid=os.getpid(), started=time.strftime("%Y-%m-%d %H:%M"), totals=totals,
                    done={k: 0 for k in totals}, stage=None, current=None)
    save_json(PROGRESS, progress)
    log(f"start: {totals}")
    pending_removal = [pid for pid, v in status.items() if v.get("remove_pending")]

    for stage, s in plan:
        wait_until_ok(progress)
        progress.update(stage=stage, current=f"{s['artist']} — {s['name']}")
        save_json(PROGRESS, progress)
        t0 = time.time()
        entry = dict(date=time.strftime("%Y-%m-%d %H:%M"), method=stage, artist=s["artist"], name=s["name"],
                     path=s["path"])
        try:
            if stage == "align":
                lines = align.plain_lines(s["lyrics"])
                texts, verses = [t for t, _ in lines], [v for _, v in lines]
                before = status.get(s["pid"], {})
                if before.get("state") == "low-confidence":       # mix already tried: vocals only
                    timed, placed, tag = [], before.get("confidence", 0), ""
                else:
                    words, dur = align.heard(s["path"])
                    timed, placed = align.align(texts, words, verses)
                    tag = ""
                if placed < MIN_PLACED and demucs_ok():
                    # Second try on the isolated vocals (Demucs): slower, better on busy mixes.
                    words, dur = align.heard(s["path"], vocals=True)
                    t2, p2 = align.align(texts, words, verses)
                    entry.update(vocals_tried=True, vocal_share=align.last_vocals.get("vocal_share"),
                                 confidence_mix=round(placed, 2))
                    if p2 > placed:
                        timed, placed, tag = t2, p2, " vocals"
                entry["confidence"] = round(placed, 2)
                if timed and placed >= MIN_PLACED:
                    dest = write_new_lrc(s, align.lrc_text(s, timed, f"align {placed:.0%}{tag}", dur))
                    entry.update(state="done" if dest else "skipped", lrc=dest,
                                 note=None if dest else "an .lrc appeared meanwhile")
                    if dest:
                        entry["remove_pending"] = True
                else:
                    entry.update(state="low-confidence",
                                 note=f"only {placed:.0%} of lines found in the recording; not written")
            elif stage == "transcribe":
                words, dur = align.heard(s["path"], vocals=demucs_ok())
                share = align.last_vocals.get("vocal_share") if demucs_ok() else None
                entry["vocal_share"] = share
                lines = [] if share is not None and share < INSTRUMENTAL else align.transcribe(words)
                if not lines:
                    entry.update(state="instrumental",
                                 note=f"vocal share {share}" if share is not None else f"{len(words)} words heard")
                else:
                    dest = write_new_lrc(s, align.lrc_text(s, lines, "transcribed", dur))
                    entry.update(state="done" if dest else "skipped", lrc=dest, lines=len(lines),
                                 note="draft transcription: may contain errors (trial, awaiting review)")
            else:
                lrc = existing_lrc(s)
                r = anchor.check(s["path"], lrc)
                st, en = r.get("start", {}), r.get("end", {})
                entry.update(state="checked", lrc=lrc, start=st.get("offset"), end=en.get("offset"),
                             start_lrc=st.get("lrc_time"), end_lrc=en.get("lrc_time"))
                offs = [o for o in (st.get("offset"), en.get("offset")) if o is not None]
                entry["verdict"] = ("unclear" if not offs else
                                    "off" if max(abs(o) for o in offs) >= 0.4 else "ok")
        except Exception as e:
            entry.update(state="failed", note=str(e)[:200])
            log("FAILED " + s["name"] + ": " + traceback.format_exc()[-400:])
        entry["seconds"] = round(time.time() - t0)
        status[s["pid"]] = entry
        save_json(STATUS, status)
        progress["done"][stage] += 1
        save_json(PROGRESS, progress)
        log(f"{stage} {entry['state']} {entry.get('confidence', '')} {s['artist']} — {s['name']} ({entry['seconds']} s)")
        if entry.get("remove_pending"):
            pending_removal.append(s["pid"])
        if pending_removal and remove_from_needs(pending_removal):
            for pid in pending_removal:
                status[pid].pop("remove_pending", None)
            pending_removal = []
            save_json(STATUS, status)
        if stage == "transcribe" and progress["done"]["transcribe"] == totals["transcribe"]:
            log("transcription trial finished: more transcription waits for the user's review")

    progress.update(stage=None, current=None, finished=time.strftime("%Y-%m-%d %H:%M"))
    save_json(PROGRESS, progress)
    log("finished")


if __name__ == "__main__":
    main()
