import Foundation

/// データ動画のピクセルレイアウト (DATA-SPEC.md と 1:1 対応 — 変更時は必ず両方更新)。
///
/// 128×8 セルのグリッド。1セル = 8×8 px → 動画は 1024×64 px。
/// 値はグレースケール (R=G=B) の 0..255。受信側はセル中心 (col*8+4, row*8+4) を
/// 1 画素サンプルすれば良い (8×8 ブロックなので多少の座標誤差・コーデックの
/// にじみに耐える)。
enum PX {
    static let cols = 128
    static let rows = 8
    static let cell = 8
    static var width: Int { cols * cell }    // 1024
    static var height: Int { rows * cell }   // 64

    // 行割り当て
    static let rowFFT = 0        // /fft 128 バンド
    static let rowPFFT = 1       // percussive スペクトラム
    static let rowHFFT = 2       // harmonic スペクトラム
    static let rowChroma = 3     // セル 0..11 = C..B、以降は 0
    static let rowScalars = 4    // 下の Scalar 列挙
    static let rowSection = 5    // セル 0..4 = デルタ (0.5 中心)、5 = magnitude/4
    static let rowCalib = 6      // セル c = c/127 の固定ランプ (受信側の LUT 補正用)
    static let rowSync = 7       // 同期・フレーム番号

    // rowScalars のセル割り当て
    enum Scalar: Int, CaseIterable {
        case vol = 0, pvol, hvol, harmonic, percussive, novelty
        case attackEnv, pattackEnv, sectionEnv
        case beatIndex   // 0, 1/3, 2/3, 1
        case beatPhase   // 拍内 0..1 ランプ
        case barPhase    // 小節内 0..1 ランプ
        case songPhase   // 曲全体 0..1
    }

    // rowSync のセル割り当て
    static let syncFrameParity = 0   // frame % 2
    static let syncBeatParity = 1    // beat 通し番号 % 2
    static let syncBarParity = 2     // bar % 2
    static let syncFrameBitsStart = 4  // 16 セル: フレーム番号の 2 進 (LSB first)
    static let syncFrameBitsCount = 16
    static let syncWhite = 24        // 常に 1.0
    static let syncBlack = 25        // 常に 0.0

    // イベント → 表示用エンベロープの減衰係数 (60fps 基準、fps でスケール)
    static let attackDecay60: Float = 0.88   // ~0.6s で 1% 未満
    static let sectionDecay60: Float = 0.94  // ~1.2s

    /// section デルタ (±2 想定) を 0..1 へ (0.5 = 変化なし)
    static func encodeDelta(_ d: Float) -> Float {
        min(max(d * 0.25 + 0.5, 0), 1)
    }
}
