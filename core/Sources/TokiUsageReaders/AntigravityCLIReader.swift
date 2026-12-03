import Foundation
import TokiSyncProtocol
import TokiUsageCore

// Conversation-database field semantics and model aliases:
// junhoyeo/tokscale@255ef3364331ac6e18278f41de56f33f9b70f1ea, MIT licensed
// (crates/tokscale-core/src/sessions/antigravity_cli.rs, crates/tokscale-core/src/pricing/aliases.rs).
// The Swift implementation is local; retain this notice with source-derived policy/fixtures.
//
// MIT License
// Copyright (c) 2025 Junho Yeo
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// Reads Antigravity CLI (`agy`) per-generation usage from its local conversation databases,
/// `<GEMINI_CLI_HOME or ~/.gemini>/antigravity-cli/conversations/<conversation id>.db`.
public struct AntigravityCLIReader: TokenReader {
    public static let sourceName = "Antigravity CLI"

    public let name = Self.sourceName
    public let conversationsURL: URL
    private let limits: PiCompatibleReadLimits

    public init(conversationsURLOverride: URL) {
        self.init(conversationsURL: conversationsURLOverride, limits: .default)
    }

    public init(
        homeDirectory: URL = homeDir(),
        environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(
            conversationsURL: LocalUsageReaderPaths(homeDirectory: homeDirectory, environment: environment)
                .antigravityCLIConversations,
            limits: .default)
    }

    init(conversationsURL: URL, limits: PiCompatibleReadLimits) {
        self.conversationsURL = conversationsURL
        self.limits = limits
    }

    public func readUsage(from startDate: Date, to endDate: Date) async throws -> RawTokenUsage {
        try Task.checkCancellation()
        guard startDate < endDate else { return RawTokenUsage() }
        let databases = try AntigravityConversationDiscovery.databases(in: conversationsURL, limits: limits)
        var result = RawTokenUsage()
        var activityEvents: [ActivityTimeEvent<String>] = []
        var seenResponseIDs = Set<String>()
        var budget = AntigravityReadBudget(
            maximumRows: limits.maximumUnreconciledEventCount,
            maximumBytesPerDatabase: limits.maximumFileBytes)

        // A generation is stored before its database is modified, so a database last modified
        // before the window cannot contain a generation inside it.
        for database in databases where database.lastModified >= startDate {
            try Task.checkCancellation()
            let conversation = try AntigravityConversationStore.read(
                at: database.url,
                fallbackDate: database.lastModified,
                budget: &budget)
            let streamID = "antigravitycli:" + SnapshotCipher.digest(database.conversationID)
            let attribution = UsageAttribution(
                projectPath: conversation.workspacePath,
                sessionID: streamID,
                quality: .exact)

            for generation in conversation.generations {
                try Task.checkCancellation()
                // Only a counted generation claims its response ID, so an out-of-window or
                // unusable copy cannot suppress a counted one.
                guard generation.date >= startDate, generation.date < endDate else { continue }
                if let responseID = generation.responseID, seenResponseIDs.contains(responseID) {
                    continue
                }
                let tokens = generation.tokens
                guard let totalTokens = result.accumulateTokenCounts(
                    input: tokens.input,
                    output: tokens.output,
                    cacheRead: tokens.cacheRead,
                    cacheWrite: tokens.cacheWrite,
                    reasoning: tokens.reasoning) else { continue }
                if let responseID = generation.responseID {
                    seenResponseIDs.insert(responseID)
                }
                let price = generation.model.flatMap { Self.price(for: $0, at: generation.date) }
                let cost = price?.cost(
                    input: tokens.input,
                    output: tokens.output + tokens.reasoning,
                    cacheRead: tokens.cacheRead,
                    cacheWrite: tokens.cacheWrite) ?? 0
                result.cost += cost
                result.accumulatePerModelUsage(
                    model: generation.model,
                    source: Self.sourceName,
                    totalTokens: totalTokens,
                    cost: cost)
                result.recordTokenEvent(
                    timestamp: generation.date,
                    source: Self.sourceName,
                    model: generation.model,
                    provider: inferredUsageProvider(from: generation.model),
                    inputTokens: tokens.input,
                    outputTokens: tokens.output,
                    cacheReadTokens: tokens.cacheRead,
                    cacheWriteTokens: tokens.cacheWrite,
                    reasoningTokens: tokens.reasoning,
                    cost: cost,
                    costIsKnown: price != nil,
                    attribution: attribution)
                activityEvents.append(ActivityTimeEvent(
                    streamID: streamID,
                    timestamp: generation.date,
                    key: UsageModelGrouping.groupingKey(for: generation.model)))
            }
        }

        try Task.checkCancellation()
        result.tokenEvents.sort { $0.timestamp < $1.timestamp }
        result.mergeActivityEvents(activityEvents, source: Self.sourceName, clippingEndDate: endDate)
        return result
    }

    /// The public catalog lists Gemini models under several providers, so a bare `gemini-4-*` ID
    /// is an ambiguous alias there. Antigravity is served by Google, which the catalog keys as
    /// `gemini/<model>`; that entry prices models the curated table does not.
    static func price(for model: String, at date: Date) -> ModelPrice? {
        if let price = modelPrice(for: model, at: date) {
            return price
        }
        guard model.hasPrefix("gemini-") else { return nil }
        return modelPrice(for: "gemini/" + model, at: date)
    }
}

// MARK: - Discovery

struct AntigravityConversationDatabase: Equatable {
    let url: URL
    let conversationID: String
    let lastModified: Date
}

enum AntigravityConversationDiscovery {
    static func databases(
        in directory: URL,
        limits: PiCompatibleReadLimits) throws -> [AntigravityConversationDatabase] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles])
        } catch {
            let cocoaError = error as NSError
            guard cocoaError.domain == NSCocoaErrorDomain,
                  cocoaError.code == CocoaError.fileReadNoSuchFile.rawValue
                  || cocoaError.code == CocoaError.fileNoSuchFile.rawValue else {
                throw UsageFileDiscoveryError.cannotEnumerateRoot
            }
            return []
        }
        guard entries.count <= limits.maximumEntryCount else {
            throw PiCompatibleReaderError.tooManyEntries(entries.count)
        }
        var databases: [AntigravityConversationDatabase] = []
        for entry in entries where entry.pathExtension == "db" {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)) else {
                throw UsageFileDiscoveryError.cannotReadEntryMetadata
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            guard databases.count < limits.maximumFileCount else {
                throw PiCompatibleReaderError.tooManyFiles(databases.count + 1)
            }
            let walURL = URL(fileURLWithPath: entry.path + "-wal")
            let walModified = (try? walURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            let lastModified = [values.contentModificationDate, walModified].compactMap { $0 }.max()
            databases.append(AntigravityConversationDatabase(
                url: entry,
                conversationID: entry.deletingPathExtension().lastPathComponent,
                lastModified: lastModified ?? .distantPast))
        }
        return databases.sorted { $0.url.path < $1.url.path }
    }
}

// MARK: - Generations

struct AntigravityTokenCounts: Equatable {
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
    let reasoning: Int

    var isEmpty: Bool {
        input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 && reasoning == 0
    }
}

struct AntigravityGeneration: Equatable {
    let date: Date
    let model: String?
    let responseID: String?
    let tokens: AntigravityTokenCounts
}

struct AntigravityConversation: Equatable {
    let workspacePath: String?
    let generations: [AntigravityGeneration]
}

/// `gen_metadata.data` is a `GeneratorMetadata` protobuf. `#1` is the chat-model message:
/// `#4` usage, `#9` generation info, `#19` response model ID, `#21` display label.
/// Usage fields: `#1` model enum (not a token count), `#2` non-cached input, `#3` total output,
/// `#4` cache write, `#5` cache read, `#9` thinking output, `#10` response output, `#11` response ID.
enum AntigravityGenerationParser {
    struct Context {
        let stepDatesByResponseID: [String: Date]
        let stepDatesByGenerationIndex: [Int64: Date]
        let sessionDate: Date
        let sessionModels: AntigravitySessionModels
    }

    static func generation(
        from blob: ArraySlice<UInt8>,
        index: Int64?,
        context: Context) -> AntigravityGeneration? {
        guard let chatModel = ProtobufWire.message(1, in: blob),
              let usage = ProtobufWire.message(4, in: chatModel) else { return nil }
        let reasoning = ProtobufWire.count(9, in: usage)
        let responseOutput = ProtobufWire.count(10, in: usage)
        let totalOutput = ProtobufWire.count(3, in: usage)
        let tokens = AntigravityTokenCounts(
            input: ProtobufWire.count(2, in: usage),
            output: responseOutput > 0 ? responseOutput : max(0, totalOutput - reasoning),
            cacheRead: ProtobufWire.count(5, in: usage),
            cacheWrite: ProtobufWire.count(4, in: usage),
            reasoning: reasoning)
        guard !tokens.isEmpty else { return nil }
        let responseID = ProtobufWire.string(11, in: usage)

        // agy <= 1.1.17 stamps each generation at `#9.#4`; later versions only stamp the matching
        // planner step, joined by response ID or generation index.
        let date = ProtobufWire.message(9, in: chatModel)
            .flatMap { ProtobufWire.message(4, in: $0) }
            .flatMap(ProtobufWire.timestamp)
            ?? responseID.flatMap { context.stepDatesByResponseID[$0] }
            ?? index.flatMap { context.stepDatesByGenerationIndex[$0] }
            ?? context.sessionDate

        let responseModel = ProtobufWire.string(19, in: chatModel)
        let label = ProtobufWire.string(21, in: chatModel)
        // A label this file ties to two different models must not fall back to its fixed mapping.
        let labelModel = context.sessionModels.isAmbiguous(label)
            ? nil : label.flatMap(AntigravityModels.modelID(forDisplayLabel:))
        let rawModel = responseModel.flatMap { AntigravityModels.isRoutingLabel($0) ? nil : $0 }
            ?? context.sessionModels.recover(label: label)
            ?? labelModel
            ?? responseModel
        return AntigravityGeneration(
            date: date,
            model: rawModel.map(AntigravityModels.canonicalModelID),
            responseID: responseID,
            tokens: tokens)
    }
}

/// Recovers the `#19` model ID for generations that omit it (observed on continuation and tool
/// turns) from sibling generations of the same conversation that share the `#21` display label.
/// A display label is only a join key inside one file and never a pricing key.
struct AntigravitySessionModels {
    private var modelByLabel: [String: String] = [:]
    private var ambiguousLabels: Set<String> = []
    private var soleModel: String?

    init(chatModels: [ArraySlice<UInt8>]) {
        var candidates: [String: String?] = [:]
        var distinctModels = Set<String>()
        var unresolvedLabels: [String] = []
        for chatModel in chatModels {
            let label = ProtobufWire.string(21, in: chatModel)
            guard let model = ProtobufWire.string(19, in: chatModel),
                  !AntigravityModels.isRoutingLabel(model) else {
                if let label {
                    unresolvedLabels.append(label)
                }
                continue
            }
            distinctModels.insert(AntigravityModels.canonicalModelID(model))
            guard let label else { continue }
            switch candidates[label] {
            case .none:
                candidates[label] = model
            case let .some(.some(existing)) where existing != model
                && AntigravityModels.canonicalModelID(existing) != AntigravityModels.canonicalModelID(model):
                // One label naming two different priced models is no evidence at all.
                candidates[label] = .some(nil)
            default:
                break
            }
        }
        modelByLabel = candidates.compactMapValues { $0 }
        ambiguousLabels = Set(candidates.keys.filter { modelByLabel[$0] == nil })
        // A label no generation identified proves the file used a model it never names, so a
        // single named model is not the only model and must not absorb unlabelled generations.
        let everyLabelIdentified = unresolvedLabels.allSatisfy { modelByLabel[$0] != nil }
        soleModel = distinctModels.count == 1 && everyLabelIdentified ? distinctModels.first : nil
    }

    func recover(label: String?) -> String? {
        guard let label else { return soleModel }
        return modelByLabel[label]
    }

    func isAmbiguous(_ label: String?) -> Bool {
        label.map(ambiguousLabels.contains) ?? false
    }
}

enum AntigravityModels {
    /// `gemini-default` names the router that served a request, never the model that answered.
    static func isRoutingLabel(_ model: String) -> Bool {
        model.trimmingCharacters(in: .whitespaces).lowercased() == "gemini-default"
    }

    /// Only labels verified against real conversation databases; labels can be renamed or localized.
    static func modelID(forDisplayLabel label: String) -> String? {
        switch label.trimmingCharacters(in: .whitespaces) {
        case "Gemini 3.5 Flash (Low)", "Gemini 3.5 Flash (Medium)", "Gemini 3.5 Flash (High)":
            "gemini-3.5-flash"
        default:
            nil
        }
    }

    /// Antigravity response-model IDs that are internal routes to a public model. Thinking-level
    /// variants of one model share its price, so they collapse to the public ID.
    static func canonicalModelID(_ model: String) -> String {
        let key = model.trimmingCharacters(in: .whitespaces).lowercased()
        return aliases[key] ?? model
    }

    private static let aliases: [String: String] = [
        "gemini-pro-default": "gemini-3.1-pro",
        "gemini-pro-agent": "gemini-3.1-pro",
        "gemini-3-flash-agent": "gemini-3.5-flash",
        "gemini-3-flash-a": "gemini-3.5-flash",
        "gemini-3-flash-b": "gemini-3.5-flash",
        "gemini-3.5-flash-low": "gemini-3.5-flash",
        "gemini-flash-worker-agy": "gemini-4-hydrogen",
        "gemini-pro-orchestrator-neon": "gemini-4-neon",
        "gemini-pro-orchestrator-argon": "gemini-4-argon",
        "gemini-pro-orchestrator-g1-pro": "gemini-4-argon",
        "gemini-pro-orchestrator": "gemini-4-carbon",
    ]
}
