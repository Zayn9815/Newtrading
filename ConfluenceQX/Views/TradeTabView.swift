import SwiftUI
import UIKit
import WebKit
import QXSignalEngine

// MARK: - Persistent WKWebView UIViewRepresentable (Zero Spurious Reloads in updateUIView)

public struct QuotexWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView

    public func makeUIView(context: Context) -> WKWebView {
        webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {
        // Deliberately empty: never trigger spurious load(_:) on SwiftUI re-renders
    }
}

// MARK: - Trade Tab Overlay (Top-Docked HUD + Strict >= 140pt Bottom Clearance Zone)

public struct TradeTabView: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    @Binding var isHUDCollapsed: Bool
    @Binding var isDetailSheetPresented: Bool
    @Binding var isPairSelectorPresented: Bool
    @Binding var isDiagnosticsPresented: Bool

    let onGenerateSignal: () -> Void
    let onHapticTick: (TimeInterval, Bool) -> Void

    public var body: some View {
        VStack(spacing: 0) {
            SignalHUDView(
                browserStore: browserStore,
                palette: palette,
                isCollapsed: $isHUDCollapsed,
                onGenerateSignal: onGenerateSignal,
                onOpenDetail: {
                    if browserStore.currentDecisionTrace != nil {
                        isDetailSheetPresented = true
                    } else {
                        onGenerateSignal()
                    }
                },
                onOpenPairSelector: { isPairSelectorPresented = true },
                onOpenDiagnostics: { isDiagnosticsPresented = true },
                onHapticTick: onHapticTick
            )
            .padding(.horizontal, 10)
            .padding(.top, 6)

            // Strict >= 140pt no-overlay clearance zone so Quotex UP/DOWN buttons are NEVER obscured
            Spacer(minLength: 140)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $isDetailSheetPresented) {
            if let trace = browserStore.currentDecisionTrace {
                SignalDetailSheet(trace: trace, palette: palette)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $isPairSelectorPresented) {
            ManualPairSelectorSheet(browserStore: browserStore, palette: palette)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isDiagnosticsPresented) {
            DiagnosticsSheet(browserStore: browserStore, palette: palette)
                .presentationDetents([.medium, .large])
        }
    }
}
