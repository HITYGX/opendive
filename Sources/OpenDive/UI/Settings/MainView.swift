import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Security
import Speech
import SwiftUI
struct MainView: View {
    @Bindable var agent: AgentModel
    @State private var selection: SettingsSection? = .general
    @State private var detailScrollResetID = UUID()
    @State private var searchText = ""
    @State private var selectedSearchResultID: String? = nil

    // Appearance
    @AppStorage("appearanceMode") private var appearanceMode = "dark"
    @AppStorage("customAccentHex") private var customAccentHex = ""
    @State private var openDropdownID: String? = nil

    @AppStorage("assistantToggleShortcut") private var assistantToggleShortcut = "K"
    @AppStorage("assistantVoiceShortcut") private var assistantVoiceShortcut = "V"
    @AppStorage("assistantMicShortcut") private var assistantMicShortcut = "M"

    // General
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    @AppStorage("executionDelay") private var executionDelay = ExecutionDelayOption.adaptive.rawValue
    @AppStorage("customDelaySeconds") private var customDelaySeconds = "1.5"
    @AppStorage("showBuddy") private var showBuddy = false
    @AppStorage("followCursorWhenIdle") private var followCursorWhenIdle = false
    @AppStorage("pointerSpeed") private var pointerSpeed = PointerSpeedOption.normal.rawValue

    // Voice
    @AppStorage("voiceInputDeviceID") private var voiceInputDeviceID = "default"
    @AppStorage("voiceRecognitionSource") private var voiceRecognitionSource = "cloud"
    @AppStorage("realtimeVoiceEnabled") private var realtimeVoiceEnabled = false
    @AppStorage("activeLocalSpeechModelID") private var activeLocalSpeechModelID = ""
    @AppStorage("downloadedSpeechModelsCSV") private var downloadedSpeechModelsCSV = ""
    @AppStorage("speakReplies") private var speakReplies = true
    @AppStorage("spokenVoiceName") private var spokenVoiceName = "default"
    @AppStorage("spokenRate") private var spokenRate = 0.5
    @AppStorage("downloadedNeuralVoicesCSV") private var downloadedNeuralVoicesCSV = "aoede"
    @State private var neuralDownloadProgress: [String: Double] = [:]
    @State private var playingSampleVoiceID: String? = nil
    @State private var downloadingProgress: [String: Double] = [:]
    @State private var audioInputDevices: [(value: String, label: String)] = []

    // Models
    @AppStorage("modelProvider") private var modelProvider = "openai"
    @AppStorage("visionDetail") private var visionDetail = "自动"
    @State private var fetchedModelsByProvider: [String: [String]] = [:]
    @State private var modelFetchStatus: ModelFetchStatus = .idle
    @State private var speechModelError = ""
    @State private var showAPIKey = false
    @State private var connectionTestStatus: ConnectionTestStatus = .idle
    @State private var hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibilityPermission = AXIsProcessTrusted()
    @State private var hasMicrophonePermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

    // Safety
    @AppStorage("confirmHighRiskActions") private var confirmHighRiskActions = true
    @AppStorage("highRiskCountdownSeconds") private var highRiskCountdownSeconds = 3
    @AppStorage("pauseWhenPointerMoves") private var pauseWhenPointerMoves = true

    // Privacy
    @AppStorage("maskSensitiveInfo") private var maskSensitiveInfo = true
    @AppStorage("sharedCaptureSource") private var sharedCaptureSource = "screen"
    @AppStorage("sharedCaptureApp") private var sharedCaptureApp = ""
    @State private var showMemoryManager = false

    @State private var suppressKeychainWrite = false
    @State private var keychainSaveTask: Task<Void, Never>?
    private static let cachedAboutIcon: NSImage? = NSImage(
        contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/opendive-about-icon.png")
    )
    private static let appVersionString: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

    @Environment(\.colorScheme) private var colorScheme
    @State private var systemIsDark: Bool = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")

    private var isDark: Bool {
        switch appearanceMode {
        case "dark": return true
        case "light": return false
        default: return systemIsDark
        }
    }

    private func applyAppAppearance(_ mode: String) {
        let target: NSAppearance?
        switch mode {
        case "light": target = NSAppearance(named: .aqua)
        case "dark": target = NSAppearance(named: .darkAqua)
        default: target = nil
        }
        NSApp.appearance = target
        for window in NSApp.windows {
            window.appearance = target
        }
        systemIsDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
    }
    private var isEnglish: Bool {
        switch appLanguage {
        case "en-US": return true
        case "zh-CN": return false
        default: return !(Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? true)
        }
    }
    private func t(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }
    private var defaultAccentColor: Color {
        isDark ? Color(red: 0.039, green: 0.518, blue: 1.000) : Color(red: 0.000, green: 0.478, blue: 1.000)
    }
    private var accentColor: Color {
        customAccentHex.isEmpty ? defaultAccentColor : Color(hex: customAccentHex, fallback: defaultAccentColor)
    }
    private var accentDisplayHex: String {
        customAccentHex.isEmpty ? (isDark ? "#0A84FF" : "#007AFF") : customAccentHex.uppercased()
    }

    // Exact light/dark palette matching reference screenshots
    private var sidebarTintOverlay: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 34/255, green: 34/255, blue: 34/255, alpha: 0.72))
               : Color(nsColor: NSColor(srgbRed: 245/255, green: 245/255, blue: 246/255, alpha: 0.78))
    }
    private var sidebarDivider: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 42/255, green: 42/255, blue: 42/255, alpha: 1))
               : Color(nsColor: NSColor(srgbRed: 235/255, green: 235/255, blue: 237/255, alpha: 1))
    }
    private var sidebarSelection: Color {
        isDark ? Color.white.opacity(0.10) : Color(nsColor: NSColor(srgbRed: 236/255, green: 235/255, blue: 233/255, alpha: 1))
    }
    private var pageBackground: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 24/255, green: 24/255, blue: 24/255, alpha: 1))
               : Color.white
    }
    private var panelBackground: Color { .clear }
    private var panelBorder: Color { .clear }
    private var rowDividerColor: Color {
        isDark ? Color.white.opacity(0.085) : Color(nsColor: NSColor(srgbRed: 238/255, green: 238/255, blue: 240/255, alpha: 1))
    }
    private var textWeight: Font.Weight { isDark ? .light : .regular }
    private var primaryText: Color {
        isDark ? Color.white.opacity(0.90) : Color(nsColor: NSColor(srgbRed: 26/255, green: 28/255, blue: 31/255, alpha: 1))
    }
    private var secondaryText: Color { isDark ? Color.white.opacity(0.50) : Color(white: 0.48) }
    private var sectionHeaderText: Color { isDark ? Color.white.opacity(0.52) : Color(white: 0.45) }

    private var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var searchResults: [SearchableSetting] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return SearchableSetting.all.filter {
            $0.zhTitle.localizedCaseInsensitiveContains(query)
                || $0.enTitle.localizedCaseInsensitiveContains(query)
                || $0.section.title(isEnglish: false).localizedCaseInsensitiveContains(query)
                || $0.section.title(isEnglish: true).localizedCaseInsensitiveContains(query)
                || $0.keywords.localizedCaseInsensitiveContains(query)
        }
    }

    private var sidebarSearchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(secondaryText)
            TextField(t("搜索", "Search"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(primaryText)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    selectedSearchResultID = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.03), in: Capsule())
        .overlay(
            Capsule()
                .stroke(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
        )
    }

    private func searchResultRow(_ item: SearchableSetting) -> some View {
        let isSelected = selectedSearchResultID == item.id
        return Button {
            withAnimation(.easeInOut(duration: 0.12)) {
                selectedSearchResultID = item.id
                selection = item.section
            }
            detailScrollResetID = UUID()
            openDropdownID = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.section.symbol)
                    .font(.system(size: 13, weight: .light))
                    .foregroundStyle(isSelected ? primaryText : secondaryText)
                    .frame(width: 18, alignment: .center)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title(isEnglish: isEnglish))
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(item.section.title(isEnglish: isEnglish))
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? sidebarSelection : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarSearchBar
                .padding(.top, 42)
                .padding(.bottom, 10)

            if isSearching {
                if searchResults.isEmpty {
                    Text(t("未找到匹配设置", "No matching settings"))
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                    Spacer(minLength: 0)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(searchResults) { item in
                                searchResultRow(item)
                            }
                        }
                        .background(OverlayScrollViewConfigurator())
                    }
                }
            } else {
                ForEach(SettingsSection.allCases) { item in
                    navigationRow(item)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(width: 220)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                SidebarVisualEffectView(isDark: isDark)
                sidebarTintOverlay
            }
        }
        .onChange(of: searchText) { _, _ in
            if let first = searchResults.first {
                selectedSearchResultID = first.id
                selection = first.section
            } else {
                selectedSearchResultID = nil
            }
        }
    }

    private var detailContent: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 36)
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 20) {
                    if let selection {
                        pageHeader(selection)
                        page(selection)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 2)
                .padding(.bottom, 24)
                .background(OverlayScrollViewConfigurator())
            }
            .id(detailScrollResetID)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground)
    }

    var body: some View {
        withLifecycleHandlers(
            HStack(spacing: 0) {
                sidebarContent
                Rectangle()
                    .fill(sidebarDivider)
                    .frame(width: 1)
                detailContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(pageBackground)
            .contentShape(Rectangle())
            .onTapGesture {
                if openDropdownID != nil {
                    withAnimation(.easeOut(duration: 0.12)) { openDropdownID = nil }
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .frame(width: 760, height: 520)
            .fontWeight(textWeight)
            .preferredColorScheme(preferredColorScheme)
        )
    }

    private func withLifecycleHandlers<V: View>(_ content: V) -> some View {
        let step1 = content
            .onChange(of: agent.endpoint) { _, value in
                UserDefaults.standard.set(value, forKey: "endpoint")
                UserDefaults.standard.set(value, forKey: "providerEndpoint_\(modelProvider)")
            }
            .onChange(of: agent.model) { _, value in
                UserDefaults.standard.set(value, forKey: "model")
                UserDefaults.standard.set(value, forKey: "providerModel_\(modelProvider)")
            }
            .onChange(of: agent.targetBundleID) { _, value in
                UserDefaults.standard.set(value, forKey: "targetApp")
            }
            .onChange(of: agent.apiKey) { _, value in
                guard !suppressKeychainWrite else { return }
                let targetProvider = modelProvider
                keychainSaveTask?.cancel()
                keychainSaveTask = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    Keychain.write(value, account: targetProvider)
                }
            }
            .onChange(of: agent.voiceLocaleIdentifier) { _, value in
                UserDefaults.standard.set(value, forKey: "voiceLocale")
                SpeechInput.shared.setLocale(value)
            }
        let step2 = step1
            .onChange(of: voiceInputDeviceID) { _, _ in
                if realtimeVoiceEnabled && agent.recording {
                    agent.setRealtimeVoiceInteraction(true)
                }
            }
            .onChange(of: visionDetail) { _, _ in
                ScreenCaptureRing.shared.warmUp(settings: BackendSettings.current(endpoint: agent.endpoint, model: agent.model, targetBundleID: agent.targetBundleID))
            }
            .onChange(of: selection) { _, newSection in
                if newSection != .voice {
                    VoicePreviewPlayer.shared.stop()
                    playingSampleVoiceID = nil
                }
            }
            .onChange(of: openDropdownID) { _, newID in
                if newID == "voiceDevice" {
                    refreshAudioInputDevices()
                }
            }
            .onDisappear { handleSettingsDisappear() }
        return step2
            .onChange(of: appearanceMode) { _, mode in
                applyAppAppearance(mode)
            }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))) { _ in
                systemIsDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
                if appearanceMode == "system" {
                    applyAppAppearance("system")
                }
            }
            .onChange(of: showBuddy) { _, _ in
                DesktopBuddyOverlay.shared.refreshVisibility()
            }
            .onChange(of: followCursorWhenIdle) { _, _ in
                DesktopBuddyOverlay.shared.refreshVisibility()
            }
            .onChange(of: realtimeVoiceEnabled) { _, enabled in
                agent.setRealtimeVoiceInteraction(enabled)
            }
            .onChange(of: voiceRecognitionSource) { _, newValue in
                handleVoiceRecognitionSourceChange(newValue)
            }
            .onAppear { handleSettingsAppear() }
    }

    private func handleSettingsDisappear() {
        keychainSaveTask?.cancel()
        Keychain.write(agent.apiKey, account: modelProvider)
        VoicePreviewPlayer.shared.stop()
        playingSampleVoiceID = nil
    }

    private func handleVoiceRecognitionSourceChange(_ newValue: String) {
        if newValue == "cloud", openDropdownID == "voiceActiveModel" {
            openDropdownID = nil
        } else if newValue == "local", activeLocalSpeechModelID.isEmpty,
                  let first = LocalSpeechModel.catalog.first(where: { downloadedSpeechModels.contains($0.id) }) {
            activeLocalSpeechModelID = first.id
        }
    }

    private func handleSettingsAppear() {
        if !["zh-CN", "en-US"].contains(appLanguage) { appLanguage = "zh-CN" }
        if !["auto", "zh-CN", "en-US"].contains(agent.voiceLocaleIdentifier) { agent.voiceLocaleIdentifier = "auto" }
        if !PointerSpeedOption.allCases.map(\.rawValue).contains(pointerSpeed) { pointerSpeed = PointerSpeedOption.normal.rawValue }
        if !["自动", "标准", "高清"].contains(visionDetail) { visionDetail = "自动" }
        if !(1...10).contains(highRiskCountdownSeconds) { highRiskCountdownSeconds = 3 }
        let validNeuralIDs = Set(LocalNeuralVoice.catalog.map(\.id))
        let cleanedDownloaded = downloadedNeuralVoices.intersection(validNeuralIDs)
        if cleanedDownloaded.isEmpty {
            downloadedNeuralVoicesCSV = "aoede"
        } else if cleanedDownloaded.count != downloadedNeuralVoices.count {
            downloadedNeuralVoicesCSV = cleanedDownloaded.sorted().joined(separator: ",")
        }
        if spokenVoiceName != "default", !validNeuralIDs.contains(spokenVoiceName) {
            spokenVoiceName = "default"
        }
        // Migrate away from removed "local" provider if previously selected
        if !ModelProviderPreset.catalog.contains(where: { $0.id == modelProvider }) {
            let fallback: ModelProviderPreset = ModelProviderPreset.catalog[0]
            let defaults: UserDefaults = UserDefaults.standard
            let fallbackID: String = fallback.id
            let savedEndpoint: String? = defaults.string(forKey: "providerEndpoint_\(fallbackID)")
            let savedModel: String? = defaults.string(forKey: "providerModel_\(fallbackID)")
            let defaultModel: String = fallback.models.first ?? ""
            modelProvider = fallbackID
            agent.endpoint = savedEndpoint ?? fallback.defaultEndpoint
            agent.model = savedModel ?? defaultModel
            agent.apiKey = Keychain.read(account: fallbackID) ?? ""
        }
        // Sync real on-disk speech models
        let installedSpeech = LocalSpeechModelManager.installedModelIDs()
        downloadedSpeechModelsCSV = installedSpeech.sorted().joined(separator: ",")
        if !activeLocalSpeechModelID.isEmpty, !installedSpeech.contains(activeLocalSpeechModelID) {
            activeLocalSpeechModelID = installedSpeech.sorted().first ?? ""
            if activeLocalSpeechModelID.isEmpty { voiceRecognitionSource = "cloud" }
        }
        refreshAudioInputDevices()
        applyAppAppearance(appearanceMode)
        DesktopBuddyOverlay.shared.attach(agent: agent)
        if realtimeVoiceEnabled && !agent.recording {
            agent.setRealtimeVoiceInteraction(true)
        }
    }

    private func pageHeader(_ section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(section.title(isEnglish: isEnglish))
                .font(.system(size: 24, weight: textWeight))
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: true, vertical: false)
            if section != .about {
                Text(smallCopy(headerSubtitle(section)))
                    .font(.system(size: 12.5, weight: textWeight))
                    .foregroundStyle(secondaryText)
            }
        }
    }

    private func navigationRow(_ section: SettingsSection) -> some View {
        let isSelected = selection == section
        return Button {
            selection = section
            detailScrollResetID = UUID()
            openDropdownID = nil
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: .light))
                    .foregroundStyle(isSelected ? primaryText : secondaryText)
                    .frame(width: 18, alignment: .center)
                Text(section.title(isEnglish: isEnglish))
                    .font(.system(size: 13, weight: textWeight))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? primaryText : (isDark ? Color.white.opacity(0.76) : Color(white: 0.28)))
            .padding(.horizontal, 10)
            .frame(height: 31)
            .background(
                isSelected ? sidebarSelection : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title(isEnglish: isEnglish))
    }

    @ViewBuilder private func page(_ section: SettingsSection) -> some View {
        switch section {
        case .general: generalPage
        case .voice: voicePage
        case .model: modelPage
        case .safety: safetyPage
        case .shortcuts: shortcutsPage
        case .privacy: privacyPage
        case .about: aboutPage
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 16.5, weight: textWeight))
                .foregroundStyle(primaryText)
            panelDivider
        }
        .padding(.top, 4)
    }

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语言", "Language"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    SettingsRow(
                        title: t("应用语言", "App language"),
                        detail: t("设置应用界面语言", "Choose the app display language"),
                        primary: primaryText,
                        secondary: secondaryText
                    ) {
                        CapsuleDropdown(
                            id: "appLanguage",
                            openID: $openDropdownID,
                            options: [
                                ("zh-CN", "简体中文"),
                                ("en-US", "English")
                            ],
                            selection: $appLanguage,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondaryText: secondaryText,
                            menuWidth: 180,
                            buttonWidth: 120
                        )
                    }
                    .zIndex(openDropdownID == "appLanguage" ? 100 : 0)
                }
            }
            .zIndex(openDropdownID == "appLanguage" ? 50 : 0)

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("行为", "Behaviour"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("执行延迟", "Execution delay"),
                            detail: t("设置每步操作后的等待时长", "Set the wait time after each action"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 8) {
                                if executionDelay == ExecutionDelayOption.custom.rawValue {
                                    HStack(spacing: 4) {
                                        TextField("1.5", text: $customDelaySeconds)
                                            .textFieldStyle(.plain)
                                            .multilineTextAlignment(.trailing)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(primaryText)
                                            .frame(width: 40)
                                        Text(t("秒", "s"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(secondaryText)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                }

                                CapsuleDropdown(
                                    id: "executionDelay",
                                    openID: $openDropdownID,
                                    options: ExecutionDelayOption.allCases.map { ($0.rawValue, $0.label(isEnglish: isEnglish)) },
                                    selection: $executionDelay,
                                    isDark: isDark,
                                    primaryText: primaryText,
                                    secondaryText: secondaryText,
                                    menuWidth: 148
                                )
                            }
                        }
                        .zIndex(openDropdownID == "executionDelay" ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("指针速度", "Pointer speed"),
                            detail: t("调整鼠标移动与打字节奏", "Adjust cursor glide and typing cadence"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "pointerSpeed",
                                openID: $openDropdownID,
                                options: PointerSpeedOption.allCases.map { ($0.rawValue, $0.label(isEnglish: isEnglish)) },
                                selection: $pointerSpeed,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 148
                            )
                        }
                        .zIndex(openDropdownID == "pointerSpeed" ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("显示桌面助手浮标", "Show the buddy"),
                            detail: t("在屏幕边缘显示助手状态浮标", "Show the assistant status indicator at the edge of the screen"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $showBuddy, accent: accentColor, isDark: isDark)
                        }

                        panelDivider

                        SettingsRow(
                            title: t("空闲时跟随光标", "Follow my cursor when idle"),
                            detail: t("助手待命时跟随鼠标位置", "Have the assistant follow the pointer while idle"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $followCursorWhenIdle, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex((openDropdownID == "executionDelay" || openDropdownID == "pointerSpeed") ? 50 : 0)

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("外观", "Appearance"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("颜色模式", "Color mode"),
                            detail: t("选择浅色、深色或跟随系统外观", "Choose light, dark, or system appearance"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 10) {
                                ColorModePreviewCard(mode: "system", isSelected: appearanceMode == "system", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "system" }
                                }
                                ColorModePreviewCard(mode: "light", isSelected: appearanceMode == "light", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "light" }
                                }
                                ColorModePreviewCard(mode: "dark", isSelected: appearanceMode == "dark", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "dark" }
                                }
                            }
                        }

                        panelDivider

                        SettingsRow(
                            title: t("强调色", "Accent color"),
                            detail: t("从调色盘选择颜色，或输入十六进制色值", "Choose a color or enter a hexadecimal color value"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentColorPickerControl(
                                id: "accentColor",
                                openID: $openDropdownID,
                                customHex: $customAccentHex,
                                defaultColor: defaultAccentColor,
                                defaultHex: isDark ? "#0A84FF" : "#007AFF",
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                pillSurface: pillSurface,
                                pillBorder: pillBorder
                            )
                        }
                        .zIndex(openDropdownID == "accentColor" ? 100 : 0)
                    }
                }
            }
            .zIndex(openDropdownID == "accentColor" ? 50 : 0)
        }
    }

    private var pillSurface: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)
    }
    private var pillBorder: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    private var panelDivider: some View {
        Rectangle()
            .fill(rowDividerColor)
            .frame(height: 1)
    }

    private var voicePage: some View {
        let deviceOptions: [(value: String, label: String)] =
            [("default", t("系统默认", "System default"))] + audioInputDevices
        let downloadedList = LocalSpeechModel.catalog.filter { downloadedSpeechModels.contains($0.id) }
        let localModelOptions: [(value: String, label: String)] =
            [("cloud", t("云端", "Cloud"))]
            + downloadedList.map { ($0.id, t("\($0.name)（本机）", "\($0.name) (On this Mac)")) }
        let modelSelectionBinding = Binding<String>(
            get: {
                if voiceRecognitionSource == "local",
                   !activeLocalSpeechModelID.isEmpty,
                   downloadedSpeechModels.contains(activeLocalSpeechModelID) {
                    return activeLocalSpeechModelID
                }
                return "cloud"
            },
            set: { newValue in
                withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                    if newValue == "cloud" {
                        voiceRecognitionSource = "cloud"
                    } else {
                        voiceRecognitionSource = "local"
                        activeLocalSpeechModelID = newValue
                    }
                }
            }
        )
        let isInputMenuOpen = openDropdownID == "voiceDevice" || openDropdownID == "voiceActiveModel"
        let isSpokenMenuOpen = openDropdownID == "spokenVoice"
        let availableSpokenVoices: [(value: String, label: String)] =
            [("default", t("系统默认", "System default"))]
            + LocalNeuralVoice.catalog
                .filter { downloadedNeuralVoices.contains($0.id) }
                .map { ($0.id, $0.name(isEnglish: isEnglish).components(separatedBy: " · ").first ?? $0.name(isEnglish: isEnglish)) }

        return VStack(alignment: .leading, spacing: 32) {
            // 1. Voice Input (Microphone + Language + Recognition Mode merged cleanly)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音输入", "Voice Input"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("麦克风", "Microphone"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "voiceDevice",
                                openID: $openDropdownID,
                                options: deviceOptions,
                                selection: $voiceInputDeviceID,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 236,
                                buttonWidth: 204
                            )
                        }
                        .zIndex(openDropdownID == "voiceDevice" ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("识别方式", "Recognition"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "voiceActiveModel",
                                openID: $openDropdownID,
                                options: localModelOptions,
                                selection: modelSelectionBinding,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 236,
                                buttonWidth: 204
                            )
                        }
                        .zIndex(openDropdownID == "voiceActiveModel" ? 100 : 0)
                        panelDivider

                        SettingsRow(
                            title: t("识别语言", "Recognition language"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "voiceLocale",
                                openID: $openDropdownID,
                                options: [
                                    ("auto", t("自动跟随系统", "System default")),
                                    ("zh-CN", "简体中文"),
                                    ("en-US", "English")
                                ],
                                selection: $agent.voiceLocaleIdentifier,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 236,
                                buttonWidth: 204
                            )
                        }
                        .zIndex(openDropdownID == "voiceLocale" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("实时语音交互", "Realtime voice interaction"),
                            detail: t("持续监听语音输入，无需使用快捷键，支持实时响应与中断", "Continuously listen for voice input without shortcuts; supports real-time interruption"),
                            primary: primaryText, secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $realtimeVoiceEnabled, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex(isInputMenuOpen ? 50 : 0)

            // 2. Local Models
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("本机语音模型", "Local Models"))
                if !speechModelError.isEmpty {
                    Text(speechModelError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.red.opacity(0.85))
                        .padding(.bottom, 8)
                }
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ForEach(Array(LocalSpeechModel.catalog.enumerated()), id: \.element.id) { index, model in
                            if index > 0 { panelDivider }
                            localSpeechModelRow(model)
                        }
                    }
                }
            }

            // 3. Spoken Replies (simplified: no Voice Engine row, Voice dropdown + 5-stop Rate slider + downloadable voice models list with per-model sample)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音朗读回复", "Spoken Replies"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("朗读回复", "Speak replies"),
                            detail: t("默认开启；执行每一步和完成时将进行语音播报", "On by default; speaks step-by-step progress and replies"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $speakReplies, accent: accentColor, isDark: isDark)
                        }
                        panelDivider
                        SettingsRow(
                            title: t("语音音色", "Voice"),
                            detail: t("选择系统音色或已下载的语音库音色", "Choose a system voice or a downloaded library voice"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "spokenVoice",
                                openID: $openDropdownID,
                                options: availableSpokenVoices,
                                selection: $spokenVoiceName,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 200,
                                buttonWidth: 152
                            )
                        }
                        .zIndex(openDropdownID == "spokenVoice" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("语速", "Rate"),
                            detail: t("设置语音回复的朗读速度", "Set the playback speed for spoken replies"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 10) {
                                Text(t("慢速", "Slow"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(sectionHeaderText)
                                    .frame(width: 30, alignment: .trailing)
                                SpeedSlider(value: $spokenRate, accent: accentColor, isDark: isDark)
                                    .frame(width: 140, height: 22)
                                Text(t("快速", "Fast"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(sectionHeaderText)
                                    .frame(width: 30, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .zIndex(isSpokenMenuOpen ? 50 : 0)

            // 4. Voice Library (unified flat divider rows)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音库", "Voice Library"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ForEach(Array(LocalNeuralVoice.catalog.enumerated()), id: \.element.id) { index, voice in
                            if index > 0 { panelDivider }
                            localNeuralVoiceRow(voice)
                        }
                    }
                }
            }
        }
    }

    private var downloadedNeuralVoices: Set<String> {
        Set(downloadedNeuralVoicesCSV.split(separator: ",").map(String.init))
    }

    private var inUseBadge: some View {
        let activeGreen: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 48/255, green: 209/255, blue: 88/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 36/255, green: 138/255, blue: 61/255, alpha: 1))
        return HStack(alignment: .center, spacing: 5) {
            Image(systemName: "circle.fill")
                .font(.system(size: 5.5))
                .foregroundStyle(activeGreen)
                .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
            Text(t("正在使用", "In use"))
                .font(.system(size: 12))
                .foregroundStyle(activeGreen)
                .lineLimit(1)
                .offset(y: -1)
        }
        .frame(height: 26, alignment: .center)
        .fixedSize()
        .transition(.opacity)
    }

    private func localNeuralVoiceRow(_ voice: LocalNeuralVoice) -> some View {
        let isDownloaded = downloadedNeuralVoices.contains(voice.id)
        let isActive = spokenVoiceName == voice.id
        let isPlaying = playingSampleVoiceID == voice.id
        let progress = neuralDownloadProgress[voice.id]
        let parts = voice.name(isEnglish: isEnglish).components(separatedBy: " · ")
        let displayTitle = parts.first ?? voice.name(isEnglish: isEnglish)
        let displayStyle = parts.count > 1 ? parts[1] : ""

        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(displayTitle)
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(voice.sizeText)
                        .font(.system(size: 11))
                        .foregroundStyle(secondaryText)

                    Button {
                        if isPlaying {
                            VoicePreviewPlayer.shared.stop()
                            playingSampleVoiceID = nil
                        } else {
                            playingSampleVoiceID = voice.id
                            VoicePreviewPlayer.shared.preview(
                                engine: "neural",
                                voiceKey: voice.id,
                                rateValue: spokenRate,
                                sampleText: voice.sample(isEnglish: isEnglish),
                                isEnglish: isEnglish
                            ) { speaking in
                                if !speaking && playingSampleVoiceID == voice.id {
                                    playingSampleVoiceID = nil
                                }
                            }
                        }
                    } label: {
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.wave.2")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isPlaying ? accentColor : secondaryText)
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isPlaying ? t("停止试听", "Stop sample") : t("试听样板", "Play sample"))
                }
                if !displayStyle.isEmpty {
                    Text(displayStyle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 10) {
                if let progress {
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(accentColor)
                            .frame(width: 52)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryText)
                            .frame(width: 32, alignment: .trailing)
                    }
                    .frame(width: 96, height: 28)
                } else if isDownloaded {
                    if isActive {
                        inUseBadge
                    }

                    Button {
                        deleteNeuralVoice(voice.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                            Text(t("删除", "Delete"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        startDownloadNeuralVoice(voice.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5))
                            Text(t("下载", "Download"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(primaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(height: 64)
    }

    private func startDownloadNeuralVoice(_ id: String) {
        var current = downloadedNeuralVoices
        current.insert(id)
        downloadedNeuralVoicesCSV = current.sorted().joined(separator: ",")
        spokenVoiceName = id
    }

    private func deleteNeuralVoice(_ id: String) {
        var current = downloadedNeuralVoices
        current.remove(id)
        downloadedNeuralVoicesCSV = current.sorted().joined(separator: ",")
        if spokenVoiceName == id {
            spokenVoiceName = "default"
        }
    }

    private var downloadedSpeechModels: Set<String> {
        Set(downloadedSpeechModelsCSV.split(separator: ",").map(String.init))
    }

    private func localSpeechModelRow(_ model: LocalSpeechModel) -> some View {
        let isDownloaded = downloadedSpeechModels.contains(model.id)
        let isActive = voiceRecognitionSource == "local" && activeLocalSpeechModelID == model.id
        let progress = downloadingProgress[model.id]

        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(model.name)
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(model.sizeText)
                        .font(.system(size: 11))
                        .foregroundStyle(secondaryText)
                }
                Text(smallCopy(model.desc(isEnglish: isEnglish)))
                    .font(.system(size: 11.5))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 10)

            HStack(spacing: 10) {
                if let progress {
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(accentColor)
                            .frame(width: 52)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryText)
                            .frame(width: 32, alignment: .trailing)
                    }
                    .frame(width: 96, height: 28)
                } else if isDownloaded {
                    if isActive {
                        inUseBadge
                    }

                    Button {
                        deleteLocalSpeechModel(model.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                            Text(t("删除", "Delete"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        startDownloadLocalSpeechModel(model.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5))
                            Text(t("下载", "Download"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(primaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(height: 64)
    }

    private func startDownloadLocalSpeechModel(_ id: String) {
        guard downloadingProgress[id] == nil else { return }
        speechModelError = ""
        downloadingProgress[id] = 0.02
        Task {
            do {
                try await LocalSpeechModelManager.download(id: id, onProgress: { progress in
                    Task { @MainActor in
                        self.downloadingProgress[id] = progress
                    }
                })
                await MainActor.run {
                    downloadingProgress.removeValue(forKey: id)
                    let installed = LocalSpeechModelManager.installedModelIDs()
                    downloadedSpeechModelsCSV = installed.sorted().joined(separator: ",")
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        voiceRecognitionSource = "local"
                        activeLocalSpeechModelID = id
                    }
                }
            } catch {
                await MainActor.run {
                    downloadingProgress.removeValue(forKey: id)
                    speechModelError = error.localizedDescription
                }
            }
        }
    }

    private func deleteLocalSpeechModel(_ id: String) {
        speechModelError = ""
        do {
            try LocalSpeechModelManager.delete(id: id)
        } catch {
            speechModelError = error.localizedDescription
        }
        let installed = LocalSpeechModelManager.installedModelIDs()
        downloadedSpeechModelsCSV = installed.sorted().joined(separator: ",")
        if activeLocalSpeechModelID == id {
            activeLocalSpeechModelID = installed.sorted().first ?? ""
            if activeLocalSpeechModelID.isEmpty { voiceRecognitionSource = "cloud" }
        }
    }

    private func refreshAudioInputDevices() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        audioInputDevices = discovery.devices.map { ($0.uniqueID, $0.localizedName) }
        if voiceInputDeviceID != "default", !audioInputDevices.contains(where: { $0.value == voiceInputDeviceID }) {
            voiceInputDeviceID = "default"
        }
    }

    private var modelPage: some View {
        let preset = ModelProviderPreset.find(modelProvider)
        let isCustomProvider = modelProvider == "custom"
        let providerOptions: [(value: String, label: String)] = ModelProviderPreset.catalog.map {
            ($0.id, $0.name(isEnglish: isEnglish))
        }
        let providerBinding = Binding<String>(
            get: { modelProvider },
            set: { newID in
                guard newID != modelProvider else { return }
                let oldID = modelProvider
                let defaults = UserDefaults.standard
                // Persist current provider's settings before switching
                defaults.set(agent.endpoint, forKey: "providerEndpoint_\(oldID)")
                defaults.set(agent.model, forKey: "providerModel_\(oldID)")
                Keychain.write(agent.apiKey, account: oldID)

                withAnimation(.easeInOut(duration: 0.16)) {
                    modelProvider = newID
                    connectionTestStatus = .idle
                    modelFetchStatus = .idle
                    let next = ModelProviderPreset.find(newID)
                    let savedEndpoint = defaults.string(forKey: "providerEndpoint_\(newID)")
                    let savedModel = defaults.string(forKey: "providerModel_\(newID)")
                    agent.endpoint = savedEndpoint ?? next.defaultEndpoint
                    agent.model = savedModel ?? (next.models.first ?? "")
                    suppressKeychainWrite = true
                    agent.apiKey = Keychain.read(account: newID) ?? ""
                    DispatchQueue.main.async { suppressKeychainWrite = false }
                }
            }
        )
        let availableCloudModels: [String] = {
            if let fetched = fetchedModelsByProvider[modelProvider], !fetched.isEmpty {
                return fetched
            }
            return preset.models
        }()
        let isPresetModel = availableCloudModels.contains(agent.model)
        let modelDropdownOptions: [(value: String, label: String)] =
            availableCloudModels.map { modelID in
                let label = modelProvider == "openrouter"
                    ? String(modelID.split(separator: "/").last ?? Substring(modelID))
                    : modelID
                return (modelID, label)
            } + [("__custom__", t("自定义", "Custom"))]
        let modelDropdownBinding = Binding<String>(
            get: { isPresetModel ? agent.model : "__custom__" },
            set: { newValue in
                connectionTestStatus = .idle
                if newValue == "__custom__" {
                    if isPresetModel { agent.model = "" }
                } else {
                    agent.model = newValue
                }
            }
        )
        let isProviderMenuOpen = openDropdownID == "modelProvider"
        let isModelMenuOpen = openDropdownID == "activeModel"
        let activeGreen: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 48/255, green: 209/255, blue: 88/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 36/255, green: 138/255, blue: 61/255, alpha: 1))
        let errorRed: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 255/255, green: 69/255, blue: 58/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 215/255, green: 0/255, blue: 21/255, alpha: 1))

        return VStack(alignment: .leading, spacing: 32) {
            // 1. Provider & Connection
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("服务商与连接", "Provider & Connection"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("服务商", "Provider"),
                            detail: t("选择云端服务商或兼容 OpenAI 的自定义接口", "Choose a cloud provider or a custom OpenAI-compatible endpoint"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "modelProvider",
                                openID: $openDropdownID,
                                options: providerOptions,
                                selection: providerBinding,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 224,
                                buttonWidth: 224
                            )
                        }
                        .zIndex(isProviderMenuOpen ? 100 : 0)

                        if isCustomProvider {
                            panelDivider

                            SettingsRow(
                                title: t("接口地址", "Endpoint URL"),
                                detail: t("输入兼容 API 的基础 URL", "Enter the base URL for the compatible API"),
                                primary: primaryText,
                                secondary: secondaryText
                            ) {
                                TextField("https://api.openai.com/v1", text: $agent.endpoint)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(primaryText)
                                    .padding(.horizontal, 10)
                                    .frame(width: 224, height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                    .onChange(of: agent.endpoint) { _, _ in
                                        connectionTestStatus = .idle
                                        modelFetchStatus = .idle
                                        fetchedModelsByProvider[modelProvider] = nil
                                    }
                            }
                        }

                        panelDivider

                        SettingsRow(
                            title: "API Key",
                            detail: t("API Key 加密保存在本机 macOS 钥匙串中", "API keys are stored in the local macOS Keychain"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 6) {
                                Group {
                                    if showAPIKey {
                                        TextField(t("粘贴 API Key", "Paste API Key"), text: $agent.apiKey)
                                    } else {
                                        SecureField(t("粘贴 API Key", "Paste API Key"), text: $agent.apiKey)
                                    }
                                }
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .foregroundStyle(primaryText)
                                .onChange(of: agent.apiKey) { _, _ in
                                    connectionTestStatus = .idle
                                    modelFetchStatus = .idle
                                }

                                Button {
                                    showAPIKey.toggle()
                                } label: {
                                    Image(systemName: showAPIKey ? "eye.slash" : "eye")
                                        .font(.system(size: 11))
                                        .foregroundStyle(secondaryText)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(showAPIKey ? t("隐藏密钥", "Hide key") : t("显示密钥", "Show key"))
                            }
                            .padding(.horizontal, 10)
                            .frame(width: 224, height: 28)
                            .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                        }

                        panelDivider

                        SettingsRow(
                            title: t("连通性测试", "Connection test"),
                            detail: t("测试当前服务配置是否可连接", "Test connectivity with the current service settings"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(alignment: .center, spacing: 10) {
                                switch connectionTestStatus {
                                case .idle:
                                    EmptyView()
                                case .testing:
                                    HStack(spacing: 5) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .scaleEffect(0.75)
                                        Text(t("测试中", "Testing"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(secondaryText)
                                            .offset(y: -0.5)
                                    }
                                    .frame(height: 26)
                                case .success(let ms):
                                    HStack(alignment: .center, spacing: 5) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5.5))
                                            .foregroundStyle(activeGreen)
                                            .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
                                        Text(t("已连通 · \(ms) ms", "Connected · \(ms) ms"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(activeGreen)
                                            .lineLimit(1)
                                            .offset(y: -1)
                                    }
                                    .frame(height: 26)
                                case .failure(let msg):
                                    HStack(alignment: .center, spacing: 5) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5.5))
                                            .foregroundStyle(errorRed)
                                        Text(msg)
                                            .font(.system(size: 12))
                                            .foregroundStyle(errorRed)
                                            .lineLimit(1)
                                            .offset(y: -1)
                                    }
                                    .frame(height: 26)
                                }

                                Button {
                                    testModelConnection()
                                } label: {
                                    Text(t("测试连接", "Test"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(primaryText)
                                        .padding(.horizontal, 4)
                                        .frame(height: 26)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(connectionTestStatus == .testing)
                                .opacity(connectionTestStatus == .testing ? 0.55 : 1.0)
                            }
                            .fixedSize()
                            .layoutPriority(1)
                        }
                    }
                }
            }
            .zIndex(isProviderMenuOpen ? 50 : 0)

            // 2. Model Configuration
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("模型配置", "Model"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("当前模型", "Active model"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(alignment: .center, spacing: 6) {
                                switch modelFetchStatus {
                                case .idle, .fetching:
                                    EmptyView()
                                case .success(let count):
                                    HStack(spacing: 4) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5))
                                            .foregroundStyle(activeGreen)
                                            .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
                                        Text(t("\(count) 个", "\(count)"))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(activeGreen)
                                            .lineLimit(1)
                                    }
                                    .padding(.trailing, 4)
                                    .frame(height: 28)
                                case .failure(let msg):
                                    HStack(spacing: 4) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5))
                                            .foregroundStyle(errorRed)
                                        Text(msg)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(errorRed)
                                            .lineLimit(1)
                                    }
                                    .padding(.trailing, 4)
                                    .frame(height: 28)
                                }

                                if availableCloudModels.isEmpty {
                                    TextField("gpt-4.1-mini", text: $agent.model)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(primaryText)
                                        .padding(.horizontal, 10)
                                        .frame(width: 176, height: 28)
                                        .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                } else {
                                    if !isPresetModel {
                                        TextField(t("输入模型 ID", "Model ID"), text: $agent.model)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(primaryText)
                                            .padding(.horizontal, 10)
                                            .frame(width: 132, height: 28)
                                            .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                    }
                                    CapsuleDropdown(
                                        id: "activeModel",
                                        openID: $openDropdownID,
                                        options: modelDropdownOptions,
                                        selection: modelDropdownBinding,
                                        isDark: isDark,
                                        primaryText: primaryText,
                                        secondaryText: secondaryText,
                                        menuWidth: 268,
                                        buttonWidth: isPresetModel ? 176 : 88
                                    )
                                }

                                ModelFetchButton(
                                    title: t("获取模型列表", "Fetch Models"),
                                    isFetching: modelFetchStatus == .fetching,
                                    isDark: isDark,
                                    primaryText: primaryText,
                                    secondaryText: secondaryText,
                                    action: { refreshProviderModels() }
                                )
                                .help(t("从当前服务商拉取可用模型列表", "Fetch available models from provider"))
                            }
                        }
                        .zIndex(isModelMenuOpen ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("截图清晰度", "Screenshot detail"),
                            detail: t("更高的图像细节有助于识别界面内容，但会增加 Token 用量", "Higher image detail can improve interface recognition and increase token usage"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentSegmentedControl(
                                options: [
                                    ("自动", t("自动", "Auto")),
                                    ("标准", t("标准", "Low")),
                                    ("高清", t("高清", "High"))
                                ],
                                selection: $visionDetail,
                                accent: accentColor,
                                isDark: isDark,
                                itemWidth: 58
                            )
                        }
                    }
                }
            }
            .zIndex(isModelMenuOpen ? 50 : 0)
        }
    }

    private func refreshProviderModels() {
        let preset = ModelProviderPreset.find(modelProvider)
        let key = agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.requiresKey && key.isEmpty {
            modelFetchStatus = .failure(t("缺少密钥", "Key required"))
            return
        }

        modelFetchStatus = .fetching
        let providerID = modelProvider
        let eng = isEnglish
        let config = ProviderConfig(
            providerID: providerID,
            endpoint: agent.endpoint,
            model: agent.model,
            apiKey: key,
            visionDetail: visionDetail,
            privateMode: false
        )

        Task {
            do {
                let provider = ProviderRegistry.resolve(for: providerID)
                let models = try await provider.fetchModels(config: config)
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                await MainActor.run {
                    fetchedModelsByProvider[providerID] = models
                    guard modelProvider == providerID else { return }
                    if agent.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let first = models.first {
                        agent.model = first
                    }
                    modelFetchStatus = .success(models.count)
                }
            } catch let err as ProviderError {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    modelFetchStatus = .failure(err.shortBadgeText(isEnglish: eng))
                }
            } catch {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    modelFetchStatus = .failure(eng ? "Failed" : "拉取失败")
                }
            }
        }
    }

    private func testModelConnection() {
        let preset = ModelProviderPreset.find(modelProvider)
        let key = agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.requiresKey && key.isEmpty {
            connectionTestStatus = .failure(t("缺少密钥", "Key required"))
            return
        }

        connectionTestStatus = .testing
        let providerID = modelProvider
        let eng = isEnglish
        let config = ProviderConfig(
            providerID: providerID,
            endpoint: agent.endpoint,
            model: agent.model,
            apiKey: key,
            visionDetail: visionDetail,
            privateMode: false
        )

        Task {
            do {
                let provider = ProviderRegistry.resolve(for: providerID)
                let result = try await provider.testConnection(config: config)
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .success(result.latencyMs)
                }
            } catch let err as ProviderError {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .failure(err.shortBadgeText(isEnglish: eng))
                }
            } catch {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .failure(eng ? "Failed" : "连接失败")
                }
            }
        }
    }

    private var safetyPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("操作安全", "Action Safety"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("高风险操作确认", "Confirm high-risk actions"),
                            detail: t("高风险操作需确认；普通操作直接执行", "Confirm high-risk actions; run ordinary actions immediately"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $confirmHighRiskActions, accent: accentColor, isDark: isDark)
                        }
                        panelDivider
                        SettingsRow(
                            title: t("确认等待时间", "Confirmation timeout"),
                            detail: t("仅适用于高风险操作；确认后立即执行，超时自动取消", "Applies only to high-risk actions; confirmation runs immediately, timeout cancels"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "confirmationTimeout",
                                openID: $openDropdownID,
                                options: (1...10).map { n in
                                    let unit = isEnglish ? (n == 1 ? "second" : "seconds") : "秒"
                                    return (String(n), "\(n) \(unit)")
                                },
                                selection: Binding(
                                    get: { String(highRiskCountdownSeconds) },
                                    set: { highRiskCountdownSeconds = Int($0) ?? 3 }
                                ),
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 140,
                                buttonWidth: 120,
                                visibleItemCount: 5
                            )
                        }
                        .zIndex(openDropdownID == "confirmationTimeout" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("移动指针时暂停", "Pause when pointer moves"),
                            detail: t("检测到鼠标移动时立即暂停助手并交还控制权", "Pause the assistant and yield control when mouse movement is detected"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $pauseWhenPointerMoves, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
        }
    }

    private var shortcutsPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("助手快捷键", "Assistant Shortcuts"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ShortcutSettingRow(
                            title: t("显示或隐藏悬浮窗", "Show or hide assistant"),
                            detail: t("在任意应用中显示或隐藏助手输入窗口", "Show or hide the assistant input window from any app"),
                            value: $assistantToggleShortcut,
                            otherValues: [assistantVoiceShortcut, assistantMicShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                        panelDivider
                        ShortcutSettingRow(
                            title: t("按住说话", "Push to Talk"),
                            detail: t("按住快捷键下达语音指令，松开后结束本次输入", "Hold the shortcut to give a voice command, release to finish input"),
                            value: $assistantVoiceShortcut,
                            otherValues: [assistantToggleShortcut, assistantMicShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                        panelDivider
                        ShortcutSettingRow(
                            title: t("语音输入开关", "Toggle voice input"),
                            detail: t("开启后持续接收语音输入，再次按下结束输入", "Enable ongoing voice input, press again to finish"),
                            value: $assistantMicShortcut,
                            otherValues: [assistantToggleShortcut, assistantVoiceShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                    }
                }
            }
            if !AssistantShortcuts.shared.registrationError.isEmpty {
                Text(AssistantShortcuts.shared.registrationError)
                    .font(.system(size: 11.5)).foregroundStyle(.red)
            }
        }
        .onChange(of: assistantToggleShortcut) { _, _ in AssistantShortcuts.shared.register() }
        .onChange(of: assistantVoiceShortcut) { _, _ in AssistantShortcuts.shared.register() }
        .onChange(of: assistantMicShortcut) { _, _ in AssistantShortcuts.shared.register() }
    }

    private var privacyPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("系统权限", "System Permissions"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        PermissionRow(
                            title: t("屏幕录制", "Screen Recording"),
                            detail: t("读取屏幕内容，为界面理解和操作定位提供依据", "Read screen content for interface understanding and action targeting"),
                            granted: hasScreenRecordingPermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            _ = CGRequestScreenCaptureAccess()
                            openPrivacy("Privacy_ScreenCapture")
                            refreshPermissionStates()
                        }
                        panelDivider
                        PermissionRow(
                            title: t("辅助功能", "Accessibility"),
                            detail: t("读取应用界面控件，并执行点击和文本输入", "Read interface controls and perform clicks and text entry"),
                            granted: hasAccessibilityPermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                            openPrivacy("Privacy_Accessibility")
                            refreshPermissionStates()
                        }
                        panelDivider
                        PermissionRow(
                            title: t("麦克风", "Microphone"),
                            detail: t("采集语音输入，用于接收语音指令", "Capture voice input to receive spoken commands"),
                            granted: hasMicrophonePermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                                AVCaptureDevice.requestAccess(for: .audio) { _ in
                                    DispatchQueue.main.async { refreshPermissionStates() }
                                }
                            } else {
                                openPrivacy("Privacy_Microphone")
                            }
                            refreshPermissionStates()
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("截图与隐私", "Capture Privacy"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("共享范围", "Sharing scope"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "sharedCaptureSource",
                                openID: $openDropdownID,
                                options: [("screen", t("整个屏幕", "Entire screen")), ("app", t("单个 App", "One app"))],
                                selection: $sharedCaptureSource,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 180,
                                buttonWidth: 140
                            )
                        }
                        .zIndex(openDropdownID == "sharedCaptureSource" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("App", "App"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "sharedCaptureApp",
                                openID: $openDropdownID,
                                options: (sharedCaptureApp.isEmpty || agent.targetApps.contains(where: { $0.id == sharedCaptureApp })
                                    ? [] : [(sharedCaptureApp, t("所选 App 未运行", "Selected app is not running"))])
                                    + agent.targetApps.map { ($0.id, $0.name) },
                                selection: $sharedCaptureApp,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 220,
                                buttonWidth: 180,
                                visibleItemCount: 5
                            )
                        }
                        .zIndex(openDropdownID == "sharedCaptureApp" ? 100 : 0)
                        panelDivider
                        sharingNote(t(
                            "生成操作方案时，任务指令、所选范围内的屏幕图像及目标应用的界面信息会发送至已配置的模型服务",
                            "When generating an action plan, task instructions, screen images within the selected scope and target-app interface information are sent to the configured model service"
                        ))
                        panelDivider
                        sharingNote(t(
                            "选择整个屏幕将采集屏幕内容，选择单个 App 仅采集该 App 的窗口内容",
                            "Selecting the entire screen captures screen content, selecting one app captures only that app’s windows"
                        ))
                        panelDivider
                        SettingsRow(
                            title: t("屏蔽敏感信息", "Mask sensitive info"),
                            detail: t("发送截图前自动遮挡密码输入框等敏感区域", "Mask password fields and sensitive areas before sending screenshots"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $maskSensitiveInfo, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex(["sharedCaptureSource", "sharedCaptureApp"].contains(openDropdownID ?? "") ? 100 : 0)
            .onAppear {
                agent.refreshApps()
                refreshPermissionStates()
                if sharedCaptureSource != "screen" && sharedCaptureSource != "app" {
                    sharedCaptureApp = sharedCaptureSource
                    sharedCaptureSource = "app"
                }
                if sharedCaptureApp.isEmpty { sharedCaptureApp = agent.targetBundleID }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshPermissionStates()
            }
            .onChange(of: openDropdownID) { _, value in
                if value == "sharedCaptureSource" || value == "sharedCaptureApp" { agent.refreshApps() }
            }

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("任务记忆", "Task Memory"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    SettingsRow(
                        title: t("短期与长期记忆", "Short- & Long-Term Memory"),
                        detail: t(
                            "已保存 \(agent.shortTermMemoryCount) 条短期任务、\(agent.longTermMemoryCount) 条长期偏好与经验（仅存本机）",
                            "Saved \(agent.shortTermMemoryCount) recent tasks and \(agent.longTermMemoryCount) preferences & lessons (local only)"
                        ),
                        primary: primaryText,
                        secondary: secondaryText
                    ) {
                        HStack(spacing: 8) {
                            Button {
                                showMemoryManager = true
                            } label: {
                                Text(t("管理", "Manage"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(primaryText)
                                    .frame(width: 60, height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button {
                                agent.openMemoryFolder()
                            } label: {
                                Text(t("打开目录", "Open Folder"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(primaryText)
                                    .frame(width: 78, height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button {
                                agent.clearAllMemory()
                            } label: {
                                Text(t("清空", "Clear"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(primaryText)
                                    .frame(width: 58, height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .sheet(isPresented: $showMemoryManager) {
                MemoryManagerSheet(
                    isDark: isDark,
                    isEnglish: isEnglish,
                    accentColor: accentColor,
                    onCompact: { agent.compactMemoryNow() }
                )
            }
        }
    }

    private func sharingNote(_ text: String) -> some View {
        Text(smallCopy(text))
            .font(.system(size: 11.5))
            .foregroundStyle(secondaryText)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
    }

    private var aboutPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                if let icon = Self.cachedAboutIcon {
                    Image(nsImage: icon)
                        .interpolation(.high)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: "macwindow")
                        .font(.system(size: 27))
                        .foregroundStyle(accentColor)
                        .frame(width: 38, height: 38)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenDive")
                        .font(.system(size: 14, weight: textWeight))
                        .foregroundStyle(primaryText)
                    Text(t("版本 \(Self.appVersionString)，原生 macOS 桌面助手", "Version \(Self.appVersionString), native macOS desktop assistant"))
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.035))
            )
        }
    }

    private func headerSubtitle(_ section: SettingsSection) -> String {
        switch section {
        case .general: t("设置应用语言及其他偏好", "Set app language and other preferences")
        case .voice: t("设置语音输入、识别语言和相关系统权限", "Configure voice input, recognition language, and required system permissions")
        case .model: t("配置用于屏幕理解和操作规划的模型服务", "Configure the model service for screen understanding and action planning")
        case .safety: t("配置桌面操作保护和风险确认策略", "Configure desktop action safeguards and risk confirmations")
        case .shortcuts: t("查看 OpenDive 的键盘快捷键", "View keyboard shortcuts for OpenDive")
        case .privacy: t("管理屏幕内容保护和本地凭据存储", "Manage screen-content privacy and local credential storage")
        case .about: ""
        }
    }

    private func footnote(_ text: String) -> some View {
        Label(smallCopy(text), systemImage: "info.circle").font(.caption).foregroundStyle(secondaryText)
    }

    private func refreshPermissionStates() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
        hasMicrophonePermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

