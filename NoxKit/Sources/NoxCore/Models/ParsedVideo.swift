import Foundation

public struct ParsedVideo: Identifiable {
    public let id = UUID()
    public let title: String
    public let pageURL: URL
    public let variants: [VideoVariant]
    public let sourceDocumentID: UUID?

    public init(title: String, pageURL: URL, variants: [VideoVariant], sourceDocumentID: UUID? = nil) {
        self.sourceDocumentID = sourceDocumentID
        self.title = title
        self.pageURL = pageURL
        self.variants = variants
    }
}
