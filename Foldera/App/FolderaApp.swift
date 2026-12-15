import SwiftUI

@main
struct FolderaApp: App {
    @NSApplicationDelegateAdaptor private var delegate: FolderaAppDelegate

    init() {
        AppSettings.shared.applyTheme()
    }

    var body: some Scene {
        Group {
            WindowGroup {
                WindowWithModel(url: nil)
                    .environment(\.locale, L10n.locale)
            }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1180, height: 720)
            .restorationBehavior(UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState") ? .disabled : .automatic)

            // Archive windows open explicitly; restoring a nil scene value would open a duplicate folder window.
            WindowGroup(id: ArchiveWindows.id, for: URL.self) { $url in
                WindowWithModel(url: url)
                    .environment(\.locale, L10n.locale)
            }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 980, height: 620)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        }
        .commands {
            FolderaCommands()
        }

        Settings {
            SettingsView()
                .environment(\.locale, L10n.locale)
        }
    }
}

/// A window of folders, or of an archive. Its model is made once and kept here: building it in the scene's closure made
/// a new one (and a new folder load, kept in memory) every time SwiftUI re-ran that closure, such as on the first
/// navigation. With an archive, each load's result re-ran it again.
private struct WindowWithModel: View {
    let url: URL?
    @State private var model: ExplorerWindowModel?

    var body: some View {
        if let model {
            ExplorerWindow(model: model)
        } else {
            Color.clear.onAppear { model = ExplorerWindowModel(url: url ?? ExplorerWindowModel.defaultURL) }
        }
    }
}

final class FolderaAppDelegate: NSObject, NSApplicationDelegate {
    var editing: RemoteEditing = .shared
    /// Asks whether to quit with these files still pending. Replaced in tests.
    var confirm: @MainActor ([String]) -> Bool = FolderaAppDelegate.confirmQuit
    /// Answers a `.terminateLater`. Replaced in tests.
    var reply: @MainActor (Bool) -> Void = { NSApplication.shared.reply(toApplicationShouldTerminate: $0) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await InstallerDisk.ejectAfterInstall() }
    }

    /// Waits for current uploads, then warns when saved edits still need recovery after quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !editing.pendingFiles.isEmpty || editing.isUploading else { return .terminateNow }
        Task {
            await editing.uploadNow()
            let stillPending = editing.pendingFiles
            reply(stillPending.isEmpty || confirm(stillPending))
        }
        return .terminateLater
    }

    static func confirmQuit(_ files: [String]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.format("%lld edited server files haven’t been uploaded", files.count)
        alert.informativeText = files.prefix(5).joined(separator: "\n") + "\n\n"
            + L10n.text("If you quit now, these changes are kept in Server Files for recovery and won’t reach the server. Use Resume Recovered Edits after reopening Foldera.")
        alert.addButton(withTitle: L10n.text("Don’t Quit"))
        alert.addButton(withTitle: L10n.text("Quit Anyway"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        editing.prepareToQuit()
    }
}
