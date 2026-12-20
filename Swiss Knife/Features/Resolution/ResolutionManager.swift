//
//  ResolutionManager.swift
//  Swiss Knife
//
//  Screen resolution override for the hotd0g engine with native backup,
//  validation and crash-safe recovery support.
//

import Foundation
import Darwin

nonisolated struct ResolutionSize: Equatable {
    static let widthRange = 320...4096
    static let heightRange = 480...4096

    let width: Int
    let height: Int

    var isValid: Bool {
        Self.widthRange.contains(width) && Self.heightRange.contains(height)
    }

    var label: String {
        "\(width) × \(height)"
    }
}

nonisolated enum ResolutionManagerError: LocalizedError {
    case engineNotStarted
    case invalidBounds
    case verificationFailed
    case invalidPlist(String)
    case ioFailed(String, String)
    case unsafeAspectRatio(target: String, native: String)
    case unsafeTooLarge(target: String, maximumPixels: Int)
    case unsafeTooSmall(target: String, minimumPixels: Int)
    case recoveryFailed(String)

    var errorDescription: String? {
        switch self {
        case .engineNotStarted:
            return L("Движок hotd0g не запущен. Нажмите «Запустить эксплойт» на главном экране.")
        case .invalidBounds:
            return L("Разрешение вне безопасных границ (320×480 – 4096×4096).")
        case .verificationFailed:
            return L("Переопределение разрешения не удалось подтвердить после записи.")
        case .invalidPlist(let path):
            return L("Не удалось декодировать список свойств по пути «%@».", path)
        case .ioFailed(let path, let reason):
            return L("Ошибка ввода-вывода для «%@»: %@", path, reason)
        case .unsafeAspectRatio(let target, let native):
            return L("Разрешение %@ имеет другое соотношение сторон, чем экран %@. Такое изменение может привести к чёрному экрану, поэтому оно заблокировано.", target, native)
        case .unsafeTooLarge(let target, let maximumPixels):
            return L("Разрешение %@ слишком большое для этого дисплея (максимум около %@ пикселей). Превышение лимита может привести к чёрному экрану.", target, String(maximumPixels))
        case .unsafeTooSmall(let target, let minimumPixels):
            return L("Разрешение %@ слишком маленькое для этого дисплея (минимум около %@ пикселей).", target, String(minimumPixels))
        case .recoveryFailed(let reason):
            return L("Не удалось восстановить исходное разрешение: %@", reason)
        }
    }
}

nonisolated struct ResolutionPendingApply: Codable, Equatable {
    let id: UUID
    let targetWidth: Int
    let targetHeight: Int
    let nativeWidth: Int
    let nativeHeight: Int
    let appliedAt: Date
    let hadOriginalPlist: Bool
    let originalPlistData: Data?
    var wrotePlist: Bool
    var respringRequested: Bool

    var targetLabel: String { "\(targetWidth) × \(targetHeight)" }
}

nonisolated enum ResolutionRecoveryOutcome: Equatable {
    case restoredOriginal
    case restoredNativeBackup
    case removedOverride
    case nothingToRecover

    var localizedDescription: String {
        switch self {
        case .restoredOriginal:
            return L("Восстановлено состояние до применения разрешения.")
        case .restoredNativeBackup:
            return L("Восстановлено нативное разрешение из резервной копии.")
        case .removedOverride:
            return L("Пользовательское разрешение удалено, возвращено системное.")
        case .nothingToRecover:
            return L("Нечего восстанавливать: пользовательское разрешение не найдено.")
        }
    }
}

nonisolated final class ResolutionManager {
    static let shared = ResolutionManager()

    static let domain = "com.apple.iokit.IOMobileGraphicsFamily"
    static let plistPath = "/private/var/mobile/Library/Preferences/com.apple.iokit.IOMobileGraphicsFamily.plist"

    private static let prefsDirectory = "/private/var/mobile/Library/Preferences"
    private static let libraryDirectory = "/private/var/mobile/Library"
    private static let prefsPlistName = "com.apple.iokit.IOMobileGraphicsFamily.plist"
    // Old builds wrote this file directly into Preferences. Keep its name only
    // so we can clean it up; the real backup lives in the app's Documents.
    private static let legacyBackupPlistName = "com.apple.iokit.IOMobileGraphicsFamily.native.plist"
    private static let backupFileName = "com.apple.iokit.IOMobileGraphicsFamily.native.plist"
    private static let pendingFileName = "pending-apply.plist"
    private static let widthKey = "canvas_width"
    private static let heightKey = "canvas_height"

    /// Допустимое отклонение соотношения сторон от нативного (доля от 1).
    static let aspectRatioTolerance = 0.012
    /// Во сколько раз площадь кадра может превышать нативную.
    static let maximumPixelScale = 1.35
    /// Минимальная площадь кадра относительно нативной.
    static let minimumPixelScale = 0.5
    /// Абсолютный потолок пикселей для маленьких экранов (SE/8).
    static let minimumMaximumPixels = 1_500_000

    private let lock = NSRecursiveLock()

    // MARK: - Engine availability

    static var isJailbreakMode: Bool {
        let raw = UserDefaults.standard.string(forKey: "selectedExploitEngine") ?? ""
        return raw.caseInsensitiveCompare("Jailbreak") == .orderedSame
            || raw.caseInsensitiveCompare("Root") == .orderedSame
    }

    static var isReady: Bool {
        isJailbreakMode || Hotd0gEngine.isStarted
    }

    // MARK: - Safety validation

    static func maximumPixels(nativeWidth: Int, nativeHeight: Int) -> Int {
        let nativePixels = max(0, nativeWidth * nativeHeight)
        return max(Int(Double(nativePixels) * maximumPixelScale), minimumMaximumPixels)
    }

    static func minimumPixels(nativeWidth: Int, nativeHeight: Int) -> Int {
        let nativePixels = max(0, nativeWidth * nativeHeight)
        return Int(Double(nativePixels) * minimumPixelScale)
    }

    static func safetyError(
        width: Int,
        height: Int,
        nativeWidth: Int,
        nativeHeight: Int
    ) -> ResolutionManagerError? {
        let size = ResolutionSize(width: width, height: height)
        guard size.isValid else { return .invalidBounds }
        guard nativeWidth > 0, nativeHeight > 0 else { return nil }

        let targetRatio = Double(width) / Double(height)
        let nativeRatio = Double(nativeWidth) / Double(nativeHeight)
        let relativeDifference = abs(targetRatio - nativeRatio) / nativeRatio
        if relativeDifference > aspectRatioTolerance {
            return .unsafeAspectRatio(
                target: size.label,
                native: "\(nativeWidth) × \(nativeHeight)"
            )
        }

        let targetPixels = width * height
        let maxPixels = maximumPixels(nativeWidth: nativeWidth, nativeHeight: nativeHeight)
        if targetPixels > maxPixels {
            return .unsafeTooLarge(target: size.label, maximumPixels: maxPixels)
        }

        let minPixels = minimumPixels(nativeWidth: nativeWidth, nativeHeight: nativeHeight)
        if targetPixels < minPixels {
            return .unsafeTooSmall(target: size.label, minimumPixels: minPixels)
        }

        return nil
    }

    static func isSafeSize(
        width: Int,
        height: Int,
        nativeWidth: Int,
        nativeHeight: Int
    ) -> Bool {
        safetyError(
            width: width,
            height: height,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight
        ) == nil
    }

    // MARK: - Reading

    func currentOverride() throws -> ResolutionSize? {
        lock.lock()
        defer { lock.unlock() }

        return try withPreferencesAccess(requireWritable: false) { prefsDir in
            let plistPath = (prefsDir as NSString).appendingPathComponent(Self.prefsPlistName)
            return try readSize(at: plistPath)
        }
    }

    // MARK: - Writing

    func setResolution(width: Int, height: Int, nativeWidth: Int, nativeHeight: Int) throws {
        let size = ResolutionSize(width: width, height: height)
        if let safety = Self.safetyError(
            width: width,
            height: height,
            nativeWidth: nativeWidth,
            nativeHeight: nativeHeight
        ) {
            Self.log("Применение отклонено: \(safety.localizedDescription)", level: .warning)
            throw safety
        }

        lock.lock()
        defer { lock.unlock() }

        guard Self.isReady else {
            throw ResolutionManagerError.engineNotStarted
        }

        let fm = FileManager.default

        // Keep the original plist contents intact: only canvas_width and
        // canvas_height are updated. Replacing the whole plist used to drop
        // any other system keys and could leave SpringBoard unable to start.
        var backupDictionary: [String: Any] = [:]
        var marker: ResolutionPendingApply?

        do {
            try withPreferencesAccess(requireWritable: true) { prefsDir in
                let plistPath = (prefsDir as NSString).appendingPathComponent(Self.prefsPlistName)
                let legacyBackupPath = (prefsDir as NSString).appendingPathComponent(Self.legacyBackupPlistName)

                if fm.fileExists(atPath: legacyBackupPath) {
                    try? fm.removeItem(atPath: legacyBackupPath)
                }

                let hadOriginal = fm.fileExists(atPath: plistPath)
                var originalData: Data?
                var dict: [String: Any] = [:]

                if hadOriginal {
                    originalData = try Data(contentsOf: URL(fileURLWithPath: plistPath))
                    if let originalData {
                        dict = try dictionary(from: originalData, path: plistPath)
                    }
                }
                backupDictionary = dict

                // Marker is written BEFORE the plist changes. If the device ends
                // up with a black screen, the next launch (normal or via
                // swissknife://recover-resolution) can restore this exact state.
                let pending = ResolutionPendingApply(
                    id: UUID(),
                    targetWidth: width,
                    targetHeight: height,
                    nativeWidth: nativeWidth,
                    nativeHeight: nativeHeight,
                    appliedAt: Date(),
                    hadOriginalPlist: hadOriginal,
                    originalPlistData: originalData,
                    wrotePlist: false,
                    respringRequested: false
                )
                try savePending(pending)
                marker = pending

                var updated = dict
                updated[Self.widthKey] = width
                updated[Self.heightKey] = height

                let data: Data
                do {
                    data = try PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0)
                } catch {
                    throw ResolutionManagerError.ioFailed(plistPath, error.localizedDescription)
                }

                do {
                    try Self.writeFile(data, to: plistPath, preservingFrom: hadOriginal ? plistPath : nil)
                } catch let writeError {
                    // Do not leave the system with a broken/partial plist and a
                    // pending marker: try to put the original back right away.
                    _ = Self.restoreContents(pending, at: plistPath)
                    clearPending()
                    throw ResolutionManagerError.ioFailed(plistPath, writeError.localizedDescription)
                }

                guard let saved = try? readSize(at: plistPath), saved == size else {
                    _ = Self.restoreContents(pending, at: plistPath)
                    clearPending()
                    throw ResolutionManagerError.verificationFailed
                }

                if var pending = marker {
                    pending.wrotePlist = true
                    try? savePending(pending)
                    marker = pending
                }
            }
        } catch {
            if marker?.wrotePlist != true {
                clearPending()
            }
            Self.log("Ошибка применения разрешения \(size.label): \(error.localizedDescription)", level: .error)
            throw error
        }

        // Best-effort native backup inside the app sandbox, never in Preferences.
        // First (true native) backup is kept when applying another resolution.
        saveNativeBackupIfNeeded(from: backupDictionary, nativeWidth: nativeWidth, nativeHeight: nativeHeight)
        Self.log("Сохранено: \(size.label) (нативный бэкап подготовлен, ожидается подтверждение)", level: .success)
    }

    /// Отмечает, что сейчас будет выполнен respring. С этого момента следующий
    /// запуск приложения покажет подтверждение или автоматически вернёт
    /// исходное разрешение, если экран остался чёрным.
    func markRespringRequested() {
        lock.lock()
        defer { lock.unlock() }
        guard var pending = loadPending() else { return }
        pending.respringRequested = true
        try? savePending(pending)
    }

    func confirmPendingApply() {
        lock.lock()
        defer { lock.unlock() }
        guard let pending = loadPending() else { return }
        clearPending()
        Self.log("Разрешение \(pending.targetLabel) подтверждено пользователем.", level: .success)
    }

    func pendingApply() -> ResolutionPendingApply? {
        lock.lock()
        defer { lock.unlock() }
        return loadPending()
    }

    func resetResolution() throws {
        lock.lock()
        defer { lock.unlock() }

        guard Self.isReady else {
            throw ResolutionManagerError.engineNotStarted
        }

        let fm = FileManager.default
        try withPreferencesAccess(requireWritable: true) { prefsDir in
            let plistPath = (prefsDir as NSString).appendingPathComponent(Self.prefsPlistName)
            let legacyBackupPath = (prefsDir as NSString).appendingPathComponent(Self.legacyBackupPlistName)
            if fm.fileExists(atPath: plistPath) {
                try fm.removeItem(atPath: plistPath)
            }
            if fm.fileExists(atPath: legacyBackupPath) {
                try? fm.removeItem(atPath: legacyBackupPath)
            }
        }

        clearPending()
        removeNativeBackup()
        Self.log("Сброшено до нативного", level: .success)
    }

    // MARK: - Recovery

    /// Восстанавливает состояние до последнего применения разрешения. Не требует
    /// предварительно нажатой кнопки «Запустить эксплойт»: hotd0g подключается
    /// автоматически, чтобы восстановление работало из URL-схемы/Siri даже при
    /// чёрном экране.
    @discardableResult
    func recoverPendingResolution() throws -> ResolutionRecoveryOutcome {
        lock.lock()
        defer { lock.unlock() }

        let pending = loadPending()
        let fm = FileManager.default
        var outcome: ResolutionRecoveryOutcome = .nothingToRecover

        do {
            try withPreferencesAccessForRecovery(requireWritable: true) { prefsDir in
                let plistPath = (prefsDir as NSString).appendingPathComponent(Self.prefsPlistName)
                let legacyBackupPath = (prefsDir as NSString).appendingPathComponent(Self.legacyBackupPlistName)

                if fm.fileExists(atPath: legacyBackupPath) {
                    try? fm.removeItem(atPath: legacyBackupPath)
                }

                if let pending {
                    guard let restored = Self.restoreContents(pending, at: plistPath) else {
                        throw ResolutionManagerError.recoveryFailed(L("не удалось записать исходный plist"))
                    }
                    outcome = restored
                    return
                }

                // Нет маркера, но, возможно, осталась нативная резервная копия
                // или сам файл переопределения.
                if let backupURL = Self.backupFileURL,
                   let backupData = try? Data(contentsOf: backupURL),
                   (try? PropertyListSerialization.propertyList(from: backupData, options: [], format: nil)) != nil {
                    do {
                        try Self.writeFile(backupData, to: plistPath, preservingFrom: plistPath)
                        outcome = .restoredNativeBackup
                        return
                    } catch {
                        Self.log("Не удалось записать нативный бэкап: \(error.localizedDescription)", level: .error)
                    }
                }

                if fm.fileExists(atPath: plistPath) {
                    try fm.removeItem(atPath: plistPath)
                    outcome = .removedOverride
                } else {
                    outcome = .nothingToRecover
                }
            }
        } catch {
            Self.log("Восстановление не удалось: \(error.localizedDescription)", level: .error)
            throw ResolutionManagerError.recoveryFailed(error.localizedDescription)
        }

        clearPending()
        if outcome == .restoredNativeBackup {
            removeNativeBackup()
        }
        let level: LogLevel = outcome == .nothingToRecover ? .warning : .success
        Self.log(outcome.localizedDescription, level: level)
        return outcome
    }

    private static func restoreContents(_ pending: ResolutionPendingApply, at plistPath: String) -> ResolutionRecoveryOutcome? {
        let fm = FileManager.default
        if pending.hadOriginalPlist, let original = pending.originalPlistData {
            do {
                try writeFile(original, to: plistPath, preservingFrom: plistPath)
                return .restoredOriginal
            } catch {
                Self.log("Не удалось вернуть исходный plist: \(error.localizedDescription)", level: .error)
                return nil
            }
        }
        if fm.fileExists(atPath: plistPath) {
            do {
                try fm.removeItem(atPath: plistPath)
                return .removedOverride
            } catch {
                Self.log("Не удалось удалить файл переопределения: \(error.localizedDescription)", level: .error)
                return nil
            }
        }
        return .nothingToRecover
    }

    // MARK: - Native backup

    private static var backupDirectoryURL: URL? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return documents.appendingPathComponent("ResolutionBackup", isDirectory: true)
    }

    private static var backupFileURL: URL? {
        backupDirectoryURL?.appendingPathComponent(backupFileName)
    }

    private static var pendingFileURL: URL? {
        backupDirectoryURL?.appendingPathComponent(pendingFileName)
    }

    private func saveNativeBackupIfNeeded(from original: [String: Any], nativeWidth: Int, nativeHeight: Int) {
        let fm = FileManager.default
        guard let directory = Self.backupDirectoryURL, let url = Self.backupFileURL else { return }
        guard !fm.fileExists(atPath: url.path) else { return }

        // Всегда фиксируем именно нативные размеры, даже если до первого
        // применения в plist уже лежало пользовательское разрешение.
        var dict = original
        dict[Self.widthKey] = nativeWidth
        dict[Self.heightKey] = nativeHeight

        do {
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try Self.writeFile(data, to: url.path, preservingFrom: nil)
            Self.log("Нативный бэкап сохранён в Documents/ResolutionBackup.", level: .debug)
        } catch {
            Self.log("Не удалось сохранить нативный бэкап в Documents: \(error.localizedDescription)", level: .warning)
        }
    }

    private func removeNativeBackup() {
        guard let url = Self.backupFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Pending marker

    private func savePending(_ pending: ResolutionPendingApply) throws {
        guard let url = Self.pendingFileURL, let directory = Self.backupDirectoryURL else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(pending)
        try Self.writeFile(data, to: url.path, preservingFrom: nil)
    }

    private func loadPending() -> ResolutionPendingApply? {
        guard let url = Self.pendingFileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(ResolutionPendingApply.self, from: data)
    }

    private func clearPending() {
        guard let url = Self.pendingFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - File access

    private func withPreferencesAccess<T>(requireWritable: Bool, _ body: (String) throws -> T) throws -> T {
        if Self.isJailbreakMode {
            return try directPreferencesAccess(requireWritable: requireWritable, body)
        }

        guard Hotd0gEngine.isStarted else {
            throw ResolutionManagerError.engineNotStarted
        }
        // Warm-up: hotd0g on iOS 26/27 needs the containing Library scope to be
        // touched before files below it become reachable.
        warmUpHotd0gLibraryAccess()
        return try Hotd0gEngine.withAccess(
            path: Self.prefsDirectory,
            createDir: true,
            requireWritable: requireWritable
        ) { accessibleDir in
            try body(accessibleDir)
        }
    }

    private func withPreferencesAccessForRecovery<T>(requireWritable: Bool, _ body: (String) throws -> T) throws -> T {
        if Self.isJailbreakMode {
            return try directPreferencesAccess(requireWritable: requireWritable, body)
        }
        warmUpHotd0gLibraryAccess()
        return try Hotd0gEngine.withAccess(
            path: Self.prefsDirectory,
            createDir: true,
            requireWritable: requireWritable
        ) { accessibleDir in
            try body(accessibleDir)
        }
    }

    private func directPreferencesAccess<T>(requireWritable: Bool, _ body: (String) throws -> T) throws -> T {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.prefsDirectory) {
            do {
                try fm.createDirectory(atPath: Self.prefsDirectory, withIntermediateDirectories: true)
            } catch {
                throw ResolutionManagerError.ioFailed(Self.prefsDirectory, error.localizedDescription)
            }
        }
        if requireWritable {
            let probe = (Self.prefsDirectory as NSString).appendingPathComponent(".sk_resolution_probe")
            try? fm.removeItem(atPath: probe)
            guard fm.createFile(atPath: probe, contents: Data()) else {
                throw ResolutionManagerError.ioFailed(Self.prefsDirectory, "Jailbreak/Root: нет прав на запись в Preferences")
            }
            try? fm.removeItem(atPath: probe)
        }
        return try body(Self.prefsDirectory)
    }

    private func warmUpHotd0gLibraryAccess() {
        _ = try? Hotd0gEngine.withAccess(
            path: Self.libraryDirectory,
            createDir: false,
            requireWritable: false
        ) { accessibleRoot in
            _ = try? FileManager.default.contentsOfDirectory(atPath: accessibleRoot)
        }
    }

    // MARK: - Plist helpers

    private static func writeFile(_ data: Data, to path: String, preservingFrom sourcePath: String?) throws {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        let originalAttributes = sourcePath.flatMap { try? fm.attributesOfItem(atPath: $0) }
        let originalPermissions = originalAttributes?[.posixPermissions] as? NSNumber
        let originalOwner = originalAttributes?[.ownerAccountID] as? NSNumber
        let originalGroup = originalAttributes?[.groupOwnerAccountID] as? NSNumber

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            // .atomic needs a writable directory for its scratch file; fall back
            // to an in-place write when hotd0g only granted file-level access.
            do {
                try data.write(to: url, options: [])
            } catch let fallbackError {
                throw fallbackError
            }
        }

        guard let written = try? Data(contentsOf: url), written == data else {
            throw ResolutionManagerError.verificationFailed
        }

        var attributes: [FileAttributeKey: Any] = [:]
        if let originalPermissions { attributes[.posixPermissions] = originalPermissions }
        if let originalOwner { attributes[.ownerAccountID] = originalOwner }
        if let originalGroup { attributes[.groupOwnerAccountID] = originalGroup }
        // The display plist must be readable by SpringBoard early on boot and
        // after respring; avoid inheriting an app data-protection class.
        attributes[.protectionKey] = FileProtectionType.none
        try? fm.setAttributes(attributes, ofItemAtPath: path)
    }

    private func readSize(at path: String) throws -> ResolutionSize? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ResolutionManagerError.ioFailed(path, error.localizedDescription)
        }
        let dict = try dictionary(from: data, path: path)
        guard let width = (dict[Self.widthKey] as? NSNumber)?.intValue,
              let height = (dict[Self.heightKey] as? NSNumber)?.intValue else {
            return nil
        }
        return ResolutionSize(width: width, height: height)
    }

    private func dictionary(from data: Data, path: String) throws -> [String: Any] {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = object as? [String: Any] else {
            throw ResolutionManagerError.invalidPlist(path)
        }
        return dict
    }

    private static func log(_ message: String, level: LogLevel = .info) {
        ExploitLog.log("Разрешение", message, level: level, category: .system)
    }
}
