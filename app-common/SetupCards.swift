import SwiftUI
import FipsNodeSettings

/// One card of the first start, after fips-android's SetupCard: what iOS is
/// about to ask for, and why, before it asks. Allow brings iOS's own prompt;
/// Not now carries on without it (Local Network can be granted later from
/// Ways to connect). Shown once, on the first tap of the power button.
enum SetupStep: Equatable {
    case localNetwork, vpn

    static let doneKey = "fipsNode.setupDone"

    /// The cards to show: only those with something to ask. Local Network
    /// only while the LAN lane is on (it is by default).
    static func steps(lanOn: Bool) -> [SetupStep] {
        (lanOn ? [.localNetwork] : []) + [.vpn]
    }

    var title: String {
        switch self {
        case .localNetwork: return "Local network"
        case .vpn: return "VPN"
        }
    }

    var body: String {
        switch self {
        case .localNetwork:
            return "To find FIPS phones and computers on the same Wi-Fi or hotspot, with no internet. FIPS doesn't use it to find out where you are."
        case .vpn:
            #if os(macOS)
            return "macOS asks to add FIPS as a VPN. It carries only mesh addresses (fd00::/8); the rest of your traffic goes the usual way."
            #else
            return "iOS asks to add FIPS as a VPN. It carries only mesh addresses (fd00::/8); the rest of your traffic goes the usual way."
            #endif
        }
    }

    var allow: String {
        switch self {
        case .localNetwork: return "Allow local network"
        case .vpn: return "Allow and turn on"
        }
    }

    var glyph: String {
        switch self {
        case .localNetwork: return "wifi"
        case .vpn: return "power"
        }
    }
}

struct SetupCard: View {
    let step: SetupStep
    let index: Int
    let count: Int
    let onAllow: () -> Void
    let onSkip: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    ForEach(0..<count, id: \.self) { i in
                        Capsule().fill(i <= index ? FipsNodeTheme.cyan : FipsNodeTheme.border).frame(height: 4)
                    }
                }
                .accessibilityHidden(true)
                Text("Before FIPS starts · \(index + 1) of \(count)")
                    .font(.caption).foregroundStyle(FipsNodeTheme.textSecondary)
                Image(systemName: step.glyph)
                    .font(.system(size: 26))
                    .foregroundStyle(FipsNodeTheme.cyanBright)
                    .frame(width: 52, height: 52)
                    .background(FipsNodeTheme.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
                Text(step.title).font(.title3.weight(.semibold)).foregroundStyle(FipsNodeTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(step.body).font(.subheadline).foregroundStyle(FipsNodeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(step.allow, action: onAllow).buttonStyle(FilledButtonStyle())
                    .accessibilityIdentifier("setupAllow")
                Button("Not now", action: onSkip)
                    .foregroundStyle(FipsNodeTheme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .macPlainButton()
                    .accessibilityIdentifier("setupSkip")
            }
            .padding(22)
            .background(FipsNodeTheme.panel, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: 440)
            .padding(24)
        }
        .accessibilityAddTraits(.isModal)
    }
}
