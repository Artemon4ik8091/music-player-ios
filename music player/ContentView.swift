import SwiftUI
import AVFoundation
import MediaPlayer
import Combine
import UniformTypeIdentifiers
import AVKit
import PhotosUI
import os

// MARK: - Модель трека
struct Track: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let title: String
    let artist: String
    let album: String
    let isFromTelegram: Bool
    
    init(url: URL, title: String, artist: String, album: String = "Неизвестный альбом", isFromTelegram: Bool = false) {
        self.url = url
        self.title = title
        self.artist = artist
        self.album = album
        self.isFromTelegram = isFromTelegram
    }
    
    static func == (lhs: Track, rhs: Track) -> Bool {
        lhs.url == rhs.url
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}

// MARK: - Склонение числительных для UI
func russianCount(_ count: Int, one: String, few: String, many: String) -> String {
    let mod100 = abs(count) % 100
    let mod10 = abs(count) % 10
    let word: String
    if mod100 >= 11 && mod100 <= 14 {
        word = many
    } else if mod10 == 1 {
        word = one
    } else if mod10 >= 2 && mod10 <= 4 {
        word = few
    } else {
        word = many
    }
    return "\(count) \(word)"
}

// MARK: - Модели плейлиста, автора и альбома
struct Playlist: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var trackFileNames: [String]
    var createdAt: Date
    
    init(id: UUID = UUID(), name: String, trackFileNames: [String] = [], createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.trackFileNames = trackFileNames
        self.createdAt = createdAt
    }
}

struct ArtistGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let tracks: [Track]
    let albums: [AlbumGroup]
}

struct AlbumGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let artistDisplay: String
    let tracks: [Track]
}

// MARK: - Модель строки текста
struct LyricLine: Identifiable, Codable {
    var id = UUID()
    var time: TimeInterval
    var text: String
}

// MARK: - Модель ответа от LRCLIB
struct LRCLibSearchResult: Codable {
    let id: Int?
    let trackName: String?
    let artistName: String?
    let syncedLyrics: String?
    let plainLyrics: String?
}

// MARK: - Перечисления
enum RepeatMode: Int, CaseIterable {
    case none = 0
    case all = 1
    case one = 2
    
    var iconName: String {
        switch self {
        case .none: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

enum AppTheme: Int, CaseIterable {
    case system = 0
    case light = 1
    case dark = 2
    
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
    
    var title: String {
        switch self {
        case .system: return "Системная"
        case .light: return "Светлая"
        case .dark: return "Темная"
        }
    }
}

// MARK: - Адаптивный трекер динамического диапазона для реакции на бит
private struct AdaptiveLevelTracker {
    var avg: Float = 0.0
    var peak: Float = 0.22
    var floor: Float = 0.025
    var ceilingPressure: Float = 0.0
    var headroomScale: Float = 1.0

    mutating func reset() {
        avg = 0.0
        peak = 0.22
        floor = 0.025
        ceilingPressure = 0.0
        headroomScale = 1.0
    }

    mutating func process(_ raw: Float, minFloor: Float = 0.022, minSpan: Float = 0.14) -> Float {
        let x = max(0.0, raw)
        if x < 0.008 {
            avg *= 0.92
            ceilingPressure *= 0.96
            return 0.0
        }

        // Медленное скользящее среднее громкости трека (~0.8 сек)
        avg += 0.032 * (x - avg)

        // Нижняя граница быстро опускается в тихих местах и плавно поднимается на плотных громких треках
        if x < floor {
            floor += 0.25 * (x - floor)
        } else {
            floor += 0.012 * (x - floor)
        }
        floor = max(minFloor, floor)

        // Верхняя граница быстро ловит пики и медленно спадает
        if x > peak {
            peak = x
        } else {
            peak = max(x, max(peak * 0.9965, minFloor + minSpan))
        }

        // На громком пережатом треке подтягиваем пол и расширяем диапазон, если отклик упирается в потолок
        let effectiveFloor = max(minFloor, min(floor, avg * 0.82))
        let baseSpan = max(peak - effectiveFloor, minSpan)
        let effectiveSpan = baseSpan * headroomScale

        let absoluteNorm = (x - effectiveFloor) / max(effectiveSpan, 0.08)
        let transientBoost = max(0.0, (x - avg) / max(effectiveSpan * 0.55, 0.06))
        let blended = max(0.0, min(1.0, 0.68 * absoluteNorm + 0.32 * transientBoost))

        // Отслеживаем давление у потолка: если трек постоянно залипает наверху — расширяем диапазон отклика
        if blended > 0.84 {
            ceilingPressure = min(1.0, ceilingPressure + 0.065)
        } else if blended < 0.62 {
            ceilingPressure = max(0.0, ceilingPressure - 0.025)
        }

        if ceilingPressure > 0.30 {
            headroomScale = min(2.4, headroomScale + 0.022 * ceilingPressure)
        } else if ceilingPressure < 0.12 {
            headroomScale = max(1.0, headroomScale - 0.006)
        }

        return blended
    }
}

// MARK: - Гибридный плеер с эквалайзером и автоматическим фолбеком
class AVAudioPlayerWithEQ: NSObject, AVAudioPlayerDelegate {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var eqNode: AVAudioUnitEQ?
    private var audioFile: AVAudioFile?
    
    private var fallbackPlayer: AVAudioPlayer?
    private var useFallback: Bool = false
    
    var url: URL?
    var onFinishPlaying: (() -> Void)?
    
    private var seekTime: TimeInterval = 0
    private var pausedTime: TimeInterval = 0
    private var totalDuration: TimeInterval = 0
    private var sampleRate: Double = 44100
    private var totalFrames: AVAudioFramePosition = 0
    private var isSeeking = false
    
    // Реалтайм-анализ уровня сигнала и баса для пульсации фона
    private var meterLock = os_unfair_lock()
    private var hasInstalledTap = false
    private var tapLowPassState: Float = 0
    private var bassTracker = AdaptiveLevelTracker()
    private var overallTracker = AdaptiveLevelTracker()
    private var rawBassLevel: Float = 0
    private var rawOverallLevel: Float = 0
    private var currentVolumeSnapshot: Float = 1.0
    
    var volume: Float = 1.0 {
        didSet {
            os_unfair_lock_lock(&meterLock)
            currentVolumeSnapshot = volume
            os_unfair_lock_unlock(&meterLock)
            if useFallback {
                fallbackPlayer?.volume = volume
            } else {
                playerNode?.volume = volume
            }
        }
    }
    
    var isPlaying: Bool {
        if useFallback {
            return fallbackPlayer?.isPlaying ?? false
        } else {
            return playerNode?.isPlaying ?? false
        }
    }
    
    var currentTime: TimeInterval {
        get {
            if useFallback {
                return fallbackPlayer?.currentTime ?? 0
            } else {
                guard let playerNode = playerNode else { return pausedTime }
                if let nodeTime = playerNode.lastRenderTime,
                   let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
                    let currentSecs = Double(playerTime.sampleTime) / playerTime.sampleRate
                    let computed = min(seekTime + currentSecs, totalDuration)
                    pausedTime = computed
                    return computed
                }
                return pausedTime
            }
        }
        set {
            seek(to: newValue)
        }
    }
    
    var duration: TimeInterval {
        if useFallback {
            return fallbackPlayer?.duration ?? 0
        } else {
            return totalDuration
        }
    }
    
    init(contentsOf url: URL) throws {
        self.url = url
        super.init()
        
        do {
            self.engine = AVAudioEngine()
            self.playerNode = AVAudioPlayerNode()
            self.eqNode = AVAudioUnitEQ(numberOfBands: 10)
            
            let file = try AVAudioFile(forReading: url)
            self.audioFile = file
            self.totalDuration = Double(file.length) / file.fileFormat.sampleRate
            self.sampleRate = file.fileFormat.sampleRate
            self.totalFrames = file.length
            
            guard let engine = engine, let playerNode = playerNode, let eqNode = eqNode else {
                throw NSError(domain: "AVAudioPlayerWithEQ", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create nodes"])
            }
            
            engine.attach(playerNode)
            engine.attach(eqNode)
            
            let frequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
            let isEqEnabled = UserDefaults.standard.bool(forKey: "eq_enabled")
            
            for i in 0..<10 {
                let band = eqNode.bands[i]
                band.frequency = frequencies[i]
                band.filterType = .parametric
                band.bypass = !isEqEnabled
                let savedGain = Float(UserDefaults.standard.double(forKey: "eq_band_\(i)"))
                band.gain = savedGain
            }
            
            let format = file.processingFormat
            engine.connect(playerNode, to: eqNode, format: format)
            engine.connect(eqNode, to: engine.mainMixerNode, format: format)
            
            try engine.start()
            self.useFallback = false
            installAudioMeterTap(on: eqNode)
            scheduleFile()
        } catch {
            print("AVAudioEngine setup failed, falling back to AVAudioPlayer: \(error)")
            self.useFallback = true
            self.fallbackPlayer = try AVAudioPlayer(contentsOf: url)
            self.fallbackPlayer?.delegate = self
            self.fallbackPlayer?.isMeteringEnabled = true
            self.fallbackPlayer?.prepareToPlay()
        }
    }
    
    deinit {
        removeAudioMeterTap()
    }
    
    func play() {
        if useFallback {
            fallbackPlayer?.play()
        } else {
            if let engine = engine, !engine.isRunning {
                try? engine.start()
            }
            playerNode?.play()
        }
    }
    
    func pause() {
        if useFallback {
            fallbackPlayer?.pause()
        } else {
            pausedTime = currentTime
            playerNode?.pause()
        }
    }
    
    func stop() {
        if useFallback {
            fallbackPlayer?.stop()
        } else {
            removeAudioMeterTap()
            playerNode?.stop()
            engine?.stop()
        }
        resetAudioLevels()
    }
    
    private func installAudioMeterTap(on node: AVAudioUnitEQ) {
        guard !hasInstalledTap else { return }
        let tapFormat = node.outputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0 && tapFormat.channelCount > 0 else { return }
        
        node.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
            guard let self = self,
                  let channelData = buffer.floatChannelData else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            
            let channelCount = Int(buffer.format.channelCount)
            let sr = Float(buffer.format.sampleRate > 0 ? buffer.format.sampleRate : 44100)
            
            // Однополюсный фильтр нижних частот (~180 Гц) для выделения удара баса/бочки
            let dt = 1.0 / sr
            let rc = Float(1.0 / (2.0 * Float.pi * 180.0))
            let alpha = dt / (rc + dt)
            
            os_unfair_lock_lock(&self.meterLock)
            var lp = self.tapLowPassState
            let vol = self.currentVolumeSnapshot
            os_unfair_lock_unlock(&self.meterLock)
            
            var fullSumSq: Float = 0
            var bassSumSq: Float = 0
            let ch0 = channelData[0]
            let ch1 = channelCount > 1 ? channelData[1] : ch0
            
            for i in 0..<frameLength {
                let sample = (ch0[i] + ch1[i]) * 0.5
                lp += alpha * (sample - lp)
                fullSumSq += sample * sample
                bassSumSq += lp * lp
            }
            
            let fullRMS = sqrtf(fullSumSq / Float(frameLength))
            let bassRMS = sqrtf(bassSumSq / Float(frameLength))
            
            os_unfair_lock_lock(&self.meterLock)
            self.tapLowPassState = lp
            // Компенсируем громкость внутри приложения, чтобы подсветка оставалась живой на тихой громкости
            let compensation: Float = vol < 0.02 ? 0.0 : (1.0 / max(vol, 0.15))
            let adjBass = bassRMS * compensation
            let adjFull = fullRMS * compensation
            
            // Адаптивная нормализация с автоматическим расширением диапазона при залипании у потолка
            let normBass = self.bassTracker.process(adjBass * 1.45, minFloor: 0.022, minSpan: 0.14)
            let normFull = self.overallTracker.process(adjFull * 1.30, minFloor: 0.022, minSpan: 0.14)
            
            self.rawBassLevel = powf(normBass, 1.28)
            self.rawOverallLevel = powf(normFull, 1.15)
            os_unfair_lock_unlock(&self.meterLock)
        }
        hasInstalledTap = true
    }
    
    private func removeAudioMeterTap() {
        guard hasInstalledTap else { return }
        eqNode?.removeTap(onBus: 0)
        hasInstalledTap = false
    }
    
    private func resetAudioLevels() {
        os_unfair_lock_lock(&meterLock)
        tapLowPassState = 0
        rawBassLevel = 0
        rawOverallLevel = 0
        bassTracker.reset()
        overallTracker.reset()
        os_unfair_lock_unlock(&meterLock)
    }
    
    /// Возвращает текущие нормализованные уровни баса и общей громкости (0...1)
    func currentAudioLevels() -> (bass: Float, overall: Float) {
        guard isPlaying else { return (0, 0) }
        
        if useFallback {
            guard let player = fallbackPlayer else { return (0, 0) }
            player.updateMeters()
            let avgDB = player.averagePower(forChannel: 0)
            let peakDB = player.peakPower(forChannel: 0)
            let avgLin = max(0.0, min(1.0, powf(10.0, avgDB / 20.0)))
            let peakLin = max(0.0, min(1.0, powf(10.0, peakDB / 20.0)))
            
            os_unfair_lock_lock(&meterLock)
            let vol = currentVolumeSnapshot
            let compensation: Float = vol < 0.02 ? 0.0 : (1.0 / max(vol, 0.15))
            let adjAvg = avgLin * compensation
            let adjPeak = peakLin * compensation
            let normPeak = bassTracker.process(adjPeak, minFloor: 0.04, minSpan: 0.16)
            let normAvg = overallTracker.process(adjAvg, minFloor: 0.04, minSpan: 0.16)
            os_unfair_lock_unlock(&meterLock)
            
            return (powf(normPeak, 1.28), powf(normAvg, 1.15))
        }
        
        os_unfair_lock_lock(&meterLock)
        let bass = rawBassLevel
        let overall = rawOverallLevel
        os_unfair_lock_unlock(&meterLock)
        return (bass, overall)
    }
    
    func seek(to time: TimeInterval) {
        if useFallback {
            fallbackPlayer?.currentTime = time
        } else {
            guard let playerNode = playerNode, let file = audioFile else { return }
            let wasPlaying = playerNode.isPlaying
            isSeeking = true
            playerNode.stop()
            
            seekTime = max(0, min(time, totalDuration))
            pausedTime = seekTime
            let startFrame = AVAudioFramePosition(seekTime * sampleRate)
            let framesToPlay = AVAudioFrameCount(totalFrames - startFrame)
            
            if framesToPlay > 100 {
                if #available(iOS 15.0, *) {
                    playerNode.scheduleSegment(file, startingFrame: startFrame, frameCount: framesToPlay, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        guard let self = self, !self.isSeeking else { return }
                        DispatchQueue.main.async { self.onFinishPlaying?() }
                    }
                } else {
                    playerNode.scheduleSegment(file, startingFrame: startFrame, frameCount: framesToPlay, at: nil) { [weak self] in
                        guard let self = self, !self.isSeeking else { return }
                        DispatchQueue.main.async { self.onFinishPlaying?() }
                    }
                }
            }
            
            isSeeking = false
            if wasPlaying {
                playerNode.play()
            }
        }
    }
    
    private func scheduleFile() {
        guard let playerNode = playerNode, let file = audioFile else { return }
        if #available(iOS 15.0, *) {
            playerNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self = self, !self.isSeeking else { return }
                DispatchQueue.main.async { self.onFinishPlaying?() }
            }
        } else {
            playerNode.scheduleFile(file, at: nil) { [weak self] in
                guard let self = self, !self.isSeeking else { return }
                DispatchQueue.main.async { self.onFinishPlaying?() }
            }
        }
    }
    
    func updateEQSettings() {
        guard !useFallback, let eqNode = eqNode else { return }
        let isEqEnabled = UserDefaults.standard.bool(forKey: "eq_enabled")
        for i in 0..<10 {
            let band = eqNode.bands[i]
            band.bypass = !isEqEnabled
            let savedGain = Float(UserDefaults.standard.double(forKey: "eq_band_\(i)"))
            band.gain = savedGain
        }
    }
    
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if flag {
            self.onFinishPlaying?()
        }
    }
}

struct EQPreset: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let gains: [Double]
}

let eqPresets: [EQPreset] = [
    EQPreset(name: "Обычный (Flat)", gains: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]),
    EQPreset(name: "Усиление баса", gains: [8.0, 6.5, 5.0, 3.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]),
    EQPreset(name: "Усиление вокала", gains: [-3.0, -2.0, -1.0, 1.0, 3.0, 4.5, 4.0, 3.0, 1.5, -1.0]),
    EQPreset(name: "Акустика", gains: [3.5, 3.0, 1.5, 2.0, 1.0, 1.5, 2.5, 2.0, 1.5, 1.0]),
    EQPreset(name: "Классика", gains: [5.0, 4.0, 3.0, 2.0, -1.0, -1.0, 0.0, 2.0, 3.5, 4.5]),
    EQPreset(name: "Электроника", gains: [5.0, 4.0, 2.0, 0.0, -2.0, 2.5, 1.5, 2.0, 4.0, 5.5]),
    EQPreset(name: "Джаз", gains: [4.0, 3.0, 1.5, 2.0, -1.5, -1.5, 0.0, 1.5, 3.0, 4.0]),
    EQPreset(name: "Поп", gains: [-2.0, -1.5, 0.0, 2.5, 4.5, 4.0, 2.5, 0.0, -1.5, -2.0]),
    EQPreset(name: "Рок", gains: [5.0, 4.0, -2.0, -4.0, -1.5, 1.5, 3.5, 4.5, 5.0, 5.0])
]

class LyricsManager: ObservableObject {
    static let shared = LyricsManager()
    private let storageKey = "trackLyrics_v1"
    @Published private var store: [String: [LyricLine]] = [:]

    init() { load() }

    func lyrics(for url: URL) -> [LyricLine] { store[url.lastPathComponent] ?? [] }
    func hasLyrics(for url: URL) -> Bool { !(store[url.lastPathComponent]?.isEmpty ?? true) }

    func setLyrics(_ lines: [LyricLine], for url: URL) {
        store[url.lastPathComponent] = lines
        save()
        objectWillChange.send()
    }

    func deleteLyrics(for url: URL) {
        store.removeValue(forKey: url.lastPathComponent)
        save()
    }

    func parseLRC(_ content: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let timeRx = try! NSRegularExpression(pattern: #"\[(\d{2}):(\d{2})[\.:](\d{2,3})\]"#)
        let metaRx  = try! NSRegularExpression(pattern: #"^\[[a-zA-Z]+:.*\]$"#)

        for raw in content.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { continue }
            let nsT = t as NSString
            let r = NSRange(t.startIndex..., in: t)
            if metaRx.firstMatch(in: t, range: r) != nil { continue }
            let matches = timeRx.matches(in: t, range: r)
            if matches.isEmpty {
                if !t.hasPrefix("[") { lines.append(LyricLine(time: -1, text: t)) }
                continue
            }
            let lastEnd = matches.last!.range.location + matches.last!.range.length
            let text = nsT.substring(from: lastEnd).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            for m in matches {
                let mm = Double(nsT.substring(with: m.range(at: 1))) ?? 0
                let ss = Double(nsT.substring(with: m.range(at: 2))) ?? 0
                let ms = Double(nsT.substring(with: m.range(at: 3))) ?? 0
                let div = nsT.substring(with: m.range(at: 3)).count == 3 ? 1000.0 : 100.0
                lines.append(LyricLine(time: mm * 60 + ss + ms / div, text: text))
            }
        }
        return lines.sorted {
            let a = $0.time < 0 ? Double.infinity : $0.time
            let b = $1.time < 0 ? Double.infinity : $1.time
            return a < b
        }
    }

    func lrcText(for lines: [LyricLine]) -> String {
        lines.map { l in
            guard l.time >= 0 else { return l.text }
            let m = Int(l.time) / 60
            let s = Int(l.time) % 60
            let ms = Int((l.time - Double(Int(l.time))) * 100)
            return String(format: "[%02d:%02d.%02d]%@", m, s, ms, l.text)
        }.joined(separator: "\n")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
    
    private func load() {
        guard let d = UserDefaults.standard.data(forKey: storageKey),
              let dict = try? JSONDecoder().decode([String: [LyricLine]].self, from: d)
        else { return }
        store = dict
    }
    
    func fetchLyricsFromLRCLib(title: String, artist: String) async -> String? {
        var cleanTitle = title
        for ext in [".mp3", ".m4a", ".wav", ".flac", ".aac"] {
            cleanTitle = cleanTitle.replacingOccurrences(of: ext, with: "", options: .caseInsensitive)
        }
        let cleanArtist = artist == "Локальный файл" ? "" : artist
        
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: cleanTitle),
            URLQueryItem(name: "artist_name", value: cleanArtist)
        ].filter { !($0.value?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) }

        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("SwiftUIMusicPlayer/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let results = try JSONDecoder().decode([LRCLibSearchResult].self, from: data)
            
            if let bestMatch = results.first {
                return bestMatch.syncedLyrics ?? bestMatch.plainLyrics
            }
        } catch {
            print("LRCLib Network Error: \(error)")
        }
        return nil
    }
}

class PlaybackTime: ObservableObject {
    static let shared = PlaybackTime()
    @Published var currentTime: TimeInterval = 0
}

// MARK: - Модель и менеджер пользовательских метаданных трека
struct TrackMetadataOverride: Codable {
    var title: String
    var artist: String
    var album: String?
}

class TrackMetadataManager: ObservableObject {
    static let shared = TrackMetadataManager()
    private let storageKey = "trackMetadataOverrides_v1"
    @Published private var store: [String: TrackMetadataOverride] = [:]

    init() { load() }

    func override(for url: URL) -> TrackMetadataOverride? {
        store[url.lastPathComponent]
    }

    func hasOverride(for url: URL) -> Bool {
        store[url.lastPathComponent] != nil
    }

    func setMetadata(title: String, artist: String, album: String, for url: URL) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        store[url.lastPathComponent] = TrackMetadataOverride(
            title: trimmedTitle.isEmpty ? url.lastPathComponent : trimmedTitle,
            artist: trimmedArtist.isEmpty ? "Локальный файл" : trimmedArtist,
            album: trimmedAlbum.isEmpty ? "Неизвестный альбом" : trimmedAlbum
        )
        save()
        objectWillChange.send()
    }

    func resetMetadata(for url: URL) {
        store.removeValue(forKey: url.lastPathComponent)
        save()
        objectWillChange.send()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        guard let d = UserDefaults.standard.data(forKey: storageKey),
              let dict = try? JSONDecoder().decode([String: TrackMetadataOverride].self, from: d)
        else { return }
        store = dict
    }
}

// MARK: - Менеджер плейлистов
class PlaylistManager: ObservableObject {
    static let shared = PlaylistManager()
    private let storageKey = "userPlaylists_v1"
    @Published private(set) var playlists: [Playlist] = []

    init() { load() }

    @discardableResult
    func createPlaylist(name: String) -> Playlist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let playlist = Playlist(name: trimmed)
        playlists.append(playlist)
        save()
        return playlist
    }

    func renamePlaylist(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[idx].name = trimmed
        save()
    }

    func deletePlaylist(id: UUID) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func deletePlaylists(at offsets: IndexSet) {
        playlists.remove(atOffsets: offsets)
        save()
    }

    func playlist(withID id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    func contains(_ url: URL, in playlistID: UUID) -> Bool {
        guard let pl = playlist(withID: playlistID) else { return false }
        return pl.trackFileNames.contains(url.lastPathComponent)
    }

    func addTrack(_ url: URL, to playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let fileName = url.lastPathComponent
        if !playlists[idx].trackFileNames.contains(fileName) {
            playlists[idx].trackFileNames.append(fileName)
            save()
        }
    }

    func removeTrack(_ url: URL, from playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let fileName = url.lastPathComponent
        playlists[idx].trackFileNames.removeAll { $0 == fileName }
        save()
    }

    func toggleTrack(_ url: URL, in playlistID: UUID) {
        if contains(url, in: playlistID) {
            removeTrack(url, from: playlistID)
        } else {
            addTrack(url, to: playlistID)
        }
    }

    func removeTracks(at offsets: IndexSet, from playlistID: UUID, visibleTracks: [Track]) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let toRemove = Set(offsets.compactMap { visibleTracks.indices.contains($0) ? visibleTracks[$0].url.lastPathComponent : nil })
        playlists[idx].trackFileNames.removeAll { toRemove.contains($0) }
        save()
    }

    func moveTracks(from source: IndexSet, to destination: Int, in playlistID: UUID, library: [Track]) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        var resolved = tracks(for: playlists[idx], in: library).map { $0.url.lastPathComponent }
        resolved.move(fromOffsets: source, toOffset: destination)
        let resolvedSet = Set(resolved)
        let missing = playlists[idx].trackFileNames.filter { !resolvedSet.contains($0) }
        playlists[idx].trackFileNames = resolved + missing
        save()
    }

    func removeDeletedTrackReferences(for url: URL) {
        let fileName = url.lastPathComponent
        var changed = false
        for i in playlists.indices {
            let before = playlists[i].trackFileNames.count
            playlists[i].trackFileNames.removeAll { $0 == fileName }
            if playlists[i].trackFileNames.count != before { changed = true }
        }
        if changed { save() }
    }

    func removeAllTrackReferences() {
        var changed = false
        for i in playlists.indices where !playlists[i].trackFileNames.isEmpty {
            playlists[i].trackFileNames.removeAll()
            changed = true
        }
        if changed { save() }
    }

    func tracks(for playlist: Playlist, in library: [Track]) -> [Track] {
        let lookup = Dictionary(uniqueKeysWithValues: library.map { ($0.url.lastPathComponent, $0) })
        return playlist.trackFileNames.compactMap { lookup[$0] }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([Playlist].self, from: data)
        else { return }
        playlists = decoded
    }
}

// MARK: - Менеджер пользовательских обложек треков
class ArtworkManager: ObservableObject {
    static let shared = ArtworkManager()
    private var cache: [String: UIImage] = [:]
    private let embeddedCache = NSCache<NSString, UIImage>()

    private var artworkDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CustomArtwork", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func fileURL(for trackURL: URL) -> URL {
        artworkDirectory.appendingPathComponent(trackURL.lastPathComponent + ".jpg")
    }

    func hasCustomArtwork(for trackURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: trackURL).path)
    }

    func artwork(for trackURL: URL) -> UIImage? {
        let key = trackURL.lastPathComponent
        if let cached = cache[key] { return cached }
        guard let data = try? Data(contentsOf: fileURL(for: trackURL)),
              let image = UIImage(data: data)
        else { return nil }
        cache[key] = image
        return image
    }

    func cachedArtwork(for trackURL: URL) -> UIImage? {
        if let custom = artwork(for: trackURL) { return custom }
        if let cached = embeddedCache.object(forKey: trackURL.lastPathComponent as NSString) {
            return cached
        }
        return nil
    }

    func loadArtwork(for trackURL: URL, completion: @escaping (UIImage?) -> Void) {
        if let cached = cachedArtwork(for: trackURL) {
            completion(cached)
            return
        }
        let key = trackURL.lastPathComponent as NSString
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var found: UIImage?
            let playableURL = TelegramManager.shared.existingPlayableURL(for: trackURL)
            if let localURL = playableURL {
                let asset = AVAsset(url: localURL)
                for item in asset.metadata where item.commonKey == .commonKeyArtwork {
                    if let data = item.dataValue, let img = UIImage(data: data) {
                        found = img
                        break
                    }
                }
            }
            if found == nil && TelegramManager.shared.isTelegramTrack(trackURL) {
                found = TelegramManager.shared.thumbnailImage(for: trackURL)
            }
            if let img = found {
                self?.embeddedCache.setObject(img, forKey: key)
            }
            DispatchQueue.main.async {
                completion(found)
            }
        }
    }

    func setArtwork(_ image: UIImage, for trackURL: URL) {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: fileURL(for: trackURL), options: .atomic)
        cache[trackURL.lastPathComponent] = image
        objectWillChange.send()
    }

    func removeArtwork(for trackURL: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: trackURL))
        cache.removeValue(forKey: trackURL.lastPathComponent)
        embeddedCache.removeObject(forKey: trackURL.lastPathComponent as NSString)
        objectWillChange.send()
    }

    func invalidateEmbeddedCache(for fileName: String) {
        embeddedCache.removeObject(forKey: fileName as NSString)
        DispatchQueue.main.async {
            self.objectWillChange.send()
        }
    }
}

class MusicManager: NSObject, ObservableObject {
    static let shared = MusicManager()
    
    @Published var audioPlayer: AVAudioPlayerWithEQ?
    
    @Published var tracks: [Track] = []
    private var baseQueue: [Track] = []
    private var shuffledTracks: [Track] = []
    
    @Published var isPlaying = false
    @Published var isLoadingTrack = false
    @Published var currentTrackIndex = 0
    private var pendingPlayToken: UUID? = nil
    
    @Published var volume: Float = 0.7 {
        didSet { applyVolumeChange() }
    }
    
    @Published var shuffleOn = false { didSet { updateShuffledList() } }
    @Published var repeatMode: RepeatMode = .none
    
    @Published var currentArtwork: UIImage?
    @Published var isArtworkLowRes: Bool = false
    @Published var gradientColors: [Color] = [Color(.systemGray5), Color(.systemGray3)]
    @Published var trackDuration: TimeInterval = 0
    
    var currentTime: TimeInterval {
        get { PlaybackTime.shared.currentTime }
        set { PlaybackTime.shared.currentTime = newValue }
    }
    
    @Published var currentTitle: String = ""
    @Published var currentArtist: String = ""
    
    private var timer: AnyCancellable?
    private var cancellables = Set<AnyCancellable>()
    private let systemVolumeView = MPVolumeView(frame: .zero)

    var activeBaseQueue: [Track] {
        baseQueue.isEmpty ? tracks : baseQueue
    }

    var currentList: [Track] {
        return shuffleOn ? shuffledTracks : activeBaseQueue
    }

    var currentTrack: Track? {
        guard !currentList.isEmpty && currentTrackIndex < currentList.count else { return nil }
        return currentList[currentTrackIndex]
    }

    func isCurrentTrack(_ url: URL) -> Bool {
        if let playing = audioPlayer?.url, playing.lastPathComponent == url.lastPathComponent {
            return true
        }
        if isLoadingTrack, let current = currentTrack, current.url.lastPathComponent == url.lastPathComponent {
            return true
        }
        return false
    }

    var artists: [ArtistGroup] {
        let grouped = Dictionary(grouping: tracks) { track in
            let normalized = track.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? "локальный файл" : normalized
        }
        return grouped.map { key, artistTracks in
            let displayName = artistTracks.first?.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (displayName?.isEmpty == false) ? displayName! : "Локальный файл"
            let sortedTracks = artistTracks.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            let artistAlbums = Self.buildAlbums(from: sortedTracks)
            return ArtistGroup(id: key, name: name, tracks: sortedTracks, albums: artistAlbums)
        }
        .sorted { a, b in
            let aUnknown = a.id == "локальный файл"
            let bUnknown = b.id == "локальный файл"
            if aUnknown != bUnknown { return !aUnknown }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    var albums: [AlbumGroup] {
        Self.buildAlbums(from: tracks)
    }

    private static func buildAlbums(from sourceTracks: [Track]) -> [AlbumGroup] {
        let grouped = Dictionary(grouping: sourceTracks) { track in
            let normalized = track.album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized.isEmpty ? "неизвестный альбом" : normalized
        }
        return grouped.map { key, albumTracks in
            let rawTitle = albumTracks.first?.album.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? "Неизвестный альбом" : rawTitle
            let uniqueArtists = Set(albumTracks.map { $0.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            let artistDisplay: String
            if uniqueArtists.count == 1, let firstArtist = albumTracks.first?.artist {
                artistDisplay = firstArtist
            } else {
                artistDisplay = "Разные исполнители"
            }
            let sortedTracks = albumTracks.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            return AlbumGroup(id: key, title: title, artistDisplay: artistDisplay, tracks: sortedTracks)
        }
        .sorted { a, b in
            let aUnknown = a.id == "неизвестный альбом"
            let bUnknown = b.id == "неизвестный альбом"
            if aUnknown != bUnknown { return !aUnknown }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
    }

    override init() {
        super.init()
        setupSession()
        setupRemoteCommands()
        loadTracksFromDisk()
        setupVolumeObservation()
        setupInterruptionObserving()
        
        DispatchQueue.main.async {
            self.syncVolumeWithCurrentMode()
        }
    }
    
    func setupSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { print("Session error: \(error)") }
    }

    func loadTracksFromDisk() {
        let fileManager = FileManager.default
        guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        do {
            let content = try fileManager.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)
            let audioFiles = content.filter { ["mp3", "m4a", "wav", "aac", "flac"].contains($0.pathExtension.lowercased()) }
            
            var loadedTracks: [Track] = []
            
            for url in audioFiles {
                let asset = AVAsset(url: url)
                var title = url.lastPathComponent
                var artist = "Локальный файл"
                var album = "Неизвестный альбом"
                
                for item in asset.metadata {
                    guard let key = item.commonKey else { continue }
                    if key == .commonKeyTitle, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                        title = val
                    }
                    if key == .commonKeyArtist, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                        artist = val
                    }
                    if key == .commonKeyAlbumName, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                        album = val
                    }
                }

                if let override = TrackMetadataManager.shared.override(for: url) {
                    title = override.title
                    artist = override.artist
                    if let overrideAlbum = override.album, !overrideAlbum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        album = overrideAlbum
                    }
                }

                loadedTracks.append(Track(url: url, title: title, artist: artist, album: album, isFromTelegram: false))
            }

            // Добавляем закэшированные треки из Telegram
            loadedTracks.append(contentsOf: TelegramManager.shared.buildLibraryTracks())
            
            DispatchQueue.main.async {
                let sorted = loadedTracks.sorted {
                    $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                self.tracks = sorted
                let lookup = Dictionary(uniqueKeysWithValues: sorted.map { ($0.url, $0) })
                if !self.baseQueue.isEmpty {
                    self.baseQueue = self.baseQueue.compactMap { lookup[$0.url] }
                }
                if !self.shuffledTracks.isEmpty {
                    self.shuffledTracks = self.shuffledTracks.compactMap { lookup[$0.url] }
                }
                if self.shuffledTracks.isEmpty || !self.shuffleOn {
                    self.updateShuffledList()
                }
                if let playingURL = self.audioPlayer?.url,
                   let idx = self.currentList.firstIndex(where: { $0.url.lastPathComponent == playingURL.lastPathComponent }) {
                    self.currentTrackIndex = idx
                } else if self.currentTrackIndex >= self.currentList.count {
                    self.currentTrackIndex = 0
                }
            }
        } catch { print("Disk error: \(error)") }
    }
    
    /// Возвращает название, исполнителя и альбом, прочитанные напрямую из тегов файла (без пользовательских правок)
    func originalMetadata(for url: URL) -> (title: String, artist: String, album: String) {
        let asset = AVAsset(url: url)
        var title = url.lastPathComponent
        var artist = "Локальный файл"
        var album = "Неизвестный альбом"
        for item in asset.metadata {
            guard let key = item.commonKey else { continue }
            if key == .commonKeyTitle, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                title = val
            }
            if key == .commonKeyArtist, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                artist = val
            }
            if key == .commonKeyAlbumName, let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                album = val
            }
        }
        return (title, artist, album)
    }

    /// Сохраняет отредактированные метаданные (название/исполнитель/альбом) для трека и обновляет UI
    func updateMetadata(title: String, artist: String, album: String, for url: URL) {
        TrackMetadataManager.shared.setMetadata(title: title, artist: artist, album: album, for: url)
        loadTracksFromDisk()

        if audioPlayer?.url?.lastPathComponent == url.lastPathComponent {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            currentTitle = trimmedTitle.isEmpty ? url.lastPathComponent : trimmedTitle
            currentArtist = trimmedArtist.isEmpty ? "Локальный файл" : trimmedArtist
            updateNowPlaying()
        }
    }

    /// Сбрасывает пользовательские метаданные обратно к исходным тегам файла
    func resetMetadata(for url: URL) {
        TrackMetadataManager.shared.resetMetadata(for: url)
        loadTracksFromDisk()

        if audioPlayer?.url?.lastPathComponent == url.lastPathComponent {
            let original = originalMetadata(for: url)
            currentTitle = original.title
            currentArtist = original.artist
            updateNowPlaying()
        }
    }

    /// Сохраняет пользовательскую обложку для трека и обновляет UI, если он играет сейчас
    func updateArtwork(_ image: UIImage, for url: URL) {
        ArtworkManager.shared.setArtwork(image, for: url)
        if audioPlayer?.url?.lastPathComponent == url.lastPathComponent {
            currentArtwork = image
            gradientColors = image.extractGradientColors()
            updateNowPlaying()
        }
    }

    /// Удаляет пользовательскую обложку и возвращается к обложке из тегов файла (если есть)
    func removeCustomArtwork(for url: URL) {
        ArtworkManager.shared.removeArtwork(for: url)
        if audioPlayer?.url?.lastPathComponent == url.lastPathComponent {
            fetchArtwork(for: url)
            updateNowPlaying()
        }
    }

    func importTracks(from urls: [URL]) {
        let fileManager = FileManager.default
        guard let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

        var lrcURLs: [URL] = []
        var audioURLs: [URL] = []

        for url in urls {
            if url.pathExtension.lowercased() == "lrc" { lrcURLs.append(url) }
            else { audioURLs.append(url) }
        }

        for url in audioURLs {
            let accessing = url.startAccessingSecurityScopedResource()
            let dest = docs.appendingPathComponent(url.lastPathComponent)
            try? fileManager.copyItem(at: url, to: dest)
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        for lrcURL in lrcURLs {
            let accessing = lrcURL.startAccessingSecurityScopedResource()
            defer { if accessing { lrcURL.stopAccessingSecurityScopedResource() } }
            guard let content = try? String(contentsOf: lrcURL, encoding: .utf8) else { continue }
            let baseName = lrcURL.deletingPathExtension().lastPathComponent
            if let matchURL = findAudioURL(for: baseName, in: docs) {
                let lines = LyricsManager.shared.parseLRC(content)
                LyricsManager.shared.setLyrics(lines, for: matchURL)
            }
        }

        loadTracksFromDisk()
    }

    private func findAudioURL(for baseName: String, in directory: URL) -> URL? {
        for ext in ["mp3", "m4a", "wav", "flac", "aac"] {
            let url = directory.appendingPathComponent(baseName + "." + ext)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    func deleteTrack(at offsets: IndexSet) {
        offsets.forEach {
            let track = tracks[$0]
            if track.isFromTelegram {
                TelegramManager.shared.removeDownloadedFile(for: track.url)
            } else {
                try? FileManager.default.removeItem(at: track.url)
                PlaylistManager.shared.removeDeletedTrackReferences(for: track.url)
            }
        }
        loadTracksFromDisk()
    }

    func deleteTrack(track: Track) {
        if track.isFromTelegram {
            TelegramManager.shared.removeDownloadedFile(for: track.url)
        } else {
            try? FileManager.default.removeItem(at: track.url)
            PlaylistManager.shared.removeDeletedTrackReferences(for: track.url)
        }
        loadTracksFromDisk()
    }

    func deleteAllTracks() {
        audioPlayer?.stop()
        isPlaying = false
        
        for track in tracks where !track.isFromTelegram {
            try? FileManager.default.removeItem(at: track.url)
        }
        TelegramManager.shared.clearTempCache()
        TelegramManager.shared.clearAllPermanentDownloads()
        PlaylistManager.shared.removeAllTrackReferences()
        loadTracksFromDisk()
        
        DispatchQueue.main.async {
            self.baseQueue.removeAll()
            self.shuffledTracks.removeAll()
            self.currentArtwork = nil
            self.gradientColors = [Color(.systemGray5), Color(.systemGray4), Color(.systemGray3)]
            self.currentTitle = ""
            self.currentArtist = ""
            self.currentTime = 0
            self.trackDuration = 0
            self.currentTrackIndex = 0
            self.isLoadingTrack = false
            self.updateNowPlaying()
        }
    }

    private func updateShuffledList() {
        let source = activeBaseQueue
        shuffledTracks = source.shuffled()
        if let playingURL = audioPlayer?.url,
           let newIndex = shuffledTracks.firstIndex(where: { $0.url.lastPathComponent == playingURL.lastPathComponent }) {
            currentTrackIndex = newIndex
        }
    }

    func playShuffled(in list: [Track]) {
        guard !list.isEmpty else { return }
        baseQueue = list
        shuffledTracks = list.shuffled()
        shuffleOn = true
        playTrack(at: 0, in: nil)
    }

    func playTrack(at index: Int, in list: [Track]? = nil) {
        if let list = list {
            guard !list.isEmpty else { return }
            let clamped = max(0, min(index, list.count - 1))
            baseQueue = list
            if shuffleOn {
                let picked = list[clamped]
                var rest = list
                rest.remove(at: clamped)
                shuffledTracks = [picked] + rest.shuffled()
                currentTrackIndex = 0
            } else {
                currentTrackIndex = clamped
            }
        } else {
            let activeList = currentList
            guard !activeList.isEmpty else { return }
            currentTrackIndex = max(0, min(index, activeList.count - 1))
        }
        
        let activeList = currentList
        guard !activeList.isEmpty && currentTrackIndex < activeList.count else { return }
        let track = activeList[currentTrackIndex]
        let token = UUID()
        pendingPlayToken = token

        if track.isFromTelegram {
            if let localURL = TelegramManager.shared.existingPlayableURL(for: track.url) {
                isLoadingTrack = false
                startPlayback(of: track, fileURL: localURL, activeList: activeList, trackIndex: currentTrackIndex)
            } else {
                // Показываем трек сразу, грузим файл из Telegram (постоянно или во временный кэш)
                audioPlayer?.onFinishPlaying = nil
                audioPlayer?.stop()
                isPlaying = false
                isLoadingTrack = true
                currentTitle = track.title
                currentArtist = track.artist
                fetchArtwork(for: track.url)

                let savePermanent = TelegramManager.shared.autoDownloadPermanent
                let capturedIndex = currentTrackIndex
                Task {
                    do {
                        let resolvedURL = try await TelegramManager.shared.ensureTrackFile(
                            for: track.url,
                            permanent: savePermanent,
                            priority: 32
                        )
                        await MainActor.run {
                            guard self.pendingPlayToken == token else { return }
                            self.isLoadingTrack = false
                            self.startPlayback(of: track, fileURL: resolvedURL, activeList: activeList, trackIndex: capturedIndex)
                        }
                    } catch {
                        print("Telegram download error: \(error)")
                        await MainActor.run {
                            guard self.pendingPlayToken == token else { return }
                            self.isLoadingTrack = false
                        }
                    }
                }
            }
        } else {
            isLoadingTrack = false
            startPlayback(of: track, fileURL: track.url, activeList: activeList, trackIndex: currentTrackIndex)
        }
    }

    private func startPlayback(of track: Track, fileURL: URL, activeList: [Track], trackIndex: Int) {
        do {
            audioPlayer?.onFinishPlaying = nil // Clear old callback securely
            audioPlayer?.stop() // Prevent ghostly double playback
            
            audioPlayer = try AVAudioPlayerWithEQ(contentsOf: fileURL)
            
            audioPlayer?.onFinishPlaying = { [weak self] in
                guard let self = self else { return }
                if self.repeatMode == .one {
                    self.seek(to: 0)
                    self.audioPlayer?.play()
                    self.isPlaying = true
                }
                else if self.repeatMode == .all || self.currentTrackIndex < self.currentList.count - 1 {
                    self.nextTrack()
                }
                else {
                    self.isPlaying = false
                    self.updateNowPlaying()
                }
            }
            
            if !UserDefaults.standard.bool(forKey: "controlSystemVolume") {
                audioPlayer?.volume = volume
            } else {
                audioPlayer?.volume = 1.0
            }
            
            audioPlayer?.play()
            isPlaying = true
            trackDuration = audioPlayer?.duration ?? 0
            
            self.currentTitle = track.title
            self.currentArtist = track.artist
            fetchArtwork(for: track.url)
            
            startTimer()
            updateNowPlaying()

            // В фоне предзагружаем ±2 соседних Telegram-трека из текущей очереди
            TelegramManager.shared.prefetchNeighbors(around: trackIndex, in: activeList)
        } catch { print("Play error: \(error)") }
    }

    /// Гарантированно запускает воспроизведение (в отличие от playPause не переключает, а именно включает)
    func resume() {
        guard audioPlayer?.isPlaying != true else {
            updateNowPlaying() // на случай, если реальное состояние уже совпадает, а система разошлась
            return
        }
        // Fix: restart track from 0 if it's over
        if currentTime >= trackDuration - 0.5 && trackDuration > 0 {
            seek(to: 0)
        }
        audioPlayer?.play()
        isPlaying = true
        startTimer()
        updateNowPlaying()
    }

    /// Гарантированно ставит на паузу (в отличие от playPause не переключает, а именно останавливает)
    func pause() {
        guard audioPlayer?.isPlaying == true else {
            updateNowPlaying()
            return
        }
        audioPlayer?.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func playPause() {
        if audioPlayer?.isPlaying == true {
            pause()
        } else {
            resume()
        }
    }

    func nextTrack() {
        if currentList.isEmpty { return }
        playTrack(at: (currentTrackIndex + 1) % currentList.count)
    }

    func prevTrack() {
        if currentList.isEmpty { return }
        if (audioPlayer?.currentTime ?? 0) > 3.0 { seek(to: 0); return }
        playTrack(at: (currentTrackIndex - 1 + currentList.count) % currentList.count)
    }

    func seek(to time: TimeInterval) {
        audioPlayer?.seek(to: time)
        currentTime = time
        updateNowPlaying()
    }

    func toggleShuffle() { shuffleOn.toggle() }
    func toggleRepeat() { repeatMode = RepeatMode(rawValue: (repeatMode.rawValue + 1) % RepeatMode.allCases.count) ?? .none }

    private func startTimer() {
        timer?.cancel()
        var tickCount = 0
        timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self = self else { return }
            PlaybackTime.shared.currentTime = self.audioPlayer?.currentTime ?? 0

            // Раз в секунду сверяем реальное состояние плеера с тем, что показывает системе.
            // Это подстраховка на случай, если прерывание/смена маршрута звука не были отловлены
            // явным обработчиком — лок-скрин и центр управления не должны "застревать" на паузе.
            tickCount += 1
            if tickCount % 20 == 0 {
                self.syncNowPlayingIfNeeded()
            }
        }
    }

    private func syncNowPlayingIfNeeded() {
        let actuallyPlaying = audioPlayer?.isPlaying ?? false
        if actuallyPlaying != isPlaying {
            isPlaying = actuallyPlaying
        }
        updateNowPlaying()
    }

    private func fetchArtwork(for url: URL) {
        let hadArtwork = (self.currentArtwork != nil)
        var resolvedImage: UIImage? = nil
        var isLowRes = false

        if let custom = ArtworkManager.shared.artwork(for: url) {
            resolvedImage = custom
            isLowRes = false
        } else {
            if let localURL = TelegramManager.shared.existingPlayableURL(for: url) {
                let asset = AVAsset(url: localURL)
                for item in asset.metadata where item.commonKey == .commonKeyArtwork {
                    if let data = item.dataValue, let img = UIImage(data: data) {
                        resolvedImage = img
                        isLowRes = false
                        break
                    }
                }
            }
            if resolvedImage == nil && TelegramManager.shared.isTelegramTrack(url),
               let thumb = TelegramManager.shared.thumbnailImage(for: url) {
                resolvedImage = thumb
                // Мини-обложка Telegram (~40×40) считается низким качеством, пока файл не скачан
                isLowRes = (TelegramManager.shared.existingPlayableURL(for: url) == nil)
            }
        }

        if let img = resolvedImage {
            let apply = {
                self.currentArtwork = img
                self.isArtworkLowRes = isLowRes
                self.gradientColors = img.extractGradientColors()
            }
            if hadArtwork && !isLowRes {
                withAnimation(.easeOut(duration: 0.45)) { apply() }
            } else {
                apply()
            }
        } else {
            self.currentArtwork = nil
            self.isArtworkLowRes = false
            self.gradientColors = [Color(.systemGray5), Color(.systemGray4), Color(.systemGray3)]
        }
    }

    func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPMediaItemPropertyArtist: currentArtist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: audioPlayer?.currentTime ?? 0,
            MPMediaItemPropertyPlaybackDuration: trackDuration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        
        if let image = currentArtwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in
                return image
            }
        }
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // Помимо словаря nowPlayingInfo, система также ориентируется на playbackState —
        // без него лок-скрин/центр управления иногда "застревают" на паузе после прерываний.
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        // Явно play/pause, а не toggle: если система уже разошлась с реальным состоянием,
        // нажатие "play" должно гарантированно запускать воспроизведение (и наоборот),
        // а не переключать в случайную сторону.
        center.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.nextTrack(); return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in self?.prevTrack(); return .success }
    }
    
    /// Слушает прерывания аудиосессии (звонки, Siri, будильники, другие приложения) и смену
    /// маршрута звука (наушники/AirPlay), чтобы состояние приложения и системный плеер не расходились.
    private func setupInterruptionObserving() {
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] notification in
                self?.handleInterruption(notification)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] _ in
                self?.syncNowPlayingIfNeeded()
            }
            .store(in: &cancellables)
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }

        switch type {
        case .began:
            // Система сама остановила звук (звонок, Siri и т.п.) — синхронизируем состояние сразу,
            // не дожидаясь периодической проверки.
            isPlaying = false
            updateNowPlaying()

        case .ended:
            var shouldResume = false
            if let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
            }

            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                print("Не удалось повторно активировать аудиосессию: \(error)")
            }

            if shouldResume {
                audioPlayer?.play()
                isPlaying = true
            } else {
                isPlaying = false
            }
            updateNowPlaying()

        @unknown default:
            break
        }
    }
    
    private func applyVolumeChange() {
        let controlSystem = UserDefaults.standard.bool(forKey: "controlSystemVolume")
        if controlSystem {
            setSystemVolume(volume)
        } else {
            audioPlayer?.volume = volume
        }
    }
    
    func syncVolumeWithCurrentMode() {
        let controlSystem = UserDefaults.standard.bool(forKey: "controlSystemVolume")
        if controlSystem {
            self.volume = AVAudioSession.sharedInstance().outputVolume
            audioPlayer?.volume = 1.0
        } else {
            if let player = audioPlayer {
                self.volume = player.volume
            }
        }
    }
    
    private func setSystemVolume(_ value: Float) {
        let slider = systemVolumeView.subviews.first(where: { $0 is UISlider }) as? UISlider
        DispatchQueue.main.async {
            slider?.value = value
        }
    }
    
    private func setupVolumeObservation() {
        NotificationCenter.default.publisher(for: NSNotification.Name("AVSystemController_SystemVolumeDidChangeNotification"))
            .sink { [weak self] notification in
                guard let self = self else { return }
                if UserDefaults.standard.bool(forKey: "controlSystemVolume") {
                    if let volumeValue = notification.userInfo?["AVSystemController_AudioVolumeNotificationParameter"] as? Float {
                        DispatchQueue.main.async {
                            self.volume = volumeValue
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }
    
    func applyEQChanges() {
        audioPlayer?.updateEQSettings()
    }
    
    func currentAudioLevels() -> (bass: Float, overall: Float) {
        guard isPlaying, let player = audioPlayer else { return (0, 0) }
        return player.currentAudioLevels()
    }
}

// MARK: - Вертикальный ползунок эквалайзера в стиле аудио-консоли
struct VerticalSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = -12...12
    let label: String
    
    var body: some View {
        VStack(spacing: 8) {
            Text(String(format: "%+.1f", value))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.gray)
                .frame(width: 48)
            
            GeometryReader { geo in
                let height = geo.size.height
                let pct = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
                
                ZStack(alignment: .bottom) {
                    Capsule()
                        .fill(Color.primary.opacity(0.1))
                        .frame(width: 6)
                    
                    Capsule()
                        .fill(Color.red)
                        .frame(width: 6, height: max(0, min(height, height * pct)))
                    
                    Circle()
                        .fill(Color.white)
                        .frame(width: 18, height: 18)
                        .shadow(color: Color.black.opacity(0.25), radius: 2)
                        .offset(y: -height * pct + 9)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .padding(.vertical, 9)
                .animation(.interactiveSpring(response: 0.35, dampingFraction: 0.75), value: value)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let touchY = gesture.location.y
                            let percent = 1 - min(max(touchY / height, 0), 1)
                            value = Double(percent) * (range.upperBound - range.lowerBound) + range.lowerBound
                        }
                )
            }
            .frame(height: 140)
            
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundColor(.primary)
        }
        .frame(width: 44)
    }
}

// MARK: - Экран настройки эквалайзера
struct EqualizerSettingsView: View {
    @AppStorage("eq_enabled") private var isEqEnabled: Bool = false
    @AppStorage("selected_eq_preset") private var selectedPresetName: String = "Обычный (Flat)"
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    
    @AppStorage("eq_band_0") private var band0: Double = 0.0
    @AppStorage("eq_band_1") private var band1: Double = 0.0
    @AppStorage("eq_band_2") private var band2: Double = 0.0
    @AppStorage("eq_band_3") private var band3: Double = 0.0
    @AppStorage("eq_band_4") private var band4: Double = 0.0
    @AppStorage("eq_band_5") private var band5: Double = 0.0
    @AppStorage("eq_band_6") private var band6: Double = 0.0
    @AppStorage("eq_band_7") private var band7: Double = 0.0
    @AppStorage("eq_band_8") private var band8: Double = 0.0
    @AppStorage("eq_band_9") private var band9: Double = 0.0
    
    private let frequencies = ["32Гц", "64Гц", "125Гц", "250Гц", "500Гц", "1кГц", "2кГц", "4кГц", "8кГц", "16кГц"]
    
    private func bandBinding(for index: Int) -> Binding<Double> {
        Binding(
            get: {
                switch index {
                case 0: return band0; case 1: return band1; case 2: return band2
                case 3: return band3; case 4: return band4; case 5: return band5
                case 6: return band6; case 7: return band7; case 8: return band8
                case 9: return band9; default: return 0.0
                }
            },
            set: { newValue in
                switch index {
                case 0: band0 = newValue; case 1: band1 = newValue; case 2: band2 = newValue
                case 3: band3 = newValue; case 4: band4 = newValue; case 5: band5 = newValue
                case 6: band6 = newValue; case 7: band7 = newValue; case 8: band8 = newValue
                case 9: band9 = newValue; default: break
                }
                selectedPresetName = "Вручную"
                MusicManager.shared.applyEQChanges()
            }
        )
    }
    
    var body: some View {
        Form {
            Section {
                Toggle("Включить эквалайзер", isOn: $isEqEnabled)
                    .onChange(of: isEqEnabled) { _ in
                        MusicManager.shared.applyEQChanges()
                    }
            }
            
            if isEqEnabled {
                Section(header: Text("Параметрические полосы")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(0..<10, id: \.self) { index in
                                VerticalSlider(value: bandBinding(for: index), label: frequencies[index])
                            }
                        }
                        .padding(.vertical, 10)
                    }
                }
                
                Section(header: Text("Популярные пресеты")) {
                    List {
                        ForEach(eqPresets) { preset in
                            HStack {
                                Text(preset.name)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Spacer()
                                if selectedPresetName == preset.name {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.red)
                                        .font(.subheadline.bold())
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                applyPreset(preset)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Эквалайзер")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(appTheme.colorScheme)
    }
    
    private func applyPreset(_ preset: EQPreset) {
        withAnimation {
            selectedPresetName = preset.name
            band0 = preset.gains[0]; band1 = preset.gains[1]; band2 = preset.gains[2]
            band3 = preset.gains[3]; band4 = preset.gains[4]; band5 = preset.gains[5]
            band6 = preset.gains[6]; band7 = preset.gains[7]; band8 = preset.gains[8]
            band9 = preset.gains[9]
        }
        MusicManager.shared.applyEQChanges()
    }
}

// MARK: - Синхронизированный просмотр текста
struct LyricsView: View {
    let lyrics: [LyricLine]
    let currentTime: TimeInterval
    var isImmersive: Bool = false
    var onSeek: ((TimeInterval) -> Void)? = nil
    var onScroll: (() -> Void)? = nil
    var onTap: (() -> Void)? = nil

    @AppStorage("lyricsFontSize") private var lyricsFontSize: Double = 34.0
    @AppStorage("karaokeModeEnabled") private var karaokeModeEnabled: Bool = true
    
    @State private var isUserScrolling = false
    @State private var resetTask: DispatchWorkItem? = nil

    private var activeIndex: Int? {
        guard lyrics.contains(where: { $0.time >= 0 }) else { return nil }
        var result: Int? = nil
        for (i, line) in lyrics.enumerated() where line.time >= 0 && line.time <= currentTime {
            result = i
        }
        return result
    }

    private var displayIndex: Int? { isUserScrolling ? nil : activeIndex }

    private func opacity(for i: Int) -> Double {
        guard let cur = displayIndex else { return 0.65 }
        switch abs(i - cur) {
        case 0: return 1.0
        case 1: return 0.5
        case 2: return 0.3
        default: return 0.15
        }
    }

    private func blurRadius(for i: Int) -> CGFloat {
        guard let cur = displayIndex else { return 0 }
        switch abs(i - cur) {
        case 0: return 0
        case 1: return 0.8
        case 2: return 1.5
        default: return 2.2
        }
    }

    private func scale(for i: Int) -> CGFloat {
        guard let cur = displayIndex else { return 1 }
        switch abs(i - cur) {
        case 0: return 1.08
        default: return 1.0
        }
    }

    private func progress(for index: Int) -> Double {
        let currentLineTime = lyrics[index].time
        let nextLineTime: Double
        
        if index + 1 < lyrics.count, lyrics[index + 1].time >= 0 {
            nextLineTime = lyrics[index + 1].time
        } else {
            nextLineTime = currentLineTime + 8.0
        }
        
        let duration = min(nextLineTime - currentLineTime, 8.0)
        guard duration > 0 else { return 1.0 }
        
        let p = (currentTime - currentLineTime) / duration
        return max(0, p)
    }

    private func karaokeText(for line: String, progress: Double, isActiveLine: Bool) -> Text {
        guard isActiveLine && karaokeModeEnabled else {
            return Text(line).foregroundColor(.primary)
        }
        
        let chars = Array(line)
        let total = Double(max(1, chars.count))
        var result = Text("")
        
        for (index, char) in chars.enumerated() {
            let start = Double(index) / total
            let end = Double(index + 1) / total
            
            let opacity: Double
            if progress <= start {
                opacity = 0.35
            } else if progress >= end {
                opacity = 1.0
            } else {
                let fillRatio = (progress - start) / (end - start)
                opacity = 0.35 + (0.65 * fillRatio)
            }
            
            result = result + Text(String(char)).foregroundColor(Color.primary.opacity(opacity))
        }
        return result
    }
    
    private func karaokeGlowText(for line: String, progress: Double) -> Text {
        let chars = Array(line)
        let total = Double(max(1, chars.count))
        var result = Text("")
        
        for (index, char) in chars.enumerated() {
            let start = Double(index) / total
            let end = Double(index + 1) / total
            let center = (start + end) / 2.0
            
            let glowSpread = max(0.15, 2.5 / total)
            let distance = abs(progress - center)
            let opacity: Double = distance < glowSpread ? 1.0 - (distance / glowSpread) : 0.0
            
            result = result + Text(String(char)).foregroundColor(Color.primary.opacity(opacity))
        }
        return result
    }

    private func scheduleReset() {
        resetTask?.cancel()
        let task = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.4)) { isUserScrolling = false }
        }
        resetTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: task)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 24) {
                    ForEach(Array(lyrics.enumerated()), id: \.element.id) { i, line in
                        let isActive = displayIndex == i
                        let currentProgress = progress(for: i)
                        
                        ZStack {
                            karaokeText(for: line.text, progress: currentProgress, isActiveLine: isActive)
                            
                            if isActive && karaokeModeEnabled {
                                karaokeGlowText(for: line.text, progress: currentProgress)
                                    .blur(radius: 7)
                                    .opacity(0.85)
                                    .scaleEffect(1.02)
                            }
                        }
                        .font(.system(size: CGFloat(lyricsFontSize), weight: .heavy, design: .rounded))
                        .lineSpacing(4)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 30)
                        .opacity(opacity(for: i))
                        .blur(radius: blurRadius(for: i))
                        .scaleEffect(scale(for: i), anchor: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(line.id)
                        .animation(.spring(response: 0.38, dampingFraction: 0.78), value: displayIndex)
                        .onTapGesture {
                            guard line.time >= 0 else {
                                onTap?()
                                return
                            }
                            onSeek?(line.time)
                            onTap?()
                            resetTask?.cancel()
                            withAnimation(.easeInOut(duration: 0.3)) { isUserScrolling = false }
                        }
                    }
                }
                .padding(.vertical, 80)
                .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height)
            }
            .background(Color.clear.contentShape(Rectangle()).onTapGesture { onTap?() })
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { _ in
                        onScroll?()
                        resetTask?.cancel()
                        if !isUserScrolling {
                            withAnimation(.easeInOut(duration: 0.25)) { isUserScrolling = true }
                        }
                    }
                    .onEnded { _ in
                        onScroll?()
                        scheduleReset()
                    }
            )
            .onChange(of: activeIndex) { newIndex in
                guard !isUserScrolling, let idx = newIndex, lyrics.indices.contains(idx) else { return }
                withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                    proxy.scrollTo(lyrics[idx].id, anchor: .center)
                }
            }
            .onChange(of: isUserScrolling) { scrolling in
                guard !scrolling, let idx = activeIndex, lyrics.indices.contains(idx) else { return }
                withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                    proxy.scrollTo(lyrics[idx].id, anchor: .center)
                }
            }
        }
    }
}

// MARK: - Редактор текста
struct LyricsEditorView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @ObservedObject var lyricsManager = LyricsManager.shared

    let trackURL: URL
    let trackTitle: String
    let trackArtist: String

    @State private var editorText: String = ""
    @State private var showLRCPicker = false
    @State private var showDeleteAlert = false
    @State private var importBanner: String? = nil
    @State private var isFetchingOnline = false

    init(trackURL: URL, trackTitle: String, trackArtist: String) {
        self.trackURL = trackURL
        self.trackTitle = trackTitle
        self.trackArtist = trackArtist
        UITextView.appearance().backgroundColor = .clear
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button(action: fetchOnline) {
                            if isFetchingOnline {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                    .frame(width: 20, height: 20)
                            } else {
                                Label("Найти в сети", systemImage: "network")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.blue)
                        .cornerRadius(10)
                        .disabled(isFetchingOnline)
                        
                        Button(action: { showLRCPicker = true }) {
                            Label("Импорт LRC", systemImage: "doc.badge.plus")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(Color.red)
                                .cornerRadius(10)
                        }
                        
                        if !editorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button(action: { showDeleteAlert = true }) {
                                Image(systemName: "trash")
                                    .foregroundColor(.white)
                                    .padding(9)
                                    .background(Color.gray.opacity(0.5))
                                    .cornerRadius(10)
                            }
                        }
                        Spacer()
                        if editorText.contains("[") && editorText.contains(":") {
                            Label("LRC", systemImage: "timer")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.orange)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.orange.opacity(0.12))
                                .cornerRadius(6)
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 12)

                if let banner = importBanner {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill").foregroundColor(.blue)
                        Text(banner).font(.caption).foregroundColor(.blue)
                        Spacer()
                    }
                    .padding(.horizontal).padding(.bottom, 8)
                    .transition(.opacity)
                }

                Divider()

                ZStack(alignment: .topLeading) {
                    if editorText.isEmpty {
                        Text("Введите текст песни вручную, или вставьте LRC-содержимое с временными метками вида [01:23.45]…")
                            .foregroundColor(.gray.opacity(0.6))
                            .font(.body)
                            .padding(.horizontal, 18).padding(.top, 14)
                    }
                    TextEditor(text: $editorText)
                        .font(.body)
                        .padding(.horizontal, 12).padding(.top, 6)
                        .background(Color.clear)
                }
                .background(Color(UIColor.systemBackground))
            }
            .navigationTitle(trackTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: saveAndDismiss) {
                        Text("Сохранить").fontWeight(.bold)
                    }
                }
            }
            .alert("Очистить текст?", isPresented: $showDeleteAlert) {
                Button("Отмена", role: .cancel) {}
                Button("Очистить", role: .destructive) {
                    editorText = ""
                    lyricsManager.deleteLyrics(for: trackURL)
                }
            }
            .fileImporter(
                isPresented: $showLRCPicker,
                allowedContentTypes: [UTType(filenameExtension: "lrc") ?? .plainText],
                allowsMultipleSelection: false
            ) { result in
                importLRCFile(result: result)
            }
        }
        .onAppear {
            let lines = lyricsManager.lyrics(for: trackURL)
            editorText = lines.isEmpty ? "" : lyricsManager.lrcText(for: lines)
        }
        .preferredColorScheme(appTheme.colorScheme)
    }

    private func saveAndDismiss() {
        let trimmed = editorText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            lyricsManager.deleteLyrics(for: trackURL)
        } else if trimmed.contains("[") {
            let parsed = lyricsManager.parseLRC(trimmed)
            if parsed.contains(where: { $0.time >= 0 }) {
                lyricsManager.setLyrics(parsed, for: trackURL)
            } else {
                savePlainText(trimmed)
            }
        } else {
            savePlainText(trimmed)
        }
        dismiss()
    }

    private func savePlainText(_ text: String) {
        let lines = text.components(separatedBy: "\n")
            .map { LyricLine(time: -1, text: $0) }
        lyricsManager.setLyrics(lines, for: trackURL)
    }

    private func importLRCFile(result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = lyricsManager.parseLRC(content)
        lyricsManager.setLyrics(lines, for: trackURL)
        editorText = lyricsManager.lrcText(for: lines)
        withAnimation { importBanner = "Импортирован: \(url.lastPathComponent)" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            withAnimation { importBanner = nil }
        }
    }
    
    private func fetchOnline() {
        isFetchingOnline = true
        Task {
            let foundLyrics = await lyricsManager.fetchLyricsFromLRCLib(title: trackTitle, artist: trackArtist)
            
            await MainActor.run {
                isFetchingOnline = false
                if let newText = foundLyrics, !newText.isEmpty {
                    editorText = newText
                    withAnimation { importBanner = "Текст успешно загружен!" }
                } else {
                    withAnimation { importBanner = "К сожалению, ничего не найдено 😔" }
                }
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    withAnimation { importBanner = nil }
                }
            }
        }
    }
}

// MARK: - Редактор метаданных трека
struct MetadataEditorView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var metadataManager = TrackMetadataManager.shared
    @ObservedObject var artworkManager = ArtworkManager.shared

    let trackURL: URL

    @State private var editedTitle: String = ""
    @State private var editedArtist: String = ""
    @State private var editedAlbum: String = ""
    @State private var previewArtwork: UIImage? = nil
    @State private var showResetAlert = false
    @State private var showImagePicker = false

    private var isSaveDisabled: Bool {
        editedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Обложка")) {
                    HStack(spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15))
                            if let image = previewArtwork {
                                Image(uiImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Image(systemName: "music.note")
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .clipped()

                        VStack(alignment: .leading, spacing: 10) {
                            Button(action: { showImagePicker = true }) {
                                Label("Выбрать из галереи", systemImage: "photo")
                            }
                            if artworkManager.hasCustomArtwork(for: trackURL) {
                                Button(role: .destructive, action: removeArtwork) {
                                    Label("Удалить обложку", systemImage: "trash")
                                }
                            }
                        }
                        .font(.subheadline)
                        Spacer()
                    }
                }

                Section(header: Text("Метаданные трека")) {
                    TextField("Название", text: $editedTitle)
                    TextField("Исполнитель", text: $editedArtist)
                    TextField("Альбом", text: $editedAlbum)
                }

                Section(header: Text("Файл")) {
                    InfoRow(title: "Имя файла", value: trackURL.lastPathComponent)
                    InfoRow(title: "Формат", value: trackURL.pathExtension.uppercased())
                }

                if metadataManager.hasOverride(for: trackURL) {
                    Section {
                        Button(role: .destructive, action: { showResetAlert = true }) {
                            Label("Сбросить к оригинальным данным", systemImage: "arrow.counterclockwise")
                        }
                    }
                }
            }
            .navigationTitle("Редактировать метаданные")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: saveAndDismiss) {
                        Text("Сохранить").fontWeight(.bold)
                    }
                    .disabled(isSaveDisabled)
                }
            }
            .alert("Сбросить метаданные?", isPresented: $showResetAlert) {
                Button("Отмена", role: .cancel) {}
                Button("Сбросить", role: .destructive) {
                    manager.resetMetadata(for: trackURL)
                    let original = manager.originalMetadata(for: trackURL)
                    editedTitle = original.title
                    editedArtist = original.artist
                    editedAlbum = original.album
                    dismiss()
                }
            } message: {
                Text("Название, исполнитель и альбом вернутся к значениям, прочитанным из файла.")
            }
            .sheet(isPresented: $showImagePicker) {
                ImagePicker { image in
                    previewArtwork = image
                    manager.updateArtwork(image, for: trackURL)
                }
            }
        }
        .onAppear {
            let original = manager.originalMetadata(for: trackURL)
            if let override = metadataManager.override(for: trackURL) {
                editedTitle = override.title
                editedArtist = override.artist
                editedAlbum = override.album ?? original.album
            } else {
                editedTitle = original.title
                editedArtist = original.artist
                editedAlbum = original.album
            }
            loadPreviewArtwork()
        }
        .preferredColorScheme(appTheme.colorScheme)
    }

    private func saveAndDismiss() {
        manager.updateMetadata(title: editedTitle, artist: editedArtist, album: editedAlbum, for: trackURL)
        dismiss()
    }

    private func removeArtwork() {
        manager.removeCustomArtwork(for: trackURL)
        loadPreviewArtwork()
    }

    private func loadPreviewArtwork() {
        if let custom = artworkManager.artwork(for: trackURL) {
            previewArtwork = custom
            return
        }
        previewArtwork = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let asset = AVAsset(url: trackURL)
            for item in asset.metadata where item.commonKey == .commonKeyArtwork {
                if let data = item.dataValue, let img = UIImage(data: data) {
                    DispatchQueue.main.async { self.previewArtwork = img }
                    return
                }
            }
        }
    }
}

struct TrackArtworkView: View {
    let url: URL?
    var cornerRadius: CGFloat = 8
    var placeholderIcon: String = "music.note"
    var placeholderSize: CGFloat = 18
    @ObservedObject private var telegram = TelegramManager.shared
    @State private var image: UIImage? = nil
    @State private var isLowRes: Bool = false

    private var shouldBlur: Bool {
        guard image != nil else { return false }
        if isLowRes { return true }
        if let url = url, telegram.isTelegramTrack(url),
           case .downloading = telegram.state(for: url) {
            return true
        }
        return false
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(shouldBlur ? 1.08 : 1.0)
                    .blur(radius: shouldBlur ? 6 : 0)
                    .animation(.easeOut(duration: 0.45), value: shouldBlur)
            } else {
                Image(systemName: placeholderIcon)
                    .foregroundColor(.gray)
                    .font(.system(size: placeholderSize))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear(perform: load)
        .onChange(of: url) { _ in load() }
        .onChange(of: url.map { telegram.state(for: $0) }) { _ in
            if let url = url,
               telegram.isTelegramTrack(url),
               telegram.existingPlayableURL(for: url) != nil,
               isLowRes {
                load()
            }
        }
    }

    private func load() {
        guard let url = url else {
            image = nil
            isLowRes = false
            return
        }
        if let cached = ArtworkManager.shared.cachedArtwork(for: url) {
            image = cached
            isLowRes = telegram.isTelegramTrack(url) && telegram.existingPlayableURL(for: url) == nil
            return
        }
        image = nil
        isLowRes = false
        ArtworkManager.shared.loadArtwork(for: url) { loaded in
            let lowRes = telegram.isTelegramTrack(url) && telegram.existingPlayableURL(for: url) == nil
            withAnimation(.easeOut(duration: 0.4)) {
                self.image = loaded
                self.isLowRes = lowRes
            }
        }
    }
}

struct PlaylistArtworkView: View {
    let tracks: [Track]
    var size: CGFloat = 50
    var cornerRadius: CGFloat = 8
    @State private var images: [UIImage] = []

    private var trackKey: String {
        tracks.prefix(4).map { $0.url.lastPathComponent }.joined(separator: "|")
    }

    var body: some View {
        ZStack {
            if images.count >= 4 {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Image(uiImage: images[0]).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: size / 2, height: size / 2).clipped()
                        Image(uiImage: images[1]).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: size / 2, height: size / 2).clipped()
                    }
                    HStack(spacing: 0) {
                        Image(uiImage: images[2]).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: size / 2, height: size / 2).clipped()
                        Image(uiImage: images[3]).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: size / 2, height: size / 2).clipped()
                    }
                }
            } else if let first = images.first {
                Image(uiImage: first)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(
                    colors: [Color.red.opacity(0.75), Color.pink.opacity(0.6)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "music.note.list")
                    .font(.system(size: size * 0.36, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: Color.black.opacity(0.1), radius: 3, y: 2)
        .onAppear(perform: loadImages)
        .onChange(of: trackKey) { _ in loadImages() }
    }

    private func loadImages() {
        let candidates = Array(tracks.prefix(8))
        guard !candidates.isEmpty else {
            images = []
            return
        }
        DispatchQueue.global(qos: .userInteractive).async {
            var collected: [UIImage] = []
            for track in candidates {
                if collected.count >= 4 { break }
                if let custom = ArtworkManager.shared.artwork(for: track.url) {
                    collected.append(custom)
                    continue
                }
                if let localURL = TelegramManager.shared.existingPlayableURL(for: track.url) {
                    let asset = AVAsset(url: localURL)
                    var added = false
                    for item in asset.metadata where item.commonKey == .commonKeyArtwork {
                        if let data = item.dataValue, let img = UIImage(data: data) {
                            collected.append(img)
                            added = true
                            break
                        }
                    }
                    if added { continue }
                }
                if track.isFromTelegram, let thumb = TelegramManager.shared.thumbnailImage(for: track.url) {
                    collected.append(thumb)
                }
            }
            DispatchQueue.main.async {
                self.images = collected
            }
        }
    }
}

struct PlayShuffleButtons: View {
    let onPlay: () -> Void
    let onShuffle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                    Text("Слушать")
                        .fontWeight(.semibold)
                }
                .font(.subheadline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.red)
                .cornerRadius(12)
            }

            Button(action: onShuffle) {
                HStack(spacing: 6) {
                    Image(systemName: "shuffle")
                    Text("Перемешать")
                        .fontWeight(.semibold)
                }
                .font(.subheadline)
                .foregroundColor(.red)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.red.opacity(0.12))
                .cornerRadius(12)
            }
        }
    }
}

struct CreatePlaylistSheet: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("appTheme") private var appTheme: AppTheme = .system

    let title: String
    let confirmTitle: String
    @State private var name: String
    let onSave: (String) -> Void

    init(title: String = "Новый плейлист", initialName: String = "", confirmTitle: String = "Создать", onSave: @escaping (String) -> Void) {
        self.title = title
        self.confirmTitle = confirmTitle
        self._name = State(initialValue: initialName)
        self.onSave = onSave
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Название")) {
                    TextField("Например, В дорогу", text: $name)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(confirmTitle) {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onSave(trimmed)
                        dismiss()
                    }
                    .font(.body.weight(.bold))
                    .disabled(!canSave)
                }
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
}

struct AddToPlaylistSheet: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @ObservedObject var playlistManager = PlaylistManager.shared

    let track: Track
    @State private var showCreatePlaylist = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button(action: { showCreatePlaylist = true }) {
                        Label("Новый плейлист…", systemImage: "plus.circle.fill")
                            .foregroundColor(.red)
                    }
                }

                if !playlistManager.playlists.isEmpty {
                    Section(header: Text("Плейлисты")) {
                        ForEach(playlistManager.playlists) { playlist in
                            let isIn = playlistManager.contains(track.url, in: playlist.id)
                            Button(action: {
                                playlistManager.toggleTrack(track.url, in: playlist.id)
                            }) {
                                HStack(spacing: 12) {
                                    Image(systemName: "music.note.list")
                                        .foregroundColor(.red)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(russianCount(playlist.trackFileNames.count, one: "трек", few: "трека", many: "треков"))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if isIn {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.red)
                                    } else {
                                        Image(systemName: "circle")
                                            .foregroundColor(.secondary.opacity(0.5))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Добавить в плейлист")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
            .sheet(isPresented: $showCreatePlaylist) {
                CreatePlaylistSheet { name in
                    if let created = playlistManager.createPlaylist(name: name) {
                        playlistManager.addTrack(track.url, to: created.id)
                    }
                }
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
}

struct AddTracksToPlaylistSheet: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var playlistManager = PlaylistManager.shared

    let playlistID: UUID
    @State private var searchText = ""

    private var filteredTracks: [Track] {
        guard !searchText.isEmpty else { return manager.tracks }
        return manager.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artist.localizedCaseInsensitiveContains(searchText) ||
            $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationView {
            Group {
                if manager.tracks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.system(size: 48, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Медиатека пуста")
                            .font(.headline)
                        Text("Сначала добавьте треки на главном экране")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    List {
                        ForEach(filteredTracks) { track in
                            let isIn = playlistManager.contains(track.url, in: playlistID)
                            Button(action: {
                                playlistManager.toggleTrack(track.url, in: playlistID)
                            }) {
                                HStack(spacing: 14) {
                                    TrackArtworkView(url: track.url)
                                        .frame(width: 44, height: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.title)
                                            .font(.system(size: 16))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.system(size: 13))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: isIn ? "checkmark.circle.fill" : "plus.circle")
                                        .font(.system(size: 22))
                                        .foregroundColor(isIn ? .red : .secondary.opacity(0.6))
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск треков")
                }
            }
            .navigationTitle("Добавить треки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
}

struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    let isPlaying: Bool
    @ObservedObject private var lyricsManager = LyricsManager.shared

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                TrackArtworkView(url: track.url, cornerRadius: 8)
                if lyricsManager.hasLyrics(for: track.url) {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "quote.bubble.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.white)
                                .padding(4)
                                .background(Color.black.opacity(0.6))
                                .clipShape(Circle())
                        }
                        Spacer()
                    }
                    .padding(3)
                }
            }
            .frame(width: 50, height: 50)
            .shadow(color: Color.black.opacity(0.1), radius: 3, y: 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.system(size: 16, weight: isCurrent ? .semibold : .regular))
                    .foregroundColor(isCurrent ? .red : .primary)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            TrackDownloadStatusBadge(track: track)
            if isCurrent && isPlaying {
                Image(systemName: "waveform").foregroundColor(.red)
            }
        }
        .padding(.vertical, 4)
    }
}


struct MiniPlayer: View {
    @ObservedObject var manager = MusicManager.shared
    @Binding var showFullPlayer: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider().background(Color.primary.opacity(0.1))
            HStack(spacing: 14) {
                ZStack {
                    if let image = manager.currentArtwork {
                        let shouldBlur = manager.isLoadingTrack || manager.isArtworkLowRes
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .scaleEffect(shouldBlur ? 1.1 : 1.0)
                            .blur(radius: shouldBlur ? 8 : 0)
                            .animation(.easeOut(duration: 0.45), value: shouldBlur)
                    } else {
                        Color.primary.opacity(0.1)
                        Image(systemName: "music.note").foregroundColor(.gray)
                    }
                }
                .frame(width: 48, height: 48).cornerRadius(6).clipped()
                .shadow(color: manager.gradientColors.first?.opacity(0.4) ?? .black.opacity(0.2), radius: 5, y: 3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.currentTitle)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    Text(manager.currentArtist)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                HStack(spacing: 20) {
                    Button(action: manager.playPause) {
                        if manager.isLoadingTrack {
                            ProgressView()
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: manager.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 22))
                        }
                    }
                    .disabled(manager.isLoadingTrack)
                    Button(action: manager.nextTrack) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 22))
                    }
                }
                .foregroundColor(.primary)
            }
            .padding(.horizontal, 20).frame(height: 64)
            .padding(.bottom, 8)
        }
        .background(BlurView(style: .systemChromeMaterial).ignoresSafeArea(edges: .bottom))
        .onTapGesture { showFullPlayer = true }
    }
}

struct ImmersiveBottomBar: View {
    @ObservedObject var manager: MusicManager
    
    var body: some View {
        HStack(spacing: 14) {
            if let image = manager.currentArtwork {
                let shouldBlur = manager.isLoadingTrack || manager.isArtworkLowRes
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(shouldBlur ? 1.1 : 1.0)
                    .blur(radius: shouldBlur ? 8 : 0)
                    .frame(width: 48, height: 48)
                    .cornerRadius(6)
                    .clipped()
                    .animation(.easeOut(duration: 0.45), value: shouldBlur)
            } else {
                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.2))
                    .frame(width: 48, height: 48)
                    .overlay(Image(systemName: "music.note").foregroundColor(.white.opacity(0.5)))
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(manager.currentTitle)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(manager.currentArtist)
                    .font(.system(size: 14))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(1)
            }
            
            Spacer()
            
            Button(action: manager.playPause) {
                Image(systemName: manager.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 38))
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color.black.opacity(0.4).edgesIgnoringSafeArea(.bottom))
        .background(BlurView(style: .systemMaterialDark).edgesIgnoringSafeArea(.bottom))
    }
}

// MARK: - Экран всех треков (Вся медиатека)
struct AllTracksView: View {
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var telegram = TelegramManager.shared
    @State private var searchText = ""
    @State private var showFilePicker = false
    @State private var shareURL: URL?
    @State private var trackForPlaylist: Track?
    @State private var trackForMetadata: Track?

    private var filteredTracks: [Track] {
        guard !searchText.isEmpty else { return manager.tracks }
        return manager.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artist.localizedCaseInsensitiveContains(searchText) ||
            $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()

            if manager.tracks.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "music.note")
                        .font(.system(size: 60, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Нет треков")
                        .font(.title3.weight(.semibold))
                    Text("Добавьте аудиофайлы, нажав на '+'")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                List {
                    if searchText.isEmpty {
                        PlayShuffleButtons(
                            onPlay: {
                                manager.shuffleOn = false
                                manager.playTrack(at: 0, in: manager.tracks)
                            },
                            onShuffle: {
                                manager.playShuffled(in: manager.tracks)
                            }
                        )
                        .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 12, trailing: 20))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }

                    ForEach(filteredTracks) { track in
                        TrackRow(
                            track: track,
                            isCurrent: manager.isCurrentTrack(track.url),
                            isPlaying: manager.isPlaying
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            manager.shuffleOn = false
                            let queue = manager.tracks
                            if let i = queue.firstIndex(where: { $0.url == track.url }) {
                                manager.playTrack(at: i, in: queue)
                            }
                        }
                        .contextMenu {
                            if track.isFromTelegram {
                                if telegram.isPermanentlyDownloaded(track.url) {
                                    Button(role: .destructive, action: { telegram.removeDownloadedFile(for: track.url) }) {
                                        Label("Удалить загрузку", systemImage: "trash")
                                    }
                                } else {
                                    Button(action: { telegram.downloadPermanently(track.url) }) {
                                        Label("Скачать на устройство", systemImage: "icloud.and.arrow.down")
                                    }
                                }
                            }
                            Button(action: { trackForPlaylist = track }) {
                                Label("Добавить в плейлист", systemImage: "text.badge.plus")
                            }
                            Button(action: { trackForMetadata = track }) {
                                Label("Редактировать метаданные", systemImage: "tag")
                            }
                            if let shareable = telegram.existingPlayableURL(for: track.url) {
                                Button(action: { shareURL = shareable }) {
                                    Label("Поделиться", systemImage: "square.and.arrow.up")
                                }
                            }
                            if !track.isFromTelegram {
                                Button(role: .destructive, action: { manager.deleteTrack(track: track) }) {
                                    Label("Удалить", systemImage: "trash")
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if track.isFromTelegram {
                                if telegram.isPermanentlyDownloaded(track.url) {
                                    Button(role: .destructive) { telegram.removeDownloadedFile(for: track.url) } label: {
                                        Label("Убрать файл", systemImage: "trash")
                                    }
                                } else {
                                    Button { telegram.downloadPermanently(track.url) } label: {
                                        Label("Скачать", systemImage: "icloud.and.arrow.down")
                                    }.tint(.blue)
                                }
                            } else {
                                Button(role: .destructive) { manager.deleteTrack(track: track) } label: {
                                    Label("Удалить", systemImage: "trash")
                                }
                                Button { shareURL = track.url } label: {
                                    Label("Поделиться", systemImage: "square.and.arrow.up")
                                }.tint(.blue)
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            Button { trackForPlaylist = track } label: {
                                Label("В плейлист", systemImage: "text.badge.plus")
                            }.tint(.red)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Вся медиатека")
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск треков")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 14) {
                    Button(action: { showFilePicker = true }) {
                        Image(systemName: "plus.circle.fill")
                            .foregroundColor(.red)
                    }
                    let tgTracks = manager.tracks.filter { $0.isFromTelegram }
                    if !tgTracks.isEmpty {
                        Menu {
                            if tgTracks.contains(where: { !telegram.isPermanentlyDownloaded($0.url) }) {
                                Button(action: { telegram.downloadAllPermanently(tracks: tgTracks) }) {
                                    Label("Скачать все из Telegram", systemImage: "icloud.and.arrow.down")
                                }
                            }
                            if tgTracks.contains(where: { telegram.isPermanentlyDownloaded($0.url) }) {
                                Button(role: .destructive, action: { telegram.removeDownloadedFiles(in: tgTracks) }) {
                                    Label("Удалить загрузки Telegram", systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle.fill")
                                .foregroundColor(.red)
                        }
                    }
                }
            }
        }
        .sheet(item: $shareURL) { url in
            ActivityViewController(activityItems: [url])
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistSheet(track: track)
        }
        .sheet(item: $trackForMetadata) { track in
            MetadataEditorView(trackURL: track.url)
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.audio, UTType(filenameExtension: "lrc") ?? .plainText],
            allowsMultipleSelection: true
        ) { res in
            if case .success(let urls) = res { manager.importTracks(from: urls) }
        }
    }
}

// MARK: - Экран плейлистов
struct PlaylistsView: View {
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var playlistManager = PlaylistManager.shared

    @State private var showCreateSheet = false
    @State private var playlistToRename: Playlist?
    @State private var playlistToDelete: Playlist?
    @State private var searchText = ""

    private var filteredPlaylists: [Playlist] {
        guard !searchText.isEmpty else { return playlistManager.playlists }
        return playlistManager.playlists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()

            if playlistManager.playlists.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 62, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Нет плейлистов")
                        .font(.title3.weight(.semibold))
                    Text("Создайте плейлист и добавьте в него любимые треки")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                    Button(action: { showCreateSheet = true }) {
                        Label("Создать плейлист", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color.red)
                            .cornerRadius(12)
                    }
                    .padding(.top, 4)
                }
            } else {
                List {
                    if searchText.isEmpty {
                        Button(action: { showCreateSheet = true }) {
                            HStack(spacing: 14) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.secondary.opacity(0.12))
                                    Image(systemName: "plus")
                                        .font(.system(size: 22, weight: .medium))
                                        .foregroundColor(.red)
                                }
                                .frame(width: 52, height: 52)
                                Text("Новый плейлист…")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundColor(.red)
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    }

                    ForEach(filteredPlaylists) { playlist in
                        let resolvedTracks = playlistManager.tracks(for: playlist, in: manager.tracks)
                        NavigationLink(destination: PlaylistDetailView(playlistID: playlist.id)) {
                            HStack(spacing: 14) {
                                PlaylistArtworkView(tracks: resolvedTracks, size: 52, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(playlist.name)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(russianCount(resolvedTracks.count, one: "трек", few: "трека", many: "треков"))
                                        .font(.system(size: 14))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .contextMenu {
                            if !resolvedTracks.isEmpty {
                                Button(action: {
                                    manager.shuffleOn = false
                                    manager.playTrack(at: 0, in: resolvedTracks)
                                }) {
                                    Label("Слушать", systemImage: "play.fill")
                                }
                                Button(action: {
                                    manager.playShuffled(in: resolvedTracks)
                                }) {
                                    Label("Перемешать", systemImage: "shuffle")
                                }
                            }
                            Button(action: { playlistToRename = playlist }) {
                                Label("Переименовать", systemImage: "pencil")
                            }
                            Button(role: .destructive, action: { playlistToDelete = playlist }) {
                                Label("Удалить плейлист", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                playlistManager.deletePlaylist(id: playlist.id)
                            } label: {
                                Label("Удалить", systemImage: "trash")
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Поиск плейлистов")
            }
        }
        .navigationTitle("Плейлисты")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: { showCreateSheet = true }) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.red)
                }
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            CreatePlaylistSheet { name in
                playlistManager.createPlaylist(name: name)
            }
        }
        .sheet(item: $playlistToRename) { playlist in
            CreatePlaylistSheet(title: "Переименовать", initialName: playlist.name, confirmTitle: "Сохранить") { newName in
                playlistManager.renamePlaylist(id: playlist.id, name: newName)
            }
        }
        .alert(
            "Удалить плейлист?",
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { if !$0 { playlistToDelete = nil } }
            )
        ) {
            Button("Отмена", role: .cancel) { playlistToDelete = nil }
            Button("Удалить", role: .destructive) {
                if let pl = playlistToDelete {
                    playlistManager.deletePlaylist(id: pl.id)
                }
                playlistToDelete = nil
            }
        } message: {
            Text("Треки останутся в медиатеке.")
        }
    }
}

// MARK: - Детальный экран плейлиста
struct PlaylistDetailView: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var playlistManager = PlaylistManager.shared
    @ObservedObject var telegram = TelegramManager.shared

    let playlistID: UUID
    @State private var showAddTracks = false
    @State private var showRename = false
    @State private var showDeleteAlert = false
    @State private var shareURL: URL?
    @State private var trackForOtherPlaylist: Track?
    @State private var trackForMetadata: Track?

    private var playlist: Playlist? {
        playlistManager.playlist(withID: playlistID)
    }

    private var resolvedTracks: [Track] {
        guard let pl = playlist else { return [] }
        return playlistManager.tracks(for: pl, in: manager.tracks)
    }

    var body: some View {
        let tracks = resolvedTracks
        Group {
            if let playlist = playlist {
                List {
                    // Header
                    VStack(spacing: 14) {
                        PlaylistArtworkView(tracks: tracks, size: 190, cornerRadius: 14)
                            .shadow(color: Color.black.opacity(0.18), radius: 12, y: 6)
                            .padding(.top, 8)

                        VStack(spacing: 4) {
                            Text(playlist.name)
                                .font(.title2.weight(.bold))
                                .multilineTextAlignment(.center)
                            Text(russianCount(tracks.count, one: "трек", few: "трека", many: "треков"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if !tracks.isEmpty {
                            PlayShuffleButtons(
                                onPlay: {
                                    manager.shuffleOn = false
                                    manager.playTrack(at: 0, in: tracks)
                                },
                                onShuffle: {
                                    manager.playShuffled(in: tracks)
                                }
                            )
                            .padding(.top, 4)
                        } else {
                            Button(action: { showAddTracks = true }) {
                                Label("Добавить треки", systemImage: "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 22)
                                    .padding(.vertical, 11)
                                    .background(Color.red)
                                    .cornerRadius(12)
                            }
                            .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 16, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    if tracks.isEmpty {
                        VStack(spacing: 8) {
                            Text("В этом плейлисте пока нет треков")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 30)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(tracks) { track in
                            TrackRow(
                                track: track,
                                isCurrent: manager.isCurrentTrack(track.url),
                                isPlaying: manager.isPlaying
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                manager.shuffleOn = false
                                if let i = tracks.firstIndex(where: { $0.url == track.url }) {
                                    manager.playTrack(at: i, in: tracks)
                                }
                            }
                            .contextMenu {
                                if track.isFromTelegram {
                                    if telegram.isPermanentlyDownloaded(track.url) {
                                        Button(role: .destructive, action: { telegram.removeDownloadedFile(for: track.url) }) {
                                            Label("Удалить загрузку", systemImage: "trash")
                                        }
                                    } else {
                                        Button(action: { telegram.downloadPermanently(track.url) }) {
                                            Label("Скачать на устройство", systemImage: "icloud.and.arrow.down")
                                        }
                                    }
                                }
                                Button(action: { trackForOtherPlaylist = track }) {
                                    Label("Добавить в другой плейлист", systemImage: "text.badge.plus")
                                }
                                Button(action: { trackForMetadata = track }) {
                                    Label("Редактировать метаданные", systemImage: "tag")
                                }
                                if let shareable = telegram.existingPlayableURL(for: track.url) {
                                    Button(action: { shareURL = shareable }) {
                                        Label("Поделиться", systemImage: "square.and.arrow.up")
                                    }
                                }
                                Button(role: .destructive, action: {
                                    playlistManager.removeTrack(track.url, from: playlistID)
                                }) {
                                    Label("Убрать из плейлиста", systemImage: "minus.circle")
                                }
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                        }
                        .onDelete { offsets in
                            playlistManager.removeTracks(at: offsets, from: playlistID, visibleTracks: tracks)
                        }
                        .onMove { source, destination in
                            playlistManager.moveTracks(from: source, to: destination, in: playlistID, library: manager.tracks)
                        }
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .navigationTitle(playlist.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 14) {
                            if !tracks.isEmpty {
                                EditButton()
                                    .foregroundColor(.red)
                            }
                            Button(action: { showAddTracks = true }) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundColor(.red)
                            }
                            Menu {
                                Button(action: { showAddTracks = true }) {
                                    Label("Добавить треки", systemImage: "plus")
                                }
                                let tgTracks = tracks.filter { $0.isFromTelegram }
                                if tgTracks.contains(where: { !telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(action: { telegram.downloadAllPermanently(tracks: tgTracks) }) {
                                        Label("Скачать все треки", systemImage: "icloud.and.arrow.down")
                                    }
                                }
                                if tgTracks.contains(where: { telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(role: .destructive, action: { telegram.removeDownloadedFiles(in: tgTracks) }) {
                                        Label("Удалить загрузки", systemImage: "arrow.down.circle")
                                    }
                                }
                                Button(action: { showRename = true }) {
                                    Label("Переименовать", systemImage: "pencil")
                                }
                                Button(role: .destructive, action: { showDeleteAlert = true }) {
                                    Label("Удалить плейлист", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .foregroundColor(.red)
                            }
                        }
                    }
                }
                .sheet(isPresented: $showAddTracks) {
                    AddTracksToPlaylistSheet(playlistID: playlistID)
                }
                .sheet(isPresented: $showRename) {
                    CreatePlaylistSheet(title: "Переименовать", initialName: playlist.name, confirmTitle: "Сохранить") { newName in
                        playlistManager.renamePlaylist(id: playlistID, name: newName)
                    }
                }
                .sheet(item: $shareURL) { url in
                    ActivityViewController(activityItems: [url])
                }
                .sheet(item: $trackForOtherPlaylist) { track in
                    AddToPlaylistSheet(track: track)
                }
                .sheet(item: $trackForMetadata) { track in
                    MetadataEditorView(trackURL: track.url)
                }
                .alert("Удалить плейлист?", isPresented: $showDeleteAlert) {
                    Button("Отмена", role: .cancel) {}
                    Button("Удалить", role: .destructive) {
                        playlistManager.deletePlaylist(id: playlistID)
                        dismiss()
                    }
                } message: {
                    Text("Треки останутся в медиатеке.")
                }
            } else {
                Text("Плейлист не найден")
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Экран авторов (автоматически по метаданным)
struct ArtistsView: View {
    @ObservedObject var manager = MusicManager.shared
    @State private var searchText = ""

    private var filteredArtists: [ArtistGroup] {
        let all = manager.artists
        guard !searchText.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()

            if manager.tracks.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "music.mic")
                        .font(.system(size: 60, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Нет авторов")
                        .font(.title3.weight(.semibold))
                    Text("Авторы появятся автоматически из метаданных треков")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            } else {
                List {
                    ForEach(filteredArtists) { artist in
                        NavigationLink(destination: ArtistDetailView(artistID: artist.id)) {
                            HStack(spacing: 14) {
                                TrackArtworkView(
                                    url: artist.tracks.first?.url,
                                    cornerRadius: 26,
                                    placeholderIcon: "person.fill",
                                    placeholderSize: 20
                                )
                                .frame(width: 52, height: 52)
                                .shadow(color: Color.black.opacity(0.08), radius: 2, y: 1)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(artist.name)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(subtitle(for: artist))
                                        .font(.system(size: 13))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск авторов")
            }
        }
        .navigationTitle("Авторы")
    }

    private func subtitle(for artist: ArtistGroup) -> String {
        let trackStr = russianCount(artist.tracks.count, one: "трек", few: "трека", many: "треков")
        let realAlbums = artist.albums.filter { $0.id != "неизвестный альбом" }
        if !realAlbums.isEmpty {
            let albumStr = russianCount(realAlbums.count, one: "альбом", few: "альбома", many: "альбомов")
            return "\(albumStr) • \(trackStr)"
        }
        return trackStr
    }
}

// MARK: - Детальный экран автора
struct ArtistDetailView: View {
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var telegram = TelegramManager.shared
    let artistID: String

    @State private var shareURL: URL?
    @State private var trackForPlaylist: Track?
    @State private var trackForMetadata: Track?

    private var artist: ArtistGroup? {
        manager.artists.first { $0.id == artistID }
    }

    var body: some View {
        Group {
            if let artist = artist {
                List {
                    VStack(spacing: 12) {
                        TrackArtworkView(
                            url: artist.tracks.first?.url,
                            cornerRadius: 65,
                            placeholderIcon: "person.fill",
                            placeholderSize: 48
                        )
                        .frame(width: 130, height: 130)
                        .shadow(color: Color.black.opacity(0.16), radius: 10, y: 5)
                        .padding(.top, 8)

                        VStack(spacing: 4) {
                            Text(artist.name)
                                .font(.title2.weight(.bold))
                                .multilineTextAlignment(.center)
                            Text(russianCount(artist.tracks.count, one: "трек", few: "трека", many: "треков"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        PlayShuffleButtons(
                            onPlay: {
                                manager.shuffleOn = false
                                manager.playTrack(at: 0, in: artist.tracks)
                            },
                            onShuffle: {
                                manager.playShuffled(in: artist.tracks)
                            }
                        )
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 16, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    if !artist.albums.isEmpty {
                        Section(header: Text("Альбомы").font(.headline).foregroundColor(.primary).textCase(nil)) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 14) {
                                    ForEach(artist.albums) { album in
                                        NavigationLink(destination: AlbumDetailView(albumID: album.id, filterArtistID: artist.id)) {
                                            VStack(alignment: .leading, spacing: 6) {
                                                TrackArtworkView(
                                                    url: album.tracks.first?.url,
                                                    cornerRadius: 10,
                                                    placeholderIcon: "square.stack",
                                                    placeholderSize: 28
                                                )
                                                .frame(width: 132, height: 132)
                                                .shadow(color: Color.black.opacity(0.12), radius: 5, y: 3)

                                                Text(album.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundColor(.primary)
                                                    .lineLimit(1)
                                                Text(russianCount(album.tracks.count, one: "трек", few: "трека", many: "треков"))
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                            }
                                            .frame(width: 132, alignment: .leading)
                                        }
                                        .buttonStyle(PlainButtonStyle())
                                    }
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 6)
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                    }

                    Section(header: Text("Треки").font(.headline).foregroundColor(.primary).textCase(nil)) {
                        ForEach(artist.tracks) { track in
                            TrackRow(
                                track: track,
                                isCurrent: manager.isCurrentTrack(track.url),
                                isPlaying: manager.isPlaying
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                manager.shuffleOn = false
                                if let i = artist.tracks.firstIndex(where: { $0.url == track.url }) {
                                    manager.playTrack(at: i, in: artist.tracks)
                                }
                            }
                            .contextMenu {
                                if track.isFromTelegram {
                                    if telegram.isPermanentlyDownloaded(track.url) {
                                        Button(role: .destructive, action: { telegram.removeDownloadedFile(for: track.url) }) {
                                            Label("Удалить загрузку", systemImage: "trash")
                                        }
                                    } else {
                                        Button(action: { telegram.downloadPermanently(track.url) }) {
                                            Label("Скачать на устройство", systemImage: "icloud.and.arrow.down")
                                        }
                                    }
                                }
                                Button(action: { trackForPlaylist = track }) {
                                    Label("Добавить в плейлист", systemImage: "text.badge.plus")
                                }
                                Button(action: { trackForMetadata = track }) {
                                    Label("Редактировать метаданные", systemImage: "tag")
                                }
                                if let shareable = telegram.existingPlayableURL(for: track.url) {
                                    Button(action: { shareURL = shareable }) {
                                        Label("Поделиться", systemImage: "square.and.arrow.up")
                                    }
                                }
                                if !track.isFromTelegram {
                                    Button(role: .destructive, action: { manager.deleteTrack(track: track) }) {
                                        Label("Удалить", systemImage: "trash")
                                    }
                                }
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                        }
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .navigationTitle(artist.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        let tgTracks = artist.tracks.filter { $0.isFromTelegram }
                        if !tgTracks.isEmpty {
                            Menu {
                                if tgTracks.contains(where: { !telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(action: { telegram.downloadAllPermanently(tracks: tgTracks) }) {
                                        Label("Скачать все треки", systemImage: "icloud.and.arrow.down")
                                    }
                                }
                                if tgTracks.contains(where: { telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(role: .destructive, action: { telegram.removeDownloadedFiles(in: tgTracks) }) {
                                        Label("Удалить загрузки", systemImage: "trash")
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .foregroundColor(.red)
                            }
                        }
                    }
                }
                .sheet(item: $shareURL) { url in
                    ActivityViewController(activityItems: [url])
                }
                .sheet(item: $trackForPlaylist) { track in
                    AddToPlaylistSheet(track: track)
                }
                .sheet(item: $trackForMetadata) { track in
                    MetadataEditorView(trackURL: track.url)
                }
            } else {
                Text("Автор не найден")
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Экран альбомов (автоматически по метаданным)
struct AlbumsView: View {
    @ObservedObject var manager = MusicManager.shared
    @State private var searchText = ""

    private let columns = [
        GridItem(.flexible(), spacing: 16),
        GridItem(.flexible(), spacing: 16)
    ]

    private var filteredAlbums: [AlbumGroup] {
        let all = manager.albums
        guard !searchText.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artistDisplay.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()

            if manager.tracks.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "square.stack")
                        .font(.system(size: 60, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Нет альбомов")
                        .font(.title3.weight(.semibold))
                    Text("Альбомы появятся автоматически из метаданных треков")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(filteredAlbums) { album in
                            NavigationLink(destination: AlbumDetailView(albumID: album.id)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    GeometryReader { geo in
                                        TrackArtworkView(
                                            url: album.tracks.first?.url,
                                            cornerRadius: 12,
                                            placeholderIcon: "square.stack",
                                            placeholderSize: 36
                                        )
                                        .frame(width: geo.size.width, height: geo.size.width)
                                        .shadow(color: Color.black.opacity(0.12), radius: 6, y: 3)
                                    }
                                    .aspectRatio(1, contentMode: .fit)

                                    Text(album.title)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text(album.artistDisplay)
                                        .font(.system(size: 13))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    Text(russianCount(album.tracks.count, one: "трек", few: "трека", many: "треков"))
                                        .font(.caption2)
                                        .foregroundColor(.secondary.opacity(0.8))
                                }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 100)
                }
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск альбомов")
            }
        }
        .navigationTitle("Альбомы")
    }
}

// MARK: - Детальный экран альбома
struct AlbumDetailView: View {
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var telegram = TelegramManager.shared
    let albumID: String
    var filterArtistID: String? = nil

    @State private var shareURL: URL?
    @State private var trackForPlaylist: Track?
    @State private var trackForMetadata: Track?

    private var album: AlbumGroup? {
        if let artistID = filterArtistID {
            return manager.artists.first { $0.id == artistID }?.albums.first { $0.id == albumID }
        }
        return manager.albums.first { $0.id == albumID }
    }

    var body: some View {
        Group {
            if let album = album {
                List {
                    VStack(spacing: 14) {
                        TrackArtworkView(
                            url: album.tracks.first?.url,
                            cornerRadius: 14,
                            placeholderIcon: "square.stack",
                            placeholderSize: 54
                        )
                        .frame(width: 190, height: 190)
                        .shadow(color: Color.black.opacity(0.18), radius: 12, y: 6)
                        .padding(.top, 8)

                        VStack(spacing: 4) {
                            Text(album.title)
                                .font(.title2.weight(.bold))
                                .multilineTextAlignment(.center)
                            Text(album.artistDisplay)
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.red)
                            Text(russianCount(album.tracks.count, one: "трек", few: "трека", many: "треков"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        PlayShuffleButtons(
                            onPlay: {
                                manager.shuffleOn = false
                                manager.playTrack(at: 0, in: album.tracks)
                            },
                            onShuffle: {
                                manager.playShuffled(in: album.tracks)
                            }
                        )
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 16, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    ForEach(album.tracks) { track in
                        TrackRow(
                            track: track,
                            isCurrent: manager.isCurrentTrack(track.url),
                            isPlaying: manager.isPlaying
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            manager.shuffleOn = false
                            if let i = album.tracks.firstIndex(where: { $0.url == track.url }) {
                                manager.playTrack(at: i, in: album.tracks)
                            }
                        }
                        .contextMenu {
                            if track.isFromTelegram {
                                if telegram.isPermanentlyDownloaded(track.url) {
                                    Button(role: .destructive, action: { telegram.removeDownloadedFile(for: track.url) }) {
                                        Label("Удалить загрузку", systemImage: "trash")
                                    }
                                } else {
                                    Button(action: { telegram.downloadPermanently(track.url) }) {
                                        Label("Скачать на устройство", systemImage: "icloud.and.arrow.down")
                                    }
                                }
                            }
                            Button(action: { trackForPlaylist = track }) {
                                Label("Добавить в плейлист", systemImage: "text.badge.plus")
                            }
                            Button(action: { trackForMetadata = track }) {
                                Label("Редактировать метаданные", systemImage: "tag")
                            }
                            if let shareable = telegram.existingPlayableURL(for: track.url) {
                                Button(action: { shareURL = shareable }) {
                                    Label("Поделиться", systemImage: "square.and.arrow.up")
                                }
                            }
                            if !track.isFromTelegram {
                                Button(role: .destructive, action: { manager.deleteTrack(track: track) }) {
                                    Label("Удалить", systemImage: "trash")
                                }
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    }

                    Color.clear
                        .frame(height: 85)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .navigationTitle(album.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        let tgTracks = album.tracks.filter { $0.isFromTelegram }
                        if !tgTracks.isEmpty {
                            Menu {
                                if tgTracks.contains(where: { !telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(action: { telegram.downloadAllPermanently(tracks: tgTracks) }) {
                                        Label("Скачать все треки", systemImage: "icloud.and.arrow.down")
                                    }
                                }
                                if tgTracks.contains(where: { telegram.isPermanentlyDownloaded($0.url) }) {
                                    Button(role: .destructive, action: { telegram.removeDownloadedFiles(in: tgTracks) }) {
                                        Label("Удалить загрузки", systemImage: "trash")
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .foregroundColor(.red)
                            }
                        }
                    }
                }
                .sheet(item: $shareURL) { url in
                    ActivityViewController(activityItems: [url])
                }
                .sheet(item: $trackForPlaylist) { track in
                    AddToPlaylistSheet(track: track)
                }
                .sheet(item: $trackForMetadata) { track in
                    MetadataEditorView(trackURL: track.url)
                }
            } else {
                Text("Альбом не найден")
                    .foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - Главный экран (разветвление медиатеки)
struct ContentView: View {
    @StateObject var manager = MusicManager.shared
    @StateObject var playlistManager = PlaylistManager.shared
    @StateObject var telegram = TelegramManager.shared
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    
    @State private var showFilePicker = false
    @State private var showFullPlayer = false
    @State private var showSettings = false
    @State private var showCreatePlaylist = false
    @State private var searchText = ""
    
    @State private var shareURL: URL?
    @State private var trackForPlaylist: Track?
    @State private var trackForMetadata: Track?
    
    @State private var isFetchingMassLyrics = false
    @State private var processedTracksCount = 0
    @State private var totalTracksToFetch = 0
    @State private var foundLyricsCount = 0
    @State private var showMassFetchResult = false

    private var matchingTracks: [Track] {
        guard !searchText.isEmpty else { return [] }
        return manager.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artist.localizedCaseInsensitiveContains(searchText) ||
            $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var matchingPlaylists: [Playlist] {
        guard !searchText.isEmpty else { return [] }
        return playlistManager.playlists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var matchingArtists: [ArtistGroup] {
        guard !searchText.isEmpty else { return [] }
        return manager.artists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var matchingAlbums: [AlbumGroup] {
        guard !searchText.isEmpty else { return [] }
        return manager.albums.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artistDisplay.localizedCaseInsensitiveContains(searchText)
        }
    }

    private func categoryRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.red)
                .frame(width: 28)
            Text(title)
                .font(.system(size: 19, weight: .regular))
                .foregroundColor(.primary)
            Spacer()
            Text(subtitle)
                .font(.system(size: 15))
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 6)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NavigationView {
                ZStack {
                    Color(UIColor.systemBackground).ignoresSafeArea()
                    
                    List {
                        if telegram.isScanning || telegram.scanBannerMessage != nil {
                            TelegramScanProgressBanner()
                                .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }

                        if telegram.isBatchDownloading {
                            HStack(spacing: 10) {
                                ProgressView().scaleEffect(0.85)
                                Text("Загрузка из Telegram: \(telegram.batchCompletedCount)/\(telegram.batchTotalCount)")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Button("Стоп") { telegram.cancelBatchDownload() }
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.red)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.green.opacity(0.10))
                            .cornerRadius(10)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }

                        if searchText.isEmpty {
                            // Основные разделы медиатеки
                            Section {
                                NavigationLink(destination: AllTracksView()) {
                                    categoryRow(
                                        icon: "music.note",
                                        title: "Вся медиатека",
                                        subtitle: "\(manager.tracks.count)"
                                    )
                                }
                                NavigationLink(destination: PlaylistsView()) {
                                    categoryRow(
                                        icon: "music.note.list",
                                        title: "Плейлисты",
                                        subtitle: "\(playlistManager.playlists.count)"
                                    )
                                }
                                NavigationLink(destination: ArtistsView()) {
                                    categoryRow(
                                        icon: "music.mic",
                                        title: "Авторы",
                                        subtitle: "\(manager.artists.count)"
                                    )
                                }
                                NavigationLink(destination: AlbumsView()) {
                                    categoryRow(
                                        icon: "square.stack",
                                        title: "Альбомы",
                                        subtitle: "\(manager.albums.count)"
                                    )
                                }
                                NavigationLink(destination: TelegramView()) {
                                    HStack(spacing: 14) {
                                        Image(systemName: "paperplane.fill")
                                            .font(.system(size: 19, weight: .medium))
                                            .foregroundColor(.blue)
                                            .frame(width: 28)
                                        Text("Telegram")
                                            .font(.system(size: 19, weight: .regular))
                                            .foregroundColor(.primary)
                                        Spacer()
                                        if telegram.isScanning {
                                            ProgressView().scaleEffect(0.75)
                                        } else if telegram.isAuthorized {
                                            Text(telegram.selectedChats.isEmpty ? "Выбрать чаты" : "\(telegram.catalog.count)")
                                                .font(.system(size: 15))
                                                .foregroundColor(.secondary)
                                        } else {
                                            Text("Подключить")
                                                .font(.system(size: 14))
                                                .foregroundColor(.blue)
                                        }
                                    }
                                    .padding(.vertical, 6)
                                }
                            }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))

                            // Быстрый доступ к плейлистам
                            if !playlistManager.playlists.isEmpty {
                                Section(header: Text("Мои плейлисты").font(.headline).foregroundColor(.primary).textCase(nil)) {
                                    ForEach(playlistManager.playlists) { playlist in
                                        let resolved = playlistManager.tracks(for: playlist, in: manager.tracks)
                                        NavigationLink(destination: PlaylistDetailView(playlistID: playlist.id)) {
                                            HStack(spacing: 14) {
                                                PlaylistArtworkView(tracks: resolved, size: 46, cornerRadius: 8)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(playlist.name)
                                                        .font(.system(size: 16, weight: .medium))
                                                        .foregroundColor(.primary)
                                                        .lineLimit(1)
                                                    Text(russianCount(resolved.count, one: "трек", few: "трека", many: "треков"))
                                                        .font(.system(size: 13))
                                                        .foregroundColor(.secondary)
                                                }
                                            }
                                            .padding(.vertical, 2)
                                        }
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                                    }
                                }
                            }

                            if manager.tracks.isEmpty {
                                VStack(spacing: 12) {
                                    Image(systemName: "music.note.list")
                                        .font(.system(size: 54, weight: .light))
                                        .foregroundColor(.secondary)
                                    Text("Медиатека пуста")
                                        .font(.title3.weight(.semibold))
                                        .foregroundColor(.primary)
                                    Text("Добавьте музыку, нажав на '+'")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 36)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        } else {
                            // Глобальный поиск по всей медиатеке
                            if !matchingPlaylists.isEmpty {
                                Section(header: Text("Плейлисты").font(.headline).foregroundColor(.primary).textCase(nil)) {
                                    ForEach(matchingPlaylists) { playlist in
                                        let resolved = playlistManager.tracks(for: playlist, in: manager.tracks)
                                        NavigationLink(destination: PlaylistDetailView(playlistID: playlist.id)) {
                                            HStack(spacing: 14) {
                                                PlaylistArtworkView(tracks: resolved, size: 44, cornerRadius: 8)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(playlist.name).lineLimit(1)
                                                    Text(russianCount(resolved.count, one: "трек", few: "трека", many: "треков"))
                                                        .font(.caption)
                                                        .foregroundColor(.secondary)
                                                }
                                            }
                                        }
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                                    }
                                }
                            }

                            if !matchingArtists.isEmpty {
                                Section(header: Text("Авторы").font(.headline).foregroundColor(.primary).textCase(nil)) {
                                    ForEach(matchingArtists) { artist in
                                        NavigationLink(destination: ArtistDetailView(artistID: artist.id)) {
                                            HStack(spacing: 14) {
                                                TrackArtworkView(url: artist.tracks.first?.url, cornerRadius: 22, placeholderIcon: "person.fill", placeholderSize: 18)
                                                    .frame(width: 44, height: 44)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(artist.name).lineLimit(1)
                                                    Text(russianCount(artist.tracks.count, one: "трек", few: "трека", many: "треков"))
                                                        .font(.caption)
                                                        .foregroundColor(.secondary)
                                                }
                                            }
                                        }
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                                    }
                                }
                            }

                            if !matchingAlbums.isEmpty {
                                Section(header: Text("Альбомы").font(.headline).foregroundColor(.primary).textCase(nil)) {
                                    ForEach(matchingAlbums) { album in
                                        NavigationLink(destination: AlbumDetailView(albumID: album.id)) {
                                            HStack(spacing: 14) {
                                                TrackArtworkView(url: album.tracks.first?.url, cornerRadius: 8, placeholderIcon: "square.stack", placeholderSize: 18)
                                                    .frame(width: 44, height: 44)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(album.title).lineLimit(1)
                                                    Text(album.artistDisplay)
                                                        .font(.caption)
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                        }
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                                    }
                                }
                            }

                            if !matchingTracks.isEmpty {
                                Section(header: Text("Треки").font(.headline).foregroundColor(.primary).textCase(nil)) {
                                    ForEach(matchingTracks) { track in
                                        TrackRow(track: track, isCurrent: manager.isCurrentTrack(track.url), isPlaying: manager.isPlaying)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                manager.shuffleOn = false
                                                if let i = manager.tracks.firstIndex(where: { $0.url == track.url }) {
                                                    manager.playTrack(at: i, in: manager.tracks)
                                                }
                                            }
                                            .contextMenu {
                                                if track.isFromTelegram {
                                                    if telegram.isPermanentlyDownloaded(track.url) {
                                                        Button(role: .destructive, action: { telegram.removeDownloadedFile(for: track.url) }) {
                                                            Label("Удалить загрузку", systemImage: "trash")
                                                        }
                                                    } else {
                                                        Button(action: { telegram.downloadPermanently(track.url) }) {
                                                            Label("Скачать на устройство", systemImage: "icloud.and.arrow.down")
                                                        }
                                                    }
                                                }
                                                Button(action: { trackForPlaylist = track }) {
                                                    Label("Добавить в плейлист", systemImage: "text.badge.plus")
                                                }
                                                Button(action: { trackForMetadata = track }) {
                                                    Label("Редактировать метаданные", systemImage: "tag")
                                                }
                                                if let shareable = telegram.existingPlayableURL(for: track.url) {
                                                    Button(action: { shareURL = shareable }) {
                                                        Label("Поделиться", systemImage: "square.and.arrow.up")
                                                    }
                                                }
                                                if !track.isFromTelegram {
                                                    Button(role: .destructive, action: { manager.deleteTrack(track: track) }) {
                                                        Label("Удалить", systemImage: "trash")
                                                    }
                                                }
                                            }
                                            .listRowBackground(Color.clear)
                                            .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                                    }
                                }
                            }

                            if matchingTracks.isEmpty && matchingPlaylists.isEmpty && matchingArtists.isEmpty && matchingAlbums.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 40, weight: .light))
                                        .foregroundColor(.secondary)
                                    Text("Ничего не найдено")
                                        .font(.headline)
                                        .foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        }

                        Color.clear
                            .frame(height: 85)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)

                        Text("by aswer.")
                            .font(.system(size: 10, weight: .regular, design: .rounded))
                            .foregroundColor(.secondary.opacity(0.4))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .padding(.bottom, 20)
                    }
                    .listStyle(.plain)
                    .disabled(isFetchingMassLyrics)
                    
                    if isFetchingMassLyrics {
                        ZStack {
                            Color.black.opacity(0.4).ignoresSafeArea()
                            BlurView(style: .systemThinMaterialDark).ignoresSafeArea()
                            
                            VStack(spacing: 24) {
                                ProgressView()
                                    .scaleEffect(1.8)
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                
                                VStack(spacing: 8) {
                                    Text("Ищем тексты...")
                                        .font(.headline)
                                        .foregroundColor(.white)
                                    
                                    Text("\(processedTracksCount) из \(totalTracksToFetch)")
                                        .font(.subheadline)
                                        .foregroundColor(.white.opacity(0.7))
                                }
                            }
                            .padding(40)
                            .background(Color(UIColor.secondarySystemBackground).opacity(0.15))
                            .cornerRadius(24)
                        }
                        .zIndex(100)
                    }
                }
                .navigationTitle("Медиатека")
                .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск по медиатеке")
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        HStack(spacing: 16) {
                            Button(action: { showFilePicker = true }) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundColor(.red)
                                    .font(.title3)
                            }
                            
                            Menu {
                                Button(action: { showCreatePlaylist = true }) {
                                    Label("Создать плейлист", systemImage: "music.note.list")
                                }
                                if telegram.isAuthorized && !telegram.selectedChats.isEmpty {
                                    Button(action: { telegram.startScanSelectedChats() }) {
                                        Label("Сканировать Telegram", systemImage: "arrow.triangle.2.circlepath")
                                    }
                                    .disabled(telegram.isScanning)
                                }
                                Button(action: fetchLyricsForAll) {
                                    Label("Найти тексты для всех", systemImage: "text.magnifyingglass")
                                }
                                Button(action: { showSettings = true }) {
                                    Label("Настройки", systemImage: "gearshape")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .foregroundColor(.red)
                                    .font(.title3)
                            }
                        }
                    }
                }
                .alert("Результаты поиска", isPresented: $showMassFetchResult) {
                    Button("Завершить поиск", role: .cancel) { }
                } message: {
                    if totalTracksToFetch == 0 {
                        Text("Для всех твоих треков тексты уже есть.")
                    } else {
                        Text("Обработано треков: \(totalTracksToFetch)\nУспешно найдено: \(foundLyricsCount)\nНе найдено : \(totalTracksToFetch - foundLyricsCount)")
                    }
                }
            }
            .navigationViewStyle(StackNavigationViewStyle())

            if !manager.tracks.isEmpty { MiniPlayer(showFullPlayer: $showFullPlayer) }
        }
        .preferredColorScheme(appTheme.colorScheme)
        .fullScreenCover(isPresented: $showFullPlayer) { FullPlayerView() }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showCreatePlaylist) {
            CreatePlaylistSheet { name in
                playlistManager.createPlaylist(name: name)
            }
        }
        .sheet(item: $shareURL) { url in
            ActivityViewController(activityItems: [url])
        }
        .sheet(item: $trackForPlaylist) { track in
            AddToPlaylistSheet(track: track)
        }
        .sheet(item: $trackForMetadata) { track in
            MetadataEditorView(trackURL: track.url)
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.audio, UTType(filenameExtension: "lrc") ?? .plainText],
            allowsMultipleSelection: true
        ) { res in
            if case .success(let urls) = res { manager.importTracks(from: urls) }
        }
    }
    
    private func fetchLyricsForAll() {
        let tracksToProcess = manager.tracks.filter { !LyricsManager.shared.hasLyrics(for: $0.url) }
        
        guard !tracksToProcess.isEmpty else {
            totalTracksToFetch = 0
            foundLyricsCount = 0
            showMassFetchResult = true
            return
        }
        
        isFetchingMassLyrics = true
        totalTracksToFetch = tracksToProcess.count
        processedTracksCount = 0
        foundLyricsCount = 0
        
        Task {
            for track in tracksToProcess {
                let foundLyrics = await LyricsManager.shared.fetchLyricsFromLRCLib(title: track.title, artist: track.artist)
                
                if let newText = foundLyrics, !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                    
                    if trimmed.contains("[") {
                        let parsed = LyricsManager.shared.parseLRC(trimmed)
                        if parsed.contains(where: { $0.time >= 0 }) {
                            LyricsManager.shared.setLyrics(parsed, for: track.url)
                        } else {
                            let lines = trimmed.components(separatedBy: "\n").map { LyricLine(time: -1, text: $0) }
                            LyricsManager.shared.setLyrics(lines, for: track.url)
                        }
                    } else {
                        let lines = trimmed.components(separatedBy: "\n").map { LyricLine(time: -1, text: $0) }
                        LyricsManager.shared.setLyrics(lines, for: track.url)
                    }
                    
                    await MainActor.run { foundLyricsCount += 1 }
                }
                
                await MainActor.run { processedTracksCount += 1 }
            }
            
            await MainActor.run {
                isFetchingMassLyrics = false
                showMassFetchResult = true
            }
        }
    }
}

extension URL: Identifiable {
    public var id: String { self.absoluteString }
}

// MARK: - Окно настроек
struct SettingsView: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @AppStorage("controlSystemVolume") private var controlSystemVolume: Bool = false
    
    @AppStorage("eq_enabled") private var isEqEnabled: Bool = false
    @AppStorage("selected_eq_preset") private var selectedPresetName: String = "Обычный (Flat)"
    
    @AppStorage("karaokeModeEnabled") private var karaokeModeEnabled: Bool = true
    @AppStorage("autoImmersiveLyricsEnabled") private var autoImmersiveLyricsEnabled: Bool = true
    @AppStorage("autoImmersiveLyricsTimeout") private var autoImmersiveLyricsTimeout: Double = 3.0
    @AppStorage("lyricsFontSize") private var lyricsFontSize: Double = 34.0
    
    @AppStorage("useSimpleBackground") private var useSimpleBackground: Bool = false
    @AppStorage("reactiveBackgroundEnabled") private var reactiveBackgroundEnabled: Bool = true
    @AppStorage(TelegramManager.autoDownloadPermanentKey) private var tgAutoDownloadPermanent: Bool = false
    
    @Environment(\.dismiss) var dismiss
    @State private var showingClearAlert = false
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var telegram = TelegramManager.shared

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Внешний вид")) {
                    Picker("Тема оформления", selection: $appTheme) {
                        ForEach(AppTheme.allCases, id: \.self) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    
                    Toggle(isOn: $useSimpleBackground) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Упрощенный фон плеера")
                            Text("Отключает реактивную подсветку под бит и показывает статичную размытую обложку")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                    }
                    
                    Toggle(isOn: $reactiveBackgroundEnabled) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Реактивный фон под бит")
                            Text("Подсвечивает обложку и затемняет фон в такт музыке; на паузе возвращает фон к обычному")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                    }
                    .disabled(useSimpleBackground)
                }
                
                Section(header: Text("Telegram")) {
                    NavigationLink(destination: TelegramView()) {
                        HStack {
                            Label("Аккаунт и чаты Telegram", systemImage: "paperplane.fill")
                                .foregroundColor(.blue)
                            Spacer()
                            Text(telegram.isAuthorized ? "\(telegram.catalog.count) тр." : "Выкл.")
                                .foregroundColor(.gray)
                        }
                    }
                    Toggle(isOn: $tgAutoDownloadPermanent) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Автоматически скачивать навсегда")
                            Text("Выкл: временный кэш (±2 трека в фоне, до 10 треков). Вкл: сохранять проигранные треки навсегда")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                    }
                }
                
                Section(header: Text("Звуковые эффекты")) {
                    NavigationLink(destination: EqualizerSettingsView()) {
                        HStack {
                            Label("Эквалайзер", systemImage: "slider.horizontal.3")
                                .foregroundColor(.red)
                            Spacer()
                            Text(isEqEnabled ? selectedPresetName : "Выкл.")
                                .foregroundColor(.gray)
                        }
                    }
                }
                
                Section(header: Text("Текст песни")) {
                    Toggle("Караоке-режим", isOn: $karaokeModeEnabled)
                    Toggle("Иммерсивный режим", isOn: $autoImmersiveLyricsEnabled)
                    if autoImmersiveLyricsEnabled {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Задержка включения: \(Int(autoImmersiveLyricsTimeout)) сек.")
                                .font(.body)
                            Slider(value: $autoImmersiveLyricsTimeout, in: 1...15, step: 1)
                                .accentColor(.red)
                            Text("Через какое время бездействия скрывать плеер и оставлять только текст")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                        .padding(.vertical, 4)
                    }
                    
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Размер шрифта: \(Int(lyricsFontSize)) пт")
                            .font(.body)
                        Slider(value: $lyricsFontSize, in: 18...48, step: 2)
                            .accentColor(.red)
                        Text("Настройте размер отображаемого текста на экране воспроизведения")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    .padding(.vertical, 4)
                }
                
                Section(header: Text("Громкость")) {
                    Toggle(isOn: $controlSystemVolume) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Системная громкость iPhone")
                            Text("Управлять общей громкостью устройства вместо громкости внутри плеера")
                                .font(.caption)
                                .foregroundColor(.gray)
                        }
                    }
                    .onChange(of: controlSystemVolume) { _ in
                        manager.syncVolumeWithCurrentMode()
                    }
                }
                
                Section(header: Text("Управление")) {
                    Button(role: .destructive, action: {
                        showingClearAlert = true
                    }) {
                        Text("Очистить медиатеку")
                    }
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
            .alert("Очистить медиатеку?", isPresented: $showingClearAlert) {
                Button("Отмена", role: .cancel) { }
                Button("Удалить", role: .destructive) {
                    manager.deleteAllTracks()
                    dismiss()
                }
            } message: {
                Text("Вы точно хотите удалить все треки? Это действие нельзя отменить.")
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
}

// MARK: - Извлечение доминирующих цветов из обложки
extension UIImage {
    func extractGradientColors() -> [Color] {
        let side = 24
        var raw = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(
            data: &raw,
            width: side, height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImg = self.cgImage else {
            return [Color(red: 0.34, green: 0.22, blue: 0.46), Color(red: 0.23, green: 0.14, blue: 0.32)]
        }
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: side, height: side))

        // Группируем пиксели по оттенку (12 корзин по 30°), отдавая предпочтение насыщенным и читаемым тонам
        let binCount = 12
        var binWeight = [CGFloat](repeating: 0, count: binCount)
        var binR = [CGFloat](repeating: 0, count: binCount)
        var binG = [CGFloat](repeating: 0, count: binCount)
        var binB = [CGFloat](repeating: 0, count: binCount)
        var totalLum: CGFloat = 0
        var totalCount: CGFloat = 0

        for i in 0..<(side * side) {
            let off = i * 4
            let a = CGFloat(raw[off + 3]) / 255.0
            guard a > 0.5 else { continue }
            let r = CGFloat(raw[off]) / 255.0
            let g = CGFloat(raw[off + 1]) / 255.0
            let b = CGFloat(raw[off + 2]) / 255.0

            var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, al: CGFloat = 0
            UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &br, alpha: &al)

            totalLum += br
            totalCount += 1

            // Игнорируем почти чёрные и почти белые пиксели при выборе цветового акцента
            guard br > 0.12 && br < 0.96 && s > 0.10 else { continue }
            let bin = min(binCount - 1, max(0, Int(h * CGFloat(binCount))))
            let brScore = 1.0 - abs(br - 0.55)
            let weight = (s * s) * (0.4 + 0.6 * brScore)
            binWeight[bin] += weight
            binR[bin] += r * weight
            binG[bin] += g * weight
            binB[bin] += b * weight
        }

        let rankedBins = (0..<binCount)
            .filter { binWeight[$0] > 0 }
            .sorted { binWeight[$0] > binWeight[$1] }

        if let primaryBin = rankedBins.first {
            let makeColor: (Int) -> Color = { idx in
                let w = max(binWeight[idx], 0.0001)
                var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
                UIColor(red: binR[idx] / w, green: binG[idx] / w, blue: binB[idx] / w, alpha: 1)
                    .getHue(&h, saturation: &s, brightness: &br, alpha: &a)
                return Color(UIColor(
                    hue: h,
                    saturation: min(max(s * 1.15, 0.34), 0.78),
                    brightness: min(max(br, 0.32), 0.68),
                    alpha: 1
                ))
            }

            let primary = makeColor(primaryBin)
            var result: [Color] = [primary]

            // Добавляем вторичный акцент (отличающийся по оттенку) если он достаточно заметен
            if let secondaryBin = rankedBins.dropFirst().first(where: {
                let d = abs($0 - primaryBin)
                return min(d, binCount - d) >= 2 && binWeight[$0] > binWeight[primaryBin] * 0.22
            }) {
                result.append(makeColor(secondaryBin))
            } else {
                var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
                UIColor(primary).getHue(&h, saturation: &s, brightness: &br, alpha: &a)
                let shiftedHue = (h + 0.05).truncatingRemainder(dividingBy: 1.0)
                result.append(Color(UIColor(hue: shiftedHue, saturation: s * 0.9, brightness: max(br * 0.75, 0.20), alpha: 1)))
            }
            return result
        }

        // Монохромная обложка — нейтральный глубокий графит
        let avgBr = totalCount > 0 ? totalLum / totalCount : 0.35
        let clamped = min(max(avgBr, 0.28), 0.50)
        return [
            Color(UIColor(hue: 0.65, saturation: 0.08, brightness: clamped, alpha: 1)),
            Color(UIColor(hue: 0.65, saturation: 0.06, brightness: clamped * 0.72, alpha: 1))
        ]
    }
}

// MARK: - Драйвер плавной пульсации под бит (60/120 Гц, изолирован от основного списка)
final class AudioPulseDriver: ObservableObject {
    @Published private(set) var level: Double = 0
    @Published private(set) var ambient: Double = 0
    @Published private(set) var dimFactor: Double = 0

    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var isActive = false

    private final class DisplayLinkProxy: NSObject {
        weak var owner: AudioPulseDriver?
        init(_ owner: AudioPulseDriver) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            owner?.step(timestamp: link.timestamp)
        }
    }

    func start() {
        guard !isActive else { return }
        isActive = true
        lastTimestamp = 0
        let proxy = DisplayLinkProxy(self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        isActive = false
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = 0
    }

    deinit {
        stop()
    }

    private func step(timestamp: CFTimeInterval) {
        let dt: Double
        if lastTimestamp == 0 {
            dt = 1.0 / 60.0
        } else {
            dt = min(max(timestamp - lastTimestamp, 0.001), 0.1)
        }
        lastTimestamp = timestamp

        let manager = MusicManager.shared
        let raw = manager.currentAudioLevels()
        let targetFast = Double(min(max(raw.bass, 0), 1))
        let targetSlow = Double(min(max(raw.overall * 0.65 + raw.bass * 0.35, 0), 1))
        let targetDim = manager.isPlaying ? 1.0 : 0.0

        // Быстрая атака (~32 мс) и мягкий спад (~190 мс) — повторяет характер свечения из референса
        let fastRate = targetFast > level ? 0.032 : 0.19
        let slowRate = targetSlow > ambient ? 0.085 : 0.46
        // Плавное затемнение при запуске трека (~0.16 с константа) и возврат к стоку на паузе (~0.24 с)
        let dimRate = targetDim > dimFactor ? 0.16 : 0.24

        let newFast = level + (targetFast - level) * (1.0 - exp(-dt / fastRate))
        let newSlow = ambient + (targetSlow - ambient) * (1.0 - exp(-dt / slowRate))
        let newDim = dimFactor + (targetDim - dimFactor) * (1.0 - exp(-dt / dimRate))

        let clampedFast = (newFast < 0.001 && targetFast == 0) ? 0 : newFast
        let clampedSlow = (newSlow < 0.001 && targetSlow == 0) ? 0 : newSlow
        let clampedDim = abs(targetDim - newDim) < 0.002 ? targetDim : newDim

        if clampedFast != level || clampedSlow != ambient || clampedDim != dimFactor {
            level = clampedFast
            ambient = clampedSlow
            dimFactor = clampedDim
        }
    }
}

// MARK: - Анимированный радиальный фон с реакцией на музыку
struct BeatReactiveGradientBackground: View {
    let colors: [Color]
    let level: Double      // быстрый отклик на бит (0...1)
    let ambient: Double    // мягкое дыхание всего экрана (0...1)
    let dimAmount: Double  // затемнение фона во время воспроизведения (0 = сток, 1 = затемнён)
    let center: UnitPoint  // точка свечения (центр обложки)
    let artworkRadius: CGFloat

    private struct Palette {
        let baseTop: Color
        let baseBottom: Color
        let wash: Color
        let glowOuter: Color
        let glowMid: Color
        let glowCore: Color
        let secondaryAccent: Color
    }

    private func buildPalette() -> Palette {
        let primary = colors.first ?? Color(red: 0.34, green: 0.22, blue: 0.46)
        let secondary = colors.count > 1 ? colors[1] : primary

        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
        UIColor(primary).getHue(&h, saturation: &s, brightness: &br, alpha: &a)

        var h2: CGFloat = 0, s2: CGFloat = 0, br2: CGFloat = 0, a2: CGFloat = 0
        UIColor(secondary).getHue(&h2, saturation: &s2, brightness: &br2, alpha: &a2)

        let isMono = s < 0.12
        let baseSat = isMono ? min(s, 0.08) : min(max(s, 0.42), 0.62)
        let fast = CGFloat(level)
        let slow = CGFloat(ambient)
        let dim = CGFloat(dimAmount)

        // На паузе (dim=0) — стоковый фон; при воспроизведении (dim=1) — заметно глубже для контраста пульсации
        let baseTop = Color(UIColor(
            hue: h,
            saturation: baseSat * 0.95,
            brightness: min(0.36 * (1.0 - 0.42 * dim) + slow * 0.06, 0.46),
            alpha: 1
        ))
        let baseBottom = Color(UIColor(
            hue: h,
            saturation: min(baseSat * 1.08, 0.68),
            brightness: min(0.31 * (1.0 - 0.46 * dim) + slow * 0.05, 0.44),
            alpha: 1
        ))

        // Общее атмосферное свечение, охватывающее весь экран
        let wash = Color(UIColor(
            hue: h,
            saturation: isMono ? baseSat : max(baseSat * 0.96, 0.38),
            brightness: min(0.42 + slow * 0.16, 0.60),
            alpha: 1
        ))

        // Основной радиальный свет за обложкой (яркий контрастный импульс поверх затемнённого фона)
        let glowOuter = Color(UIColor(
            hue: h,
            saturation: isMono ? baseSat : max(baseSat * 0.94, 0.36),
            brightness: min(0.45 + fast * 0.20, 0.68),
            alpha: 1
        ))
        let glowMid = Color(UIColor(
            hue: h,
            saturation: isMono ? baseSat * 0.85 : max(baseSat * 0.86, 0.32),
            brightness: min(0.50 + fast * 0.22, 0.74),
            alpha: 1
        ))
        let glowCore = Color(UIColor(
            hue: h,
            saturation: isMono ? baseSat * 0.62 : max(baseSat * 0.74, 0.24),
            brightness: min(0.55 + fast * 0.25, 0.82),
            alpha: 1
        ))

        let secondaryAccent = Color(UIColor(
            hue: h2,
            saturation: isMono ? baseSat : min(max(s2, 0.34), 0.60),
            brightness: min(0.38 * (1.0 - 0.35 * dim) + slow * 0.10, 0.54),
            alpha: 1
        ))

        return Palette(
            baseTop: baseTop,
            baseBottom: baseBottom,
            wash: wash,
            glowOuter: glowOuter,
            glowMid: glowMid,
            glowCore: glowCore,
            secondaryAccent: secondaryAccent
        )
    }

    var body: some View {
        let p = buildPalette()

        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let maxDim = max(w, h)
            let centerPoint = CGPoint(x: center.x * w, y: center.y * h)

            ZStack {
                // 1. Базовый вертикальный градиент
                LinearGradient(
                    colors: [p.baseTop, p.baseBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // 2. Мягкий вторичный акцент в нижней части для глубины
                RadialGradient(
                    stops: [
                        .init(color: p.secondaryAccent.opacity(0.08 + ambient * 0.12), location: 0.0),
                        .init(color: p.secondaryAccent.opacity(0.0), location: 1.0)
                    ],
                    center: UnitPoint(x: 0.85, y: 0.88),
                    startRadius: 0,
                    endRadius: maxDim * 0.72
                )

                // 3. Деликатное затемнение периферии во время воспроизведения (отступает вокруг обложки)
                if dimAmount > 0.001 {
                    RadialGradient(
                        stops: [
                            .init(color: Color.black.opacity(dimAmount * 0.10), location: 0.0),
                            .init(color: Color.black.opacity(dimAmount * 0.22), location: 0.48),
                            .init(color: Color.black.opacity(dimAmount * 0.34), location: 1.0)
                        ],
                        center: center,
                        startRadius: artworkRadius * 0.3,
                        endRadius: maxDim * 0.78
                    )
                }

                // 4. Широкое атмосферное свечение от центра обложки на весь экран
                RadialGradient(
                    stops: [
                        .init(color: p.wash.opacity(0.10 + ambient * 0.22), location: 0.0),
                        .init(color: p.wash.opacity(0.07 + ambient * 0.16), location: 0.42),
                        .init(color: p.wash.opacity(0.02 + ambient * 0.07), location: 0.78),
                        .init(color: .clear, location: 1.0)
                    ],
                    center: center,
                    startRadius: 0,
                    endRadius: maxDim * (0.80 + CGFloat(ambient) * 0.22)
                )

                // 5. Основной пульсирующий ореол под бит
                RadialGradient(
                    stops: [
                        .init(color: p.glowMid.opacity(0.06 + level * 0.34), location: 0.0),
                        .init(color: p.glowOuter.opacity(0.05 + level * 0.26), location: 0.32),
                        .init(color: p.glowOuter.opacity(0.02 + level * 0.14), location: 0.60),
                        .init(color: p.glowOuter.opacity(0.01 + level * 0.05), location: 0.84),
                        .init(color: .clear, location: 1.0)
                    ],
                    center: center,
                    startRadius: artworkRadius * 0.20,
                    endRadius: maxDim * (0.42 + CGFloat(level) * 0.26)
                )

                // 6. Яркое внутреннее сияние прямо за краем обложки
                RadialGradient(
                    stops: [
                        .init(color: p.glowCore.opacity(0.06 + level * 0.46), location: 0.0),
                        .init(color: p.glowMid.opacity(0.05 + level * 0.30), location: 0.46),
                        .init(color: p.glowOuter.opacity(0.02 + level * 0.12), location: 0.76),
                        .init(color: .clear, location: 1.0)
                    ],
                    center: center,
                    startRadius: 0,
                    endRadius: max(artworkRadius * (1.58 + CGFloat(level) * 0.50), w * 0.48)
                )

                // 7. Тонкая подсветка-кольцо сразу по периметру обложки (имитирует световой импульс)
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: p.glowCore.opacity(0.0), location: 0.42),
                                .init(color: p.glowCore.opacity(level * (0.16 + dimAmount * 0.08)), location: 0.66),
                                .init(color: p.glowMid.opacity(0.0), location: 1.0)
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: max(artworkRadius * (1.42 + CGFloat(level) * 0.28), 120)
                        )
                    )
                    .frame(
                        width: max(artworkRadius * (2.84 + CGFloat(level) * 0.56), 240),
                        height: max(artworkRadius * (2.84 + CGFloat(level) * 0.56), 240)
                    )
                    .position(centerPoint)

                // 8. Деликатное затемнение снизу для высокой читаемости элементов управления
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.48),
                        .init(color: Color.black.opacity(0.08), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipped()
        }
        .ignoresSafeArea()
    }
}

private struct ArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}


// MARK: - Полноэкранный плеер
struct NativePlaybackSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    @State private var isDragging: Bool = false
    
    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = isDragging ? 8 : 4
            let pct = CGFloat((value - range.lowerBound) / max(range.upperBound - range.lowerBound, 0.001))
            
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.2))
                    .frame(height: trackHeight)
                
                Capsule()
                    .fill(Color.white.opacity(isDragging ? 0.9 : 0.7))
                    .frame(width: max(0, min(geo.size.width, geo.size.width * pct)), height: trackHeight)
            }
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isDragging)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        isDragging = true
                        let percent = min(max(v.location.x / geo.size.width, 0), 1)
                        value = Double(percent) * (range.upperBound - range.lowerBound) + range.lowerBound
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
        }
        .frame(height: 24)
    }
}

struct VolumeSliderView: View {
    @Binding var value: Float
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundColor(.white.opacity(0.6))
            
            GeometryReader { geo in
                let pct = CGFloat(value)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.2))
                        .frame(height: 5)
                    
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(0, min(geo.size.width, geo.size.width * pct)), height: 5)
                }
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            let percent = min(max(v.location.x / geo.size.width, 0), 1)
                            value = Float(percent)
                        }
                )
            }
            .frame(height: 20)
            
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundColor(.white.opacity(0.6))
        }
    }
}

struct FullPlayerView: View {
    @Environment(\.dismiss) var dismiss
    
    @AppStorage("autoImmersiveLyricsEnabled") private var autoImmersiveLyricsEnabled: Bool = true
    @AppStorage("autoImmersiveLyricsTimeout") private var autoImmersiveLyricsTimeout: Double = 3.0
    @AppStorage("useSimpleBackground") private var useSimpleBackground: Bool = false
    @AppStorage("reactiveBackgroundEnabled") private var reactiveBackgroundEnabled: Bool = true
    
    @ObservedObject var manager = MusicManager.shared
    @ObservedObject var lyricsManager = LyricsManager.shared
    @ObservedObject var playbackTime = PlaybackTime.shared
    @ObservedObject var telegram = TelegramManager.shared
    @StateObject private var pulseDriver = AudioPulseDriver()
    
    @State private var showFileInfo = false
    @State private var showShareSheet = false
    @State private var showLyrics = false
    @State private var showLyricsEditor = false
    @State private var showMetadataEditor = false
    @State private var showAddToPlaylist = false
    @State private var artworkFrame: CGRect = .zero
    
    @State private var isImmersiveLyrics = false
    @State private var idleTask: DispatchWorkItem? = nil

    private func resetIdleTimer() {
        idleTask?.cancel()
        guard showLyrics else {
            if isImmersiveLyrics { withAnimation { isImmersiveLyrics = false } }
            return
        }
        
        guard autoImmersiveLyricsEnabled else { return }
        
        let task = DispatchWorkItem {
            if self.showLyrics {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                    self.isImmersiveLyrics = true
                }
            }
        }
        idleTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + autoImmersiveLyricsTimeout, execute: task)
    }

    private func handleTap() {
        if isImmersiveLyrics {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                isImmersiveLyrics = false
            }
        }
        resetIdleTimer()
    }
    
    private func handleScroll() {
        if showLyrics && !isImmersiveLyrics && autoImmersiveLyricsEnabled {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                isImmersiveLyrics = true
            }
        }
        resetIdleTimer()
    }

    var body: some View {
        GeometryReader { geo in
            let isSmall = geo.size.height < 670
            
            ZStack {
                // Background Foundation
                Color.black.ignoresSafeArea()
                
                // Background Switcher
                if useSimpleBackground {
                    GeometryReader { bgGeo in
                        if let image = manager.currentArtwork {
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: bgGeo.size.width, height: bgGeo.size.height)
                                .blur(radius: 80)
                                .clipped()
                                .opacity(0.6)
                                .animation(.easeInOut(duration: 1.0), value: manager.currentArtwork)
                        } else {
                            LinearGradient(
                                colors: manager.gradientColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .opacity(0.6)
                            .animation(.easeInOut(duration: 1.0), value: manager.gradientColors)
                        }
                    }
                    .ignoresSafeArea()
                    BlurView(style: .systemUltraThinMaterialDark).opacity(0.40).ignoresSafeArea()
                } else {
                    let glowCenter: UnitPoint = {
                        if artworkFrame != .zero && geo.size.width > 0 && geo.size.height > 0 {
                            return UnitPoint(
                                x: min(max(artworkFrame.midX / geo.size.width, 0.2), 0.8),
                                y: min(max(artworkFrame.midY / geo.size.height, 0.15), 0.75)
                            )
                        }
                        return UnitPoint(x: 0.5, y: isImmersiveLyrics ? 0.45 : (isSmall ? 0.28 : 0.30))
                    }()
                    let glowArtworkRadius: CGFloat = {
                        if artworkFrame != .zero {
                            return max(artworkFrame.width, artworkFrame.height) * 0.5
                        }
                        return (isSmall ? geo.size.width * 0.7 : geo.size.width * 0.85) * 0.5
                    }()
                    
                    let isReactiveActive = !useSimpleBackground && reactiveBackgroundEnabled
                    BeatReactiveGradientBackground(
                        colors: manager.gradientColors,
                        level: isReactiveActive ? pulseDriver.level : 0.0,
                        ambient: isReactiveActive ? pulseDriver.ambient : 0.0,
                        dimAmount: isReactiveActive ? pulseDriver.dimFactor : 0.0,
                        center: glowCenter,
                        artworkRadius: glowArtworkRadius
                    )
                    .animation(.easeInOut(duration: 1.0), value: manager.currentTrackIndex)
                }
                
                VStack(spacing: 0) {
                    // Grabber
                    if !isImmersiveLyrics {
                        Capsule()
                            .fill(Color.white.opacity(0.3))
                            .frame(width: 36, height: 5)
                            .padding(.top, 8)
                        Spacer(minLength: isSmall ? 10 : 30)
                    }
                    
                    let trackURL = manager.currentTrack?.url
                    let lyrics = trackURL.map { lyricsManager.lyrics(for: $0) } ?? []

                    // Artwork & Lyrics Container
                    ZStack {
                        if showLyrics {
                            Group {
                                if lyrics.isEmpty {
                                    VStack(spacing: 16) {
                                        Image(systemName: "quote.bubble")
                                            .font(.system(size: 46))
                                            .foregroundColor(.white.opacity(0.35))
                                        Text("Текст отсутствует")
                                            .font(.headline)
                                            .foregroundColor(.white.opacity(0.6))
                                        Button(action: { showLyricsEditor = true }) {
                                            Label("Добавить текст", systemImage: "plus")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 18).padding(.vertical, 10)
                                                .background(Color.white.opacity(0.15))
                                                .cornerRadius(10)
                                        }
                                    }
                                } else {
                                    LyricsView(
                                        lyrics: lyrics,
                                        currentTime: playbackTime.currentTime,
                                        isImmersive: isImmersiveLyrics,
                                        onSeek: { manager.seek(to: $0) },
                                        onScroll: { handleScroll() },
                                        onTap: { handleTap() }
                                    )
                                }
                            }
                            .transition(.opacity)
                        } else {
                            let shouldBlurArtwork = manager.isLoadingTrack || manager.isArtworkLowRes
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.1))
                                if let image = manager.currentArtwork {
                                    Image(uiImage: image)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .scaleEffect(shouldBlurArtwork ? 1.07 : 1.0)
                                        .blur(radius: shouldBlurArtwork ? 26 : 0)
                                        .animation(.easeOut(duration: 0.45), value: shouldBlurArtwork)
                                } else {
                                    Image(systemName: "music.note")
                                        .font(.system(size: isSmall ? 60 : 100))
                                        .foregroundColor(.white.opacity(0.5))
                                }
                                if manager.isLoadingTrack {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                        .scaleEffect(1.5)
                                        .padding(18)
                                        .background(Color.black.opacity(0.35))
                                        .clipShape(Circle())
                                        .transition(.opacity)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(
                                color: manager.gradientColors.first?.opacity(
                                    (useSimpleBackground || !reactiveBackgroundEnabled) ? 0.6 : (0.38 + pulseDriver.level * 0.42)
                                ) ?? Color.black.opacity(0.4),
                                radius: (useSimpleBackground || !reactiveBackgroundEnabled)
                                    ? (manager.isPlaying ? 30 : 15)
                                    : (16 + CGFloat(pulseDriver.level) * 24),
                                x: 0,
                                y: manager.isPlaying ? 18 : 8
                            )
                            // Мгновенный отклик масштаба обложки на удар баса (как пульсация аватара в референсе ~4.5%)
                            .scaleEffect((useSimpleBackground || !reactiveBackgroundEnabled) ? 1.0 : (1.0 + CGFloat(pulseDriver.level) * 0.045))
                            .scaleEffect(manager.isPlaying ? 1.0 : 0.85)
                            .animation(.spring(response: 0.6, dampingFraction: 0.65), value: manager.isPlaying)
                            .transition(.opacity)
                        }
                    }
                    .frame(
                        maxWidth: isImmersiveLyrics ? .infinity : (isSmall ? geo.size.width * 0.7 : geo.size.width * 0.85),
                        maxHeight: isImmersiveLyrics ? .infinity : (isSmall ? geo.size.width * 0.7 : geo.size.width * 0.85)
                    )
                    .background(
                        GeometryReader { artGeo in
                            Color.clear.preference(
                                key: ArtworkFramePreferenceKey.self,
                                value: artGeo.frame(in: .named("fullPlayerRoot"))
                            )
                        }
                    )
                    .animation(.spring(response: 0.55, dampingFraction: 0.82), value: isImmersiveLyrics)
                    .cornerRadius(isImmersiveLyrics ? 0 : 12)
                    .overlay(alignment: .topTrailing) {
                        if isImmersiveLyrics {
                            Button(action: handleTap) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 28))
                                    .foregroundColor(.white.opacity(0.6))
                                    .padding(24)
                                    .padding(.top, isSmall ? 0 : 10)
                            }
                        } else if showLyrics && !lyrics.isEmpty {
                            Button(action: { showLyricsEditor = true }) {
                                Image(systemName: "pencil.circle.fill")
                                    .font(.system(size: 26))
                                    .foregroundColor(.white.opacity(0.7))
                                    .padding(10)
                            }
                        }
                    }
                    .gesture(
                        DragGesture().onEnded { value in
                            guard !showLyrics else { return }
                            if value.translation.width < -50 { withAnimation { manager.nextTrack() } }
                            else if value.translation.width > 50 { withAnimation { manager.prevTrack() } }
                        }
                    )
                    
                    if isImmersiveLyrics {
                        ImmersiveBottomBar(manager: manager)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        VStack(spacing: 0) {
                            Spacer(minLength: isSmall ? 10 : 30)
                            
                            // Info & More Button
                            HStack(alignment: .center) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(manager.currentTitle)
                                        .font(.system(size: isSmall ? 20 : 24, weight: .bold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .foregroundColor(.white)
                                    Text(manager.currentArtist)
                                        .font(.system(size: isSmall ? 16 : 18, weight: .medium, design: .rounded))
                                        .foregroundColor(.white.opacity(0.6))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                Spacer()
                                
                                if let track = manager.currentTrack, track.isFromTelegram {
                                    let dlState = telegram.state(for: track.url)
                                    Button(action: {
                                        if telegram.isPermanentlyDownloaded(track.url) {
                                            telegram.removeDownloadedFile(for: track.url)
                                        } else {
                                            telegram.downloadPermanently(track.url)
                                        }
                                    }) {
                                        switch dlState {
                                        case .notDownloaded:
                                            Image(systemName: "icloud.and.arrow.down")
                                                .font(.system(size: 20))
                                                .foregroundColor(.white.opacity(0.8))
                                        case .tempCached:
                                            Image(systemName: "arrow.down.circle")
                                                .font(.system(size: 20))
                                                .foregroundColor(.orange)
                                        case .downloaded:
                                            Image(systemName: "arrow.down.circle.fill")
                                                .font(.system(size: 20))
                                                .foregroundColor(.green)
                                        case .downloading(let progress):
                                            ZStack {
                                                Circle()
                                                    .stroke(Color.white.opacity(0.25), lineWidth: 2.5)
                                                Circle()
                                                    .trim(from: 0, to: max(0.08, CGFloat(progress)))
                                                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                                    .rotationEffect(.degrees(-90))
                                            }
                                            .frame(width: 20, height: 20)
                                        }
                                    }
                                    .padding(.leading, 8)
                                }
                                
                                Menu {
                                    if let track = manager.currentTrack, track.isFromTelegram {
                                        if telegram.isPermanentlyDownloaded(track.url) {
                                            Button(role: .destructive, action: {
                                                telegram.removeDownloadedFile(for: track.url)
                                            }) { Label("Удалить загрузку", systemImage: "trash") }
                                        } else {
                                            Button(action: {
                                                telegram.downloadPermanently(track.url)
                                            }) { Label("Скачать на устройство", systemImage: "icloud.and.arrow.down") }
                                        }
                                    }
                                    Button(action: {
                                        if manager.currentTrack != nil { showAddToPlaylist = true }
                                    }) { Label("Добавить в плейлист", systemImage: "text.badge.plus") }
                                    Button(action: { showFileInfo = true }) { Label("Свойства файла", systemImage: "info.circle") }
                                    if let track = manager.currentTrack, telegram.existingPlayableURL(for: track.url) != nil {
                                        Button(action: { showShareSheet = true }) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                                    }
                                    Button(action: {
                                        if manager.currentTrack != nil { showMetadataEditor = true }
                                    }) { Label("Редактировать метаданные", systemImage: "tag") }
                                    Button(action: {
                                        if manager.currentTrack != nil { showLyricsEditor = true }
                                    }) { Label("Редактировать текст", systemImage: "pencil") }
                                } label: {
                                    Image(systemName: "ellipsis.circle.fill")
                                        .font(.system(size: 24))
                                        .foregroundColor(.white.opacity(0.7))
                                        .padding(.leading, 10)
                                }
                            }
                            .padding(.horizontal, 35)

                            Spacer(minLength: isSmall ? 10 : 20)
                            
                            // Native Scrubber
                            VStack(spacing: 6) {
                                NativePlaybackSlider(
                                    value: Binding(
                                        get: { playbackTime.currentTime },
                                        set: { playbackTime.currentTime = $0; manager.seek(to: $0) }
                                    ),
                                    range: 0...max(manager.trackDuration, 1)
                                )
                                
                                HStack {
                                    Text(formatTime(playbackTime.currentTime))
                                    Spacer()
                                    Text(formatTime(manager.trackDuration))
                                }
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.5))
                            }.padding(.horizontal, 35)

                            Spacer(minLength: isSmall ? 10 : 25)
                            
                            // Playback Controls
                            HStack(spacing: isSmall ? 40 : 60) {
                                Button(action: manager.prevTrack) {
                                    Image(systemName: "backward.fill")
                                        .font(.system(size: isSmall ? 28 : 36))
                                }
                                Button(action: manager.playPause) {
                                    if manager.isLoadingTrack {
                                        ProgressView()
                                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                            .scaleEffect(1.5)
                                            .frame(width: isSmall ? 44 : 54, height: isSmall ? 44 : 54)
                                    } else {
                                        Image(systemName: manager.isPlaying ? "pause.fill" : "play.fill")
                                            .font(.system(size: isSmall ? 44 : 54))
                                    }
                                }
                                .disabled(manager.isLoadingTrack)
                                Button(action: manager.nextTrack) {
                                    Image(systemName: "forward.fill")
                                        .font(.system(size: isSmall ? 28 : 36))
                                }
                            }.foregroundColor(.white)

                            Spacer(minLength: isSmall ? 15 : 30)
                            
                            // Volume Bar
                            VolumeSliderView(value: Binding(
                                get: { manager.volume },
                                set: { manager.volume = $0 }
                            )).padding(.horizontal, 40)
                            
                            Spacer(minLength: isSmall ? 10 : 20)
                            
                            // Bottom Actions Bar
                            HStack(spacing: 0) {
                                Button(action: { withAnimation(.easeInOut(duration: 0.35)) { showLyrics.toggle() } }) {
                                    Image(systemName: "quote.bubble")
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundColor(showLyrics ? .white : .white.opacity(0.6))
                                        .frame(maxWidth: .infinity)
                                }
                                
                                AirPlayView().frame(maxWidth: .infinity, maxHeight: 35)
                                
                                Button(action: manager.toggleRepeat) {
                                    Image(systemName: manager.repeatMode.iconName)
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundColor(manager.repeatMode == .none ? .white.opacity(0.6) : .white)
                                        .frame(maxWidth: .infinity)
                                }
                                
                                Button(action: manager.toggleShuffle) {
                                    Image(systemName: "shuffle")
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundColor(manager.shuffleOn ? .white : .white.opacity(0.6))
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .padding(.horizontal, 10)
                            
                            Spacer(minLength: isSmall ? 15 : 25)
                            
                            // Блок "Следующий трек"
                            if !manager.currentList.isEmpty {
                                let nextIdx = (manager.currentTrackIndex + 1) % manager.currentList.count
                                let nextTrackTitle = manager.currentList[nextIdx].title
                                
                                Button(action: {
                                    withAnimation { manager.nextTrack() }
                                }) {
                                    VStack(spacing: 3) {
                                        Text("Следующий трек")
                                            .font(.system(size: 12, weight: .medium, design: .rounded))
                                            .foregroundColor(.white.opacity(0.7))
                                        
                                        HStack(spacing: 6) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 12, weight: .black))
                                            Text(nextTrackTitle)
                                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                                .lineLimit(1)
                                        }
                                        .foregroundColor(.white)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .padding(.horizontal, 20)
                                    .background(
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                .fill(Color.white.opacity(0.15))
                                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                .stroke(Color.white.opacity(0.3), lineWidth: 0.5)
                                        }
                                    )
                                }
                                .buttonStyle(PlainButtonStyle())
                                .padding(.horizontal, 30)
                                .padding(.bottom, isSmall ? 15 : 30)
                            } else {
                                Spacer(minLength: isSmall ? 15 : 30)
                            }
                        }
                        .transition(.opacity)
                    }
                }
                .frame(width: geo.size.width)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .coordinateSpace(name: "fullPlayerRoot")
            .onPreferenceChange(ArtworkFramePreferenceKey.self) { frame in
                if frame != .zero {
                    artworkFrame = frame
                }
            }
        }
        .preferredColorScheme(.dark)
        .gesture(DragGesture().onEnded { if $0.translation.height > 100 { dismiss() } })
        .sheet(isPresented: $showFileInfo) {
            if let currentUrl = manager.audioPlayer?.url {
                FileInfoView(url: currentUrl, duration: manager.trackDuration)
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let currentTrack = manager.currentTrack,
               let shareable = telegram.existingPlayableURL(for: currentTrack.url) {
                ActivityViewController(activityItems: [shareable])
            }
        }
        .sheet(isPresented: $showLyricsEditor) {
            if let track = manager.currentTrack {
                LyricsEditorView(trackURL: track.url, trackTitle: track.title, trackArtist: track.artist)
            }
        }
        .sheet(isPresented: $showMetadataEditor) {
            if let track = manager.currentTrack {
                MetadataEditorView(trackURL: track.url)
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = manager.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
        .onChange(of: manager.currentTrackIndex) { _ in
            withAnimation {
                showLyrics = false
                isImmersiveLyrics = false
            }
        }
        .onChange(of: autoImmersiveLyricsEnabled) { isEnabled in
            if !isEnabled {
                idleTask?.cancel()
                withAnimation {
                    isImmersiveLyrics = false
                }
            } else {
                resetIdleTimer()
            }
        }
        .onChange(of: showLyrics) { _ in
            resetIdleTimer()
        }
        .onAppear {
            manager.syncVolumeWithCurrentMode()
            resetIdleTimer()
            if !useSimpleBackground && reactiveBackgroundEnabled {
                pulseDriver.start()
            }
        }
        .onDisappear {
            pulseDriver.stop()
        }
        .onChange(of: useSimpleBackground) { simple in
            if simple || !reactiveBackgroundEnabled {
                pulseDriver.stop()
            } else {
                pulseDriver.start()
            }
        }
        .onChange(of: reactiveBackgroundEnabled) { enabled in
            if enabled && !useSimpleBackground {
                pulseDriver.start()
            } else {
                pulseDriver.stop()
            }
        }
    }
    
    func formatTime(_ t: TimeInterval) -> String {
        guard t.isFinite && !t.isNaN else { return "00:00" }
        let m = Int(t) / 60
        let s = Int(t) % 60
        return String(format: "%02d:%02d", m, s)
    }
}


// MARK: - Экран информации о файле
struct FileInfoView: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    let url: URL
    let duration: TimeInterval
    @Environment(\.dismiss) var dismiss
    @State private var fileSize: String = "Вычисляется..."
    @State private var showShareSheet = false
    
    var body: some View {
        NavigationView {
            List {
                Section(header: Text("Основная информация")) {
                    InfoRow(title: "Имя файла", value: url.lastPathComponent)
                    InfoRow(title: "Формат", value: url.pathExtension.uppercased())
                    InfoRow(title: "Размер", value: fileSize)
                    InfoRow(title: "Длительность", value: formatTime(duration))
                }
                
                Section(header: Text("Расположение файла")) {
                    Text(url.path).font(.caption2).foregroundColor(.gray)
                }
                
                Section {
                    Button(action: { showShareSheet = true }) {
                        HStack {
                            Spacer()
                            Label("Поделиться файлом", systemImage: "square.and.arrow.up")
                                .foregroundColor(.red)
                            Spacer()
                        }
                    }
                }
            }
            .navigationTitle("Свойства трека")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
            .onAppear(perform: calculateFileSize)
            .sheet(isPresented: $showShareSheet) {
                ActivityViewController(activityItems: [url])
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
    
    private func calculateFileSize() {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useKB]
            formatter.countStyle = .file
            fileSize = formatter.string(fromByteCount: size)
        } else { fileSize = "Неизвестно" }
    }
    
    private func formatTime(_ t: TimeInterval) -> String {
        guard t.isFinite && !t.isNaN else { return "00:00" }
        let m = Int(t) / 60
        let s = Int(t) % 60
        return String(format: "%02d:%02d", m, s)
    }
}

struct InfoRow: View {
    let title: String
    let value: String
    var body: some View {
        HStack(alignment: .top) {
            Text(title).foregroundColor(.gray)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Системные обертки
struct BlurView: UIViewRepresentable {
    var style: UIBlurEffect.Style
    func makeUIView(context: Context) -> UIVisualEffectView { UIVisualEffectView(effect: UIBlurEffect(style: style)) }
    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}

struct AirPlayView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let p = AVRoutePickerView()
        p.activeTintColor = .white
        p.tintColor = .white
        p.backgroundColor = .clear
        return p
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct ActivityViewController: UIViewControllerRepresentable {
    var activityItems: [Any]
    var applicationActivities: [UIActivity]? = nil

    func makeUIViewController(context: UIViewControllerRepresentableContext<ActivityViewController>) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: UIViewControllerRepresentableContext<ActivityViewController>) {}
}

// MARK: - Выбор изображения из галереи (для пользовательской обложки трека)
struct ImagePicker: UIViewControllerRepresentable {
    var onImagePicked: (UIImage) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: ImagePicker
        init(_ parent: ImagePicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self)
            else { return }

            provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let image = object as? UIImage else { return }
                DispatchQueue.main.async {
                    self.parent.onImagePicked(image)
                }
            }
        }
    }
}
