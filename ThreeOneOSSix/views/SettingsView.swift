import SwiftUI

// MARK: - Settings (language only – no color picker, no theme toggle)
struct SettingsView: View {
    let licenseScreen: Bool
    let embedded: Bool
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppLanguage.storageKey) private var savedLanguageCode = AppLanguage.english.rawValue
    @AppStorage(AppTheme.streamerModeStorageKey) private var savedStreamerMode = false

    @State private var draftLanguageCode = AppLanguage.english.rawValue
    @State private var showSaved = false

    init(licenseScreen: Bool = false, embedded: Bool = false) {
        self.licenseScreen = licenseScreen
        self.embedded = embedded
    }

    private var language: AppLanguage {
        AppLanguage(rawValue: draftLanguageCode) ?? .english
    }

    var body: some View {
        Group {
            if embedded {
                settingsContent
            } else {
                NavigationStack {
                    settingsContent
                }
            }
        }
        .onAppear {
            let validLanguage = AppLanguage(rawValue: savedLanguageCode)
            if validLanguage == nil { savedLanguageCode = AppLanguage.english.rawValue }
            draftLanguageCode = (validLanguage ?? .english).rawValue
        }
    }

    private var settingsContent: some View {
        ZStack {
            AppTheme.pageBackground.ignoresSafeArea()

            // The shared root video remains visible when Settings is embedded
            // in the main tab layout. Standalone Settings owns its own player.
            if !embedded {
                VitaBannerVideo(isPlaying: true, resourceName: "background")
                    .ignoresSafeArea()
                    .scaleEffect(1.04)
                Color.black.opacity(0.16).ignoresSafeArea()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    languageSection
                    if !licenseScreen {
                        streamerSection
                    }
                    saveButton
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 30)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollContentBackground(.hidden)
        }
        .background(Color.clear)
    }

    // MARK: Header
    private var header: some View {
        HStack(spacing: 12) {
            if !embedded { Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(AppTheme.primaryText)
                    .frame(width: 38, height: 38)
                    .background(AppTheme.controlFill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(language.text("common.back"))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Robo Super")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(AppTheme.primaryText)
                Text(language.text("settings.subtitle"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryText)
            }
            Spacer()
        }
    }

    // MARK: Language section
    private var languageSection: some View {
        settingsCard(title: language.text("settings.language"), icon: "globe") {
            VStack(spacing: 0) {
                ForEach(AppLanguage.allCases) { option in
                    Button {
                        draftLanguageCode = option.rawValue
                    } label: {
                        HStack {
                            Text(option.displayName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryText)
                            Spacer()
                            if draftLanguageCode == option.rawValue {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                            }
                        }
                        .padding(.vertical, 11)
                    }
                    .buttonStyle(.plain)

                    if option.id != AppLanguage.allCases.last?.id {
                        Rectangle()
                            .fill(AppTheme.hairline)
                            .frame(height: 0.5)
                    }
                }
            }
        }
    }

    // MARK: Streamer section
    private var streamerSection: some View {
        settingsCard(title: language.text("settings.streamer_mode"), icon: "record.circle") {
            HStack(spacing: 10) {
                Image(systemName: savedStreamerMode ? "record.circle.fill" : "record.circle")
                    .foregroundStyle(AppTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(language.text("settings.streamer_mode"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryText)
                    Text(savedStreamerMode
                         ? language.text("settings.streamer_on")
                         : language.text("settings.streamer_off"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppTheme.secondaryText)
                }
                Spacer()
                Toggle("", isOn: $savedStreamerMode)
                    .labelsHidden()
                    .tint(AppTheme.accent)
            }
        }
    }

    // MARK: Save button
    private var saveButton: some View {
        Button {
            savedLanguageCode = AppLanguage(rawValue: draftLanguageCode)?.rawValue ?? AppLanguage.english.rawValue
            showSaved = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { dismiss() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: showSaved ? "checkmark.circle.fill" : "checkmark")
                Text(showSaved ? language.text("settings.saved") : language.text("settings.save"))
            }
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(Color.black)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Card helper
    private func settingsCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .foregroundStyle(AppTheme.accent)
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(AppTheme.primaryText)
                Spacer()
            }
            content()
        }
        .padding(16)
        .background(AppTheme.glassCardFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(AppTheme.glassBorder, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.05), radius: 8, x: 0, y: 3)
    }
}
