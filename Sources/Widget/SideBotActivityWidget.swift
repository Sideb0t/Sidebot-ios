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
                        BittenApple(size: 15)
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
                // The snake is playable right here, next to «Оновити», and not only on the Lock Screen.
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(alignment: .center, spacing: 10) {
                        SnakeBoardView(state: context.state, cell: 8)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                Image(systemName: "timer").font(.system(size: 9))
                                if let expires = context.state.expiresAt {
                                    Text(expires, style: .timer).font(.caption2.monospacedDigit())
                                } else {
                                    Text(context.attributes.startedAt, style: .timer).font(.caption2.monospacedDigit())
                                }
                                BittenApple(size: 10)
                                Text("\(context.state.score)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                if let live = context.state.liveText, !live.isEmpty {
                                    Text(live).font(.caption2).foregroundStyle(.cyan).lineLimit(1)
                                }
                            }
                            .foregroundStyle(.secondary)
                            SnakeDirectionPad(buttonWidth: 36, buttonHeight: 26, spacing: 5)
                        }
                        Spacer(minLength: 0)
                        Button(intent: RefreshSignatureIntent()) {
                            Label(L10n.t("Оновити", "Refresh"), systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
                    }
                    .padding(.top, 2)
                }
            } compactLeading: {
                BittenApple(size: 16)
            } compactTrailing: {
                ExpiryBadge(days: context.state.certificateDays, compact: true)
            } minimal: {
                BittenApple(size: 16)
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
                BittenApple(size: 20)
                Text("SideBot").font(.headline)
                Spacer()
                Button(intent: RefreshSignatureIntent()) {
                    Label(L10n.t("Оновити", "Refresh"), systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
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
            HStack(alignment: .center, spacing: 14) {
                SnakeBoardView(state: state, cell: 14)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text(L10n.t("Змійка", "Snake"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        BittenApple(size: 12)
                        Text("\(state.score)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(.green)
                    }
                    Text(L10n.t("Яблуко — надкушене, веди змійку до нього.", "The apple is bitten — steer the snake to it."))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    SnakeDirectionPad(buttonWidth: 46, buttonHeight: 34, spacing: 6)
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
}

/// The four directions, big enough for a thumb: a 46×34 key on the Lock Screen, 40×27 in the Dynamic Island, with a
/// real gap between them instead of the old 30×22 buttons that sat edge to edge.
struct SnakeDirectionPad: View {
    var buttonWidth: CGFloat = 46
    var buttonHeight: CGFloat = 34
    var spacing: CGFloat = 6

    var body: some View {
        VStack(spacing: spacing) {
            key(.up, systemImage: "arrow.up")
            HStack(spacing: spacing) {
                key(.left, systemImage: "arrow.left")
                key(.down, systemImage: "arrow.down")
                key(.right, systemImage: "arrow.right")
            }
        }
    }

    private func key(_ direction: SnakeDirection, systemImage: String) -> some View {
        Button(intent: SnakeMoveIntent(direction: direction)) {
            Image(systemName: systemImage)
                .font(.system(size: min(15, buttonHeight * 0.42), weight: .bold))
                .frame(width: buttonWidth, height: buttonHeight)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.white.opacity(0.10)))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }
}

/// The 8×8 board: an even dark grid, the neon segmented snake with eyes on its head, and the bitten apple drawn as a
/// vector (body, bite, stem, leaf) instead of a emoji square.
struct SnakeBoardView: View {
    let state: SideBotActivityAttributes.ContentState
    let cell: CGFloat

    private var grid: Int { SideBotActivityAttributes.ContentState.grid }
    private var step: CGFloat { cell + 1 }
    private var inset: CGFloat { 4 }
    private var board: CGFloat { CGFloat(grid) * step - 1 + 2 * inset }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.black.opacity(0.55))
            gridLines
            if state.apple >= 0 && state.apple < grid * grid {
                BittenApple(size: cell * 0.92)
                    .offset(x: inset + CGFloat(state.apple % grid) * step + (cell - cell * 0.92) / 2,
                            y: inset + CGFloat(state.apple / grid) * step + (cell - cell * 0.92) / 2)
            }
            ForEach(Array(state.snake.indices), id: \.self) { index in
                segment(index)
            }
        }
        .frame(width: board, height: board)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(Color.white.opacity(0.08)))
    }

    /// Faint one-point grid, so the board reads as a board without competing with the snake.
    private var gridLines: some View {
        Path { path in
            for line in 1..<grid {
                let offset = inset + CGFloat(line) * step - 1
                path.move(to: CGPoint(x: offset, y: inset))
                path.addLine(to: CGPoint(x: offset, y: board - inset))
                path.move(to: CGPoint(x: inset, y: offset))
                path.addLine(to: CGPoint(x: board - inset, y: offset))
            }
        }
        .stroke(Color.white.opacity(0.055), lineWidth: 0.5)
    }

    @ViewBuilder
    private func segment(_ index: Int) -> some View {
        let isHead = state.snake.last == index
        let headX = inset + CGFloat(index % grid) * step
        let headY = inset + CGFloat(index / grid) * step
        RoundedRectangle(cornerRadius: cell * 0.30, style: .continuous)
            .fill(LinearGradient(colors: isHead
                                 ? [Color(red: 0.55, green: 1.0, blue: 0.55), Color(red: 0.15, green: 0.9, blue: 0.45)]
                                 : [Color(red: 0.20, green: 0.92, blue: 0.52).opacity(0.92),
                                    Color(red: 0.08, green: 0.62, blue: 0.36).opacity(0.92)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: cell, height: cell)
            .overlay(
                RoundedRectangle(cornerRadius: cell * 0.30, style: .continuous)
                    .stroke(isHead ? Color.white.opacity(0.55) : Color.white.opacity(0.12), lineWidth: isHead ? 1 : 0.5)
            )
            .shadow(color: isHead ? Color.green.opacity(0.85) : Color.green.opacity(0.28),
                    radius: isHead ? cell * 0.42 : cell * 0.12)
            .overlay(eyes(isHead ? state.direction : -1, cell: cell))
            .offset(x: headX, y: headY)
    }

    /// Two eyes that look the way the snake is going (0 up, 1 right, 2 down, 3 left).
    @ViewBuilder
    private func eyes(_ direction: Int, cell: CGFloat) -> some View {
        if direction >= 0 {
            let eye = max(1.6, cell * 0.20)
            let shift = cell * 0.16
            let dx: CGFloat = direction == 1 ? shift : (direction == 3 ? -shift : 0)
            let dy: CGFloat = direction == 2 ? shift : (direction == 0 ? -shift : 0)
            HStack(spacing: cell * 0.20) {
                eyeDot(size: eye)
                eyeDot(size: eye)
            }
            .rotationEffect(direction == 0 || direction == 2 ? .degrees(90) : .degrees(0))
            .offset(x: dx, y: dy)
            .frame(width: cell, height: cell)
            .allowsHitTesting(false)
        }
    }

    private func eyeDot(size: CGFloat) -> some View {
        ZStack {
            Circle().fill(Color.white)
            Circle().fill(Color(red: 0.03, green: 0.10, blue: 0.05)).frame(width: size * 0.52, height: size * 0.52)
        }
        .frame(width: size, height: size)
    }
}

/// A bitten apple in vector: body with an even-odd bite cut out of its right side, a stem and a leaf.
struct BittenApple: View {
    let size: CGFloat

    private var appleRed: Color { Color(red: 1.0, green: 0.26, blue: 0.34) }

    var body: some View {
        ZStack {
            Path { path in
                path.addEllipse(in: CGRect(x: size * 0.02, y: size * 0.16, width: size * 0.92, height: size * 0.84))
                // The bite: the second ellipse is a hole (even-odd), so it cuts into the body from the right.
                path.addEllipse(in: CGRect(x: size * 0.66, y: size * 0.20, width: size * 0.52, height: size * 0.52))
            }
            .fill(appleRed, style: FillStyle(eoFill: true))
            // Highlight, so the fruit reads as round even at 10 pt.
            Ellipse()
                .fill(Color.white.opacity(0.28))
                .frame(width: size * 0.22, height: size * 0.30)
                .rotationEffect(.degrees(-18))
                .offset(x: -size * 0.20, y: -size * 0.08)
            Path { path in
                path.move(to: CGPoint(x: size * 0.50, y: size * 0.20))
                path.addQuadCurve(to: CGPoint(x: size * 0.58, y: size * 0.02),
                                  control: CGPoint(x: size * 0.50, y: size * 0.06))
            }
            .stroke(Color(red: 0.62, green: 0.42, blue: 0.22),
                    style: StrokeStyle(lineWidth: max(1, size * 0.09), lineCap: .round))
            Ellipse()
                .fill(Color(red: 0.40, green: 0.86, blue: 0.42))
                .frame(width: size * 0.34, height: size * 0.17)
                .rotationEffect(.degrees(-28))
                .offset(x: size * 0.22, y: -size * 0.04)
        }
        .frame(width: size, height: size)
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
