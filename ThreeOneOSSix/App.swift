import SwiftUI
import UIKit

@main
struct ThreeOneOSSixApp: App {
    @StateObject private var appState       = AppState()
    @StateObject private var patchStore     = PatchProjectStore()
    @StateObject private var licenseSession = LicenseSessionController()
    @StateObject private var contentUpdates = ContentUpdateController()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.english.rawValue
    @AppStorage(AppTheme.streamerModeStorageKey) private var streamerMode = false
    @StateObject private var captureMonitor = ScreenCaptureMonitor()

    init() {
        LanguageResolver.seedIfNeeded()
        setupLogCapture()
        let iosMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        if iosMajor >= 17 {
            gx_harden_process()
        }
        do {
            _ = try RuntimeMaterial.reveal()
        } catch {
            log("app: runtime material unavailable — continuing on iOS \(AppInfo.osVersion)")
            if iosMajor >= 17 { RuntimeGuard.seal() }
        }
        if iosMajor >= 17 {
            BundledFunctionCatalog.removeFactorySeedIfNeeded()
            RuntimeGuard.inspectLaunch()
        }
        // Access preparation can touch the filesystem and may block on some
        // iOS 26/27 builds. Never run it on the main/UI thread.
        DispatchQueue.global(qos: .utility).async {
            SandboxAccess.prepare()
        }
        TempSpaceRegistry.purgeExpired()
        log("app: AiRLIFT EXTERNAL (3106) launching")
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                LicenseGateView()
                    .environmentObject(appState)
                    .environmentObject(patchStore)
                    .environmentObject(licenseSession)
                    .environmentObject(contentUpdates)
                    .onAppear { patchStore.reload() }
                    .environment(\.appLanguage, AppLanguage(rawValue: languageCode) ?? .english)
                    .environment(\.locale, (AppLanguage(rawValue: languageCode) ?? .english).locale)
                    .id("\(languageCode)-\(streamerMode)")

                if streamerMode && captureMonitor.isCaptured {
                    StreamerPrivacyOverlay()
                        .environment(\.appLanguage, AppLanguage(rawValue: languageCode) ?? .english)
                        .environment(\.locale, (AppLanguage(rawValue: languageCode) ?? .english).locale)
                        .zIndex(10)
                }
            }
            .preferredColorScheme(.light)
            .onChange(of: licenseSession.state) { state in
                if state == .authenticated, licenseSession.hasLiveAuthority {
                    appState.detectSupport()
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    Task {
                        await licenseSession.sceneBecameActive()
                        if licenseSession.state == .authenticated,
                           licenseSession.hasLiveAuthority {
                            appState.detectSupport()
                        }
                    }
                }
            }
            .onOpenURL { url in
                // .3106cfg config packages still work
                if url.isFileURL,
                   url.pathExtension.lowercased() == MigrationConfigBackupService.packageExtension {
                    return
                }
            }
        }
    }
}

final class ScreenCaptureMonitor: ObservableObject {
    @Published private(set) var isCaptured = UIScreen.main.isCaptured
    private var captureObserver: NSObjectProtocol?

    init() {
        captureObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isCaptured = UIScreen.main.isCaptured
        }
    }

    deinit {
        if let captureObserver { NotificationCenter.default.removeObserver(captureObserver) }
    }
}

class AppState: ObservableObject {
    @Published var exploitStatus: ExploitStatus = .notStarted
    @Published var unsupportedMessage: String?
    @Published var kernelExploitRunning = false

    private var autoRunAttempted = false

    private var language: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "")
            ?? .english
    }

    var kernelExploitApplicable: Bool {
        KernelExploit.isApplicable(
            major: AppInfo.versionTuple.major,
            minor: AppInfo.versionTuple.minor,
            patch: AppInfo.versionTuple.patch,
            build: AppInfo.osBuild,
            isA10: DeviceCPU.isA10
        )
    }

    var isSupported: Bool { unsupportedMessage == nil }

    var featureLevel: ExploitSupportPolicy.FeatureLevel {
        let v = AppInfo.versionTuple
        return ExploitSupportPolicy.featureLevel(
            major: v.major, minor: v.minor, patch: v.patch,
            build: AppInfo.osBuild, isA10: DeviceCPU.isA10
        )
    }

    var targetContainerAccessAvailable: Bool {
        kernelExploitApplicable ? exploitStatus.isSuccess : false
    }

    func detectSupport() {
        let v = AppInfo.versionTuple
        let supported = ExploitSupportPolicy.isSupported(
            major: v.major,
            minor: v.minor,
            patch: v.patch,
            build: AppInfo.osBuild,
            isA10: DeviceCPU.isA10
        )
#if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--simulate-access") {
            exploitStatus = .success(method: "Simulator preview")
        }
#endif
        if !supported {
            if let reason = RejectionReason.make(
                major: v.major,
                minor: v.minor,
                patch: v.patch,
                build: AppInfo.osBuild,
                osVersion: "iOS \(AppInfo.osVersion) (\(AppInfo.osBuild))",
                isA10: DeviceCPU.isA10
            ) {
                unsupportedMessage = language.text(reason.key, reason.arguments)
            }
        }
        if let unsupportedMessage {
            exploitStatus = .unsupported(unsupportedMessage)
            return
        }
        let applicable = KernelExploit.isApplicable(
            major: v.major, minor: v.minor, patch: v.patch, build: AppInfo.osBuild,
            isA10: DeviceCPU.isA10
        )
        guard applicable else { return }

        // The access probe can perform synchronous filesystem/container work.
        // Keep it off the main actor so a slow or stuck OS response cannot
        // freeze the launch screen.
        DispatchQueue.global(qos: .userInitiated).async {
            let hasAccess = KernelExploit.hasSandboxAccess()
            DispatchQueue.main.async {
                guard self.kernelExploitRunning == false else { return }
                if hasAccess {
                    if !self.exploitStatus.isSuccess {
                        self.exploitStatus = .success(method: SandboxAccess.backend.displayName)
                    }
                } else {
                    self.maybeAutoRunKernelExploit()
                }
            }
        }
    }

    private func maybeAutoRunKernelExploit() {
        guard !kernelExploitRunning, !exploitStatus.isSuccess, !exploitStatus.isFailed,
              !autoRunAttempted else { return }
        autoRunAttempted = true
        log("app: starting kernel exploit automatically")
        runKernelExploitIfNeeded()
    }

    private func refreshKernelExploitStatus() {
        guard !kernelExploitRunning else { return }
        if KernelExploit.requiresSandboxEscape {
            if KernelExploit.hasSandboxAccess() {
                if !exploitStatus.isSuccess {
                    exploitStatus = .success(method: SandboxAccess.backend.displayName)
                    log("app: existing \(SandboxAccess.backend.displayName) access is still active")
                }
            } else if exploitStatus.isSuccess {
                exploitStatus = .notStarted
                log("app: sandbox access is no longer active")
            }
        }
    }

    func runKernelExploitIfNeeded() {
        // Do not synchronously probe the filesystem here: this method can be
        // called directly from a SwiftUI tap handler on the main thread.
        guard ExploitRetryPolicy.canStart(
            isRunning: kernelExploitRunning,
            isSuccess: exploitStatus.isSuccess
        ) else { return }
        kernelExploitRunning = true
        exploitStatus = .notStarted
        let backend = SandboxAccess.backend
        log("app: running \(backend.displayName) access setup on background...")
        DispatchQueue.global(qos: .userInitiated).async {
            let method = KernelExploit.runReportingVerdict()
            DispatchQueue.main.async {
                self.kernelExploitRunning = false
                if let method = method {
                    self.exploitStatus = .success(method: method)
                    log("app: \(method) access active")
                } else {
                    self.exploitStatus = .failed(method: backend.displayName, code: -1)
                    log("app: \(backend.displayName) setup failed")
                }
            }
        }
    }
}
