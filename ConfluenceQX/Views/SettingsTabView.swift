import SwiftUI
import QXSignalEngine

/// Settings Screen bound to @Observable SettingsStore:
/// - 3 independent alignment thresholds + inline per-pool Alignment Guardrails
/// - Quality/EV/News/Expiry controls
/// - Individual CaseIterable strategy & behavioral gate toggles
/// - Forensic Log Analyzer navigation link & About metadata
public struct SettingsTabView: View {
    @Bindable var settings: SettingsStore
    let palette: QXPalette

    @State private var newFeedURL = ""

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var gitCommitSHA: String {
        Bundle.main.infoDictionary?["GIT_COMMIT_SHA"] as? String ?? "local-dev"
    }

    public var body: some View {
        NavigationStack {
            List {
                // Alignment Thresholds & Inline Guardrails
                Section("Alignment Thresholds & Guardrails") {
                    alignmentRow(pool: .otc, value: $settings.otcMinAlignment)
                    alignmentRow(pool: .liveCrypto, value: $settings.liveCryptoMinAlignment)
                    alignmentRow(pool: .liveForex, value: $settings.liveForexMinAlignment)
                }

                // Quality, Payout & EV Floors
                Section("Signal Quality, Payout & Expiry") {
                    Stepper(value: $settings.minPayoutPercent, in: 50...95, step: 1) {
                        HStack {
                            Text("Min Payout")
                            Spacer()
                            Text("\(settings.minPayoutPercent)%")
                                .fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(palette.secondaryInk)
                        }
                    }

                    Stepper(value: $settings.minConfidencePercent, in: 50...95, step: 1) {
                        HStack {
                            Text("Min Win Prob")
                            Spacer()
                            Text("\(settings.minConfidencePercent)%")
                                .fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(palette.secondaryInk)
                        }
                    }

                    Stepper(value: $settings.minEVFloor, in: -0.05...0.20, step: 0.01) {
                        HStack {
                            Text("Min EV Floor")
                            Spacer()
                            Text(String(format: "%+.2f", settings.minEVFloor))
                                .fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(palette.secondaryInk)
                        }
                    }

                    Stepper(value: $settings.manualPayoutPercent, in: 50...95, step: 1) {
                        HStack {
                            Text("Manual Payout Fallback")
                            Spacer()
                            Text("\(settings.manualPayoutPercent)% Est.")
                                .fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(palette.secondaryInk)
                        }
                    }

                    Picker("Expiry Mode", selection: $settings.expiryOption) {
                        ForEach(ExpiryOption.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }

                    Picker("Live RSI Period", selection: $settings.rsiPeriod) {
                        ForEach(RSIPeriodOption.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                }

                // Live Economic Calendar Shield
                Section("Economic News Kill-Switch (Live Pairs Only)") {
                    Picker("Window", selection: $settings.newsWindowMinutes) {
                        Text("±15m").tag(15)
                        Text("±20m").tag(20)
                        Text("±30m").tag(30)
                    }
                    .pickerStyle(.segmented)

                    Picker("High-Impact Mode", selection: $settings.newsKillSwitchMode) {
                        ForEach(NewsKillSwitchMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Toggle("Fail-Closed When Calendar Unverified", isOn: $settings.failClosedCalendar)
                }

                // Live Strategy Voters (CaseIterable)
                Section("Live Directional Voters (\(settings.enabledLiveStrategies.count)/\(LiveStrategyID.allCases.count))") {
                    ForEach(LiveStrategyID.allCases) { strategy in
                        Toggle(strategy.displayName, isOn: Binding(
                            get: { settings.isLiveStrategyEnabled(strategy) },
                            set: { settings.setLiveStrategy(strategy, enabled: $0) }
                        ))
                    }
                }

                // OTC Strategy Voters (CaseIterable)
                Section("OTC Directional Voters (\(settings.enabledOTCStrategies.count)/\(OTCStrategyID.allCases.count))") {
                    ForEach(OTCStrategyID.allCases) { strategy in
                        Toggle(strategy.displayName, isOn: Binding(
                            get: { settings.isOTCStrategyEnabled(strategy) },
                            set: { settings.setOTCStrategy(strategy, enabled: $0) }
                        ))
                    }
                }

                // Behavioral & Execution Gates (CaseIterable)
                Section("Behavioral & Anti-Trap Gates") {
                    ForEach(BehavioralGateID.allCases) { gate in
                        Toggle(gate.displayName, isOn: Binding(
                            get: { settings.isGateEnabled(gate) },
                            set: { settings.setGate(gate, enabled: $0) }
                        ))
                    }
                }

                // Custom RSS Feeds
                Section("Custom RSS / Atom Feeds") {
                    HStack {
                        TextField("https://example.com/rss.xml", text: $newFeedURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button("Add") {
                            let clean = newFeedURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty && !settings.customRSSFeeds.contains(clean) {
                                settings.customRSSFeeds.append(clean)
                                newFeedURL = ""
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    ForEach(settings.customRSSFeeds, id: \.self) { url in
                        HStack {
                            Text(url)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            Spacer()
                            Button(role: .destructive) {
                                settings.customRSSFeeds.removeAll { $0 == url }
                            } label: {
                                Image(systemName: "trash")
                            }
                        }
                    }
                }

                // Appearance, Haptics & Forensics
                Section("Appearance, Feedback & Forensics") {
                    Toggle("Entry Countdown Haptics (:55)", isOn: $settings.hapticsEnabled)
                    Toggle("Pure Black AMOLED Surface", isOn: $settings.usePureBlackAMOLED)
                    Toggle("Color-Blind Safe Accents", isOn: $settings.useColorBlindSafe)
                    Toggle("Verbose Forensic Trace Logging", isOn: $settings.verboseForensicTrace)

                    NavigationLink {
                        ForensicLogAnalyzerView(settings: settings, palette: palette)
                    } label: {
                        Label("Forensic Log Analyzer & Crash Reports", systemImage: "stethoscope")
                            .foregroundStyle(palette.goldAccent)
                    }
                }

                // Reset & About
                Section("About Confluence QX") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("v\(appVersion) (\(String(gitCommitSHA.prefix(8))))")
                            .font(.caption.monospaced())
                            .foregroundStyle(palette.secondaryInk)
                    }
                    HStack {
                        Text("Config Hash")
                        Spacer()
                        Text(String(settings.configSnapshotHash.prefix(12)))
                            .font(.caption.monospaced())
                            .foregroundStyle(palette.secondaryInk)
                    }
                    Button("Reset Engine Parameters to Defaults", role: .destructive) {
                        settings.resetToDefaults()
                    }
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaPadding(.bottom, 70)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private func alignmentRow(pool: StrategyPoolKind, value: Binding<Int>) -> some View {
        let status = settings.guardrailStatus(for: pool)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(pool.rawValue)
                        .font(.subheadline.weight(.semibold))
                    Text("Enabled: \(status.enabledCount)/\(status.maxCount)")
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryInk)
                }
                Spacer()
                Stepper("\(value.wrappedValue)+", value: value, in: 1...max(6, status.maxCount))
                    .fixedSize()
            }

            // Quick presets: 1+, 2+, 3+ Strict
            HStack(spacing: 6) {
                presetChip("1+", target: 1, binding: value)
                presetChip("2+", target: 2, binding: value)
                presetChip("3+ Strict", target: 3, binding: value)
            }

            if status.needsAttention, let warning = status.warningMessage {
                VStack(alignment: .leading, spacing: 6) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.warnAmber)
                    Button(status.fixButtonTitle) {
                        settings.applyGuardrailFix(for: pool)
                    }
                    .font(.caption2.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .tint(palette.warnAmber)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warnAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.vertical, 2)
    }

    private func presetChip(_ label: String, target: Int, binding: Binding<Int>) -> some View {
        let selected = binding.wrappedValue == target
        return Button {
            binding.wrappedValue = target
        } label: {
            Text(label)
                .font(.caption2.weight(.bold))
                .foregroundStyle(selected ? .black : palette.primaryInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(selected ? palette.goldAccent : palette.elevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
