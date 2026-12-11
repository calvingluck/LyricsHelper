"""Isolates the vocals of a song with Demucs (htdemucs), on this Mac's GPU.
Usage: <demucs-venv>/bin/python vocals.py AUDIO
stdout: the vocal track as 16 kHz mono float32 (for whisper), streamed to the caller in
        memory: nothing is written to disk.
stderr: one JSON line: {"vocal_rms", "mix_rms", "vocal_share", "seconds"}; a vocal share near
        zero means the song is instrumental.
Audio is decoded with ffmpeg (Demucs's own file readers aren't used)."""
import json, subprocess, sys, time
import numpy as np, torch, julius
from demucs.pretrained import get_model
from demucs.apply import apply_model

t0 = time.time()
raw = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", sys.argv[1], "-map", "0:a:0", "-ac", "2",
                      "-ar", "44100", "-f", "f32le", "-"], capture_output=True, check=True).stdout
wav = torch.from_numpy(np.frombuffer(raw, dtype=np.float32).copy()).view(-1, 2).t().contiguous()
del raw
model = get_model("htdemucs")
model.eval()
device = "mps" if torch.backends.mps.is_available() else "cpu"
ref = wav.mean(0)
mean, std = ref.mean(), ref.std() + 1e-8
with torch.no_grad():
    out = apply_model(model, ((wav - mean) / std)[None], device=device, split=True, overlap=0.25, progress=False)[0]
vocals = out[model.sources.index("vocals")] * std + mean
mono = vocals.mean(0)
mix_rms = float(ref.pow(2).mean().sqrt())
vocal_rms = float(mono.pow(2).mean().sqrt())
pcm = julius.resample_frac(mono, 44100, 16000).numpy().astype(np.float32)
sys.stdout.buffer.write(pcm.tobytes())
sys.stderr.write(json.dumps(dict(vocal_rms=round(vocal_rms, 5), mix_rms=round(mix_rms, 5),
                                 vocal_share=round(vocal_rms / (mix_rms + 1e-9), 3),
                                 seconds=round(time.time() - t0, 1))) + "\n")
