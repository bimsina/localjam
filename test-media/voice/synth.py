"""Speech-like test audio without any recorded or synthesized voice: a
harmonic source with a wandering pitch, shaped by moving vowel formants,
in syllables with pauses and a little fricative noise. Writes 16-bit mono
WAV. Usage: synth.py OUT.wav RATE SECONDS|--samples N SEED"""
import sys, wave
import numpy as np

out, rate = sys.argv[1], int(sys.argv[2])
if sys.argv[3] == '--samples':
    n = int(sys.argv[4]); seed = int(sys.argv[5])
else:
    n = int(round(float(sys.argv[3]) * rate)); seed = int(sys.argv[4])
rng = np.random.default_rng(seed)
t = np.arange(n) / rate

# Syllables: 120-260 ms voiced, 30-120 ms gaps, a longer pause now and then.
env = np.zeros(n); vowel_idx = np.zeros(n, dtype=int); pos = int(0.05 * rate)
vowels = [(730, 1090, 2440), (530, 1840, 2480), (270, 2290, 3010),
          (570, 840, 2410), (300, 870, 2240), (660, 1720, 2410)]
while pos < n:
    length = int(rng.uniform(0.12, 0.26) * rate)
    end = min(n, pos + length)
    k = np.arange(end - pos) / max(1, length)
    env[pos:end] = np.sin(np.pi * k) ** 0.6
    vowel_idx[pos:end] = rng.integers(len(vowels))
    gap = rng.uniform(0.03, 0.12) if rng.random() > 0.15 else rng.uniform(0.25, 0.45)
    pos = end + int(gap * rate)
# Smooth formant movement between syllables.
F = np.array([vowels[i] for i in vowel_idx], dtype=float)
kernel = np.hanning(int(0.04 * rate)); kernel /= kernel.sum()
for j in range(3):
    F[:, j] = np.convolve(F[:, j], kernel, mode='same')
f0 = 120 + 25 * np.sin(2 * np.pi * 0.7 * t + rng.uniform(0, 6)) \
    + 12 * np.sin(2 * np.pi * 3.1 * t) + rng.normal(0, 0.5, n).cumsum() * 0.002
f0 = np.clip(f0, 85, 220)
phase = 2 * np.pi * np.cumsum(f0) / rate
sig = np.zeros(n)
bw = np.array([90.0, 110.0, 170.0]); gain = np.array([1.0, 0.6, 0.3])
for h in range(1, int(min(4000, rate / 2 - 200) / 85) + 1):
    fh = h * f0
    amp = np.zeros(n)
    for j in range(3):
        amp += gain[j] / (1 + ((fh - F[:, j]) / bw[j]) ** 2)
    amp *= (fh < rate / 2 - 100) / h ** 0.5
    sig += amp * np.sin(h * phase)
sig *= env
# Fricative bursts at some syllable onsets.
noise = rng.normal(0, 1, n)
noise = noise - np.convolve(noise, np.ones(4) / 4, mode='same')
fric = np.zeros(n)
onsets = np.flatnonzero((env[1:] > 0) & (env[:-1] == 0))
for o in onsets:
    if rng.random() < 0.35:
        L = int(0.06 * rate); s = max(0, o - L)
        fric[s:o] = np.hanning(o - s) if o > s else 0
sig += 0.25 * noise * fric
sig = sig / (np.max(np.abs(sig)) + 1e-9) * 0.7
pcm = (sig * 32767).astype('<i2')
with wave.open(out, 'wb') as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(pcm.tobytes())
print(out, n, 'samples', n / rate, 's')
