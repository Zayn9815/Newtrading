import SwiftUI
import QXSignalEngine

// MARK: - Live Feed Diagnostics Sheet

public struct DiagnosticsSheet: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            List {
                Section("WebSocket Bridge Status") {
                    row("Proxy Hook Installed", browserStore.proxyHookInstalled ? "YES" : "NO",
                        tint: browserStore.proxyHookInstalled ? palette.callGreen : palette.putRed)
                    row("Active Pair", browserStore.activeSymbol.displayName)
                    row("Market Mode", browserStore.activeSymbol.mode.rawValue)
                    row("Frame Age", browserStore.lastFrameAgeSeconds.isFinite
                        ? String(format: "%.1fs", browserStore.lastFrameAgeSeconds)
                        : "No Frames")
                    row("Clock Sync", browserStore.activeSnapshot?.clockSyncState.rawValue ?? "UNSYNCED")
                    if let snap = browserStore.activeSnapshot {
                        row("Warmup Bars (1M/5M/10M)", "\(snap.bars1M.count) / \(snap.bars5M.count) / \(snap.bars10M.count)")
                        row("Freshness", snap.freshnessTier.badgeText)
                    }
                    row("Payout", "\(browserStore.activePayoutResolution.percentInt)% (\(browserStore.activePayoutResolution.source.rawValue))")
                }

                if browserStore.schemaDriftDetected {
                    Section("Schema Drift Detected") {
                        Text("Received >20 raw WebSocket frames in 15s with 0 parsed quotes. Last 5 redacted skeletons:")
                            .font(.caption)
                            .foregroundStyle(palette.putRed)
                        ForEach(browserStore.unknownFrameSkeletons, id: \.self) { sk in
                            Text(sk)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.secondaryInk)
                        }
                    }
                }

                Section("Redacted Live Feed Ring Buffer (Last 25)") {
                    if browserStore.recentDiagnosticFrames.isEmpty {
                        Text("Waiting for Quotex WebSocket traffic on /trade route…")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryInk)
                    } else {
                        ForEach(browserStore.recentDiagnosticFrames.reversed()) { frame in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(frame.direction.rawValue)
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(frame.direction == .incoming ? palette.callGreen : palette.goldAccent)
                                    Spacer()
                                    Text(frame.timestamp, style: .time)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.tertiaryInk)
                                }
                                Text(frame.summary)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(palette.primaryInk)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Live Feed Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Reload") {
                        browserStore.reloadChart()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String, tint: Color? = nil) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint ?? palette.secondaryInk)
        }
    }
}

// MARK: - Manual Pair Selector Sheet (Priority 1 Override + 1-Tap Auto Reset)

public struct ManualPairSelectorSheet: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""

    private let curatedPairs: [String] = [
        "EUR/USD (OTC)", "GBP/USD (OTC)", "USD/JPY (OTC)", "AUD/USD (OTC)",
        "USD/CAD (OTC)", "EUR/GBP (OTC)", "EUR/JPY (OTC)", "GBP/JPY (OTC)",
        "XAU/USD (OTC)", "BTC/USD (OTC)", "ETH/USD (OTC)",
        "EUR/USD", "GBP/USD", "USD/JPY", "AUD/USD", "USD/CHF",
        "XAU/USD", "BTC/USD", "ETH/USD", "SOL/USD", "XRP/USD",
        "US500", "NAS100", "GER40", "UK100"
    ]

    private var filteredPairs: [String] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return curatedPairs }
        return curatedPairs.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        browserStore.setManualPairOverride(nil)
                        dismiss()
                    } label: {
                        HStack {
                            Label("Auto-Detect from Quotex WS / DOM", systemImage: "wand.and.stars")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.goldAccent)
                            Spacer()
                            if browserStore.manualPairOverride == nil {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(palette.callGreen)
                            }
                        }
                    }
                }

                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let customSym = SymbolNormalizer.normalize(searchText)
                    Section("Custom Pair") {
                        Button {
                            browserStore.setManualPairOverride(customSym)
                            dismiss()
                        } label: {
                            HStack {
                                Text("Use \(customSym.displayName) (\(customSym.mode.rawValue))")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(customSym.id)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(palette.secondaryInk)
                            }
                        }
                    }
                }

                Section("Quick Select") {
                    ForEach(filteredPairs, id: \.self) { raw in
                        let sym = SymbolNormalizer.normalize(raw)
                        Button {
                            browserStore.setManualPairOverride(sym)
                            dismiss()
                        } label: {
                            HStack {
                                Text(sym.displayName)
                                    .foregroundStyle(palette.primaryInk)
                                Spacer()
                                Text(sym.mode.rawValue)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(sym.isOTC ? palette.goldAccent : palette.callGreen)
                                if browserStore.manualPairOverride?.id == sym.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(palette.callGreen)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search or type pair (e.g. EURUSD_otc)")
            .navigationTitle("Pair Selector")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Collapsible Browser Menu Sheet (URL / Back / Forward / Refresh / Mirror Switcher)

public struct BrowserMenuSheet: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    let onOpenDiagnostics: () -> Void
    let onOpenPairSelector: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var urlDraft: String = ""

    public var body: some View {
        NavigationStack {
            List {
                Section("Navigation") {
                    HStack(spacing: 8) {
                        TextField("https://qxbroker.com/en/trade", text: $urlDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.subheadline.monospaced())
                        Button("Go") {
                            browserStore.navigate(to: urlDraft)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    HStack(spacing: 12) {
                        Button {
                            browserStore.goBack()
                            dismiss()
                        } label: {
                            Label("Back", systemImage: "chevron.left")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(!browserStore.canGoBack)

                        Button {
                            browserStore.goForward()
                            dismiss()
                        } label: {
                            Label("Forward", systemImage: "chevron.right")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(!browserStore.canGoForward)

                        Button {
                            browserStore.reloadChart()
                            dismiss()
                        } label: {
                            Label("Reload", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Section("Quotex Mirrors") {
                    ForEach(QuotexBrowserStore.mirrorURLs, id: \.url) { mirror in
                        Button {
                            browserStore.navigate(to: mirror.url)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mirror.label)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.primaryInk)
                                    Text(mirror.url)
                                        .font(.caption2)
                                        .foregroundStyle(palette.secondaryInk)
                                }
                                Spacer()
                                if browserStore.currentURLString.contains(mirror.label) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(palette.callGreen)
                                }
                            }
                        }
                    }
                }

                Section("Tools") {
                    Button {
                        dismiss()
                        onOpenPairSelector()
                    } label: {
                        Label("Manual Pair Selector", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        dismiss()
                        onOpenDiagnostics()
                    } label: {
                        Label("Live Feed Diagnostics", systemImage: "waveform.path.ecg")
                    }
                }
            }
            .onAppear {
                urlDraft = browserStore.currentURLString
            }
            .navigationTitle("Browser & Mirrors")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
