import Foundation

public enum CustomProviderProtocol: String, Codable, CaseIterable, Sendable, Identifiable {
    case openAIChat = "openai_chat"
    case openAIResponses = "openai_responses"
    case anthropic = "anthropic"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .openAIChat: L("OpenAI-Compatible")
        case .openAIResponses: "OpenAI Responses"
        case .anthropic: L("Anthropic-Compatible")
        }
    }
}

public struct CustomModelSpec: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String?
    public let contextWindow: Int64?
    public let reasoning: Bool?

    public init(id: String, name: String? = nil, contextWindow: Int64? = nil, reasoning: Bool? = nil) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.reasoning = reasoning
    }
}

public struct CustomProvider: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let protocolKind: CustomProviderProtocol
    public let baseUrl: String
    public let hasApiKey: Bool
    public let headers: [String: String]?
    public let models: [CustomModelSpec]?
    public let enabled: Bool
    public let createdAt: String?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name, baseUrl, hasApiKey, headers, models, enabled, createdAt, updatedAt
        case protocolKind = "protocol"
    }

    public init(
        id: String,
        name: String,
        protocolKind: CustomProviderProtocol = .openAIChat,
        baseUrl: String,
        hasApiKey: Bool = false,
        headers: [String: String]? = nil,
        models: [CustomModelSpec]? = nil,
        enabled: Bool = true,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.baseUrl = baseUrl
        self.hasApiKey = hasApiKey
        self.headers = headers
        self.models = models
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct CustomProviderPreset: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let protocolKind: CustomProviderProtocol
    public let baseUrl: String
    public let requiresKey: Bool
    public let headers: [String: String]?
    public let defaultModels: [CustomModelSpec]?

    enum CodingKeys: String, CodingKey {
        case id, name, baseUrl, requiresKey, headers, defaultModels
        case protocolKind = "protocol"
    }
}

public struct CustomProvidersListResponse: Codable, Equatable, Sendable {
    public let providers: [CustomProvider]
    public let presets: [CustomProviderPreset]?
}

public struct UpsertCustomProviderRequest: Encodable, Sendable {
    public let id: String
    public let name: String
    public let protocolKind: CustomProviderProtocol
    public let baseUrl: String
    public let apiKey: String?
    public let headers: [String: String]?
    public let models: [CustomModelSpec]?
    public let enabled: Bool
    public let discoverModels: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, baseUrl, apiKey, headers, models, enabled, discoverModels
        case protocolKind = "protocol"
    }

    public init(
        id: String,
        name: String,
        protocolKind: CustomProviderProtocol,
        baseUrl: String,
        apiKey: String? = nil,
        headers: [String: String]? = nil,
        models: [CustomModelSpec]? = nil,
        enabled: Bool = true,
        discoverModels: Bool = false
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.baseUrl = baseUrl
        self.apiKey = apiKey
        self.headers = headers
        self.models = models
        self.enabled = enabled
        self.discoverModels = discoverModels
    }
}

public struct UpsertCustomProviderResponse: Codable, Equatable, Sendable {
    public let provider: CustomProvider
    public let discoverWarning: String?
}

public struct DiscoverCustomProviderModelsResponse: Codable, Equatable, Sendable {
    public let provider: CustomProvider
    public let models: [CustomModelSpec]
}

public struct ProviderKeysStatusResponse: Codable, Equatable, Sendable {
    public let providerKeys: [String: Bool]
    public let cliAvailable: [String: Bool]
    public let baseUrls: [String: String]?

    public init(
        providerKeys: [String: Bool] = [:],
        cliAvailable: [String: Bool] = [:],
        baseUrls: [String: String]? = nil
    ) {
        self.providerKeys = providerKeys
        self.cliAvailable = cliAvailable
        self.baseUrls = baseUrls
    }
}
