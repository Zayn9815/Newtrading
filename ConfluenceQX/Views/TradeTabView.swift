import SwiftUI
import UIKit
import WebKit
import QXSignalEngine

// MARK: - Dedicated UIViewController Host for WKWebView (SwiftUI + iOS 17-27 + LiveContainer Safe)

public final class QXWebViewHostController: UIViewController {
    private let webViewProvider: @MainActor (CGRect) -> WKWebView
    private var attachedWebView: WKWebView?

    public init(webViewProvider: @escaping @MainActor (CGRect) -> WKWebView) {
        self.webViewProvider = webViewProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        attachWebViewIfNeeded()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let wv = attachedWebView, view.bounds.width > 0, view.bounds.height > 0, wv.frame != view.bounds {
            wv.frame = view.bounds
        }
    }

    private func attachWebViewIfNeeded() {
        guard attachedWebView == nil else { return }
        let wv = webViewProvider(view.bounds)
        let targetFrame = (view.bounds.width > 0 && view.bounds.height > 0) ? view.bounds : wv.frame
        if wv.superview !== view {
            wv.removeFromSuperview()
            wv.translatesAutoresizingMaskIntoConstraints = true
            wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            wv.frame = targetFrame
            view.addSubview(wv)
        }
        attachedWebView = wv
    }
}

@MainActor
public struct QuotexWebViewRepresentable: UIViewControllerRepresentable {
    private let webViewProvider: @MainActor (CGRect) -> WKWebView

    public init(browserStore: QuotexBrowserStore) {
        self.webViewProvider = { frame in
            browserStore.ensureWebView(initialFrame: frame)
        }
    }

    public init(webView: WKWebView) {
        self.webViewProvider = { _ in webView }
    }

    public func makeUIViewController(context: Context) -> QXWebViewHostController {
        QXWebViewHostController(webViewProvider: webViewProvider)
    }

    public func updateUIViewController(_ uiViewController: QXWebViewHostController, context: Context) {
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
