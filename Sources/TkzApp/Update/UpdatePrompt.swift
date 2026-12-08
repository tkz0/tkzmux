// UpdatePrompt — what "Check for Updates…" says once the check has answered.
//
// The sidebar card is the quiet surface: the timer's checks only ever add or clear it. A check the
// user asked for has to answer out loud, including "you're up to date" and "GitHub could not be
// reached", which the card never shows. The wording and the buttons are a pure function of the
// check's result and the store's `UpdateState`, so the tests read them without an `NSAlert`; the
// buttons map onto the card's own `UpdateAction`s, so the alert and the card run the same code.

import TkzCore

struct UpdatePrompt: Equatable {
    struct Button: Equatable {
        var title: String
        /// `nil` closes the alert and does nothing else.
        var action: UpdateAction?
    }

    var title: String
    var message: String
    /// In alert order: the first is the default (Return), the last is the cancel (Esc).
    var buttons: [Button]

    static func make(
        result: UpdateChecker.CheckResult, running: String, update: UpdateState
    ) -> UpdatePrompt {
        let ok = Button(title: "OK", action: nil)
        let later = Button(title: "Later", action: nil)
        switch result {
        case .unreachable:
            return UpdatePrompt(
                title: "Couldn\u{2019}t check for updates",
                message: "GitHub could not be reached. Check your connection and try again.",
                buttons: [ok])
        case .upToDate:
            return UpdatePrompt(
                title: "You\u{2019}re up to date",
                message: "tkzmux \(running) is the newest version.",
                buttons: [ok])
        case .available(let available):
            switch update.phase {
            case .running:
                return UpdatePrompt(
                    title: "Updating to tkzmux \(available.version)\u{2026}",
                    message: "Homebrew is installing it now. The card in the sidebar shows how far it has got.",
                    buttons: [ok])
            case .restartReady(let installed):
                return UpdatePrompt(
                    title: "tkzmux \(installed) is installed",
                    message: "Restart to finish updating. Every session\u{2019}s shell closes; the rows are kept, and \u{2318}R resumes the agent.",
                    buttons: [Button(title: "Restart to Update", action: .restart), later])
            case .idle, .notInHomebrewYet, .failed:
                let title = "tkzmux \(available.version) is available"
                let message = "You have \(running)."
                if update.canUpgradeInPlace {
                    return UpdatePrompt(
                        title: title, message: message,
                        buttons: [
                            Button(title: "Update via Homebrew", action: .upgrade),
                            Button(title: "What\u{2019}s New", action: .openReleasePage),
                            later,
                        ])
                }
                return UpdatePrompt(
                    title: title, message: message + " Download it from the release page.",
                    buttons: [Button(title: "Open Release Page", action: .openReleasePage), later])
            }
        }
    }
}
