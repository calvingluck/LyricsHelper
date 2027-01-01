"""Our own music analysis (no third-party model): key, and a classic beat cross-check for
Beat This! (tools/beats.py). Plain signal processing with numpy.
Usage: <demucs-venv>/bin/python music.py AUDIO [BEATS.json]
  BEATS.json is beats.py's output; without it only the key and the classic tempo are given.
stdout: one JSON object:
  key, camelot, key_confidence (gap between the best and second-best key correlation),
  classic_bpm, tempo_check ("agree" | "half/double" | "disagree"),
  downbeat_check ("agree" | "shifted N" | "unclear"), downbeat_margin.
See DESIGN-mashup.md (step 2)."""
import json, subprocess, sys
import numpy as np

SR = 22050
NOTES = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
# Krumhansl-Kessler key profiles, tonic first
MAJOR = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
MINOR = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])
# Camelot wheel numbers by tonic pitch class
CAMELOT_MAJOR = {0: 8, 7: 9, 2: 10, 9: 11, 4: 12, 11: 1, 6: 2, 1: 3, 8: 4, 3: 5, 10: 6, 5: 7}
CAMELOT_MINOR = {9: 8, 4: 9, 11: 10, 6: 11, 1: 12, 8: 1, 3: 2, 10: 3, 5: 4, 0: 5, 7: 6, 2: 7}


def decode(path, sr=SR):
    raw = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", path, "-map", "0:a:0", "-ac", "1",
                          "-ar", str(sr), "-f", "f32le", "-"], capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def stft_mag(x, n_fft, hop):
    if len(x) < n_fft:
        x = np.pad(x, (0, n_fft - len(x)))
    n = 1 + (len(x) - n_fft) // hop
    idx = np.arange(n_fft)[None, :] + hop * np.arange(n)[:, None]
    win = np.hanning(n_fft).astype(np.float32)
    out = []
    for s in range(0, n, 256):  # in chunks, to keep memory small
        out.append(np.abs(np.fft.rfft(x[idx[s:s + 256]] * win, axis=1)).astype(np.float32))
    return np.vstack(out)


# ---------- key ----------
def tuning_cents(mag, freqs):
    """How far the song's notes sit from A = 440 Hz, in cents (median over strong spectral peaks)."""
    band = (freqs >= 100) & (freqs <= 2000)
    m, fb = mag[:, band], freqs[band]
    pk = (m[:, 1:-1] > m[:, :-2]) & (m[:, 1:-1] > m[:, 2:]) & (m[:, 1:-1] > np.percentile(m, 99))
    f = np.broadcast_to(fb[1:-1], pk.shape)[pk]
    if len(f) < 50:
        return 0.0
    c = (1200 * np.log2(f / 440.0)) % 100
    c = np.where(c > 50, c - 100, c)
    return float(np.median(c))


def chroma(x, with_tuning=False):
    """12 pitch-class levels. Each semitone (MIDI 36-95, C2-B6) is measured on its own (the mean
    of its frequency bins, so high notes, which span more bins, aren't over-counted), then each
    frame is whitened (its median semitone level subtracted) so drums and noise, which are spread
    over all notes, count less."""
    n_fft, hop = 8192, 2048
    mag = stft_mag(x, n_fft, hop)
    freqs = np.fft.rfftfreq(n_fft, 1 / SR)
    cents = tuning_cents(mag, freqs)
    lm = np.log1p(100 * mag)
    with np.errstate(divide="ignore"):
        midi = 12 * np.log2(np.maximum(freqs, 1e-6) / 440.0) + 69 - cents / 100
    semis = np.zeros((lm.shape[0], 60), np.float32)
    for k, note in enumerate(range(36, 96)):
        sel = (midi >= note - 0.5) & (midi < note + 0.5)
        if sel.any():
            semis[:, k] = lm[:, sel].mean(axis=1)
    semis = np.maximum(0, semis - np.median(semis, axis=1, keepdims=True))
    frames = np.zeros((semis.shape[0], 12), np.float32)
    for k, note in enumerate(range(36, 96)):
        frames[:, note % 12] += semis[:, k]
    if with_tuning == "frames":  # per-frame chroma for the downbeat check (hop 2048)
        return frames / (frames.sum(axis=1, keepdims=True) + 1e-9), SR / hop
    loud = frames.sum(axis=1)
    keep = loud > np.percentile(loud, 20)  # skip near-silent frames
    frames = frames[keep] / (loud[keep, None] + 1e-9)
    c = frames.mean(axis=0)
    return (c, cents) if with_tuning else c


def key_of(c):
    scores = []
    for tonic in range(12):
        for mode, prof in (("major", MAJOR), ("minor", MINOR)):
            scores.append((np.corrcoef(c, np.roll(prof, tonic))[0, 1], tonic, mode))
    scores.sort(reverse=True)
    best, second = scores[0], scores[1]
    corr, tonic, mode = best
    cam = f"{CAMELOT_MAJOR[tonic]}B" if mode == "major" else f"{CAMELOT_MINOR[tonic]}A"
    return dict(key=f"{NOTES[tonic]} {mode}", camelot=cam, key_confidence=round(float(corr - second[0]), 3),
                key_correlation=round(float(corr), 3),
                second_key=f"{NOTES[second[1]]} {second[2]}")


# ---------- classic tempo ----------
def onset_envelope(x, low_only=False):
    n_fft, hop = 2048, 256
    mag = stft_mag(x, n_fft, hop)
    if low_only:
        freqs = np.fft.rfftfreq(n_fft, 1 / SR)
        mag = mag[:, (freqs >= 30) & (freqs <= 160)]
    lm = np.log1p(100 * mag)
    flux = np.maximum(0, np.diff(lm, axis=0)).sum(axis=1)
    flux = np.concatenate([[0], flux])
    flux -= np.convolve(flux, np.ones(16) / 16, mode="same")  # remove slow loudness changes
    return np.maximum(flux, 0), SR / hop


ONSET_LAG = (2048 - 256) / SR  # an attack shows in the flux once the window's end reaches it


def onset_index(t, fps):
    return int(round((t - ONSET_LAG) * fps))


def classic_bpm(env, fps):
    e = env - env.mean()
    ac = np.correlate(e[: int(fps * 60)], e, mode="full") if False else np.fft.irfft(np.abs(np.fft.rfft(e, 2 * len(e))) ** 2)[: len(e)]
    lags = np.arange(len(ac))
    bpm = 60 * fps / np.maximum(lags, 1)
    ok = (bpm >= 60) & (bpm <= 200)
    prior = np.exp(-0.5 * (np.log2(bpm / 120) / 1.0) ** 2)  # mild preference for ~120
    score = np.where(ok, ac * prior, -np.inf)
    i = int(np.argmax(score))
    if 1 <= i < len(ac) - 1:  # parabolic refinement of the peak
        a, b, c = ac[i - 1], ac[i], ac[i + 1]
        d = 0.5 * (a - c) / (a - 2 * b + c) if (a - 2 * b + c) != 0 else 0
        i = i + d
    return 60 * fps / i


def tempo_check(bt_bpm, cl_bpm):
    if not bt_bpm or not cl_bpm:
        return "unclear"
    r = cl_bpm / bt_bpm
    if abs(r - 1) <= 0.02:
        return "agree"
    for m in (2, 0.5, 1.5, 2 / 3, 3, 1 / 3):
        if abs(r / m - 1) <= 0.02:
            return "half/double"
    return "disagree"


def _phase_scores(vals, meter):
    """Mean of a per-beat value at each position in the bar, scaled to 0..1 across positions."""
    s = np.array([vals[p::meter].mean() for p in range(meter)])
    span = s.max() - s.min()
    return (s - s.min()) / span if span > 0 else np.zeros(meter), span / (abs(s).mean() + 1e-9)


def low_attacks(x, beats):
    """Strength of the low-end attack (kick, bass) at each beat."""
    env, fps = onset_envelope(x, low_only=True)
    idx = [onset_index(b, fps) for b in beats]
    return np.array([env[max(0, i - 2): i + 3].max() if 0 <= i < len(env) else 0.0 for i in idx])


def downbeat_check(x, beats, downbeats, meter, low=None):
    """Which beat of the bar starts it? Two classic clues, compared with Beat This!:
    low-end attacks (kick, bass) and chord changes (harmony tends to change on the 1)."""
    if not meter or meter < 2 or len(beats) < 4 * meter or not len(downbeats):
        return dict(downbeat_check="unclear", downbeat_margin=None)
    beats = np.asarray(beats)
    if low is None:
        low = low_attacks(x, beats)
    frames, cfps = chroma(x, with_tuning="frames")
    half = 8192 / 2 / SR  # chroma frame k is centred at k / cfps + half

    def fi(t):
        return max(0, int(round((t - half) * cfps)))
    seg = [frames[fi(a): max(fi(a) + 1, fi(b))].mean(axis=0) for a, b in zip(beats[:-1], beats[1:])]
    seg = np.array(seg)
    change = np.concatenate([[0], np.abs(np.diff(seg, axis=0)).sum(axis=1)])  # change INTO each beat
    change = np.append(change, 0)[: len(beats)]
    low_s, low_contrast = _phase_scores(low, meter)
    chg_s, chg_contrast = _phase_scores(change, meter)
    score = low_s * min(1, low_contrast) + chg_s * min(1, chg_contrast)
    idx = [int(np.abs(beats - d).argmin()) % meter for d in downbeats]
    bt_phase = int(np.bincount(idx, minlength=meter).argmax())
    order = np.argsort(score)[::-1]
    margin = float((score[order[0]] - score[order[1]]) / (score[order[0]] + 1e-9))
    if margin < 0.15:
        verdict = "unclear"
    elif order[0] == bt_phase:
        verdict = "agree"
    else:
        verdict = f"shifted {int((order[0] - bt_phase) % meter)}"
    return dict(downbeat_check=verdict, downbeat_margin=round(margin, 3),
                low_end_phase=int(np.argmax(low_s)), chord_change_phase=int(np.argmax(chg_s)),
                beat_this_phase=bt_phase)


def main():
    x = decode(sys.argv[1])
    c, cents = chroma(x, with_tuning=True)
    out = key_of(c)
    out["tuning_cents"] = round(cents, 1)
    env, fps = onset_envelope(x)
    cl = classic_bpm(env, fps)
    out["classic_bpm"] = round(float(cl), 2)
    if len(sys.argv) > 2:
        bt = json.load(open(sys.argv[2]))
        bt = bt.get("result", bt)
        out["tempo_check"] = tempo_check(bt.get("bpm"), cl)
        out.update(downbeat_check(x, bt["beats"], bt["downbeats"], bt.get("meter")))
    print(json.dumps(out))


if __name__ == "__main__":
    main()
