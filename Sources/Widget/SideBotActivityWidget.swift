import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

struct SideBotActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SideBotActivityAttributes.self) { context in
            LockScreenView(state: context.state, startedAt: context.attributes.startedAt)
                .activityBackgroundTint(Color.black.opacity(0.88))
                .activitySystemActionForegroundColor(.cyan)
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
                    if context.state.isPairing {
                        Text(context.state.formattedPairingCode)
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    } else if context.state.isInstalling {
                        Text("\(context.state.installPct ?? 0)%")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(.cyan)
                    } else {
                        ExpiryBadge(days: context.state.effectiveCertificateDays ?? -1,
                                    expired: context.state.isSignatureExpired)
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        if context.state.isPairing {
                            Text(L10n.t("Код спарювання", "Pairing code", ru: "Код спаривания", de: "Kopplungscode"))
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(L10n.t("Параметри → Режим розробника → Pair with SideBot",
                                        "Settings → Developer Mode → Pair with SideBot",
                                        ru: "Настройки → Режим разработчика → Pair with SideBot",
                                        de: "Einstellungen → Entwicklermodus → Pair with SideBot"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(context.state.isInstalling ? (context.state.installName ?? context.state.status) : context.state.status)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(context.state.isInstalling ? progressLine(context.state) : context.state.detail)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(context.state.isInstalling ? .cyan : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.isInstalling {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: Double(context.state.installPct ?? 0), total: 100)
                                .progressViewStyle(.linear)
                                .tint(.cyan)
                            HStack {
                                Text(context.state.status)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if let eta = context.state.installEta, eta > 0 {
                                    Text(etaText(eta))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.cyan)
                                }
                            }
                        }
                        .padding(.top, 2)
                    } else if context.state.isPairing {
                        HStack(spacing: 6) {
                            Image(systemName: "key.fill")
                                .font(.caption2)
                                .foregroundStyle(.cyan)
                            Text(L10n.t("Введіть цей код у Параметрах", "Type this code in Settings",
                                        ru: "Введите этот код в Настройках", de: "Gib diesen Code in den Einstellungen ein"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 2)
                    } else {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(daysLine(context.state))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(ExpiryBadge.color(for: context.state.effectiveCertificateDays ?? -1,
                                                                         expired: context.state.isSignatureExpired))
                                if let live = context.state.liveText, !live.isEmpty {
                                    Text(live).font(.caption2).foregroundStyle(.cyan).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            Button(intent: RefreshAllFromActivityIntent()) {
                                Label(L10n.t("Оновити всі", "Refresh all"), systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.bordered)
                            .tint(.green)
                        }
                        .padding(.top, 2)
                    }
                }
            } compactLeading: {
                BittenApple(size: 16)
            } compactTrailing: {
                if context.state.isPairing {
                    Text(context.state.formattedPairingCode)
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else if context.state.isInstalling {
                    Text("\(context.state.installPct ?? 0)%")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(.cyan)
                } else {
                    ExpiryBadge(days: context.state.effectiveCertificateDays ?? -1,
                                expired: context.state.isSignatureExpired, compact: true)
                }
            } minimal: {
                BittenApple(size: 16)
            }
            .widgetURL(URL(string: context.state.isPairing ? "sidebot://open?tab=settings"
                                      : (context.state.isInstalling ? "sidebot://open?tab=apps" : "sidebot://open?tab=container")))
        }
    }
}

private func progressLine(_ state: SideBotActivityAttributes.ContentState) -> String {
    let pct = max(0, min(100, state.installPct ?? 0))
    if let eta = state.installEta, eta > 0, pct < 100 { return "\(pct)% · \(etaText(eta))" }
    return "\(pct)%"
}

private func etaText(_ seconds: Int) -> String {
    if seconds >= 60 {
        let m = seconds / 60
        let s = seconds % 60
        return L10n.t("~\(m) хв \(s) с", "~\(m)m \(s)s")
    }
    return L10n.t("~\(seconds) с", "~\(seconds)s")
}

private func daysLine(_ state: SideBotActivityAttributes.ContentState) -> String {
    if state.isSignatureExpired {
        return L10n.t("Сертифікат прострочено", "Certificate expired",
                      ru: "Сертификат истёк", de: "Zertifikat abgelaufen")
    }
    if state.isSignatureMissing {
        return L10n.t("Сертифікат відсутній", "No signing certificate",
                      ru: "Сертификат отсутствует", de: "Kein Signaturzertifikat")
    }
    let days = state.effectiveCertificateDays ?? -1
    if days < 0 { return L10n.t("Підпис: невідомо", "Signature: unknown", ru: "Подпись: неизвестно", de: "Signatur: unbekannt") }
    if days == 0 { return L10n.t("Підпис: сьогодні", "Signature: today", ru: "Подпись: сегодня", de: "Signatur: heute") }
    return L10n.t("Залишилось \(days) дн. підпису", "\(days) d left on the signature",
                  ru: "Осталось \(days) дн. подписи", de: "Noch \(days) T. Signatur")
}

private struct LockScreenView: View {
    let state: SideBotActivityAttributes.ContentState
    let startedAt: Date

    var body: some View {
        if state.isPairing { pairingBody } else if state.isInstalling { installBody } else { idleBody }
    }

    /// The Wi-Fi self-pairing code, big enough to read on top of the Settings screen it has to be typed into.
    private var pairingBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                BittenApple(size: 20)
                Text("SideBot").font(.headline)
                Spacer()
                ExpiryBadge(days: state.effectiveCertificateDays ?? -1,
                            expired: state.isSignatureExpired)
            }
            HStack(spacing: 10) {
                Image(systemName: "key.fill")
                    .font(.title3)
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Код спарювання", "Pairing code", ru: "Код спаривания", de: "Kopplungscode"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(state.formattedPairingCode)
                        .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: 0)
            }
            Text(L10n.t("Введіть у Параметрах: Конфіденційність і безпека → Режим розробника → Pair with SideBot.",
                        "Enter in Settings: Privacy & Security → Developer Mode → Pair with SideBot.",
                        ru: "Введите в Настройках: Конфиденциальность и безопасность → Режим разработчика → Pair with SideBot.",
                        de: "Gib ihn in den Einstellungen ein: Datenschutz & Sicherheit → Entwicklermodus → Pair with SideBot."))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding()
    }

    private var installBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                BittenApple(size: 22)
                Text(state.installName ?? "SideBot")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text("\(state.installPct ?? 0)%")
                    .font(.title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(.cyan)
            }
            ProgressView(value: Double(max(0, min(100, state.installPct ?? 0))), total: 100)
                .progressViewStyle(.linear)
                .tint(.cyan)
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle").font(.caption2)
                Text(progressLine(state))
                    .font(.caption.monospacedDigit().weight(.semibold))
                Spacer()
                Text(state.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .foregroundStyle(.cyan)
            if let live = state.liveText, !live.isEmpty {
                Text(live).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding()
    }

    private var idleBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BittenApple(size: 20)
                Text("SideBot").font(.headline)
                Spacer()
                ExpiryBadge(days: state.effectiveCertificateDays ?? -1,
                            expired: state.isSignatureExpired)
                Button(intent: RefreshAllFromActivityIntent()) {
                    Label(L10n.t("Оновити всі", "Refresh all"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.green.opacity(0.18)))
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
            }
            Text(state.status).font(.subheadline.weight(.medium))
            Text(state.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            expiryLine
            if let live = state.liveText, !live.isEmpty {
                liveLine(live)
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
        if state.isSignatureExpired {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.red)
                Text(L10n.t("Сертифікат прострочено — потрібен новий профіль",
                            "Certificate expired — a new profile is needed",
                            ru: "Сертификат истёк — нужен новый профиль",
                            de: "Zertifikat abgelaufen — ein neues Profil ist nötig"))
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        } else if state.isSignatureMissing {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                Text(L10n.t("Сертифікат відсутній — імпортуйте .p12 або профіль",
                            "No certificate — import a .p12 or a profile",
                            ru: "Сертификат отсутствует — импортируйте .p12 или профиль",
                            de: "Kein Zertifikat — importiere eine .p12 oder ein Profil"))
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "calendar.badge.clock").font(.caption2).foregroundStyle(.orange)
                if let expires = state.expiresAt {
                    Text(L10n.t("Зліт підпису:", "Signature lift-off:"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(expires, style: .timer)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                } else if let days = state.effectiveCertificateDays {
                    Text(L10n.t("До кінця підпису \(days) дн.", "\(days) d until the signature ends.",
                                ru: "До конца подписи \(days) дн.", de: "Noch \(days) T. bis zum Ende der Signatur."))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text(L10n.t("Підпис: невідомо", "Signature: unknown", ru: "Подпись: неизвестно", de: "Signatur: unbekannt"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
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
    var expired: Bool = false
    var compact: Bool = false

    static func color(for days: Int, expired: Bool = false) -> Color {
        if expired { return .red }
        guard days >= 0 else { return .secondary }
        if days <= 3 { return .red }
        if days <= 7 { return .orange }
        return .green
    }

    var body: some View {
        let text: String = {
            if expired {
                return compact ? L10n.t("0 дн.", "0 d", ru: "0 дн.", de: "0 T.")
                               : L10n.t("прострочено", "expired", ru: "истёк", de: "abgelaufen")
            }
            if days < 0 { return "—" }
            if days == 0 {
                return compact ? L10n.t("0 дн.", "0 d", ru: "0 дн.", de: "0 T.")
                               : L10n.t("сьогодні", "today", ru: "сегодня", de: "heute")
            }
            return "\(days)" + L10n.t(" дн.", " d", ru: " дн.", de: " T.")
        }()
        Text(text)
            .font(compact ? .caption2.monospacedDigit().weight(.semibold) : .caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(Self.color(for: days, expired: expired))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

@main
struct SideBotActivityBundle: WidgetBundle {
    var body: some Widget {
        SideBotActivityWidget()
        SideBotStatusWidget()
    }
}
