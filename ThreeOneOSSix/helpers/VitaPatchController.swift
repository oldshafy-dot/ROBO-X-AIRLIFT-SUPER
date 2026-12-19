import Foundation

@MainActor
final class VitaPatchController: ObservableObject {
    @Published private(set) var receipts: [UUID: PatchTransactionReceipt] = [:]
    @Published private(set) var isWorking = false
    @Published var message: String?
    @Published private(set) var canCleanRolledBackMemory = false
    var licenseAllowsApply: () -> Bool = { false }
    var requestPermit: ((UUID, Data, Bool) async throws -> Void)?

    private var leftoverRestoreAttempted = false
    private var leftoverRestoreContinuations: [() -> Void] = []

    func refresh(items: [PatchLibraryItem]) {
        guard !isWorking else { return }
        receipts = Dictionary(uniqueKeysWithValues: items.compactMap { item in
            DevicePatchService.latestReceipt(projectID: item.id).map { (item.id, $0) }
        })
    }

    /// After a force-close or relaunch, put original game files back and turn every function off.
    /// This is local cleanup of backups we already wrote — it does not request a new write permit.
    func restoreLeftoversIfNeeded(
        items: [PatchLibraryItem],
        canAccessFiles: Bool,
        completion: (() -> Void)? = nil
    ) {
        if let completion {
            leftoverRestoreContinuations.append(completion)
        }

        guard canAccessFiles else { return }

        if leftoverRestoreAttempted {
            if !isWorking {
                flushLeftoverContinuations()
            }
            return
        }

        leftoverRestoreAttempted = true
        let leftovers = DevicePatchService.allActiveReceipts()
        guard !leftovers.isEmpty else {
            refresh(items: items)
            flushLeftoverContinuations()
            return
        }

        isWorking = true
        // Restore touches the filesystem and resolved containers. Do not let
        // a Task created by this @MainActor controller inherit the UI actor.
        DispatchQueue.global(qos: .utility).async {
            var failure: String?
            do {
                try DevicePatchService.restoreAllActive(allowChangedTargets: true)
            } catch let error as PatchPackageError {
                failure = error.errorDescription ?? error.localizedDescription
            } catch {
                failure = error.localizedDescription
            }

            let currentReceipts = Dictionary(uniqueKeysWithValues: items.compactMap { candidate in
                DevicePatchService.latestReceipt(projectID: candidate.id).map {
                    (candidate.id, $0)
                }
            })

            DispatchQueue.main.async {
                self.receipts = currentReceipts
                self.isWorking = false
                if let failure {
                    self.leftoverRestoreAttempted = currentReceipts.isEmpty
                    self.message = "Could not restore original files. \(failure)"
                    log("app: leftover restore failed: \(failure)")
                } else {
                    log("app: restored leftover function files")
                }
                self.flushLeftoverContinuations()
            }
        }
    }

    private func flushLeftoverContinuations() {
        let pending = leftoverRestoreContinuations
        leftoverRestoreContinuations = []
        pending.forEach { $0() }
    }

    /// Removes only transactions already marked rolled back/restored.
    /// It never deletes active or prepared transactions and never forces an apply.
    func cleanRolledBackMemory(items: [PatchLibraryItem]) {
        guard !isWorking else { return }
        isWorking = true
        DispatchQueue.global(qos: .utility).async {
            var failure: String?
            var removed = 0
            do {
                removed = try DevicePatchService.cleanRolledBackTransactions()
            } catch {
                failure = error.localizedDescription
            }
            let currentReceipts = Dictionary(uniqueKeysWithValues: items.compactMap { candidate in
                DevicePatchService.latestReceipt(projectID: candidate.id).map { (candidate.id, $0) }
            })
            DispatchQueue.main.async {
                self.receipts = currentReceipts
                self.isWorking = false
                self.canCleanRolledBackMemory = false
                if let failure {
                    self.message = "Could not clean rolled-back patch memory. \(failure)"
                } else {
                    log("patch: cleaned \(removed) rolled-back/restored transaction(s)")
                    self.message = nil
                }
            }
        }
    }
    func isOpen(_ item: PatchLibraryItem) -> Bool {
        receipts[item.id] != nil
    }

    func setOpen(
        _ open: Bool,
        item: PatchLibraryItem,
        items: [PatchLibraryItem]
    ) {
        guard !isWorking else { return }
        guard licenseAllowsApply() else {
            message = "License required."
            return
        }
        guard let packageData = try? PatchProjectLibrary.readPackage(at: item.packageURL),
              CatalogTrust.contains(packageData) else {
            RuntimeGuard.rejectTamper()
            return
        }
        let receipt = DevicePatchService.latestReceipt(projectID: item.id)
        guard open ? receipt == nil : receipt != nil else { return }
        // Apply exactly the bytes whose hash was authorized, not an older
        // in-memory project from before an update replaced the package file.
        guard let decoded = try? PatchPackageCodec.decode(packageData, password: nil),
              decoded.project.id == item.id else {
            message = "This function is not ready. Check for an update and try again."
            return
        }

        isWorking = true
        let displayName = BundledFunctionCatalog.displayName(for: item)
        let permit = requestPermit

        Task {
            // Authorization is async; the actual patch transaction is
            // synchronous filesystem work and must not run on MainActor.
            var authorizationFailure: String?
            do {
                log("patch: selected \(displayName); requesting write authorization")
                guard let permit else { throw LicenseClientError.unauthorized }
                try await permit(item.id, packageData, open)
                log("patch: write authorization accepted")
                try RuntimePermit.assertReady()
                log("patch: runtime permit ready")
            } catch let error as PatchPackageError {
                authorizationFailure = error.errorDescription ?? error.localizedDescription
            } catch {
                authorizationFailure = error.localizedDescription
            }

            if let authorizationFailure {
                await MainActor.run {
                    self.isWorking = false
                    self.message = authorizationFailure
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var failure: String?
                do {
                    if open {
                        // Enforce a single active patch. If another patch is
                        // currently applied, restore it first, then apply the
                        // requested patch. Never leave two patches active at once.
                        let activeReceipts = DevicePatchService.allActiveReceipts()
                        let otherReceipts = activeReceipts.filter { $0.projectID != item.id }
                        if !otherReceipts.isEmpty {
                            log("patch: restoring \(otherReceipts.count) active patch(es) before applying \(displayName)")
                            try DevicePatchService.restoreAllActive(allowChangedTargets: true)
                            log("patch: previous active patch(es) restored")
                        }
                        log("patch: applying \(displayName)")
                        _ = try DevicePatchService.apply(project: decoded.project)
                    } else if let receipt {
                        log("patch: restoring \(displayName)")
                        try DevicePatchService.restore(
                            receipt: receipt,
                            allowChangedTargets: true
                        )
                    }
                    log("patch: operation completed for \(displayName)")
                } catch let error as PatchPackageError {
                    failure = error.errorDescription ?? error.localizedDescription
                    log("patch: package operation failed for \(displayName): \(failure ?? "unknown")")
                } catch {
                    failure = error.localizedDescription
                    log("patch: operation failed for \(displayName): \(failure ?? "unknown")")
                }

                let currentReceipts = Dictionary(uniqueKeysWithValues: items.compactMap { candidate in
                    DevicePatchService.latestReceipt(projectID: candidate.id).map {
                        (candidate.id, $0)
                    }
                })

                DispatchQueue.main.async {
                    self.receipts = currentReceipts
                    self.isWorking = false
                    self.canCleanRolledBackMemory = failure?.localizedCaseInsensitiveContains("earlier writes") == true && failure?.localizedCaseInsensitiveContains("rolled back") == true
                    self.message = failure ?? (
                        open ? "\(displayName) is open." : "\(displayName) is closed."
                    )
                }
            }
        }
    }
}
