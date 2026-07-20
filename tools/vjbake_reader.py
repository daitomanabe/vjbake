#!/usr/bin/env python3
"""vjbake-1 リファレンスコンシューマ (AVFoundation 非依存、ffmpeg でデコード)。

VJ ソフト等の独自デコーダ環境を代表して、データ動画がクロスデコーダで
正しく読めることを検証する。また Python から使う際の参照実装を兼ねる。

使い方:
  python3 vjbake_reader.py verify <name>.vjbake.json [<name>.vjbake.mov]
      JSON (ground truth) と動画の全フレーム・全セルを照合して PASS/FAIL
  python3 vjbake_reader.py dump <name>.vjbake.mov --frame N
      1 フレームぶんのデコード値を表示 (消費側実装のデバッグ用)

ライブラリとして:
  from vjbake_reader import VJBakeVideo
  v = VJBakeVideo("track.vjbake.mov")
  cells = v.frame(120)          # 8x128 の 0..1 float
  vol = cells[4][0]             # row4 cell0 = vol (DATA-SPEC.md 参照)

依存: ffmpeg (PATH 上にあること)。pip 不要。
"""

import json
import struct
import subprocess
import sys

COLS, ROWS, CELL = 128, 8, 8
W, H = COLS * CELL, ROWS * CELL

# DATA-SPEC.md §3 の行割り当て
ROW_FFT, ROW_PFFT, ROW_HFFT, ROW_CHROMA = 0, 1, 2, 3
ROW_SCALARS, ROW_SECTION, ROW_CALIB, ROW_SYNC = 4, 5, 6, 7
SCALARS = ["vol", "pvol", "hvol", "harmonic", "percussive", "novelty",
           "attack_env", "pattack_env", "section_env",
           "beat_index", "beat_phase", "bar_phase", "song_phase"]


class VJBakeVideo:
    """データ動画を ffmpeg で gray8 にデコードし、セル値 (0..1) を返す。"""

    def __init__(self, path):
        self.path = path
        proc = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", path,
             "-f", "rawvideo", "-pix_fmt", "gray", "-"],
            stdout=subprocess.PIPE, check=True)
        self.raw = proc.stdout
        self.frames = len(self.raw) // (W * H)

    def frame(self, i):
        """フレーム i の全セル値 → rows[8][128] (0..1 float)"""
        base = i * W * H
        out = []
        for row in range(ROWS):
            y = row * CELL + CELL // 2
            r = []
            for col in range(COLS):
                x = col * CELL + CELL // 2
                r.append(self.raw[base + y * W + x] / 255.0)
            out.append(r)
        return out

    def frame_number(self, i):
        """row7 の 16bit フレーム番号 (LSB first) をデコード"""
        cells = self.frame(i)
        n = 0
        for b in range(16):
            if cells[ROW_SYNC][4 + b] > 0.5:
                n |= 1 << b
        return n


def fail(msg):
    print(f"[reader] FAIL: {msg}")
    sys.exit(1)


def cmd_verify(json_path, mov_path):
    doc = json.load(open(json_path))
    if doc.get("format") != "vjbake-1":
        fail(f"unknown format {doc.get('format')}")
    lanes, frames = doc["lanes"], doc["frames"]
    v = VJBakeVideo(mov_path)
    print(f"[reader] {mov_path}: {v.frames} frames decoded via ffmpeg "
          f"(json expects {frames})")
    if v.frames != frames:
        fail("frame count mismatch")

    tol = 3 / 255.0
    max_err, bit_err = 0.0, 0
    spectra = [("fft", ROW_FFT), ("pfft", ROW_PFFT), ("hfft", ROW_HFFT)]
    for i in range(frames):
        cells = v.frame(i)
        # キャリブレーションランプ (コーデックのレンジずれを最も鋭く検出)
        for c in range(COLS):
            max_err = max(max_err, abs(cells[ROW_CALIB][c] - c / 127.0))
        # スペクトラム 3 行 + chroma
        for lane, row in spectra:
            if lane in lanes:
                for c in range(COLS):
                    max_err = max(max_err, abs(cells[row][c] - lanes[lane][i][c]))
        for c in range(12):
            max_err = max(max_err, abs(cells[ROW_CHROMA][c] - lanes["chroma"][i][c]))
        # スカラー行
        expect = [lanes["vol"][i], lanes["pvol"][i], lanes["hvol"][i],
                  lanes["harmonic"][i], lanes["percussive"][i], lanes["novelty"][i],
                  lanes["attack_env"][i], lanes["pattack_env"][i],
                  lanes["section_env"][i], lanes["beat"][i] / 3.0,
                  lanes["beat_phase"][i], lanes["bar_phase"][i],
                  i / (frames - 1) if frames > 1 else 0]
        for c, e in enumerate(expect):
            max_err = max(max_err, abs(cells[ROW_SCALARS][c] - e))
        # フレーム番号ビット
        if v.frame_number(i) != (i & 0xFFFF):
            bit_err += 1

    ok = max_err <= tol and bit_err == 0
    print(f"[reader] maxCellError={max_err * 255:.1f}/255 (tol 3) "
          f"frameBitErrors={bit_err} -> {'PASS' if ok else 'FAIL'}")
    if not ok:
        # 診断: ランプの端点からレンジずれの種類を推定
        c0 = v.frame(0)[ROW_CALIB]
        print(f"[reader] calibration ramp endpoints: cell0={c0[0]:.3f} (expect 0.000) "
              f"cell127={c0[127]:.3f} (expect 1.000)")
        print("[reader] hint: nonzero cell0 / compressed cell127 = limited/full "
              "range mismatch in the decoder path")
        sys.exit(1)
    print("[reader] cross-decoder verification PASS "
          "(ffmpeg agrees with the JSON ground truth)")


def cmd_dump(mov_path, frame_idx):
    v = VJBakeVideo(mov_path)
    cells = v.frame(frame_idx)
    print(f"frame {frame_idx}/{v.frames} (decoded frame id: {v.frame_number(frame_idx)})")
    for name, val in zip(SCALARS, cells[ROW_SCALARS]):
        print(f"  {name:12s} {val:.3f}")
    print("  chroma      ", " ".join(f"{x:.2f}" for x in cells[ROW_CHROMA][:12]))
    print("  fft[0:16]   ", " ".join(f"{x:.2f}" for x in cells[ROW_FFT][:16]))
    print("  section     ",
          " ".join(f"{(x - 0.5) * 4:+.2f}" for x in cells[ROW_SECTION][:5]),
          f" mag {cells[ROW_SECTION][5] * 4:.2f}")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "verify":
        jp = sys.argv[2]
        mp = sys.argv[3] if len(sys.argv) > 3 else jp.replace(".vjbake.json", ".vjbake.mov")
        cmd_verify(jp, mp)
    elif len(sys.argv) >= 3 and sys.argv[1] == "dump":
        idx = int(sys.argv[sys.argv.index("--frame") + 1]) if "--frame" in sys.argv else 0
        cmd_dump(sys.argv[2], idx)
    else:
        print(__doc__)
        sys.exit(64)
