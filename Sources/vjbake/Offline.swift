import Foundation
import AVFoundation

/// 1 曲ぶんの解析結果 (全レーン + イベント)。JSON と動画はここから生成する。
struct Bake {
    // メタ
    var source = ""
    var sampleRate = 48000.0
    var duration = 0.0
    var fps = 60.0
    var frames = 0
    var bpm = 120.0
    var offset = 0.0
    var quantum = 4
    var settings = Settings()

    struct Settings {
        var gain: Float = 1.0
        var fftCurve = ResponseCurve.linear
        var volCurve = ResponseCurve.linear
        var attackPreset = "Standard"
        var pattackPreset = "Standard"
        var hpssPreset = "Standard"
        var sectionSensitivity = SectionSensitivity.medium
        var sectionWindow = SectionWindow.oneBeat
    }

    // ストリームレーン (frames 長)
    var fft: [[Float]] = []
    var pfft: [[Float]] = []
    var hfft: [[Float]] = []
    var chroma: [[Float]] = []
    var vol: [Float] = []
    var pvol: [Float] = []
    var hvol: [Float] = []
    var harmonic: [Float] = []
    var percussive: [Float] = []
    var novelty: [Float] = []
    var beatIndex: [Int] = []
    var beatPhase: [Float] = []
    var barPhase: [Float] = []

    // イベント (フレーム番号で正確に刻印)
    struct Attack { var frame: Int; var strength: Float }
    struct Beat { var frame: Int; var beat: Int; var bar: Int }
    struct Section { var frame: Int; var bar: Int; var magnitude: Float; var deltas: [Float] }
    var attacks: [Attack] = []
    var pattacks: [Attack] = []
    var beats: [Beat] = []
    var sections: [Section] = []

    // イベントから導出した表示用エンベロープ (frames 長、動画とJSONの両方に載せる)
    var attackEnv: [Float] = []
    var pattackEnv: [Float] = []
    var sectionEnv: [Float] = []

    func time(ofFrame f: Int) -> Double { Double(f) / fps }
}

enum OfflineError: Error, CustomStringConvertible {
    case cannotOpen(String)
    case empty
    var description: String {
        switch self {
        case .cannotOpen(let p): return "cannot open audio file: \(p)"
        case .empty: return "audio file contains no samples"
        }
    }
}

enum Offline {

    /// オーディオファイル → モノラル Float 配列 (ファイルのサンプルレートのまま)
    static func loadMono(path: String) throws -> (samples: [Float], sampleRate: Double) {
        let url = URL(fileURLWithPath: path)
        guard let file = try? AVAudioFile(forReading: url) else {
            throw OfflineError.cannotOpen(path)
        }
        let fmt = file.processingFormat
        let total = AVAudioFrameCount(file.length)
        guard total > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total) else {
            throw OfflineError.empty
        }
        try file.read(into: buf)
        guard let ch = buf.floatChannelData else { throw OfflineError.empty }
        let n = Int(buf.frameLength)
        let nch = Int(fmt.channelCount)
        var mono = [Float](repeating: 0, count: n)
        if nch == 1 {
            mono.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: ch[0], count: n) }
        } else {
            let scale = 1.0 / Float(nch)
            for c in 0..<nch {
                let p = ch[c]
                for i in 0..<n { mono[i] += p[i] * scale }
            }
        }
        return (mono, fmt.sampleRate)
    }

    /// メイン解析: LinkOSC のリアルタイムチェーンと同一のフレーム処理を
    /// hop = sampleRate/fps でオフライン実行する。
    /// /section はオフラインの利点として **小節頭のフレームにジャスト**で刻印する
    /// (判定窓ぶん先読みしてから遡って割り当てる)。
    static func analyze(samples: [Float], sampleRate: Double, source: String,
                        bpm: Double, offset: Double, fps: Double,
                        settings: Bake.Settings, log: Bool = true) -> Bake {
        var bake = Bake()
        bake.source = source
        bake.sampleRate = sampleRate
        bake.fps = fps
        bake.bpm = bpm
        bake.offset = offset
        bake.settings = settings
        bake.duration = Double(samples.count) / sampleRate
        let frames = Int(ceil(bake.duration * fps))
        bake.frames = frames

        let analyzer = SpectrumAnalyzer()
        let kit = AnalysisKit()
        let sectionDet = SectionDetector()
        let attackPreset = AttackPreset.named(settings.attackPreset)
        let pattackPreset = AttackPreset.named(settings.pattackPreset)
        let hpssPreset = HPSSPreset.named(settings.hpssPreset)
        let sectionWindowFrames = settings.sectionWindow.frames(tempo: bpm)
        let hop = sampleRate / fps
        let n = SpectrumAnalyzer.fftSize
        var window = [Float](repeating: 0, count: n)

        bake.fft.reserveCapacity(frames)
        bake.pfft.reserveCapacity(frames)
        bake.hfft.reserveCapacity(frames)
        bake.chroma.reserveCapacity(frames)

        var lastBeatIndex = Int.min
        var lastBar = Int.min
        var lastBarHeadFrame = 0
        var beatCounter = -1 // 通し番号 (sync 行のパリティ用に beats へ)

        for i in 0..<frames {
            // リアルタイム版と同じ「その時点までの最新 2048 サンプル」窓
            // (フレーム i の時間スライスの末尾で切る。先頭はゼロ詰め)
            let end = min(Int((Double(i) + 1.0) * hop), samples.count)
            let start = end - n
            if start >= 0 {
                window.withUnsafeMutableBufferPointer { w in
                    samples.withUnsafeBufferPointer { s in
                        w.baseAddress!.update(from: s.baseAddress! + start, count: n)
                    }
                }
            } else {
                let pad = -start
                for k in 0..<pad { window[k] = 0 }
                for k in pad..<n { window[k] = samples[k - pad] }
            }

            let frame = analyzer.analyzeFrame(window, gain: settings.gain)
            let res = kit.process(mags: frame.mags, bandsIn: frame.bands,
                                  sampleRate: sampleRate,
                                  attackPreset: attackPreset,
                                  pattackPreset: pattackPreset,
                                  hpssPreset: hpssPreset,
                                  needs: AnalysisKit.Needs())

            // 応答カーブ (LinkOSC の OSC 出力と同じ整形)
            let c = settings.fftCurve
            bake.fft.append(c == .linear ? frame.bands : c.apply(frame.bands))
            bake.pfft.append(c == .linear ? res.pBands : c.apply(res.pBands))
            bake.hfft.append(c == .linear ? res.hBands : c.apply(res.hBands))
            bake.chroma.append(res.chroma)
            bake.vol.append(settings.volCurve.apply(frame.rms))
            bake.pvol.append(settings.volCurve.apply(res.pVol))
            bake.hvol.append(settings.volCurve.apply(res.hVol))
            bake.harmonic.append(res.harmonic)
            bake.percussive.append(res.percussive)
            bake.novelty.append(res.novelty)

            if let a = res.attack {
                bake.attacks.append(.init(frame: i, strength: a))
            }
            if let a = res.pattack {
                bake.pattacks.append(.init(frame: i, strength: a))
            }

            // ビート/小節 (bpm + offset の等時グリッド)
            let t = Double(i) / fps
            let be = max((t - offset) * bpm / 60.0, 0)
            let beatIdx = Int(be) % bake.quantum
            let bar = Int(be) / bake.quantum
            bake.beatIndex.append(beatIdx)
            bake.beatPhase.append(Float(be.truncatingRemainder(dividingBy: 1)))
            bake.barPhase.append(Float((be / Double(bake.quantum))
                .truncatingRemainder(dividingBy: 1)))
            if beatIdx != lastBeatIndex {
                lastBeatIndex = beatIdx
                beatCounter += 1
                bake.beats.append(.init(frame: i, beat: beatIdx, bar: bar))
            }
            if bar != lastBar {
                if lastBar != Int.min {
                    sectionDet.barHead(collectFrames: sectionWindowFrames)
                }
                lastBar = bar
                lastBarHeadFrame = i
            }

            // セクション判定はリアルタイム版と同一ロジック。発火したら
            // 「判定窓の後」ではなく直前の小節頭フレームに割り当てる。
            if let ch = sectionDet.tick(
                profile: bandProfile(frame.bands, percussive: res.percussive),
                threshold: settings.sectionSensitivity.threshold) {
                bake.sections.append(.init(frame: lastBarHeadFrame,
                                           bar: lastBar,
                                           magnitude: ch.magnitude,
                                           deltas: ch.deltas))
            }

            if log, i % 600 == 0 || i == frames - 1 {
                let pct = Double(i + 1) / Double(frames) * 100
                FileHandle.standardError.write(Data(String(
                    format: "\ranalyze %5.1f%% (%d/%d frames)", pct, i + 1, frames).utf8))
            }
        }
        if log { FileHandle.standardError.write(Data("\n".utf8)) }

        // イベント → 表示用エンベロープ (二次パス。section は小節頭起点なので
        // オンラインでは作れない形になる)
        bake.attackEnv = envelope(events: bake.attacks.map { ($0.frame, min($0.strength / 8, 1)) },
                                  frames: frames, decay60: PX.attackDecay60, fps: fps)
        bake.pattackEnv = envelope(events: bake.pattacks.map { ($0.frame, min($0.strength / 8, 1)) },
                                   frames: frames, decay60: PX.attackDecay60, fps: fps)
        bake.sectionEnv = envelope(events: bake.sections.map { ($0.frame, min($0.magnitude / 4, 1)) },
                                   frames: frames, decay60: PX.sectionDecay60, fps: fps)
        return bake
    }

    /// セクション判定用の帯域プロファイル [sub, low, mid, high, percussive]
    /// (LinkOSC AppModel.bandProfile と同一)
    static func bandProfile(_ b: [Float], percussive: Float) -> [Float] {
        func mean(_ r: Range<Int>) -> Float {
            var s: Float = 0
            for i in r { s += b[i] }
            return s / Float(r.count)
        }
        return [mean(0..<3), mean(3..<9), mean(9..<43), mean(43..<128), percussive]
    }

    /// インパルス列 → 即時アタック + 指数減衰のエンベロープ
    static func envelope(events: [(frame: Int, value: Float)], frames: Int,
                         decay60: Float, fps: Double) -> [Float] {
        var out = [Float](repeating: 0, count: frames)
        let decay = pow(decay60, Float(60.0 / fps))
        var byFrame: [Int: Float] = [:]
        for e in events where e.frame < frames {
            byFrame[e.frame] = max(byFrame[e.frame] ?? 0, e.value)
        }
        var env: Float = 0
        for i in 0..<frames {
            env *= decay
            if let v = byFrame[i] { env = max(env, v) }
            out[i] = env
        }
        return out
    }
}
