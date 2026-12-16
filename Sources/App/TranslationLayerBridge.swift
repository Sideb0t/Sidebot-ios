import CoreGraphics
import Foundation
import UIKit

// MARK: - What the C side reports (TranslationLayer/husk-tl-scan.c)

struct TLReport: Decodable {
    let ok: Bool
    let error: String?
    let verdict: String
    let summary: String
    let engine: String?
    let hasManifest: Bool
    let dexCount: Int
    let dexBytes: Int64
    let abis: [String]
    let systemLibraries: [String]?
    let libraries: [TLLibrary]?
}

struct TLLibrary: Decodable, Identifiable {
    let name: String
    let abi: String
    let apk: String
    let bytes: Int64?
    let compressed: Bool?
    let status: String
    let notes: [String]?
    let layout: String?
    let svc: Int?
    let imports: Int?
    let soname: String?
    let needed: [String]?

    var id: String { "\(apk)/\(abi)/\(name)" }
}

// MARK: - The C entry points (TranslationLayer/husk-tl.h)

/// Thin Swift wrapper over Husk's translation layer. Every call returns JSON or plain values, exactly like the
/// C header promises, so nothing here has to guess at a struct layout.
enum TLBridge {
    struct ScanResult {
        var report: TLReport?
        var rawJSON: String
        var error: String?
    }

    static func scan(paths: [String]) -> ScanResult {
        let owned: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = owned.map { UnsafePointer($0) }
        guard let raw = pointers.withUnsafeBufferPointer({ buffer -> UnsafeMutablePointer<CChar>? in
            husk_tl_scan(buffer.baseAddress, Int32(buffer.count))
        }) else {
            return ScanResult(report: nil, rawJSON: "", error: "husk_tl_scan ran out of memory")
        }
        defer { husk_tl_free(raw) }
        let json = String(cString: raw)
        let report = try? JSONDecoder().decode(TLReport.self, from: Data(json.utf8))
        return ScanResult(report: report, rawJSON: json, error: nil)
    }

    /// Starts Husk's own in-process attempt: loads the APKs' arm64 libraries into JIT memory, relocates them
    /// against the shim and runs a NativeActivity lifecycle for `seconds`. `false` means it refused to start.
    static func attemptStart(paths: [String], seconds: Int) -> Bool {
        let owned: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = owned.map { UnsafePointer($0) }
        let started = pointers.withUnsafeBufferPointer { buffer -> Int32 in
            husk_tl_attempt_start(buffer.baseAddress, Int32(buffer.count), Int32(seconds))
        }
        return started == 0
    }

    /// The no-JIT attempt: run the APK's DEX classes in the Dalvik interpreter without loading arm64 native
    /// libraries into executable memory (which needs MAP_JIT). This is what lets an APK start on a sideloaded
    /// build whose process has no JIT at all.
    static func attemptStartInterp(paths: [String], seconds: Int) -> Bool {
        let owned: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = owned.map { UnsafePointer($0) }
        let started = pointers.withUnsafeBufferPointer { buffer -> Int32 in
            husk_tl_attempt_start_interp(buffer.baseAddress, Int32(buffer.count), Int32(seconds))
        }
        return started == 0
    }

    static func attemptDone() -> (done: Bool, code: Int32) {
        var code: Int32 = 0
        let done = husk_tl_attempt_done(&code)
        return (done, code)
    }

    static func attemptFrames() -> Int { Int(husk_tl_attempt_frames()) }

    static func attemptLog() -> String? {
        guard let raw = husk_tl_attempt_log() else { return nil }
        defer { husk_tl_free(raw) }
        return String(cString: raw)
    }

    static func attemptStop() { husk_tl_attempt_stop() }
    static func attemptReset() { husk_tl_attempt_reset() }

    /// The newest finished frame, as a CGImage the UI can draw. Nil when nothing new has been posted.
    static func nextFrame(lastGeneration: inout UInt64) -> (image: CGImage, token: Int)? {
        var pixels: UnsafePointer<UInt8>?
        var width: Int32 = 0
        var height: Int32 = 0
        var stridePixels: Int32 = 0
        var token: Int32 = 0
        let generation = husk_tl_frame_acquire(&pixels, &width, &height, &stridePixels, &token)
        guard generation != 0, generation != lastGeneration, let pixels, width > 0, height > 0 else { return nil }
        lastGeneration = generation
        let stride = Int(stridePixels) * 4
        let data = Data(bytes: pixels, count: stride * Int(height))
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: Int(width),
                                  height: Int(height),
                                  bitsPerComponent: 8,
                                  bitsPerPixel: 32,
                                  bytesPerRow: stride,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider,
                                  decode: nil,
                                  shouldInterpolate: false,
                                  intent: .defaultIntent)
        else {
            husk_tl_frame_release(token)
            return nil
        }
        // The guest must not reuse this frame while the CGImage is alive; the image copies the bytes above, so
        // the token can go back immediately.
        husk_tl_frame_release(token)
        return (image, Int(token))
    }

    static func sendTouch(action: Int32, x: CGFloat, y: CGFloat) {
        husk_tl_send_touch(action, Float(x), Float(y))
    }

    static func readEntry(apk: String, name: String, limit: Int) -> Data? {
        var length = 0
        guard let pointer = husk_tl_read_entry(apk, name, limit, &length), length > 0 else { return nil }
        defer { husk_tl_free(pointer) }
        return Data(bytes: pointer, count: length)
    }

    static func runChecks(mayExecute: Bool) -> String? {
        guard let raw = husk_tl_run_checks(mayExecute) else { return nil }
        defer { husk_tl_free(raw) }
        return String(cString: raw)
    }
}

