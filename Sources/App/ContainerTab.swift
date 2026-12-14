import SwiftUI
import UniformTypeIdentifiers

struct ContainerTab: View {
    @EnvironmentObject private var model: SideBotModel
    @State private var showImporter = false
    @State private var jitDefault = false
    @State private var pendingDelete: GuestApp?
    @State private var showAppStore = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        importCard
                        statusCard
                        if model.installed.isEmpty {
                            emptyCard
                        } else {
                            ForEach(model.installed) { app in
                                GuestRow(app: app, jitDefault: $jitDefault) {
                                    pendingDelete = app
                                }
                            }
                        }
                        footer
                    }
                    .padding(16)
                }
            }
            .navigationTitle(L10n.t("Контейнер", "Container"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        model.selectedTab = .appStore
                    } label: {
                        Label("App Store", systemImage: "bag")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Toggle(isOn: $jitDefault) {
                            Text("JIT").font(.caption.monospaced())
                        }
                        .toggleStyle(.button)
                        Button {
                            model.sheet = .android
                        } label: {
                            Image(systemName: "cube.transparent")
                        }
                        Button {
                            model.sheet = .settings
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                    }
                }
            }
            .sheet(isPresented: $showAppStore) {
                BundledPageScreen(page: "appstore.html", title: "App Store")
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        if let error = await self.model.install(fileURL: url) {
                            self.model.errorMessage = error
                        }
                    }
                case .failure(let error):
                    model.errorMessage = error.localizedDescription
                }
            }
            .confirmationDialog(L10n.t("Видалити \(pendingDelete?.displayName ?? "")?",
                                       "Remove \(pendingDelete?.displayName ?? "")?"),
                                isPresented: Binding(get: { pendingDelete != nil },
                                                     set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button(L10n.t("Видалити", "Remove"), role: .destructive) {
                    if let app = pendingDelete { model.remove(app) }
                    pendingDelete = nil
                }
                Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { pendingDelete = nil }
            } message: {
                Text(L10n.t("Дані додатка (контейнер) залишаться.", "The app's data container is kept."))
            }
            .alert(L10n.t("Помилка", "Error"),
                   isPresented: Binding(get: { model.errorMessage != nil },
                                        set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
    }

    private var importCard: some View {
        Button {
            showImporter = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Імпорт .ipa", "Import .ipa"))
                        .font(.headline)
                    Text(L10n.t("Підпис вашим .p12 і запуск у LiveProcess", "Signed with your .p12, run in LiveProcess"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView() }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.guestStatus.isFailure ? Color.red : Theme.accent)
                    .frame(width: 8, height: 8)
                Text(model.guestStatus.text)
                    .font(.footnote.weight(.medium))
                Spacer()
            }
            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card.opacity(0.7)))
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(L10n.t("Контейнер порожній", "The container is empty"))
                .font(.headline)
            Text(L10n.t("Завантажте .ipa у Файли або надішліть команду sidebot://install?url=…",
                        "Put an .ipa in Files or send sidebot://install?url=…"))
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
    }

    private var footer: some View {
        Text(L10n.t("Знайдено \(model.installed.count) додатків · сертифікат: \(model.certificate?.teamID ?? "не імпортовано")",
                    "\(model.installed.count) app(s) · certificate: \(model.certificate?.teamID ?? "not imported")"))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.top, 6)
    }
}

private extension SideBotModel.GuestStatus {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct GuestRow: View {
    let app: GuestApp
    @Binding var jitDefault: Bool
    let onDelete: () -> Void
    @EnvironmentObject private var model: SideBotModel
    @State private var working = false

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                icon
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(app.bundleID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("v\(app.version) (\(app.build))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button {
                        launch(jit: false)
                    } label: {
                        Label(L10n.t("Запустити", "Launch"), systemImage: "play.fill")
                    }
                    Button {
                        launch(jit: true)
                    } label: {
                        Label(L10n.t("Запустити з JIT", "Launch with JIT"), systemImage: "bolt.fill")
                    }
                    Button(role: .destructive, action: onDelete) {
                        Label(L10n.t("Видалити", "Remove"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                }
            }

            HStack(spacing: 10) {
                Button {
                    launch(jit: jitDefault)
                } label: {
                    HStack(spacing: 6) {
                        if working {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(L10n.t("Запустити", "Launch"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(0.16)))
                    .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(working)

                Button {
                    launch(jit: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                        Text(L10n.t("Запуск + JIT", "Launch + JIT"))
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.16)))
                    .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .disabled(working)

                if jitDefault {
                    Text("JIT")
                        .font(.caption2.monospaced().weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.orange.opacity(0.2)))
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.stroke))
    }

    private var icon: some View {
        Group {
            if let image = app.icon {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(Theme.accent.opacity(0.15))
                    Image(systemName: "shippingbox")
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .frame(width: 46, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    private func launch(jit: Bool) {
        working = true
        Task {
            await self.model.launch(app, jit: jit)
            self.working = false
        }
    }
}

struct GuestScreen: View {
    let app: GuestApp
    let jit: Bool
    @EnvironmentObject private var model: SideBotModel
    @Environment(\.dismiss) private var dismiss
    @State private var failing: String?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            GuestHostView(app: app,
                          onStart: { pid in model.guestStarted(pid: pid) },
                          onError: { message in
                              failing = message
                              model.guestExited(error: message)
                              dismiss()
                          },
                          onExit: {
                              model.guestExited()
                              dismiss()
                          })
            .ignoresSafeArea()
            topBar
        }
        .statusBarHidden(true)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Text(app.displayName)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            if jit {
                Text("JIT")
                    .font(.caption2.monospaced().weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.25)))
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button {
                model.guestExited()
                dismiss()
            } label: {
                Label(L10n.t("Зупинити", "Stop"), systemImage: "stop.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red.opacity(0.85))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }
}

struct GuestHostView: UIViewControllerRepresentable {
    let app: GuestApp
    let onStart: (Int32) -> Void
    let onError: (String) -> Void
    let onExit: () -> Void

    func makeUIViewController(context: Context) -> SideBotGuestHostController {
        SideBotGuestHostController(folderName: app.folderName,
                                   dataUUID: app.dataUUID,
                                   onStart: { pid in onStart(pid) },
                                   onFirstScene: {},
                                   onError: { message in onError(message) },
                                   onExit: { onExit() })
    }

    func updateUIViewController(_ uiViewController: SideBotGuestHostController, context: Context) {}
}
