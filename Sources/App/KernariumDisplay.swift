// SPDX-License-Identifier: GPL-2.0-or-later
//
// The guest's screen: an MTKView the Kernarium runtime draws the Android guest into, with the touches it sends
// there, and the console the kernel prints while it boots.

import Metal
import MetalKit
import SwiftUI
import UIKit

/// The drawable the runtime renders into. Touches go to the guest in its own pixels, so the runtime sees a phone
/// screen of whatever density the request stated; ten contacts are enough for Android's touches.
final class KernariumDisplayView: MTKView {
    /// Called on every layout with the drawable's pixel size (the guest's screen).
    var onLayout: (@MainActor (CGSize) -> Void)?
    /// Called with a contact's slot, its point in guest pixels, and whether the contact went down or up.
    var onTouch: (@MainActor (Int, CGPoint, Bool) -> Void)?

    private var slots: [ObjectIdentifier: Int] = [:]
    private var used: Set<Int> = []

    init() {
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        colorPixelFormat = .bgra8Unorm
        // The runtime presents the guest's frames itself; the view never draws on a schedule of its own.
        isPaused = true
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        isMultipleTouchEnabled = true
        backgroundColor = .black
        isOpaque = true
        contentMode = .scaleToFill
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard drawableSize.width >= 1, drawableSize.height >= 1 else { return }
        onLayout?(drawableSize)
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let slot = nextSlot()
            slots[ObjectIdentifier(touch)] = slot
            send(touch, slot: slot, pressed: true)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let slot = slots[ObjectIdentifier(touch)] else { continue }
            send(touch, slot: slot, pressed: true)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let slot = slots.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            used.remove(slot)
            send(touch, slot: slot, pressed: false)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let slot = slots.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            used.remove(slot)
            send(touch, slot: slot, pressed: false)
        }
    }

    /// Lets go of every contact, for a screen that is closing while fingers are still on it.
    func releaseAllTouches() {
        for (identifier, slot) in slots {
            slots.removeValue(forKey: identifier)
            used.remove(slot)
            onTouch?(slot, .zero, false)
        }
    }

    private func nextSlot() -> Int {
        for slot in 0..<10 where !used.contains(slot) {
            used.insert(slot)
            return slot
        }
        return 0
    }

    private func send(_ touch: UITouch, slot: Int, pressed: Bool) {
        let point = touch.location(in: self)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scaleX = drawableSize.width / bounds.width
        let scaleY = drawableSize.height / bounds.height
        onTouch?(slot, CGPoint(x: point.x * scaleX, y: point.y * scaleY), pressed)
    }
}

/// The guest's screen inside SwiftUI: the drawable, and the first layout that gives the run its pixel size.
struct KernariumCanvas: UIViewRepresentable {
    let release: URL
    let dataDisk: URL
    @ObservedObject var host: KernariumAndroidHost

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var booted = false
    }

    func makeUIView(context: Context) -> KernariumDisplayView {
        let view = KernariumDisplayView()
        let coordinator = context.coordinator
        view.onLayout = { size in
            guard !coordinator.booted, size.width >= 1, size.height >= 1 else { return }
            coordinator.booted = true
            host.boot(view: view, release: release, dataDisk: dataDisk)
        }
        view.onTouch = { slot, point, pressed in
            host.touch(slot: slot, x: point.x, y: point.y, pressed: pressed)
        }
        return view
    }

    func updateUIView(_ view: KernariumDisplayView, context: Context) {
        // The run owns the drawable from its first layout on: nothing here restarts it, because the runtime boots a
        // guest that ends only on a power-off, a stop or a failure.
    }
}

/// The full-screen Android guest: the screen, what the kernel prints, and the way out.
struct KernariumGuestScreen: View {
    let release: URL
    let dataDisk: URL
    @ObservedObject private var host = KernariumAndroidHost.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showConsole = true
    @State private var copied = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                KernariumCanvas(release: release, dataDisk: dataDisk, host: host)
                    .ignoresSafeArea(edges: .top)
                if showConsole && !host.console.isEmpty {
                    consolePanel
                }
            }
            FullScreenBackButton {
                host.syncToDisk()
                host.requestStop()
                dismiss()
            }
            if case .booting = host.phase, host.console.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(L10n.t("Ядро 6.18 завантажує Android…", "The 6.18 kernel is booting Android…",
                                ru: "Ядро 6.18 загружает Android…", de: "Der 6.18-Kernel startet Android…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .interactiveDismissDisabled()
        .onAppear { host.refreshAvailability() }
        .onDisappear {
            // The run draws into this screen's drawable: closing the screen ends the guest instead of leaving the
            // runtime with a view nothing shows.
            host.syncToDisk()
            host.requestStop()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                host.syncToDisk()
                host.quiesce()
            case .active:
                host.resume()
            default:
                break
            }
        }
    }

    private var consolePanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(host.availabilityText) · \(host.engineLabel)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button {
                    showConsole = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)
                Button {
                    UIPasteboard.general.string = host.consoleText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                } label: {
                    Label(copied ? L10n.t("Скопійовано", "Copied") : L10n.t("Копіювати", "Copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(copied ? Color.green.opacity(0.22) : Color.white.opacity(0.12)))
                        .foregroundStyle(copied ? Color.green : Color.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(host.console.suffix(400)) { line in
                            Text(line.text)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(8)
                }
                .frame(height: 150)
                .background(Color.white.opacity(0.04))
                .onChange(of: host.console.count) { _, _ in
                    if let last = host.console.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
        .background(.ultraThinMaterial)
    }
}
