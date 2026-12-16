import SwiftUI

/// The "Network" page: SFTP sites, mounted network drives and file servers found on the local network.
struct NetworkView: View {
    let model: ExplorerWindowModel
    let tab: BrowserTab
    var onFocus: () -> Void = {}
    var sites: SFTPSites = .shared
    var connections: RemoteConnections = .shared
    var browser: NetworkBrowser = .shared
    var volumes: VolumeMonitor = .shared

    @State private var usage: [URL: DriveUsage] = [:]
    @State private var selected: String?
    @FocusState private var isFocused: Bool

    private var networkDrives: [Location] { volumes.volumes.filter { usage[$0.url]?.isNetwork == true } }

    var body: some View {
        TilePage(tab: tab, onFocus: onFocus, selected: $selected, isFocused: $isFocused) {
            HStack(spacing: 8) {
                Button {
                    model.networkSheet = .connect("")
                } label: {
                    Label(L10n.text("Connect to Server…"), systemImage: "server.rack")
                }
                .accessibilityIdentifier("connect-to-server")
                Button {
                    model.networkSheet = .site(SFTPSite(), connect: true)
                } label: {
                    Label(L10n.text("New SFTP Site…"), systemImage: "plus")
                }
                .accessibilityIdentifier("new-sftp-site")
            }
            .font(Theme.font)

            TileSection(title: L10n.text("SFTP sites"), items: sites.sites,
                        placeholder: L10n.text("Add a site to browse a server over SFTP.")) { site in
                tile(id: "site:\(site.id)", icon: FileIcons.network, title: site.title,
                     detail: connections.connected.contains(site.endpoint)
                        ? L10n.format("%@ · Connected", site.endpoint.displayName) : site.endpoint.displayName,
                     open: { model.openSite(site, in: tab) })
                    .onMiddleClick { model.openSiteInNewTab(site, activate: false) }
                    .contextMenu { siteMenu(site) }
            }

            TileSection(title: L10n.text("Network drives"), items: networkDrives,
                        placeholder: L10n.text("Connect to an SMB, AFP, NFS or WebDAV server to see its shares here.")) { drive in
                DriveTile(drive: drive, usage: usage[drive.url], isSelected: selected == drive.url.path)
                    .tileClicks(drive.url.path, selected: $selected, isFocused: $isFocused) { tab.navigate(to: drive.url) }
                    .driveActions(drive, model: model, tab: tab, volumes: volumes, offersFinder: false)
            }

            TileSection(title: L10n.text("On this network"), items: browser.servers,
                        placeholder: browser.isBrowsing ? L10n.text("Looking for file servers…") : L10n.text("No file servers found.")) { server in
                tile(id: "server:\(server.id)", icon: NSImage(named: NSImage.computerName) ?? FileIcons.network,
                     title: server.name, detail: server.protocols, open: { open(server) })
                    .contextMenu { serverMenu(server) }
            }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
        .task(id: volumes.volumes.map(\.url)) {
            let urls = volumes.volumes.map(\.url)
            usage = await Task.detached { DriveUsage.load(urls) }.value
        }
    }

    // MARK: Pieces

    private func tile(id: String, icon: NSImage, title: String, detail: String, open: @escaping () -> Void) -> some View {
        Tile(icon: icon, iconSize: 40, title: title, isSelected: selected == id, spacing: 3) {
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText.swiftUI)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .tileClicks(id, selected: $selected, isFocused: $isFocused, open: open)
        .accessibilityAction(named: L10n.text("Open"), open)
    }

    @ViewBuilder
    private func siteMenu(_ site: SFTPSite) -> some View {
        Button(L10n.text("Open")) { model.openSite(site, in: tab) }
        Button(L10n.text("Open in new tab")) { model.openSiteInNewTab(site) }
        Divider()
        Button(L10n.text("Edit…")) { model.networkSheet = .site(site, connect: false) }
        if connections.connected.contains(site.endpoint) {
            Button(L10n.text("Disconnect")) { Task { await connections.disconnect(site.endpoint) } }
        }
        Divider()
        Button(L10n.text("Remove Site")) {
            Task { await connections.disconnect(site.endpoint) }
            sites.remove(site)
        }
    }

    @ViewBuilder
    private func serverMenu(_ server: NetworkBrowser.Server) -> some View {
        if server.offersFileSharing {
            Button(L10n.text("Connect")) { connectToShares(server) }
        }
        if server.offersSFTP {
            Button(L10n.text("New SFTP Site…")) { addSite(for: server) }
        }
    }

    /// File sharing mounts through macOS; a computer with only SSH becomes a new SFTP site.
    private func open(_ server: NetworkBrowser.Server) {
        if server.offersFileSharing {
            connectToShares(server)
        } else {
            addSite(for: server)
        }
    }

    private func connectToShares(_ server: NetworkBrowser.Server) {
        guard let url = server.sharingURL else { return }
        model.openServerAddress(url.absoluteString, in: tab)
    }

    private func addSite(for server: NetworkBrowser.Server) {
        Task {
            var site = SFTPSite()
            site.name = server.name
            site.username = NSUserName()
            if let resolved = await NetworkBrowser.resolveSFTP(server) {
                site.host = resolved.host
                site.port = resolved.port
            }
            model.networkSheet = .site(site, connect: true)
        }
    }
}
