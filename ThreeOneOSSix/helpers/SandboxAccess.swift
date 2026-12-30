import Foundation

/// The container-access backend selected for the running OS.
///
/// - `kernel`: iOS 17/18 kernel exploit chain (unchanged from 3105).
/// - `badQuery`: the original bad_query grant for iOS 26.0–26.6.1.
/// - `worseQuery`: worse_query sandbox escape for iOS 26.7+ and 27.x.
enum SandboxBackend: String {
    case kernel
    case badQuery
    case worseQuery
    case unsupported

    var displayName: String {
        switch self {
        case .kernel: return "kernel"
        case .badQuery: return "bad_query"
        case .worseQuery: return "worse_query"
        case .unsupported: return "unsupported"
        }
    }
}

enum SandboxAccess {
    static var backend: SandboxBackend {
        let v = AppInfo.versionTuple
        if ExploitSupportPolicy.supportsKernelExploit(
            major: v.major, minor: v.minor, patch: v.patch, isA10: DeviceCPU.isA10
        ) {
            return .kernel
        }
        if ExploitSupportPolicy.supportsWorseQuery(
            major: v.major, minor: v.minor, patch: v.patch, build: AppInfo.cachedOSBuild
        ) {
            return .worseQuery
        }
        if ExploitSupportPolicy.supportsBadQuery(
            major: v.major, minor: v.minor, patch: v.patch
        ) {
            return .badQuery
        }
        return .unsupported
    }

    static var appGroup: String? { worse_query_app_group() }
    static var hasAppGroup: Bool { appGroup != nil }
    static var needsWorseQuery: Bool { backend == .worseQuery }

    static var systemAreasReachable: Bool {
        switch backend {
        case .kernel, .badQuery: return true
        case .worseQuery: return AppInfo.versionTuple.major >= 27
        case .unsupported: return false
        }
    }

    static var systemGroupWritable: Bool {
        backend == .worseQuery || backend == .kernel
    }

    static var systemGroupFeaturesUnavailable: Bool {
        !systemGroupWritable
    }

    static var systemGroupParentListable: Bool {
        let v = AppInfo.versionTuple
        return !(v.major == 27 && v.minor == 0 && v.patch == 1)
    }

    static func prepare() {
        guard backend == .worseQuery else { return }
        if worse_query_recover() {
            invalidateProbeCache()
        } else {
            log("sandbox: worse_query recovery failed even after reset — open Settings → Reset Access Cache")
        }
    }

    static func probe() -> Bool {
        switch backend {
        case .kernel:
            return KernelExploit.hasKernelSandboxAccess()
        case .badQuery:
            let handle = grant(path: ContainerStore.appDataRoot, writable: true)
            if handle >= 0 {
                release(handle)
                return true
            }
            return false
        case .worseQuery:
            guard let group = appGroup,
                  let groupURL = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: group
                  ) else {
                log("sandbox: no App Group entitlement — worse_query cannot run")
                return false
            }
            if grant(path: groupURL.path, writable: true) >= 0 {
                return true
            }
            let handle = grant(path: ContainerStore.appDataRoot, writable: true)
            if handle >= 0 {
                return true
            }
            log("sandbox: worse_query probe failed on the App Group and app-data root")
            return false
        case .unsupported:
            return false
        }
    }

    private static let probeCacheLock = NSLock()
    private static var probeCache: (value: Bool, at: Date)?
    private static let probeCacheTTL: TimeInterval = 30

    static func probeCached() -> Bool {
        probeCacheLock.lock()
        if let cached = probeCache, Date().timeIntervalSince(cached.at) < probeCacheTTL {
            probeCacheLock.unlock()
            return cached.value
        }
        probeCacheLock.unlock()

        let value = probe()
        probeCacheLock.lock()
        probeCache = (value, Date())
        probeCacheLock.unlock()
        return value
    }

    static func invalidateProbeCache() {
        probeCacheLock.lock()
        probeCache = nil
        probeCacheLock.unlock()
        worse_query_invalidate_caches()
    }

    private static let repairLock = NSLock()
    private static var lastRepairAt: Date = .distantPast
    private static let repairInterval: TimeInterval = 60

    @discardableResult
    static func repairAccessCacheIfNeeded() -> Bool {
        repairLock.lock()
        defer { repairLock.unlock() }
        guard Date().timeIntervalSince(lastRepairAt) >= repairInterval else { return false }
        lastRepairAt = Date()
        let ok = worse_query_reset_access_cache()
        if ok {
            invalidateProbeCache()
            log("sandbox: access cache reset — retrying the grant chain")
        } else {
            log("sandbox: access cache reset failed — Settings → Reset Access Cache")
        }
        return ok
    }

    static func grant(path: String, writable: Bool = false) -> Int64 {
        let clean = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        var handle: Int64
        switch backend {
        case .kernel:
            handle = -1
        case .badQuery:
            var pathC = clean.utf8CString.map { Int8($0) }
            handle = bad_query(&pathC, writable, nil, false)
        case .worseQuery:
            var pathC = clean.utf8CString.map { Int8($0) }
            handle = writable ? worse_query_grant_ex(&pathC, 1) : worse_query_grant(&pathC)
            if handle == -5 || handle == -6 || handle == -7 || handle == -8 {
                // Token failures must repair the worse_query access cache before
                // the patch transaction gives up. -6/-7/-8 are token failures too;
                // previously only -5 triggered recovery, so a poisoned token could
                // make every online patch fail even though the grant chain itself
                // was recoverable.
                if worse_query_reset_access_cache() {
                    invalidateProbeCache()
                    pathC = clean.utf8CString.map { Int8($0) }
                    handle = writable ? worse_query_grant_ex(&pathC, 1) : worse_query_grant(&pathC)
                }
            }
        case .unsupported:
            handle = -1
        }
        SandboxDiagnostics.record(code: handle, path: clean, backend: backend.displayName)
        return handle
    }

    static func grantOrThrow(path: String, writable: Bool = false) throws -> Int64 {
        let handle = grant(path: path, writable: writable)
        guard handle >= 0 else {
            throw GrantFailure.denied(code: handle, path: path, backend: backend.displayName)
        }
        return handle
    }

    static func invalidateWorseQueryCache() {
        guard backend == .worseQuery else { return }
        worse_query_forget_all()
        probeCacheLock.lock()
        probeCache = nil
        probeCacheLock.unlock()
        log("sandbox: worse_query token cache invalidated")
    }

    static func withGrant<T>(
        directory: String,
        writable: Bool = false,
        body: () throws -> T
    ) throws -> T {
        // The app always has ordinary read/write access to its own data
        // container. Do not send that path through the worse_query grant
        // chain: a grant failure (-5/-6/-7) must never block a normal
        // in-container patch write.
        if isOwnAppContainerPath(directory) {
            return try body()
        }

        switch backend {
        case .kernel:
            return try body()
        case .badQuery:
            // bad_query returns a real grant handle. The previous code ignored
            // that handle and leaked it on every patch write, while also running
            // the write even when the grant had already failed. That made the
            // patch fail later with a generic write error and could exhaust the
            // available grant state after repeated online patches.
            let handle = grant(path: directory, writable: writable)
            guard handle >= 0 else {
                // Forced fallback: some setups report a bad grant code but the
                // target is still writable (or becomes writable after side
                // effects). Try the write anyway before surfacing the denial.
                log("sandbox: bad_query grant denied (\(handle)) for \(directory); attempting forced write")
                do {
                    return try body()
                } catch {
                    throw GrantFailure.denied(
                        code: handle,
                        path: directory,
                        backend: backend.displayName
                    )
                }
            }
            defer { release(handle) }
            return try body()
        case .worseQuery:
#if os(iOS)
            do {
                return try GrantRetry.withRetry(
                    directory: directory,
                    backend: backend.displayName,
                    grant: { grant(path: $0, writable: writable) },
                    invalidate: { invalidateWorseQueryCache() },
                    body: body
                )
            } catch let grantError as GrantFailure {
                // Forced fallback: when the grant chain denies access, attempt
                // the write once more without a trusted grant. If it succeeds,
                // keep going; otherwise surface the original grant failure.
                log("sandbox: worse_query grant failed (\(grantError.diagnosticSummary)); attempting forced write")
                do {
                    return try body()
                } catch {
                    throw grantError
                }
            }
#else
            _ = grant(path: directory, writable: writable)
            return try body()
#endif
        case .unsupported:
            // Last-resort forced attempt: some devices report unsupported but
            // the container path is still directly writable.
            log("sandbox: unsupported backend for \(directory); attempting forced write")
            return try body()
        }
    }

    private static func isOwnAppContainerPath(_ path: String) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        guard normalized == home || normalized.hasPrefix(home + "/") else {
            return false
        }
        return true
    }

    static func release(_ handle: Int64) {
        guard handle >= 0 else { return }
        switch backend {
        case .kernel:
            break
        case .badQuery:
            bad_query_release(handle)
        case .worseQuery:
            worse_query_release(handle)
        case .unsupported:
            break
        }
    }
}
