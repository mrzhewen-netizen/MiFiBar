import AppKit
import MiFiBarCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: MiFiViewModel
    @Environment(\.magpieTheme) private var theme

    // Custom Accent Inline Picker (avoids external NSColorPanel closing transient NSPopover)
    @State private var isCustomColorOpen: Bool = false
    @State private var customHexDraft: String = "#4F46E5"
    @State private var customHexError: String?

    // Local Quota & Calibration
    @State private var selectedQuotaCard: SimCardOption = .sim2
    @State private var quotaGBDraft: String = "0"
    @State private var resetDayDraft: String = "1"
    @State private var isCalibrateOpen: Bool = false
    @State private var calibrateGBDraft: String = ""
    @State private var isConfirmingResetZero: Bool = false

    // Connection & Keychain
    @State private var gatewayIPDraft: String = MiFiViewModel.defaultGatewayIP
    @State private var backendModeDraft: GatewayBackendMode = .auto
    @State private var openWrtHostDraft: String = ""
    @State private var openWrtUsernameDraft: String = "root"
    @State private var passwordDraft: String = ""
    @State private var isPasswordVisible: Bool = false
    @State private var isTestingConnection: Bool = false
    @State private var isConfirmingClearPassword: Bool = false

    private let inlinePaletteHexes: [String] = [
        "#6366F1", "#3B82F6", "#0EA5E9", "#06B6D4", "#10B981",
        "#84CC16", "#F59E0B", "#EF4444", "#EC4899", "#8B5CF6",
    ]

    private var appVersion: String {
        viewModel.currentAppVersion
    }

    var body: some View {
        let activeToast: String? = {
            guard let toast = viewModel.toastText, !toast.isEmpty else {
                return nil
            }
            return toast
        }()

        VStack(spacing: 0) {
            // Settings Header
            HStack {
                Button {
                    viewModel.isSettingsOpen = false
                } label: {
                    Text("‹ 返回")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.accent)
                        .padding(.vertical, 3)
                        .padding(.trailing, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MagpieButtonStyle())

                Spacer()

                Text("设置")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(theme.text)

                Spacer()

                Color.clear
                    .frame(width: 40, height: 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)
            }

            // Overlay thin ScrollView (0 layout width shift)
            MagpieScrollView {
                VStack(spacing: 11) {
                    appearanceAndAccentCard
                    localQuotaCard
                    connectionCard
                    systemPreferencesCard
                    appUpdateCard
                    firmwareInfoCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let toast = activeToast {
                    Text(toast)
                        .font(.system(size: 11.5))
                        .foregroundColor(theme.text)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(theme.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(theme.accentSoft)
                                )
                                .shadow(color: theme.pillShadow, radius: 6, x: 0, y: 2)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(theme.accentBorder, lineWidth: 1)
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.16), value: activeToast)

            // Settings Footer
            HStack {
                Text("MiFiBar v\(appVersion)")
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.muted)
                Spacer()
                QuitFooterButton(isPopoverOpen: viewModel.isPopoverOpen)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)
            }
        }
        .onAppear {
            syncInitialDrafts()
        }
        .onChange(of: viewModel.supportedCards) { newCards in
            if !newCards.contains(selectedQuotaCard) {
                let fallback = viewModel.preferredQuotaSim
                selectedQuotaCard = fallback
                loadQuotaFields(for: fallback)
            }
        }
    }

    // MARK: - 1. Appearance & Accent Card

    private var appearanceAndAccentCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("外观")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.text)
                Spacer()
                HStack(spacing: 2) {
                    appearanceButton(mode: .system, label: "跟随系统")
                    appearanceButton(mode: .light, label: "浅色")
                    appearanceButton(mode: .dark, label: "深色")
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.track)
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 9) {
                let activeAccentName = viewModel.customAccentHex != nil ? "自定义" : viewModel.presetAccent.displayName
                HStack(alignment: .firstTextBaseline) {
                    Text("强调色")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Text("\(activeAccentName) · \(theme.accentHex)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(theme.muted)
                        .lineLimit(1)
                }

                HStack(spacing: 0) {
                    ForEach(Array(PresetAccent.allCases.enumerated()), id: \.element) { idx, preset in
                        let swatchColor = preset.color(isDark: theme.isDark)
                        let isSelected = (viewModel.customAccentHex == nil && viewModel.presetAccent == preset)
                        if idx > 0 {
                            Spacer(minLength: 2)
                        }
                        Button {
                            isCustomColorOpen = false
                            customHexError = nil
                            viewModel.selectPresetAccent(preset)
                        } label: {
                            Circle()
                                .fill(swatchColor)
                                .frame(width: 17, height: 17)
                                .overlay(
                                    Circle()
                                        .strokeBorder(theme.card, lineWidth: isSelected ? 2 : 0)
                                        .frame(width: 21, height: 21)
                                )
                                .background(
                                    Circle()
                                        .strokeBorder(swatchColor, lineWidth: isSelected ? 1.8 : 0)
                                        .frame(width: 24, height: 24)
                                )
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(MagpieButtonStyle(pressScale: 0.92))
                        .help(preset.displayName)
                        .accessibilityLabel("强调色：\(preset.displayName)")
                    }

                    Spacer(minLength: 2)

                    // Inline Custom '+' Swatch
                    let customHex = viewModel.customAccentHex
                    let hasCustom = (customHex != nil)
                    let customBg = customHex.flatMap(Color.init(hexString:)) ?? theme.canvas
                    let customPlusColor = customHex.map(MagpieTheme.onColor(forHex:)) ?? theme.muted
                    Button {
                        customHexDraft = customHex ?? theme.accentHex
                        customHexError = nil
                        isCustomColorOpen.toggle()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(customBg)
                                .frame(width: 17, height: 17)
                                .overlay(
                                    Circle()
                                        .strokeBorder(theme.border, lineWidth: 1)
                                )
                            Text("+")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(customPlusColor)
                                .offset(y: -0.5)
                        }
                        .background(
                            Circle()
                                .strokeBorder(customBg, lineWidth: hasCustom ? 1.8 : 0)
                                .overlay(
                                    Circle()
                                        .strokeBorder(hasCustom ? theme.border.opacity(0.6) : Color.clear, lineWidth: 0.75)
                                )
                                .frame(width: 24, height: 24)
                        )
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                    }
                    .buttonStyle(MagpieButtonStyle(pressScale: 0.92))
                    .help("自定义强调色")
                    .accessibilityLabel("自定义强调色")
                }

                if isCustomColorOpen {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            ForEach(inlinePaletteHexes, id: \.self) { hex in
                                let col = Color(hexString: hex) ?? theme.accent
                                Button {
                                    customHexDraft = hex
                                    customHexError = nil
                                    viewModel.selectCustomAccent(hex: hex)
                                } label: {
                                    Circle()
                                        .fill(col)
                                        .frame(width: 15, height: 15)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    Color.normalizedHex(customHexDraft) == hex ? theme.text : Color.clear,
                                                    lineWidth: 1.5
                                                )
                                                .frame(width: 19, height: 19)
                                        )
                                        .frame(width: 20, height: 20)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(MagpieButtonStyle(pressScale: 0.92))
                                .accessibilityLabel("预设色值 \(hex)")
                            }
                        }

                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(hexString: customHexDraft) ?? theme.accent)
                                .frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(theme.border, lineWidth: 1))

                            MagpieInputBox(cornerRadius: 6) {
                                AsciiInputField(
                                    text: $customHexDraft,
                                    placeholder: "#4F46E5",
                                    isSecure: false,
                                    isMonospaced: true,
                                    horizontalInset: 8,
                                    verticalInset: 4,
                                    onSubmit: submitCustomHex
                                )
                            }

                            MagpieHoverFillButton(kind: .primary(cornerRadius: 6)) {
                                submitCustomHex()
                            } label: { _ in
                                Text("应用")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(theme.onAccent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4.5)
                            }
                        }

                        if let customHexError {
                            Text(customHexError)
                                .font(.system(size: 11))
                                .foregroundColor(theme.red)
                        }
                    }
                    .padding(9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(theme.canvas)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.hairline, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .magpieCard(cornerRadius: 12)
    }

    private func appearanceButton(mode: AppAppearance, label: String) -> some View {
        let isActive = viewModel.appearance == mode
        return Button {
            viewModel.setAppearance(mode)
        } label: {
            Text(label)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                .foregroundColor(isActive ? theme.text : theme.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? theme.card : Color.clear)
                        .shadow(color: isActive ? theme.pillShadow : .clear, radius: 1.5, x: 0, y: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(MagpieButtonStyle(pressScale: 0.98))
    }

    // MARK: - 2. Local Quota & Per-SIM Ledger Card (Works Offline)

    private func isLocalQuotaDirty(against summary: SimTrafficSummary) -> Bool {
        let trimmedQuota = quotaGBDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftQuota: Double? = trimmedQuota.isEmpty ? 0 : Double(trimmedQuota)
        let trimmedDay = resetDayDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftDay: Int? = trimmedDay.isEmpty ? 1 : Int(trimmedDay)
        guard let q = draftQuota, q.isFinite, q >= 0, q <= 999_999,
              let d = draftDay, (1...28).contains(d) else {
            return true
        }
        return abs(q - summary.quotaGB) >= 0.005 || d != summary.resetDay
    }

    private var localQuotaCard: some View {
        let scheme = viewModel.currentSimSlotScheme
        let cards = viewModel.supportedCards
        let summary = viewModel.trafficSummary(for: selectedQuotaCard)
        let isQuotaDirty = isLocalQuotaDirty(against: summary)

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(cards.count > 1 ? "本地套餐与流量（按卡独立保存）" : "本地套餐与流量")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.text)
                Spacer()
                Text(String(format: "已用 %.2f GB", summary.usedGB))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundColor(theme.muted)
            }

            if cards.count > 1 {
                // Offline-capable SIM selector strip matching this device's supported slots
                HStack(spacing: 2) {
                    ForEach(cards) { card in
                        let isSelected = (selectedQuotaCard == card)
                        let cardHasGap = viewModel.trafficSummary(for: card).hasPossibleGap
                        Button {
                            selectedQuotaCard = card
                            loadQuotaFields(for: card)
                        } label: {
                            HStack(spacing: 3) {
                                Text(card.shortTitle(for: scheme))
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                    .foregroundColor(isSelected ? theme.text : theme.muted)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                if cardHasGap {
                                    Circle()
                                        .fill(theme.orange)
                                        .frame(width: 5, height: 5)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 2)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? theme.card : Color.clear)
                                    .shadow(color: isSelected ? theme.pillShadow : .clear, radius: 1, x: 0, y: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(MagpieButtonStyle(pressScale: 0.98))
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.track)
                )
            }

            if summary.hasPossibleGap {
                HStack(alignment: .center, spacing: 6) {
                    Circle()
                        .fill(theme.orange)
                        .frame(width: 5.5, height: 5.5)
                    Text(summary.gapNoticeText(now: viewModel.currentNow))
                        .font(.system(size: 11))
                        .foregroundColor(theme.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        viewModel.dismissTrafficGapWarning(for: selectedQuotaCard)
                    } label: {
                        Text("忽略")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(theme.orange)
                            .underline()
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(MagpieButtonStyle(pressScale: 0.96))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.orange.opacity(theme.isDark ? 0.13 : 0.09))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.orange.opacity(theme.isDark ? 0.32 : 0.26), lineWidth: 1)
                )
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("月套餐总额 (GB)")
                        .font(.system(size: 11.5))
                        .foregroundColor(theme.muted)
                    MagpieInputBox(cornerRadius: 8) {
                        AsciiInputField(
                            text: $quotaGBDraft,
                            placeholder: "0 为不限",
                            isSecure: false,
                            isMonospaced: true,
                            horizontalInset: 9,
                            verticalInset: 6,
                            onSubmit: submitSaveLocalQuota
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("每月清零日 (1~28)")
                        .font(.system(size: 11.5))
                        .foregroundColor(theme.muted)
                    MagpieInputBox(cornerRadius: 8) {
                        AsciiInputField(
                            text: $resetDayDraft,
                            placeholder: "默认 1 (1~28)",
                            isSecure: false,
                            isMonospaced: true,
                            horizontalInset: 9,
                            verticalInset: 6,
                            onSubmit: submitSaveLocalQuota
                        )
                    }
                }
            }

            HStack(spacing: 8) {
                if isQuotaDirty {
                    MagpieHoverFillButton(kind: .primary(cornerRadius: 8)) {
                        submitSaveLocalQuota()
                    } label: { _ in
                        Text("保存套餐更改")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                } else {
                    MagpieHoverFillButton(kind: .canvas(cornerRadius: 8)) {
                        submitSaveLocalQuota()
                    } label: { isHovered in
                        Text("已同步本地套餐")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(isHovered ? theme.text : theme.muted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                }

                MagpieHoverFillButton(kind: .card(cornerRadius: 8)) {
                    isConfirmingResetZero = false
                    calibrateGBDraft = String(format: "%.2f", summary.usedGB)
                    isCalibrateOpen.toggle()
                } label: { _ in
                    Text(isCalibrateOpen ? "收起校准" : "校准/归零")
                        .font(.system(size: 12))
                        .foregroundColor(theme.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
            }

            if isCalibrateOpen {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        MagpieInputBox(cornerRadius: 6) {
                            AsciiInputField(
                                text: $calibrateGBDraft,
                                placeholder: "校准\(summary.cycleUsedLabel) (GB)",
                                isSecure: false,
                                isMonospaced: true,
                                horizontalInset: 8,
                                verticalInset: 5,
                                onSubmit: submitCalibrateUsage
                            )
                        }

                        MagpieHoverFillButton(kind: .primary(cornerRadius: 6)) {
                            submitCalibrateUsage()
                        } label: { _ in
                            Text("确认校准")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(theme.onAccent)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                        }

                        if isConfirmingResetZero {
                            MagpieHoverFillButton(kind: .dangerSolid(cornerRadius: 6)) {
                                viewModel.resetLocalUsage(for: selectedQuotaCard)
                                calibrateGBDraft = "0.00"
                                isConfirmingResetZero = false
                                isCalibrateOpen = false
                            } label: { _ in
                                Text("确认归零")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                            }
                        } else {
                            MagpieHoverFillButton(kind: .dangerSoft(cornerRadius: 6)) {
                                isConfirmingResetZero = true
                            } label: { _ in
                                Text("归零")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(theme.red)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                            }
                        }
                    }

                    Text("按运营商 1 GB = 1024 MB 换算，仅修改本地统计，不影响网页后台。")
                        .font(.system(size: 11))
                        .foregroundColor(theme.muted)
                }
                .padding(9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.canvas)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.hairline, lineWidth: 1)
                )
            }
        }
        .padding(14)
        .magpieCard(cornerRadius: 12)
    }

    // MARK: - 3. Device Connection & Keychain Card

    private var connectionCard: some View {
        let trimmedIP = gatewayIPDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSavedForDraftIP = viewModel.hasSavedPassword(for: trimmedIP)
        let passwordPlaceholder = hasSavedForDraftIP
            ? "已保存密码（留空则沿用已存钥匙串密码）"
            : "输入路由器后台管理密码"

        return VStack(alignment: .leading, spacing: 8) {
            Text("设备连接")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(theme.text)

            VStack(alignment: .leading, spacing: 4) {
                Text("设备后端（自动 = 原厂优先，识别到 OpenWrt 时自动切换）")
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.muted)
                Picker("设备后端", selection: $backendModeDraft) {
                    ForEach(GatewayBackendMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if backendModeDraft != .stock {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("OpenWrt 地址（留空 = 网关 IP）")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.muted)
                        MagpieInputBox(cornerRadius: 8) {
                            AsciiInputField(
                                text: $openWrtHostDraft,
                                placeholder: "192.168.77.1",
                                isSecure: false,
                                isMonospaced: true,
                                horizontalInset: 9,
                                verticalInset: 6
                            )
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("OpenWrt 用户名")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.muted)
                        MagpieInputBox(cornerRadius: 8) {
                            AsciiInputField(
                                text: $openWrtUsernameDraft,
                                placeholder: "root",
                                isSecure: false,
                                isMonospaced: true,
                                horizontalInset: 9,
                                verticalInset: 6
                            )
                        }
                    }
                    .frame(width: 110)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("局域网网关 IP（仅限私有网段）")
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.muted)
                MagpieInputBox(cornerRadius: 8) {
                    AsciiInputField(
                        text: $gatewayIPDraft,
                        placeholder: MiFiViewModel.defaultGatewayIP,
                        isSecure: false,
                        isMonospaced: true,
                        horizontalInset: 9,
                        verticalInset: 6,
                        onSubmit: {
                            if !isTestingConnection && !viewModel.isWriteLocked {
                                submitSaveAndTestConnection()
                            }
                        }
                    )
                    .onChange(of: gatewayIPDraft) { newIP in
                        let normalized = newIP.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !viewModel.hasSavedPassword(for: normalized) {
                            // Never leave clear-password confirmation open for an IP without a saved password
                            isConfirmingClearPassword = false
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(
                    viewModel.snapshot?.requiresAuthForRead == true
                        ? "后台管理密码（存系统钥匙串，读取状态与写操作均需使用）"
                        : "后台管理密码（存系统钥匙串，仅写操作时使用）"
                )
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.muted)
                MagpieInputBox(cornerRadius: 8) {
                    HStack(spacing: 4) {
                        AsciiInputField(
                            text: $passwordDraft,
                            placeholder: passwordPlaceholder,
                            isSecure: !isPasswordVisible,
                            isMonospaced: isPasswordVisible,
                            leadingInset: 9,
                            trailingInset: 0,
                            verticalInset: 6,
                            onSubmit: {
                                if !isTestingConnection && !viewModel.isWriteLocked {
                                    submitSaveAndTestConnection()
                                }
                            }
                        )
                        .onChange(of: passwordDraft) { _ in
                            if viewModel.connectionFeedbackIsError,
                               viewModel.connectionFeedbackText?.contains("该密码刚才验证未通过") == true {
                                viewModel.clearConnectionFeedback()
                            }
                        }

                        Button {
                            isPasswordVisible.toggle()
                        } label: {
                            Image(systemName: isPasswordVisible ? "eye.slash" : "eye")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(theme.muted)
                                .frame(width: 28, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 3)
                        .help(isPasswordVisible ? "隐藏密码" : "显示密码")
                        .accessibilityLabel(isPasswordVisible ? "隐藏密码" : "显示密码")
                    }
                }
            }

            if viewModel.snapshot?.writeSupportTier == .unverifiedReadOnly || viewModel.allowUnverifiedZteWrites {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("允许未认证中兴机型执行写操作（实验性）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(theme.text)
                        Text("开启后尝试使用标准 AD 签名执行切卡、短信与设备管理")
                            .font(.system(size: 10.5))
                            .foregroundColor(theme.muted)
                    }
                    Spacer(minLength: 4)
                    Toggle(
                        "允许未认证中兴机型执行写操作（实验性）",
                        isOn: Binding(
                            get: { viewModel.allowUnverifiedZteWrites },
                            set: { viewModel.setAllowUnverifiedZteWrites($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.accent)
                    .accessibilityLabel("允许未认证中兴机型执行写操作（实验性）")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.canvas)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.hairline, lineWidth: 1)
                )
            }

            if let msg = viewModel.connectionFeedbackText, !msg.isEmpty {
                let isErr = viewModel.connectionFeedbackIsError
                let tintColor = isErr ? theme.red : theme.green
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: isErr ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(tintColor)
                        .padding(.top, 1)
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundColor(isErr ? tintColor : theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(tintColor.opacity(0.11))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(tintColor.opacity(0.32), lineWidth: 1)
                )
            }

            HStack {
                if isConfirmingClearPassword {
                    HStack(spacing: 5) {
                        MagpieHoverFillButton(kind: .ghost(cornerRadius: 6)) {
                            isConfirmingClearPassword = false
                        } label: { isHovered in
                            Text("取消")
                                .font(.system(size: 11.5))
                                .foregroundColor(isHovered ? theme.text : theme.muted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }

                        MagpieHoverFillButton(kind: .ghostDanger(cornerRadius: 6)) {
                            viewModel.clearSavedPassword(for: trimmedIP)
                            passwordDraft = ""
                            isConfirmingClearPassword = false
                        } label: { _ in
                            Text("确认清除")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(theme.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                        .disabled(viewModel.isWriteLocked)
                        .opacity(viewModel.isWriteLocked ? 0.45 : 1.0)
                    }
                } else {
                    MagpieHoverFillButton(kind: .ghostDanger(cornerRadius: 6)) {
                        isConfirmingClearPassword = true
                    } label: { _ in
                        Text("清除密码")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.red)
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                    }
                    .disabled(!hasSavedForDraftIP || viewModel.isWriteLocked)
                    .opacity((hasSavedForDraftIP && !viewModel.isWriteLocked) ? 1.0 : 0.45)
                }

                Spacer()

                MagpieHoverFillButton(kind: .primary(cornerRadius: 8)) {
                    submitSaveAndTestConnection()
                } label: { _ in
                    Text(isTestingConnection ? "验证中…" : "保存并测试")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                }
                .disabled(isTestingConnection || viewModel.isWriteLocked)
                .opacity((isTestingConnection || viewModel.isWriteLocked) ? 0.6 : 1.0)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .magpieCard(cornerRadius: 12)
    }

    // MARK: - 4. System & Auto-Hide Preferences Card

    private var systemPreferencesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("登录时自动启动")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Toggle(
                        "登录时自动启动",
                        isOn: Binding(
                            get: { viewModel.launchAtLogin },
                            set: { _ = viewModel.setLaunchAtLogin($0) }
                        )
                    )
                    .id(viewModel.launchAtLoginSyncRevision)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.accent)
                    .accessibilityLabel("登录时自动启动")
                }

                if viewModel.needsLoginItemApproval {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(theme.orange)

                        Text("系统已拦截后台启动，请在登录项中允许 MiFiBar")
                            .font(.system(size: 11))
                            .foregroundColor(theme.text)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 4)

                        Button {
                            viewModel.openLoginItemsSystemSettings()
                        } label: {
                            Text("打开设置 ›")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(theme.accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.dismissLoginItemApprovalBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(theme.muted)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("关闭提示")
                        .accessibilityLabel("关闭提示")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(theme.orange.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.orange.opacity(0.32), lineWidth: 1)
                    )
                }
            }

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("自动隐藏图标")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Toggle(
                        "自动隐藏图标",
                        isOn: Binding(
                            get: { viewModel.autoHideWhenDisconnected },
                            set: { viewModel.setAutoHide($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.accent)
                    .accessibilityLabel("自动隐藏图标")
                }

                Text("当连接上随身 WiFi 设备时自动显示，断开后自动隐藏")
                    .font(.system(size: 11))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .magpieCard(cornerRadius: 12)
    }

    // MARK: - 5. In-App Software Update Card

    @ViewBuilder
    private var appUpdateCard: some View {
        let state = viewModel.updateState
        let canReplaceInPlace = viewModel.canPerformInPlaceUpdate

        VStack(alignment: .leading, spacing: 9) {
            switch state {
            case .idle:
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("软件更新")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.text)
                        Text("当前版本 v\(appVersion)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundColor(theme.muted)
                    }
                    Spacer()
                    MagpieHoverFillButton(kind: .card(cornerRadius: 8)) {
                        Task { await viewModel.checkForUpdates() }
                    } label: { _ in
                        Text("检查更新")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                }

            case .checking:
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("软件更新")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.text)
                        Text("正在检查新版本…")
                            .font(.system(size: 11))
                            .foregroundColor(theme.muted)
                    }
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                }

            case .upToDate(let checkedVer):
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("软件更新")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.text)
                        Text("已是最新版本 (v\(checkedVer))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundColor(theme.green)
                    }
                    Spacer()
                    MagpieHoverFillButton(kind: .card(cornerRadius: 8)) {
                        Task { await viewModel.checkForUpdates() }
                    } label: { _ in
                        Text("重新检查")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                }

            case .available(let release):
                HStack(spacing: 6) {
                    Text("发现新版本 v\(release.version)")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(theme.accent)

                    if release.isPrerelease {
                        Text("预览版")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(theme.orange)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule()
                                    .fill(theme.orange.opacity(theme.isDark ? 0.18 : 0.12))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(theme.orange.opacity(0.32), lineWidth: 0.75)
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 2) {
                        MagpieHoverFillButton(kind: .ghost(cornerRadius: 6)) {
                            Task { await viewModel.checkForUpdates() }
                        } label: { isHovered in
                            Text("重新检查")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(isHovered ? theme.text : theme.muted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        MagpieHoverFillButton(kind: .ghost(cornerRadius: 6)) {
                            viewModel.openUpdateReleasePage(release.htmlURL)
                        } label: { isHovered in
                            Text("发布页 ›")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(isHovered ? theme.text : theme.muted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }

                if !release.releaseNotes.isEmpty {
                    MagpieReleaseNotesBox(text: release.releaseNotes, maxHeight: 124)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(theme.canvas)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(theme.hairline, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if canReplaceInPlace {
                    MagpieHoverFillButton(kind: .primary(cornerRadius: 8)) {
                        Task { await viewModel.installAvailableUpdate() }
                    } label: { _ in
                        Text("立即更新并重启")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .disabled(viewModel.isWriteLocked)
                    .opacity(viewModel.isWriteLocked ? 0.5 : 1.0)
                    .help(viewModel.isWriteLocked ? "正在执行随身 Wi-Fi 操作，请稍候" : "下载校验新版并自动替换重启")
                } else {
                    Text("当前未在「应用程序」可写目录运行，请前往下载页手动覆盖，或移入应用程序文件夹后再试。")
                        .font(.system(size: 11))
                        .foregroundColor(theme.orange)
                        .fixedSize(horizontal: false, vertical: true)

                    MagpieHoverFillButton(kind: .primary(cornerRadius: 8)) {
                        viewModel.openUpdateReleasePage(release.htmlURL)
                    } label: { _ in
                        Text("前往下载页")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(theme.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                }

            case .downloading(let release, let progress):
                HStack {
                    Text("正在下载 v\(release.version)…")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(theme.text)
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(theme.accent)
                }

                GeometryReader { geo in
                    let clamped = min(1.0, max(0.04, progress))
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(theme.track)
                            .frame(height: 6)
                        Capsule()
                            .fill(theme.accent)
                            .frame(width: geo.size.width * clamped, height: 6)
                    }
                }
                .frame(height: 6)

                HStack {
                    Spacer()
                    MagpieHoverFillButton(kind: .card(cornerRadius: 6)) {
                        viewModel.cancelUpdateDownload()
                    } label: { _ in
                        Text("取消下载")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                    }
                }

            case .verifying(let release):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在校验 v\(release.version) 完整性与签名…")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundColor(theme.text)
                    Spacer()
                }

            case .installing(let release):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在替换 v\(release.version) 并重启…")
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundColor(theme.text)
                    Spacer()
                }

            case .failed(let message, let fallbackRelease):
                HStack {
                    Text("软件更新")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    if let rel = fallbackRelease {
                        Text("目标 v\(rel.version)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundColor(theme.muted)
                    }
                }

                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(theme.orange.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.orange.opacity(0.32), lineWidth: 1)
                    )

                HStack(spacing: 8) {
                    if fallbackRelease != nil && canReplaceInPlace {
                        MagpieHoverFillButton(kind: .primary(cornerRadius: 7)) {
                            Task { await viewModel.installAvailableUpdate() }
                        } label: { _ in
                            Text("重试更新")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(theme.onAccent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                        }
                        .disabled(viewModel.isWriteLocked)
                        .opacity(viewModel.isWriteLocked ? 0.5 : 1.0)
                    }

                    MagpieHoverFillButton(kind: .card(cornerRadius: 7)) {
                        Task { await viewModel.checkForUpdates() }
                    } label: { _ in
                        Text(fallbackRelease == nil ? "重试检查" : "重新检查")
                            .font(.system(size: 11.5, weight: fallbackRelease == nil ? .medium : .regular))
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                    }

                    MagpieHoverFillButton(kind: .card(cornerRadius: 7)) {
                        viewModel.openUpdateReleasePage(fallbackRelease?.htmlURL)
                    } label: { _ in
                        Text("浏览器下载")
                            .font(.system(size: 11.5))
                            .foregroundColor(theme.text)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                    }
                }
            }

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("自动检查更新")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Toggle(
                        "自动检查更新",
                        isOn: Binding(
                            get: { viewModel.autoCheckUpdates },
                            set: { viewModel.setAutoCheckUpdates($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.accent)
                    .accessibilityLabel("自动检查更新")
                }

                Text("开启后在每次启动应用时及每 24 小时静默检查新版本")
                    .font(.system(size: 11))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("接收预览版更新")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.text)
                    Spacer()
                    Toggle(
                        "接收预览版更新",
                        isOn: Binding(
                            get: { viewModel.includePrereleaseUpdates },
                            set: { viewModel.setIncludePrereleaseUpdates($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(theme.accent)
                    .accessibilityLabel("接收预览版更新")
                }

                Text("开启后可提前接收新功能与新机型适配的预发布版本")
                    .font(.system(size: 11))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .magpieCard(cornerRadius: 12)
    }

    // MARK: - 6. Device Model, Firmware & Open-Source Repository Card

    private var firmwareInfoCard: some View {
        let displayInfo: String = {
            guard let snap = viewModel.snapshot else {
                return "未连接"
            }
            let model = !snap.modelName.isEmpty ? snap.modelName : snap.deviceDisplayName
            let fw = snap.firmwareVersion
            if model.isEmpty && fw.isEmpty {
                return "未连接"
            }
            if fw.isEmpty { return model }
            if model.isEmpty { return fw }
            return "\(model) · \(fw)"
        }()

        let adaptationStatus: (dotColor: Color, textColor: Color, text: String) = {
            guard let snap = viewModel.snapshot else {
                return (theme.subtle, theme.muted, "待连接识别")
            }
            if snap.isLockedAwaitingReadPassword {
                let name = snap.deviceDisplayName.isEmpty ? "中兴设备" : snap.deviceDisplayName
                return (theme.orange, theme.orange, "\(name) · 待解锁")
            }
            if snap.writeSupportTier == .unverifiedReadOnly {
                let modeLabel = viewModel.allowUnverifiedZteWrites ? "通用模式 · 实验写" : "通用模式 · 只读"
                return (theme.orange, viewModel.isOnline ? theme.orange : theme.muted, modeLabel)
            }
            let familyLabel = snap.deviceDisplayName.isEmpty ? "中兴设备" : snap.deviceDisplayName
            let dotCol = viewModel.isOnline ? theme.green : theme.subtle
            return (dotCol, theme.muted, "\(familyLabel) · 已认证")
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("型号 / 固件")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 6)

                Text(displayInfo)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(theme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                Text("适配状态")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                HStack(spacing: 4.5) {
                    Circle()
                        .fill(adaptationStatus.dotColor)
                        .frame(width: 6, height: 6)

                    Text(adaptationStatus.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(adaptationStatus.textColor)
                        .lineLimit(1)
                }

                MagpieHoverFillButton(kind: .canvas(cornerRadius: 6)) {
                    Task {
                        await viewModel.copyDiagnosticSnapshot()
                    }
                } label: { isHovered in
                    Text(viewModel.isExportingDiagnostic ? "读取中…" : "复制快照")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(isHovered ? theme.accent : theme.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .contentShape(Rectangle())
                }
                .disabled(!viewModel.isOnTargetNetwork || viewModel.isExportingDiagnostic)
                .opacity((viewModel.isOnTargetNetwork && !viewModel.isExportingDiagnostic) ? 1.0 : 0.45)
                .help("复制已递归脱敏的设备 JSON 快照到剪贴板，便于排查或反馈新机型适配")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8.5)

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                Text("问题反馈")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                Text(MiFiViewModel.feedbackEmail)
                    .font(.system(size: 11.5))
                    .foregroundColor(theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)

                MagpieHoverFillButton(kind: .canvas(cornerRadius: 6)) {
                    viewModel.copyFeedbackEmail()
                } label: { isHovered in
                    Text("复制邮箱")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(isHovered ? theme.accent : theme.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .contentShape(Rectangle())
                }
                .help("复制反馈邮箱，反馈问题或新机型适配建议时可附带上方脱敏快照")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8.5)

            Rectangle()
                .fill(theme.hairline)
                .frame(height: 1)

            HStack(spacing: 6) {
                Text("开源仓库")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                Spacer()

                MagpieHoverFillButton(kind: .canvas(cornerRadius: 6)) {
                    viewModel.openExternalURL(MiFiViewModel.cnbRepositoryURL)
                } label: { isHovered in
                    Text("CNB 镜像 ↗")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(isHovered ? theme.accent : theme.text)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                }
                .help("打开腾讯云 CNB 国内镜像仓库")

                MagpieHoverFillButton(kind: .canvas(cornerRadius: 6)) {
                    viewModel.openExternalURL(MiFiViewModel.githubRepositoryURL)
                } label: { isHovered in
                    Text("GitHub ↗")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(isHovered ? theme.accent : theme.text)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                }
                .help("打开 GitHub 开源主仓库")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8.5)
        }
        .magpieCard(cornerRadius: 12)
    }

    // MARK: - Helpers

    private func syncInitialDrafts() {
        viewModel.syncLaunchAtLoginFromSystem()
        gatewayIPDraft = viewModel.gatewayIP
        backendModeDraft = viewModel.gatewayBackendMode
        openWrtHostDraft = viewModel.openWrtHost
        openWrtUsernameDraft = viewModel.openWrtUsername
        passwordDraft = ""
        isPasswordVisible = false
        isConfirmingClearPassword = false
        viewModel.clearConnectionFeedback()
        if let pendingCard = viewModel.consumePendingCalibrationCard() {
            selectedQuotaCard = pendingCard
            loadQuotaFields(for: pendingCard)
            let summary = viewModel.trafficSummary(for: pendingCard)
            calibrateGBDraft = String(format: "%.2f", summary.usedGB)
            isCalibrateOpen = true
        } else {
            selectedQuotaCard = viewModel.preferredQuotaSim
            loadQuotaFields(for: selectedQuotaCard)
        }
        customHexDraft = viewModel.customAccentHex ?? theme.accentHex
    }

    private func loadQuotaFields(for card: SimCardOption) {
        let summary = viewModel.trafficSummary(for: card)
        if abs(summary.quotaGB.rounded() - summary.quotaGB) < 0.001 {
            quotaGBDraft = String(format: "%.0f", summary.quotaGB)
        } else {
            quotaGBDraft = String(format: "%.1f", summary.quotaGB)
        }
        resetDayDraft = "\(summary.resetDay)"
        isCalibrateOpen = false
        isConfirmingResetZero = false
    }

    private func submitCustomHex() {
        if let normalized = Color.normalizedHex(customHexDraft) {
            customHexError = nil
            customHexDraft = normalized
            viewModel.selectCustomAccent(hex: normalized)
            isCustomColorOpen = false
        } else {
            customHexError = "请输入 6 位十六进制色值（如 #4F46E5）"
        }
    }

    private func submitSaveLocalQuota() {
        let trimmedQuota = quotaGBDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedQuota: Double
        if trimmedQuota.isEmpty {
            parsedQuota = 0
        } else if let q = Double(trimmedQuota), q.isFinite, q >= 0, q <= 999_999 {
            parsedQuota = q
        } else {
            viewModel.showToast("请输入合法的月套餐额度（纯数字 GB，0 为不限）")
            return
        }

        let trimmedDay = resetDayDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedDay: Int
        if trimmedDay.isEmpty {
            parsedDay = 1
        } else if let d = Int(trimmedDay), (1...28).contains(d) {
            parsedDay = d
        } else {
            viewModel.showToast("清零日需为 1 至 28 之间的整数")
            return
        }

        let roundedQuota = (parsedQuota * 10).rounded() / 10
        if abs(roundedQuota.rounded() - roundedQuota) < 0.001 {
            quotaGBDraft = String(format: "%.0f", roundedQuota)
        } else {
            quotaGBDraft = String(format: "%.1f", roundedQuota)
        }
        resetDayDraft = "\(parsedDay)"
        viewModel.saveLocalQuota(for: selectedQuotaCard, quotaGB: roundedQuota, resetDay: parsedDay)
    }

    private func submitCalibrateUsage() {
        let trimmed = calibrateGBDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let gb = Double(trimmed), gb.isFinite, gb >= 0, gb <= 999_999 else {
            viewModel.showToast("请输入有效的已用流量数值 (GB)")
            return
        }
        viewModel.calibrateLocalUsage(for: selectedQuotaCard, usedGB: gb)
        isCalibrateOpen = false
        isConfirmingResetZero = false
    }

    private func submitSaveAndTestConnection() {
        viewModel.setGatewayBackend(
            mode: backendModeDraft,
            openWrtHost: openWrtHostDraft,
            openWrtUsername: openWrtUsernameDraft
        )
        let ip = gatewayIPDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwdToPass: String? = passwordDraft.isEmpty ? nil : passwordDraft
        isTestingConnection = true
        Task {
            let ok = await viewModel.saveAndTestConnection(gatewayIP: ip, password: pwdToPass)
            isTestingConnection = false
            if ok {
                passwordDraft = ""
                isPasswordVisible = false
            }
        }
    }
}
