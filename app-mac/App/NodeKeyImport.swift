import SwiftUI
import NetworkExtension
import FipsNodeKeys
import FipsNodeSettings

/// The Mac's "Use an Existing Node Key…" (app menu): paste the node key of
/// another FIPS node so this Mac takes over that node's address. Node keys
/// only. The import and the ask-before-replacing are FipsNodeKeys'
/// NodeKeyModel (`importKey`, then `confirmReplace`); this is the Mac's page.
/// Nothing here logs or prints a key: the pasted text lives in the field
/// until Import, then the field is cleared.
enum NodeKeyImportWords {
    static let menuItem = "Use an Existing Node Key…"
    static let title = "Use an existing node key"
    static let intro = "Give this Mac the address of another FIPS node by pasting that node's key. A node key starts with nsec1."
    static let nodeOnly = "Node keys only. A node key is a FIPS node's own key, made by FIPS Node. It is not a Nostr account key: never paste an account key here."
    static let oneAtATime = "Turn the other node off first. Two nodes running one key fight over the same address."
    static let field = "Node key (nsec1…)"
    static let importButton = "Import"
    static let thisMac = "This Mac's node"
    static let confirmTitle = "Replace this Mac's node key?"
    static let replace = "Replace"
    static let cancel = "Cancel"
    static let noKey = "The node key cannot be read right now."

    /// Every line the page and its confirm can show, for the wording test.
    static var all: [String] {
        [menuItem, title, intro, nodeOnly, oneAtATime, field, importButton, thisMac,
         confirmTitle, replace, cancel, noKey,
         confirmMessage(new: "npub1new", current: "npub1old"), confirmMessage(new: nil, current: nil)]
    }

    /// What the confirm says: the address this Mac takes, the one it drops.
    static func confirmMessage(new: String?, current: String?) -> String {
        var parts: [String] = []
        if let new { parts.append("This Mac becomes \(new).") }
        if let current {
            parts.append("Its address now, \(current), goes away: devices that know it must add the new one.")
        } else {
            parts.append("Its current address goes away: devices that know it must add the new one.")
        }
        parts.append("The current key is gone unless you saved it. If FIPS is on, it restarts.")
        return parts.joined(separator: " ")
    }
}

/// After a new key is saved, the tunnel restarts so it runs the new key.
enum KeyRestart {
    /// Restart in every state that has the tunnel up or coming up: each one
    /// read the old key at start. Off (or no profile) stays off.
    static func needed(_ status: NEVPNStatus) -> Bool {
        switch status {
        case .connected, .connecting, .reasserting: return true
        case .disconnected, .disconnecting, .invalid: return false
        @unknown default: return false
        }
    }

    /// What the app says when that restart failed: FIPS may now be off.
    static func problem(_ error: Error) -> String {
        "The new node key is saved, but FIPS could not restart on it (\(error.localizedDescription)). Turn FIPS on again."
    }
}

/// The page. `npubFor` is the engine's FipsNodeNpub in the app, and a
/// stand-in in tests.
struct NodeKeyImportView: View {
    @ObservedObject var model: NodeKeyModel
    let npubFor: (NodeKey) -> String?
    /// The app's switch problem: a restart on the new key that failed.
    var restartProblem: String? = nil
    @State private var pasted = ""

    var body: some View {
        Form {
            Section {
                if let npub = model.npub {
                    LabeledContent(NodeKeyImportWords.thisMac) {
                        Text(npub).font(.footnote.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("nodeKeyImport.npub")
                    }
                } else if model.key == nil {
                    Text(NodeKeyImportWords.noKey).foregroundStyle(FipsNodeTheme.amber)
                }
            } footer: {
                Text(NodeKeyImportWords.intro)
            }

            Section {
                SecureField(NodeKeyImportWords.field, text: $pasted)
                    .font(.footnote.monospaced())
                    .autocorrectionDisabled()
                    .onSubmit(importPasted)
                    .accessibilityIdentifier("nodeKeyImport.field")
                HStack {
                    Spacer()
                    Button(NodeKeyImportWords.importButton, action: importPasted)
                        .keyboardShortcut(.defaultAction)
                        .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("nodeKeyImport.import")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(NodeKeyImportWords.nodeOnly)
                    Text(NodeKeyImportWords.oneAtATime)
                }
            }

            if let message = model.message {
                Section { Text(message).foregroundStyle(FipsNodeTheme.amber) }
            }
            if let restartProblem {
                Section { Text(restartProblem).foregroundStyle(FipsNodeTheme.amber) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(NodeKeyImportWords.title)
        .confirmationDialog(
            NodeKeyImportWords.confirmTitle,
            isPresented: Binding(
                get: { model.pending != nil },
                set: { if !$0 { model.cancelReplace() } }),
            titleVisibility: .visible
        ) {
            Button(NodeKeyImportWords.replace, role: .destructive) { model.confirmReplace() }
            Button(NodeKeyImportWords.cancel, role: .cancel) { model.cancelReplace() }
        } message: {
            Text(NodeKeyImportWords.confirmMessage(new: pendingNpub, current: model.npub))
        }
        // A replace left waiting when the window closes is dropped, not kept.
        .onDisappear { model.cancelReplace() }
    }

    private var pendingNpub: String? {
        switch model.pending {
        case .imported(let k)?, .generated(let k)?: return npubFor(k)
        case nil: return nil
        }
    }

    private func importPasted() {
        let text = pasted
        pasted = ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.importKey(text)
    }
}
