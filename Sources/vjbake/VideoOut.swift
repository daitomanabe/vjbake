import Foundation
import AVFoundation
import CoreVideo

/// Bake → データ動画 (ProRes 4444 .mov、レイアウトは PixelLayout / DATA-SPEC.md)。
/// 値はグレースケール (R=G=B)。VJ ソフトはセル中心を 1 画素サンプルして使う。
enum VideoOut {

    /// フレーム i のセル値 (rows×cols) を計算する。Verify も同じ関数を使うことで
    /// 「書いたものと照合する」のではなく「仕様どおりか」を照合する。
    static func cellValues(bake: Bake, frame i: Int,
                           sectionCursor: inout Int, beatCursor: inout Int) -> [[Float]] {
        var cells = [[Float]](repeating: [Float](repeating: 0, count: PX.cols),
                              count: PX.rows)
        // スペクトラム / クロマ
        for c in 0..<PX.cols {
            cells[PX.rowFFT][c] = bake.fft[i][c]
            cells[PX.rowPFFT][c] = bake.pfft[i][c]
            cells[PX.rowHFFT][c] = bake.hfft[i][c]
        }
        for c in 0..<12 { cells[PX.rowChroma][c] = bake.chroma[i][c] }

        // スカラー行
        var sc = cells[PX.rowScalars]
        sc[PX.Scalar.vol.rawValue] = bake.vol[i]
        sc[PX.Scalar.pvol.rawValue] = bake.pvol[i]
        sc[PX.Scalar.hvol.rawValue] = bake.hvol[i]
        sc[PX.Scalar.harmonic.rawValue] = bake.harmonic[i]
        sc[PX.Scalar.percussive.rawValue] = bake.percussive[i]
        sc[PX.Scalar.novelty.rawValue] = bake.novelty[i]
        sc[PX.Scalar.attackEnv.rawValue] = bake.attackEnv[i]
        sc[PX.Scalar.pattackEnv.rawValue] = bake.pattackEnv[i]
        sc[PX.Scalar.sectionEnv.rawValue] = bake.sectionEnv[i]
        sc[PX.Scalar.beatIndex.rawValue] = Float(bake.beatIndex[i]) / 3.0
        sc[PX.Scalar.beatPhase.rawValue] = bake.beatPhase[i]
        sc[PX.Scalar.barPhase.rawValue] = bake.barPhase[i]
        sc[PX.Scalar.songPhase.rawValue] = bake.frames > 1
            ? Float(i) / Float(bake.frames - 1) : 0
        cells[PX.rowScalars] = sc

        // セクション行: 直近 (frame ≤ i) のイベント値を保持。イベント前は中立
        while sectionCursor + 1 < bake.sections.count,
              bake.sections[sectionCursor + 1].frame <= i {
            sectionCursor += 1
        }
        var sec = cells[PX.rowSection]
        if sectionCursor >= 0, sectionCursor < bake.sections.count,
           bake.sections[sectionCursor].frame <= i {
            let s = bake.sections[sectionCursor]
            for d in 0..<5 { sec[d] = PX.encodeDelta(s.deltas[d]) }
            sec[5] = min(s.magnitude / 4, 1)
        } else {
            for d in 0..<5 { sec[d] = 0.5 }
            sec[5] = 0
        }
        cells[PX.rowSection] = sec

        // キャリブレーションランプ (固定)
        for c in 0..<PX.cols {
            cells[PX.rowCalib][c] = Float(c) / Float(PX.cols - 1)
        }

        // 同期行
        while beatCursor + 1 < bake.beats.count,
              bake.beats[beatCursor + 1].frame <= i {
            beatCursor += 1
        }
        var sync = cells[PX.rowSync]
        sync[PX.syncFrameParity] = Float(i % 2)
        sync[PX.syncBeatParity] = Float(max(beatCursor, 0) % 2)
        let t = Double(i) / bake.fps
        let bar = Int(max((t - bake.offset) * bake.bpm / 60.0, 0)) / bake.quantum
        sync[PX.syncBarParity] = Float(bar % 2)
        for b in 0..<PX.syncFrameBitsCount {
            sync[PX.syncFrameBitsStart + b] = Float((i >> b) & 1)
        }
        sync[PX.syncWhite] = 1
        sync[PX.syncBlack] = 0
        cells[PX.rowSync] = sync
        return cells
    }

    static func write(bake: Bake, to url: URL, log: Bool = true) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.proRes4444,
            AVVideoWidthKey: PX.width,
            AVVideoHeightKey: PX.height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: PX.width,
                kCVPixelBufferHeightKey as String: PX.height,
            ])
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "vjbake", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let fpsI = Int32(bake.fps.rounded())
        var sectionCursor = -1
        var beatCursor = -1
        var line = [UInt8](repeating: 0, count: PX.width * 4)

        for i in 0..<bake.frames {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard let pool = adaptor.pixelBufferPool else {
                throw NSError(domain: "vjbake", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "no pixel buffer pool"])
            }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buf = pb else {
                throw NSError(domain: "vjbake", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "pixel buffer alloc failed"])
            }
            let cells = cellValues(bake: bake, frame: i,
                                   sectionCursor: &sectionCursor, beatCursor: &beatCursor)

            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!
            let stride = CVPixelBufferGetBytesPerRow(buf)
            for row in 0..<PX.rows {
                // セル行 → 1 ラインぶんの BGRA を作り、8 ライン複製
                for c in 0..<PX.cols {
                    let v = UInt8(min(max(cells[row][c], 0), 1) * 255 + 0.5)
                    for px in 0..<PX.cell {
                        let x = (c * PX.cell + px) * 4
                        line[x] = v; line[x + 1] = v; line[x + 2] = v; line[x + 3] = 255
                    }
                }
                line.withUnsafeBytes { src in
                    for py in 0..<PX.cell {
                        let dst = base.advanced(by: (row * PX.cell + py) * stride)
                        dst.copyMemory(from: src.baseAddress!, byteCount: PX.width * 4)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])

            let t = CMTime(value: CMTimeValue(i), timescale: fpsI)
            if !adaptor.append(buf, withPresentationTime: t) {
                throw writer.error ?? NSError(domain: "vjbake", code: 4)
            }
            if log, i % 600 == 0 || i == bake.frames - 1 {
                let pct = Double(i + 1) / Double(bake.frames) * 100
                FileHandle.standardError.write(Data(String(
                    format: "\rvideo   %5.1f%% (%d/%d frames)", pct, i + 1, bake.frames).utf8))
            }
        }
        if log { FileHandle.standardError.write(Data("\n".utf8)) }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "vjbake", code: 5)
        }
    }
}
