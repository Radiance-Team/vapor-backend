import Fluent
import Vapor

struct WallpaperCreateQueryV1: Content {
    let name: String?
    let aiUse: String?
    let tags: String?
    let keywords: String?
    let artistIDs: String?
    
    // Computed properties for parsed data
    var parsedTags: [String] {
        tags?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
    }
    
    var parsedKeywords: [String] {
        keywords?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
    }
    
    var parsedArtistIDs: [UUID] {
        artistIDs?.components(separatedBy: ",").compactMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespaces)) } ?? []
    }
    
}

struct WallpaperUpdateQueryV1: Content {
    let name: String?
    let aiUse: String?
    let tags: String?
    let keywords: String?
    let artistIDs: String?
    let replaceImage: Bool?
    
    // Computed properties for parsed data
    var parsedTags: [String]? {
        tags?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    
    var parsedKeywords: [String]? {
        keywords?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    
    var parsedArtistIDs: [UUID]? {
        artistIDs?.components(separatedBy: ",").compactMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespaces)) }
    }
    
}

struct WallpaperCreateWithURLDTOV1: Content {
    let name: String
    let imageURL: URL
    let proxyImageURL: URL
    let aiUse: String?
    let tags: [String]?
    let keywords: [String]?
    let artistIDs: [UUID]
    
    init(
        name: String,
        imageURL: URL,
        proxyImageURL: URL,
        aiUse: String? = "none",
        tags: [String]? = [],
        keywords: [String]? = [],
        artistIDs: [UUID]
    ) {
        self.name = name
        self.imageURL = imageURL
        self.proxyImageURL = proxyImageURL
        self.aiUse = aiUse
        self.tags = tags
        self.keywords = keywords
        self.artistIDs = artistIDs
    }
}

struct WallpaperUpdateWithURLDTOV1: Content {
    let name: String?
    let imageURL: URL?
    let proxyImageURL: URL?
    let aiUse: String?
    let tags: [String]?
    let keywords: [String]?
    let artistIDs: [UUID]?
    
    init(
        name: String? = nil,
        imageURL: URL? = nil,
        proxyImageURL: URL? = nil,
        aiUse: String? = nil,
        tags: [String]? = nil,
        keywords: [String]? = nil,
        artistIDs: [UUID]? = nil
    ) {
        self.name = name
        self.imageURL = imageURL
        self.proxyImageURL = proxyImageURL
        self.aiUse = aiUse
        self.tags = tags
        self.keywords = keywords
        self.artistIDs = artistIDs
    }
}
