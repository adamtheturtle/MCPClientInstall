//
//  ConfigWrite.swift
//  MCPClientInstall
//
//  How the installer replaces a client's configuration file: validating the
//  command it is about to write, refusing symlinks and special files, preserving
//  metadata, and leaving a recoverable backup.
//

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if os(Linux)
private enum LinuxReplacementPhase {
    case preparing
    case exchanged
    case backupPublished

    var hasCommitted: Bool { self != .preparing }
}

private func restoreParkedBackup(_ parkedBackup: URL?, replacing backup: URL, using manager: FileManager) {
    if manager.fileExists(atPath: backup.path) {
        try? manager.removeItem(at: backup)
    }
    if let parkedBackup, !manager.fileExists(atPath: backup.path) {
        try? manager.moveItem(at: parkedBackup, to: backup)
    }
}
#endif

public enum MCPClientInstall {
    /// Whether `path` is something the client can actually execute: present, a
    /// regular file (not a directory or a dangling symlink), and executable.
    public static func isRunnableExecutable(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let url = URL(fileURLWithPath: path)
        guard configPathKind(at: url) == .regularFile else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// What is sitting at a config path, so the installer can refuse anything it
    /// shouldn't read or replace.
    public enum ConfigPathKind: Equatable, Sendable {
        /// Nothing there yet — the installer will create it.
        case absent
        /// A plain file, the only thing safe to rewrite.
        case regularFile
        /// A symlink. Following it would write somewhere other than the folder the
        /// user granted access to and the UI named.
        case symbolicLink(destination: String)
        /// A directory, FIFO, socket, or device. Reading or replacing one of these
        /// produces confusing or destructive behaviour, and a FIFO can block the UI
        /// outright.
        case special
        /// The path could not be classified. This is distinct from absence so a
        /// permissions or I/O failure can never be treated as permission to create.
        case unavailable(detail: String)
    }

    public enum ConfigWriteError: Error, Equatable, Sendable {
        case unsafeBackupSuffix(String)
        case unsafePath(ConfigPathKind)
        case configurationTooLarge(limit: Int)
        /// The replacement is live, but a subsequent durability or cleanup step failed.
        case committed(detail: String)
    }

    /// Classifies the config path without following symlinks.
    public static func configPathKind(at url: URL) -> ConfigPathKind {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: url.path)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain,
               error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError {
                return .absent
            }
            return .unavailable(detail: error.localizedDescription)
        }
        guard let type = attributes[.type] as? FileAttributeType else { return .special }

        switch type {
        case .typeRegular:
            return .regularFile

        case .typeSymbolicLink:
            let destination = (try? manager.destinationOfSymbolicLink(atPath: url.path)) ?? ""
            return .symbolicLink(destination: destination)

        default:
            return .special
        }
    }

    /// The kind to report when `open` fails on a path.
    ///
    /// Only some failures say anything about what is at the path. A refused
    /// symlink or a non-directory component is a genuine path problem, while a
    /// permission, descriptor-exhaustion, or I/O failure says nothing about the
    /// path and must not be reported as a kind a caller treats as safe.
    static func openFailureKind(at url: URL, code: Int32) -> ConfigPathKind {
        switch code {
        case ENOENT, ELOOP, ENOTDIR, ENXIO, EOPNOTSUPP:
            configPathKind(at: url)

        default:
            .unavailable(
                detail: NSError(
                    domain: NSPOSIXErrorDomain, code: Int(code)
                ).localizedDescription
            )
        }
    }

    /// The reason the installer won't touch this path, or nil when it is safe.
    ///
    /// `attributesOfItem` does not follow symlinks, so a link is seen as a link
    /// rather than as whatever it points at.
    public static func refusalReason(for kind: ConfigPathKind, fileName: String) -> String? {
        switch kind {
        case .absent, .regularFile:
            nil

        case let .symbolicLink(destination):
            """
            \(fileName) is a link to \(destination.isEmpty ? "another location" : destination). \
            The installer won't write through it, because that would change a file outside the \
            folder you picked. Edit that file directly, or replace the link with a real config file.
            """

        case .special:
            """
            \(fileName) isn't a regular file, so it can't be read or replaced. \
            Check what's at that path and try again.
            """

        case let .unavailable(detail):
            "\(fileName) could not be inspected safely: \(detail)"
        }
    }

    /// Replaces a client's config file, keeping its metadata and leaving a copy of
    /// what was there under `backupSuffix`.
    ///
    /// A plain atomic write creates a fresh file and renames it over the target,
    /// which silently drops the original's metadata. On Apple platforms,
    /// `replaceItemAt` carries that metadata onto the replacement. Linux preserves
    /// POSIX permissions, but Foundation cannot portably retain ACLs, ownership, or
    /// extended attributes; callers relying on those should reapply them after a
    /// successful write. Both paths leave the previous contents beside the file so
    /// a rewrite defect or interrupted write is recoverable rather than final.
    ///
    /// A file that doesn't exist yet has no metadata to keep and nothing to back
    /// up, so it takes the plain write.
    public static func writeConfig(_ data: Data, to url: URL, backupSuffix: String) throws {
        try withConfigurationLock(at: url) {
            try writeConfig(data, to: url, backupSuffix: backupSuffix, beforeReplacing: {})
        }
    }

    static func writeConfig(
        _ data: Data,
        to url: URL,
        backupSuffix: String,
        beforeReplacing: @escaping () throws -> Void,
        afterCommit: @escaping () throws -> Void = {}
    ) throws {
        try writeConfig(
            data,
            to: url,
            backupSuffix: backupSuffix,
            hooks: .init(beforeReplacing: beforeReplacing, afterCommit: afterCommit)
        )
    }

    static func writeConfig(
        _ data: Data,
        to url: URL,
        backupSuffix: String,
        hooks: ConfigWriteHooks
    ) throws {
        guard data.count <= maxConfigurationFileBytes else {
            throw ConfigWriteError.configurationTooLarge(limit: maxConfigurationFileBytes)
        }
        let directory = try BoundConfigurationDirectory(containing: url)
        do {
            try writeConfigBound(
                data,
                in: directory,
                backupSuffix: backupSuffix,
                hooks: hooks
            )
        } catch {
            try directory.requireStillNamed()
            throw error
        }
        try directory.requireStillNamed()
    }

    private static func writeConfigBound(
        _ data: Data,
        in directory: BoundConfigurationDirectory,
        backupSuffix: String,
        hooks: ConfigWriteHooks
    ) throws {
        let url = directory.operationalURL
        guard isSafeFilenameSuffix(backupSuffix) else {
            throw ConfigWriteError.unsafeBackupSuffix(backupSuffix)
        }
        let targetKind = configPathKind(at: url)
        guard targetKind == .absent || targetKind == .regularFile else {
            throw ConfigWriteError.unsafePath(targetKind)
        }
        let targetIdentity = try configurationIdentity(at: url)
        guard targetIdentity.fileExisted else {
            try writeAbsentConfig(data, in: directory, identity: targetIdentity, hooks: hooks)
            return
        }

        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".mcp-client-install-\(UUID().uuidString).tmp")
        let prepared = try preparePrivateTemporary(data, at: temporary)
        defer { _ = close(prepared.descriptor) }
        try hooks.afterWritingTemporary(temporary)
        try requireBoundTemporary(prepared, contains: data)
#if os(Linux)
        try replaceConfigOnLinux(
            in: directory,
            with: temporary,
            backupSuffix: backupSuffix,
            targetIdentity: targetIdentity,
            hooks: hooks
        )
        try requireBoundTemporary(prepared, at: url, contains: data)
#else
        try replaceConfigOnDarwin(
            in: directory,
            prepared: prepared,
            backupSuffix: backupSuffix,
            targetIdentity: targetIdentity,
            hooks: hooks
        )
#endif
    }

#if os(Linux)
    /// Foundation's `replaceItemAt` is unavailable as a reliable transactional
    /// primitive on Linux. Copy the current file to the recoverable backup, then
    /// atomically rename the prepared file over the still-live path. At every crash
    /// point the live path therefore names either the complete old or complete new
    /// configuration.
    private static func replaceConfigOnLinux(
        in boundDirectory: BoundConfigurationDirectory,
        with temporary: URL,
        backupSuffix: String,
        targetIdentity: ConfigurationIdentity,
        hooks: ConfigWriteHooks
    ) throws {
        let url = boundDirectory.operationalURL
        let displayURL = boundDirectory.displayURL
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let backup = directory.appendingPathComponent(url.lastPathComponent + backupSuffix)
        let previousBackup = directory
            .appendingPathComponent(".mcp-client-install-\(UUID().uuidString).previous-backup")
        var parkedBackup: URL?
        var phase = LinuxReplacementPhase.preparing

        do {
            if manager.fileExists(atPath: backup.path) {
                try manager.moveItem(at: backup, to: previousBackup)
                parkedBackup = previousBackup
            }

            let permissions = try manager.attributesOfItem(atPath: url.path)[.posixPermissions]
            try syncFile(at: temporary)
            try hooks.beforeReplacing()
            try requireUnchanged(targetIdentity, at: url)
            try hooks.afterCheckingTarget()
            try boundDirectory.requireStillNamed()
            try atomicExchange(temporary, url)
            phase = .exchanged
            guard try configurationIdentity(at: temporary) == targetIdentity else {
                try atomicExchange(temporary, url)
                phase = .preparing
                throw InstallWorkflowError.configurationChanged(url: displayURL)
            }
            try manager.moveItem(at: temporary, to: backup)
            phase = .backupPublished
            try syncBackup(backup, in: directory)
            try hooks.afterCommit()
            try applyPermissions(permissions, to: url)
            try syncDirectory(at: directory)

            if let parkedBackup {
                try manager.removeItem(at: parkedBackup)
                try syncDirectory(at: directory)
            }
        } catch {
            if manager.fileExists(atPath: temporary.path) {
                try? manager.removeItem(at: temporary)
            }
            if phase.hasCommitted {
                throw ConfigWriteError.committed(detail: error.localizedDescription)
            }
            restoreParkedBackup(parkedBackup, replacing: backup, using: manager)
            throw error
        }
    }

    private static func syncFile(at url: URL) throws {
        let descriptor = url.path.withCString { Glibc.open($0, O_RDONLY) }
        guard descriptor >= 0 else { throw posixError() }
        defer { _ = Glibc.close(descriptor) }
        guard Glibc.fsync(descriptor) == 0 else { throw posixError() }
    }

    private static func syncBackup(_ backup: URL, in directory: URL) throws {
        try syncFile(at: backup)
        try syncDirectory(at: directory)
    }

    private static func applyPermissions(_ permissions: Any?, to url: URL) throws {
        guard let permissions else { return }
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions], ofItemAtPath: url.path
        )
    }

    private static func syncDirectory(at url: URL) throws {
        let descriptor = url.path.withCString { Glibc.open($0, O_RDONLY | O_DIRECTORY) }
        guard descriptor >= 0 else { throw posixError() }
        defer { _ = Glibc.close(descriptor) }
        guard Glibc.fsync(descriptor) == 0 else { throw posixError() }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(Glibc.errno))
    }
#endif
}
