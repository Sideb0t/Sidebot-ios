import ActivityKit
import SwiftUI
import WidgetKit

struct SideBotActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SideBotActivityAttributes.self) { context in
            LockScreenView(state: context.state, startedAt: context.attributes.startedAt)
                .activityBackgroundTint(Color.black.opacity(0.88))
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
                    HStack(spacing: 8) {
                        if let expires = context.state.expiresAt {
                            Image(systemName: "timer").font(.caption2)
                            Text(expires, style: .timer).font(.caption2.monospacedDigit())
                        } else {
                            Text(context.attributes.startedAt, style: .timer).font(.caption2.monospacedDigit())
                        }
                        if let live = context.state.liveText, !live.isEmpty {
                            Text(live).font(.caption2).lineLimit(1)
                        }
                        Spacer()
                        Button(intent: RefreshSignatureIntent()) {
                            Label(L10n.t("Оновити", "Refresh"), systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "shippingbox.fill").foregroundStyle(.green)
                Text("SideBot").font(.headline)
                Spacer()
                Button(intent: RefreshSignatureIntent()) {
                    Label(L10n.t("Оновити", "Refresh"), systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.green.opacity(0.18)))
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                ExpiryBadge(days: state.certificateDays)
            }
            Text(state.status).font(.subheadline.weight(.medium))
            Text(state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            expiryLine
            if let live = state.liveText, !live.isEmpty {
                liveLine(live)
            }
            Divider().overlay(Color.white.opacity(0.1))
            HStack(spacing: 10) {
                SnakeBoardView(state: state, cell: 12)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Змійка", "Snake") + " · \(state.score)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(L10n.t("Яблуко: 🍎", "Apple: 🍎"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    directionPad
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 4) {
                Image(systemName: "clock").font(.caption2)
                Text(startedAt, style: .timer).font(.caption2.monospacedDigit())
                Spacer()
            }
            .foregroundStyle(.secondary)
        }
        .padding()
    }

    @ViewBuilder
    private var expiryLine: some View {
        HStack(spacing: 6) {
            Image(systemName: "calendar.badge.clock").font(.caption2).foregroundStyle(.orange)
            if let expires = state.expiresAt {
                Text(L10n.t("Зліт підпису:", "Signature lift-off:"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(expires, style: .timer)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.orange)
            } else if state.certificateDays >= 0 {
                Text(L10n.t("До кінця підпису \(state.certificateDays) дн.", "\(state.certificateDays) d until the signature ends."))
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                Text(L10n.t("Підпис: невідомо", "Signature: unknown"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func liveLine(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(.cyan)
            if let pct = state.livePct {
                ProgressView(value: Double(max(0, min(100, pct))), total: 100)
                    .progressViewStyle(.linear)
                    .tint(.cyan)
            }
        }
    }

    private var directionPad: some View {
        VStack(spacing: 3) {
            Button(intent: SnakeMoveIntent(direction: .up)) {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold))
                    .frame(width: 30, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            HStack(spacing: 3) {
                Button(intent: SnakeMoveIntent(direction: .left)) {
                    Image(systemName: "arrow.left").font(.system(size: 11, weight: .bold))
                        .frame(width: 30, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Button(intent: SnakeMoveIntent(direction: .down)) {
                    Image(systemName: "arrow.down").font(.system(size: 11, weight: .bold))
                        .frame(width: 30, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Button(intent: SnakeMoveIntent(direction: .right)) {
                    Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold))
                        .frame(width: 30, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.12)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// The 8×8 snake board: the snake in green (head brighter) and the bitten apple on its cell.
struct SnakeBoardView: View {
    let state: SideBotActivityAttributes.ContentState
    let cell: CGFloat

    var body: some View {
        let grid = SideBotActivityAttributes.ContentState.grid
        VStack(spacing: 1) {
            ForEach(0..<grid, id: \.self) { row in
                HStack(spacing: 1) {
                    ForEach(0..<grid, id: \.self) { column in
                        cellView(row * grid + column)
                    }
                }
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.35)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.08)))
    }

    @ViewBuilder
    private func cellView(_ index: Int) -> some View {
        let isHead = state.snake.last == index
        let isBody = state.snake.contains(index)
        let isApple = state.apple == index
        ZStack {
            RoundedRectangle(cornerRadius: cell * 0.22).fill(Color.white.opacity(0.045))
            if isApple {
                Text("🍎").font(.system(size: cell * 0.82)).minimumScaleFactor(0.5)
            } else if isBody {
                RoundedRectangle(cornerRadius: cell * 0.28)
                    .fill(isHead ? Color.green : Color.green.opacity(0.62))
            }
        }
        .frame(width: cell, height: cell)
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
