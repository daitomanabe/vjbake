import Foundation

/// バッチ処理: 複数ファイル/フォルダの展開、ファイル名からの BPM 抽出、
/// 結果サマリー。ヘッドレス運用 (SSH / launchd / cron) を前提に、
/// 1 ファイルの失敗でバッチ全体は止めない。
enum Batch {

    static let audioExts: Set<String> = ["wav", "aif", "aiff", "caf",
                                         "mp3", "m4a", "aac", "flac"]

    struct FileResult {
        var file: String
        var ok = false
        var skipped = false
        var error: String?
        var bpm: Double = 0
        var frames = 0
        var beats = 0
        var attacks = 0
        var pattacks = 0
        var sections = 0
        var jsonPath: String?
        var videoPath: String?
        var seconds = 0.0
    }

    /// 位置引数を展開: ディレクトリは中のオーディオファイル (拡張子で判定、
    /// 名前順) に展開、ファイルはそのまま。
    static func expandInputs(_ paths: [String]) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for p in paths {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                let items = (try? fm.contentsOfDirectory(atPath: p)) ?? []
                for f in items.sorted()
                where audioExts.contains((f as NSString).pathExtension.lowercased()) {
                    out.append((p as NSString).appendingPathComponent(f))
                }
            } else {
                out.append(p)
            }
        }
        return out
    }

    /// ファイル名先頭の数字を BPM として抽出 (例: "151_IDM_83357.wav" → 151)。
    /// 妥当なテンポ範囲 (40–260) 外は無視する ("20260712_mix.wav" は日付なので nil)。
    static func bpmFromFilename(_ path: String) -> Double? {
        let name = (path as NSString).lastPathComponent
        var digits = ""
        for ch in name {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        guard let v = Double(digits), (40...260).contains(v) else { return nil }
        return v
    }

    /// 機械可読サマリー JSON を書き出す (パイプライン/CI から結果を拾う用)
    static func writeSummary(_ results: [FileResult], to path: String,
                             startedAt: Date) throws {
        func esc(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines: [String] = []
        for r in results {
            var f: [String] = []
            f.append("\"file\": \(esc(r.file))")
            f.append("\"ok\": \(r.ok)")
            f.append("\"skipped\": \(r.skipped)")
            if let e = r.error { f.append("\"error\": \(esc(e))") }
            if r.ok && !r.skipped {
                f.append("\"bpm\": \(r.bpm)")
                f.append("\"frames\": \(r.frames)")
                f.append("\"beats\": \(r.beats)")
                f.append("\"attacks\": \(r.attacks)")
                f.append("\"pattacks\": \(r.pattacks)")
                f.append("\"sections\": \(r.sections)")
                f.append("\"seconds\": \(String(format: "%.2f", r.seconds))")
            }
            if let p = r.jsonPath { f.append("\"json\": \(esc(p))") }
            if let p = r.videoPath { f.append("\"video\": \(esc(p))") }
            lines.append("    {" + f.joined(separator: ", ") + "}")
        }
        let okCount = results.filter { $0.ok }.count
        let doc = """
        {
          "generator": "vjbake \(AppInfo.version)",
          "total": \(results.count),
          "ok": \(okCount),
          "failed": \(results.count - okCount),
          "skipped": \(results.filter { $0.skipped }.count),
          "wall_seconds": \(String(format: "%.2f", Date().timeIntervalSince(startedAt))),
          "results": [
        \(lines.joined(separator: ",\n"))
          ]
        }
        """
        try doc.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
