"""Re-check of songs the timing check found far off (REPORT ONLY: never changes an .lrc).

The first check listened to ~45 s near each end and could match a repeated chorus to the
wrong repeat. This places every lyric line of the .lrc on the whole recording in order
(align.py: whisper.cpp in 45 s windows, then dynamic programming, so a repeat can't jump to
another repeat), then compares where each line was heard with the .lrc's time for it:
offset = heard − .lrc, median per third (start, middle, end) of the sung part.

As a by-product it writes the re-timed lyrics (the .lrc's own words at the heard times) to
Application Support/LyricsHelper/Retime/<pid>.lrc, which the helper's "Re-time to This
Recording" applies (with Undo) if the .lrc hasn't changed since (sha256 in recheck.json).

Usage: recheck.py --pids PID ...   |   recheck.py --far SECONDS   (all "off" songs at least that far)
Results: Application Support/LyricsHelper/recheck.json (pid → result); log: recheck.log.
"""
import hashlib, json, os, re, statistics, sys, time, traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import align, anchor

SUPPORT = os.path.expanduser("~/Library/Application Support/LyricsHelper")
STATUS = os.path.join(SUPPORT, "status.json")
OUT = os.path.join(SUPPORT, "recheck.json")
LOG = os.path.join(SUPPORT, "recheck.log")
RETIME = os.path.join(SUPPORT, "Retime")
MIN_PLACED = 0.75           # same bar as the worker's align step
VERSE_GAP = 8.0             # a pause this long in the .lrc starts a new verse (for unplaced lines)


def log(msg):
    with open(LOG, "a") as f:
        f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")


def retimed_lrc(raw, timed, placed, tag):
    """The .lrc's own tags (minus offset/re) and words, at the heard times."""
    head = [l.rstrip("\r") for l in raw.splitlines()
            if re.match(r"^\s*\[[a-z]+:", l, re.I) and not re.match(r"^\s*\[(offset|re):", l, re.I)]
    head.append(f"[re:LyricsHelper retimed {placed:.0%}{tag}]")
    return "\n".join(head + [align.stamp(t) + text for t, text in timed]) + "\n"


def recheck(pid, audio, lrc):
    raw = open(lrc, encoding="utf-8-sig", errors="replace").read()
    lines = anchor.parse_lrc(lrc)                       # [(time, text)] sorted, offset applied
    texts = [t for _, t in lines]
    verses, v = [], 0
    for k, (t, _) in enumerate(lines):
        if k and t - lines[k - 1][0] > VERSE_GAP:
            v += 1
        verses.append(v)
    found = {}
    words, dur = align.heard(audio)
    timed, placed = align.align(texts, words, verses, found_out=found)
    tag = ""
    if placed < MIN_PLACED and os.path.exists(align.DEMUCS_PY):
        f2 = {}
        w2, dur = align.heard(audio, vocals=True)
        t2, p2 = align.align(texts, w2, verses, found_out=f2)
        if p2 > placed:
            timed, placed, found, tag = t2, p2, f2, " vocals"
    parts, verdict, lrc_last = judge(lines, found, placed, dur)
    r = dict(parts=parts, verdict=verdict, placed=round(placed, 2), duration=round(dur, 1), lrc_last=round(lrc_last, 1),
             lrc=lrc, lrc_sha256=hashlib.sha256(open(lrc, "rb").read()).hexdigest())
    if verdict == "other version" and found:
        timed = timed[:max(found) + 1]                # lyrics after the last line heard: cut from this version
    if timed and placed >= MIN_PLACED and verdict != "ok":
        os.makedirs(RETIME, exist_ok=True)
        dest = os.path.join(RETIME, pid + ".lrc")
        with open(dest + ".tmp", "w", encoding="utf-8") as f:
            f.write(retimed_lrc(raw, timed, placed, tag))
        os.replace(dest + ".tmp", dest)
        r["retime"] = dest
    return r


def judge(lines, found, placed, dur):
    """Offsets (heard − .lrc) per third of the sung part, and a verdict."""
    sung = [t for t, text in lines if anchor.matchable(text)] or [t for t, _ in lines]
    a, b = sung[0], sung[-1]
    edges = [a + (b - a) * k / 3 for k in range(4)]
    parts = {}
    for name, lo, hi in zip(("start", "middle", "end"), edges, edges[1:]):
        hits = [(lines[i][0], h - lines[i][0]) for i, h in found.items() if lo - 1 <= lines[i][0] <= hi + 1]
        if len(hits) >= 2:
            off = statistics.median(d for _, d in hits)
            at = min(hits, key=lambda x: abs(x[1] - off))[0]      # a line showing the typical offset
            parts[name] = dict(offset=round(off, 2), lines=len(hits), lrc=round(at, 2))
        else:
            parts[name] = None
    found_offs = [p["offset"] for p in parts.values() if p]
    lrc_last = max(t for t, _ in lines)
    spread = max(found_offs) - min(found_offs) if found_offs else 0
    if lrc_last > dur + 3:
        verdict = "other version"                     # lyrics run past the end of this recording
    elif placed < 0.5 or len(found_offs) < 2:
        verdict = "unclear"
    elif statistics.median(abs(o) for o in found_offs) < 0.4:     # typical reading on time (one noisy third doesn't count)
        verdict = "ok"
    elif spread <= 0.5:
        verdict = "off (constant)"
    else:
        verdict = "off (drifts)"
    return parts, verdict, lrc_last


def main():
    status = json.load(open(STATUS))
    if sys.argv[1] == "--pids":
        pids = sys.argv[2:]
    else:
        far = float(sys.argv[2])
        pids = [p for p, v in status.items() if v.get("method") == "check" and v.get("verdict") == "off"
                and max(abs(x) for x in (v.get("start"), v.get("end")) if x is not None) >= far]
    results = json.load(open(OUT)) if os.path.exists(OUT) else {}
    log(f"start: {len(pids)} songs")
    for n, pid in enumerate(pids, 1):
        v = status[pid]
        t0 = time.time()
        try:
            r = recheck(pid, v["path"], v["lrc"])
        except Exception:
            r = dict(verdict="failed", note=traceback.format_exc()[-300:])
        r.update(artist=v["artist"], name=v["name"], first_check=dict(start=v.get("start"), end=v.get("end")),
                 date=time.strftime("%Y-%m-%d %H:%M"), seconds=round(time.time() - t0))
        results[pid] = r
        tmp = OUT + ".tmp"
        json.dump(results, open(tmp, "w"), indent=1, ensure_ascii=False)
        os.replace(tmp, OUT)
        offs = {k: (p["offset"] if p else None) for k, p in r.get("parts", {}).items()}
        log(f"{n}/{len(pids)} {r['verdict']} placed {r.get('placed')} {offs} {v['artist']} — {v['name']} ({r['seconds']} s)")
    log("finished")


if __name__ == "__main__":
    main()
