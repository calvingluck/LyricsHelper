"""Look for better lyrics for one song (REPORT ONLY: never changes an .lrc).

  better.py PID AUDIO LRC ARTIST TITLE FROM_SECONDS

Writes Application Support/LyricsHelper/Better/<pid>.json, updated as it goes:
  state: working / done / failed, step: what it is doing
  current: how well the song's own lyrics fit the recording
  candidates: LRCLIB's timed lyrics for the song, each scored on the recording (share of lines
    heard) with the text the helper would write: as is when on time, shifted when off by a
    constant amount, re-timed (its words at the heard times) when the timing varies
  draft: the song's own lines before FROM_SECONDS, then whisper's draft of what is sung after
  lrc_sha256: the .lrc these were made from (the helper applies nothing if it has changed)
The heard words are cached in Better/<pid>.words.json so a second run is quick.
"""
import difflib, hashlib, json, os, re, sys, tempfile, time, traceback, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import align, anchor, recheck

SUPPORT = os.path.expanduser("~/Library/Application Support/LyricsHelper")
BETTER = os.path.join(SUPPORT, "Better")
MAX_CANDIDATES = 8


def save(path, obj):
    with open(path + ".tmp", "w") as f:
        json.dump(obj, f, indent=1, ensure_ascii=False)
    os.replace(path + ".tmp", path)


def clean_title(t):
    """Search with the plain song name: no (Live), [Remastered 2011], - Single Version …"""
    t = re.sub(r"\s*[\(\[][^\)\]]*[\)\]]", "", t)
    t = re.sub(r"\s+-\s+.*$", "", t)
    return t.strip() or t


def lrclib(artist, title):
    out = []
    for q in ({"artist_name": artist, "track_name": title}, {"q": f"{artist} {title}"}):
        req = urllib.request.Request("https://lrclib.net/api/search?" + urllib.parse.urlencode(q),
                                     headers={"User-Agent": "LyricsHelper (personal lyrics tool)"})
        try:
            out += json.load(urllib.request.urlopen(req, timeout=30))
        except Exception:
            pass
    return out


def lines_of(text):
    with tempfile.NamedTemporaryFile("w", suffix=".lrc", delete=False, encoding="utf-8") as f:
        f.write(text)
    try:
        return anchor.parse_lrc(f.name)
    finally:
        os.unlink(f.name)


def score(lines, words, dur):
    """How the lines fit the recording, and the text to use for them."""
    if not lines:
        return None
    texts = [t for _, t in lines]
    found = {}
    timed, placed = align.align(texts, words, None, found_out=found)
    parts, verdict, lrc_last = recheck.judge(lines, found, placed, dur)
    offs = [p["offset"] for p in parts.values() if p]
    if verdict == "ok":
        use, how = lines, "on time as it is"
    elif verdict == "off (constant)":
        d = sorted(offs)[len(offs) // 2]
        use, how = [(max(0, t + d), x) for t, x in lines], f"moved {d:+.1f} s to fit"
    elif placed >= recheck.MIN_PLACED:
        if verdict == "other version" and found:
            timed = timed[:max(found) + 1]
        use, how = timed, "re-timed to your recording"
    else:
        use, how = lines, "timing doesn't fit your recording: needs syncing by hand"
    return dict(placed=round(placed, 2), verdict=verdict, lrc_last=round(lrc_last, 1),
                parts={k: (p["offset"] if p else None) for k, p in parts.items()}, how=how, lines=use)


def merge_short(draft):
    """Join a one-word scrap ("Me") to the line before it when it follows closely."""
    out = []
    for t, x in draft:
        if out and len(x.split()) < 2 and t - out[-1][0] < 8:
            out[-1] = (out[-1][0], out[-1][1] + " " + x[:1].lower() + x[1:])
        else:
            out.append((t, x))
    return out


SNAP = 0.55


def snap(heard, own):
    """The song's own line closest to what whisper heard, when close enough (whisper mishears
    words, the lyrics usually have the right ones). Returns (text, what was heard or "", similarity)."""
    norm = lambda s: " ".join(anchor.words(s))
    h = norm(heard)
    best, sim = None, 0.0
    for _, x in own:
        r = difflib.SequenceMatcher(None, h, norm(x)).ratio()
        if r > sim:
            best, sim = x, r
    return (best, heard, round(sim, 2)) if best and sim >= SNAP else (heard, "", round(sim, 2))


def text_of(head, lines, note):
    return "\n".join(head + [f"[re:LyricsHelper {note}]"] + [align.stamp(t) + x for t, x in lines]) + "\n"


def main():
    pid, audio, lrc, artist, title, frm = sys.argv[1:7]
    frm = float(frm)
    os.makedirs(BETTER, exist_ok=True)
    out_path = os.path.join(BETTER, pid + ".json")
    out = dict(state="working", step="Starting…", started=time.strftime("%Y-%m-%d %H:%M"), from_seconds=frm,
               lrc=lrc, lrc_sha256=hashlib.sha256(open(lrc, "rb").read()).hexdigest())

    def step(s):
        out["step"] = s
        save(out_path, out)

    try:
        raw = open(lrc, encoding="utf-8-sig", errors="replace").read()
        head = [l.rstrip("\r") for l in raw.splitlines()
                if re.match(r"^\s*\[[a-z]+:", l, re.I) and not re.match(r"^\s*\[(offset|re|length):", l, re.I)]
        own = anchor.parse_lrc(lrc)

        step("Searching LRCLIB…")
        seen, cands = set(), []
        for r in lrclib(artist, clean_title(title)):
            s = (r.get("syncedLyrics") or "").strip()
            if not s or s in seen:
                continue
            seen.add(s)
            cands.append(r)

        cache = os.path.join(BETTER, pid + ".words.json")
        if os.path.exists(cache):
            c = json.load(open(cache))
            words, dur = [tuple(w) for w in c["words"]], c["duration"]
        else:
            vocals = os.path.exists(align.DEMUCS_PY)
            step("Listening to the song" + (" (singing separated from the music; a few minutes)…" if vocals else "…"))
            words, dur = align.heard(audio, vocals=vocals)
            save(cache, dict(words=words, duration=dur, vocals=vocals))
        out["duration"] = round(dur, 1)

        step("Scoring your current lyrics…")
        mine = score(own, words, dur)
        out["current"] = {k: v for k, v in (mine or {}).items() if k != "lines"}

        # Closest in length first; score the best few (each takes a second or two).
        cands.sort(key=lambda r: abs((r.get("duration") or 0) - dur))
        scored = []
        for n, r in enumerate(cands[:MAX_CANDIDATES], 1):
            step(f"Checking LRCLIB result {n} of {min(len(cands), MAX_CANDIDATES)}…")
            lines = lines_of(r["syncedLyrics"])
            sc = score(lines, words, dur)
            if not sc:
                continue
            note = f"from LRCLIB {r['id']}, {sc['how']}"
            scored.append(dict(id=r["id"], artist=r.get("artistName", ""), title=r.get("trackName", ""),
                               album=r.get("albumName", ""), length=r.get("duration"), lines=len(lines),
                               placed=sc["placed"], verdict=sc["verdict"], lrc_last=sc["lrc_last"],
                               how=sc["how"], parts=sc["parts"],
                               text=text_of(head, sc["lines"], note)))
        scored.sort(key=lambda c: -c["placed"])
        out["candidates"] = scored
        out["lrclib_found"] = len(cands)

        step("Writing a draft of what is sung…")
        kept = [(t, x) for t, x in own if t < frm - 0.05]
        heard_after = [w for w in words if w[2] >= frm - 0.3]
        draft = merge_short(align.transcribe(heard_after, min_words=3))
        draft = [(t, *snap(x, own)) for t, x in draft]
        new = [(t, x) for t, x, _, _ in draft]
        note = f"own lines to {align.stamp(frm)[1:-1]}, whisper draft after"
        out["draft"] = dict(kept=len(kept), kept_last=kept[-1][1] if kept else "", from_seconds=frm,
                            lines=[[round(t, 2), x, heard, sim] for t, x, heard, sim in draft],
                            text=text_of(head, kept + new, note))
        if kept:
            # Also offered: the kept lines at the times they were heard (when most of them were).
            # Not the default, since they may be synced by hand already.
            before = [w for w in words if w[2] < frm + 1]
            timed, placed = align.align([x for _, x in kept], before, None)
            if placed >= 0.6:
                out["draft"]["kept_placed"] = round(placed, 2)
                out["draft"]["text_retimed"] = text_of(head, [(min(t, frm - 0.1), x) for t, x in timed] + new,
                                                       note + ", own lines re-timed")
        out["state"] = "done"
        out["step"] = ""
        save(out_path, out)
    except Exception:
        out["state"] = "failed"
        out["step"] = traceback.format_exc()[-400:]
        save(out_path, out)
        sys.exit(1)


if __name__ == "__main__":
    main()
