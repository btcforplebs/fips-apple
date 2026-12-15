import Foundation

/// The VPN profile and the tunnel it runs, as ConfigSync sees them
/// (TunnelSource on iOS and macOS, a fake in the tests).
@MainActor
protocol ConfigTarget: AnyObject {
    /// The YAML the profile holds, or nil when there is no profile yet.
    func profileYAML() async -> String?
    /// Whether a tunnel is up, or coming up, with the profile's YAML.
    func tunnelRunning() async -> Bool
    /// Write `yaml` into the profile.
    func saveProfile(_ yaml: String) async
    /// Stop and start the tunnel so it reads the profile again.
    func restartTunnel() async
}

/// A saved config reaches the running tunnel (Tom, FIPS-MAIN fe0d8ab5).
///
/// The tunnel reads its YAML from the VPN profile only when it starts. A
/// starter upgrade (v4 to v5) at launch, or a Settings edit, used to land in
/// the app's defaults while the tunnel kept the old YAML, so a v4 tunnel had
/// no public-node links until someone turned FIPS off and on.
enum ConfigSync {
    enum Action: Equatable {
        /// No profile yet (the first start writes it), or it already holds the YAML.
        case none
        /// The profile gets the YAML; the next start uses it.
        case saveProfile
        /// The profile gets the YAML and the running tunnel restarts on it.
        case saveAndRestart
    }

    static func action(profileYAML: String?, savedYAML: String, running: Bool) -> Action {
        guard let profileYAML, profileYAML != savedYAML else { return .none }
        return running ? .saveAndRestart : .saveProfile
    }

    /// Bring the profile, and a running tunnel, onto `yaml`.
    @MainActor
    @discardableResult
    static func apply(_ yaml: String, to target: ConfigTarget) async -> Action {
        let act = action(profileYAML: await target.profileYAML(), savedYAML: yaml,
                         running: await target.tunnelRunning())
        switch act {
        case .none: break
        case .saveProfile: await target.saveProfile(yaml)
        case .saveAndRestart:
            await target.saveProfile(yaml)
            await target.restartTunnel()
        }
        return act
    }
}
