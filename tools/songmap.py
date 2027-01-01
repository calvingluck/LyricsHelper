"""Song Map analysis: beats (beats.py), key and cross-checks (music.py), sections from the
synced lyrics, scored loops and a loudness curve, written as the song's rebuild file
("recipe", DESIGN-mashup.md) at Mashup/recipes/<pid>.json.
Usage: <demucs-venv>/bin/python songmap.py PID [PATH ARTIST TITLE] [--force]
stdout: progress lines; the last line is the recipe's path.

Lyric text is never stored in the recipe: only line times and which lines repeat. The Song Map
reads the text from the song's own .lrc when it shows it."""
import difflib, hashlib, json, os, re, sys, time
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import beats as beats_mod
import music

APP = os.path.expanduser("~/Library/Application Support/LyricsHelper")
RECIPES = os.path.join(APP, "Mashup", "recipes")
RECIPE_VERSION = 3   # 2: + bar_chroma, beat_low (for tools/pairs.py); 3: regular_bars


# ---------- the song and its lyrics ----------
def find_song(arg, path=None, artist="", name=""):
    """The song by persistent ID (from library.json), or by ID plus file path when the song is
    newer than library.json."""
    lib = json.load(open(os.path.join(APP, "library.json")))["songs"]
    for s in lib:
        if s["pid"] == arg or s["path"] == arg:
            return s
    if path and os.path.exists(path):
        return dict(pid=arg, path=path, artist=artist, name=name, duration=None)
    if os.path.exists(arg):
        return dict(pid=hashlib.sha1(arg.encode()).hexdigest()[:16].upper(), path=arg,
                    artist="", name=os.path.basename(arg), duration=None)
    raise SystemExit(f"Song not found: {arg}")


def safe(s):
    return s.replace("/", "_").replace(":", "_").strip()


def find_lrc(song):
    cands = [os.path.splitext(song["path"])[0] + ".lrc",
             os.path.join(APP, "Lyrics", f"{safe(song['artist'])} - {safe(song['name'])}.lrc")]
    for c in cands:
        if os.path.exists(c):
            return c
    return None


STAMP = re.compile(r"\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]")


def parse_lrc(path):
    """[(time, text)] sorted; applies [offset:] like the app (positive = lyrics earlier)."""
    lines, offset = [], 0.0
    for raw in open(path, encoding="utf-8", errors="replace").read().splitlines():
        ln = raw.strip()
        if ln.lower().startswith("[offset:") and ln.endswith("]"):
            try:
                offset = float(ln[8:-1].strip()) / 1000
            except ValueError:
                pass
            continue
        stamps = list(STAMP.finditer(ln))
        if not stamps or stamps[0].start() != 0:
            continue
        text = ln[stamps[-1].end():].strip()
        for m in stamps:
            lines.append((int(m.group(1)) * 60 + float(m.group(2).replace(":", ".")), text))
    lines.sort()
    return [(t - offset, x) for t, x in lines]


def lyric_timing(pid):
    """How trustworthy the .lrc timing is, from the worker's timing check and the user's own
    fixes in Timing Check Results: "fixed" (shift/re-time applied), "ok", "off", "unclear",
    or "not checked"."""
    def load(name):
        try:
            return json.load(open(os.path.join(APP, name)))
        except (OSError, ValueError):
            return {}
    choice = load("timing-review.json").get(pid)
    if choice in ("accepted", "retimed", "shifted"):
        return "fixed"
    st = load("status.json").get(pid) or {}
    v = st.get("verdict")
    if v in ("ok", "off", "unclear"):
        return v
    return "not checked"


def norm(text):
    return " ".join(re.sub(r"[^\w\s']", " ", text.lower()).split())


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---------- bars ----------
def bar_grid(beats, downbeats, duration):
    """Bar start times. Before the first downbeat and after the last, bars are extended with the
    typical bar length so the whole song is covered."""
    db = list(downbeats)
    if len(db) < 2:
        return np.array(db)
    bar = float(np.median(np.diff(db)))
    while db[0] - bar > -0.5 * bar and db[0] - bar >= 0:
        db.insert(0, db[0] - bar)
    while db[-1] + bar < duration:
        db.append(db[-1] + bar)
    return np.array(db)


def regular_bars(beats, downbeats, meter, line_times):
    """Bar starts as a steady count over the beats. Beat This! finds the beats reliably but may
    mark 2-beat bars in one part of a song and 4-beat bars in another, which would make "4 bars"
    mean different lengths. So each beat gets a place in the bar (1 2 3 4 1 2 ...) that agrees
    best with its downbeats; the count may restart early (a real short bar) only when several
    bars of downbeats ask for it, or where beats are missing. Phrases are counted in 4-beat bars:
    2-beat bars are paired so that most sung lines start near a bar line."""
    beats, downbeats = np.asarray(beats, float), np.asarray(downbeats, float)
    if not meter or len(beats) < 8 or len(downbeats) < 2:
        return downbeats
    size = 4 if meter in (1, 2) else meter
    n, gap = len(beats), float(np.median(np.diff(beats)))
    down = np.min(np.abs(beats[:, None] - downbeats[None, :]), axis=1) < 0.25 * gap
    gain = np.zeros((n, size))
    gain[down] = -1.0
    gain[down, 0] = 1.0
    gain[~down, 0] = -0.5
    if size == 4:                   # a mark on the 3 is only the 2-beat reading of the same bar
        gain[down, 2] = 0.9 if meter == 2 else 0.5
    if meter == 1:                  # every beat marked: the marks say nothing
        gain[:] = 0.0
    for t in line_times:
        i = int(np.abs(beats - t).argmin())
        if abs(beats[i] - t) < 0.35:
            gain[i, 0] += 0.3
    score, back = gain[0].copy(), np.zeros((n, size), int)
    for i in range(1, n):
        steady = abs((beats[i] - beats[i - 1]) / gap - 1) < 0.4
        prev = np.roll(score, 1)                    # the next place in the bar
        src = np.roll(np.arange(size), 1)
        k = int(np.argmax(score))
        restart = score[k] - (4.0 if steady else 0.5)
        if steady:
            if restart > prev[0]:
                prev[0], src[0] = restart, k
        else:                                       # beats missing: the count may resume anywhere
            better = restart > prev
            prev[better], src[better] = restart, k
        back[i] = src
        score = prev + gain[i]
    place = np.zeros(n, int)
    place[-1] = int(np.argmax(score))
    for i in range(n - 1, 0, -1):
        place[i - 1] = back[i][place[i]]
    return beats[place == 0]


def bar_of(t, bars):
    """Index of the bar containing time t."""
    return int(np.clip(np.searchsorted(bars, t, side="right") - 1, 0, len(bars) - 1))


def nearest_bar(t, bars):
    return int(np.abs(bars - t).argmin())


# ---------- sections from lyrics ----------
def lyric_lines(lrc, bars, duration):
    """Sung lines with an estimated end (next line's start, at most 2 bars on), a repeat flag
    and a repeat group id (lines with the same words share one)."""
    raw = [(t, x) for t, x in lrc if norm(x)]
    blank_after = {}
    for i, (t, x) in enumerate(lrc):  # blank stamped lines mark where singing stops
        if not norm(x) and i > 0:
            blank_after[lrc[i - 1][0]] = t
    bar_len = float(np.median(np.diff(bars))) if len(bars) > 1 else 2.0
    # repeat groups: lines whose words are nearly the same (ratio >= 0.75) share a group
    texts = [norm(x) for _, x in raw]
    gid_of, reps = [None] * len(texts), []
    for i, n in enumerate(texts):
        if len(n.split()) < 2:
            continue
        for g, rep in enumerate(reps):
            if difflib.SequenceMatcher(None, n, rep).ratio() >= 0.75:
                gid_of[i] = g
                break
        else:
            reps.append(n)
            gid_of[i] = len(reps) - 1
    sizes = {}
    for g in gid_of:
        if g is not None:
            sizes[g] = sizes.get(g, 0) + 1
    renum, out = {}, []
    for i, (t, x) in enumerate(raw):
        nxt = raw[i + 1][0] if i + 1 < len(raw) else duration
        end = min(nxt, t + 2 * bar_len, blank_after.get(t, nxt), duration)
        g = gid_of[i]
        rep = g is not None and sizes[g] >= 2
        gid = renum.setdefault(g, len(renum)) if rep else None
        out.append(dict(t=round(t, 3), end=round(end, 3), repeat=rep, group=gid))
    return out


def sections(lines, bars, duration):
    """Intro / Verse / Chorus / Break / Outro from the lyrics, on bar boundaries.
    Chorus = a run of lines whose words repeat elsewhere in the song; neighbouring runs of the
    same kind merge unless 4+ bars without singing (a break) separate them."""
    nb = len(bars)
    if not lines:
        return [dict(name="Instrumental", start_bar=0, end_bar=nb)]
    labels = ["C" if ln["repeat"] else "V" for ln in lines]
    for i in range(1, len(labels) - 1):  # a single odd line joins its neighbours
        if labels[i - 1] == labels[i + 1] != labels[i]:
            labels[i] = labels[i - 1]
    start_bar = [nearest_bar(ln["t"], bars) for ln in lines]
    end_bar = [bar_of(ln["end"] - 0.01, bars) + 1 for ln in lines]
    runs = []  # [kind, first line, last line]
    for i, k in enumerate(labels):
        gap = i > 0 and start_bar[i] - end_bar[i - 1] >= 4
        if runs and runs[-1][0] == k and not gap:
            runs[-1][2] = i
        else:
            runs.append([k, i, i])
    out, verse_n = [], 0
    if start_bar[0] > 0:
        out.append(dict(name="Intro", start_bar=0, end_bar=start_bar[0]))
    for j, (k, a, b) in enumerate(runs):
        sb = max(start_bar[a], out[-1]["end_bar"] if out else 0)
        sung_end = max(sb + 1, end_bar[b])
        nxt = start_bar[runs[j + 1][1]] if j + 1 < len(runs) else sung_end
        if k == "C":
            name = "Chorus"
        else:
            verse_n += 1
            name = f"Verse {verse_n}"
        if nxt - sung_end >= 4:
            out.append(dict(name=name, start_bar=sb, end_bar=sung_end))
            if j + 1 < len(runs):
                out.append(dict(name="Break", start_bar=sung_end, end_bar=nxt))
        else:
            out.append(dict(name=name, start_bar=sb, end_bar=max(sb + 1, nxt)))
    if out[-1]["end_bar"] < nb:
        out.append(dict(name="Outro", start_bar=out[-1]["end_bar"], end_bar=nb))
    return out


# ---------- per-bar audio features ----------
def bar_features(x, bars, duration, beats_per_bar=4):
    """Per bar: chroma (mean-removed, unit length), level, the bar's energy pattern (16 slices,
    mean-removed, unit length) for comparing rhythm, and the plain chroma (shares of 1)."""
    frames, cfps = music.chroma(x, with_tuning="frames")
    half = 8192 / 2 / music.SR
    hop = int(music.SR * 0.05)
    m = len(x) // hop
    rms = np.sqrt((x[: m * hop].astype(np.float64).reshape(m, hop) ** 2).mean(axis=1))
    feats = []
    edges = list(bars) + [duration]
    for a, b in zip(edges[:-1], edges[1:]):
        fa, fb = max(0, int((a - half) * cfps)), max(1, int((b - half) * cfps))
        c = frames[fa:max(fa + 1, fb)].mean(axis=0) if fa < len(frames) else np.zeros(12)
        r = rms[int(a / 0.05):max(int(a / 0.05) + 1, int(b / 0.05))]
        plain = c
        c = c - c.mean()
        if len(r) >= 16:
            pat = np.array([seg.mean() for seg in np.array_split(r, 16)])
        else:
            pat = np.zeros(16)
        pat = pat - pat.mean()
        feats.append((c / (np.linalg.norm(c) + 1e-9), float(r.mean()) if len(r) else 0.0,
                      pat / (np.linalg.norm(pat) + 1e-9), plain))
    return feats


def loudness_curve(x, step=0.25):
    n = int(music.SR * step)
    m = len(x) // n
    r = np.sqrt((x[: m * n].astype(np.float64).reshape(m, n) ** 2).mean(axis=1))
    db = 20 * np.log10(r + 1e-6)
    top = np.percentile(db, 99)
    return [round(float(v), 3) for v in np.clip((db - (top - 40)) / 40, 0, 1)]


# ---------- loops ----------
def score_loop(s, n, feats, lines, bars, steadiness, beat=0.5):
    """A loop of n bars from bar s. Seam: how much the bar after the loop sounds like its first
    bar (then jumping back sounds natural). Loudness: how even the bars inside are."""
    end_bar = s + n
    if end_bar >= len(feats):
        return None
    c0, r0, p0 = feats[s][:3]
    c1, r1, p1 = feats[end_bar][:3]
    chroma_sim = max(0.0, float(np.dot(c0, c1)))   # correlation of chord shapes, 0..1
    rhythm_sim = max(0.0, float(np.dot(p0, p1)))   # correlation of energy patterns, 0..1
    level_sim = max(0.0, 1 - abs(r0 - r1) / (max(r0, r1) + 1e-9))
    seam = 0.45 * chroma_sim + 0.35 * rhythm_sim + 0.2 * level_sim
    levels = np.array([feats[i][1] for i in range(s, end_bar)])
    spread = float(levels.std() / (levels.mean() + 1e-9))
    t0, t1 = bars[s], bars[end_bar]
    # a line may start up to a beat before the loop (a pick-up) and run up to a beat past its end
    inside = [ln for ln in lines if ln["t"] < t1 - beat and ln["end"] > t0 + beat]
    crosses = [ln for ln in inside if ln["t"] < t0 - beat or ln["end"] > t1 + beat]
    groups = sorted({ln["group"] for ln in inside if ln["group"] is not None})
    if not inside:
        use = "music bed"
    elif crosses:
        use = "not recommended"
    elif groups:
        use = "vocal hook"
    else:
        use = "vocals"
    score = seam + {4: 0.0, 8: 0.04, 16: 0.08}[n] - 0.5 * spread - (0.5 if crosses else 0) - (0.3 if steadiness and steadiness > 2 else 0)
    return dict(start_bar=s, bars=n, start=round(float(t0), 3), end=round(float(t1), 3),
                seam=round(seam, 3), seam_parts=dict(chords=round(chroma_sim, 2), rhythm=round(rhythm_sim, 2),
                level=round(level_sim, 2)), loudness_spread=round(spread, 3),
                loudness="even" if spread < 0.15 else "rising" if levels[-1] > levels[0] else "falling",
                lines=len(inside), crossing=len(crosses), repeat_groups=groups, use=use,
                score=round(score, 3))


def find_loops(secs, feats, lines, bars, steadiness, beat):
    cands = []
    for sec in secs:
        for s in range(sec["start_bar"], sec["end_bar"], 2):
            for n in (16, 8, 4):
                if s + n <= sec["end_bar"]:
                    c = score_loop(s, n, feats, lines, bars, steadiness, beat)
                    if c:
                        c["section"] = sec["name"]
                        cands.append(c)
    if not cands:
        return []
    # only loops whose seam beats the song's median 4-bar seam are listed: good, not just best
    base = [score_loop(s, 4, feats, lines, bars, steadiness, beat) for s in range(0, len(bars) - 5)]
    floor = max(0.5, float(np.median([c["seam"] for c in base if c])))
    good = [c for c in cands if c["seam"] >= floor]
    good.sort(key=lambda c: (c["use"] == "not recommended", -c["score"], -c["bars"]))
    chosen = []
    for c in good:
        if c["use"] == "not recommended" and sum(1 for k in chosen if k["use"] == "not recommended") >= 2:
            continue
        if any(not (c["end"] <= k["start"] or c["start"] >= k["end"]) for k in chosen):
            continue
        chosen.append(c)
        if len(chosen) >= 10:
            break
    chosen.sort(key=lambda c: c["start"])
    for i, c in enumerate(chosen):
        c["tag"] = chr(ord("A") + i)
    return chosen


# ---------- main ----------
def build(arg, force=False, path=None, artist="", name="", song=None):
    song = song or find_song(arg, path, artist, name)
    os.makedirs(RECIPES, exist_ok=True)
    out_path = os.path.join(RECIPES, song["pid"] + ".json")
    if song["path"].endswith(".m4p"):
        raise SystemExit("Copy-protected song (.m4p): can't be analysed from the file.")
    lrc_path = find_lrc(song)
    old = json.load(open(out_path)) if os.path.exists(out_path) else None
    st = os.stat(song["path"])
    if old and not force and old.get("recipe_version") == RECIPE_VERSION \
            and old["source"]["size"] == st.st_size and old["source"]["mtime"] == int(st.st_mtime) \
            and old.get("lyrics", {}).get("sha256") == (sha256(lrc_path) if lrc_path else None):
        print("up to date", flush=True)
        return out_path
    t0 = time.time()
    print("beats", flush=True)
    b = beats_mod.analyze(song["path"])
    print("key", flush=True)
    x = music.decode(song["path"])
    duration = len(x) / music.SR
    c, cents = music.chroma(x, with_tuning=True)
    key = music.key_of(c)
    cl = music.classic_bpm(*music.onset_envelope(x))
    low = music.low_attacks(x, b["beats"]) if b["beats"] else np.zeros(0)
    checks = dict(classic_bpm=round(float(cl), 2), tempo_check=music.tempo_check(b["bpm"], cl),
                  **music.downbeat_check(x, b["beats"], b["downbeats"], b["meter"], low))
    print("sections and loops", flush=True)
    lrc = parse_lrc(lrc_path) if lrc_path else []
    downbeats = regular_bars(b["beats"], b["downbeats"], b["meter"],
                               [t for t, x in lrc if norm(x)])
    bars = bar_grid(b["beats"], downbeats, duration)
    lines = lyric_lines(lrc, bars, duration) if lrc else []
    secs = sections(lines, bars, duration)
    feats = bar_features(x, bars, duration)
    beat = float(np.median(np.diff(b["beats"]))) if len(b["beats"]) > 1 else 0.5
    loops = find_loops(secs, feats, lines, bars, b["steadiness"], beat)
    bar_len = float(np.median(np.diff(bars))) if len(bars) > 1 else None
    for ln in lines:  # how far each line starts from its nearest bar line (pick-ups are negative)
        nb = nearest_bar(ln["t"], bars)
        ln["from_bar"] = round(float(ln["t"] - bars[nb]), 3)
        ln["bar"] = nb
    recipe = dict(
        recipe_version=RECIPE_VERSION, made=time.strftime("%Y-%m-%d %H:%M:%S"),
        source=dict(pid=song["pid"], path=song["path"], artist=song["artist"], name=song["name"],
                    size=st.st_size, mtime=int(st.st_mtime), sha256=sha256(song["path"])),
        analysis=dict(beats_model=b["model"], beats_version=b["version"], music_py=1),
        separation=None,  # filled in when the song's parts are separated (step 5)
        duration=round(duration, 2), bpm=b["bpm"], meter=b["meter"],
        beats_per_bar=4 if b["meter"] in (1, 2) else b["meter"], steadiness=b["steadiness"],
        bar_seconds=round(bar_len, 4) if bar_len else None,
        key=key["key"], camelot=key["camelot"], key_confidence=key["key_confidence"],
        tuning_cents=round(cents, 1), checks=checks,
        beats=b["beats"], downbeats=b["downbeats"], bars=[round(float(v), 3) for v in bars],
        bar_chroma=[[int(round(1000 * float(v))) for v in f[3]] for f in feats],
        beat_low=[int(round(100 * float(v / (low.max() + 1e-9)))) for v in low],
        lyrics=dict(path=lrc_path, sha256=sha256(lrc_path) if lrc_path else None,
                    timing=lyric_timing(song["pid"]) if lrc_path else None, lines=lines),
        sections=secs, loops=loops, loudness=dict(step=0.25, values=loudness_curve(x)),
        decisions=(old or {}).get("decisions", {}),  # the user's choices survive a re-analysis
        seconds=round(time.time() - t0, 1))
    tmp = out_path + ".part"
    json.dump(recipe, open(tmp, "w"))
    os.replace(tmp, out_path)
    print(out_path, flush=True)
    return out_path


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if a != "--force"]
    build(args[0], force="--force" in sys.argv, path=args[1] if len(args) > 1 else None,
          artist=args[2] if len(args) > 2 else "", name=args[3] if len(args) > 3 else "")
