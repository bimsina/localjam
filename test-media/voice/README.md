# Voice test media

Fixtures for voice messages and Talk (PROTOCOL.md §6.8–§6.9): used by
`apps/localjam_cli/test/voice_*_test.dart` and the E2E plan in
`docs/design/VOICE.md`. No recorded or synthesized voice: the "speech" is
speech-like synthetic audio from `synth.py` (a harmonic source with a
wandering pitch, moving vowel formants, syllables, pauses and a little
fricative noise), encoded with `afconvert` on a Mac on 2026-12-13. Total about 520 KB.

| File | What | Size | Expected host answer |
|---|---|---|---|
| `voice.m4a` | AAC-LC in M4A, mono, 24 kHz, 32 kb/s, 3.4 s of synthetic speech (seed 2) | 16,818 B | posted, `Voice message (0:03)` |
| `voice2.m4a` | the same encoding, 3.0 s (seed 3) | 15,363 B | posted, `Voice message (0:03)` |
| `voice16k.wav` | 16 kHz mono 16-bit PCM WAV, 6.28 s (seed 4). Carries Apple's `FLLR` padding chunk before `data`. | 205,056 B | the `--talk` source |
| `too-long.m4a` | AAC-LC in M4A, mono, 16 kHz, 16 kb/s, 2:14 (seed 5) | 279,834 B | refused `413` (over 2 min) |
| `not-audio.m4a` | one line of plain text with an `.m4a` name | 87 B | refused `400` (first box is not `ftyp`) |

How each was made (`afconvert`'s `-r` is resampler quality, not the rate:
the rate goes after `@` in `-d`):

```sh
python3 synth.py v1.wav 24000 3.4 2
afconvert -f m4af -d aac@24000 -b 32000 -c 1 v1.wav voice.m4a

python3 synth.py v2.wav 24000 3.0 3
afconvert -f m4af -d aac@24000 -b 32000 -c 1 v2.wav voice2.m4a

python3 synth.py talk.wav 22050 6.28 4
afconvert -f WAVE -d LEI16@16000 -c 1 talk.wav voice16k.wav

python3 synth.py long.wav 16000 134 5
afconvert -f m4af -d aac@16000 -b 16000 -c 1 long.wav too-long.m4a

printf 'This is plain text, not audio. LocalJam hosts must refuse it as a voice message (400).\n' > not-audio.m4a

# packages/localjam_core/test/fixtures/hello.m4a:
python3 synth.py hello.wav 22050 --samples 15800 1
afconvert -f m4af -d aac -b 32000 hello.wav hello.m4a
```

`synth.py` needs NumPy.

The host reads a recording's length from its `mdhd`, which counts the
encoder's priming and padding, so a clip can read a little longer than
`afinfo` says (VOICE.md *Deviations*, A1).

**Long holds** (the 60 s Talk limit) need no 70 s WAV here (it would be
2.2 MB): `localjam join --talk voice16k.wav --talk-for 70` loops the file
to 70 s. To make a real one anyway:
`afconvert -f WAVE -d LEI16@16000 -c 1 long.aiff talk70.wav`, then cut it
to 70 s in any editor.
