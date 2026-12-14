import SwiftUI
import WidgetKit

/// Lock-screen and home-screen widgets: certificate days and the background keep-alive mode.
/// Taps open `sidebot://` routes.
struct SideBotStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: SideBotSharedState.Snapshot
}

struct SideBotStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> SideBotStatusEntry {
        SideBotStatusEntry(date: Date(), snapshot: SideBotSharedState.Snapshot(certificateDays: 7,
                                                                              mode: KeepAliveMode.audio.rawValue,
                                                                              status: "SideBot",
                                                                              detail: "127.0.0.1:8080",
                                                                              appCount: 3,
                                                                              updatedAt: Date(),
                                                                              expiresAt: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (SideBotStatusEntry) -> Void) {
        completion(SideBotStatusEntry(date: Date(), snapshot: SideBotSharedState.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SideBotStatusEntry>) -> Void) {
        let entry = SideBotStatusEntry(date: Date(), snapshot: SideBotSharedState.read())
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(30 * 60))))
    }
}

struct SideBotStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SideBotStatus", provider: SideBotStatusProvider()) { entry in
            SideBotStatusView(entry: entry)
                .widgetURL(URL(string: "sidebot://open?tab=sidebot"))
        }
        .configurationDisplayName("SideBot")
        .description(L10n.t("Дні сертифіката та режим утримання фону.",
                            "Certificate days and the background keep-alive mode."))
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .systemSmall, .systemMedium])
    }
}

struct SideBotStatusView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SideBotStatusEntry

    private var days: Int {
        // Without an App Group the snapshot has no numbers; the profile inside the bundle still does.
        if entry.snapshot.certificateDays >= 0 { return entry.snapshot.certificateDays }
        return ProfileExpiry.current()?.days ?? -1
    }
    private var clockText: String? {
        if let clock = entry.snapshot.clock { return clock }
        guard entry.snapshot.certificateDays < 0, let profile = ProfileExpiry.current() else { return nil }
        return profile.text
    }
    private var daysText: String {
        if days < 0 { return "—" }
        if days == 0 { return L10n.t("0д", "0d") }
        return "\(days)\(L10n.t("д", "d"))"
    }
    private var daysColor: Color {
        guard days >= 0 else { return .secondary }
        if days <= 3 { return .red }
        if days <= 7 { return .orange }
        return .green
    }
    private var modeText: String { entry.snapshot.modeTitle }

    /// The ring's fill: 7 days or more is full, 0 is empty, unknown shows empty.
    private var ringValue: Double {
        guard days >= 0 else { return 0 }
        return min(Double(days), 7)
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            // Ring fills with the days left (7 → full, 0 → empty); big number in the middle, "SB" under it.
            Gauge(value: ringValue, in: 0...7) {
                Text("SB")
                    .font(.system(size: 8, weight: .semibold, design: .rounded))
            } currentValueLabel: {
                VStack(spacing: -1) {
                    Text(daysText)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.6)
                    if let clock = clockText {
                        Text(clock)
                            .font(.system(size: 8, weight: .medium, design: .rounded))
                            .minimumScaleFactor(0.6)
                    }
                }
            }
            .gaugeStyle(.accessoryCircular)
            .tint(daysColor)
            .widgetURL(URL(string: "sidebot://open?tab=settings"))

        case .accessoryInline:
            Text("SideBot · \(daysText) · \((KeepAliveMode(rawValue: entry.snapshot.mode) ?? .off).shortTitle)")
                .widgetURL(URL(string: "sidebot://refresh-all"))

        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "shippingbox.fill")
                    Text("SideBot · \(daysText)").font(.headline)
                }
                Text(modeText).font(.caption2).foregroundStyle(.secondary)
                Text(entry.snapshot.detail.isEmpty ? "—" : entry.snapshot.detail)
                    .font(.caption2.monospaced())
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .widgetURL(URL(string: "sidebot://open?tab=container"))

        case .systemMedium:
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("SideBot", systemImage: "shippingbox.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(daysText)
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundStyle(daysColor)
                    Text(L10n.t("до кінця сертифіката", "until the certificate expires"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    statusLine(icon: "waveform", text: modeText)
                    statusLine(icon: "square.stack.3d.up.fill",
                               text: L10n.t("\(entry.snapshot.appCount) додатків", "\(entry.snapshot.appCount) apps"))
                    statusLine(icon: "server.rack", text: entry.snapshot.detail.isEmpty ? "—" : entry.snapshot.detail)
                }
                .font(.caption2)
            }
            .containerBackground(for: .widget) { Color.black }
            .widgetURL(URL(string: "sidebot://refresh-all"))

        default:
            VStack(spacing: 6) {
                Image(systemName: "shippingbox.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                Text(daysText)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(daysColor)
                Text("SideBot · \(modeText)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .containerBackground(for: .widget) { Color.black }
            .widgetURL(URL(string: "sidebot://open?tab=sidebot"))
        }
    }

    private func statusLine(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(Theme.accent)
            Text(text).lineLimit(1)
        }
    }
}

/// `Theme` lives in the app; the widget only needs the one accent colour.
enum Theme {
    static let accent = Color(red: 0.28, green: 0.92, blue: 0.55)
}
