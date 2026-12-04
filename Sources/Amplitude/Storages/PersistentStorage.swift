//
//  PersistentStorage.swift
//
//
//  Created by Marvin Liu on 10/28/22.
//

import Foundation

#if AMPLITUDE_DISABLE_UIKIT
@_spi(Internal) import AmplitudeCoreNoUIKit
#else
@_spi(Internal) import AmplitudeCore
#endif

class PersistentStorage: Storage, UploadRequestStateStorage {
    typealias EventBlock = URL

    static internal func getEventStoragePrefix(_ apiKey: String, _ instanceName: String) -> String {
        return "storage-\(apiKey)-\(instanceName)"
    }

    static internal func getIdentifyStoragePrefix(_ apiKey: String, _ instanceName: String) -> String {
        return "identify-\(apiKey)-\(instanceName)"
    }

    let storagePrefix: String
    let userDefaults: UserDefaults?
    let fileManager: FileManager
    private var outputStream: OutputFileStream?
    // Store event.callback in memory as it cannot be ser/deser in files. Access only on syncQueue.
    private var eventCallbackMap = [String: EventCallback]()
    private var didExcludeStorageFromBackup = false
    private var didMigrateEventFiles = false
    private var appPath: String!
    let syncQueue = DispatchQueueHolder.storageQueue
    let storageVersionKey: String
    let logger: (any Logger)?
    let diagonostics: Diagnostics
    @AtomicRef private(set) var diagnosticsClient: CoreDiagnostics?

    init(storagePrefix: String, logger: (any Logger)?, diagonostics: Diagnostics, diagnosticsClient: CoreDiagnostics?) {
        self.storagePrefix = storagePrefix == PersistentStorage.DEFAULT_STORAGE_PREFIX || storagePrefix.starts(with: "\(PersistentStorage.DEFAULT_STORAGE_PREFIX)-")
            ? storagePrefix
            : "\(PersistentStorage.DEFAULT_STORAGE_PREFIX)-\(storagePrefix)"
        self.userDefaults = UserDefaults(suiteName: "\(PersistentStorage.AMP_STORAGE_PREFIX).\(self.storagePrefix)")
        self.fileManager = FileManager.default
        self.storageVersionKey = "\(PersistentStorage.STORAGE_VERSION).\(self.storagePrefix)"
        self.logger = logger
        self.diagonostics = diagonostics
        self.diagnosticsClient = diagnosticsClient
        // Make sure Amplitude data is sandboxed per app
        self.appPath = Self.getAppPath(sandboxed: isStorageSandboxed())
    }

    func setDiagnosticsClientIfNeeded(_ client: CoreDiagnostics) {
        _diagnosticsClient.withLock { current in
            if current == nil { current = client }
        }
    }

    func migrateIfNeeded() {
        syncQueue.sync {
            guard !didMigrateEventFiles else { return }
            migrateLegacyStorageDirectories()
            handleV1Files()
            didMigrateEventFiles = true
        }
    }

    func write(key: StorageKey, value: Any?) throws {
        try syncQueue.sync {
            switch key {
            case .EVENTS:
                if let event = value as? BaseEvent {
                    let json = try encodeEvent(event)
                    storeEvent(toFile: getCurrentEventFile(), jsonString: json)
                    if let eventCallback = event.callback, let eventInsertId = event.insertId {
                        eventCallbackMap[eventInsertId] = eventCallback
                    }
                }
            default:
                if isBasicType(value: value) {
                    userDefaults?.set(value, forKey: key.rawValue)
                } else {
                    throw Exception.unsupportedType
                }
            }
        }
    }

    func read<T>(key: StorageKey) -> T? {
        syncQueue.sync {
            var result: T?
            switch key {
            case .EVENTS:
                result = getEventFiles() as? T
            default:
                result = userDefaults?.object(forKey: key.rawValue) as? T
            }
            return result
        }
    }

    func getEventsString(eventBlock: EventBlock) -> String? {
        var content: String?
        do {
            content = try String(contentsOf: eventBlock, encoding: .utf8)
            if eventBlock.hasPrefix(PersistentStorage.STORAGE_V2_PREFIX) {
                // v2 file
                return readV2File(content: content!)
            } else {
                // handle v1 file
                return readV1File(content: content!)
            }
        } catch {
            diagnosticsClient?.increment(name: "analytics.events.file.read.failed")
            diagnosticsClient?.recordEvent(name: "analytics.events.file.read.failed", properties: [
                "error": error.sanitizedDescription
            ])
            logger?.error(message: "Could not read events file: error \(error.sanitizedDescription)")
            // Quarantine the unreadable file so the upload pipeline can make progress.
            // Without this, the same file blocks every subsequent flush forever.
            quarantineUnreadableFile(eventBlock)
        }
        return content
    }

    private func quarantineUnreadableFile(_ file: URL) {
        syncQueue.sync {
            guard fileManager.fileExists(atPath: file.path) else { return }
            let quarantineDir = getQuarantineDirectory()
            let timestamp = Int(Date().timeIntervalSince1970)
            let target = quarantineDir.appendingPathComponent("\(file.lastPathComponent).\(timestamp)")
            do {
                try fileManager.createDirectory(at: quarantineDir, withIntermediateDirectories: true, attributes: nil)
                try fileManager.moveItem(at: file, to: target)
                logger?.error(message: "Quarantined unreadable events file")
                if let contents = try? fileManager.contentsOfDirectory(atPath: quarantineDir.path) {
                    diagnosticsClient?.recordHistogram(name: "analytics.events.file.quarantined.count", value: Double(contents.count))
                }
            } catch {
                diagnosticsClient?.increment(name: "analytics.events.file.quarantine.failed")
                diagnosticsClient?.recordEvent(name: "analytics.events.file.quarantine.failed", properties: [
                    "error": error.sanitizedDescription
                ])
                logger?.error(message: "Unable to quarantine unreadable events file: error \(error.sanitizedDescription)")
            }
        }
    }

    private func getQuarantineDirectory() -> URL {
        return getEventsStorageDirectory(createDirectory: false)
            .appendingPathComponent(PersistentStorage.QUARANTINE_DIR_NAME)
    }

    // Reuse the instance-scoped suite. UserDefaults persistence is best effort.
    var uploadRequestPending: Bool {
        get { syncQueue.sync { userDefaults?.bool(forKey: "upload_request_pending") ?? false } }
        set {
            syncQueue.sync {
                if newValue {
                    userDefaults?.set(true, forKey: "upload_request_pending")
                } else {
                    userDefaults?.removeObject(forKey: "upload_request_pending")
                }
            }
        }
    }

    func remove(eventBlock: EventBlock) {
        syncQueue.sync {
            do {
                try fileManager.removeItem(atPath: eventBlock.path)
            } catch {
                diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
                logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
            }
        }
    }

    func splitBlock(eventBlock: EventBlock, events: [BaseEvent]) {
        syncQueue.sync {
            let total = events.count
            let half = total / 2
            let leftSplit = Array(events[0..<half])
            let rightSplit = Array(events[half..<total])
            storeEventsInNewFile(toFile: eventBlock.appendFileNameSuffix(suffix: "-1"), events: leftSplit)
            storeEventsInNewFile(toFile: eventBlock.appendFileNameSuffix(suffix: "-2"), events: rightSplit)
            do {
                try fileManager.removeItem(atPath: eventBlock.path)
            } catch {
                diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
                logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
            }
        }
    }

    func getResponseHandler(
        configuration: Configuration,
        eventPipeline: EventPipeline,
        eventBlock: EventBlock,
        eventsString: String
    ) -> ResponseHandler {
        return PersistentStorageResponseHandler(
            configuration: configuration,
            storage: self,
            eventPipeline: eventPipeline,
            eventBlock: eventBlock,
            eventsString: eventsString,
            diagnosticsClient: diagnosticsClient ?? eventPipeline.diagnosticsClient
        )
    }

    func reset() {
        syncQueue.sync {
            let urls = getEventFiles(includeUnfinished: true)
            let keys = userDefaults?.dictionaryRepresentation().keys
            keys?.forEach { key in
                userDefaults?.removeObject(forKey: key)
            }
            for url in urls {
                try? fileManager.removeItem(atPath: url.path)
            }
            try? fileManager.removeItem(at: getQuarantineDirectory())
            didExcludeStorageFromBackup = false
        }
    }

    func rollover() {
        syncQueue.sync {
            if getCurrentEventFileIndex() == nil {
                return
            }
            let currentFile = getCurrentEventFile()
            if fileManager.fileExists(atPath: currentFile.path) == false {
                return
            }
            if let attributes = try? fileManager.attributesOfItem(atPath: currentFile.path),
                let fileSize = attributes[FileAttributeKey.size] as? UInt64,
                fileSize >= 0
            {
                finish(file: currentFile)
            }
        }
    }

    func getEventCallback(insertId: String) -> EventCallback? {
        syncQueue.sync { eventCallbackMap[insertId] }
    }

    @discardableResult
    func takeEventCallback(insertId: String) -> EventCallback? {
        syncQueue.sync { eventCallbackMap.removeValue(forKey: insertId) }
    }

    func isBasicType(value: Any?) -> Bool {
        var result = false
        if value == nil {
            result = true
        } else {
            switch value {
            case is NSNull, is Int, is Float, is Double, is Decimal, is NSNumber, is Bool, is String, is NSString:
                result = true
            default:
                break
            }
        }
        return result
    }

    internal func isStorageSandboxed() -> Bool {
        return SandboxHelper().isSandboxEnabled()
    }

    private static func getAppPath(sandboxed: Bool) -> String {
        if sandboxed {
            return ""
        }
        let appIdentifier = Bundle.main.bundleIdentifier ?? (Bundle.main.executablePath ?? ProcessInfo.processInfo.processName).fnv1a64String()
        return "\(appIdentifier)/"
    }
}

extension PersistentStorage {
    static let DEFAULT_STORAGE_PREFIX = "amplitude-swift"
    static let AMP_STORAGE_PREFIX = "com.amplitude.storage"
    static let MAX_FILE_SIZE = 975000  // 975KB
    static let TEMP_FILE_EXTENSION = "tmp"
    static let DELMITER = "\u{0000}"
    static let STORAGE_VERSION = "amplitude.events.storage.version"
    static let STORAGE_V2_PREFIX = "v2-"
    // Leading "." keeps the quarantine folder hidden so contentsOfDirectory
    // with skipsHiddenFiles (the default in getEventFiles and
    // getCurrentEventFile) ignores it without any explicit filtering.
    static let QUARANTINE_DIR_NAME = ".quarantine"

    enum Exception: Error {
        case unsupportedType
    }
}

extension PersistentStorage {
    internal var eventsFileKey: String {
        return "\(storagePrefix).\(StorageKey.EVENTS.rawValue).index"
    }

    private func getCurrentEventFile() -> URL {
        let allOpenFiles = try? fileManager.contentsOfDirectory(
            at: getEventsStorageDirectory(),
            includingPropertiesForKeys: [],
            options: .skipsHiddenFiles
        ).filter { (file) -> Bool in
            return file.hasPrefix(PersistentStorage.STORAGE_V2_PREFIX) && file.pathExtension == PersistentStorage.TEMP_FILE_EXTENSION
        }
        if allOpenFiles != nil && allOpenFiles!.count > 0 {
            return allOpenFiles![0]
        }
        var currentFileIndex = 0
        let index: Int = getCurrentEventFileIndex() ?? 0
        userDefaults?.set(index, forKey: eventsFileKey)
        currentFileIndex = index
        return getEventsFile(index: currentFileIndex)
    }

    private func getCurrentEventFileIndex() -> Int? {
        return userDefaults?.object(forKey: eventsFileKey) as? Int
    }

    private func getEventsFile(index: Int) -> URL {
        let dir = getEventsStorageDirectory()
        let fileURL = dir.appendingPathComponent("\(PersistentStorage.STORAGE_V2_PREFIX)\(index)").appendingPathExtension(
            PersistentStorage.TEMP_FILE_EXTENSION
        )
        return fileURL
    }

    internal func getEventFiles(includeUnfinished: Bool = false) -> [URL] {
        var result = [URL]()

        let eventsStorageDirectory = getEventsStorageDirectory(createDirectory: false)
        if !fileManager.fileExists(atPath: eventsStorageDirectory.path) {
            return result
        }

        // finish out any file in progress
        let currentFile = getCurrentEventFile()
        finish(file: currentFile)

        let allFiles = try? fileManager.contentsOfDirectory(
            at: eventsStorageDirectory,
            includingPropertiesForKeys: [],
            options: .skipsHiddenFiles
        )
        var files = allFiles
        if includeUnfinished == false {
            files = allFiles?.filter { (file) -> Bool in
                return file.pathExtension != PersistentStorage.TEMP_FILE_EXTENSION
            }
        }
        let sorted = files?.sorted { (left, right) -> Bool in
            return left.lastPathComponent < right.lastPathComponent
        }
        if let s = sorted {
            result = s
        }
        return result
    }

    private func migrateLegacyStorageDirectories() {
        let legacyStorageDirectory = getLegacyEventsStorageDirectory(createDirectory: false)
        guard fileManager.fileExists(atPath: legacyStorageDirectory.path) else {
            return
        }

        defer {
            // Clean up directory if it is empty
            let remainingLegacyFiles = try? fileManager.contentsOfDirectory(
                at: legacyStorageDirectory,
                includingPropertiesForKeys: [],
                options: []
            )
            if remainingLegacyFiles?.isEmpty == true {
                try? fileManager.removeItem(at: legacyStorageDirectory)
            }
        }

        // Remove anything in legacy quarantine directory
        let legacyQuarantineDirectory = legacyStorageDirectory
            .appendingPathComponent(PersistentStorage.QUARANTINE_DIR_NAME)
        if fileManager.fileExists(atPath: legacyQuarantineDirectory.path) {
            try? fileManager.removeItem(at: legacyQuarantineDirectory)
        }

        // Move event files
        let legacyFiles = (try? fileManager.contentsOfDirectory(
            at: legacyStorageDirectory,
            includingPropertiesForKeys: [],
            options: .skipsHiddenFiles
        )) ?? []

        guard !legacyFiles.isEmpty else {
            return
        }

        let storageDirectory = getEventsStorageDirectory(createDirectory: true)
        for legacyFile in legacyFiles {
            var destinationFile = storageDirectory.appendingPathComponent(legacyFile.lastPathComponent)
            if legacyFile.pathExtension == PersistentStorage.TEMP_FILE_EXTENSION {
                destinationFile = destinationFile.deletingPathExtension()
            }
            if fileManager.fileExists(atPath: destinationFile.path) {
                let suffix = "-\(Date().timeIntervalSince1970)-\(Int.random(in: 0..<1000))"
                destinationFile = destinationFile.appendFileNameSuffix(suffix: suffix)
            }
            do {
                try fileManager.moveItem(at: legacyFile, to: destinationFile)
            } catch {
                diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
                logger?.error(message: "Unable to migrate legacy event file")
            }
        }
    }

    internal func getEventsStorageDirectory(createDirectory: Bool = true) -> URL {
        #if os(tvOS)
            let searchPathDirectory = FileManager.SearchPathDirectory.cachesDirectory
        #else
            let searchPathDirectory = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        let storageUrl = getEventsStorageDirectory(searchPathDirectory: searchPathDirectory,
                                                   createDirectory: createDirectory)

        // This call is prohibitively expensive to be called at each event, run it once per instance lifetime.
        if createDirectory, !didExcludeStorageFromBackup {
            var mutableStorageUrl = storageUrl
            do {
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = true
                try mutableStorageUrl.setResourceValues(resourceValues)
                didExcludeStorageFromBackup = true
            } catch {
                diagonostics.addErrorLog("Unable to exclude storage directory from backup: \(error.sanitizedDescription)")
                logger?.error(message: "Unable to exclude storage directory from backup (\(error.sanitizedDescription))")
            }
        }

        return storageUrl
    }

    internal func getLegacyEventsStorageDirectory(createDirectory: Bool = true) -> URL {
        // tvOS used Application Support briefly in 1.18.2-1.18.6. Earlier
        // versions already used Caches, which is now the active directory.
        #if os(tvOS)
            let searchPathDirectory = FileManager.SearchPathDirectory.applicationSupportDirectory
        // macOS /Documents dir might be synced with iCloud
        #elseif os(macOS)
            let searchPathDirectory = FileManager.SearchPathDirectory.cachesDirectory
        #else
            let searchPathDirectory = FileManager.SearchPathDirectory.documentDirectory
        #endif
        return getEventsStorageDirectory(searchPathDirectory: searchPathDirectory, createDirectory: createDirectory)
    }

    private func getEventsStorageDirectory(searchPathDirectory: FileManager.SearchPathDirectory, createDirectory: Bool) -> URL {
        let urls = fileManager.urls(for: searchPathDirectory, in: .userDomainMask)
        let docUrl = urls[0]
        let storageUrl = docUrl.appendingPathComponent("amplitude/\(appPath ?? "")\(eventsFileKey)/")
        if createDirectory {
            // try to create it, will fail if already exists.
            // tvOS, watchOS regularly clear out data.
            try? FileManager.default.createDirectory(at: storageUrl, withIntermediateDirectories: true, attributes: nil)
        }
        return storageUrl
    }

    private func encodeEvent(_ event: BaseEvent) throws -> String {
        do {
            return try event.encodedJSONString().replacingOccurrences(of: PersistentStorage.DELMITER, with: "")
        } catch {
            diagonostics.addErrorLog("Could not encode event: \(error.sanitizedDescription)")
            throw error
        }
    }

    private func storeEvent(toFile file: URL, jsonString: String) {
        var storeFile = file

        if fileManager.fileExists(atPath: storeFile.path) == false {
            start(file: storeFile)
        } else if outputStream == nil {
            // this can happen if an instance was terminated before finishing a file.
            open(file: storeFile)
        }

        // If the file still can't be opened for writing (e.g., Data Protection
        // locked, permissions, filesystem error), roll the unopenable file out
        // of the .tmp namespace and start a fresh one. Without this, the
        // optional chaining at outputStream?.write below silently drops every
        // new event into the void.
        if outputStream == nil {
            diagnosticsClient?.increment(name: "analytics.events.file.open.failed")
            diagnosticsClient?.recordEvent(name: "analytics.events.file.open.failed")
            logger?.error(message: "Could not open events file for writing; rolling over to a fresh file.")
            forceAdvanceToNewFile(storeFile)
            storeFile = getCurrentEventFile()
            start(file: storeFile)
        }

        // Verify file size isn't too large
        if let attributes = try? fileManager.attributesOfItem(atPath: storeFile.path),
            let fileSize = attributes[FileAttributeKey.size] as? UInt64,
            fileSize >= PersistentStorage.MAX_FILE_SIZE
        {
            finish(file: storeFile)
            // Set the new file path
            storeFile = getCurrentEventFile()
            start(file: storeFile)
        }

        do {
            if outputStream == nil {
                logger?.error(message: "Event output stream is unavailable")
            }
            try outputStream?.write("\(jsonString)\(PersistentStorage.DELMITER)")
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
        }
    }

    private func storeEventsInNewFile(toFile file: URL, events: [BaseEvent]) {
        let storeFile = file

        guard fileManager.fileExists(atPath: storeFile.path) != true else {
            diagonostics.addErrorLog("Split event file already exists")
            return
        }

        let encoded = events.compactMap { try? encodeEvent($0) }
        guard !encoded.isEmpty else { return }
        let jsonString = encoded.joined(separator: PersistentStorage.DELMITER)
        start(file: storeFile)
        do {
            if outputStream == nil {
                logger?.error(message: "Event output stream is unavailable")
            }
            try outputStream?.write("\(jsonString)\(PersistentStorage.DELMITER)")
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
        }
        finish(file: storeFile)
    }

    private func start(file: URL) {
        // Only assign outputStream after both the init AND the create/open
        // succeed. Otherwise a throw from create() leaves a half-initialized
        // stream with a nil fileHandle — which would pass the "outputStream ==
        // nil" guard in storeEvent while still silently dropping writes via
        // optional chaining at outputStream?.write.
        do {
            let stream = try OutputFileStream(fileURL: file)
            try stream.create()
            outputStream = stream
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
            outputStream = nil
        }
    }

    private func open(file: URL) {
        guard outputStream == nil else { return }
        // this can happen if an instance was terminated before finishing a file.
        do {
            let stream = try OutputFileStream(fileURL: file)
            try stream.open()
            outputStream = stream
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
            outputStream = nil
        }
    }

    private func finish(file: URL) {
        guard let outputStream else {
            return
        }

        do {
            try outputStream.close()
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
        }
        self.outputStream = nil

        forceAdvanceToNewFile(file)
    }

    // Rolls `file` out of the .tmp namespace and bumps the stored file index so
    // the next getCurrentEventFile() call returns a fresh path. Used both by
    // finish() on normal rollover and by storeEvent() when the current file
    // can't be opened for writing.
    private func forceAdvanceToNewFile(_ file: URL) {
        rename(file)
        let currentFileIndex: Int = (getCurrentEventFileIndex() ?? 0) + 1
        userDefaults?.set(currentFileIndex, forKey: eventsFileKey)
    }

    private func rename(_ file: URL) {
        let fileWithoutTemp = file.deletingPathExtension()
        var updatedFile = fileWithoutTemp
        if !fileManager.fileExists(atPath: file.path) {
            logger?.debug(message: "Try to rename non exist file.")
            return
        }
        if fileManager.fileExists(atPath: fileWithoutTemp.path) {
            logger?.debug(message: "Completed event file already exists; selecting a new file name.")
            let suffix = "-\(Date().timeIntervalSince1970)-\(Int.random(in: 0..<1000))"
            updatedFile = fileWithoutTemp.appendFileNameSuffix(suffix: suffix)
        }
        do {
            try fileManager.moveItem(at: file, to: updatedFile)
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Unable to rename event file")
        }
    }

    /// A fixed label for this store in logs; the storage prefix itself contains the API key.
    private var storeKind: String {
        storagePrefix.hasPrefix("\(PersistentStorage.DEFAULT_STORAGE_PREFIX)-identify-") ? "identify" : "events"
    }

    private func handleV1Files() {
        let currentStorageVersion = (userDefaults?.object(forKey: self.storageVersionKey) as? Int) ?? 0
        if currentStorageVersion > 1 {
            return
        }
        let allFiles = self.getEventFiles(includeUnfinished: true)
        for file in allFiles {
            do {
                if file.hasPrefix(PersistentStorage.STORAGE_V2_PREFIX) {
                    logger?.debug(message: "file already migrated")
                    continue
                }
                let content = try String(contentsOf: file, encoding: .utf8)
                if content.hasSuffix(PersistentStorage.DELMITER) {
                    migrateFileName(file)
                    continue
                }

                let normalizedContent = "[\(content.trimmingCharacters(in: ["[", ",", "]"]))]"
                let events = BaseEvent.fromArrayString(jsonString: normalizedContent)
                if events != nil {
                    try migrateFile(file: file, events: events!)
                }
                if file.pathExtension != "" {
                    finish(file: file)
                }
                migrateFileName(file)
            } catch {
                diagonostics.addErrorLog("Error migrating event file (\(storeKind) store): error \(error.sanitizedDescription)")
                logger?.error(message: "Storage operation failed (error \(error.sanitizedDescription))")
            }
        }
        userDefaults?.setValue(2, forKey: self.storageVersionKey)
    }

    private func migrateFile(file: URL, events: [BaseEvent]) throws {
        guard fileManager.fileExists(atPath: file.path) == true else {
            diagonostics.addErrorLog("Event file to migrate no longer exists")
            return
        }

        let jsonString = try events.map(encodeEvent).joined(separator: PersistentStorage.DELMITER)
        try (jsonString + PersistentStorage.DELMITER).write(to: file, atomically: true, encoding: .utf8)
    }

    private func migrateFileName(_ file: URL) {
        var fileNameV2 = file.appendFileNamePrefix(prefix: PersistentStorage.STORAGE_V2_PREFIX).deletingPathExtension()
        if fileManager.fileExists(atPath: fileNameV2.path) {
            fileNameV2 = fileNameV2.appendFileNameSuffix(suffix: "-\(UUID().uuidString)")
        }
        do {
            try fileManager.moveItem(at: file, to: fileNameV2)
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
            logger?.error(message: "Unable to migrate event file")
        }
    }

    private func readV2File(content: String) -> String {
        var events: [BaseEvent] = [BaseEvent]()
        content.components(separatedBy: PersistentStorage.DELMITER).forEach{
            let currentString = String($0)
            if currentString.isEmpty {
                return
            }
            do {
                events.append(try BaseEvent.fromString(jsonString: currentString))
            } catch {
                diagonostics.addMalformedEvent(error)
            }
        }
        return eventsToJSONString(events: events)
    }

    private func eventsToJSONString(events: [BaseEvent]) -> String {
        var result = ""
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let json = try encoder.encode(events)
            if let printed = String(data: json, encoding: .utf8) {
                result = printed
            }
        } catch {
            diagonostics.addErrorLog("Storage operation failed (error \(error.sanitizedDescription))")
        }
        return result
    }

    private func readV1File(content: String) -> String {
        let normalizedContent = "[\(content.trimmingCharacters(in: ["[", ",", "]"]))]"
        do {
            _ = try JSONDecoder().decode([BaseEvent].self, from: Data(normalizedContent.utf8))
            return normalizedContent
        } catch {
            diagonostics.addMalformedEvent(error)
            return ""
        }
    }
}
