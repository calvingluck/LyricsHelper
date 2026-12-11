"""Suggest lyric corrections: compare an .lrc with what whisper heard in the song.
Usage: python suggest.py LRC_FILE MODE < tokens.json
  MODE: "swear" (default: only where a swear word was heard that the lyrics lack, e.g. radio
        edits) or "all" (every short stretch of words that differs).
  tokens.json: {"all": [[token text, song time, probability], ...]} from lyrics-listen-engine.
Prints {"suggestions": [...], "stats": {...}}. Suggestions are only that: whisper mishears,
especially fast rap, so each one is meant to be checked by ear before it is accepted."""
import json, re, sys
from difflib import SequenceMatcher

STAMP = re.compile(r"\[(\d+):(\d+(?:[.:]\d+)?)\]")
WORD = re.compile(r"[a-z0-9']+")
SWEAR = re.compile(r"^(fuck\w*|motherfuck\w*|shit\w*|bullshit|bitch\w*|ass|asses|asshole\w*|jackass|dumbass|"
                   r"damn\w*|goddamn\w*|hell|dick\w*|pussy|cock\w*|cunt\w*|whore\w*|hoe|hoes|bastard\w*|"
                   r"nigga\w*|piss\w*|slut\w*|tits?)$")


NUMBERS = "zero one two three four five six seven eight nine ten eleven twelve".split()
SAME = {"gon": "gonna", "gonna": "gonna", "em": "them", "cause": "because", "cuz": "because",
        "til": "until", "till": "until", "tho": "though", "ok": "okay", "yo": "your", "ya": "you",
        "fore": "before", "thang": "thing", "thangs": "things", "wanna": "wanna", "nothin": "nothing",
        "ima": "imma", "o": "oh", "ooh": "oh", "uh": "oh", "ah": "oh", "yeah": "yeah", "yea": "yeah"}


def norm(w):
    """Spelling-insensitive form: livin' = living, gon' = gonna, 2 = two, 'cause = because."""
    w = w.lower().replace("’", "'")
    w = re.sub(r"in'$", "ing", w)
    w = w.strip("'")
    if w.isdigit() and int(w) < len(NUMBERS):
        w = NUMBERS[int(w)]
    return SAME.get(w, w)


CONTRACTIONS = [("n't", " not"), ("'re", " are"), ("'ll", " will"), ("'ve", " have"), ("'m", " am"),
                ("'d", " would"), ("'s", " is")]


def squash(ws):
    """Words with spacing and contractions ignored."""
    text = " ".join(ws)
    for a, b in CONTRACTIONS:
        text = text.replace(a, b)
    return re.sub(r"[^a-z0-9]", "", text)


def word_spans(text):
    low = text.lower().replace("’", "'")
    return [(m.start(), m.end(), norm(m.group())) for m in WORD.finditer(low)]


def parse(path):
    """Timed lines in time order: (time, file line number, text, occurrence of that text)."""
    raw = open(path, "rb").read()
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        text = raw.decode("latin-1")
    seen, out = {}, []
    for n, line in enumerate(text.split("\n")):       # same line numbers as the app's editor
        line = line.rstrip("\r")
        stamps = STAMP.findall(line)
        body = STAMP.sub("", line)
        body = re.sub(r"<\d+:\d+(?:[.:]\d+)?>", "", body).strip()
        if not stamps or not body:
            continue
        occ = seen.get(body, 0)
        seen[body] = occ + 1
        for mm, ss in stamps:
            out.append((int(mm) * 60 + float(ss.replace(":", ".")), n, body, occ))
    return sorted(out)


def heard_words(tokens):
    """[(normalized word, display word, time, min probability)] from whisper tokens."""
    out, joined = [], False
    for tok in tokens:
        text, t, p = tok[0], tok[1], (tok[2] if len(tok) > 2 else 1.0)
        pieces = re.findall(r"[\w'’]+", text)
        new_word = text.startswith(" ") or not out or not joined
        joined = bool(re.search(r"[\w'’]$", text))   # "three" "-" "piece": the hyphen ends the word
        if not pieces:
            continue
        if new_word or not re.match(r"[\w'’]", text):
            out.append([pieces[0], t, p])
        else:
            out[-1][0] += pieces[0]                  # continuation ("low" + "ly")
            out[-1][2] = min(out[-1][2], p)
        out.extend([x, t, p] for x in pieces[1:])
    return [(norm(w), w, t, p) for w, t, p in out]


def suggest(lrc, tokens, mode):
    lines = parse(lrc)
    L = []                                          # (normalized word, line index, word index)
    for li, (_, _, body, _) in enumerate(lines):
        for wi, (_, _, w) in enumerate(word_spans(body)):
            L.append((w, li, wi))
    H = heard_words(tokens)
    sm = SequenceMatcher(None, [w for w, _, _ in L], [w for w, _, _, _ in H], autojunk=False)
    out, seen = [], set()
    for op, i1, i2, j1, j2 in sm.get_opcodes():
        if op != "replace":
            continue                                # words only one side has: usually missed or ad-libs
        if (i2 - i1) > 6 or (j2 - j1) > 6:
            continue                                # long stretches: whisper lost its place
        if len({L[i][1] for i in range(i1, i2)}) != 1:
            continue                                # keep each suggestion inside one line
        lyr = [L[i][0] for i in range(i1, i2)]
        hrd = H[j1:j2]
        if squash(lyr) == squash([w for w, _, _, _ in hrd]):
            continue                                # "droptop" / "drop top", "they are" / "they're"
        swear = any(SWEAR.match(w) for w, _, _, _ in hrd) and not any(SWEAR.match(w) for w in lyr)
        if mode == "swear" and not swear:
            continue
        li = L[i1][1]
        time, n, body, occ = lines[li]
        spans = word_spans(body)
        a, b = spans[L[i1][2]][0], spans[L[i2 - 1][2]][1]
        new_words = " ".join(w for _, w, _, _ in hrd)
        if body[a:a + 1].isupper():
            new_words = new_words[:1].upper() + new_words[1:]
        new_body = body[:a] + new_words + body[b:]
        key = (n, occ, new_body)
        if key in seen:
            continue                                # same line sung twice ([00:10][01:20])
        seen.add(key)
        out.append(dict(line=n, occurrence=occ, old_text=body, new_text=new_body, lyrics=body[a:b],
                        heard=new_words, time=round(time, 2), heard_time=round(hrd[0][2], 2),
                        p=round(min(p for _, _, _, p in hrd), 2), swear=swear))
    stats = dict(lyric_words=len(L), heard_words=len(H),
                 matched=sum(blk.size for blk in sm.get_matching_blocks()))
    return dict(suggestions=sorted(out, key=lambda s: s["heard_time"]), stats=stats)


if __name__ == "__main__":
    data = json.load(sys.stdin)
    mode = sys.argv[2] if len(sys.argv) > 2 else "swear"
    print(json.dumps(suggest(sys.argv[1], data.get("all", []), mode), ensure_ascii=False))
