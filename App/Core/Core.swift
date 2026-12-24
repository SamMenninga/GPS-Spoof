import ElsewhereCore
import Foundation

struct CoreError: LocalizedError, Equatable {
    let code: String
    let message: String

    var errorDescription: String? { message }

    static func wrap(_ error: Error) -> CoreError {
        (error as? CoreError) ?? CoreError(code: "app", message: error.localizedDescription)
    }
}

/// Swift side of `elsewhere_core.h`. Every call blocks, so each runs on its own thread.
enum Core {
    struct Empty: Decodable {}

    struct Device: Decodable {
        let osVersion: String
        let productType: String
        let imageKind: String
        let imageMounted: Bool
    }

    struct LocationStatus: Decodable {
        let active: Bool
        let error: String?
    }

    struct PairingOffer: Decodable {
        let port: Int32
        let identifier: String
        let txt: [String: String]
    }

    struct PairedDevice: Decodable {
        let name: String
        let model: String
    }

    struct Profile: Decodable {
        let teamName: String
        let appId: String
        let expires: TimeInterval

        var expiryDate: Date { Date(timeIntervalSince1970: expires) }
    }

    struct TwoFactorRequest: Decodable, Identifiable {
        struct Number: Decodable, Identifiable {
            let id: UInt32
            let numberWithDialCode: String
        }

        let id = UUID()
        let lastError: String?
        /// The last method failed, so a new one has to be picked before entering a code.
        let unknown: Bool
        let sms: Bool
        let numbers: [Number]

        private enum CodingKeys: CodingKey {
            case lastError, unknown, sms, numbers
        }
    }

    enum Event {
        case stage(String)
        case twoFactor(TwoFactorRequest)
    }

    struct RefreshRequest: Encodable {
        let appleId: String
        let password: String
        let anisetteUrl: String
        let stateDirectory: String
        let profilePath: String
        let executablePath: String
    }

    static func openSession(pairing: URL, address: String, ports: [UInt16]) async throws -> Device {
        let list = "[" + ports.map(String.init).joined(separator: ",") + "]"
        return try await call { ew_session_open(pairing.path, address, list) }
    }

    static func closeSession() async {
        _ = try? await call { ew_session_close() } as Empty
    }

    static func mountImage(at directory: URL) async throws {
        let _: Empty = try await call { ew_image_mount(directory.path) }
    }

    static func setLocation(_ latitude: Double, _ longitude: Double) async throws {
        let _: Empty = try await call { ew_location_set(latitude, longitude) }
    }

    static func clearLocation() async throws {
        let _: Empty = try await call { ew_location_clear() }
    }

    static func locationStatus() async throws -> LocationStatus {
        try await call { ew_location_status() }
    }

    static func beginPairing(name: String) async throws -> PairingOffer {
        try await call { ew_pair_begin(name) }
    }

    static func waitForPairing(output: URL) async throws -> PairedDevice {
        try await call { ew_pair_wait(output.path) }
    }

    static func cancelPairing() {
        ew_pair_cancel()
    }

    static func profileInfo(profile: String) async throws -> Profile {
        try await call { ew_profile_info(profile) }
    }

    static func installedProfile(profile: String, executable: String) async throws -> Profile {
        try await call { ew_profile_installed(profile, executable) }
    }

    static func refreshProfile(
        _ request: RefreshRequest,
        onEvent: @escaping @Sendable (Event) -> Void
    ) async throws -> Profile {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let sink = EventSink(handler: onEvent)
        return try await call {
            // The sink outlives the call, and the core only uses it during the call.
            withExtendedLifetime(sink) {
                ew_profile_refresh(json, { context, event in
                    guard let context, let event else { return }
                    Unmanaged<EventSink>.fromOpaque(context).takeUnretainedValue()
                        .receive(String(cString: event))
                }, Unmanaged.passUnretained(sink).toOpaque())
            }
        }
    }

    static func answerTwoFactor(_ answer: TwoFactorAnswer) async throws {
        let json = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
        let _: Empty = try await call { ew_two_factor_answer(json) }
    }

    private struct Reply<T: Decodable>: Decodable {
        let ok: Bool
        let data: T?
        let code: String?
        let error: String?
    }

    private static func call<T: Decodable>(
        _ body: @escaping () -> UnsafeMutablePointer<CChar>?
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            // The stack of a dispatch queue thread is only 512 KB, too tight for the core.
            let thread = Thread {
                continuation.resume(with: Result { try decode(body()) })
            }
            thread.stackSize = 4 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private static func decode<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let raw else {
            throw CoreError(code: "internal", message: "The core returned nothing.")
        }
        defer { ew_free(raw) }
        let reply = try JSONDecoder().decode(Reply<T>.self, from: Data(String(cString: raw).utf8))
        guard reply.ok, let data = reply.data else {
            throw CoreError(code: reply.code ?? "internal", message: reply.error ?? "Unknown error.")
        }
        return data
    }

    private final class EventSink {
        private struct Message: Decodable {
            let type: String
            let text: String?
            let params: TwoFactorRequest?
        }

        let handler: @Sendable (Event) -> Void

        init(handler: @escaping @Sendable (Event) -> Void) {
            self.handler = handler
        }

        func receive(_ json: String) {
            guard let message = try? JSONDecoder().decode(Message.self, from: Data(json.utf8)) else {
                return
            }
            if message.type == "stage", let text = message.text {
                handler(.stage(text))
            } else if message.type == "twoFactor", let params = message.params {
                handler(.twoFactor(params))
            }
        }
    }
}

struct TwoFactorAnswer: Encodable {
    let action: String
    var code: String?
    var numberId: UInt32?

    static func submit(_ code: String) -> Self { .init(action: "submit", code: code) }
    static func sms(_ number: UInt32) -> Self { .init(action: "sms", numberId: number) }
    static let devices = Self(action: "devices")
    static let resend = Self(action: "resend")
    static let cancel = Self(action: "cancel")
}
