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
        case id, role, content, timestamp, gatewaySessionID, hadPhoto
    }
}
