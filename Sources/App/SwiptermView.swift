import SwiftUI
import WebKit

/// The SwiptermKit page of the Linux tab: one tap pulls an arm64 OCI rootfs into `Documents/swipterm/root.ext4`
/// and boots it on the bundled no-JIT kernel, then one tap runs Xvfb + x11vnc + noVNC inside the guest and shows
/// the desktop in a WebView at the port SwiptermKit mirrors to 127.0.0.1:6080.
struct SwiptermScreen: View {
    @ObservedObject private var bridge = SwiptermBridge.shared
    @Environment(\.dismiss) private var dismiss
    @State private var reference = SwiptermBridge.defaultReference
    @State private var showDesktop = false
    @State private var reloadToken = 0

    private var installing: Bool {
        switch bridge.imagePhase {
        case .pulling, .building: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                imageSection
                machineSection
                desktopSection
                if !bridge.consoleLines.isEmpty || !bridge.desktopLog.isEmpty {
                    logSection
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(L10n.t("Linux VMM · SwiptermKit", "Linux VMM · SwiptermKit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { dismiss() }
                }
            }
            .sheet(isPresented: $showDesktop) { desktopSheet }
            .onChange(of: bridge.desktopLog.count) { _, _ in
                if bridge.desktopRunning, !showDesktop,
                   bridge.desktopLog.contains(where: { $0.contains("starting noVNC") }) {
                    showDesktop = true
                }
            }
        }
    }

    // MARK: Image

    private var imageSection: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: bridge.rootInstalled ? "internaldrive.fill" : "internaldrive")
                    .foregroundStyle(bridge.rootInstalled ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bridge.rootInstalled
                         ? L10n.t("Root-образ на місці (Documents/swipterm)", "The root image is in place (Documents/swipterm)")
                         : L10n.t("Root-образу ще немає", "No root image yet"))
                        .font(.subheadline.weight(.semibold))
                    Text(L10n.t("OCI arm64 → root.ext4 через LinuxRootImageBuilder", "OCI arm64 → root.ext4 through LinuxRootImageBuilder"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            TextField("debian:bookworm-slim", text: $reference)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())
                .disabled(installing || bridge.booting)
            if installing {
                if case .pulling(let fraction) = bridge.imagePhase {
                    ProgressView(value: fraction)
                } else if case .building(let fraction) = bridge.imagePhase {
                    ProgressView(value: fraction)
                }
            }
            Button {
                Task {
                    await bridge.installImage(reference: reference)
                }
            } label: {
                Label(installing
                      ? L10n.t("Завантажую й розпаковую…", "Downloading and unpacking…")
                      : L10n.t("Завантажити образ (OCI)", "Download the image (OCI)"),
                      systemImage: "arrow.down.circle.fill")
            }
            .disabled(installing || bridge.booting)
            if !bridge.imageStatus.isEmpty {
                Text(bridge.imageStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if bridge.rootInstalled && !bridge.booted {
                Button(role: .destructive) {
                    bridge.removeImage()
                } label: {
                    Label(L10n.t("Видалити root-образ", "Remove the root image"), systemImage: "trash")
                }
                .disabled(installing)
            }
        } header: {
            Text(L10n.t("Образ Linux (OCI / Docker rootfs)", "Linux image (OCI / Docker rootfs)"))
        } footer: {
            Text(L10n.t("Тягне arm64-шари з реєстру (Docker Hub для debian:… тощо) і збирає ext4 у Documents/swipterm. Ядро — вбудоване SwiptermKernel; у самому образі воно не потрібне. Вмісту образу тут немає — потрібна мережа й близько 1 ГБ вільного місця.",
                        "Pulls the arm64 layers from the registry (Docker Hub for debian:… and so on) and builds ext4 in Documents/swipterm. The kernel is the bundled SwiptermKernel, so the image needs none of its own. The image is not bundled — it needs a network and about 1 GB of free space.",
                        ru: "Тянет arm64-слои из реестра (Docker Hub для debian:… и т. п.) и собирает ext4 в Documents/swipterm. Ядро — встроенное SwiptermKernel, в самом образе оно не нужно. Образ не вшит — нужны сеть и около 1 ГБ свободного места.",
                        de: "Lädt die arm64-Ebenen aus der Registry (Docker Hub für debian:… usw.) und baut ext4 in Documents/swipterm. Der Kernel ist das eingebaute SwiptermKernel, das Image braucht keinen eigenen. Das Image ist nicht eingebaut – es braucht Netz und rund 1 GB freien Speicher."))
        }
    }

    // MARK: Machine

    private var machineSection: some View {
        Section {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.booted ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                Text(bridge.booting
                     ? L10n.t("Завантажую машину…", "Booting the machine…")
                     : (bridge.booted
                        ? L10n.t("Linux працює (managed, без init)", "Linux is running (managed, no init)")
                        : L10n.t("Машина зупинена", "The machine is stopped")))
                    .font(.subheadline.weight(.medium))
                Spacer()
                if bridge.booting { ProgressView().controlSize(.small) }
            }
            if !SwiptermBridge.hasNativeKernel {
                Text(L10n.t("У цій збірці немає SwiptermKernel: OCI-образ без власного ядра не завантажиться.",
                            "This build has no SwiptermKernel: an OCI image without its own kernel cannot boot."))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button {
                Task { await bridge.boot() }
            } label: {
                Label(bridge.booted
                      ? L10n.t("Перезапустити (спершу зупинити)", "Restart (stop first)")
                      : L10n.t("Завантажити Linux", "Boot Linux"),
                      systemImage: "play.circle.fill")
            }
            .disabled(!bridge.rootInstalled || bridge.booting || bridge.booted)
            if bridge.booted {
                Button(role: .destructive) {
                    bridge.shutdown()
                } label: {
                    Label(L10n.t("Зупинити машину", "Stop the machine"), systemImage: "stop.circle")
                }
            }
            if let error = bridge.lastError, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L10n.t("Машина без JIT", "Machine without JIT"))
        } footer: {
            Text(L10n.t("SwiptermKit — просторовий ARM64-VMM: ядро Linux працює інтерпретатором без JIT і без hypervisor-прав. Тому воно повільне, але не потребує ані підпису allow-jit, ані дебагера; JIT долучається лише тоді, коли його підготував дебагер.",
                        "SwiptermKit is a user-space ARM64 VMM: the Linux kernel runs through its interpreter with no JIT and no hypervisor entitlement. It is therefore slow, but it needs neither allow-jit signing nor a debugger; a JIT only joins when a debugger prepared one.",
                        ru: "SwiptermKit — пользовательская ARM64-VMM: ядро Linux работает интерпретатором без JIT и без hypervisor-прав. Поэтому оно медленное, но не требует ни подписи allow-jit, ни отладчика; JIT подключается лишь тогда, когда его подготовил отладчик.",
                        de: "SwiptermKit ist eine User-Space-ARM64-VMM: Der Linux-Kernel läuft im Interpreter ohne JIT und ohne Hypervisor-Rechte. Er ist deshalb langsam, braucht aber weder allow-jit-Signatur noch Debugger; ein JIT kommt nur hinzu, wenn ein Debugger es vorbereitet hat."))
        }
    }

    // MARK: Desktop

    private var desktopSection: some View {
        Section {
            Button {
                Task { await bridge.startDesktop() }
            } label: {
                Label(bridge.desktopPreparing
                      ? L10n.t("Готую робочий стіл…", "Preparing the desktop…")
                      : L10n.t("Увімкнути робочий стіл (Xvfb + noVNC)", "Start the desktop (Xvfb + noVNC)"),
                      systemImage: "desktopcomputer")
            }
            .disabled(!bridge.booted || bridge.desktopPreparing)
            if bridge.desktopRunning {
                Button {
                    reloadToken += 1
                    showDesktop = true
                } label: {
                    Label(L10n.t("Відкрити робочий стіл (noVNC)", "Open the desktop (noVNC)"), systemImage: "rectangle.on.rectangle")
                }
                Button(role: .destructive) {
                    bridge.shutdown()
                } label: {
                    Label(L10n.t("Зупинити машину разом із робочим столом", "Stop the machine with the desktop"), systemImage: "stop.circle")
                }
            }
            if let url = bridge.desktopURL {
                Text(url)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !bridge.desktopLog.isEmpty {
                let tail = bridge.desktopLog.suffix(8)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(tail.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color(white: 0.8))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.5)))
            }
        } header: {
            Text(L10n.t("Робочий стіл · Xvfb + x11vnc + noVNC", "Desktop · Xvfb + x11vnc + noVNC"))
        } footer: {
            Text(L10n.t("Один скрипт у гості: apt-get update, встановлення xvfb, x11vnc, noVNC, xterm і openbox, запуск Xvfb :1 і websockify на 6080. SwiptermKit дзеркалить порт гостя 6080 на 127.0.0.1:6080, і ця сторінка відкривається у вбудованому WebView. Потрібен Debian/Ubuntu-образ з apt і робочою мережею гостя; без JIT усе малюється інтерпретатором — повільно, це чесна межа, а не прихована.",
                        "One script inside the guest: apt-get update, install xvfb, x11vnc, noVNC, xterm and openbox, start Xvfb :1 and websockify on 6080. SwiptermKit mirrors the guest's port 6080 to 127.0.0.1:6080 and this page opens it in the built-in WebView. Needs a Debian/Ubuntu image with apt and working guest networking; with no JIT everything is drawn by the interpreter — slow, stated rather than hidden.",
                        ru: "Один скрипт в госте: apt-get update, установка xvfb, x11vnc, noVNC, xterm и openbox, запуск Xvfb :1 и websockify на 6080. SwiptermKit зеркалит порт гостя 6080 на 127.0.0.1:6080, и эта страница открывается во встроенном WebView. Нужен Debian/Ubuntu-образ с apt и рабочей сетью гостя; без JIT всё рисуется интерпретатором — медленно, это честная граница, а не скрытая.",
                        de: "Ein Skript im Gast: apt-get update, Installation von xvfb, x11vnc, noVNC, xterm und openbox, Start von Xvfb :1 und websockify auf 6080. SwiptermKit spiegelt den Gastport 6080 auf 127.0.0.1:6080, diese Seite öffnet ihn im eingebauten WebView. Nötig ist ein Debian/Ubuntu-Image mit apt und funktionierendem Gästenetz; ohne JIT zeichnet der Interpreter alles – langsam, offen gesagt."))
        }
    }

    // MARK: Logs

    private var logSection: some View {
        Section {
            if !bridge.consoleLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(bridge.consoleLines.suffix(30).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color(white: 0.82))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.5)))
            }
        } header: {
            Text(L10n.t("Консоль", "Console"))
        }
    }

    private var desktopSheet: some View {
        NavigationStack {
            Group {
                if let url = bridge.desktopURL.flatMap({ URL(string: $0) }) {
                    SwiptermWebView(url: url, reloadToken: reloadToken)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    Text(L10n.t("Робочий стіл ще не запущено.", "The desktop is not running yet."))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("noVNC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Закрити", "Close")) { showDesktop = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(L10n.t("Перезавантажити", "Reload"))
                }
            }
        }
    }
}

/// A plain WKWebView for the guest's noVNC page on `127.0.0.1:6080`.
struct SwiptermWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        context.coordinator.lastToken = reloadToken
        context.coordinator.lastURL = url
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastToken != reloadToken || context.coordinator.lastURL != url {
            context.coordinator.lastToken = reloadToken
            context.coordinator.lastURL = url
            uiView.load(URLRequest(url: url))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastToken = -1
        var lastURL: URL?
    }
}
