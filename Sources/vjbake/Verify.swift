import Foundation
import AVFoundation
import CoreVideo

/// 出力の検証。
/// - roundTrip: 書き出した動画を読み戻し、全フレーム・全セルを期待値
///   (VideoOut.cellValues — 動画を書いたのと同じ関数) と照合する。
///   フレーム番号ビットの完全一致でフレームずれもゼロであることを証明する。
/// - selfTest: 合成音声で校正・ビートグリッド・セクションの小節頭ジャスト刻印を検査。
enum Verify {

    static func roundTrip(bake: Bake, videoURL: URL) -> Bool {
        let asset = AVURLAsset(url: videoURL)
        guard let track = asset.tracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else {
            print("[verify] FAIL: cannot open \(videoURL.path)")
            return false
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(out)
        reader.startReading()

        var i = 0
        var maxErr = 0
        var bitErrors = 0
        var sectionCursor = -1
        var beatCursor = -1

        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let base = CVPixelBufferGetBaseAddress(pb)!
            let stride = CVPixelBufferGetBytesPerRow(pb)
            // BGRA: R はオフセット +2。セル中心を 1 画素サンプル
            func sample(_ col: Int, _ row: Int) -> Int {
                let x = col * PX.cell + PX.cell / 2
                let y = row * PX.cell + PX.cell / 2
                return Int(base.load(fromByteOffset: y * stride + x * 4 + 2, as: UInt8.self))
            }
            if i < bake.frames {
                let cells = VideoOut.cellValues(bake: bake, frame: i,
                                                sectionCursor: &sectionCursor,
                                                beatCursor: &beatCursor)
                for row in 0..<PX.rows {
                    for c in 0..<PX.cols {
                        let expect = Int(min(max(cells[row][c], 0), 1) * 255 + 0.5)
                        let err = abs(expect - sample(c, row))
                        if err > maxErr { maxErr = err }
                    }
                }
                var decoded = 0
                for b in 0..<PX.syncFrameBitsCount
                where sample(PX.syncFrameBitsStart + b, PX.rowSync) > 127 {
                    decoded |= 1 << b
                }
                if decoded != (i & 0xFFFF) { bitErrors += 1 }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            i += 1
        }
        let ok = i == bake.frames && maxErr <= 3 && bitErrors == 0
        print("[verify] frames=\(i)/\(bake.frames) maxCellError=\(maxErr)/255 "
              + "frameBitErrors=\(bitErrors) -> \(ok ? "PASS" : "FAIL")")
        return ok
    }

    // MARK: - selftest

    static func selfTest() -> Bool {
        var ok = true
        func check(_ cond: Bool, _ label: String) {
            print("[selftest] \(cond ? "PASS" : "FAIL"): \(label)")
            if !cond { ok = false }
        }

        // 1) 校正: フルスケール 440Hz 正弦 → 該当バンド ≈1.0, /vol ≈0.707
        do {
            let sr = 48000.0
            let nsec = 3.0
            var sine = [Float](repeating: 0, count: Int(sr * nsec))
            for i in 0..<sine.count {
                sine[i] = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / sr))
            }
            let bake = Offline.analyze(samples: sine, sampleRate: sr, source: "sine",
                                       bpm: 120, offset: 0, fps: 60,
                                       settings: .init(), log: false)
            let peak = bake.fft.dropFirst(10).map { $0.max() ?? 0 }.max() ?? 0
            let vol = bake.vol[100]
            check(bake.frames == 180, "frames == 180 (got \(bake.frames))")
            check(peak > 0.9, String(format: "sine band peak %.3f > 0.9", peak))
            check(abs(vol - 0.707) < 0.06, String(format: "vol %.3f ≈ 0.707", vol))
            // ビートグリッド: 120bpm/3s → beat イベント 6 個、最初は frame 0
            check((5...7).contains(bake.beats.count),
                  "beats \(bake.beats.count) ≈ 6 @120bpm/3s")
            check(bake.beats.first?.frame == 0, "first beat at frame 0")
            // beat イベント間隔 = 0.5s = 30 frames
            if bake.beats.count >= 2 {
                let d = bake.beats[1].frame - bake.beats[0].frame
                check(d == 30, "beat interval \(d) == 30 frames @120bpm")
            }
        }

        // 2) エンベロープ形状
        do {
            let env = Offline.envelope(events: [(10, 1.0)], frames: 20,
                                       decay60: 0.88, fps: 60)
            check(env[9] == 0 && env[10] == 1.0 && abs(env[11] - 0.88) < 1e-4,
                  "envelope attack/decay shape")
        }

        // 3) セクションデルタのピクセルエンコード
        check(PX.encodeDelta(0) == 0.5 && PX.encodeDelta(2) == 1 && PX.encodeDelta(-2) == 0,
              "encodeDelta ±2 -> 0..1, 0 -> 0.5")

        // 3.5) ファイル名からの BPM 抽出 (先頭数字、テンポ範囲 40–260 のみ)
        check(Batch.bpmFromFilename("151_IDM_83357.wav") == 151
              && Batch.bpmFromFilename("072_track.aif") == 72
              && Batch.bpmFromFilename("track.wav") == nil
              && Batch.bpmFromFilename("20260712_mix.wav") == nil,
              "bpmFromFilename (151_IDM->151, 072->72, none/date->nil)")

        // 4) セクションの小節頭ジャスト刻印 (E2E):
        //    120bpm・16 秒。バー 0–3 はキック (90Hz バースト) + 1kHz トーン、
        //    バー 4 以降はトーンのみ → バー 4 の頭 (t=8.0s = frame 480) に
        //    セクションが立ち、sub/perc のデルタが負になるはず
        do {
            let sr = 48000.0
            var s = [Float](repeating: 0, count: Int(sr * 16))
            for i in 0..<s.count {
                s[i] = Float(0.15 * sin(2.0 * Double.pi * 1000.0 * Double(i) / sr))
            }
            // bars 0..3 のみ、サブ帯域中心の強いキック (60Hz、ビートの 60% を占める)
            for beat in 0..<16 {
                let start = Int(Double(beat) * 0.5 * sr)
                let dur = Int(0.3 * sr)
                for k in 0..<dur where start + k < s.count {
                    let t = Double(k) / sr
                    s[start + k] += Float(0.95 * exp(-t * 6)
                        * sin(2.0 * Double.pi * 60.0 * t))
                }
            }
            let bake = Offline.analyze(samples: s, sampleRate: sr, source: "kickdrop",
                                       bpm: 120, offset: 0, fps: 60,
                                       settings: .init(), log: false)
            let hit = bake.sections.first { $0.bar == 4 }
            check(hit != nil, "section fired at bar 4 (sections: "
                  + bake.sections.map { "bar\($0.bar)@f\($0.frame)" }.joined(separator: " ") + ")")
            if let hit {
                check(hit.frame == 480, "section stamped exactly on bar head frame 480 (got \(hit.frame))")
                check(hit.deltas[0] < 0 || hit.deltas[4] < 0,
                      String(format: "kick drop -> negative sub/perc delta (dSub %.2f dPerc %.2f)",
                             hit.deltas[0], hit.deltas[4]))
            }

            // 5) 動画ラウンドトリップ (960 フレーム)
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("vjbake-selftest.mov")
            do {
                try VideoOut.write(bake: bake, to: tmp, log: false)
                check(Verify.roundTrip(bake: bake, videoURL: tmp),
                      "video round-trip (write -> read -> compare all cells)")
                try? FileManager.default.removeItem(at: tmp)
            } catch {
                check(false, "video write: \(error)")
            }
        }

        print(ok ? "[selftest] ALL PASS" : "[selftest] FAILURES")
        return ok
    }
}
