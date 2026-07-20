import Foundation

// vjbake — オフライン解析 → 60fps JSON + データ動画 (VJ ソフトがピクセルとして読む)
// 解析チェーンは LinkOSC (github.com/daitomanabe/link-audio-osc) と同一。
// 完全ヘッドレス (GUI セッション不要): SSH / launchd / cron から実行できる。

let usage = """
vjbake \(AppInfo.display) — bake audio analysis into 60fps JSON + a data video for VJ software

USAGE:
  vjbake <audio file | folder> ... [options]     one file, many files, or folders (batch)
  vjbake --selftest | --version

TEMPO (per file):
  --bpm <n>                tempo for ALL inputs. Without it, each file's tempo is
                           taken from leading digits in its name ("151_IDM.wav" -> 151,
                           accepted range 40-260); files with neither are reported
                           as failed and the batch continues
  --offset <sec>           time of beat 0 / bar 0 (default 0, applies to all)

BATCH:
  --jobs <n>               parallel workers (default: min(4, cores))
  --skip-existing          skip files whose .vjbake.json/.mov already exist and are
                           newer than the audio (resume an interrupted batch)
  --summary <path>         write a machine-readable batch summary JSON

ANALYSIS (defaults match LinkOSC):
  --fps <n>                frames per second, integer (default 60)
  --gain <x>               input gain before analysis (default 1.0)
  --fft-curve / --vol-curve   linear|sqrt|log|pow2|pow3
  --attack / --pattack     tight|standard|smooth
  --hpss                   fast|standard|deep
  --section-sensitivity    high|medium|low
  --section-window         0.25|0.5|1|2 beats

OUTPUT:
  --json / --video <path>  output paths (single input only; default <input>.vjbake.*)
  --no-json / --no-video   skip an output
  --no-spectra             omit fft/pfft/hfft arrays from JSON (video carries them)
  --no-verify              skip the video read-back verification

EXIT CODE: 0 = all inputs baked (or skipped), 1 = any failure.
/section events are stamped exactly on the bar-head frame (offline look-ahead).
"""

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n\n\(usage)\n".utf8))
    exit(64)
}

let args = CommandLine.arguments
if args.contains("--version") {
    print("vjbake \(AppInfo.display)")
    exit(0)
}
if args.contains("--selftest") {
    exit(Verify.selfTest() ? 0 : 1)
}
if args.count < 2 || args.contains("--help") || args.contains("-h") {
    print(usage)
    exit(args.count < 2 ? 64 : 0)
}

// --- 引数パース ---
let boolFlags: Set<String> = ["--no-json", "--no-video", "--no-verify",
                              "--no-spectra", "--skip-existing"]
var opts: [String: String] = [:]
var positional: [String] = []
var argIdx = 1
while argIdx < args.count {
    let a = args[argIdx]
    if a.hasPrefix("--") {
        if boolFlags.contains(a) {
            opts[a] = "1"
            argIdx += 1
        } else if argIdx + 1 < args.count {
            opts[a] = args[argIdx + 1]
            argIdx += 2
        } else {
            die("missing value for \(a)")
        }
    } else {
        positional.append(a)
        argIdx += 1
    }
}

let inputs = Batch.expandInputs(positional)
guard !inputs.isEmpty else { die("no input files (folders may not contain audio)") }

let flagBPM: Double? = opts["--bpm"].map {
    guard let v = Double($0), v > 0 else { die("--bpm: invalid value") }
    return v
}
let offset = Double(opts["--offset"] ?? "0") ?? 0
let fps = Double(Int(opts["--fps"] ?? "60") ?? 60)
guard fps > 0, fps <= 120 else { die("--fps must be an integer 1...120") }
let jobs = max(1, Int(opts["--jobs"] ?? "")
    ?? min(4, ProcessInfo.processInfo.activeProcessorCount))
let skipExisting = opts["--skip-existing"] != nil

func curve(_ key: String) -> ResponseCurve {
    guard let v = opts[key] else { return .linear }
    guard let c = ResponseCurve(rawValue: v.lowercased()) else {
        die("\(key): unknown curve '\(v)'")
    }
    return c
}
func presetName(_ key: String, allowed: [String]) -> String {
    guard let v = opts[key]?.lowercased() else { return "Standard" }
    guard allowed.contains(v) else {
        die("\(key): must be one of \(allowed.joined(separator: "|"))")
    }
    return v.prefix(1).uppercased() + v.dropFirst()
}

var settings = Bake.Settings()
settings.gain = Float(Double(opts["--gain"] ?? "1") ?? 1)
settings.fftCurve = curve("--fft-curve")
settings.volCurve = curve("--vol-curve")
settings.attackPreset = presetName("--attack", allowed: ["tight", "standard", "smooth"])
settings.pattackPreset = presetName("--pattack", allowed: ["tight", "standard", "smooth"])
settings.hpssPreset = presetName("--hpss", allowed: ["fast", "standard", "deep"])
if let v = opts["--section-sensitivity"] {
    guard let s = SectionSensitivity(rawValue: v.lowercased()) else {
        die("--section-sensitivity: high|medium|low")
    }
    settings.sectionSensitivity = s
}
if let v = opts["--section-window"] {
    switch v {
    case "0.25": settings.sectionWindow = .quarterBeat
    case "0.5": settings.sectionWindow = .halfBeat
    case "1": settings.sectionWindow = .oneBeat
    case "2": settings.sectionWindow = .twoBeats
    default: die("--section-window: 0.25|0.5|1|2")
    }
}

let wantJSON = opts["--no-json"] == nil
let wantVideo = opts["--no-video"] == nil
let wantVerify = opts["--no-verify"] == nil && wantVideo
let includeSpectra = opts["--no-spectra"] == nil
if inputs.count > 1, opts["--json"] != nil || opts["--video"] != nil {
    die("--json/--video paths are only valid with a single input")
}

@Sendable func fileSize(_ path: String) -> String {
    let attrs = try? FileManager.default.attributesOfItem(atPath: path)
    let b = (attrs?[.size] as? Int) ?? 0
    return b > 1 << 20 ? String(format: "%.1f MB", Double(b) / 1048576)
                       : String(format: "%d KB", b / 1024)
}

/// 1 ファイルを処理する (バッチのワーカーからも単発モードからも呼ばれる)
func bakeOne(_ input: String, liveLog: Bool) -> Batch.FileResult {
    let name = (input as NSString).lastPathComponent
    var r = Batch.FileResult(file: name)
    let t0 = Date()

    guard let bpm = flagBPM ?? Batch.bpmFromFilename(input) else {
        r.error = "no --bpm and no leading BPM digits in filename"
        return r
    }
    r.bpm = bpm

    let stem = (input as NSString).deletingPathExtension
    let jsonPath = opts["--json"] ?? stem + ".vjbake.json"
    let videoPath = opts["--video"] ?? stem + ".vjbake.mov"

    if skipExisting {
        let fm = FileManager.default
        func mtime(_ p: String) -> Date? {
            (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date
        }
        if let src = mtime(input),
           (!wantJSON || (mtime(jsonPath) ?? .distantPast) > src),
           (!wantVideo || (mtime(videoPath) ?? .distantPast) > src) {
            r.ok = true
            r.skipped = true
            r.jsonPath = wantJSON ? jsonPath : nil
            r.videoPath = wantVideo ? videoPath : nil
            return r
        }
    }

    do {
        let (samples, sr) = try Offline.loadMono(path: input)
        if liveLog {
            print(String(format: "input: %@ (%.1fs @ %.0f Hz) bpm=%g offset=%gs fps=%.0f",
                         name, Double(samples.count) / sr, sr, bpm, offset, fps))
        }
        let bake = Offline.analyze(samples: samples, sampleRate: sr, source: name,
                                   bpm: bpm, offset: offset, fps: fps,
                                   settings: settings, log: liveLog)
        r.frames = bake.frames
        r.beats = bake.beats.count
        r.attacks = bake.attacks.count
        r.pattacks = bake.pattacks.count
        r.sections = bake.sections.count
        if wantJSON {
            try JSONOut.write(bake: bake, to: URL(fileURLWithPath: jsonPath),
                              videoFile: wantVideo ? (videoPath as NSString).lastPathComponent : nil,
                              includeSpectra: includeSpectra)
            r.jsonPath = jsonPath
        }
        if wantVideo {
            try VideoOut.write(bake: bake, to: URL(fileURLWithPath: videoPath),
                               log: liveLog)
            r.videoPath = videoPath
        }
        if wantVerify {
            guard Verify.roundTrip(bake: bake, videoURL: URL(fileURLWithPath: videoPath)) else {
                r.error = "video verification failed"
                return r
            }
        }
        r.ok = true
        r.seconds = Date().timeIntervalSince(t0)
        if liveLog {
            print("analysis: \(bake.frames) frames · beats \(r.beats) · attacks \(r.attacks) · "
                  + "pattacks \(r.pattacks) · sections \(r.sections)"
                  + (bake.sections.isEmpty ? ""
                     : " (bars " + bake.sections.map { String($0.bar) }.joined(separator: ",") + ")"))
            if let p = r.jsonPath { print("json:  \(p) (\(fileSize(p)))") }
            if let p = r.videoPath { print("video: \(p) (\(fileSize(p)))") }
            print(String(format: "done in %.1fs", r.seconds))
        }
    } catch {
        r.error = "\(error)"
    }
    return r
}

// --- 実行 ---
let startedAt = Date()

if inputs.count == 1 {
    let r = bakeOne(inputs[0], liveLog: true)
    if let e = r.error {
        FileHandle.standardError.write(Data("error: \(r.file): \(e)\n".utf8))
    }
    if r.skipped { print("skipped (outputs up to date): \(r.file)") }
    if let path = opts["--summary"] {
        try? Batch.writeSummary([r], to: path, startedAt: startedAt)
    }
    exit(r.ok ? 0 : 1)
}

// バッチ: 並列ワーカーで処理、出力は完了順に 1 行ずつ
print("batch: \(inputs.count) files, \(jobs) parallel jobs"
      + (flagBPM.map { ", bpm \($0)" } ?? ", bpm from filenames"))
let queue = OperationQueue()
queue.maxConcurrentOperationCount = jobs
var results = [Batch.FileResult?](repeating: nil, count: inputs.count)
let lock = NSLock()
var completed = 0

for (idx, path) in inputs.enumerated() {
    queue.addOperation {
        let r = bakeOne(path, liveLog: false)
        lock.lock()
        results[idx] = r
        completed += 1
        let tag = "[\(completed)/\(inputs.count)]"
        if r.skipped {
            print("\(tag) \(r.file) → skipped (up to date)")
        } else if r.ok {
            print("\(tag) \(r.file) → ok  bpm \(String(format: "%g", r.bpm)) · "
                  + "\(r.frames)f · beats \(r.beats) · attacks \(r.attacks) · "
                  + "sections \(r.sections) · \(String(format: "%.1fs", r.seconds))")
        } else {
            print("\(tag) \(r.file) → FAIL: \(r.error ?? "?")")
        }
        lock.unlock()
    }
}
queue.waitUntilAllOperationsAreFinished()

let final = results.compactMap { $0 }
let okCount = final.filter { $0.ok }.count
let failed = final.filter { !$0.ok }
print(String(format: "batch done: %d ok (%d skipped), %d failed, %.1fs",
             okCount, final.filter { $0.skipped }.count, failed.count,
             Date().timeIntervalSince(startedAt)))
for f in failed { print("  FAIL \(f.file): \(f.error ?? "?")") }
if let path = opts["--summary"] {
    do {
        try Batch.writeSummary(final, to: path, startedAt: startedAt)
        print("summary: \(path)")
    } catch {
        FileHandle.standardError.write(Data("error: summary write: \(error)\n".utf8))
    }
}
exit(failed.isEmpty ? 0 : 1)
