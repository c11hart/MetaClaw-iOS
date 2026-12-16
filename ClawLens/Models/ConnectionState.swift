import Foundation

enum GlassesConnectionState: Sendable, Equatable {
    case disconnected
    case registering
    case registered
    case deviceFound(deviceName: String)
    case connected(deviceName: String)
    case error(String)

    var displayText: String {
        switch self {
        case .disconnected: "Not Connected"
        case .registering: "Registering..."
        case .registered: "Registered - Searching..."
        case .deviceFound(let name): "Found: \(name)"
        case .connected(let name): "Connected: \(name)"
        case .error(let msg): "Error: \(msg)"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isError: Bool {
        if case .error = self { return true }
        return false
    }
}

enum OpenClawConnectionState: Sendable {
    case disconnected
    case connecting
    case connected
    case error(String)

    var displayText: String {
        switch self {
        case .disconnected: "Not Connected"
        case .connecting: "Connecting..."
        case .connected: "Connected"
        case .error(let msg): "Error: \(msg)"
        }
    }

    static func == (lhs: OpenClawConnectionState, rhs: OpenClawConnectionState) -> Bool {
        switch (lhs, rhs) {
        case (.disconnected, .disconnected),
             (.connecting, .connecting),
             (.connected, .connected):
            return true
        case (.error(let a), .error(let b)):
            return a == b
        default:
            return false
        }
    }
}

enum ListeningMode: Sendable, Equatable {
    case idle
    case passiveListening
    case wakeWordDetected
    case activeListening
}

// MARK: - App Error

enum AppError: Identifiable {
    case networkUnreachable
    case gatewayNotConfigured
    case serverError(Int, String)
    case speechNotAuthorized
    case speechUnavailable
    case glassesDisconnected
    case tooManyErrors
    case unknown(String)

    var id: String { userMessage }

    var userMessage: String {
        switch self {
        case .networkUnreachable:
            "Can't reach the gateway server. Check that your Mac is on and the IP is correct in Settings."
        case .gatewayNotConfigured:
            "Gateway not configured. Go to Settings and enter your server details."
        case .serverError(let code, let body) where (400..<500).contains(code):
            // A 4xx is the gateway answering, and its body says what it
            // refused — a model name it does not know, a bearer it will not
            // take. "Check that OpenClaw is running" was advice about a server
            // that was up, and it dropped the one sentence that says what to
            // change.
            if let excerpt = Self.gatewayRefusalExcerpt(body) {
                "The gateway refused the request (\(code)): \(excerpt)"
            } else {
                "The gateway refused the request (\(code)). Check the address, token and model in Settings."
            }
        case .serverError(let code, _):
            "Server returned an error (\(code)). Check that OpenClaw is running."
        case .speechNotAuthorized:
            "Microphone or speech recognition access was denied. Enable it in iOS Settings."
        case .speechUnavailable:
            "Speech recognition is temporarily unavailable. Try again."
        case .glassesDisconnected:
            "Glasses disconnected. Reconnect from the Glasses tab."
        case .tooManyErrors:
            "Too many consecutive errors. Voice conversation stopped. Check your connection and try again."
        case .unknown(let msg):
            msg
        }
    }

    var icon: String {
        switch self {
        case .networkUnreachable, .gatewayNotConfigured: "wifi.exclamationmark"
        case .serverError: "server.rack"
        case .speechNotAuthorized, .speechUnavailable: "mic.slash"
        case .glassesDisconnected: "eyeglasses"
        case .tooManyErrors: "exclamationmark.triangle"
        case .unknown: "exclamationmark.circle"
        }
    }

    /// The readable part of a gateway's 4xx body, bounded and cleaned for the
    /// banner and the transcript — or nil when there is nothing worth showing
    /// (an empty body, JSON without a message, a proxy's HTML error page).
    ///
    /// Takes `error.message`, `error` or `message` out of a JSON envelope (the
    /// OpenAI-compatible shape first), otherwise the text itself. Control and
    /// separator characters become spaces and runs of whitespace one space,
    /// anything shaped like a bearer credential is masked, and the result is
    /// cut to `limit` so the whole sentence stays a line or two in the banner.
    /// Only the RESPONSE body is ever passed here — never the request.
    nonisolated static func gatewayRefusalExcerpt(_ body: String, limit: Int = 96) -> String? {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("{") {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            else { return nil }
            if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                text = message
            } else if let message = json["error"] as? String {
                text = message
            } else if let message = json["message"] as? String {
                text = message
            } else {
                return nil
            }
        } else if text.hasPrefix("<") {
            return nil
        }
        let characters = text.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                return " "
            default:
                return Character(scalar)
            }
        }
        var cleaned = String(characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        cleaned = cleaned.replacingOccurrences(
            of: #"(?i)\b(bearer)\s+\S+"#, with: "$1 [redacted]", options: .regularExpression
        )
        guard !cleaned.isEmpty else { return nil }
        guard cleaned.count > limit else { return cleaned }
        return String(cleaned.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func from(_ error: Error) -> AppError {
        if let openClawError = error as? OpenClawError {
            switch openClawError {
            case .invalidURL:
                return .gatewayNotConfigured
            case .notConnected, .disconnected:
                return .networkUnreachable
            case .timeout:
                return .unknown("Request timed out. Check your connection.")
            case .serverError(let code, let msg):
                return .serverError(code, msg)
            case .invalidResponse, .parseError:
                return .unknown(openClawError.localizedDescription)
            }
        }
        if let speechError = error as? SpeechError {
            switch speechError {
            case .notAuthorized: return .speechNotAuthorized
            case .recognizerUnavailable: return .speechUnavailable
            }
        }
        if let elevenLabsError = error as? ElevenLabsError {
            return .unknown(elevenLabsError.localizedDescription)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return .networkUnreachable
        }
        return .unknown(error.localizedDescription)
    }
}
