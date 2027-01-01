"""Finds the beats and downbeats of a song with Beat This! (CPJKU, MIT), on this Mac's GPU.
Usage: <demucs-venv>/bin/python beats.py AUDIO [--click OUT.m4a] [--cpu]
stdout: one JSON object: model, version, seconds, duration, bpm, meter, steadiness (% spread of
        the beat gaps), beats and downbeats (seconds).
--click writes the song with a click on every beat and a louder, higher click on every downbeat,
        for checking by ear (DRM-free files only; nothing else is written to disk).
Audio is decoded with ffmpeg. This is the only file that calls Beat This!: if its API changes,
only this file should need a change (DESIGN-mashup.md)."""
import json, os, subprocess, sys, time
from importlib.metadata import version
import numpy as np, torch
from beat_this.inference import Audio2Beats

MODEL_NAME = "final0"
MODEL_DIR = os.path.expanduser("~/Library/Application Support/LyricsHelper/models")
MODEL_PATH = os.path.join(MODEL_DIR, f"beat_this-{MODEL_NAME}.ckpt")
MODEL_URL = f"https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/{MODEL_NAME}.ckpt"
SR = 22050


def decode(path, sr=SR, channels=1):
    raw = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", path, "-map", "0:a:0", "-ac", str(channels),
                          "-ar", str(sr), "-f", "f32le", "-"], capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def local_tempi(beats, window=16, step=4):
    """BPM of each run of `window` beats, from a straight-line fit (the model's beat times sit on a
    20 ms frame grid, so single gaps are too coarse; a fit over many beats averages that out).
    Runs containing a gap far from the typical one (a dropped beat, a break) are skipped."""
    gaps = np.diff(beats)
    typical = np.median(gaps)
    out = []
    for s in range(0, len(beats) - window + 1, step):
        seg = beats[s:s + window]
        g = np.diff(seg)
        if np.any(np.abs(g - typical) > 0.25 * typical):
            continue
        slope = np.polyfit(np.arange(window), seg, 1)[0]
        out.append(60 / slope)
    return np.array(out)


def summary(beats, downbeats):
    if len(beats) < 17:
        return dict(bpm=None, meter=None, steadiness=None)
    tempi = local_tempi(beats)
    if len(tempi) == 0:
        return dict(bpm=None, meter=None, steadiness=None)
    bpm = float(np.median(tempi))
    # steadiness: half the spread of the local tempi (middle 80%), in % of the BPM
    lo, hi = np.percentile(tempi, [10, 90])
    meters = [int(np.sum((beats >= a) & (beats < b))) for a, b in zip(downbeats[:-1], downbeats[1:])]
    meter = int(np.bincount(meters).argmax()) if meters else None
    return dict(bpm=round(bpm, 2), meter=meter, steadiness=round(100 * (hi - lo) / 2 / bpm, 2))


def click_track(path, out, beats, downbeats):
    sr = 44100
    mix = decode(path, sr, 2).reshape(-1, 2)
    t = np.arange(int(0.04 * sr)) / sr
    env = np.exp(-t * 90)
    tick = (np.sin(2 * np.pi * 1000 * t) * env * 0.35).astype(np.float32)
    tock = (np.sin(2 * np.pi * 2000 * t) * env * 0.7).astype(np.float32)
    down = set(np.round(downbeats, 3))
    for b in beats:
        s = int(b * sr)
        c = tock if round(b, 3) in down else tick
        e = min(len(mix), s + len(c))
        if s < e:
            mix[s:e] += c[: e - s, None]
    peak = np.abs(mix).max()
    if peak > 1:
        mix /= peak
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "f32le", "-ar", str(sr), "-ac", "2", "-i", "-",
                    "-c:a", "aac", "-b:a", "192k", out], input=mix.astype(np.float32).tobytes(), check=True)


_trackers = {}


def tracker_for(device):
    """The model, loaded once per process (a library scan analyses many songs in one)."""
    if device not in _trackers:
        _trackers[device] = Audio2Beats(checkpoint_path=MODEL_PATH, device=device)
    return _trackers[device]


def analyze(path, cpu=False, click=None):
    """Beats of one song as a dict (see the module docstring)."""
    t0 = time.time()
    if not os.path.exists(MODEL_PATH):
        os.makedirs(MODEL_DIR, exist_ok=True)
        torch.hub.download_url_to_file(MODEL_URL, MODEL_PATH + ".part", progress=False)
        os.replace(MODEL_PATH + ".part", MODEL_PATH)
    device = "mps" if torch.backends.mps.is_available() and not cpu else "cpu"
    signal = decode(path)
    beats, downbeats = tracker_for(device)(signal.astype(np.float64), SR)
    beats, downbeats = np.asarray(beats, float), np.asarray(downbeats, float)
    out = dict(model=f"beat_this {MODEL_NAME}", version=version("beat-this"), device=device,
               duration=round(len(signal) / SR, 2), **summary(beats, downbeats),
               beats=[round(float(b), 3) for b in beats], downbeats=[round(float(b), 3) for b in downbeats])
    if click:
        click_track(path, click, beats, downbeats)
    out["seconds"] = round(time.time() - t0, 1)
    return out


def main():
    args = sys.argv[1:]
    click = args[args.index("--click") + 1] if "--click" in args else None
    print(json.dumps(analyze(args[0], cpu="--cpu" in args, click=click)))


if __name__ == "__main__":
    main()
