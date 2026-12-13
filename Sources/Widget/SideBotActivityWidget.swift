import ActivityKit
import SwiftUI
import WidgetKit

struct SideBotActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SideBotActivityAttributes.self) { context in
            LockScreenView(state: context.state, startedAt: context.attributes.startedAt)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.green)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text("SideBot").font(.caption2).foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "shippingbox.fill").foregroundStyle(.green)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ExpiryBadge(days: context.state.certificateDays)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.status).font(.subheadline.weight(.semibold))
                        Text(context.state.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Image(systemName: "clock").font(.caption2)
                        Text(context.attributes.startedAt, style: .timer).font(.caption2.monospacedDigit())
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: "shippingbox.fill").foregroundStyle(.green)
            } compactTrailing: {
                ExpiryBadge(days: context.state.certificateDays, compact: true)
            } minimal: {
                Image(systemName: "shippingbox.fill").foregroundStyle(.green)
            }
            .widgetURL(URL(string: "sidebot://open?tab=container"))
        }
    }
}

private struct LockScreenView: View {
    let state: SideBotActivityAttributes.ContentState
    let startedAt: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "shippingbox.fill").foregroundStyle(.green)
                Text("SideBot").font(.headline)
                Spacer()
                ExpiryBadge(days: state.certificateDays)
            }
            Text(state.status).font(.subheadline.weight(.medium))
            Text(state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 4) {
                Image(systemName: "clock")
                Text(startedAt, style: .timer)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding()
    }
}

private struct ExpiryBadge: View {
    let days: Int
    var compact: Bool = false

    var body: some View {
        let text: String = {
            if days < 0 { return "—" }
            if days == 0 { return L10n.t("сьогодні", "today") }
            return "\(days)\(L10n.t("д", "d"))"
        }()
        Text(text)
            .font(compact ? .caption2.monospacedDigit() : .caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(color)
    }

    private var color: Color {
        guard days >= 0 else { return .secondary }
        if days <= 3 { return .red }
        if days <= 7 { return .orange }
        return .green
    }
}

@main
struct SideBotActivityBundle: WidgetBundle {
    var body: some Widget {
        SideBotActivityWidget()
        SideBotStatusWidget()
    }
}
