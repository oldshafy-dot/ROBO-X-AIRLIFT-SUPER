import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var store: PatchProjectStore
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var licenseSession: LicenseSessionController
    @EnvironmentObject private var contentUpdates: ContentUpdateController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appLanguage) private var language
    @Environment(\.openURL) private var openURL
    @StateObject private var controller = VitaPatchController()
    @State private var tab: VitaTab = .home
    @State private var selectedGameID: String?
    @State private var selectedCategoryID: String?
    @State private var selectedSubcategoryID: String?
    @State private var pendingPatchID: UUID?
    @State private var pendingOpen: Bool?
    @State private var showNotice = false
    @State private var showResetConfirmation = false
     @State private var showSignOutConfirmation = false
    @State private var profileCountdownNow = Date()
    @State private var noticeMessage = "Stay connected and get the latest updates, news, and announcements right on your bot!"
    @State private var noticeURL = URL(string: "https://t.me/airliftexternal")!

    private var busy: Bool { store.isBusy || controller.isWorking }
    private var items: [PatchLibraryItem] { store.items }

    private var availableGames: [ContentGameDescriptor] { contentUpdates.games }
    private var selectedGame: ContentGameDescriptor? {
        guard let selectedGameID else { return nil }
        return availableGames.first(where: { $0.id == selectedGameID })
    }

    private func category(with id: String?) -> ContentCategoryDescriptor? {
        guard let id else { return nil }
        return contentUpdates.categories.first(where: { $0.id == id })
    }

    private func subcategory(with id: String?) -> ContentCategoryDescriptor? {
        guard let id else { return nil }
        for parent in contentUpdates.categories {
            if let child = parent.subcategories.first(where: { $0.id == id }) {
                return child
            }
        }
        return nil
    }

    private func packageIDs(_ functions: [ContentCategoryFunctionDescriptor]) -> Set<String> {
        Set(functions.compactMap { UUID(uuidString: $0.packageID)?.uuidString.lowercased() })
    }

    private func directFunctionIDs(for game: ContentGameDescriptor) -> Set<String> {
        _ = game
        let categorized = Set(
            contentUpdates.categories
                .flatMap { category in
                    category.functions + category.subcategories.flatMap(\.functions)
                }
                .compactMap { UUID(uuidString: $0.packageID)?.uuidString.lowercased() }
        )
        return contentUpdates.directFunctionIDs.subtracting(categorized)
    }

    private func items(for game: ContentGameDescriptor, packageIDs: Set<String>? = nil) -> [PatchLibraryItem] {

        items
            .filter { item in
                guard (ContentFunctionMetadataStore.metadata(for: item.id)?.gameSlug ?? "free-fire") == game.slug else {
                    return false
                }
                guard let packageIDs else { return true }
                return packageIDs.contains(item.id.uuidString.lowercased())
            }
            .sorted { left, right in
                let leftSort = ContentFunctionMetadataStore.metadata(for: left.id)?.sort ?? .max
                let rightSort = ContentFunctionMetadataStore.metadata(for: right.id)?.sort ?? .max
                if leftSort != rightSort { return leftSort < rightSort }
                return BundledFunctionCatalog.displayName(for: left)
                    .localizedCaseInsensitiveCompare(
                        BundledFunctionCatalog.displayName(for: right)
                    ) == .orderedAscending
            }
    }

    var body: some View {
        ZStack {
            AppTheme.pageBackground.ignoresSafeArea()
            // Persistent background video: keep one shared player at the root so tab navigation does not restart it.
            VitaBannerVideo(isPlaying: true, resourceName: "background")
                .ignoresSafeArea()
                .scaleEffect(1.04)
            Color.black.opacity(0.16).ignoresSafeArea()
            FallingStarsBackground()

            pageScroll(homeGamesPage)
                .opacity(tab == .home ? 1 : 0)
                .allowsHitTesting(tab == .home)
                .accessibilityHidden(tab != .home)
                .transaction { $0.animation = nil }

            pageScroll(profilePage)
                .opacity(tab == .info ? 1 : 0)
                .allowsHitTesting(tab == .info)
                .accessibilityHidden(tab != .info)

            SettingsView(embedded: true)
                .opacity(tab == .settings ? 1 : 0)
                .allowsHitTesting(tab == .settings)
                .accessibilityHidden(tab != .settings)

            if tab == .home && showNotice {
                LoginNoticeCard(
                    message: noticeMessage,
                    onOpen: { openURL(noticeURL) },
                    onClose: { showNotice = false }
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VitaLiquidTabBar(selection: $tab)
                .padding(.top, 6)
                .padding(.bottom, 4)
        }
        .tint(AppTheme.accent)
.preferredColorScheme(.light)
        .alert(
            "Robo Super",
            isPresented: Binding(
                get: { controller.message != nil },
                set: { if !$0 { controller.message = nil } }
            )
        ) {
            if controller.canCleanRolledBackMemory {
                Button("Clean Memory", role: .destructive) {
                    controller.cleanRolledBackMemory(items: items)
                }
            } else {
                Button(language.text("common.ok"), role: .cancel) {
                    controller.message = nil
                }
            }
        } message: {
            Text(controller.message ?? "")
        }
        .onAppear {
            if contentUpdates.integrityCompromised {
                RuntimeGuard.rejectTamper()
            }
            controller.licenseAllowsApply = { licenseSession.hasLiveAuthority && contentUpdates.hasVerifiedPolicy && contentUpdates.requiredRelease == nil }
            controller.requestPermit = { packageID, packageData, apply in
                try await licenseSession.authorizeWrite(
                    packageID: packageID,
                    packageData: packageData,
                    apply: apply
                )
            }
            controller.refresh(items: items)
            restoreLeftoverPatchesIfNeeded()
        }
        .onChange(of: store.isBusy) { value in
            if !value {
                controller.refresh(items: items)
                restoreLeftoverPatchesIfNeeded()
            }
        }
        .onChange(of: appState.exploitStatus) { handlePreparationChange($0) }
        .onChange(of: controller.isWorking) { working in
            if !working && !appState.kernelExploitRunning {
                pendingPatchID = nil
                pendingOpen = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            Task { await contentUpdates.checkForUpdates(session: licenseSession, store: store) }
        }
        .task { await contentUpdates.checkForUpdates(session: licenseSession, store: store) }
        .task(id: selectedGame?.id) {
            guard let game = selectedGame else { return }
            await contentUpdates.refreshCategories(for: game, session: licenseSession)
        }
        .task {
            showNotice = false
            if let notice = await licenseSession.loginNotice() {
                noticeMessage = notice.message
                noticeURL = notice.url
                showNotice = true
            }
        }
    }

    private func pageScroll<Content: View>(_ content: Content) -> some View {
        ScrollView {
            content
                .frame(maxWidth: 560)
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 10)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private var homeGamesPage: some View {
        Group {
            if let selectedGame {
                functionPage(for: selectedGame)
            } else {
                appPickerPage
            }
        }
    }

    private var appPickerPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.text("common.select_app"))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(AppTheme.primaryText)
                Spacer()
            }
            .padding(.bottom, 10)

            VStack(spacing: 0) {
                ForEach(availableGames) { game in
                    Button {
                        selectedGameID = game.id
                        selectedCategoryID = nil
                        selectedSubcategoryID = nil
                    } label: {
                        HStack(spacing: 14) {
                            ContentGameIcon(game: game, size: 52)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(game.name)
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(AppTheme.primaryText)
                                    .lineLimit(1)
                                Text(gameSubtitle(for: game))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(AppTheme.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(AppTheme.secondaryText)
                        }
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if game.id != availableGames.last?.id {
                        Divider()
                            .overlay(AppTheme.hairline)
                    }
                }
            }
        }
    }

    private func gameSubtitle(for game: ContentGameDescriptor) -> String {
        switch game.slug {
        case "free-fire": return language.text("game.normal")
        case "free-fire-max": return language.text("game.max")
        default: return language.text("game.ready")
        }
    }

    private func functionPage(for game: ContentGameDescriptor) -> some View {
        Group {
            if let subcategory = subcategory(with: selectedSubcategoryID) {
                hierarchyPage(
                    title: subcategory.name,
                    icon: subcategory.icon,
                    backTitle: category(with: subcategory.parentId)?.name ?? game.name,
                    onBack: { selectedSubcategoryID = nil },
                    functions: items(for: game, packageIDs: packageIDs(subcategory.functions)),
                    children: []
                )
            } else if let category = category(with: selectedCategoryID) {
                hierarchyPage(
                    title: category.name,
                    icon: category.icon,
                    backTitle: game.name,
                    onBack: {
                        selectedCategoryID = nil
                        selectedSubcategoryID = nil
                    },
                    functions: items(for: game, packageIDs: packageIDs(category.functions)),
                    children: category.subcategories
                )
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        ContentGameIcon(game: game, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(game.name)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(AppTheme.primaryText)
                            Text(language.text("common.functions").uppercased())
                                .font(.system(size: 11, weight: .bold))
                                .tracking(1.0)
                                .foregroundStyle(AppTheme.accent)
                        }
                        Spacer()
                        Button("Switch Game") {
                            selectedGameID = nil
                            selectedCategoryID = nil
                            selectedSubcategoryID = nil
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                    }

                    let directFunctions = items(
                        for: game,
                        packageIDs: directFunctionIDs(for: game)
                    )
                    if !directFunctions.isEmpty {
                        functionList(directFunctions)
                    }

                    categoryGrid(contentUpdates.categories.filter { $0.parentId == nil })
                }
            }
        }
    }

    private func hierarchyPage(
        title: String,
        icon: String,
        backTitle: String,
        onBack: @escaping () -> Void,
        functions: [PatchLibraryItem],
        children: [ContentCategoryDescriptor]
    ) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(AppTheme.primaryText)
                        .frame(width: 36, height: 36)
                        .background(AppTheme.card, in: Circle())
                }
                .buttonStyle(.plain)

                categoryIcon(icon, size: 48)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(AppTheme.primaryText)
                    Text(backTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppTheme.secondaryText)
                }
                Spacer()
            }

            functionList(functions)
            categoryGrid(children)
        }
    }

    private func categoryGrid(_ categories: [ContentCategoryDescriptor]) -> some View {
        guard !categories.isEmpty else { return AnyView(EmptyView()) }
        return AnyView(
            LazyVStack(spacing: 10) {
                ForEach(categories) { category in
                    Button {
                        if category.parentId == nil {
                            selectedCategoryID = category.id
                            selectedSubcategoryID = nil
                        } else {
                            selectedSubcategoryID = category.id
                        }
                    } label: {
                        HStack(spacing: 14) {
                            categoryIcon(category.icon, size: 52)
                            Text(category.name)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(AppTheme.primaryText)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(AppTheme.secondaryText)
                        }
                        .frame(maxWidth: .infinity, minHeight: 82)
                        .padding(.horizontal, 14)
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(AppTheme.hairline, lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        )
    }

    @ViewBuilder
    private func categoryIcon(_ icon: String, size: CGFloat) -> some View {
        if let image = uploadedImage(icon) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else {
            Image(systemName: icon.isEmpty ? "folder.fill" : icon)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(AppTheme.accent)
                .frame(width: size, height: size)
                .background(AppTheme.pageBackground, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        }
    }


    private func functionList(
        _ rows: [PatchLibraryItem],
        empty: String = "No functions yet. They will appear after an update."
    ) -> some View {
        Group {
            if rows.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(AppTheme.secondaryText)
                    Text(busy ? language.text("content.checking_updates") : (empty == "No functions yet. They will appear after an update." ? language.text("content.no_functions") : empty))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    if busy {
                        ProgressView()
                            .tint(AppTheme.accent)
                    }
                }
                .padding(.vertical, 20)
            } else {
                VStack(spacing: 12) {
                    ForEach(rows) { item in
                        functionRow(item)
                    }
                }
            }
        }
    }

    private func functionRow(_ item: PatchLibraryItem) -> some View {
        let open = controller.isOpen(item)
        let waiting = pendingPatchID == item.id && pendingOpen != nil && (appState.kernelExploitRunning || controller.isWorking)
        let name = BundledFunctionCatalog.displayName(for: item)
        let rawDescription = ContentFunctionMetadataStore.metadata(for: item.id)?.description ?? ""
        let description = rawDescription.contains("|")
            ? String(rawDescription.split(separator: "|", maxSplits: 1).dropFirst().first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            : rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryText)
                    .lineLimit(1)
                if !description.isEmpty {
                    Text(description)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if waiting {
                ProgressView()
                    .tint(AppTheme.accent)
            }
            if waiting {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(AppTheme.accent)
                    .frame(width: 32, height: 32)
                    .accessibilityLabel("Applying")
            } else {
                patchToggle(item, open: open, waiting: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
        .accessibilityValue(open ? "Open" : "Closed")
    }

    private func skinCard(_ item: PatchLibraryItem) -> some View {
        let open = controller.isOpen(item)
        let waiting = pendingPatchID == item.id && pendingOpen != nil && (appState.kernelExploitRunning || controller.isWorking)
        let name = BundledFunctionCatalog.displayName(for: item)
        let icon = ContentFunctionMetadataStore.metadata(for: item.id)?.icon

        return VStack(spacing: 10) {
            ZStack {
                AppTheme.pageBackground
                if let image = uploadedImage(icon) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(8)
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(AppTheme.secondaryText)
                }
            }
            .frame(height: 148)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(name)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(AppTheme.primaryText)
                .lineLimit(1)
            patchToggle(item, open: open, waiting: waiting)
        }
        .padding(12)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
        .accessibilityValue(open ? "Open" : "Closed")
    }

    private func patchToggle(_ item: PatchLibraryItem, open: Bool, waiting: Bool) -> some View {
        Toggle("", isOn: Binding(
            get: { open },
            set: { requestOpen($0, item: item) }
        ))
        .labelsHidden()
        .tint(AppTheme.accent)
        .disabled(
            busy
                || item.project == nil
                || !appState.isSupported
                || appState.kernelExploitRunning
                || waiting
        )
    }

    private struct SkinSection {
        let title: String
        let items: [PatchLibraryItem]
    }

    private func skinSections(_ skins: [PatchLibraryItem]) -> [SkinSection] {
        var order: [String] = []
        var grouped: [String: [PatchLibraryItem]] = [:]
        for item in skins {
            let title = categoryName(for: item) ?? "Skin"
            if grouped[title] == nil {
                order.append(title)
                grouped[title] = []
            }
            grouped[title, default: []].append(item)
        }
        return order.map { SkinSection(title: $0, items: grouped[$0] ?? []) }
    }

    private func categoryName(for item: PatchLibraryItem) -> String? {
        let raw = ContentFunctionMetadataStore.metadata(for: item.id)?.description ?? ""
        guard let split = raw.firstIndex(of: "|") else { return nil }
        let name = raw[..<split].trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func isSkin(_ item: PatchLibraryItem) -> Bool {
        categoryName(for: item)?.localizedCaseInsensitiveContains("skin") == true
    }

    private func uploadedImage(_ icon: String?) -> UIImage? {
        guard let icon, icon.hasPrefix("data:image"),
              let comma = icon.firstIndex(of: ",") else { return nil }
        let payload = String(icon[icon.index(after: comma)...])
        guard let data = Data(base64Encoded: payload) else { return nil }
        return UIImage(data: data)
    }

    private var profileExpiryValue: String {
        guard let expiry = parsedProfileExpiryDate else {
            return licenseSession.profile?.expiryText ?? "—"
        }
        if expiry <= profileCountdownNow {
            return "\(language.text("common.expired")) • \(expiry.formatted(date: .abbreviated, time: .shortened))"
        }
        return "\(remainingProfileText(until: expiry)) • \(expiry.formatted(date: .abbreviated, time: .shortened))"
    }

    private var parsedProfileExpiryDate: Date? {
        guard let text = licenseSession.profile?.expiryText, !text.isEmpty else { return nil }
        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXXXX",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd",
            "MMM d, yyyy h:mm a",
            "MMM d, yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private func remainingProfileText(until expiry: Date) -> String {
        let total = max(0, Int(expiry.timeIntervalSince(profileCountdownNow)))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return "\(days)d \(hours)h \(minutes)m \(seconds)s \(language.text("common.left"))"
    }

    private var profilePage: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                AppLogo(size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Robo Super")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(AppTheme.primaryText)
                    Text(language.text("common.play_beyond_limits"))
                        .font(.system(size: 13))
                        .foregroundStyle(AppTheme.secondaryText)
                }
                Spacer(minLength: 0)
                Button {
                    tab = .settings
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 34, height: 34)
                        .background(AppTheme.accent.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.text("common.settings"))
            }

            profileSection(language.text("common.device")) {
                VitaProfileRow(
                    icon: "iphone",
                    title: language.text("common.device"),
                    subtitle: {
                        switch appState.featureLevel {
                        case .verifiedKernelAccess:
                            return language.text("common.ready_to_use")
                        case .uiOnly:
                            return "UI supported; target access is not verified"
                        case .unsupported:
                            return language.text("common.ios_not_supported")
                        }
                    }(),
                    badge: {
                        switch appState.featureLevel {
                        case .verifiedKernelAccess:
                            return language.text("common.supported")
                        case .uiOnly:
                            return "UI Only"
                        case .unsupported:
                            return language.text("common.unsupported")
                        }
                    }(),
                    badgeColor: compatibilityTint
                )
                VitaProfileRow(
                    icon: "iphone",
                    title: language.text("common.model"),
                    value: AppInfo.hardwareDisplayName
                )
                VitaProfileRow(
                    icon: "cpu",
                    title: language.text("settings.ios_version"),
                    value: AppInfo.osVersion
                )
                VitaProfileRow(
                    icon: "square.stack.3d.up.fill",
                    title: language.text("common.build"),
                    value: AppInfo.osBuild
                )
            }

            profileSection(language.text("common.license")) {
                VitaProfileRow(
                    icon: "calendar",
                    title: language.text("common.expiry"),
                    value: profileExpiryValue
                )
            }

            profileSection(language.text("common.app")) {
                VitaProfileRow(
                    icon: "info.circle.fill",
                    title: language.text("common.name"),
                    value: "Robo Super"
                )
                VitaProfileRow(
                    icon: "square.stack.3d.up.fill",
                    title: language.text("common.version"),
                    value: appVersion
                )
            }

            profileSection("Developer") {
                VitaProfileRow(
                    icon: "person.fill",
                    title: "Developer Name",
                    value: "Shafay"
                )
            }

            profileSection(language.text("common.account")) {
                Button {
                    showResetConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        VitaProfileIcon(systemName: "arrow.triangle.2.circlepath", tint: AppTheme.accent)
                        Text("Reset Device")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppTheme.accent)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.tertiaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .frame(minHeight: 56)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .confirmationDialog(
                    "Reset Device?",
                    isPresented: $showResetConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Reset Device", role: .destructive) {
                        Task {
                            do {
                                try await licenseSession.resetDevice()
                            } catch {
                                log("license: device reset failed: \(error.localizedDescription)")
                            }
                        }
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("This removes the current device binding so this key can be bound to another device.")
                }

                Text("Resetting removes the current device binding. You can bind this key to another device afterward.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)

                Button {
                    showSignOutConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        VitaProfileIcon(systemName: "rectangle.portrait.and.arrow.right",
                                        tint: Color(red: 0.85, green: 0.20, blue: 0.18))
                        Text(language.text("common.sign_out"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(red: 0.85, green: 0.20, blue: 0.18))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.tertiaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .frame(minHeight: 56)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .confirmationDialog(
                    "Sign Out?",
                    isPresented: $showSignOutConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(language.text("common.sign_out"), role: .destructive) {
                        licenseSession.logout()
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("Are you sure you want to sign out of this device?")
                }
                .accessibilityLabel(language.text("common.sign_out"))
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { value in
            profileCountdownNow = value
        }
    }

    private func profileSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VitaSectionHeader(title: title)
            VitaProfileCard(content: content)
        }
    }

    private var infoPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                AppLogo(size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Robo Super")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(AppTheme.primaryText)
                    Text(language.text("common.play_beyond_limits").uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(AppTheme.tertiaryText)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 8) {
                VitaSectionHeader(title: "Contact")
                VitaProfileCard {
                    infoLinkRow(
                        title: "Telegram",
                        subtitle: "Join our Telegram",
                        icon: "paperplane.fill",
                        url: "https://t.me/airliftexternal"
                    )
                    infoLinkRow(
                        title: "Channel",
                        subtitle: "Latest news & updates",
                        icon: "speaker.wave.2.fill",
                        url: "https://t.me/airliftexternal"
                    )
                    infoLinkRow(
                        title: "Website",
                        subtitle: "Visit our website",
                        icon: "globe",
                        url: "https://api-xtrike.mywire.org"
                    )
                    infoLinkRow(
                        title: "បុកពេជ្យតាម ID",
                        subtitle: "Get your key now",
                        icon: "cart.fill",
                        url: "https://t.me/airliftexternal",
                        hiddenURL: "https://api-xtrike.mywire.org"
                    )
                    infoLinkRow(
                        title: "ទិញ Mod តាម Bot",
                        subtitle: "Buy mods via Telegram bot",
                        icon: "bubble.left.and.bubble.right.fill",
                        url: "https://t.me/airliftexternal"
                    )
                }
            }
        }
    }

    private func infoLinkRow(
        title: String,
        subtitle: String,
        icon: String,
        url: String,
        hiddenURL: String? = nil
    ) -> some View {
        Button {
            if let destination = URL(string: url) {
                openURL(destination)
            }
        } label: {
            HStack(spacing: 12) {
                VitaProfileIcon(systemName: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryText)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.secondaryText)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppTheme.tertiaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onLongPressGesture {
            guard let hiddenURL, let destination = URL(string: hiddenURL) else { return }
            openURL(destination)
        }
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }

    private var compatibilityTint: Color {
        switch appState.featureLevel {
        case .verifiedKernelAccess:
            return Color(red: 0.22, green: 0.86, blue: 0.48)
        case .uiOnly, .unsupported:
            return AppTheme.accent
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return version
    }

    private var canAccessPatchedFiles: Bool {
        appState.targetContainerAccessAvailable
    }

    private func restoreLeftoverPatchesIfNeeded() {
        controller.restoreLeftoversIfNeeded(
            items: items,
            canAccessFiles: canAccessPatchedFiles
        )
    }

    private func requestOpen(_ open: Bool, item: PatchLibraryItem) {
        guard licenseSession.hasLiveAuthority && contentUpdates.hasVerifiedPolicy && contentUpdates.requiredRelease == nil else {
            controller.message = language.text("license.required")
            return
        }

        pendingPatchID = item.id
        pendingOpen = open

        if appState.kernelExploitApplicable && !appState.exploitStatus.isSuccess {
            appState.runKernelExploitIfNeeded()
            return
        }

        controller.setOpen(open, item: item, items: items)
    }

    private func handlePreparationChange(_ status: ExploitStatus) {
        if status.isSuccess {
            controller.restoreLeftoversIfNeeded(
                items: items,
                canAccessFiles: true
            ) {
                applyPendingOpenIfNeeded()
            }
        } else if status.isFailed, pendingOpen != nil {
            if case .failed(let method, let code) = status {
                log("patch: device preparation failed method=\(method) code=\(code)")
            } else {
                log("patch: device preparation failed")
            }
            pendingPatchID = nil
            pendingOpen = nil
            controller.message = language.text("license.device_preparation_failed")
        }
    }

    private func applyPendingOpenIfNeeded() {
        guard let pendingOpen,
              let pendingPatchID,
              let item = items.first(where: { $0.id == pendingPatchID }) else { return }
        controller.setOpen(pendingOpen, item: item, items: items)
    }
}
