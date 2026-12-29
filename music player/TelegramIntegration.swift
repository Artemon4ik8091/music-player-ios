import SwiftUI
import AVFoundation
import Combine
import TDLibKit

// MARK: - Модели Telegram-интеграции

struct TelegramChatSummary: Identifiable, Codable, Hashable {
    let id: Int64
    let title: String
    let subtitle: String
    let isChannel: Bool
}

struct TelegramTrackMeta: Identifiable, Codable, Hashable {
    var id: String { stableFileName }
    let chatId: Int64
    let chatTitle: String
    let messageId: Int64
    let remoteFileId: String
    let remoteUniqueId: String
    var fileId: Int
    let fileName: String
    let title: String
    let artist: String
    var album: String
    let duration: Int
    let size: Int64
    let ext: String
    let date: Int
    var lastAccessedAt: Foundation.Date?
    var hasThumbnail: Bool

    var stableFileName: String {
        let safeExt = ext.isEmpty ? "mp3" : ext.lowercased()
        return "tg_\(chatId)_\(messageId).\(safeExt)"
    }
}

enum TelegramDownloadState: Equatable {
    case notDownloaded
    case tempCached
    case downloaded
    case downloading(progress: Double)
}

enum TelegramAuthStep: Equatable {
    case needsCredentials
    case waitingParameters
    case waitingPhoneNumber
    case waitingCode
    case waitingPassword(hint: String)
    case ready
    case loggingOut
    case closed
}

// MARK: - Менеджер Telegram (TDLib + кэш + фоновое сканирование + загрузчик)

final class TelegramManager: ObservableObject {
    static let shared = TelegramManager()

    // MARK: Keys
    private let apiIdKey = "tg_api_id"
    private let apiHashKey = "tg_api_hash"
    private let selectedChatsKey = "tg_selected_chats_v1"
    private let lastScanKey = "tg_last_scan_date"
    static let autoDownloadPermanentKey = "tgAutoDownloadPermanent"
    static let autoScanOnLaunchKey = "tgAutoScanOnLaunch"
    static let tempCacheLimit = 10

    // MARK: Published State
    @Published var authStep: TelegramAuthStep = .needsCredentials
    @Published var authError: String? = nil
    @Published var isAuthBusy: Bool = false
    @Published var accountName: String = ""
    @Published var accountUsername: String = ""

    @Published var selectedChats: [TelegramChatSummary] = []
    @Published var availableChats: [TelegramChatSummary] = []
    @Published var isLoadingChats: Bool = false
    @Published var chatError: String? = nil

    @Published private(set) var catalog: [TelegramTrackMeta] = []
    @Published private(set) var downloadStates: [String: TelegramDownloadState] = [:]

    // Прогресс фонового сканирования (отображается и на главной)
    @Published var isScanning: Bool = false
    @Published var scanStatusText: String = ""
    @Published var scanProgress: Double = 0
    @Published var scanFoundCount: Int = 0
    @Published var scanBannerMessage: String? = nil
    @Published var scanErrorMessage: String? = nil
    @Published var scanIsError: Bool = false
    @Published var scanDebugText: String = ""
    @Published var lastScanDate: Foundation.Date? = nil

    // Прогресс массовой загрузки
    @Published var isBatchDownloading: Bool = false
    @Published var batchCompletedCount: Int = 0
    @Published var batchTotalCount: Int = 0

    // Статистика хранилища
    @Published private(set) var permanentCacheBytes: Int64 = 0
    @Published private(set) var permanentCacheCount: Int = 0
    @Published private(set) var tempCacheBytes: Int64 = 0
    @Published private(set) var tempCacheCount: Int = 0

    // MARK: Credentials
    var savedApiId: Int {
        UserDefaults.standard.integer(forKey: apiIdKey)
    }

    var savedApiHash: String {
        UserDefaults.standard.string(forKey: apiHashKey) ?? ""
    }

    var hasCredentials: Bool {
        savedApiId > 0 && !savedApiHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isAuthorized: Bool {
        authStep == .ready
    }

    var autoDownloadPermanent: Bool {
        UserDefaults.standard.bool(forKey: Self.autoDownloadPermanentKey)
    }

    var autoScanOnLaunch: Bool {
        if UserDefaults.standard.object(forKey: Self.autoScanOnLaunchKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: Self.autoScanOnLaunchKey)
    }

    // MARK: Private TDLib
    private var clientManager: TDLibClientManager?
    private var client: TDLibClient?
    private var hasStartedClient = false
    private var hasAutoScannedThisSession = false

    private var scanTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var batchDownloadTask: Task<Void, Never>?

    private var activeFileWaiters: [Int: [CheckedContinuation<String, Swift.Error>]] = [:]
    private var fileIdToTrackId: [Int: String] = [:]
    private var downloadQueueLock = NSLock()
    private var catalogById: [String: TelegramTrackMeta] = [:]
    private var lruOrder: [String] = [] // от старого к новому для временного кэша

    // MARK: Directories
    private let fm = FileManager.default

    private var appSupportDir: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("TelegramIntegration", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    private var tdlibDbDir: URL {
        let dir = appSupportDir.appendingPathComponent("tdlib_db", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    private var tdlibFilesDir: URL {
        let dir = appSupportDir.appendingPathComponent("tdlib_files", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    private var catalogFileURL: URL {
        appSupportDir.appendingPathComponent("catalog_v1.json")
    }

    private var lruFileURL: URL {
        appSupportDir.appendingPathComponent("temp_lru_v1.json")
    }

    var permanentMusicDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("TelegramMusic", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    var tempCacheDir: URL {
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("TelegramTemp", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    var thumbnailsDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("TelegramThumbnails", isDirectory: true)
        ensureDir(dir)
        return dir
    }

    private func ensureDir(_ url: URL) {
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    // MARK: Init
    private init() {
        loadSelectedChats()
        loadCatalog()
        loadLRU()
        if let ts = UserDefaults.standard.object(forKey: lastScanKey) as? Foundation.Date {
            lastScanDate = ts
        }
        rebuildDownloadStates()
        recomputeStorageStats()

        // Автоматически поднимаем TDLib только если пользователь уже сохранял api_id / api_hash
        if hasCredentials {
            startClientIfNeeded()
        } else {
            authStep = .needsCredentials
        }
    }

    // MARK: Paths & Lookups

    func virtualURL(for meta: TelegramTrackMeta) -> URL {
        permanentMusicDir.appendingPathComponent(meta.stableFileName)
    }

    func permanentURL(for fileName: String) -> URL {
        permanentMusicDir.appendingPathComponent(fileName)
    }

    func tempURL(for fileName: String) -> URL {
        tempCacheDir.appendingPathComponent(fileName)
    }

    func thumbnailURL(for fileName: String) -> URL {
        thumbnailsDir.appendingPathComponent(fileName + ".jpg")
    }

    func meta(for trackURL: URL) -> TelegramTrackMeta? {
        catalogById[trackURL.lastPathComponent]
    }

    func isTelegramTrack(_ url: URL) -> Bool {
        catalogById[url.lastPathComponent] != nil || url.lastPathComponent.hasPrefix("tg_")
    }

    func state(for url: URL) -> TelegramDownloadState {
        let key = url.lastPathComponent
        if let s = downloadStates[key] { return s }
        if fm.fileExists(atPath: permanentURL(for: key).path) { return .downloaded }
        if fm.fileExists(atPath: tempURL(for: key).path) { return .tempCached }
        return .notDownloaded
    }

    func isPermanentlyDownloaded(_ url: URL) -> Bool {
        fm.fileExists(atPath: permanentURL(for: url.lastPathComponent).path)
    }

    func existingPlayableURL(for url: URL) -> URL? {
        let key = url.lastPathComponent
        if isTelegramTrack(url) {
            let perm = permanentURL(for: key)
            if fm.fileExists(atPath: perm.path) { return perm }
            let temp = tempURL(for: key)
            if fm.fileExists(atPath: temp.path) {
                touchTempLRU(key)
                return temp
            }
            return nil
        }
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    func thumbnailImage(for trackURL: URL) -> UIImage? {
        let thumbURL = thumbnailURL(for: trackURL.lastPathComponent)
        guard fm.fileExists(atPath: thumbURL.path),
              let data = try? Data(contentsOf: thumbURL)
        else { return nil }
        return UIImage(data: data)
    }

    func buildLibraryTracks() -> [Track] {
        catalog.map { meta in
            let url = virtualURL(for: meta)
            var title = meta.title
            var artist = meta.artist
            var album = meta.album
            if let override = TrackMetadataManager.shared.override(for: url) {
                title = override.title
                artist = override.artist
                if let ovAlbum = override.album, !ovAlbum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    album = ovAlbum
                }
            }
            return Track(
                url: url,
                title: title,
                artist: artist,
                album: album,
                isFromTelegram: true
            )
        }
    }

    // MARK: Credentials & TDLib Lifecycle

    func saveCredentialsAndStart(apiIdString: String, apiHash: String) {
        let trimmedId = apiIdString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let apiId = Int(trimmedId), apiId > 0 else {
            authError = "Введите корректный числовой api_id"
            return
        }
        guard trimmedHash.count >= 16 else {
            authError = "Введите корректный api_hash"
            return
        }
        UserDefaults.standard.set(apiId, forKey: apiIdKey)
        UserDefaults.standard.set(trimmedHash, forKey: apiHashKey)
        authError = nil
        startClientIfNeeded(forceRestart: true)
    }

    func clearCredentials() {
        scanTask?.cancel()
        batchDownloadTask?.cancel()
        prefetchTask?.cancel()
        UserDefaults.standard.removeObject(forKey: apiIdKey)
        UserDefaults.standard.removeObject(forKey: apiHashKey)
        clientManager?.closeClients()
        clientManager = nil
        client = nil
        hasStartedClient = false
        authStep = .needsCredentials
        authError = nil
        accountName = ""
        accountUsername = ""
    }

    private func startClientIfNeeded(forceRestart: Bool = false) {
        guard hasCredentials else {
            authStep = .needsCredentials
            return
        }
        if hasStartedClient && !forceRestart { return }
        if forceRestart {
            clientManager?.closeClients()
            clientManager = nil
            client = nil
            hasStartedClient = false
        }

        hasStartedClient = true
        authStep = .waitingParameters
        let manager = TDLibClientManager()
        clientManager = manager

        let tdClient = manager.createClient { [weak self] data, client in
            self?.handleUpdateData(data, client: client)
        }
        client = tdClient

        Task {
            try? await tdClient.setLogVerbosityLevel(newVerbosityLevel: 1)
        }
    }

    private func handleUpdateData(_ data: Data, client: TDLibClient) {
        do {
            let update = try client.decoder.decode(Update.self, from: data)
            switch update {
            case .updateAuthorizationState(let stateUpdate):
                handleAuthorizationState(stateUpdate.authorizationState, client: client)
            case .updateFile(let fileUpdate):
                handleFileUpdate(fileUpdate.file)
            default:
                break
            }
        } catch {
            // Игнорируем несвязанные обновления
        }
    }

    private func handleAuthorizationState(_ state: AuthorizationState, client: TDLibClient) {
        switch state {
        case .authorizationStateWaitTdlibParameters:
            DispatchQueue.main.async {
                self.authStep = .waitingParameters
            }
            sendTdlibParameters(client: client)

        case .authorizationStateWaitPhoneNumber:
            DispatchQueue.main.async {
                self.isAuthBusy = false
                self.authStep = .waitingPhoneNumber
            }

        case .authorizationStateWaitCode:
            DispatchQueue.main.async {
                self.isAuthBusy = false
                self.authStep = .waitingCode
            }

        case .authorizationStateWaitPassword(let info):
            DispatchQueue.main.async {
                self.isAuthBusy = false
                self.authStep = .waitingPassword(hint: info.passwordHint)
            }

        case .authorizationStateReady:
            DispatchQueue.main.async {
                self.isAuthBusy = false
                self.authError = nil
                self.authStep = .ready
            }
            fetchCurrentAccount()
            Task {
                await loadChats()
                await MainActor.run {
                    if !self.hasAutoScannedThisSession && self.autoScanOnLaunch && !self.selectedChats.isEmpty && !self.isScanning {
                        self.hasAutoScannedThisSession = true
                        self.startScanSelectedChats()
                    }
                }
            }

        case .authorizationStateLoggingOut:
            DispatchQueue.main.async {
                self.authStep = .loggingOut
            }

        case .authorizationStateClosing:
            break

        case .authorizationStateClosed:
            DispatchQueue.main.async {
                self.isAuthBusy = false
                self.hasStartedClient = false
                self.client = nil
                if self.hasCredentials {
                    self.startClientIfNeeded(forceRestart: true)
                } else {
                    self.authStep = .needsCredentials
                }
            }

        default:
            break
        }
    }

    private func sendTdlibParameters(client: TDLibClient) {
        let apiId = savedApiId
        let apiHash = savedApiHash
        guard apiId > 0 && !apiHash.isEmpty else {
            DispatchQueue.main.async { self.authStep = .needsCredentials }
            return
        }

        let deviceModel = UIDevice.current.model
        let sysVersion = UIDevice.current.systemVersion
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4.0"

        Task {
            do {
                _ = try await client.setTdlibParameters(
                    apiHash: apiHash,
                    apiId: apiId,
                    applicationVersion: appVersion,
                    databaseDirectory: tdlibDbDir.path,
                    databaseEncryptionKey: Data(),
                    deviceModel: deviceModel,
                    filesDirectory: tdlibFilesDir.path,
                    systemLanguageCode: "ru",
                    systemVersion: sysVersion,
                    useChatInfoDatabase: true,
                    useFileDatabase: true,
                    useMessageDatabase: true,
                    useSecretChats: false,
                    useTestDc: false
                )
            } catch {
                await MainActor.run {
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    // MARK: Auth Actions

    func submitPhoneNumber(_ phone: String) {
        guard let client = client else {
            startClientIfNeeded()
            return
        }
        let cleaned = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 6 else {
            authError = "Введите корректный номер телефона (например, +79991234567)"
            return
        }
        authError = nil
        isAuthBusy = true
        Task {
            do {
                _ = try await client.setAuthenticationPhoneNumber(
                    phoneNumber: cleaned,
                    settings: nil
                )
            } catch {
                await MainActor.run {
                    self.isAuthBusy = false
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    func submitCode(_ code: String) {
        guard let client = client else { return }
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            authError = "Введите код подтверждения"
            return
        }
        authError = nil
        isAuthBusy = true
        Task {
            do {
                _ = try await client.checkAuthenticationCode(code: cleaned)
            } catch {
                await MainActor.run {
                    self.isAuthBusy = false
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    func resendCode() {
        guard let client = client else { return }
        authError = nil
        Task {
            do {
                _ = try await client.resendAuthenticationCode(reason: nil)
            } catch {
                await MainActor.run {
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    func submitPassword(_ password: String) {
        guard let client = client else { return }
        guard !password.isEmpty else {
            authError = "Введите облачный пароль"
            return
        }
        authError = nil
        isAuthBusy = true
        Task {
            do {
                _ = try await client.checkAuthenticationPassword(password: password)
            } catch {
                await MainActor.run {
                    self.isAuthBusy = false
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    func restartPhoneEntry() {
        guard let client = client else { return }
        authError = nil
        Task {
            _ = try? await client.logOut()
        }
    }

    func logOut() {
        scanTask?.cancel()
        batchDownloadTask?.cancel()
        prefetchTask?.cancel()
        guard let client = client else {
            clearCredentials()
            return
        }
        isAuthBusy = true
        accountName = ""
        accountUsername = ""
        availableChats = []
        Task {
            do {
                _ = try await client.logOut()
            } catch {
                await MainActor.run {
                    self.isAuthBusy = false
                    self.authError = Self.humanError(error)
                }
            }
        }
    }

    private func fetchCurrentAccount() {
        guard let client = client else { return }
        Task {
            guard let me = try? await client.getMe() else { return }
            let fullName = [me.firstName, me.lastName]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let username = me.usernames?.activeUsernames.first ?? me.usernames?.editableUsername ?? ""
            await MainActor.run {
                self.accountName = fullName.isEmpty ? "Telegram" : fullName
                self.accountUsername = username.isEmpty ? "" : "@\(username)"
            }
        }
    }

    // MARK: Chats

    func loadChats() async {
        guard let client = client, authStep == .ready else { return }
        await MainActor.run {
            self.isLoadingChats = true
            self.chatError = nil
        }

        // Просим TDLib подгрузить основной список чатов и архив
        _ = try? await client.loadChats(chatList: .chatListMain, limit: 100)
        _ = try? await client.loadChats(chatList: .chatListArchive, limit: 50)

        var chatIds: [Int64] = []
        if let mainChats = try? await client.getChats(chatList: .chatListMain, limit: 100) {
            chatIds.append(contentsOf: mainChats.chatIds)
        }
        if let archiveChats = try? await client.getChats(chatList: .chatListArchive, limit: 50) {
            chatIds.append(contentsOf: archiveChats.chatIds)
        }

        var seen = Set<Int64>()
        var summaries: [TelegramChatSummary] = []
        for id in chatIds where seen.insert(id).inserted {
            if let chat = try? await client.getChat(chatId: id) {
                summaries.append(Self.makeChatSummary(chat))
            }
        }

        let finalSummaries = summaries
        await MainActor.run {
            self.availableChats = finalSummaries
            self.isLoadingChats = false
        }
    }

    func searchChats(query: String) async {
        guard let client = client, authStep == .ready else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            await loadChats()
            return
        }
        await MainActor.run {
            self.isLoadingChats = true
            self.chatError = nil
        }

        var ids: [Int64] = []
        if let local = try? await client.searchChats(limit: 50, query: trimmed, typeFilter: nil) {
            ids.append(contentsOf: local.chatIds)
        }
        if let server = try? await client.searchChatsOnServer(limit: 50, query: trimmed, typeFilter: nil) {
            ids.append(contentsOf: server.chatIds)
        }
        if let pub = try? await client.searchPublicChats(query: trimmed, typeFilter: nil) {
            ids.append(contentsOf: pub.chatIds)
        }

        var seen = Set<Int64>()
        var summaries: [TelegramChatSummary] = []
        for id in ids where seen.insert(id).inserted {
            if let chat = try? await client.getChat(chatId: id) {
                summaries.append(Self.makeChatSummary(chat))
            }
        }

        let finalSummaries = summaries
        await MainActor.run {
            self.availableChats = finalSummaries
            self.isLoadingChats = false
        }
    }

    private static func makeChatSummary(_ chat: Chat) -> TelegramChatSummary {
        let subtitle: String
        let isChannel: Bool
        switch chat.type {
        case .chatTypePrivate:
            subtitle = "Личный чат"
            isChannel = false
        case .chatTypeBasicGroup:
            subtitle = "Группа"
            isChannel = false
        case .chatTypeSupergroup(let sg):
            subtitle = sg.isChannel ? "Канал" : "Супергруппа"
            isChannel = sg.isChannel
        case .chatTypeSecret:
            subtitle = "Секретный чат"
            isChannel = false
        }
        return TelegramChatSummary(id: chat.id, title: chat.title, subtitle: subtitle, isChannel: isChannel)
    }

    func toggleChatSelection(_ chat: TelegramChatSummary) {
        if let idx = selectedChats.firstIndex(where: { $0.id == chat.id }) {
            selectedChats.remove(at: idx)
        } else {
            selectedChats.append(chat)
        }
        saveSelectedChats()
    }

    func isChatSelected(_ chatId: Int64) -> Bool {
        selectedChats.contains { $0.id == chatId }
    }

    func removeSelectedChat(_ chat: TelegramChatSummary) {
        selectedChats.removeAll { $0.id == chat.id }
        saveSelectedChats()
        // Убираем метаданные из отключённого чата
        catalog.removeAll { $0.chatId == chat.id }
        saveCatalog()
        rebuildDownloadStates()
        MusicManager.shared.loadTracksFromDisk()
    }

    private func saveSelectedChats() {
        if let data = try? JSONEncoder().encode(selectedChats) {
            UserDefaults.standard.set(data, forKey: selectedChatsKey)
        }
    }

    private func loadSelectedChats() {
        guard let data = UserDefaults.standard.data(forKey: selectedChatsKey),
              let decoded = try? JSONDecoder().decode([TelegramChatSummary].self, from: data)
        else { return }
        selectedChats = decoded
    }

    // MARK: Background Scanning

    func startScanSelectedChats() {
        guard !selectedChats.isEmpty else {
            scanBannerMessage = "Сначала выберите хотя бы один чат в разделе Telegram"
            return
        }
        guard let client = client, authStep == .ready else {
            scanBannerMessage = "Войдите в Telegram, чтобы сканировать треки"
            return
        }

        scanTask?.cancel()
        let chatsToScan = selectedChats

        isScanning = true
        scanProgress = 0
        scanFoundCount = 0
        scanBannerMessage = nil
        scanErrorMessage = nil
        scanIsError = false
        scanDebugText = ""
        scanStatusText = "Подготовка к сканированию…"

        scanTask = Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }

            var discovered: [String: TelegramTrackMeta] = [:]
            let existingById = await MainActor.run { self.catalogById }
            let selectedIds = Set(chatsToScan.map { $0.id })
            var errors: [String] = []
            var debugLines: [String] = []
            var lastPublishedCount = 0

            func appendDebug(_ line: String) async {
                print("[TG SCAN] \(line)")
                debugLines.append(line)
                if debugLines.count > 8 { debugLines.removeFirst() }
                let joined = debugLines.joined(separator: "\n")
                await MainActor.run {
                    self.scanDebugText = joined
                }
            }

            func publishProgressSnapshot(force: Bool = false) async {
                let currentCount = discovered.count
                guard force || currentCount >= lastPublishedCount + 10 || (lastPublishedCount == 0 && currentCount > 0) else {
                    return
                }
                lastPublishedCount = currentCount
                let snapshot = discovered.values
                    .filter { selectedIds.contains($0.chatId) }
                    .sorted { $0.date > $1.date }
                await MainActor.run {
                    self.catalog = snapshot
                    self.catalogById = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0) })
                    self.scanFoundCount = snapshot.count
                    self.rebuildDownloadStates()
                    MusicManager.shared.loadTracksFromDisk()
                }
            }

            for (index, chat) in chatsToScan.enumerated() {
                if Task.isCancelled { break }
                await MainActor.run {
                    self.scanStatusText = "Сканирование «\(chat.title)» (\(index + 1)/\(chatsToScan.count))"
                    self.scanProgress = Double(index) / Double(max(chatsToScan.count, 1))
                }

                // Открываем чат в TDLib перед поиском/чтением истории
                do {
                    let chatDict = try await self.rawRequest([
                        "@type": "getChat",
                        "chat_id": chat.id
                    ], client: client)
                    if let err = Self.rawError(chatDict) {
                        errors.append("«\(chat.title)»: \(err.message) (\(err.code))")
                        await appendDebug("getChat err «\(chat.title)»: \(err.code) \(err.message)")
                        continue
                    }
                } catch {
                    errors.append("«\(chat.title)»: \(Self.humanError(error))")
                    await appendDebug("getChat throw «\(chat.title)»: \(Self.humanError(error))")
                    continue
                }
                _ = try? await self.rawRequest(["@type": "openChat", "chat_id": chat.id], client: client)

                // Получаем приблизительное количество аудио и документов
                var expectedCount = 0
                if let cntDict = try? await self.rawRequest([
                    "@type": "getChatMessageCount",
                    "chat_id": chat.id,
                    "filter": ["@type": "searchMessagesFilterAudio"],
                    "return_local": false
                ], client: client) {
                    expectedCount = Self.asInt(cntDict["count"])
                }
                var expectedDocs = 0
                if let cntDoc = try? await self.rawRequest([
                    "@type": "getChatMessageCount",
                    "chat_id": chat.id,
                    "filter": ["@type": "searchMessagesFilterDocument"],
                    "return_local": false
                ], client: client) {
                    expectedDocs = Self.asInt(cntDoc["count"])
                }
                await appendDebug("«\(chat.title)» (id=\(chat.id)): audio≈\(expectedCount), docs≈\(expectedDocs)")

                // 1) Поиск аудиосообщений через сырой TDLib JSON (не падает, если соседнее сообщение имеет новый тип)
                var audioFromId: Int64 = 0
                var audioPages = 0
                var audioEmptyStreak = 0
                var chatAudioFound = 0

                while !Task.isCancelled && audioPages < 300 {
                    audioPages += 1
                    let dict: [String: Any]
                    do {
                        dict = try await self.rawRequest([
                            "@type": "searchChatMessages",
                            "chat_id": chat.id,
                            "query": "",
                            "from_message_id": audioFromId,
                            "offset": 0,
                            "limit": 100,
                            "filter": ["@type": "searchMessagesFilterAudio"]
                        ], client: client)
                    } catch {
                        errors.append("«\(chat.title)» (аудио): \(Self.humanError(error))")
                        await appendDebug("audio throw p\(audioPages): \(Self.humanError(error))")
                        break
                    }

                    if let err = Self.rawError(dict) {
                        if err.code == 429 {
                            await appendDebug("audio 429 flood wait, sleeping…")
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            continue
                        }
                        errors.append("«\(chat.title)» (аудио): \(err.message) (\(err.code))")
                        await appendDebug("audio err p\(audioPages): \(err.code) \(err.message)")
                        break
                    }

                    let rawMsgs = (dict["messages"] as? [[String: Any]]) ?? []
                    let nextId = Self.asInt64(dict["next_from_message_id"])
                    let totalCount = Self.asInt(dict["total_count"])

                    if audioPages == 1 {
                        let types = rawMsgs.prefix(4).compactMap { ($0["content"] as? [String: Any])?["@type"] as? String }
                        await appendDebug("audio p1: msgs=\(rawMsgs.count), total=\(totalCount), next=\(nextId), types=\(types)")
                    }

                    if rawMsgs.isEmpty {
                        audioEmptyStreak += 1
                    } else {
                        audioEmptyStreak = 0
                        for msg in rawMsgs {
                            if let meta = self.extractTrackMeta(fromJSON: msg, fallbackChatId: chat.id, chatTitle: chat.title, existingById: existingById) {
                                discovered[meta.id] = meta
                                chatAudioFound += 1
                            }
                        }
                        await publishProgressSnapshot()
                    }

                    let foundSoFar = discovered.count
                    let chatRatio = expectedCount > 0 ? min(1.0, Double(chatAudioFound) / Double(expectedCount)) : min(0.9, Double(audioPages) * 0.1)
                    let globalProgress = (Double(index) + chatRatio * 0.8) / Double(max(chatsToScan.count, 1))
                    await MainActor.run {
                        self.scanFoundCount = foundSoFar
                        self.scanProgress = min(0.99, globalProgress)
                    }

                    if nextId == 0 || nextId == audioFromId || audioEmptyStreak >= 40 {
                        break
                    }
                    audioFromId = nextId
                }

                // 2) Аудиофайлы, отправленные как документы (.mp3, .m4a, .wav, .flac, .aac)
                var docFromId: Int64 = 0
                var docPages = 0
                var docEmptyStreak = 0
                var chatDocsFound = 0
                while !Task.isCancelled && docPages < 30 {
                    docPages += 1
                    guard let dict = try? await self.rawRequest([
                        "@type": "searchChatMessages",
                        "chat_id": chat.id,
                        "query": "",
                        "from_message_id": docFromId,
                        "offset": 0,
                        "limit": 100,
                        "filter": ["@type": "searchMessagesFilterDocument"]
                    ], client: client) else {
                        break
                    }
                    if let err = Self.rawError(dict) {
                        if err.code == 429 {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            continue
                        }
                        await appendDebug("doc err p\(docPages): \(err.code) \(err.message)")
                        break
                    }

                    let rawMsgs = (dict["messages"] as? [[String: Any]]) ?? []
                    let nextId = Self.asInt64(dict["next_from_message_id"])

                    if docPages == 1 && !rawMsgs.isEmpty {
                        let samples = rawMsgs.prefix(5).map { msg -> String in
                            let c = msg["content"] as? [String: Any]
                            let d = c?["document"] as? [String: Any]
                            let fn = (d?["file_name"] as? String) ?? "?"
                            let mm = (d?["mime_type"] as? String) ?? "?"
                            return "\(fn) [\(mm)]"
                        }.joined(separator: "; ")
                        await appendDebug("doc p1: msgs=\(rawMsgs.count), next=\(nextId) | \(samples)")
                    }

                    if rawMsgs.isEmpty {
                        docEmptyStreak += 1
                    } else {
                        docEmptyStreak = 0
                        for msg in rawMsgs {
                            if let meta = self.extractTrackMeta(fromJSON: msg, fallbackChatId: chat.id, chatTitle: chat.title, existingById: existingById) {
                                if discovered[meta.id] == nil {
                                    discovered[meta.id] = meta
                                    chatDocsFound += 1
                                }
                            }
                        }
                        await publishProgressSnapshot()
                    }

                    if nextId == 0 || nextId == docFromId || docEmptyStreak >= 15 {
                        break
                    }
                    docFromId = nextId
                }

                // 3) Фолбэк: проверяем историю чата напрямую через getChatHistory
                if chatAudioFound == 0 && chatDocsFound == 0 && !Task.isCancelled {
                    var histFromId: Int64 = 0
                    var histPages = 0
                    var histEmptyStreak = 0
                    while !Task.isCancelled && histPages < 20 {
                        histPages += 1
                        guard let dict = try? await self.rawRequest([
                            "@type": "getChatHistory",
                            "chat_id": chat.id,
                            "from_message_id": histFromId,
                            "offset": 0,
                            "limit": 100,
                            "only_local": false
                        ], client: client) else {
                            break
                        }
                        if let err = Self.rawError(dict) {
                            await appendDebug("hist err p\(histPages): \(err.code) \(err.message)")
                            break
                        }
                        let rawMsgs = (dict["messages"] as? [[String: Any]]) ?? []
                        if histPages == 1 {
                            let types = rawMsgs.prefix(5).compactMap { ($0["content"] as? [String: Any])?["@type"] as? String }
                            await appendDebug("hist p1: msgs=\(rawMsgs.count), types=\(types)")
                        }
                        if rawMsgs.isEmpty {
                            histEmptyStreak += 1
                            if histEmptyStreak >= 5 { break }
                            continue
                        }
                        histEmptyStreak = 0
                        for msg in rawMsgs {
                            if let meta = self.extractTrackMeta(fromJSON: msg, fallbackChatId: chat.id, chatTitle: chat.title, existingById: existingById) {
                                discovered[meta.id] = meta
                            }
                        }
                        await publishProgressSnapshot()
                        if let lastMsg = rawMsgs.last {
                            let oldestId = Self.asInt64(lastMsg["id"])
                            if oldestId != 0 && oldestId != histFromId {
                                histFromId = oldestId
                            } else {
                                break
                            }
                        } else {
                            break
                        }
                    }
                }

                await appendDebug("«\(chat.title)» готово: audio=\(chatAudioFound), docs=\(chatDocsFound)")
                _ = try? await self.rawRequest(["@type": "closeChat", "chat_id": chat.id], client: client)
            }

            if Task.isCancelled {
                await MainActor.run {
                    self.isScanning = false
                    self.scanStatusText = ""
                    self.scanBannerMessage = "Сканирование отменено"
                }
                return
            }

            let finalCatalog = discovered.values
                .filter { selectedIds.contains($0.chatId) }
                .sorted { $0.date > $1.date }

            let now = Foundation.Date()
            let errorSummary = errors.isEmpty ? nil : errors.joined(separator: "\n")
            await MainActor.run {
                self.catalog = finalCatalog
                self.lastScanDate = now
                UserDefaults.standard.set(now, forKey: self.lastScanKey)
                self.saveCatalog()
                self.rebuildDownloadStates()
                self.isScanning = false
                self.scanProgress = 1.0
                self.scanStatusText = ""
                self.scanErrorMessage = errorSummary
                if let errorSummary = errorSummary, finalCatalog.isEmpty {
                    self.scanIsError = true
                    self.scanBannerMessage = "Ошибка: \(errorSummary)"
                } else {
                    self.scanIsError = false
                    self.scanBannerMessage = "Найдено \(russianCount(finalCatalog.count, one: "трек", few: "трека", many: "треков"))"
                }
                MusicManager.shared.loadTracksFromDisk()
            }

            if errorSummary == nil {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await MainActor.run {
                    if !self.isScanning && !self.scanIsError {
                        self.scanBannerMessage = nil
                    }
                }
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
    }

    // MARK: Raw TDLib JSON Helper (устойчивый к новым/неожиданным полям TDLib)

    private struct RawTDQuery: TdQuery {
        let payload: [String: Any]
        func make(with extra: String?) throws -> Data {
            var dict = payload
            if let extra = extra { dict["@extra"] = extra }
            return try JSONSerialization.data(withJSONObject: dict, options: [])
        }
    }

    private func rawRequest(_ payload: [String: Any], client: TDLibClient) async throws -> [String: Any] {
        let query = RawTDQuery(payload: payload)
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try client.send(query: query) { data in
                    if let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                        continuation.resume(returning: obj)
                    } else {
                        continuation.resume(throwing: NSError(
                            domain: "TelegramManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Некорректный JSON-ответ от TDLib"]
                        ))
                    }
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func rawError(_ dict: [String: Any]) -> (code: Int, message: String)? {
        guard (dict["@type"] as? String) == "error" else { return nil }
        let code = asInt(dict["code"])
        let msg = (dict["message"] as? String) ?? "Неизвестная ошибка TDLib"
        return (code, msg)
    }

    private static func asInt(_ val: Any?) -> Int {
        if let i = val as? Int { return i }
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String, let i = Int(s) { return i }
        return 0
    }

    private static func asInt64(_ val: Any?) -> Int64 {
        if let i = val as? Int64 { return i }
        if let i = val as? Int { return Int64(i) }
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String, let i = Int64(s) { return i }
        return 0
    }

    private func extractTrackMeta(
        fromJSON msg: [String: Any],
        fallbackChatId: Int64,
        chatTitle: String,
        existingById: [String: TelegramTrackMeta]
    ) -> TelegramTrackMeta? {
        guard let content = msg["content"] as? [String: Any],
              let contentType = content["@type"] as? String else {
            return nil
        }

        let messageId = Self.asInt64(msg["id"])
        let chatId = Self.asInt64(msg["chat_id"]) != 0 ? Self.asInt64(msg["chat_id"]) : fallbackChatId
        let date = Self.asInt(msg["date"])
        guard messageId != 0 else { return nil }

        switch contentType {
        case "messageAudio":
            guard let audio = content["audio"] as? [String: Any] else { return nil }
            let rawFileName = ((audio["file_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mimeType = (audio["mime_type"] as? String) ?? ""
            let extFromName = (rawFileName as NSString).pathExtension.lowercased()
            let ext = Self.supportedExtension(extFromName, mimeType: mimeType) ?? "mp3"

            let rawTitle = ((audio["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackTitle = (rawFileName as NSString).deletingPathExtension
            let title = !rawTitle.isEmpty ? rawTitle : (!fallbackTitle.isEmpty ? fallbackTitle : "Трек \(messageId)")

            let rawArtist = ((audio["performer"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = !rawArtist.isEmpty ? rawArtist : chatTitle

            let fileDict = (audio["audio"] as? [String: Any]) ?? [:]
            let remoteDict = (fileDict["remote"] as? [String: Any]) ?? [:]
            let fileId = Self.asInt(fileDict["id"])
            let remoteFileId = (remoteDict["id"] as? String) ?? ""
            let remoteUniqueId = (remoteDict["unique_id"] as? String) ?? ""
            let size = max(Self.asInt64(fileDict["size"]), Self.asInt64(fileDict["expected_size"]))
            let duration = Self.asInt(audio["duration"])

            var hasThumb = false
            if let mini = audio["album_cover_minithumbnail"] as? [String: Any],
               let b64 = mini["data"] as? String,
               let data = Data(base64Encoded: b64) {
                hasThumb = true
                saveThumbnailIfNeeded(data: data, fileName: "tg_\(chatId)_\(messageId).\(ext)")
            }

            let tempKey = "tg_\(chatId)_\(messageId).\(ext)"
            let previousAlbum = existingById[tempKey]?.album
            let album = (previousAlbum?.isEmpty == false) ? previousAlbum! : chatTitle
            let lastAccess = existingById[tempKey]?.lastAccessedAt

            return TelegramTrackMeta(
                chatId: chatId,
                chatTitle: chatTitle,
                messageId: messageId,
                remoteFileId: remoteFileId,
                remoteUniqueId: remoteUniqueId,
                fileId: fileId,
                fileName: rawFileName.isEmpty ? "\(title).\(ext)" : rawFileName,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                size: size,
                ext: ext,
                date: date,
                lastAccessedAt: lastAccess,
                hasThumbnail: hasThumb
            )

        case "messageDocument":
            guard let doc = content["document"] as? [String: Any] else { return nil }
            let rawFileName = ((doc["file_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let mimeType = (doc["mime_type"] as? String) ?? ""
            let extFromName = (rawFileName as NSString).pathExtension.lowercased()
            guard let ext = Self.supportedExtension(extFromName, mimeType: mimeType) else {
                return nil
            }
            let baseName = (rawFileName as NSString).deletingPathExtension
            let parts = baseName.components(separatedBy: " - ")
            let artist: String
            let title: String
            if parts.count >= 2 {
                artist = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                title = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                artist = chatTitle
                title = baseName.isEmpty ? "Трек \(messageId)" : baseName
            }

            let fileDict = (doc["document"] as? [String: Any]) ?? [:]
            let remoteDict = (fileDict["remote"] as? [String: Any]) ?? [:]
            let fileId = Self.asInt(fileDict["id"])
            let remoteFileId = (remoteDict["id"] as? String) ?? ""
            let remoteUniqueId = (remoteDict["unique_id"] as? String) ?? ""
            let size = max(Self.asInt64(fileDict["size"]), Self.asInt64(fileDict["expected_size"]))

            let tempKey = "tg_\(chatId)_\(messageId).\(ext)"
            let previousAlbum = existingById[tempKey]?.album
            let album = (previousAlbum?.isEmpty == false) ? previousAlbum! : chatTitle
            let lastAccess = existingById[tempKey]?.lastAccessedAt

            return TelegramTrackMeta(
                chatId: chatId,
                chatTitle: chatTitle,
                messageId: messageId,
                remoteFileId: remoteFileId,
                remoteUniqueId: remoteUniqueId,
                fileId: fileId,
                fileName: rawFileName.isEmpty ? "\(title).\(ext)" : rawFileName,
                title: title,
                artist: artist,
                album: album,
                duration: 0,
                size: size,
                ext: ext,
                date: date,
                lastAccessedAt: lastAccess,
                hasThumbnail: false
            )

        default:
            return nil
        }
    }

    private func extractTrackMeta(
        from msg: Message,
        chatTitle: String,
        existingById: [String: TelegramTrackMeta]
    ) -> TelegramTrackMeta? {
        switch msg.content {
        case .messageAudio(let audioMsg):
            let audio = audioMsg.audio
            let rawFileName = audio.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let extFromName = (rawFileName as NSString).pathExtension.lowercased()
            let ext = Self.supportedExtension(extFromName, mimeType: audio.mimeType) ?? "mp3"

            let rawTitle = audio.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackTitle = (rawFileName as NSString).deletingPathExtension
            let title = !rawTitle.isEmpty ? rawTitle : (!fallbackTitle.isEmpty ? fallbackTitle : "Трек \(msg.id)")

            let rawArtist = audio.performer.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = !rawArtist.isEmpty ? rawArtist : chatTitle

            let tempKey = "tg_\(msg.chatId)_\(msg.id).\(ext)"
            let previousAlbum = existingById[tempKey]?.album
            let album = (previousAlbum?.isEmpty == false) ? previousAlbum! : chatTitle
            let lastAccess = existingById[tempKey]?.lastAccessedAt

            return TelegramTrackMeta(
                chatId: msg.chatId,
                chatTitle: chatTitle,
                messageId: msg.id,
                remoteFileId: audio.audio.remote.id,
                remoteUniqueId: audio.audio.remote.uniqueId,
                fileId: audio.audio.id,
                fileName: rawFileName.isEmpty ? "\(title).\(ext)" : rawFileName,
                title: title,
                artist: artist,
                album: album,
                duration: audio.duration,
                size: max(audio.audio.size, audio.audio.expectedSize),
                ext: ext,
                date: msg.date,
                lastAccessedAt: lastAccess,
                hasThumbnail: audio.albumCoverMinithumbnail != nil
            )

        case .messageDocument(let docMsg):
            let doc = docMsg.document
            let rawFileName = doc.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let extFromName = (rawFileName as NSString).pathExtension.lowercased()
            guard let ext = Self.supportedExtension(extFromName, mimeType: doc.mimeType) else {
                return nil
            }
            let baseName = (rawFileName as NSString).deletingPathExtension
            let parts = baseName.components(separatedBy: " - ")
            let artist: String
            let title: String
            if parts.count >= 2 {
                artist = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                title = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                artist = chatTitle
                title = baseName.isEmpty ? "Трек \(msg.id)" : baseName
            }

            let tempKey = "tg_\(msg.chatId)_\(msg.id).\(ext)"
            let previousAlbum = existingById[tempKey]?.album
            let album = (previousAlbum?.isEmpty == false) ? previousAlbum! : chatTitle
            let lastAccess = existingById[tempKey]?.lastAccessedAt

            return TelegramTrackMeta(
                chatId: msg.chatId,
                chatTitle: chatTitle,
                messageId: msg.id,
                remoteFileId: doc.document.remote.id,
                remoteUniqueId: doc.document.remote.uniqueId,
                fileId: doc.document.id,
                fileName: rawFileName.isEmpty ? "\(title).\(ext)" : rawFileName,
                title: title,
                artist: artist,
                album: album,
                duration: 0,
                size: max(doc.document.size, doc.document.expectedSize),
                ext: ext,
                date: msg.date,
                lastAccessedAt: lastAccess,
                hasThumbnail: false
            )

        default:
            return nil
        }
    }

    private static func supportedExtension(_ ext: String, mimeType: String) -> String? {
        let supported = ["mp3", "m4a", "m4b", "m4r", "wav", "aac", "flac", "aiff", "aif", "caf", "alac"]
        if supported.contains(ext) { return ext }
        let mime = mimeType.lowercased()
        if mime.contains("ogg") || mime.contains("opus") || ext == "ogg" || ext == "opus" { return nil }
        if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
        if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return "m4a" }
        if mime.contains("wav") || mime.contains("x-wav") { return "wav" }
        if mime.contains("flac") { return "flac" }
        if mime.contains("aiff") || mime.contains("x-aiff") { return "aiff" }
        if mime.hasPrefix("audio/") { return ext.isEmpty ? "mp3" : ext }
        return nil
    }

    private func saveThumbnailIfNeeded(data: Data, fileName: String, overwrite: Bool = false) {
        let url = thumbnailURL(for: fileName)
        if !overwrite && fm.fileExists(atPath: url.path) { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: File Download & Caching

    private func handleFileUpdate(_ file: TDLibKit.File) {
        downloadQueueLock.lock()
        let trackId = fileIdToTrackId[file.id]
        downloadQueueLock.unlock()

        guard let trackId = trackId else { return }

        if file.local.isDownloadingCompleted && !file.local.path.isEmpty {
            downloadQueueLock.lock()
            let waiters = activeFileWaiters.removeValue(forKey: file.id) ?? []
            fileIdToTrackId.removeValue(forKey: file.id)
            downloadQueueLock.unlock()

            for cont in waiters {
                cont.resume(returning: file.local.path)
            }
        } else if file.local.isDownloadingActive {
            let expected = max(file.size, file.expectedSize)
            let progress = expected > 0 ? min(0.99, Double(file.local.downloadedSize) / Double(expected)) : 0.05
            DispatchQueue.main.async {
                self.downloadStates[trackId] = .downloading(progress: progress)
            }
        }
    }

    /// Скачивает Telegram-трек. Если `permanent == true`, сохраняет навсегда в Documents/TelegramMusic.
    /// Иначе сохраняет во временный кэш Caches/TelegramTemp (с автоочисткой > 10 файлов).
    func ensureTrackFile(for trackURL: URL, permanent: Bool, priority: Int = 24) async throws -> URL {
        let key = trackURL.lastPathComponent
        let permURL = permanentURL(for: key)
        if fm.fileExists(atPath: permURL.path) {
            await MainActor.run {
                self.downloadStates[key] = .downloaded
            }
            return permURL
        }

        let tmpURL = tempURL(for: key)
        if fm.fileExists(atPath: tmpURL.path) {
            if permanent {
                // Повышаем статус: переносим из временного кэша в постоянную память
                try? fm.moveItem(at: tmpURL, to: permURL)
                removeTempLRU(key)
                await MainActor.run {
                    self.downloadStates[key] = .downloaded
                    self.recomputeStorageStats()
                }
                return permURL
            } else {
                touchTempLRU(key)
                await MainActor.run {
                    self.downloadStates[key] = .tempCached
                }
                return tmpURL
            }
        }

        guard let meta = catalogById[key] else {
            throw NSError(domain: "TelegramManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "Трек не найден в каталоге Telegram"])
        }
        guard let client = client, authStep == .ready else {
            throw NSError(domain: "TelegramManager", code: 401, userInfo: [NSLocalizedDescriptionKey: "Сначала войдите в Telegram"])
        }

        await MainActor.run {
            self.downloadStates[key] = .downloading(progress: 0.02)
        }

        do {
            // Получаем актуальный fileId (из сообщения или по remoteFileId)
            var fileId = meta.fileId
            if !meta.remoteFileId.isEmpty {
                if let resolved = try? await client.getRemoteFile(
                    fileType: .fileTypeAudio,
                    remoteFileId: meta.remoteFileId
                ) {
                    fileId = resolved.id
                }
            }
            if fileId <= 0, let msg = try? await client.getMessage(chatId: meta.chatId, messageId: meta.messageId) {
                switch msg.content {
                case .messageAudio(let a): fileId = a.audio.audio.id
                case .messageDocument(let d): fileId = d.document.document.id
                default: break
                }
            }

            let localPath = try await downloadTDLibFile(client: client, fileId: fileId, trackId: key, priority: priority)
            let sourceURL = URL(fileURLWithPath: localPath)
            let destination = permanent ? permURL : tmpURL

            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            try fm.copyItem(at: sourceURL, to: destination)

            // Удаляем дубликат из внутренней папки TDLib, чтобы не расходовать место дважды
            _ = try? await client.deleteFile(fileId: fileId)

            if permanent {
                if fm.fileExists(atPath: tmpURL.path) {
                    try? fm.removeItem(at: tmpURL)
                }
                removeTempLRU(key)
            } else {
                touchTempLRU(key)
                enforceTempCacheLimit(protecting: key)
            }

            // Извлекаем реальные теги альбома/обложку из скачанного файла и обновляем каталог
            extractEmbeddedMetadataIfNeeded(from: destination, trackKey: key)

            await MainActor.run {
                self.downloadStates[key] = permanent ? .downloaded : .tempCached
                self.recomputeStorageStats()
            }
            return destination
        } catch {
            await MainActor.run {
                if self.fm.fileExists(atPath: permURL.path) {
                    self.downloadStates[key] = .downloaded
                } else if self.fm.fileExists(atPath: tmpURL.path) {
                    self.downloadStates[key] = .tempCached
                } else {
                    self.downloadStates[key] = .notDownloaded
                }
            }
            throw error
        }
    }

    private func downloadTDLibFile(client: TDLibClient, fileId: Int, trackId: String, priority: Int) async throws -> String {
        let initial = try await client.downloadFile(
            fileId: fileId,
            limit: 0,
            offset: 0,
            priority: priority,
            synchronous: false
        )
        if initial.local.isDownloadingCompleted && !initial.local.path.isEmpty {
            return initial.local.path
        }

        return try await withCheckedThrowingContinuation { continuation in
            downloadQueueLock.lock()
            fileIdToTrackId[fileId] = trackId
            activeFileWaiters[fileId, default: []].append(continuation)
            downloadQueueLock.unlock()
        }
    }

    private func extractEmbeddedMetadataIfNeeded(from fileURL: URL, trackKey: String) {
        let asset = AVAsset(url: fileURL)
        var discoveredAlbum: String?
        var discoveredArtwork: Data?
        for item in asset.metadata {
            guard let key = item.commonKey else { continue }
            if key == .commonKeyAlbumName,
               let val = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                discoveredAlbum = val
            }
            if key == .commonKeyArtwork, let data = item.dataValue {
                discoveredArtwork = data
            }
        }
        if let art = discoveredArtwork {
            saveThumbnailIfNeeded(data: art, fileName: trackKey, overwrite: true)
            ArtworkManager.shared.invalidateEmbeddedCache(for: trackKey)
        }
        if let album = discoveredAlbum {
            DispatchQueue.main.async {
                if let idx = self.catalog.firstIndex(where: { $0.id == trackKey }),
                   self.catalog[idx].album != album {
                    self.catalog[idx].album = album
                    self.catalogById[trackKey] = self.catalog[idx]
                    self.saveCatalog()
                    MusicManager.shared.loadTracksFromDisk()
                }
            }
        }
    }

    /// Удобный метод для кнопки «Скачать» на одном треке
    func downloadPermanently(_ trackURL: URL) {
        guard isTelegramTrack(trackURL) else { return }
        Task {
            _ = try? await ensureTrackFile(for: trackURL, permanent: true, priority: 28)
        }
    }

    /// Массовое скачивание списка треков (например, плейлиста, альбома, автора или всей медиатеки)
    func downloadAllPermanently(tracks: [Track]) {
        let pending = tracks.filter { $0.isFromTelegram && !isPermanentlyDownloaded($0.url) }
        guard !pending.isEmpty else { return }

        batchDownloadTask?.cancel()
        isBatchDownloading = true
        batchCompletedCount = 0
        batchTotalCount = pending.count

        batchDownloadTask = Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            for (idx, track) in pending.enumerated() {
                if Task.isCancelled { break }
                _ = try? await self.ensureTrackFile(for: track.url, permanent: true, priority: 16)
                await MainActor.run {
                    self.batchCompletedCount = idx + 1
                }
            }
            await MainActor.run {
                self.isBatchDownloading = false
                self.batchCompletedCount = 0
                self.batchTotalCount = 0
            }
        }
    }

    func cancelBatchDownload() {
        batchDownloadTask?.cancel()
        isBatchDownloading = false
        batchCompletedCount = 0
        batchTotalCount = 0
    }

    /// Предзагружает ±2 трека вокруг текущего индекса в очереди воспроизведения
    func prefetchNeighbors(around index: Int, in queue: [Track]) {
        prefetchTask?.cancel()
        guard !queue.isEmpty && authStep == .ready else { return }

        let permanent = autoDownloadPermanent
        var candidateURLs: [URL] = []
        for offset in [-1, 1, -2, 2] {
            let target = index + offset
            if queue.indices.contains(target) {
                let track = queue[target]
                if track.isFromTelegram {
                    let alreadyReady = permanent
                        ? isPermanentlyDownloaded(track.url)
                        : (existingPlayableURL(for: track.url) != nil)
                    if !alreadyReady {
                        candidateURLs.append(track.url)
                    }
                }
            }
        }
        guard !candidateURLs.isEmpty else { return }

        prefetchTask = Task.detached(priority: .background) { [weak self] in
            guard let self = self else { return }
            for url in candidateURLs {
                if Task.isCancelled { break }
                _ = try? await self.ensureTrackFile(for: url, permanent: permanent, priority: 8)
            }
        }
    }

    // MARK: Deletion & Cache Cleanup

    func removeDownloadedFile(for trackURL: URL) {
        let key = trackURL.lastPathComponent
        try? fm.removeItem(at: permanentURL(for: key))
        try? fm.removeItem(at: tempURL(for: key))
        removeTempLRU(key)
        downloadStates[key] = .notDownloaded
        recomputeStorageStats()
    }

    func removeDownloadedFiles(in tracks: [Track]) {
        for track in tracks where track.isFromTelegram {
            let key = track.url.lastPathComponent
            try? fm.removeItem(at: permanentURL(for: key))
            downloadStates[key] = fm.fileExists(atPath: tempURL(for: key).path) ? .tempCached : .notDownloaded
        }
        recomputeStorageStats()
    }

    func clearTempCache() {
        let files = (try? fm.contentsOfDirectory(at: tempCacheDir, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            try? fm.removeItem(at: file)
        }
        lruOrder.removeAll()
        saveLRU()
        rebuildDownloadStates()
        recomputeStorageStats()
    }

    func clearAllPermanentDownloads() {
        let files = (try? fm.contentsOfDirectory(at: permanentMusicDir, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            try? fm.removeItem(at: file)
        }
        rebuildDownloadStates()
        recomputeStorageStats()
    }

    // MARK: LRU Temp Cache (max 10 tracks)

    private func touchTempLRU(_ key: String) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        saveLRU()
    }

    private func removeTempLRU(_ key: String) {
        lruOrder.removeAll { $0 == key }
        saveLRU()
    }

    private func enforceTempCacheLimit(protecting protectedKey: String) {
        // Добавляем на диск существующие файлы, если их не было в LRU
        let files = (try? fm.contentsOfDirectory(at: tempCacheDir, includingPropertiesForKeys: nil)) ?? []
        let diskKeys = Set(files.map { $0.lastPathComponent })
        lruOrder.removeAll { !diskKeys.contains($0) }
        for k in diskKeys where !lruOrder.contains(k) {
            lruOrder.insert(k, at: 0)
        }

        let currentPlayingKey = MusicManager.shared.audioPlayer?.url?.lastPathComponent
        while lruOrder.count > Self.tempCacheLimit {
            guard let victimIndex = lruOrder.firstIndex(where: { $0 != protectedKey && $0 != currentPlayingKey }) else {
                break
            }
            let victim = lruOrder.remove(at: victimIndex)
            try? fm.removeItem(at: tempURL(for: victim))
            DispatchQueue.main.async {
                if !self.fm.fileExists(atPath: self.permanentURL(for: victim).path) {
                    self.downloadStates[victim] = .notDownloaded
                }
            }
        }
        saveLRU()
    }

    private func saveLRU() {
        if let data = try? JSONEncoder().encode(lruOrder) {
            try? data.write(to: lruFileURL, options: .atomic)
        }
    }

    private func loadLRU() {
        guard let data = try? Data(contentsOf: lruFileURL),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else { return }
        lruOrder = decoded
    }

    // MARK: Persistence

    private func saveCatalog() {
        catalogById = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        if let data = try? JSONEncoder().encode(catalog) {
            try? data.write(to: catalogFileURL, options: .atomic)
        }
    }

    private func loadCatalog() {
        guard let data = try? Data(contentsOf: catalogFileURL),
              let decoded = try? JSONDecoder().decode([TelegramTrackMeta].self, from: data)
        else { return }
        catalog = decoded
        catalogById = Dictionary(uniqueKeysWithValues: decoded.map { ($0.id, $0) })
    }

    private func rebuildDownloadStates() {
        var states: [String: TelegramDownloadState] = [:]
        for meta in catalog {
            let key = meta.stableFileName
            if fm.fileExists(atPath: permanentURL(for: key).path) {
                states[key] = .downloaded
            } else if fm.fileExists(atPath: tempURL(for: key).path) {
                states[key] = .tempCached
            } else {
                states[key] = .notDownloaded
            }
        }
        downloadStates = states
    }

    func recomputeStorageStats() {
        let perm = Self.folderStats(permanentMusicDir)
        let temp = Self.folderStats(tempCacheDir)
        permanentCacheCount = perm.count
        permanentCacheBytes = perm.bytes
        tempCacheCount = temp.count
        tempCacheBytes = temp.bytes
    }

    private static func folderStats(_ url: URL) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return (0, 0)
        }
        var total: Int64 = 0
        for item in items {
            let sz = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(sz)
        }
        return (items.count, total)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useMB, .useKB, .useGB]
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }

    private static func humanError(_ error: Swift.Error) -> String {
        if let tdErr = error as? TDLibKit.Error {
            return tdErr.message
        }
        return error.localizedDescription
    }
}

// MARK: - Индикатор статуса загрузки трека

struct TrackDownloadStatusBadge: View {
    @ObservedObject var telegram = TelegramManager.shared
    let track: Track

    var body: some View {
        if track.isFromTelegram {
            let state = telegram.state(for: track.url)
            switch state {
            case .notDownloaded:
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
            case .tempCached:
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.orange)
            case .downloaded:
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.green)
            case .downloading(let progress):
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.08, CGFloat(progress)))
                        .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 16, height: 16)
            }
        }
    }
}

// MARK: - Баннер прогресса сканирования на главной

struct TelegramScanProgressBanner: View {
    @ObservedObject var telegram = TelegramManager.shared

    var body: some View {
        if telegram.isScanning {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView()
                        .scaleEffect(0.9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(telegram.scanStatusText.isEmpty ? "Сканирование Telegram…" : telegram.scanStatusText)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("Найдено: \(russianCount(telegram.scanFoundCount, one: "трек", few: "трека", many: "треков"))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(action: { telegram.cancelScan() }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                }
                ProgressView(value: telegram.scanProgress)
                    .tint(.blue)
            }
            .padding(12)
            .background(Color.blue.opacity(0.10))
            .cornerRadius(12)
        } else if let msg = telegram.scanBannerMessage {
            HStack(spacing: 8) {
                Image(systemName: telegram.scanIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundColor(telegram.scanIsError ? .red : .blue)
                Text(msg)
                    .font(.caption.weight(.medium))
                    .foregroundColor(telegram.scanIsError ? .red : .primary)
                Spacer()
                Button(action: {
                    telegram.scanBannerMessage = nil
                    telegram.scanIsError = false
                }) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background((telegram.scanIsError ? Color.red : Color.blue).opacity(0.10))
            .cornerRadius(10)
        }
    }
}

// MARK: - Экран Telegram (Авторизация, Чаты, Кэш и Сканирование)

struct TelegramView: View {
    @ObservedObject var telegram = TelegramManager.shared
    @ObservedObject var manager = MusicManager.shared
    @AppStorage(TelegramManager.autoDownloadPermanentKey) private var autoDownloadPermanent: Bool = false
    @AppStorage(TelegramManager.autoScanOnLaunchKey) private var autoScanOnLaunch: Bool = true

    @State private var apiIdInput: String = ""
    @State private var apiHashInput: String = ""
    @State private var phoneInput: String = ""
    @State private var codeInput: String = ""
    @State private var passwordInput: String = ""

    @State private var showChatPicker = false
    @State private var showLogOutAlert = false
    @State private var showClearAllDownloadsAlert = false

    var body: some View {
        Form {
            switch telegram.authStep {
            case .needsCredentials:
                credentialsSection
            case .waitingParameters:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Подключение к Telegram…")
                            .foregroundColor(.secondary)
                    }
                }
            case .waitingPhoneNumber:
                phoneSection
            case .waitingCode:
                codeSection
            case .waitingPassword(let hint):
                passwordSection(hint: hint)
            case .ready:
                connectedSections
            case .loggingOut, .closed:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Обновление сессии…")
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let err = telegram.authError, !err.isEmpty {
                Section {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                        .font(.caption)
                }
            }
        }
        .navigationTitle("Telegram")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if apiIdInput.isEmpty && telegram.savedApiId > 0 {
                apiIdInput = String(telegram.savedApiId)
            }
            if apiHashInput.isEmpty && !telegram.savedApiHash.isEmpty {
                apiHashInput = telegram.savedApiHash
            }
        }
        .sheet(isPresented: $showChatPicker) {
            TelegramChatPickerView()
        }
        .alert("Выйти из Telegram?", isPresented: $showLogOutAlert) {
            Button("Отмена", role: .cancel) {}
            Button("Выйти", role: .destructive) {
                telegram.logOut()
            }
        } message: {
            Text("Вы сможете войти снова позже. Скачанные локально треки останутся в кэше до удаления.")
        }
        .alert("Удалить все загрузки?", isPresented: $showClearAllDownloadsAlert) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                telegram.clearAllPermanentDownloads()
            }
        } message: {
            Text("Файлы будут удалены с устройства, но сами треки останутся в списке и их можно скачать заново.")
        }
    }

    private var credentialsSection: some View {
        Section(
            header: Text("Ключи Telegram API"),
            footer: Text("Получите api_id и api_hash на my.telegram.org → API development tools. Ключи хранятся только локально на вашем устройстве.")
        ) {
            TextField("api_id (число)", text: $apiIdInput)
                .keyboardType(.numberPad)
            TextField("api_hash", text: $apiHashInput)
                .autocapitalization(.none)
                .disableAutocorrection(true)

            Button(action: {
                telegram.saveCredentialsAndStart(apiIdString: apiIdInput, apiHash: apiHashInput)
            }) {
                Text("Продолжить")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.blue)
            }
        }
    }

    private var phoneSection: some View {
        Section(
            header: Text("Вход в аккаунт"),
            footer: Text("Введите номер телефона в международном формате, например +79991234567.")
        ) {
            TextField("+79991234567", text: $phoneInput)
                .keyboardType(.phonePad)

            Button(action: {
                telegram.submitPhoneNumber(phoneInput)
            }) {
                HStack {
                    if telegram.isAuthBusy {
                        ProgressView().padding(.trailing, 6)
                    }
                    Text("Получить код")
                        .font(.body.weight(.semibold))
                }
            }
            .disabled(telegram.isAuthBusy)

            Button("Изменить api_id / api_hash", role: .destructive) {
                telegram.clearCredentials()
            }
            .font(.subheadline)
        }
    }

    private var codeSection: some View {
        Section(
            header: Text("Код подтверждения"),
            footer: Text("Мы отправили код в приложение Telegram или по SMS.")
        ) {
            TextField("Код из сообщения", text: $codeInput)
                .keyboardType(.numberPad)

            Button(action: {
                telegram.submitCode(codeInput)
            }) {
                HStack {
                    if telegram.isAuthBusy {
                        ProgressView().padding(.trailing, 6)
                    }
                    Text("Подтвердить")
                        .font(.body.weight(.semibold))
                }
            }
            .disabled(telegram.isAuthBusy)

            Button("Отправить код повторно") {
                telegram.resendCode()
            }
            .font(.subheadline)

            Button("Изменить номер", role: .destructive) {
                codeInput = ""
                telegram.restartPhoneEntry()
            }
            .font(.subheadline)
        }
    }

    private func passwordSection(hint: String) -> some View {
        Section(
            header: Text("Двухэтапная аутентификация"),
            footer: Text(hint.isEmpty ? "Введите облачный пароль от вашего аккаунта Telegram." : "Подсказка: \(hint)")
        ) {
            SecureField("Облачный пароль", text: $passwordInput)

            Button(action: {
                telegram.submitPassword(passwordInput)
            }) {
                HStack {
                    if telegram.isAuthBusy {
                        ProgressView().padding(.trailing, 6)
                    }
                    Text("Войти")
                        .font(.body.weight(.semibold))
                }
            }
            .disabled(telegram.isAuthBusy)

            Button("Сбросить вход", role: .destructive) {
                passwordInput = ""
                telegram.restartPhoneEntry()
            }
            .font(.subheadline)
        }
    }

    @ViewBuilder
    private var connectedSections: some View {
        Section(header: Text("Аккаунт")) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.blue.opacity(0.15))
                    Image(systemName: "paperplane.fill")
                        .foregroundColor(.blue)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(telegram.accountName.isEmpty ? "Подключено" : telegram.accountName)
                        .font(.headline)
                    if !telegram.accountUsername.isEmpty {
                        Text(telegram.accountUsername)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }

        Section(header: Text("Чаты-источники музыки")) {
            if telegram.selectedChats.isEmpty {
                Text("Чаты не выбраны")
                    .foregroundColor(.secondary)
            } else {
                ForEach(telegram.selectedChats) { chat in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chat.title)
                                .lineLimit(1)
                            Text(chat.subtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(russianCount(telegram.catalog.filter { $0.chatId == chat.id }.count, one: "трек", few: "трека", many: "треков"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            telegram.removeSelectedChat(chat)
                        } label: {
                            Label("Убрать", systemImage: "trash")
                        }
                    }
                }
            }

            Button(action: { showChatPicker = true }) {
                Label("Выбрать чаты…", systemImage: "plus.bubble")
                    .foregroundColor(.blue)
            }
        }

        Section(header: Text("Синхронизация")) {
            Toggle("Автосканирование при запуске", isOn: $autoScanOnLaunch)

            if telegram.isScanning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProgressView().padding(.trailing, 4)
                        Text(telegram.scanStatusText)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Button("Стоп") {
                            telegram.cancelScan()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.red)
                    }
                    ProgressView(value: telegram.scanProgress)
                        .tint(.blue)
                    Text("Найдено треков: \(telegram.scanFoundCount)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                Button(action: { telegram.startScanSelectedChats() }) {
                    Label("Повторно сканировать треки", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundColor(.blue)
                }
                .disabled(telegram.selectedChats.isEmpty)
            }

            InfoRow(title: "В каталоге", value: russianCount(telegram.catalog.count, one: "трек", few: "трека", many: "треков"))
            if let last = telegram.lastScanDate {
                InfoRow(title: "Последний скан", value: Self.dateFormatter.string(from: last))
            }
            if let err = telegram.scanErrorMessage, !err.isEmpty {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
            }
            if !telegram.scanDebugText.isEmpty {
                Text(telegram.scanDebugText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
        }

        Section(
            header: Text("Кэш и автозагрузка"),
            footer: Text("Когда выключено: треки кэшируются временно (±2 соседних трека в фоне, максимум 10 треков). Когда включено: проигранные и предзагруженные треки сохраняются навсегда.")
        ) {
            Toggle("Автоматически скачивать навсегда", isOn: $autoDownloadPermanent)

            InfoRow(
                title: "Временный кэш",
                value: "\(telegram.tempCacheCount)/\(TelegramManager.tempCacheLimit) • \(TelegramManager.formatBytes(telegram.tempCacheBytes))"
            )
            InfoRow(
                title: "Скачано навсегда",
                value: "\(telegram.permanentCacheCount) • \(TelegramManager.formatBytes(telegram.permanentCacheBytes))"
            )

            if telegram.isBatchDownloading {
                HStack {
                    ProgressView().padding(.trailing, 6)
                    Text("Загрузка \(telegram.batchCompletedCount) из \(telegram.batchTotalCount)…")
                        .font(.subheadline)
                    Spacer()
                    Button("Стоп") { telegram.cancelBatchDownload() }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.red)
                }
            } else if !telegram.catalog.isEmpty {
                Button(action: {
                    let tgTracks = manager.tracks.filter { $0.isFromTelegram }
                    telegram.downloadAllPermanently(tracks: tgTracks)
                }) {
                    Label("Скачать все треки из чатов", systemImage: "icloud.and.arrow.down")
                        .foregroundColor(.blue)
                }
            }

            if telegram.tempCacheCount > 0 {
                Button(role: .destructive, action: { telegram.clearTempCache() }) {
                    Text("Очистить временный кэш")
                }
            }

            if telegram.permanentCacheCount > 0 {
                Button(role: .destructive, action: { showClearAllDownloadsAlert = true }) {
                    Text("Удалить все загрузки")
                }
            }
        }

        Section {
            Button(role: .destructive, action: { showLogOutAlert = true }) {
                Text("Выйти из аккаунта Telegram")
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()
}

// MARK: - Выбор чатов Telegram (список + поиск + мультивыбор)

struct TelegramChatPickerView: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var telegram = TelegramManager.shared
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        NavigationView {
            Group {
                if telegram.isLoadingChats && telegram.availableChats.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Загрузка чатов…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                } else if telegram.availableChats.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 46, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Чаты не найдены")
                            .font(.headline)
                        Text("Попробуйте ввести название или @username в поиске")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else {
                    List {
                        ForEach(telegram.availableChats) { chat in
                            let selected = telegram.isChatSelected(chat.id)
                            Button(action: { telegram.toggleChatSelection(chat) }) {
                                HStack(spacing: 12) {
                                    ZStack {
                                        Circle()
                                            .fill(chat.isChannel ? Color.blue.opacity(0.15) : Color.secondary.opacity(0.15))
                                        Image(systemName: chat.isChannel ? "megaphone.fill" : "bubble.left.fill")
                                            .font(.system(size: 16))
                                            .foregroundColor(chat.isChannel ? .blue : .secondary)
                                    }
                                    .frame(width: 40, height: 40)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(chat.title)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Text(chat.subtitle)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }

                                    Spacer()

                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22))
                                        .foregroundColor(selected ? .blue : .secondary.opacity(0.5))
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Выбор чатов")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск чата или @username")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Обновить") {
                        Task { await telegram.searchChats(query: searchText) }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Готово") {
                        dismiss()
                        if !telegram.selectedChats.isEmpty {
                            telegram.startScanSelectedChats()
                        }
                    }
                    .font(.body.weight(.bold))
                }
            }
            .onChange(of: searchText) { newQuery in
                searchTask?.cancel()
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                    await telegram.searchChats(query: newQuery)
                }
            }
            .onAppear {
                Task { await telegram.loadChats() }
            }
        }
    }
}
