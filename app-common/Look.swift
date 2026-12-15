import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import FipsNodeSettings

// fips-android's building blocks (ui/Parts.kt), on the shared fips.network
// colours (FipsNodeTheme = Android's Look.kt, the same hex values).
// The Mac app (app-mac) uses them too; where macOS differs it says so.

extension View {
    /// macOS draws a plain `Button` as a bezelled push button; these buttons
    /// bring their own look, as they do on iOS. No change on iOS.
    @ViewBuilder func macPlainButton() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }
}

/// A panel on the navy page, with an optional heading.
struct Panel<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(FipsNodeTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 14)
        .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Quiet grey text, for hints and footers.
struct Quiet: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.footnote).foregroundStyle(FipsNodeTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A full-width row that opens a page: label, hint, chevron.
struct LinkRow: View {
    let label: String
    var hint: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(label).foregroundStyle(FipsNodeTheme.textPrimary)
                Spacer(minLength: 8)
                if let hint {
                    Text(hint).font(.footnote).foregroundStyle(FipsNodeTheme.textSecondary).lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(FipsNodeTheme.textSecondary)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A pushed page: Android's back arrow and title, then scrolling panels.
/// Both apps push it on Home's NavigationStack, so `back` is nil and the
/// arrow pops the stack; a page shown outside a stack passes its own.
struct Page<Content: View>: View {
    let title: String
    var back: (() -> Void)?
    @ViewBuilder var content: Content

    init(_ title: String, back: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.back = back
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            PageBar(title: title, back: back)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(FipsNodeTheme.page.ignoresSafeArea())
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #else
        .navigationBarBackButtonHidden(true) // the arrow above is the back button
        #endif
    }
}

/// Android's top bar: back arrow, then the title. Drawn here, not as a
/// toolbar item (iOS 26+ wraps those in glass and drops text). On the Mac,
/// Escape and Command-[ go back too.
struct PageBar: View {
    let title: String
    var back: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 4) {
            Button { goBack() } label: {
                Image(systemName: "arrow.left").font(.title3.weight(.medium))
                    .foregroundStyle(FipsNodeTheme.cyan)
                    .frame(width: 44, height: 44)
                    #if os(macOS)
                    .contentShape(Rectangle())
                    #endif
            }
            .macPlainButton()
            #if os(macOS)
            .keyboardShortcut("[", modifiers: .command)
            .background { Button("") { goBack() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
            .help("Back")
            #endif
            .accessibilityLabel("Back")
            Text(title).font(.title3.weight(.semibold)).foregroundStyle(FipsNodeTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .frame(height: 56)
    }

    private func goBack() { if let back { back() } else { dismiss() } }
}

/// A label over a monospace value, with a copy button.
struct CopyRow: View {
    let label: String
    let value: String
    var shown: String?
    @State private var copied = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                Text(shown ?? value).font(FipsNodeTheme.mono(.footnote)).foregroundStyle(FipsNodeTheme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button {
                #if canImport(UIKit)
                UIPasteboard.general.string = value
                #else
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                #endif
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 44, height: 44)
            }
            .foregroundStyle(FipsNodeTheme.cyan)
            .macPlainButton()
            .accessibilityLabel("Copy \(label)")
        }
        .padding(.vertical, 2)
    }
}

/// A green dot when linked, a grey one when not.
struct LinkDot: View {
    let on: Bool
    var body: some View {
        Circle().fill(on ? FipsNodeTheme.green : FipsNodeTheme.border).frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

/// The cyan full-width button (Android's filled Button).
struct FilledButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(FipsNodeTheme.page)
            .background(FipsNodeTheme.cyan.opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.35),
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

/// A line under a lane: what is wrong, why, and the button that fixes it
/// (Android's amber SubItem).
struct SubItem: View {
    let title: String
    let why: String
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.footnote).foregroundStyle(FipsNodeTheme.amber)
                Text(why).font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let button {
                Button(button, action: action)
                    .font(.footnote)
                    .foregroundStyle(FipsNodeTheme.amber)
                    .padding(.horizontal, 12).frame(minHeight: 32)
                    .overlay(Capsule().strokeBorder(FipsNodeTheme.amber, lineWidth: 1))
                    .buttonStyle(.plain)
            }
        }
        .padding(.leading, 38)
        .accessibilityElement(children: .combine)
    }
}

#if os(iOS)
/// Swipe back on the pushed pages, which hide the system bar for Android's
/// own (Tron L1): a hidden bar turns the pop gesture off. Only with more than
/// one screen stacked, so the root never swipes.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
#endif
