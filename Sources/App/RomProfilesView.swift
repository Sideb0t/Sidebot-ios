import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The ROM side of the container tab: the profiles an app's data can live in, what each one carries (keychain
/// namespace, identity, proxy, location) and the one-tap switch between them.
struct RomProfilesView: View {
    @ObservedObject private var roms = RomStore.shared
    @ObservedObject private var library = GuestLibraryPublisher.shared
    @State private var editing: RomProfile?
    @State private var showNew = false
    @State private var showCreate = false
    @State private var workspaceID: String?

    @State private var newName = ""
    @State private var copyCurrent = false
    @State private var showImporter = false
    @State private var pendingDelete: RomProfile?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                activeCard
                ForEach(roms.profiles) { profile in
                    profileCard(profile)
                }
                HStack(spacing: 10) {
                    Button {
                        showCreate = true
                    } label: {
                        Label(L10n.t("Новий ROM", "New ROM"), systemImage: "plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        showImporter = true
                    } label: {
                        Label(L10n.t("Імпорт", "Import"), systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)

                Text(L10n.t("ROM-профіль — це набір тек даних. Самі .ipa спільні: один кеш на всі ROM, тому профіль важить мало.",
                            "A ROM profile is a set of data folders. The .ipa files are shared: one cache for every ROM, which keeps a profile light."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 96)
        }
        .sheet(item: $editing) { profile in
            RomEditor(profile: profile) { updated in
                roms.update(updated)
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showCreate) {
            RomCreateView()
                .presentationDetents([.large])
        }
        .fullScreenCover(isPresented: Binding(get: { workspaceID != nil }, set: { if !$0 { workspaceID = nil } })) {
            if let workspaceID {
                RomWorkspaceView(profileID: workspaceID)
                    .environmentObject(SideBotModel.shared)
            }
        }
        .alert(L10n.t("Новий ROM", "New ROM"), isPresented: $showNew) {
            TextField(L10n.t("Назва", "Name"), text: $newName)
            Toggle(L10n.t("Скопіювати дані активного", "Copy the active ROM's data"), isOn: $copyCurrent)
            Button(L10n.t("Створити", "Create")) {
                let profile = roms.create(name: newName, copying: copyCurrent)
                roms.activate(profile)
            }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) {}
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [UTType(filenameExtension: "zip") ?? .data, .data]) { result in
            if case .success(let url) = result {
                _ = roms.importProfile(from: url)
            }
        }
        .confirmationDialog(L10n.t("Видалити ROM «\(pendingDelete?.name ?? "")»?",
                                   "Delete the ROM “\(pendingDelete?.name ?? "")”?"),
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button(L10n.t("Видалити", "Delete"), role: .destructive) {
                if let profile = pendingDelete { roms.delete(profile) }
                pendingDelete = nil
            }
            Button(L10n.t("Скасувати", "Cancel"), role: .cancel) { pendingDelete = nil }
        } message: {
            Text(L10n.t("Теки даних цього ROM буде видалено. Додатки й кеш .ipa залишаться.",
                        "This ROM's data folders are deleted. The apps and the .ipa cache stay."))
        }
    }

    private var activeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hex: roms.current.colorHex))
                    .frame(width: 10, height: 10)
                Text(L10n.t("Активний ROM", "Active ROM"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(roms.current.displayName)
                    .font(.system(size: 14, weight: .bold))
            }
            Text(roms.current.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(L10n.t("\(library.apps.count) додатків", "\(library.apps.count) apps", ru: "\(library.apps.count) приложений", de: "\(library.apps.count) der Anhänge"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if !roms.statusLine.isEmpty {
                    Text("· \(roms.statusLine)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                }
                Spacer()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
    }

    private func profileCard(_ profile: RomProfile) -> some View {
        let isActive = profile.id == roms.current.id
        return HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(hex: profile.colorHex).opacity(0.28))
                    Image(systemName: isActive ? "checkmark.seal.fill" : "square.stack.3d.up")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color(hex: profile.colorHex))
                }
                .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.displayName)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                    Text(profile.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if !profile.note.isEmpty {
                        Text(profile.note)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    if isActive {
                        Text(L10n.t("активний", "active"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    Button {
                        roms.activate(profile)
                        workspaceID = profile.id
                    } label: {
                        Label(L10n.t("Робочий стіл", "Desktop", ru: "Рабочий стол", de: "Schreibtisch"), systemImage: "iphone")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(6)
                            .background(Circle().fill(Theme.accent.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("Відкрити робочий стіл ROM", "Open the ROM desktop"))
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isActive ? Theme.accent.opacity(0.12) : Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isActive ? Theme.accent.opacity(0.45) : Theme.stroke))
        .contentShape(Rectangle())
        .onTapGesture { roms.activate(profile) }
        .contextMenu {
            Button {
                roms.activate(profile)
                workspaceID = profile.id
            } label: {
                Label(L10n.t("Відкрити робочий стіл", "Open the desktop"), systemImage: "iphone")
            }
            Button {
                editing = profile
            } label: {
                Label(L10n.t("Редагувати", "Edit"), systemImage: "pencil")
            }
            Button {
                let copy = roms.create(name: profile.name + " copy", copying: false)
                roms.update(copy)
            } label: {
                Label(L10n.t("Дублювати профіль", "Duplicate the profile"), systemImage: "plus.square.on.square")
            }
            Button {
                if let url = roms.export(profile) { SideBotShare.present(items: [url]) }
            } label: {
                Label(L10n.t("Експорт ROM", "Export the ROM"), systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                pendingDelete = profile
            } label: {
                Label(L10n.t("Видалити", "Delete"), systemImage: "trash")
            }
        }
    }
}

/// The profile editor: name, keychain namespace, identity, proxy, location and a colour.
struct RomEditor: View {
    let profile: RomProfile
    let onSave: (RomProfile) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: RomProfile
    @State private var showMap = false

    init(profile: RomProfile, onSave: @escaping (RomProfile) -> Void) {
        self.profile = profile
        self.onSave = onSave
        _draft = State(initialValue: profile)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.t("Назва", "Name"), text: $draft.name)
                    Stepper(value: $draft.keychainGroupId, in: 0...99) {
                        LabeledContent(L10n.t("Keychain namespace", "Keychain namespace"),
                                       value: draft.keychainGroupId == 0 ? L10n.t("спільний", "shared") : "#\(draft.keychainGroupId)")
                    }
                    TextField(L10n.t("Примітка", "Note"), text: $draft.note)
                } header: {
                    Text(L10n.t("Профіль", "Profile"))
                } footer: {
                    Text(L10n.t("Номер передається гостю як keychainGroupId у LCContainerInfo.plist. Ізоляція сховища ключів вмикається, коли профіль підпису дає keychain access group.",
                                "The number reaches the guest as keychainGroupId in LCContainerInfo.plist. Keychain isolation switches on when the signing profile grants a keychain access group."))
                }

                Section {
                    Picker(L10n.t("Модель iPhone", "iPhone model"), selection: $draft.deviceModel) {
                        Text(L10n.t("Як на пристрої", "As on the device")).tag("")
                        ForEach(DeviceModelCatalog.models) { model in
                            Text(model.title).tag(model.id)
                        }
                    }
                    Picker("iOS", selection: $draft.iosVersion) {
                        Text(L10n.t("Як на пристрої", "As on the device")).tag("")
                        ForEach(["16.7", "17.0", "17.4", "18.0", "18.4", "26.0"], id: \.self) { version in
                            Text("iOS \(version)").tag(version)
                        }
                    }
                    TextField(L10n.t("Проксі ROM", "ROM proxy"), text: $draft.proxy)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())
                } header: {
                    Text(L10n.t("Оточення ROM", "The ROM's identity"))
                }

                Section {
                    if let location = draft.location {
                        LabeledContent(location.label.isEmpty ? L10n.t("Точка", "Point") : location.label,
                                       value: String(format: "%.4f, %.4f", location.latitude, location.longitude))
                        Button(role: .destructive) {
                            draft.location = nil
                        } label: {
                            Label(L10n.t("Прибрати точку", "Clear the point"), systemImage: "mappin.slash")
                        }
                    } else {
                        Text(L10n.t("Нейтральний дефолт: без прив'язки до міста.", "The neutral default: tied to no city."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        showMap = true
                    } label: {
                        Label(L10n.t("Обрати на карті", "Pick on the map"), systemImage: "map")
                    }
                } header: {
                    Text(L10n.t("Геолокація", "Location"))
                }

                Section {
                    HStack(spacing: 10) {
                        ForEach(RomStore.palette, id: \.self) { hex in
                            Circle()
                                .fill(Color(hex: hex))
                                .frame(width: 26, height: 26)
                                .overlay(Circle().stroke(Color.white.opacity(draft.colorHex == hex ? 0.9 : 0), lineWidth: 2))
                                .onTapGesture { draft.colorHex = hex }
                        }
                    }
                } header: {
                    Text(L10n.t("Колір", "Colour"))
                }
            }
            .navigationTitle(profile.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Скасувати", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.t("Зберегти", "Save")) {
                        onSave(draft)
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showMap) {
                LocationPicker(initial: draft.location) { picked in
                    draft.location = picked
                    showMap = false
                }
                .presentationDetents([.large])
            }
        }
    }
}

extension Color {
    /// `RRGGBB` from the profile palette.
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let red = Double((value >> 16) & 0xFF) / 255
        let green = Double((value >> 8) & 0xFF) / 255
        let blue = Double(value & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
