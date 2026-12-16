import SwiftUI

/// "This Mac": every drive with a usage bar and free space, like Explorer's This PC.
struct ThisMacView: View {
    let model: ExplorerWindowModel
    let tab: BrowserTab
    var onFocus: () -> Void = {}

    @State private var volumes = VolumeMonitor.shared
    @State private var usage: [URL: DriveUsage] = [:]
    /// The selected drive's path.
    @State private var selected: String?
    @FocusState private var isFocused: Bool

    private var local: [Location] { volumes.volumes.filter { usage[$0.url]?.isNetwork != true } }
    private var network: [Location] { volumes.volumes.filter { usage[$0.url]?.isNetwork == true } }

    var body: some View {
        TilePage(tab: tab, onFocus: onFocus, selected: $selected, isFocused: $isFocused) {
            section(L10n.text("Devices and drives"), local)
            if !network.isEmpty {
                section(L10n.text("Network locations"), network)
            }
        }
        .onKeyPress(.return) {
            guard let selected else { return .ignored }
            tab.navigate(to: URL(fileURLWithPath: selected))
            return .handled
        }
        // Free space changes as files are written; refresh while the page is open.
        .task(id: volumes.volumes.map(\.url)) {
            while !Task.isCancelled {
                let urls = volumes.volumes.map(\.url)
                usage = await Task.detached { DriveUsage.load(urls) }.value
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func section(_ title: String, _ drives: [Location]) -> some View {
        TileSection(title: title, items: drives) { drive in
            DriveTile(drive: drive, usage: usage[drive.url], isSelected: selected == drive.url.path)
                .tileClicks(drive.url.path, selected: $selected, isFocused: $isFocused) { tab.navigate(to: drive.url) }
                .driveActions(drive, model: model, tab: tab, volumes: volumes, offersFinder: true)
        }
    }
}

extension View {
    /// A drive tile's middle click, context menu, dropped files and hint.
    func driveActions(_ drive: Location, model: ExplorerWindowModel, tab: BrowserTab, volumes: VolumeMonitor, offersFinder: Bool) -> some View {
        onMiddleClick { model.newTab(url: drive.url, activate: false) }
            .contextMenu {
                Button(L10n.text("Open")) { tab.navigate(to: drive.url) }
                Button(L10n.text("Open in new tab")) { model.newTab(url: drive.url) }
                if offersFinder {
                    Button(L10n.text("Show in Finder")) { NSWorkspace.shared.open(drive.url) }
                }
                if drive.url.path != "/" {
                    Divider()
                    Button(L10n.text(volumes.isEjecting(drive) ? "Ejecting…" : "Eject")) { volumes.eject(drive) }
                        .disabled(volumes.isEjecting(drive))
                }
            }
            .folderDropTarget(drive.url)
            .hint(drive.url.path)
    }
}

/// Capacity of a mounted volume.
nonisolated struct DriveUsage: Equatable, Sendable {
    let total: Int64
    let available: Int64
    let isNetwork: Bool

    var used: Int64 { max(0, total - available) }
    var fractionUsed: Double { total > 0 ? Double(used) / Double(total) : 0 }

    static func load(_ urls: [URL]) -> [URL: DriveUsage] {
        var result: [URL: DriveUsage] = [:]
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeIsLocalKey,
        ]
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys), let total = values.volumeTotalCapacity else { continue }
            // "Important usage" counts purgeable space as free, matching Finder and Get Info.
            let important = values.volumeAvailableCapacityForImportantUsage ?? 0
            let available = important > 0 ? important : Int64(values.volumeAvailableCapacity ?? 0)
            result[url] = DriveUsage(total: Int64(total), available: available, isNetwork: values.volumeIsLocal == false)
        }
        return result
    }
}

struct DriveTile: View {
    let drive: Location
    let usage: DriveUsage?
    let isSelected: Bool

    private var freeSpace: String? {
        usage.map { L10n.format("%@ free of %@", Self.format($0.available), Self.format($0.total)) }
    }

    var body: some View {
        Tile(icon: FileIcons.icon(forPath: drive.url), iconSize: 48, title: drive.title, isSelected: isSelected, spacing: 5) {
            // Until the capacity is known, a faded bar and an empty line keep the tile's height.
            UsageBar(fraction: usage?.fractionUsed ?? 0)
                .opacity(usage == nil ? 0.4 : 1)
            Text(freeSpace ?? " ")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText.swiftUI)
                .lineLimit(1)
        }
        .accessibilityValue(freeSpace ?? "")
    }

    /// Same units as Finder (1 GB = 1,000,000,000 bytes).
    static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(L10n.locale))
    }
}

/// Explorer's drive bar: blue, turning red when the drive is over 90% full.
struct UsageBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.divider.swiftUI)
                Rectangle()
                    .fill(fraction > 0.9 ? Color(nsColor: .init(hex: 0xDA3B01)) : Theme.accent.swiftUI)
                    .frame(width: geometry.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 12)
        .overlay(Rectangle().strokeBorder(Theme.controlStroke.swiftUI, lineWidth: 1))
    }
}
