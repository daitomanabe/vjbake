import Foundation

/// Bake → JSON (レーン主導のカラムナ形式)。
/// 大きなスペクトラム 3 レーンは --no-spectra で省略できる (動画側が持つため)。
enum JSONOut {

    static func windowBeats(_ w: SectionWindow) -> Double {
        switch w {
        case .quarterBeat: return 0.25
        case .halfBeat: return 0.5
        case .oneBeat: return 1.0
        case .twoBeats: return 2.0
        }
    }

    static func write(bake: Bake, to url: URL, videoFile: String?,
                      includeSpectra: Bool) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        var buf = ""
        buf.reserveCapacity(1 << 20)
        func out(_ s: String) {
            buf += s
            if buf.utf8.count > (1 << 20) {
                fh.write(Data(buf.utf8))
                buf = ""
            }
        }
        func flush() {
            fh.write(Data(buf.utf8))
            buf = ""
        }
        func f4(_ v: Float) -> String { String(format: "%.4f", v) }
        func f4(_ v: Double) -> String { String(format: "%.4f", v) }
        func scalarLane(_ name: String, _ a: [Float], last: Bool = false) {
            out("    \"\(name)\": [")
            for (i, v) in a.enumerated() {
                out(i == 0 ? f4(v) : "," + f4(v))
            }
            out(last ? "]\n" : "],\n")
        }
        func vectorLane(_ name: String, _ a: [[Float]], last: Bool = false) {
            out("    \"\(name)\": [\n")
            for (i, row) in a.enumerated() {
                out("      [" + row.map(f4).joined(separator: ",") + "]"
                    + (i == a.count - 1 ? "\n" : ",\n"))
            }
            out(last ? "    ]\n" : "    ],\n")
        }

        let s = bake.settings
        out("{\n")
        out("  \"format\": \"vjbake-1\",\n")
        out("  \"generator\": \"vjbake \(AppInfo.display)\",\n")
        out("  \"spec\": \"DATA-SPEC.md\",\n")
        out("  \"source\": \(jsonString(bake.source)),\n")
        out("  \"sample_rate\": \(Int(bake.sampleRate)),\n")
        out("  \"duration_sec\": \(f4(bake.duration)),\n")
        out("  \"fps\": \(Int(bake.fps)),\n")
        out("  \"frames\": \(bake.frames),\n")
        out("  \"tempo\": {\"bpm\": \(bake.bpm), \"offset_sec\": \(bake.offset), \"quantum\": \(bake.quantum)},\n")
        out("  \"analysis\": {\"fft_size\": \(SpectrumAnalyzer.fftSize), \"bands\": \(SpectrumAnalyzer.bands), "
            + "\"gain\": \(f4(s.gain)), \"fft_curve\": \"\(s.fftCurve.rawValue)\", \"vol_curve\": \"\(s.volCurve.rawValue)\", "
            + "\"attack_preset\": \"\(s.attackPreset)\", \"pattack_preset\": \"\(s.pattackPreset)\", "
            + "\"hpss_preset\": \"\(s.hpssPreset)\", \"section_sensitivity\": \"\(s.sectionSensitivity.rawValue)\", "
            + "\"section_window_beats\": \(windowBeats(s.sectionWindow)), "
            + "\"section_timing\": \"events are stamped exactly on the bar-head frame (offline look-ahead)\"},\n")
        if let v = videoFile {
            out("  \"video\": {\"file\": \(jsonString(v)), \"size_px\": [\(PX.width), \(PX.height)], "
                + "\"grid\": [\(PX.cols), \(PX.rows)], \"cell_px\": \(PX.cell), "
                + "\"codec\": \"prores4444\", \"layout\": \"DATA-SPEC.md section 3\"},\n")
        }

        // イベント
        out("  \"events\": {\n")
        out("    \"beats\": [")
        out(bake.beats.map {
            "{\"frame\":\($0.frame),\"t\":\(f4(bake.time(ofFrame: $0.frame))),\"beat\":\($0.beat),\"bar\":\($0.bar)}"
        }.joined(separator: ","))
        out("],\n")
        out("    \"attacks\": [")
        out(bake.attacks.map {
            "{\"frame\":\($0.frame),\"t\":\(f4(bake.time(ofFrame: $0.frame))),\"strength\":\(f4($0.strength))}"
        }.joined(separator: ","))
        out("],\n")
        out("    \"pattacks\": [")
        out(bake.pattacks.map {
            "{\"frame\":\($0.frame),\"t\":\(f4(bake.time(ofFrame: $0.frame))),\"strength\":\(f4($0.strength))}"
        }.joined(separator: ","))
        out("],\n")
        out("    \"sections\": [")
        out(bake.sections.map {
            "{\"frame\":\($0.frame),\"t\":\(f4(bake.time(ofFrame: $0.frame))),\"bar\":\($0.bar),"
            + "\"magnitude\":\(f4($0.magnitude)),\"deltas\":[" + $0.deltas.map(f4).joined(separator: ",") + "]}"
        }.joined(separator: ","))
        out("]\n")
        out("  },\n")

        // レーン
        out("  \"lanes\": {\n")
        scalarLane("vol", bake.vol)
        scalarLane("pvol", bake.pvol)
        scalarLane("hvol", bake.hvol)
        scalarLane("harmonic", bake.harmonic)
        scalarLane("percussive", bake.percussive)
        scalarLane("novelty", bake.novelty)
        scalarLane("attack_env", bake.attackEnv)
        scalarLane("pattack_env", bake.pattackEnv)
        scalarLane("section_env", bake.sectionEnv)
        scalarLane("beat_phase", bake.beatPhase)
        scalarLane("bar_phase", bake.barPhase)
        out("    \"beat\": [" + bake.beatIndex.map(String.init).joined(separator: ",") + "],\n")
        vectorLane("chroma", bake.chroma, last: !includeSpectra)
        if includeSpectra {
            vectorLane("fft", bake.fft)
            vectorLane("pfft", bake.pfft)
            vectorLane("hfft", bake.hfft, last: true)
        }
        out("  }\n")
        out("}\n")
        flush()
    }

    private static func jsonString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
