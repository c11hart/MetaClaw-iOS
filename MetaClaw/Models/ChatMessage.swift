import Foundation

struct ChatMessage: Identifiable, Sendable, Codable {
    let id: UUID
    let role: Role
    let content: String
    let timestamp: Date
    var imageData: Data?
    /// Only rows belonging to the current gateway session can leave this phone.
    /// Older rows and private summaries have no session ID.
    let gatewaySessionID: UUID?
    let hadPhoto: Bool?

    /// Non-nil while this row is local only, including an interrupted
    /// launch. An explicit send includes it only in that attempt's copy.
    enum Delivery: String, Codable, Sendable {
        case notSent, uncertain
    }
    var delivery: Delivery?

    var isLocalFailure: Bool {
        gatewaySessionID == nil && (
            (role == .assistant && (content == ConversationManager.cancelledTurnNotice || content.hasPrefix("⚠️")))
                || (role == .system && content.hasPrefix("Error:"))
        )
    }

    enum Role: String, Sendable, Codable {
        case user
        case assistant
        case system
        /// A content-free marker for a device lookup. Its raw result goes
        /// only to the current follow-up request. The marker also keeps
        /// the summary out of the context for later questions.
        case actionResult
    }

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        timestamp: Date = Date(),
        imageData: Data? = nil,
        gatewaySessionID: UUID? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.imageData = imageData
        self.gatewaySessionID = gatewaySessionID
        self.hadPhoto = imageData != nil ? true : nil
    }

    // Don't persist large image data — just text content
    enum CodingKeys: String, CodingKey {
        case id, role, content, timestamp, gatewaySessionID, hadPhoto, delivery
    }
}

extension Array where Element == ChatMessage {
    /// The first answer can include an action request. Neither half of a
    /// cancelled lookup should seed a later question. Preserve the exclusion
    /// even if the notice or lookup marker is later removed.
    mutating func excludeCancelledFollowUp(marker: Int? = nil) {
        let end = marker ?? count - 1
        guard end >= 2, self[end].role == .actionResult,
              self[end - 1].role == .assistant, self[end - 2].role == .user else { return }
        self[end - 1].delivery = .uncertain
        self[end - 2].delivery = .uncertain
    }
}
