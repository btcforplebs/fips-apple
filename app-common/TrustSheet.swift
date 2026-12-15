import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import FipsNodeSettings

/// What a `fipsnode://trust` link put on screen.
enum TrustPrompt: Identifiable, Equatable {
    case ask(TrustRequest)
    case already(TrustRequest)
    case refused(TrustRequest.Refusal)

    var id: String {
        switch self {
        case let .ask(r): "ask-\(r.npub)"
        case let .already(r): "already-\(r.npub)"
        case let .refused(why): "refused-\(why.localizedDescription)"
        }
    }
}

/// The confirm sheet: "Nostr Vault wants your device 'iPad' to reach this
/// phone. Allow?" Allow is the only way a device gets in.
struct TrustSheet: View {
    let prompt: TrustPrompt
    let onAllow: (TrustRequest) -> Void
    let onClose: () -> Void

    /// Allow waits a moment after the sheet appears, so a tap meant for
    /// whatever was on screen before can't land on it.
    @State private var armed = false
    static let armDelay: Duration = .milliseconds(800)

    private var here: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "phone"
        #endif
    }

    var body: some View {
        VStack(spacing: 18) {
            switch prompt {
            case let .ask(r): ask(r)
            case let .already(r): done(icon: "checkmark.circle.fill", tint: FipsNodeTheme.green,
                                       title: "Already allowed",
                                       text: "Your device \u{2018}\(r.name)\u{2019} can already reach this \(here).")
            case let .refused(why): done(icon: "exclamationmark.triangle.fill", tint: FipsNodeTheme.amber,
                                         title: "Not added", text: why.localizedDescription)
            }
        }
        .padding(24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FipsNodeTheme.page)
        .interactiveDismissDisabled(true)
        .task {
            try? await Task.sleep(for: Self.armDelay)
            armed = true
        }
    }

    @ViewBuilder private func ask(_ r: TrustRequest) -> some View {
        Image(systemName: "person.badge.shield.checkmark.fill")
            .font(.system(size: 44)).foregroundStyle(FipsNodeTheme.cyan)
        Text("Allow this device?")
            .font(.title2.bold()).foregroundStyle(FipsNodeTheme.textPrimary)
        Text("\(r.from) wants your device \u{2018}\(r.name)\u{2019} to reach this \(here). Allow?")
            .font(.body).foregroundStyle(FipsNodeTheme.textPrimary)
            .multilineTextAlignment(.center)
        VStack(alignment: .leading, spacing: 6) {
            Text(r.name).font(.headline).foregroundStyle(FipsNodeTheme.textPrimary)
            Text(Self.short(r.npub)).font(FipsNodeTheme.mono(.footnote)).foregroundStyle(FipsNodeTheme.textSecondary)
                .accessibilityLabel("Device key \(Self.short(r.npub))")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        Text("Allow only if you just asked for this. FIPS Node can't check which app sent the request. You can remove the device later on Peers.")
            .font(.footnote).foregroundStyle(FipsNodeTheme.textSecondary)
            .multilineTextAlignment(.center)
        Spacer(minLength: 0)
        Button { onAllow(r) } label: {
            Text("Allow").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent).tint(FipsNodeTheme.cyan)
        .disabled(!armed)
        Button(role: .cancel) { onClose() } label: {
            Text("Don\u{2019}t Allow").frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private func done(icon: String, tint: Color, title: String, text: String) -> some View {
        Image(systemName: icon).font(.system(size: 44)).foregroundStyle(tint)
        Text(title).font(.title2.bold()).foregroundStyle(FipsNodeTheme.textPrimary)
        Text(text).font(.body).foregroundStyle(FipsNodeTheme.textPrimary).multilineTextAlignment(.center)
        Spacer(minLength: 0)
        Button { onClose() } label: {
            Text("OK").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent).tint(FipsNodeTheme.cyan)
    }

    /// `npub1abcdefgh…uvwxyz`: enough to compare with what the other device shows.
    static func short(_ npub: String) -> String { "\(npub.prefix(16))\u{2026}\(npub.suffix(8))" }
}

#if os(iOS)
/// The trust sheet's own window, at alert level, so it shows over the
/// any sheet the home has open (Tron, 12-11).
@MainActor
enum TrustWindow {
    private static var window: UIWindow?

    static func show<V: View>(_ view: V) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) ??
            UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let w = window ?? UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = UIColor(FipsNodeTheme.page)
        w.rootViewController = host
        w.makeKeyAndVisible()
        window = w
    }

    static func hide() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }
}
#endif
