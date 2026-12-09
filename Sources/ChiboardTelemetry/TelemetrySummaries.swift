import Foundation

// Schema 3: daily numeric summaries of typing, performance, and settings,
// the replay score, and model download results. Every value is an integer,
// a Boolean, or a case of a fixed enum; no field carries text the user
// typed, a term, a key, a path, a bundle identifier, or anything derived
// from them.

/// A numeric field of a summary, named by a fixed enum.
public protocol TelemetryMetric: RawRepresentable, CaseIterable, Hashable, Sendable where RawValue == String {
    /// The largest value the collector accepts for the field.
    var maximum: Int64 { get }
}

public extension TelemetryMetric {
    var maximum: Int64 { Int64(Int32.max) }
}

/// Counts keyed by a fixed metric enum, clamped to what the collector
/// accepts: 0 up to the metric's maximum.
public struct TelemetryCounts<Metric: TelemetryMetric>: Equatable, Sendable {
    public private(set) var values: [Metric: Int64]

    public init(_ values: [Metric: Int64] = [:]) {
        self.values = Dictionary(uniqueKeysWithValues: values.map { ($0.key, min(max(0, $0.value), $0.key.maximum)) })
    }

    public subscript(metric: Metric) -> Int64 {
        values[metric] ?? 0
    }
}

public enum TelemetryChipTier: String, CaseIterable, Sendable {
    case base
    case pro
    case max
    case ultra
    case unknown
}

/// Which model ran, and on what class of Mac: the dimensions every engine
/// summary carries. The model is named by the numbers in its release name
/// ("Chiboard 1.1 1031" is 1, 1, 1031), never by a file name or a path.
public struct TelemetryEngineDimensions: Equatable, Sendable {
    /// A collector must accept a value before a release sends it: it rejects a
    /// whole record over one it does not know (Contract/schema-v3.md).
    public static let quantizations: [Int] = [0, 3, 4, 5, 6, 8]
    public static let contracts: [Int] = [0, 3, 4, 5]
    public static let memoryBuckets: [Int] = [0, 8, 16, 24, 32, 48, 64, 96, 128]

    public let modelMajor: Int
    public let modelMinor: Int
    public let modelRevision: Int
    /// The quantization's bit width; 0 when the file names none of the known ones.
    public let modelQuantization: Int
    /// The contract the model was trained on: 3, 4, or 5 for contract v4 with v5's lookups; 0 when unknown.
    public let contract: Int
    /// The M-series generation; 0 when unknown.
    public let chipGeneration: Int
    public let chipTier: TelemetryChipTier
    /// The lower bound of the installed memory's bucket, in gigabytes.
    public let memoryGigabytes: Int

    public init(modelMajor: Int, modelMinor: Int, modelRevision: Int, modelQuantization: Int, contract: Int,
                chipGeneration: Int, chipTier: TelemetryChipTier, memoryGigabytes: Int) {
        self.modelMajor = min(max(0, modelMajor), 99)
        self.modelMinor = min(max(0, modelMinor), 99)
        self.modelRevision = min(max(0, modelRevision), 99_999_999)
        self.modelQuantization = Self.quantizations.contains(modelQuantization) ? modelQuantization : 0
        self.contract = Self.contracts.contains(contract) ? contract : 0
        self.chipGeneration = min(max(0, chipGeneration), 99)
        self.chipTier = chipTier
        self.memoryGigabytes = Self.memoryBuckets.last { $0 <= memoryGigabytes } ?? 0
    }
}

/// The app a line was typed in, from the model's own fixed list of app IDs.
/// Every other app is `other`; no bundle identifier or window title is kept.
public enum TelemetryAppID: String, CaseIterable, Sendable {
    case wechat, qq, dingtalk, feishu, wecom, telegram, slack, discord, messages, teams, whatsapp, line
    case tencentMeeting = "tencent_meeting"
    case qianniu, jingmai, safari, chrome, edge, firefox, wps, word, excel, powerpoint, pages, numbers, keynote
    case notes, notion, obsidian, mail, outlook, qqmail
    case mail163 = "163mail"
    case vscode, cursor, xcode, terminal, finder, explorer, spotlight
    case chatgptDesktop = "chatgpt_desktop"
    case claudeDesktop = "claude_desktop"
    case deepseekDesktop = "deepseek_desktop"
    case doubaoDesktop = "doubao_desktop"
    case kimiDesktop = "kimi_desktop"
    case pdfReader = "pdf_reader"
    case preview, acrobat
    case bilibiliDesktop = "bilibili_desktop"
    case neteaseMusic = "netease_music"
    case qqMusic = "qq_music"
    case other

    public static let fieldPrefix = "app_lines_"
    public var fieldName: String { Self.fieldPrefix + rawValue }

    public var category: TelemetryAppCategory {
        switch self {
        case .wechat, .qq, .dingtalk, .feishu, .wecom, .telegram, .slack, .discord, .messages, .teams, .whatsapp, .line,
             .tencentMeeting, .qianniu, .jingmai:
            .chat
        case .safari, .chrome, .edge, .firefox: .browser
        case .wps, .word, .excel, .powerpoint, .pages, .numbers, .keynote: .office
        case .notes, .notion, .obsidian: .notes
        case .mail, .outlook, .qqmail, .mail163: .mail
        case .vscode, .cursor, .xcode, .terminal: .code
        case .chatgptDesktop, .claudeDesktop, .deepseekDesktop, .doubaoDesktop, .kimiDesktop: .assistant
        case .pdfReader, .preview, .acrobat, .bilibiliDesktop, .neteaseMusic, .qqMusic: .media
        case .finder, .explorer, .spotlight: .system
        case .other: .other
        }
    }
}

/// Lines the user corrected, by the kind of app they were typed in.
public enum TelemetryAppCategory: String, CaseIterable, Sendable {
    case chat, browser, office, notes, mail, code, assistant, media, system, other

    public static let fieldPrefix = "cat_corrected_"
    public var fieldName: String { Self.fieldPrefix + rawValue }
}

/// One numeric field of a day's typing summary: counts of lines, keys, and
/// corrections, in fixed buckets.
public enum TelemetryTypingMetric: String, TelemetryMetric {
    // Lines, and why each ended.
    case lines
    case linesSecure = "lines_secure"
    case linesAbandoned = "lines_abandoned"
    case commitReturn = "commit_return"
    case commitKey = "commit_key"
    case commitClick = "commit_click"
    case commitDeactivated = "commit_deactivated"
    case commitSourceSwitch = "commit_source_switch"
    case commitClient = "commit_client"
    case commitEngine = "commit_engine"
    case commitOther = "commit_other"
    // What was committed, by character class, and the keys behind it.
    case charsHan = "chars_han"
    case charsLatin = "chars_latin"
    case charsDigit = "chars_digit"
    case charsOther = "chars_other"
    case keysTyped = "keys_typed"
    case keysBackspace = "keys_backspace"
    case lineChars1To2 = "line_chars_1_2"
    case lineChars3To5 = "line_chars_3_5"
    case lineChars6To10 = "line_chars_6_10"
    case lineChars11To20 = "line_chars_11_20"
    case lineChars21To40 = "line_chars_21_40"
    case lineChars41Plus = "line_chars_41_plus"
    case linesUnconverted = "lines_unconverted"
    case linesNoHan = "lines_no_han"
    // Corrections.
    case linesCorrected = "lines_corrected"
    case picksLine = "picks_line"
    case picksDocument = "picks_document"
    case picksPartial = "picks_partial"
    case retypes
    case deletionsModelText = "deletions_model_text"
    case backspaceAfterCommit = "backspace_after_commit"
    case pickRow1 = "pick_row_1"
    case pickRow2 = "pick_row_2"
    case pickRow3 = "pick_row_3"
    case pickRow4To5 = "pick_row_4_5"
    case pickRow6To9 = "pick_row_6_9"
    case pickRow10Plus = "pick_row_10_plus"
    case candidatePanels = "candidate_panels"
    case candidateMsUnder100 = "candidate_ms_lt100"
    case candidateMs100To250 = "candidate_ms_100_250"
    case candidateMs250To600 = "candidate_ms_250_600"
    case candidateMs600To1200 = "candidate_ms_600_1200"
    case candidateMs1200Plus = "candidate_ms_1200_plus"
    // Converted text the model changed again while the line was typed.
    case revisedConversions = "revised_conversions"
    case revisedChars = "revised_chars"
    // Each correction, classified on the Mac into a fixed kind.
    case fixDe = "fix_de"
    case fixTa = "fix_ta"
    case fixSingleChar = "fix_single_char"
    case fixWordKnown = "fix_word_known"
    case fixWordUnknown = "fix_word_unknown"
    case fixLengthChanged = "fix_length_changed"
    case fixOther = "fix_other"
    // How committed words were keyed.
    case wordsFullPinyin = "words_full_pinyin"
    case wordsInitials = "words_initials"
    case wordsMixed = "words_mixed"
    case wordsOther = "words_other"
    case wordsRepaired = "words_repaired"
    // Milliseconds between keys of one line.
    case keyGapUnder50 = "key_gap_lt50"
    case keyGap50To100 = "key_gap_50_100"
    case keyGap100To150 = "key_gap_100_150"
    case keyGap150To250 = "key_gap_150_250"
    case keyGap250To400 = "key_gap_250_400"
    case keyGap400To700 = "key_gap_400_700"
    case keyGap700To1500 = "key_gap_700_1500"
    case keyGap1500Plus = "key_gap_1500_plus"
    // How much text before the line the app let Chiboard read, per line.
    case linesContextNone = "lines_context_none"
    case contextChars0 = "context_chars_0"
    case contextChars1To100 = "context_chars_1_100"
    case contextChars101To500 = "context_chars_101_500"
    case contextChars501To2000 = "context_chars_501_2000"
    case contextChars2001Plus = "context_chars_2001_plus"
    case pastesEngine = "pastes_engine"
    case pastesClient = "pastes_client"
    case pastesClientFailed = "pastes_client_failed"
    // Chiboard 1.2: lookups, confirmed spans, the rejected mark, restores.
    case lookupCalls = "lookup_calls"
    case lookupCallsRefused = "lookup_calls_refused"
    case lookupAnswersEmpty = "lookup_answers_empty"
    case linesWithLookup = "lines_with_lookup"
    case keepsPicked = "keeps_picked"
    case keepsPasted = "keeps_pasted"
    case rejectionsMarked = "rejections_marked"
    case restores
    // Switching away from Chiboard, by the kind of input source chosen.
    case switchedToLatin = "switched_to_latin"
    case switchedToChinese = "switched_to_chinese"
    case switchedToOther = "switched_to_other"
}

/// One numeric field of a day's performance summary: conversion outcomes
/// and timings in fixed buckets, and how often the engine stalled.
public enum TelemetryPerformanceMetric: String, TelemetryMetric {
    case convApplied = "conv_applied"
    case convStale = "conv_stale"
    case convCancelled = "conv_cancelled"
    case convFailed = "conv_failed"
    case convRejected = "conv_rejected"
    case convShapePlain = "conv_shape_plain"
    case convShapeIsland = "conv_shape_island"
    case convShapePlainFallback = "conv_shape_plain_fallback"
    case convFailContextTooLong = "conv_fail_context_too_long"
    case convFailDecode = "conv_fail_decode"
    case convFailIncomplete = "conv_fail_incomplete"
    case convFailInvalidCompletion = "conv_fail_invalid_completion"
    case convFailNotLoaded = "conv_fail_not_loaded"
    case convFailOther = "conv_fail_other"
    // From an edit to the line showing its conversion, in milliseconds.
    case e2eUnder100 = "e2e_lt100"
    case e2e100To200 = "e2e_100_200"
    case e2e200To350 = "e2e_200_350"
    case e2e350To600 = "e2e_350_600"
    case e2e600To1000 = "e2e_600_1000"
    case e2e1000To2000 = "e2e_1000_2000"
    case e2e2000To5000 = "e2e_2000_5000"
    case e2e5000Plus = "e2e_5000_plus"
    // The model call alone.
    case genUnder100 = "gen_lt100"
    case gen100To200 = "gen_100_200"
    case gen200To350 = "gen_200_350"
    case gen350To600 = "gen_350_600"
    case gen600To1000 = "gen_600_1000"
    case gen1000To2000 = "gen_1000_2000"
    case gen2000To5000 = "gen_2000_5000"
    case gen5000Plus = "gen_5000_plus"
    // From the first edit the line had not shown to the line showing its
    // conversion: `e2e` starts at the last edit, so this also counts the
    // conversions that typing cancelled on the way.
    case waitingUnder100 = "waiting_lt100"
    case waiting100To200 = "waiting_100_200"
    case waiting200To350 = "waiting_200_350"
    case waiting350To600 = "waiting_350_600"
    case waiting600To1000 = "waiting_600_1000"
    case waiting1000To2000 = "waiting_1000_2000"
    case waiting2000To5000 = "waiting_2000_5000"
    case waiting5000Plus = "waiting_5000_plus"
    // Model calls typing cancelled before a conversion showed, per
    // conversion shown.
    case superseded0 = "superseded_0"
    case superseded1 = "superseded_1"
    case superseded2 = "superseded_2"
    case superseded3To5 = "superseded_3_5"
    case superseded6To10 = "superseded_6_10"
    case superseded11Plus = "superseded_11_plus"
    // How long a model call waited for the model's earlier work, in
    // milliseconds.
    case modelQueueUnder5 = "model_queue_lt5"
    case modelQueue5To20 = "model_queue_5_20"
    case modelQueue20To100 = "model_queue_20_100"
    case modelQueue100To300 = "model_queue_100_300"
    case modelQueue300To1000 = "model_queue_300_1000"
    case modelQueue1000Plus = "model_queue_1000_plus"
    // From the last edit to the app showing the conversion: keystroke to
    // screen.
    case screenUnder100 = "screen_lt100"
    case screen100To200 = "screen_100_200"
    case screen200To350 = "screen_200_350"
    case screen350To600 = "screen_350_600"
    case screen600To1000 = "screen_600_1000"
    case screen1000To2000 = "screen_1000_2000"
    case screen2000To5000 = "screen_2000_5000"
    case screen5000Plus = "screen_5000_plus"
    // How long the app took to show a conversion sent to it, in
    // milliseconds.
    case applyUnder5 = "apply_lt5"
    case apply5To16 = "apply_5_16"
    case apply16To50 = "apply_16_50"
    case apply50To150 = "apply_50_150"
    case apply150To300 = "apply_150_300"
    case apply300Plus = "apply_300_plus"
    case prefixReused = "prefix_reused"
    case prefillUnder50 = "prefill_lt50"
    case prefill50To200 = "prefill_50_200"
    case prefill200To1000 = "prefill_200_1000"
    case prefill1000To3000 = "prefill_1000_3000"
    case prefill3000Plus = "prefill_3000_plus"
    case tpsUnder20 = "tps_lt20"
    case tps20To40 = "tps_20_40"
    case tps40To80 = "tps_40_80"
    case tps80To160 = "tps_80_160"
    case tps160Plus = "tps_160_plus"
    case promptTokensUnder512 = "prompt_tokens_lt512"
    case promptTokens512To1024 = "prompt_tokens_512_1024"
    case promptTokens1024To2048 = "prompt_tokens_1024_2048"
    case promptTokens2048To4096 = "prompt_tokens_2048_4096"
    case promptTokens4096To8192 = "prompt_tokens_4096_8192"
    case promptTokens8192Plus = "prompt_tokens_8192_plus"
    case convWithScreenshot = "conv_with_screenshot"
    case convWithoutScreenshot = "conv_without_screenshot"
    case convThermalSerious = "conv_thermal_serious"
    case convLowPower = "conv_low_power"
    // How long the engine took to answer a key, in milliseconds.
    case keyEngineUnder5 = "key_engine_lt5"
    case keyEngine5To16 = "key_engine_5_16"
    case keyEngine16To50 = "key_engine_16_50"
    case keyEngine50To150 = "key_engine_50_150"
    case keyEngine150To300 = "key_engine_150_300"
    case keyEngine300Plus = "key_engine_300_plus"
    case sessionsDiscarded = "sessions_discarded"
    case engineLaunches = "engine_launches"
    case engineUncleanExits = "engine_unclean_exits"
    case watchdogRestarts = "watchdog_restarts"
}

/// One field of a day's settings snapshot, as last measured that day:
/// switches as 0 or 1, and measurements of the Mac in whole numbers.
public enum TelemetryConfigMetric: String, TelemetryMetric {
    case settingConversionDelayMs = "setting_conversion_delay_ms"
    case settingTraditional = "setting_traditional"
    case settingSwitchHUD = "setting_switch_hud"
    case settingLookupCalls = "setting_lookup_calls"
    case settingTypingHistory = "setting_typing_history"
    case settingAppLanguageZh = "setting_app_language_zh"
    case settingFuzzyZZh = "setting_fuzzy_z_zh"
    case settingFuzzyCCh = "setting_fuzzy_c_ch"
    case settingFuzzySSh = "setting_fuzzy_s_sh"
    case settingFuzzyNL = "setting_fuzzy_n_l"
    case settingFuzzyFH = "setting_fuzzy_f_h"
    case settingFuzzyAnAng = "setting_fuzzy_an_ang"
    case settingFuzzyEnEng = "setting_fuzzy_en_eng"
    case settingFuzzyInIng = "setting_fuzzy_in_ing"
    /// Whether a job is chosen for the typing profile: never which one.
    case settingProfileJob = "setting_profile_job"
    case screenRecordingGranted = "screen_recording_granted"
    case memoryPolicyFull = "memory_policy_full"
    case lookupToolsActive = "lookup_tools_active"
    case visionActive = "vision_active"
    case profilePrefillTps = "profile_prefill_tps"
    case profileDecodeTps = "profile_decode_tps"
    case profileCandidateMs = "profile_candidate_ms"
    /// The lower bound of the personal pool's entry-count bucket.
    case poolEntriesBucket = "pool_entries_bucket"
    /// The lower bound of the bucket of days since reports were turned on.
    case installAgeDaysBucket = "install_age_days_bucket"

    public static let poolEntryBuckets: [Int64] = [0, 1, 100, 1_000, 10_000, 50_000, 100_000]
    public static let installAgeBuckets: [Int64] = [0, 1, 7, 30, 90, 180, 365]

    public var maximum: Int64 {
        switch self {
        case .settingConversionDelayMs: 500
        case .profilePrefillTps, .profileDecodeTps: 1_000_000
        case .profileCandidateMs: 3_600_000
        case .poolEntriesBucket: Self.poolEntryBuckets.last ?? 0
        case .installAgeDaysBucket: Self.installAgeBuckets.last ?? 0
        default: 1
        }
    }

    /// The buckets a value must be one of, for the bucketed fields.
    public var buckets: [Int64]? {
        switch self {
        case .poolEntriesBucket: Self.poolEntryBuckets
        case .installAgeDaysBucket: Self.installAgeBuckets
        default: nil
        }
    }
}

/// The region set in System Settings, as one of a few fixed cases. It is a
/// setting, not a location: nothing is derived from the network address.
public enum TelemetryRegion: String, CaseIterable, Sendable {
    case cn, hk, mo, tw, sg, other
}

/// One field of a replay score: how the loaded model converts lines the
/// user typed before, replayed on the Mac. Only the counts leave it.
public enum TelemetryReplayMetric: String, TelemetryMetric {
    /// How lines are replayed and scored; raised when either changes.
    case replayProtocol = "replay_protocol"
    case replayLines = "replay_lines"
    case replayExact = "replay_exact"
    case replayChars = "replay_chars"
    case replayCharErrors = "replay_char_errors"
    /// The lines among them the user had corrected when typing them.
    case replayCorrectedLines = "replay_corrected_lines"
    case replayCorrectedExact = "replay_corrected_exact"
    case replayCorrectedChars = "replay_corrected_chars"
    case replayCorrectedCharErrors = "replay_corrected_char_errors"
    case replayOneCharOff = "replay_one_char_off"
    /// The lines among them typed while another model was running.
    case replayOtherModelLines = "replay_other_model_lines"
    case replayTimeouts = "replay_timeouts"
    case replayMsPerLine = "replay_ms_per_line"

    public var maximum: Int64 {
        switch self {
        case .replayProtocol: 99
        case .replayMsPerLine: 600_000
        default: Int64(Int32.max)
        }
    }
}

public enum TelemetryDownloadSource: String, CaseIterable, Sendable {
    case primary
    case mirror
    case none
}

public enum TelemetryDownloadResult: String, CaseIterable, Sendable {
    case success
    case failed
    case cancelled
}

/// Why a model download failed, as one of a few fixed categories.
public enum TelemetryDownloadError: String, CaseIterable, Sendable {
    case none
    case network
    case space
    case integrity
    case installation
    case other
}

/// A day of typing: its counts, the lines typed in each app, and the lines
/// corrected in each kind of app.
public struct TelemetryTypingSummary: Equatable, Sendable {
    public let counts: TelemetryCounts<TelemetryTypingMetric>
    public private(set) var appLines: [TelemetryAppID: Int64]
    public private(set) var correctedLines: [TelemetryAppCategory: Int64]

    public init(counts: TelemetryCounts<TelemetryTypingMetric> = .init(), appLines: [TelemetryAppID: Int64] = [:],
                correctedLines: [TelemetryAppCategory: Int64] = [:]) {
        self.counts = counts
        self.appLines = appLines.mapValues { min(max(0, $0), Int64(Int32.max)) }
        self.correctedLines = correctedLines.mapValues { min(max(0, $0), Int64(Int32.max)) }
    }
}

/// A day's settings snapshot.
public struct TelemetryConfigSnapshot: Equatable, Sendable {
    public let region: TelemetryRegion
    public let values: TelemetryCounts<TelemetryConfigMetric>

    public init(region: TelemetryRegion, values: [TelemetryConfigMetric: Int64]) {
        self.region = region
        var bucketed = values
        for (metric, value) in values {
            if let buckets = metric.buckets { bucketed[metric] = buckets.last { $0 <= value } ?? 0 }
        }
        self.values = TelemetryCounts(bucketed)
    }
}
