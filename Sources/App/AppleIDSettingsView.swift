import Combine
import SwiftUI
import UIKit

/// The Apple ID half of Settings: sign in with the account that signs the installs, answer Apple's 2FA code or
/// trusted-device choice, and see the session state — without hunting for the onboarding step in sidebot.html.
///
/// Everything here calls the same `AppleIDJobs.signIn` the page's «provision_start» calls: a GrandSlam sign-in
/// through an Anisette server, where Apple's question arrives through `SideBotApple.pending()` and the answer
/// goes back through `SideBotApple.answer(_:)`. The job id is the one `MiniappJobs.shared` publishes progress on.
struct AppleIDSettingsView: View {
    @EnvironmentObject private var model: SideBotModel

    @State private var appleID = SideBotApple.savedEmail ?? ""
    @State private var password = ""
    @State private var anisette = SideBotApple.anisetteURL
    @State private var udid = WebSettings.string("udid")
    @State private var job: String?
    @State private var status = ""
    @State private var text = ""
    @State private var need = ""
    @State private var jobPct = 0
    @State private var options: [[String: String]] = []
    @State private var code = ""
    @State private var answerHint = ""
    @State private var answerIsError = false
    @State private var promptKey = ""
    @State private var accountLine = SideBotApple.statusLine
    @State private var signedIn = SideBotApple.isSignedIn
    @State private var hasSaved = SideBotApple.savedEmail?.isEmpty == false

    private var running: Bool {
        job != nil && status != "done" && status != "failed"
    }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: signedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                    .foregroundStyle(signedIn ? Theme.accent : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(accountLine)
                        .font(.subheadline.weight(.semibold))
                    Text(signedIn
                         ? L10n.t("Сесія Apple активна — .ipa підписуються цим акаунтом", "The Apple session is active — .ipa files are signed with this account")
                         : L10n.t("Без входу .ipa не підписати", "Nothing can be signed without signing in"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            TextField("Apple ID (email)", text: $appleID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.emailAddress)
                .font(.footnote)
                .disabled(running)
            SecureField(L10n.t("Пароль Apple ID", "Apple ID password"), text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote)
                .disabled(running)
            TextField(L10n.t("Anisette-сервер", "Anisette server"), text: $anisette)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())
                .disabled(running)
            TextField(L10n.t("UDID (необов'язково)", "UDID (optional)"), text: $udid)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
                .disabled(running)

            Button {
                startSignIn()
            } label: {
                HStack(spacing: 8) {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "person.badge.key.fill")
                    }
                    Text(running
                         ? L10n.t("Входжу в Apple ID…", "Signing in to the Apple ID…")
                         : L10n.t("Увійти в Apple ID", "Sign in to the Apple ID"))
                        .font(.subheadline.weight(.semibold))
                }
            }
            .disabled(running || appleID.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)

            if hasSaved && !running {
                Button(role: .destructive) {
                    let result = SideBotApple.signOut()
                    refreshAccount()
                    answerHint = L10n.t("Вийшли з Apple ID: \(result)", "Signed out of the Apple ID: \(result)")
                    answerIsError = false
                } label: {
                    Label(L10n.t("Вийти з Apple ID", "Sign out of the Apple ID"), systemImage: "rectangle.portrait.and.arrow.right")
                }
            }

            // Live job state: the text Apple sent, the code field or the choice buttons, and the tail of the log.
            if job != nil || !status.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if running { ProgressView().controlSize(.small) }
                        Text(statusText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(status == "failed" ? Color.red : (status == "done" ? Theme.accent : Color.white.opacity(0.85)))
                        Spacer()
                        if !text.isEmpty && running {
                            Text("\(jobPct)%").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    if !text.isEmpty {
                        Text(text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if need == "need_2fa" {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Код 2FA від Apple (6 цифр):", "Apple's 2FA code (6 digits):"))
                        .font(.caption.weight(.semibold))
                    HStack(spacing: 8) {
                        TextField("123456", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 160)
                        Button(L10n.t("Надіслати код", "Send the code")) {
                            sendCode()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).count != 6)
                    }
                    if let pending = SideBotApple.pending(), !pending.text.isEmpty {
                        Text(pending.text).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            if need == "need_choice" || need == "need_revoke" || (!options.isEmpty && need != "need_2fa") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.t("Виберіть, що зробити:", "Choose what to do:"))
                        .font(.caption.weight(.semibold))
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        let value = option["value"] ?? ""
                        let label = option["label"] ?? value
                        Button {
                            sendChoice(value)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: value == "abort" ? "xmark.circle" : "chevron.right.circle")
                                    .font(.caption)
                                Text(label).font(.caption.weight(.medium))
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !answerHint.isEmpty {
                Text(answerHint)
                    .font(.caption)
                    .foregroundStyle(answerIsError ? Color.red : Theme.accent)
            }

            if !udid.isEmpty {
                Button {
                    UIPasteboard.general.string = udid
                    answerHint = L10n.t("UDID скопійовано", "UDID copied")
                    answerIsError = false
                } label: {
                    Label(L10n.t("Скопіювати UDID", "Copy the UDID"), systemImage: "doc.on.doc")
                }
                .font(.caption)
            }
        } header: {
            Text(L10n.t("Apple ID і 2FA", "Apple ID and 2FA"))
        } footer: {
            Text(L10n.t("Вхід відбувається на телефоні (GrandSlam через Anisette) — пароль іде лише Apple, у Keychain лишаються email і пароль для повторного входу. Коли Apple питає код, вибір пристрою чи відкликання сертифіката, поле й кнопки з'являються тут, поки джоб іде.",
                        "The sign-in runs on the phone (GrandSlam through Anisette) — the password goes only to Apple and stays in the Keychain for a later renewal. When Apple asks for a code, a device choice or a certificate revoke, the field and buttons appear here while the job runs.",
                        ru: "Вход выполняется на телефоне (GrandSlam через Anisette) — пароль уходит только Apple и остаётся в Keychain для повторного входа. Когда Apple спрашивает код, выбор устройства или отзыв сертификата, поле и кнопки появляются здесь, пока выполняется задача.",
                        de: "Die Anmeldung läuft auf dem Telefon (GrandSlam über Anisette) – das Passwort geht nur an Apple und bleibt für eine spätere Erneuerung im Schlüsselbund. Fragt Apple nach Code, Geräteauswahl oder Zertifikatswiderruf, erscheinen Feld und Schaltflächen hier, solange der Auftrag läuft."))
        }
        .task(id: job) {
            guard let job else { return }
            while !Task.isCancelled {
                await poll(job)
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        .onAppear {
            if appleID.isEmpty { appleID = SideBotApple.savedEmail ?? "" }
            if anisette.isEmpty { anisette = SideBotApple.anisetteURL }
            refreshAccount()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sideBotAnisetteChanged)) { _ in
            anisette = SideBotApple.anisetteURL
        }
    }

    private var statusText: String {
        switch status {
        case "done": return L10n.t("Готово", "Done")
        case "failed": return L10n.t("Не вдалося", "Failed")
        case "need_2fa": return L10n.t("Apple чекає код 2FA", "Apple is waiting for the 2FA code")
        case "need_choice": return L10n.t("Apple чекає вибір способу", "Apple is waiting for a method choice")
        case "need_revoke": return L10n.t("Apple питає про сертифікат", "Apple asks about a certificate")
        case "running", "": return L10n.t("Виконується…", "Working…")
        default: return status
        }
    }

    private func refreshAccount() {
        let account = SideBotApple.state()
        signedIn = account.signedIn
        accountLine = SideBotApple.statusLine
        hasSaved = SideBotApple.savedEmail?.isEmpty == false
        if let saved = SideBotApple.savedEmail, !saved.isEmpty, appleID.isEmpty { appleID = saved }
        if let id = WebSettings.string("udid").nilIfEmpty { udid = id }
    }

    private func startSignIn() {
        answerHint = ""
        answerIsError = false
        status = "running"
        text = L10n.t("Вхід в Apple ID…", "Signing in to the Apple ID…")
        need = ""
        options = []
        promptKey = ""
        code = ""
        let reply = AppleIDJobs.signIn(label: "", appleID: appleID, password: password,
                                      anisetteURL: anisette, udid: udid)
        if let ok = reply["ok"] as? Bool, !ok {
            status = "failed"
            text = (reply["text"] as? String) ?? L10n.t("Не вдалося почати вхід.", "Could not start the sign-in.")
            answerHint = text
            answerIsError = true
            return
        }
        password = ""
        job = reply["job"] as? String
        if let started = reply["text"] as? String { text = started }
        if job == nil {
            status = "failed"
            text = L10n.t("Сервер не повернув джоб.", "No job id came back.")
        }
    }

    private func poll(_ id: String) async {
        guard let payload = MiniappJobs.shared.statusPayload(id) else { return }
        let newStatus = (payload["status"] as? String) ?? ""
        let newText = (payload["text"] as? String) ?? ""
        let newPct = (payload["pct"] as? Int) ?? 0
        let newNeed = (payload["need"] as? String) ?? ""
        let newOptions = (payload["options"] as? [[String: String]]) ?? []
        let optionKey = newOptions.map { "\($0["value"] ?? "")|\($0["label"] ?? "")" }.joined(separator: ",")
        let key = "\(newNeed)|\(newText)|\(optionKey)"
        status = newStatus
        text = newText
        if newPct > 0 { jobPct = newPct }
        need = newNeed
        options = newOptions
        if key != promptKey {
            promptKey = key
            // A new question from Apple: a fresh code field, and a chooser only when options arrived.
            code = ""
            answerHint = ""
            answerIsError = false
        }
        if newStatus == "done" {
            refreshAccount()
            if answerHint.isEmpty {
                answerHint = newText.isEmpty ? L10n.t("Готово", "Done") : newText
                answerIsError = false
            }
            job = nil
        } else if newStatus == "failed" {
            refreshAccount()
            answerHint = newText.isEmpty ? L10n.t("Не вдалося", "Failed") : newText
            answerIsError = true
            job = nil
        }
    }

    private func sendCode() {
        let digits = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.count == 6, digits.allSatisfy(\.isNumber) else {
            answerHint = L10n.t("Код — 6 цифр.", "The code is 6 digits.")
            answerIsError = true
            return
        }
        let accepted = SideBotApple.answer("code:\(digits)")
        if accepted {
            if let job { MiniappJobs.shared.setNeed(job, "") }
            answerHint = L10n.t("Код надіслано Apple", "The code was sent to Apple")
            answerIsError = false
            code = ""
            need = ""
            options = []
            status = "running"
        } else {
            answerHint = L10n.t("Нічого не чекає на відповідь: спробуйте ще раз.", "Nothing is waiting for an answer: try again.")
            answerIsError = true
        }
    }

    private func sendChoice(_ value: String) {
        guard !value.isEmpty else { return }
        let accepted = SideBotApple.answer(value)
        if accepted {
            if let job { MiniappJobs.shared.setNeed(job, "") }
            answerHint = L10n.t("Вибір надіслано Apple", "The choice was sent to Apple")
            answerIsError = false
            need = ""
            options = []
            status = "running"
        } else {
            answerHint = L10n.t("Нічого не чекає на відповідь: спробуйте ще раз.", "Nothing is waiting for an answer: try again.")
            answerIsError = true
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
