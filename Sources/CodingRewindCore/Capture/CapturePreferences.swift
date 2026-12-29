// SPDX-License-Identifier: MIT

public struct CapturePreferences: Equatable, Sendable {
    public let defaultPlace: PlaceRef?
    public let defaultTags: [String]
    public let includeContext: Bool
    public let enrichWithAI: Bool

    public init(
        defaultPlace: PlaceRef? = nil,
        defaultTags: [String] = [],
        includeContext: Bool = true,
        enrichWithAI: Bool = true
    ) {
        self.defaultPlace = defaultPlace?.kind == .person ? nil : defaultPlace
        self.defaultTags = ClipTags.extractUserCustomTags(fromTags: defaultTags)
        self.includeContext = includeContext
        self.enrichWithAI = enrichWithAI
    }

    public static func normalizedTag(_ rawTag: String) -> String? {
        ClipTags.sanitizeUserCustomTag(rawTag)
    }
}
