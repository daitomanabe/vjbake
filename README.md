# vjbake

**Offline audio analysis → 60 fps JSON + a data video whose pixels VJ software reads.**

`vjbake` runs the [LinkOSC](https://github.com/daitomanabe/link-audio-osc)
analysis chain (identical source code and calibration — FFT bands, HPSS,
onsets, novelty, chroma, sections) over an audio file **offline**, and bakes
the result into two synchronized artifacts:

- **`<name>.vjbake.json`** — ground truth: every lane at analysis-frame rate,
  plus events with exact frame numbers
- **`<name>.vjbake.mov`** — a 1024×64 **data video** (ProRes 4444, one video
  frame per analysis frame): a 128×8 cell grid holding spectra, chroma,
  scalars, envelopes and sync markers as grayscale pixels — for hosts
  (TouchDesigner, Resolume, Notch, …) that read textures more easily than JSON

Because the analysis is offline with look-ahead, **section events (arrangement
changes — e.g. the kick dropping out) are stamped exactly on the bar-head
frame** — no judge-window latency like the realtime version.

**The consumer contract is [`DATA-SPEC.md`](DATA-SPEC.md)** — self-contained
(JSON schema, pixel layout, GLSL sampling, sync rows). Feed it to an AI to
generate a receiver for your VJ environment.

## Install / build

Requires macOS 13+ (Apple Silicon) and a Swift toolchain (Command Line Tools
are enough — no Xcode):

```bash
git clone https://github.com/daitomanabe/vjbake
cd vjbake
swift build -c release
.build/release/vjbake --version
```

Or download the binary from Releases (`xattr -d com.apple.quarantine vjbake`
on first run).

## Usage

```bash
vjbake track.wav --bpm 130
# → track.vjbake.json + track.vjbake.mov (+ automatic read-back verification)

vjbake ./tracks --jobs 4 --summary bake.json      # batch: whole folder in parallel
```

The beat grid is deterministic from the tempo — nothing is beat-tracked.
Tempo per file: `--bpm` (applies to all inputs), or **leading digits in the
filename** (`151_IDM_83357.wav` → 151, accepted range 40–260). Files with
neither are reported as failed and the batch continues.
Input: anything AVFoundation decodes (WAV/AIFF/CAF/MP3/M4A/FLAC/…).

```
--offset <sec>            time of beat 0 / bar 0 (default 0)
--jobs <n>                batch parallelism (default min(4, cores))
--skip-existing           resume: skip files whose outputs are newer than the audio
--summary <path>          machine-readable batch result JSON (per file: ok/error/counts)
--fps <n>                 analysis & video frame rate (default 60)
--gain <x>                input gain before analysis (default 1.0)
--fft-curve / --vol-curve linear|sqrt|log|pow2|pow3
--attack / --pattack      tight|standard|smooth   (onset presets)
--hpss                    fast|standard|deep      (separation presets)
--section-sensitivity     high|medium|low
--section-window          0.25|0.5|1|2 beats      (averaging window; timing stays bar-head exact)
--json / --video <path>   output paths (single input only; --no-json / --no-video to skip)
--no-spectra              omit fft/pfft/hfft arrays from the JSON (video carries them)
--no-verify               skip the video read-back check
--selftest                calibration / beat grid / bar-head stamping / video round-trip
```

Exit code: 0 = everything baked (or skipped), 1 = any failure — script-friendly.
Speed: ≈7× realtime per job on Apple Silicon (release build) — a 5-minute
track bakes in ~45 s; a folder bakes in parallel.

## Headless operation

vjbake is fully headless: no GUI session, window server, or TTY is required
(ProRes encoding works in daemon contexts). Verified with
`nohup vjbake ./tracks --summary s.json </dev/null &`. It runs fine over SSH,
from `launchd`/`cron`, or on a CI/render node; use `--summary` to collect
results programmatically and `--skip-existing` to make re-runs incremental.

## What's in the data

Same signals as LinkOSC's OSC output, one value (or vector) per frame:

| Lane | Meaning |
|---|---|
| `fft` ×128 | full spectrum, linear bands 0→Nyquist, full-scale sine ≈ 1.0 |
| `pfft` / `hfft` ×128 | percussive-only / harmonic-only spectra (HPSS) |
| `vol` `pvol` `hvol` | RMS volumes (full-scale sine → 0.707 pre-curve) |
| `harmonic` `percussive` | HPSS energy pair |
| `novelty` | spectral novelty 0..1 |
| `chroma` ×12 | pitch classes C…B, max-normalized |
| `beat` `beat_phase` `bar_phase` | beat grid (bpm+offset), index + ramps |
| `attack_env` `pattack_env` `section_env` | ready-to-use decay envelopes |
| events | `beats`, `attacks`, `pattacks` (strength), `sections` (bar-exact, magnitude + 5 signed band deltas — negative = element disappeared) |

Every output is verified after writing: the video is decoded back and **all
cells of all frames** are compared against the analysis (tolerance 3/255,
measured max error 1/255, frame-number bits must match exactly). The format is
also **cross-decoder verified**: [`tools/vjbake_reader.py`](tools/vjbake_reader.py)
(a Python + ffmpeg reference consumer, independent of AVFoundation) decodes the
same values to 0.5/255 — so ffmpeg-based hosts (TouchDesigner, Resolume, VLC)
read exactly what Mac-native hosts read.

## Relationship to LinkOSC

[link-audio-osc](https://github.com/daitomanabe/link-audio-osc) is the
**realtime** sibling: Ableton Live → Link Audio → OSC at 60 fps. vjbake is the
**offline** one: audio file → JSON + data video. The analysis sources
(`SpectrumAnalyzer.swift`, `AnalysisKit.swift`) are the same files, so numbers
match between both tools given the same presets. Build a show against vjbake
data, run it live against LinkOSC.

## License

MIT. (Unlike LinkOSC, vjbake does not link the Ableton Link SDK, so no GPL
obligation applies; the shared analysis code is relicensed here by its author.)

---

## 日本語メモ

- **これは何**: 音源ファイルをオフライン解析して、① 60fps の JSON(全レーン +
  正確なフレーム番号付きイベント)と、② VJ ソフトがピクセルとして読む
  **データ動画**(1024×64 ProRes 4444、128×8 セル)を書き出す CLI
- **LinkOSC と同一解析**: ソースファイル自体を共有(FFT 校正・HPSS・onset・
  novelty・chroma・section すべて同じ数値になる)
- **セクションは小節頭ジャスト**: オフラインの先読みで、展開の変化イベントを
  小節頭のフレームに正確に刻印(リアルタイム版のような判定窓遅延なし)
- **ビートグリッドは `--bpm` と `--offset` から決定論的に生成**(自動テンポ検出は
  しない)。DAW 出力の音源なら BPM を入れるだけ。**ファイル名先頭の数字からの
  BPM 自動抽出**にも対応(`151_IDM_83357.wav` → 151)
- **バッチ / ヘッドレス**: フォルダを渡すと中のオーディオを並列で一括ベイク
  (`--jobs`)。`--skip-existing` で中断からの再開、`--summary` で機械可読な
  結果 JSON。GUI セッション/TTY 不要なので SSH・launchd・cron・レンダー
  ノードでそのまま動く(nohup で検証済み)
- **検証内蔵**: 書き出した動画を全フレーム読み戻して全セルを照合(実測誤差
  1/255・フレームずれ 0)。`--selftest` で校正・小節頭刻印・ラウンドトリップを
  一括確認
- **受信側の作り方**: [DATA-SPEC.md](DATA-SPEC.md) を AI に渡せば TouchDesigner /
  Resolume 等の消費側を生成できる(GLSL サンプリング例・同期用の行・
  キャリブレーションランプまで記載)
