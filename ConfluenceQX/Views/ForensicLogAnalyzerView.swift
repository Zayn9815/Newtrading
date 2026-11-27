import SwiftUI
import UIKit
import QXSignalEngine

/// In-App Forensic Log Analyzer & Exporter:
/// - Previous-crash & FOOM notice banner
/// - 24h health dashboard + binary UUID/slide
/// - Grouped errors by fingerprint
/// - Filterable breadcrumbs + 20-breadcrumb drawer
/// - Verbosity toggle, Clear Logs, 1-tap Copy Antigravity Markdown Digest (<=150 KB), and lazy ShareLink
public struct ForensicLogAnalyzerView: View {
    @Bindable var settings: SettingsStore
    let palette: QXPalette

    @State private var snapshot = ForensicLogger.shared.analyzerSnapshot()
    @State private var selectedLevelFilter: LevelFilter = .all
    @State private var searchText = ""
    @State private var showBreadcrumbDrawer = false
    @State private var copiedToast = false

    private enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case warnPlus = "Warn+"
        case errorPlus = "Error+"
        var id: String { rawValue }
    }

    private var filteredBreadcrumbs: [ForensicLogRecord] {
        snapshot.breadcrumbs.reversed().filter { rec in
            switch selectedLevelFilter {
            case .all: break
            case .warnPlus: if rec.level < .warn { return false }
            case .errorPlus: if rec.level < .error { return false }
            }
            if !searchText.isEmpty {
                let matchesMsg = rec.message.localizedCaseInsensitiveContains(searchText)
                let matchesSub = rec.subsystem.localizedCaseInsensitiveContains(searchText)
                if !matchesMsg && !matchesSub { return false }
            }
            return true
        }
    }

    public var body: some View {
        List {
            // Previous Crash / FOOM Banner
            if !snapshot.previousCrashNotices.isEmpty {
                Section("Previous Session Crashes & FOOM Notices") {
                    ForEach(snapshot.previousCrashNotices) { notice in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(notice.kind, systemImage: "exclamationmark.octagon.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(notice.severity == .critical ? palette.putRed : palette.warnAmber)
                                Spacer()
                                Text(notice.detectedAt, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(palette.tertiaryInk)
                            }
                            Text(notice.summary)
                                .font(.caption)
                                .foregroundStyle(palette.primaryInk)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // 24h Health Dashboard & Binary Image Identity
            Section("24h Health Dashboard") {
                HStack(spacing: 10) {
                    healthTile("Events", "\(snapshot.totalLogged24h)", palette.primaryInk)
                    healthTile("Warnings", "\(snapshot.warnCount24h)", palette.warnAmber)
                    healthTile("Errors", "\(snapshot.errorCount24h)", snapshot.errorCount24h > 0 ? palette.putRed : palette.callGreen)
                }
                .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Image UUID: \(snapshot.binaryIdentity.uuid)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(palette.secondaryInk)
                    Text("ASLR Slide: \(snapshot.binaryIdentity.slide) · Base: \(snapshot.binaryIdentity.baseAddressHex)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(palette.tertiaryInk)
                    Text("Active: \(snapshot.telemetryContext.activeSymbolId) (\(snapshot.telemetryContext.activeMode)) · Hook: \(snapshot.telemetryContext.proxyHookInstalled ? "YES" : "NO")")
                        .font(.caption2.monospaced())
                        .foregroundStyle(palette.tertiaryInk)
                }
            }

            // Actions & Verbosity Controls
            Section("Export & Controls") {
                Toggle("Verbose Trace (Include DEBUG)", isOn: $settings.verboseForensicTrace)

                Button {
                    let digest = ForensicLogger.shared.buildAntigravityMarkdownDigest()
                    UIPasteboard.general.string = digest
                    copiedToast = true
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        copiedToast = false
                    }
                } label: {
                    Label(
                        copiedToast ? "Copied Antigravity Digest (≤150 KB)" : "Copy Antigravity Markdown Digest",
                        systemImage: copiedToast ? "checkmark.circle.fill" : "doc.on.doc.fill"
                    )
                    .foregroundStyle(copiedToast ? palette.callGreen : palette.goldAccent)
                }

                ShareLink(
                    item: ForensicLogExportBundle(),
                    preview: SharePreview("Confluence QX Forensic Logs")
                ) {
                    Label("Export Forensic Snapshot File", systemImage: "square.and.arrow.up")
                }

                Button {
                    showBreadcrumbDrawer = true
                } label: {
                    Label("Open 20-Breadcrumb Quick Drawer", systemImage: "list.bullet.rectangle")
                }

                Button("Clear Forensic Logs", role: .destructive) {
                    ForensicLogger.shared.clearAllLogs()
                    refreshSnapshot()
                }
            }

            // Grouped Errors
            Section("Grouped Runtime Errors (\(snapshot.errorGroups.count))") {
                if snapshot.errorGroups.isEmpty {
                    Text("Zero grouped runtime errors.")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryInk)
                } else {
                    ForEach(snapshot.errorGroups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("x\(group.count) · \(group.subsystem)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(palette.putRed)
                                Spacer()
                                Text("L\(group.lastLine)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(palette.tertiaryInk)
                            }
                            Text(group.sampleMessage)
                                .font(.caption)
                                .foregroundStyle(palette.primaryInk)
                            Text(group.fingerprint)
                                .font(.system(size: 9).monospaced())
                                .foregroundStyle(palette.tertiaryInk)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // Filterable Event Timeline
            Section("Event Stream (\(filteredBreadcrumbs.count))") {
                Picker("Severity", selection: $selectedLevelFilter) {
                    ForEach(LevelFilter.allCases) { f in Text(f.rawValue).tag(f) }
                }
                .pickerStyle(.segmented)

                ForEach(filteredBreadcrumbs.prefix(80)) { rec in
                    breadcrumbRow(rec)
                }
            }
        }
        .searchable(text: $searchText, prompt: "Filter subsystem or message")
        .navigationTitle("Forensic Analyzer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    refreshSnapshot()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            refreshSnapshot()
        }
        .sheet(isPresented: $showBreadcrumbDrawer) {
            NavigationStack {
                List(Array(snapshot.breadcrumbs.suffix(20).reversed())) { rec in
                    breadcrumbRow(rec)
                }
                .navigationTitle("Last 20 Breadcrumbs")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showBreadcrumbDrawer = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func refreshSnapshot() {
        snapshot = ForensicLogger.shared.analyzerSnapshot()
    }

    private func healthTile(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title3.weight(.heavy).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.secondaryInk)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func breadcrumbRow(_ rec: ForensicLogRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("[\(rec.level.rawValue)] \(rec.subsystem)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(levelColor(rec.level))
                Spacer()
                Text(rec.timestamp, style: .time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.tertiaryInk)
            }
            Text(rec.message)
                .font(.caption)
                .foregroundStyle(palette.primaryInk)
        }
        .padding(.vertical, 2)
    }

    private func levelColor(_ level: ForensicLogLevel) -> Color {
        switch level {
        case .debug: return palette.tertiaryInk
        case .info: return palette.secondaryInk
        case .warn: return palette.warnAmber
        case .error, .critical: return palette.putRed
        }
    }
}
