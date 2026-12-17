import Foundation
import Darwin

/// A failed read must never be mistaken for an empty conversation. Only bytes
/// we successfully read but couldn't decode can become a recovery copy.
struct ConversationHistory {
    enum Load {
        case available([ChatMessage])
        case recovered
        case unavailable
    }

    var read: (URL) throws -> Data = { try Data(contentsOf: $0) }
    var remove: (URL) throws -> Void = { url in
        // Never recursively delete an unexpected directory at a chat path.
        if unlink(url.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private struct LenientMessage: Decodable {
        let message: ChatMessage?
        init(from decoder: Decoder) throws {
            message = try? ChatMessage(from: decoder)
        }
    }

    func load(_ url: URL) -> Load {
        let data: Data
        do {
            data = try read(url)
        } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            return .available([])
        } catch let error as POSIXError where error.code == .ENOENT {
            return .available([])
        } catch {
            return .unavailable
        }
        if let rows = try? JSONDecoder().decode([LenientMessage].self, from: data) {
            var messages = rows.compactMap(\.message)
            if rows.isEmpty || !messages.isEmpty {
                // Migrate older, unfinished turns before their local warning
                // can be removed. Never rely on a trailer surviving deletion.
                for index in messages.indices where messages[index].role == .user && messages[index].delivery == nil {
                    if index == messages.count - 1 || messages[index + 1].isLocalFailure {
                        messages[index].delivery = .uncertain
                    }
                }
                for index in messages.indices where messages[index].role == .actionResult {
                    if index == messages.count - 1 || messages[index + 1].isLocalFailure {
                        messages.excludeCancelledFollowUp(marker: index)
                    }
                }
                return .available(messages)
            }
        }
        // The newest damaged transcript replaces any older copy atomically.
        // A failed rename leaves both files untouched and blocks new writes.
        let sidecar = url.appendingPathExtension("corrupt")
        return rename(url.path, sidecar.path) == 0 ? .recovered : .unavailable
    }

    func clear(_ url: URL) throws {
        // Remove the recovery copy first. If either removal fails, the
        // current transcript is still intact, so the user can retry.
        try remove(url.appendingPathExtension("corrupt"))
        try remove(url)
    }
}
