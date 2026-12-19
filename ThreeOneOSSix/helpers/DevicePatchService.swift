import Foundation

enum DevicePatchService {
    static func apply(project: PatchProject) throws -> PatchTransactionReceipt {
        let bundleIDs = orderedBundleIdentifiers(in: project)
        return try withResolvedContainers(bundleIDs: bundleIDs) { roots in
            try PatchTransaction.apply(
                project: project,
                backupRoot: try PatchProjectLibrary.backupRootURL(),
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                },
                backupCenter: .shared
            )
        }
    }

    static func inspectRestore(receipt: PatchTransactionReceipt) throws -> PatchRestoreInspection {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        return try withResolvedContainers(bundleIDs: bundleIDs) { roots in
            try PatchTransaction.inspectRestore(
                receipt: receipt,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func restore(
        receipt: PatchTransactionReceipt,
        allowChangedTargets: Bool = false
    ) throws {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        try withResolvedContainers(bundleIDs: bundleIDs) { roots in
            try PatchTransaction.restore(
                receipt: receipt,
                allowChangedTargets: allowChangedTargets,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    static func resetToAppliedState(
        receipt: PatchTransactionReceipt,
        project: PatchProject
    ) throws {
        let bundleIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        try withResolvedContainers(bundleIDs: bundleIDs) { roots in
            try PatchTransaction.resetToAppliedState(
                receipt: receipt,
                fallbackProject: project,
                containerResolver: { bundleID in
                    guard let root = roots[bundleID] else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    /// Cleans only journals already marked rolled back/restored.
    /// It never removes an active or prepared transaction.
    static func cleanRolledBackTransactions() throws -> Int {
        try PatchTransaction.cleanRolledBackTransactions(
            backupRoot: try PatchProjectLibrary.backupRootURL()
        )
    }

    static func latestReceipt(projectID: UUID) -> PatchTransactionReceipt? {
        guard let backupRoot = try? PatchProjectLibrary.backupRootURL() else { return nil }
        return PatchTransaction.latestReceipt(projectID: projectID, backupRoot: backupRoot)
    }

    /// Returns all receipts that are currently in the applied state across all
    /// projects (i.e. patch files are live on device and not yet restored).
    /// Used on launch to detect patches left active after a force-quit or crash.
    static func allActiveReceipts() -> [PatchTransactionReceipt] {
        guard let backupRoot = try? PatchProjectLibrary.backupRootURL(),
              let projectDirectories = try? FileManager.default.contentsOfDirectory(
                  at: backupRoot,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else { return [] }

        return projectDirectories.compactMap { projectDir -> UUID? in
            guard let isDir = (try? projectDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory,
                  isDir,
                  let uuid = UUID(uuidString: projectDir.lastPathComponent) else { return nil }
            return uuid
        }
        .compactMap { projectID in
            PatchTransaction.latestReceipt(projectID: projectID, backupRoot: backupRoot)
        }
    }

    /// Restores the original files for every currently-active receipt.
    /// Used on launch to clean up any patches that were left applied after a
    /// force-quit or crash. Does not need a write permit because backups are
    /// already on disk.
    static func restoreAllActive(allowChangedTargets: Bool = false) throws {
        let receipts = allActiveReceipts()
        for receipt in receipts {
            try restore(receipt: receipt, allowChangedTargets: allowChangedTargets)
        }
    }

    private static func orderedBundleIdentifiers(in project: PatchProject) -> [String] {
        project.allBundleIdentifiers
    }

    private static func withResolvedContainers<T>(
        bundleIDs: [String],
        operation: ([String: URL]) throws -> T
    ) throws -> T {
        var roots: [String: URL] = [:]
        var grants: [Int64] = []
        defer {
            for grant in grants { SandboxAccess.release(grant) }
        }

        for bundleID in bundleIDs {
            guard let path = ContainerStore.resolveAppContainerPath(bundleID: bundleID),
                  ContainerStore.isApplicationContainerPath(path) else {
                throw PatchPackageError.targetAppUnavailable(bundleID)
            }
            // Keep the token for the whole transaction; a release before the
            // copy/restore would revoke it on bad_query.
            let grant = ContainerStore.grantContainerAccess(path)
            if grant >= 0 { grants.append(grant) }
            roots[bundleID] = PatchPathValidator.canonicalFileURL(URL(fileURLWithPath: path, isDirectory: true))
        }
        return try operation(roots)
    }
}
