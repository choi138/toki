import Foundation

/// One Claude Code JSONL line; only assistant rows with non-null usage decode their payload.
enum ClaudeRawMessage: Decodable {
    case ignored
    case assistantWithUsage(Assistant?)

    enum CodingKeys: String, CodingKey {
        case type
        case timestamp
        case requestId
        case sessionId
        case sessionIdSnake = "session_id"
        case cwd
        case message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(String.self, forKey: .type) == "assistant",
              let message = try? container.nestedContainer(keyedBy: Message.CodingKeys.self, forKey: .message),
              message.contains(.usage),
              try !message.decodeNil(forKey: .usage) else {
            self = .ignored
            return
        }

        // Non-null usage is known to exist even if another field fails typed decoding.
        self = .assistantWithUsage(try? Assistant(container: container, message: message))
    }

    struct Assistant {
        let timestamp: String?
        let requestId: String?
        let sessionID: String?
        let cwd: String?
        let message: Message

        init(
            container: KeyedDecodingContainer<CodingKeys>,
            message: KeyedDecodingContainer<Message.CodingKeys>) throws {
            timestamp = try container.decodeIfPresent(String.self, forKey: .timestamp)
            requestId = try container.decodeIfPresent(String.self, forKey: .requestId)
            let sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
            let sessionIdSnake = try container.decodeIfPresent(String.self, forKey: .sessionIdSnake)
            sessionID = sessionId ?? sessionIdSnake
            cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
            self.message = try Message(container: message)
        }
    }

    struct Message {
        let id: String?
        let model: String?
        let usage: Usage

        enum CodingKeys: String, CodingKey {
            case id
            case model
            case usage
        }

        init(container: KeyedDecodingContainer<CodingKeys>) throws {
            id = try container.decodeIfPresent(String.self, forKey: .id)
            model = try container.decodeIfPresent(String.self, forKey: .model)
            usage = try container.decode(Usage.self, forKey: .usage)
        }

        struct Usage: Decodable {
            let inputTokens: Int?
            let outputTokens: Int?
            let cacheReadInputTokens: Int?
            let cacheCreationInputTokens: Int?
            let cacheCreation: CacheCreation?

            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
                case cacheReadInputTokens = "cache_read_input_tokens"
                case cacheCreationInputTokens = "cache_creation_input_tokens"
                case cacheCreation = "cache_creation"
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens)
                outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens)
                cacheReadInputTokens = try container.decodeIfPresent(Int.self, forKey: .cacheReadInputTokens)
                cacheCreationInputTokens = try container.decodeIfPresent(
                    Int.self,
                    forKey: .cacheCreationInputTokens)
                cacheCreation = try? container.decode(CacheCreation.self, forKey: .cacheCreation)
            }

            struct CacheCreation: Decodable {
                let ephemeral5MinuteInputTokens: Int?
                let ephemeral1HourInputTokens: Int?

                enum CodingKeys: String, CodingKey {
                    case ephemeral5MinuteInputTokens = "ephemeral_5m_input_tokens"
                    case ephemeral1HourInputTokens = "ephemeral_1h_input_tokens"
                }
            }
        }
    }
}
