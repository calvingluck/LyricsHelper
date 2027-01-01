"""Mashup Finder pairs (DESIGN-mashup.md step 4): which songs go with this one?
Usage: <demucs-venv>/bin/python -I pairs.py PID [--role music|vocals] [--top N] [--song PATH ARTIST TITLE]
  --role music   (default) this song gives the music, the others the singing
  --role vocals  this song gives the singing, the others the music
stdout: one JSON object: song, role, pairs (best first, failed ones included with reasons),
analysed (songs in the index).

Each pair joins a loop of the music song (a "bed") with a passage of the singing song (a "vox").
Train-wreck checks are pass/fail and come before any score:
  beats  both beat lists laid over each other with ONE speed change; they may not part by more
         than DRIFT_MS anywhere in the loop, nor may either song's tempo wander (UNSTEADY)
  key    the notes sounding in each bar of the two passages, for shifts of -2..+2 semitones;
         the best shift must reach KEY_MIN
Until the singing is separated (step 5) "notes sounding" means the full recording's, so the key
check compares the singing's accompaniment too.
Fit, for ordering: key 40%, speed change 35%, topic 25%."""
import json, math, os, re, sys
import numpy as np

APP = os.path.expanduser("~/Library/Application Support/LyricsHelper")
MASHUP = os.path.join(APP, "Mashup")
RECIPES = os.path.join(MASHUP, "recipes")
INDEX = os.path.join(MASHUP, "index.json")
INDEX_VERSION = 2
MAX_SPEED = 10.0      # % speed change beyond which a pair isn't considered at all
DRIFT_MS = 20.0
UNSTEADY = 2.0        # %
KEY_MIN = 0.40        # 89% of songs' own loop + chorus pass, 2% when put a semitone off
SHIFTS = (0, -1, 1, -2, 2)
PER_SONG = 3          # beds and voxes kept per song
STOP = set("""lot kind sort bit get got go know come see say make take let want tell give look think feel need like good
thing way time one day man little big new old keep put find try turn call back would could may might
will shall much many right well still more last first yeah ooh whoa hey gonna wanna gotta cause ain nothing
something everything anything someone everyone everybody somebody other same own be have do can must""".split())


# ---------- index ----------
def segment(r, start_bar, bars):
    """Times, notes and beats of a passage of whole bars, or None if the grid is too short."""
    grid = r["bars"]
    if start_bar + bars >= len(grid) or start_bar < 0:
        return None
    t0, t1 = grid[start_bar], grid[start_bar + bars]
    beat = (t1 - t0) / (bars * r["beats_per_bar"])
    idx = [i for i, b in enumerate(r["beats"]) if t0 - beat / 2 <= b < t1 - beat / 2]
    return dict(start_bar=start_bar, bars=bars, start=t0, end=t1, chroma=r["bar_chroma"][start_bar:start_bar + bars],
                beats=[round(r["beats"][i] - t0, 3) for i in idx], low=[r["beat_low"][i] for i in idx])


def entry(r):
    """What the pair search needs from one recipe."""
    lines, has_lrc = r["lyrics"]["lines"], bool(r["lyrics"]["lines"])
    e = {k: r.get(k) for k in ("bpm", "steadiness", "beats_per_bar", "key", "camelot", "key_confidence",
                               "tuning_cents", "duration")}
    e.update(pid=r["source"]["pid"], artist=r["source"]["artist"], name=r["source"]["name"],
             path=r["source"]["path"], synced=has_lrc, timing=r["lyrics"]["timing"], beds=[], voxes=[],
             loops=sum(1 for l in r["loops"] if l["use"] == "music bed") if has_lrc else len(r["loops"]),
             hooks=sum(1 for l in r["loops"] if l["use"] == "vocal hook"))
    if not r["bpm"] or not r["beats_per_bar"]:
        return e
    good = [l for l in r["loops"] if l["use"] != "not recommended"]
    good.sort(key=lambda l: (l["use"] != "music bed", -l["score"]))
    for l in good[:PER_SONG]:
        s = segment(r, l["start_bar"], l["bars"])
        if s:
            s.update(label=l["section"], tag=l["tag"],
                     singing="unknown" if not has_lrc else "none" if l["use"] == "music bed" else "yes")
            e["beds"].append(s)
    secs = [s for s in r["sections"] if s["name"].startswith(("Chorus", "Verse"))] if has_lrc else []
    chorus = [s for s in secs if s["name"] == "Chorus"][:2]
    verse = [s for s in secs if s["name"] != "Chorus"]
    for sec in (chorus + verse)[:PER_SONG]:
        room = sec["end_bar"] - sec["start_bar"]
        n = next((n for n in (16, 8, 4) if n <= room), None)
        s = segment(r, sec["start_bar"], n) if n else None
        if s:
            s["label"] = sec["name"]
            s["lines"] = sum(1 for ln in lines if s["start"] - 0.5 <= ln["t"] < s["end"] - 0.5)
            if s["lines"]:
                e["voxes"].append(s)
    return e


def load_index():
    """Index of every recipe; only recipes that changed since last time are read again."""
    try:
        with open(INDEX) as f:
            idx = json.load(f)
        if idx.get("version") != INDEX_VERSION:
            raise ValueError
    except (OSError, ValueError):
        idx = dict(version=INDEX_VERSION, songs={}, mtimes={})
    changed, present = False, set()
    for f in os.scandir(RECIPES):
        if not f.name.endswith(".json"):
            continue
        pid, m = f.name[:-5], f.stat().st_mtime
        present.add(pid)
        if idx["mtimes"].get(pid) == m:
            continue
        try:
            with open(f.path) as h:
                r = json.load(h)
        except (OSError, ValueError):
            continue
        changed = True
        idx["mtimes"][pid] = m
        if r.get("recipe_version", 1) >= 3:
            idx["songs"][pid] = entry(r)
        else:
            idx["songs"].pop(pid, None)
    for pid in set(idx["mtimes"]) - present:
        idx["mtimes"].pop(pid)
        idx["songs"].pop(pid, None)
        changed = True
    if changed:
        tmp = f"{INDEX}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump(idx, f)
        os.replace(tmp, INDEX)
    return idx["songs"]


# ---------- the checks ----------
def unit_bars(chroma, group=1):
    """Bars x 12, mean-removed and unit length; `group` bars averaged into one first."""
    c = np.asarray(chroma, float)
    if group > 1:
        c = c[: len(c) // group * group].reshape(-1, group, 12).mean(axis=1)
    c = c - c.mean(axis=1, keepdims=True)
    return c / (np.linalg.norm(c, axis=1, keepdims=True) + 1e-9)


def key_fit(bed, vox, factor=1, shifts=SHIFTS):
    """{shift: agreement} of the notes: half bar by bar, half over the whole passage."""
    a = unit_bars(bed, 2 if factor == 2 else 1)
    b = unit_bars(vox, 2 if factor == 0.5 else 1)
    n = min(len(a), len(b))
    a, b = a[:n], b[:n]
    am, bm = a.mean(axis=0), b.mean(axis=0)
    norm = np.linalg.norm(am) * np.linalg.norm(bm) + 1e-9
    return {k: float(0.5 * (a * np.roll(b, k, axis=1)).sum(axis=1).mean() + 0.5 * am @ np.roll(bm, k) / norm)
            for k in shifts}


def beat_fit(bed, vox, bpb, factor=1):
    """(speed change of the singing in %, largest drift in ms, beats compared), or None when a
    beat is missing in either passage. factor = music beats per sung beat (1, 2 or 0.5)."""
    a, b = bed["beats"], vox["beats"]
    if len(a) != bed["bars"] * bpb or len(b) != vox["bars"] * bpb:
        return None
    a, b = np.array(a[::2] if factor == 2 else a), np.array(b[::2] if factor == 0.5 else b)
    n = min(len(a), len(b))
    if n < 8:
        return None
    a, b = a[:n], b[:n]
    slope, icept = np.polyfit(b, a, 1)
    res = a - (slope * b + icept)
    drift = np.abs(np.convolve(res, np.ones(4) / 4, mode="valid")).max()   # beat times sit on a 20 ms grid
    return 100 * (1 / slope - 1), 1000 * float(drift), n


def one_check(bed, vox, bpb, factor):
    """Which beat of the bar lines the low-end attacks up best (0 = as tracked). A hint only."""
    if factor != 1:
        return 0
    n = min(len(bed["low"]), len(vox["low"])) // bpb * bpb
    if n < bpb * 2:
        return 0
    a = np.array(bed["low"][:n], float).reshape(-1, bpb).mean(axis=0)
    b = np.array(vox["low"][:n], float).reshape(-1, bpb).mean(axis=0)
    if a.std() <= 0.1 * a.mean() or b.std() <= 0.1 * b.mean():
        return 0    # every beat alike (four on the floor): nothing to tell
    s = [np.corrcoef(a, np.roll(b, k))[0, 1] for k in range(bpb)]
    k = int(np.argmax(s))
    return k if s[k] - s[0] > 0.5 else 0


# ---------- topics ----------
class Topics:
    """Closeness of two songs' lyrics, as a percentile of random pairs in this library (82 = closer
    than 82% of them): sentence embeddings 70%, shared words weighted by rarity 30%."""

    def __init__(self, path=os.path.join(MASHUP, "topics.json")):
        try:
            with open(path) as f:
                songs = json.load(f)["songs"]
        except (OSError, ValueError, KeyError):
            songs = {}
        songs = {p: s for p, s in songs.items() if s.get("vector")}
        self.pids = list(songs)
        self.row = {p: i for i, p in enumerate(self.pids)}
        if len(songs) < 2:
            self.row = {}
            return
        v = np.array([songs[p]["vector"] for p in self.pids], float)
        v -= v.mean(axis=0)           # what all lyrics share says nothing about a topic
        self.v = v / (np.linalg.norm(v, axis=1, keepdims=True) + 1e-9)
        df = {}
        for s in songs.values():
            for w in s["words"]:
                df[w] = df.get(w, 0) + 1
        N = len(songs)
        self.words = []
        for p in self.pids:
            d = {w: math.sqrt(c) * math.log(N / df[w]) for w, c in songs[p]["words"].items()
                 if df[w] >= 3 and df[w] < N * 0.25 and w not in STOP}
            n = math.sqrt(sum(x * x for x in d.values())) or 1
            self.words.append({w: x / n for w, x in d.items()})
        rng = np.random.default_rng(1)
        i, j = rng.integers(0, N, 20000), rng.integers(0, N, 20000)
        keep = i != j
        i, j = i[keep], j[keep]
        e = (self.v[i] * self.v[j]).sum(axis=1)
        w = np.array([self._overlap(a, b) for a, b in zip(i, j)])
        self.stats = (e.mean(), e.std() + 1e-9, w.mean(), w.std() + 1e-9)
        self.ref = np.sort(self._mix(e, w))

    def _overlap(self, i, j):
        a, b = self.words[i], self.words[j]
        if len(b) < len(a):
            a, b = b, a
        return sum(x * b[w] for w, x in a.items() if w in b)

    def _mix(self, e, w):
        me, se, mw, sw = self.stats
        return 0.7 * (e - me) / se + 0.3 * np.minimum((w - mw) / sw, 4)

    def match(self, p, q):
        """(0-100 or None, shared words)"""
        i, j = self.row.get(p), self.row.get(q)
        if i is None or j is None:
            return None, []
        m = self._mix(float(self.v[i] @ self.v[j]), self._overlap(i, j))
        shared = sorted((w for w in self.words[i] if w in self.words[j]),
                        key=lambda w: -self.words[i][w] * self.words[j][w])[:3]
        return int(round(100 * np.searchsorted(self.ref, m) / len(self.ref))), shared

    def top_words(self, p, n=3):
        i = self.row.get(p)
        return [] if i is None else sorted(self.words[i], key=lambda w: -self.words[i][w])[:n]


# ---------- pairs ----------
def title_key(name):
    """The bare title, so a song isn't paired with its own live version or remix."""
    t = re.sub(r"[\(\[].*?[\)\]]", " ", name.lower())
    t = re.split(r"\s-\s|\sfeat\.?\s|\sft\.?\s", t)[0]
    return re.sub(r"[^\w]", "", t) or name.lower()


def rate(music, singer):
    """The best bed + vox of two songs, checked; None when the speeds are too far apart."""
    best = None
    if not music["bpm"] or not singer["bpm"]:
        return None
    for factor in (1, 2, 0.5):
        rough = 100 * (music["bpm"] / (singer["bpm"] * factor) - 1)
        if abs(rough) > MAX_SPEED:
            continue
        same_meter = music["beats_per_bar"] == singer["beats_per_bar"]
        for bed in music["beds"]:
            for vox in singer["voxes"]:
                reasons = []
                bf = beat_fit(bed, vox, music["beats_per_bar"], factor) if same_meter else None
                speed, drift = (bf[0], bf[1]) if bf else (rough, None)
                if not same_meter:
                    reasons.append(f"{singer['beats_per_bar']} beats per bar over {music['beats_per_bar']}")
                elif bf is None:
                    reasons.append("a beat is missing or extra")
                elif drift > DRIFT_MS:
                    reasons.append(f"beats drift {drift:.0f} ms")
                for who, s in (("music", music), ("singing", singer)):
                    if (s["steadiness"] or 0) > UNSTEADY:
                        reasons.append(f"{who}'s tempo wanders ±{s['steadiness']:.1f}%")
                fits = key_fit(bed["chroma"], vox["chroma"], factor)
                # a shift costs a little sound quality, so it must earn its place
                shift = max(fits, key=lambda k: fits[k] - 0.03 * abs(k))
                key = fits[shift]
                if key < KEY_MIN:
                    reasons.append("key clash")
                ks = float(np.clip((key - KEY_MIN) / (0.85 - KEY_MIN), 0, 1)) - 0.05 * abs(shift)
                ss = max(0.0, 1 - abs(speed) / MAX_SPEED)
                score = 0.40 * max(0, ks) + 0.35 * ss + (0.03 if bed["singing"] == "none" else 0) \
                    + (0.02 if vox["label"] == "Chorus" else 0) - 0.02 * (factor != 1) \
                    + 0.03 * math.log2(min(bed["bars"], vox["bars"] * factor) / 4)   # longer overlaps are better
                rank = (-len(reasons), score)
                if best is None or rank > best["rank"]:
                    best = dict(rank=rank, factor=factor, speed=round(speed, 2), shift=shift, key_fit=round(key, 2),
                                drift=None if drift is None else round(drift, 1), reasons=reasons, base=score,
                                one=one_check(bed, vox, music["beats_per_bar"], factor) if same_meter else 0,
                                bed=bed, vox=vox)
    return best


def mix_times(bed, vox, bpb, factor, speed):
    """Where to cut so the two line up: whole bars of the music, and the stretch of the singing
    song that lies over them at one speed. rate > 1 = the singing is played faster."""
    bars = int(min(bed["bars"], vox["bars"] * factor))
    length = (bed["end"] - bed["start"]) * bars / bed["bars"]
    bf = np.array(bed["beats"]), np.array(vox["beats"])
    if len(bf[0]) == bed["bars"] * bpb and len(bf[1]) == vox["bars"] * bpb:
        a, b = bf[0][::2] if factor == 2 else bf[0], bf[1][::2] if factor == 0.5 else bf[1]
        n = min(len(a), len(b))
        slope, icept = np.polyfit(b[:n], a[:n], 1)      # music time = slope * singing time + icept
        if bars < bed["bars"]:
            length = bed["beats"][bars * bpb]
    else:
        slope, icept = 1 / (1 + speed / 100), 0.0
    return dict(bars=bars, bed_start=round(bed["start"], 4), length=round(float(length), 4),
                vox_start=round(float(vox["start"] - icept / slope), 4), rate=round(float(1 / slope), 6))


def part(s):
    return {k: s[k] for k in ("label", "start_bar", "bars", "start", "end")}


def find(pid, role="music", top=400, songs=None, topics=None):
    songs = songs if songs is not None else load_index()
    topics = topics or Topics()
    me = songs.get(pid)
    if not me:
        raise SystemExit("not analysed")
    tuned = 1 if role == "music" else -1    # cents that bring the singing to the music's tuning
    mine, out, seen = title_key(me["name"]), [], set()
    for q, o in songs.items():
        if q == pid or title_key(o["name"]) == mine:
            continue
        r = rate(me, o) if role == "music" else rate(o, me)
        if not r:
            continue
        topic, shared = topics.match(pid, q)
        fit = 100 * min(1, max(0, r["base"] + 0.25 * (topic if topic is not None else 50) / 100))
        out.append(dict(pid=q, name=o["name"], artist=o["artist"], path=o["path"], bpm=o["bpm"], key=o["key"],
                        camelot=o["camelot"], key_confidence=o["key_confidence"], loops=o["loops"], hooks=o["hooks"],
                        synced=o["synced"], timing=o["timing"], topic=topic, shared=shared, fit=round(fit),
                        speed=r["speed"], factor=r["factor"], shift=r["shift"], key_fit=r["key_fit"],
                        drift=r["drift"], reasons=r["reasons"], one=r["one"],
                        bed=dict(part(r["bed"]), singing=r["bed"]["singing"]), vox=part(r["vox"]),
                        mix=dict(mix_times(r["bed"], r["vox"], (me if role == "music" else o)["beats_per_bar"], r["factor"], r["speed"]),
                                 cents=round(100 * r["shift"] + tuned * ((me["tuning_cents"] or 0) - (o["tuning_cents"] or 0)), 1))))
    out.sort(key=lambda p: (bool(p["reasons"]), -p["fit"]))
    uniq = []
    for p in out:       # the same recording on two albums is listed once
        k = (title_key(p["name"]), p["artist"].lower())
        if k not in seen:
            seen.add(k)
            uniq.append(p)
    good = [p for p in uniq if not p["reasons"]][:top]
    bad = [p for p in uniq if p["reasons"]][: top // 2]
    return dict(song=dict(pid=pid, name=me["name"], artist=me["artist"], path=me["path"], bpm=me["bpm"], key=me["key"],
                          camelot=me["camelot"], steadiness=me["steadiness"], synced=me["synced"],
                          words=topics.top_words(pid), beds=len(me["beds"]), voxes=len(me["voxes"])),
                role=role, analysed=len(songs), passed=sum(1 for p in uniq if not p["reasons"]),
                failed=sum(1 for p in uniq if p["reasons"]), pairs=good + bad)


def analyse(pid, path, artist, name):
    """Makes the song's recipe first when it has none (or an old one)."""
    import contextlib, io, songmap
    try:
        with open(os.path.join(RECIPES, pid + ".json")) as f:
            if json.load(f).get("recipe_version") == songmap.RECIPE_VERSION:
                return
    except (OSError, ValueError):
        pass
    with contextlib.redirect_stdout(io.StringIO()):
        songmap.build(pid, path=path, artist=artist, name=name)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    a = sys.argv[1:]
    if "--song" in a:       # --song PATH ARTIST TITLE: analyse it if that hasn't been done yet
        i = a.index("--song")
        analyse(a[0], *a[i + 1:i + 4])
    print(json.dumps(find(a[0], a[a.index("--role") + 1] if "--role" in a else "music",
                          int(a[a.index("--top") + 1]) if "--top" in a else 400)))
