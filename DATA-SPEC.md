# vjbake — Data Format Specification

**Audience: AI assistants and developers implementing a consumer** (TouchDesigner,
Resolume, Notch, Max/Jitter, openFrameworks, Unity, a browser, …). This document
is self-contained; no knowledge of the vjbake source code is required.

- Format id: **`vjbake-1`** (in the JSON `format` field)
- Spec revision: 1 (unchanged since vjbake v0.1.0)
- Producer: `vjbake` (macOS CLI) — offline audio analysis at a fixed frame rate
  (default 60 fps), same analysis chain and calibration as
  [LinkOSC](https://github.com/daitomanabe/link-audio-osc) (its realtime OSC sibling)

One bake produces two artifacts describing the **same frames**:

| File | Role |
|---|---|
| `<name>.vjbake.json` | **Ground truth.** Float precision, all lanes + exact event frames |
| `<name>.vjbake.mov` | **Data video.** One video frame per analysis frame; values encoded as pixels for hosts that read textures more easily than JSON (ProRes 4444, 1024×64) |

Consume whichever is easier in your host — or both (JSON for events, video for
per-frame streams).

---

## 1. Frame model

- Fixed rate: `fps` (default **60**), `frames = ceil(duration × fps)`.
- Frame `i` covers time `[i/fps, (i+1)/fps)` and its analysis window is the
  2048 samples ending at `(i+1)/fps` (i.e. the audio *during* that frame).
- The beat grid is deterministic: `bpm`, `offset_sec` (time of beat 0), quantum
  4 (4/4). It is **not** beat-tracked from audio; supply the right BPM.
- To look up data at playback time `t`: `frame = clamp(floor(t × fps), 0, frames-1)`.

### Section events are bar-head exact

Unlike the realtime sibling (which must wait for a judge window after the bar
head before it can fire), vjbake analyzes offline with look-ahead: each
`/section`-style event is **stamped exactly on the bar-head frame** where the
arrangement changed. Note the detector compares against a rolling 4-bar
baseline, so one large change may be followed by echo firings on the next
bar or two (same behavior as LinkOSC); debounce by `magnitude` or by minimum
bar distance if you only want the first.

## 2. JSON format

Top-level object:

```jsonc
{
  "format": "vjbake-1",
  "generator": "vjbake v0.1.0",
  "source": "track.wav",
  "sample_rate": 48000,
  "duration_sec": 213.4021,
  "fps": 60,
  "frames": 12805,
  "tempo": { "bpm": 130.0, "offset_sec": 0.0, "quantum": 4 },
  "analysis": { /* presets & curves used — see §4 */ },
  "video": { "file": "track.vjbake.mov", "size_px": [1024, 64],
             "grid": [128, 8], "cell_px": 8, "codec": "prores4444",
             "layout": "DATA-SPEC.md section 3" },
  "events": {
    "beats":    [ { "frame": 0, "t": 0.0, "beat": 0, "bar": 0 }, … ],
    "attacks":  [ { "frame": 14, "t": 0.2333, "strength": 2.087 }, … ],
    "pattacks": [ …same shape… ],
    "sections": [ { "frame": 480, "t": 8.0, "bar": 4,
                    "magnitude": 1.31, "deltas": [-0.31,-0.02,0.01,0.00,-0.12] }, … ]
  },
  "lanes": {
    "vol": [f × frames], "pvol": […], "hvol": […],
    "harmonic": […], "percussive": […], "novelty": […],
    "attack_env": […], "pattack_env": […], "section_env": […],
    "beat_phase": […], "bar_phase": […],
    "beat": [int × frames],            // 0..3
    "chroma": [[f × 12] × frames],
    "fft":  [[f × 128] × frames],      // omitted with --no-spectra
    "pfft": [[f × 128] × frames],
    "hfft": [[f × 128] × frames]
  }
}
```

- Lanes are **column-major** (one array per signal, indexed by frame).
- All floats are 0..1 unless noted; 4 decimal places.
- `events.*[].frame` is exact; `t = frame / fps`.
- `strength` (attacks): ~1..8. `magnitude` (sections): ~0..4.
  `deltas` = `[dSub, dLow, dMid, dHigh, dPerc]`, signed;
  **negative = that element disappeared** at this bar (kick drop → negative
  dSub/dPerc). Band ranges at 48 kHz: sub ≈ 0–560 Hz, low ≈ 560 Hz–1.7 kHz,
  mid ≈ 1.7–8 kHz, high ≈ 8 kHz+.
- `*_env` lanes are ready-to-use display envelopes derived from the events:
  instant attack to `strength/8` (or `magnitude/4`), exponential decay
  (attack: ×0.88 per frame @60 fps; section: ×0.94).
- A missing spectra lane means it was omitted (`--no-spectra`), not silence.

## 3. Data video (pixel layout)

Container: `.mov`, **ProRes 4444**, 1024×64 px, `fps` frames/s, one video frame
per analysis frame. Values are grayscale (R=G=B, alpha 255): `byte = round(v × 255)`.

The image is a **128 × 8 cell grid, each cell 8×8 px**. Sample the **cell
center**: pixel `(col·8+4, row·8+4)`. Read-back accuracy is verified at encode
time: max error ≤ 3/255 (measured 1/255), zero frame misalignment.

**Color range**: the stream is tagged **limited (tv) range** YUV internally —
this is correct and portable *as long as you read decoded RGB/gray through a
standard decode path* (AVFoundation, ffmpeg/libav — used by TouchDesigner,
Resolume, VLC — all agree; cross-decoder verified to 0.5/255). Do **not**
sample raw luma bytes without range conversion. If your pipeline is exotic,
LUT-correct against the row-6 calibration ramp — that is what it is for.

A reference consumer ships in the repo:
[`tools/vjbake_reader.py`](tools/vjbake_reader.py) (Python + ffmpeg, no other
deps) — `verify` cross-checks a video against its JSON; `dump --frame N`
prints decoded cells; the `VJBakeVideo` class is a copy-paste starting point.

Rows (row 0 = **top** of the image):

| Row | Content | Cells |
|---|---|---|
| 0 | `fft` — full spectrum, 128 linear bands 0→Nyquist | 0–127 |
| 1 | `pfft` — percussive-only spectrum (HPSS) | 0–127 |
| 2 | `hfft` — harmonic-only spectrum (HPSS) | 0–127 |
| 3 | `chroma` — pitch classes C…B | 0–11 (rest 0) |
| 4 | scalars (table below) | 0–12 |
| 5 | latest section: `deltas` ×5 encoded `v = d/4 + 0.5` (0.5 = no change), cell 5 = `magnitude/4`. Holds until the next section event | 0–5 |
| 6 | calibration ramp: cell *c* = `c/127`, constant every frame — build a LUT from it to undo any codec/level shift | 0–127 |
| 7 | sync (table below) | — |

Row 4 scalar cells:

| Cell | Value |
|---|---|
| 0–5 | `vol, pvol, hvol, harmonic, percussive, novelty` |
| 6–8 | `attack_env, pattack_env, section_env` |
| 9 | `beat/3` → decode `beat = round(v × 3)` (0,⅓,⅔,1) |
| 10 | `beat_phase` 0..1 ramp within the beat |
| 11 | `bar_phase` 0..1 ramp within the bar |
| 12 | `song_phase` 0..1 over the whole file |

Row 7 sync cells:

| Cell | Value |
|---|---|
| 0 | frame parity (`frame % 2`) — blinks every frame; a frozen player is instantly visible |
| 1 | beat parity (beat counter % 2) |
| 2 | bar parity (bar % 2) |
| 4–19 | frame number, 16 bits LSB-first (bit = cell > 0.5). Exact frame id / drift detection |
| 24 | constant 1.0 (white reference) |
| 25 | constant 0.0 (black reference) |

### Sampling (GLSL example — TouchDesigner GLSL TOP, ISF, etc.)

```glsl
uniform sampler2D data; // the vjbake video

// GL convention: v=0 at the BOTTOM of the texture; layout rows count from the top.
vec2 cellUV(int col, int row) {
    return vec2((float(col) + 0.5) / 128.0,
                1.0 - (float(row) + 0.5) / 8.0);
}
float cell(int col, int row) { return texture(data, cellUV(col, row)).r; }

float band(int b)   { return cell(b, 0); }            // fft band 0..127
float pband(int b)  { return cell(b, 1); }
float vol()         { return cell(0, 4); }
float attackEnv()   { return cell(6, 4); }
float beatPhase()   { return cell(10, 4); }
float sectionDelta(int d) { return (cell(d, 5) - 0.5) * 4.0; } // signed
```

If your host flips textures (v=0 at top), drop the `1.0 -`.

### Playback & sync

- Play the data video **frame-locked** alongside the music (both start at 0;
  the video has exactly `frames` frames at `fps`). In TouchDesigner: Movie File
  In TOP with *Play Mode = Specify Index*, index = `floor(t × fps)` — sample
  accuracy guaranteed. Free-running playback also works; use row 7 to detect drift.
- Prefer the JSON events for triggers (exact frames); prefer the video for
  continuous per-frame streams (no parsing, GPU-ready).

## 4. Analysis semantics (identical to LinkOSC)

The chain is the LinkOSC realtime chain run offline (same source code, same
calibration): 2048-pt FFT (Hann) → 128 linear bands (each = max of 8 bins,
full-scale sine ≈ 1.0), RMS `vol` (full-scale sine → 0.707 pre-curve),
median-filtering **HPSS** (harmonic/percussive separation, Wiener masks),
spectral-flux **onsets** with adaptive threshold (attack = full band,
pattack = percussive spectrum only), **novelty** (cosine distance of ~133 ms
mean spectra), **chroma** (55 Hz–8 kHz folded to 12 classes, max-normalized
per frame), **section** (bar-head band-profile change vs a rolling 4-bar
baseline; fires on overall change or a strong single-band change).

The `analysis` JSON block records what was applied — treat lane values as
display-ready (gain and response curves already applied):

```jsonc
"analysis": {
  "fft_size": 2048, "bands": 128, "gain": 1.0,
  "fft_curve": "linear",           // linear|sqrt|log|pow2|pow3
  "vol_curve": "linear",
  "attack_preset": "Standard",     // Tight|Standard|Smooth
  "pattack_preset": "Standard",
  "hpss_preset": "Standard",       // Fast|Standard|Deep
  "section_sensitivity": "medium", // high|medium|low = 0.25/0.4/0.6
  "section_window_beats": 1,       // averaging window (robustness); timing is still bar-head exact
  "section_timing": "events are stamped exactly on the bar-head frame (offline look-ahead)"
}
```

## 5. Consumer checklist

1. Read `fps` / `frames` / `tempo` from the JSON — never hardcode.
2. Index lanes by `floor(t × fps)`, clamped.
3. Fire triggers from `events` (exact frames); or use the `*_env` lanes /
   row-4 envelope cells if you just want flashes.
4. Video: sample cell centers only; optionally LUT-correct via row 6 and
   verify sync via row 7.
5. Missing lane = disabled at bake time, not zero.

## 6. Prompt template (paste when asking an AI to build a consumer)

> Implement a consumer for the vjbake-1 format described in DATA-SPEC.md.
> Host: <TouchDesigner/Resolume/oF/…>. Inputs: <name>.vjbake.json and/or
> <name>.vjbake.mov played frame-locked with the music at the JSON `fps`.
> Requirements: index lanes by floor(t*fps); fire callbacks from events
> (sections are exact bar heads); sample video cells at centers
> (col*8+4, row*8+4 of 1024x64, row 0 = top); never hardcode fps/frames/bpm.
