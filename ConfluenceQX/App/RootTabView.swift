import SwiftUI
import QXSignalEngine

public enum QXRootTab: String, CaseIterable, Identifiable {
    case trade = "Trade"
    case journal = "Journal"
    case settings = "Settings"

    public var id: String { rawValue }

    public var iconName: String {
        switch self {
        case .trade: return "chart.xyaxis.line"
        case .journal: return "list.bullet.clipboard"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// Root navigation shell keeping Quotex `WKWebView` persistently alive outside the tab switcher
/// at opacity(isTradeTab ? 1 : 0.01) with a single compact 49pt bottom chrome bar.
public struct RootTabView: View {
    @Bindable var session: SignalSessionCoordinator
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: QXRootTab = .trade
    @State private var isHUDCollapsed = false
    @State private var isDetailSheetPresented = false
    @State private var isPairSelectorPresented = false
    @State private var isDiagnosticsPresented = false
    @State private var isBrowserMenuPresented = false
    @State private var jsPromptInput = ""

    private var palette: QXPalette {
        QXPalette.resolve(
            colorScheme: colorScheme,
            usePureBlackAMOLED: session.settingsStore.usePureBlackAMOLED,
            useColorBlindSafe: session.settingsStore.useColorBlindSafe
        )
    }

    private var isTradeTab: Bool { selectedTab == .trade }

    public var body: some View {
        ZStack(alignment: .bottom) {
            // Layer 0: Persistent WKWebView outside TabView — NEVER recreated or reloaded on tab switch
            QuotexWebViewRepresentable(webView: session.browserStore.webView)
                .opacity(isTradeTab ? 1.0 : 0.01)
                .allowsHitTesting(isTradeTab)
                .accessibilityHidden(!isTradeTab)
                .padding(.bottom, 49) // Keep web content strictly above single 49pt bottom tab bar
                .ignoresSafeArea(.keyboard, edges: isTradeTab ? [] : .all)

            // Layer 1: Active Tab Content
            Group {
                switch selectedTab {
                case .trade:
                    TradeTabView(
                        browserStore: session.browserStore,
                        palette: palette,
                        isHUDCollapsed: $isHUDCollapsed,
                        isDetailSheetPresented: $isDetailSheetPresented,
                        isPairSelectorPresented: $isPairSelectorPresented,
                        isDiagnosticsPresented: $isDiagnosticsPresented,
                        onGenerateSignal: {
                            session.triggerManualGenerateSignal()
                        },
                        onHapticTick: { evalTime, healthy in
                            let sheetOpen = isDetailSheetPresented || isPairSelectorPresented || isDiagnosticsPresented || isBrowserMenuPresented || session.browserStore.isPresentingOAuthPopup
                            session.handleHapticTick(
                                evalServerTime: evalTime,
                                isTradeTabActive: isTradeTab,
                                isSheetPresented: sheetOpen,
                                isFeedAndClockHealthy: healthy
                            )
                        }
                    )
                    .padding(.bottom, 49)

                case .journal:
                    JournalTabView(
                        coordinator: session.journalCoordinator,
                        palette: palette
                    )

                case .settings:
                    SettingsTabView(
                        settings: session.settingsStore,
                        palette: palette
                    )
                }
            }

            // Layer 2: Single 49pt bottom bar (83pt incl. 34pt home indicator) — 3 tabs + compact Browser Menu button
            bottomChromeBar
        }
        .background(palette.canvas.ignoresSafeArea())
        .onChange(of: selectedTab) { _, newTab in
            session.browserStore.isTradeTabVisible = (newTab == .trade)
        }
        .sheet(isPresented: $isBrowserMenuPresented) {
            BrowserMenuSheet(
                browserStore: session.browserStore,
                palette: palette,
                onOpenDiagnostics: { isDiagnosticsPresented = true },
                onOpenPairSelector: { isPairSelectorPresented = true }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Bindable(session.browserStore).isPresentingOAuthPopup, onDismiss: {
            session.browserStore.dismissOAuthPopup()
        }) {
            if let popupWV = session.browserStore.oauthPopupWebView {
                NavigationStack {
                    QuotexWebViewRepresentable(webView: popupWV)
                        .navigationTitle("Sign In")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Close") {
                                    session.browserStore.dismissOAuthPopup()
                                }
                            }
                        }
                }
            }
        }
        .alert(
            "Page Message",
            isPresented: Binding(
                get: { session.browserStore.activeJSAlert != nil },
                set: { presented in
                    if !presented { dismissActiveJSAlertDefault() }
                }
            )
        ) {
            jsAlertActions
        } message: {
            Text(jsAlertMessageText)
        }
    }

    // MARK: - Single 49pt Bottom Tab + Browser Menu Bar

    private var bottomChromeBar: some View {
        HStack(spacing: 0) {
            ForEach(QXRootTab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.iconName)
                            .font(.system(size: 18, weight: selectedTab == tab ? .bold : .regular))
                        Text(tab.rawValue)
                            .font(.system(size: 10, weight: selectedTab == tab ? .bold : .medium))
                    }
                    .foregroundStyle(selectedTab == tab ? palette.goldAccent : palette.secondaryInk)
                    .frame(maxWidth: .infinity)
                    .frame(height: 49)
                }
                .buttonStyle(.plain)
            }

            Divider()
                .frame(height: 26)
                .padding(.horizontal, 4)

            Button {
                isBrowserMenuPresented = true
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "safari")
                        .font(.system(size: 18, weight: .semibold))
                    Text("Menu")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(palette.primaryInk)
                .frame(width: 58, height: 49)
            }
            .buttonStyle(.plain)
        }
        .frame(height: 49)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea(edges: .bottom)
        )
        .overlay(alignment: .top) {
            Divider().opacity(0.35)
        }
    }

    // MARK: - JS Alert / Confirm / Prompt Dialog Support

    private var jsAlertMessageText: String {
        guard let alert = session.browserStore.activeJSAlert else { return "" }
        switch alert.kind {
        case .alert(let msg, _): return msg
        case .confirm(let msg, _): return msg
        case .prompt(let msg, _, _): return msg
        }
    }

    @ViewBuilder
    private var jsAlertActions: some View {
        if let alert = session.browserStore.activeJSAlert {
            switch alert.kind {
            case .alert(_, let completion):
                Button("OK") {
                    session.browserStore.activeJSAlert = nil
                    completion()
                }
            case .confirm(_, let completion):
                Button("Cancel", role: .cancel) {
                    session.browserStore.activeJSAlert = nil
                    completion(false)
                }
                Button("OK") {
                    session.browserStore.activeJSAlert = nil
                    completion(true)
                }
            case .prompt(_, let defaultText, let completion):
                TextField(defaultText, text: $jsPromptInput)
                Button("Cancel", role: .cancel) {
                    session.browserStore.activeJSAlert = nil
                    completion(nil)
                }
                Button("OK") {
                    let result = jsPromptInput.isEmpty ? defaultText : jsPromptInput
                    jsPromptInput = ""
                    session.browserStore.activeJSAlert = nil
                    completion(result)
                }
            }
        }
    }

    private func dismissActiveJSAlertDefault() {
        guard let alert = session.browserStore.activeJSAlert else { return }
        session.browserStore.activeJSAlert = nil
        switch alert.kind {
        case .alert(_, let c): c()
        case .confirm(_, let c): c(false)
        case .prompt(_, _, let c): c(nil)
        }
    }
}
