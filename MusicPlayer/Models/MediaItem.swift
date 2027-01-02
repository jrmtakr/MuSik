import Foundation

struct MediaItem: Identifiable, Hashable, Codable {
    let id: UUID
    let name: String
    let fileName: String
    let relativePath: String
    var fileSize: Int64 = 0 {
        didSet {
            if fileSize != oldValue {
                formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            }
        }
    }
    var dateAdded: Date = .now
    var durationSeconds: Double?
    var metadataTitle: String?
    var artist: String?
    var album: String? = nil
    var uploaderName: String? = nil
    var releaseTags: [String]? = nil
    private(set) var formattedFileSize: String

    private enum CodingKeys: String, CodingKey {
        case id, name, fileName, relativePath, fileSize, dateAdded, durationSeconds
        case metadataTitle, artist, album, uploaderName, releaseTags
    }

    init(
        id: UUID,
        name: String,
        fileName: String,
        relativePath: String,
        fileSize: Int64 = 0,
        dateAdded: Date = .now,
        durationSeconds: Double? = nil,
        metadataTitle: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        uploaderName: String? = nil,
        releaseTags: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.dateAdded = dateAdded
        self.durationSeconds = durationSeconds
        self.metadataTitle = metadataTitle
        self.artist = artist
        self.album = album
        self.uploaderName = uploaderName
        self.releaseTags = releaseTags
        self.formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        fileName = try container.decode(String.self, forKey: .fileName)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        fileSize = try container.decodeIfPresent(Int64.self, forKey: .fileSize) ?? 0
        dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded) ?? .now
        durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds)
        metadataTitle = try container.decodeIfPresent(String.self, forKey: .metadataTitle)
        artist = try container.decodeIfPresent(String.self, forKey: .artist)
        album = try container.decodeIfPresent(String.self, forKey: .album)
        uploaderName = try container.decodeIfPresent(String.self, forKey: .uploaderName)
        releaseTags = try container.decodeIfPresent([String].self, forKey: .releaseTags)
        formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(fileName, forKey: .fileName)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encode(fileSize, forKey: .fileSize)
        try container.encode(dateAdded, forKey: .dateAdded)
        try container.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try container.encodeIfPresent(metadataTitle, forKey: .metadataTitle)
        try container.encodeIfPresent(artist, forKey: .artist)
        try container.encodeIfPresent(album, forKey: .album)
        try container.encodeIfPresent(uploaderName, forKey: .uploaderName)
        try container.encodeIfPresent(releaseTags, forKey: .releaseTags)
    }

    var displayTitle: String {
        if let metadataTitle, !metadataTitle.isEmpty {
            return metadataTitle
        }
        return name
    }

    var displayArtist: String {
        if let artist {
            let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !ArtistDatabase.isUnknownArtistPlaceholder(trimmed) {
                return trimmed
            }
        }
        return "Unknown artist"
    }

    var hasKnownArtist: Bool {
        guard let artist else { return false }
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !ArtistDatabase.isUnknownArtistPlaceholder(trimmed)
    }

    static let appleNativeAudioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "aiff", "caf", "alac", "m4b", "m4r"
    ]

    static let appleNativeVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "movpkg"
    ]

    static let ffmpegVideoExtensions: Set<String> = [
        "mkv", "avi", "webm", "flv", "wmv", "rmvb", "ts", "m2ts",
        "vob", "ogv", "divx", "3gp", "mpg", "mpeg", "f4v", "asf"
    ]

    static let ffmpegAudioExtensions: Set<String> = [
        "ogg", "opus", "wma", "ape", "ac3", "dts", "amr"
    ]

    static let allVideoExtensions: Set<String> = appleNativeVideoExtensions.union(ffmpegVideoExtensions)
    static let allAudioExtensions: Set<String> = appleNativeAudioExtensions.union(ffmpegAudioExtensions)
    static let allSupportedExtensions: Set<String> = allVideoExtensions.union(allAudioExtensions)

    var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    var isHLS: Bool {
        fileExtension == "movpkg"
    }

    var isVideo: Bool {
        Self.allVideoExtensions.contains(fileExtension)
    }

    var prefersFFmpegEngine: Bool {
        Self.ffmpegVideoExtensions.contains(fileExtension) || Self.ffmpegAudioExtensions.contains(fileExtension)
    }

    var folderRelativePath: String {
        let dir = (relativePath as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    var fileURL: URL {
        Self.documentsDirectory.appendingPathComponent(relativePath)
    }

    var formattedDuration: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
        return MediaTimeFormatter.format(durationSeconds)
    }

    static let documentsDirectory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
}

struct LocalFile: Identifiable, Hashable, Codable {
    let id: UUID
    let name: String
    let fileName: String
    let relativePath: String
    var fileSize: Int64 = 0 {
        didSet {
            if fileSize != oldValue {
                formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            }
        }
    }
    var dateAdded: Date = .now
    private(set) var formattedFileSize: String

    private enum CodingKeys: String, CodingKey {
        case id, name, fileName, relativePath, fileSize, dateAdded
    }

    init(
        id: UUID,
        name: String,
        fileName: String,
        relativePath: String,
        fileSize: Int64 = 0,
        dateAdded: Date = .now
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.dateAdded = dateAdded
        self.formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        fileName = try container.decode(String.self, forKey: .fileName)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        fileSize = try container.decodeIfPresent(Int64.self, forKey: .fileSize) ?? 0
        dateAdded = try container.decodeIfPresent(Date.self, forKey: .dateAdded) ?? .now
        formattedFileSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(fileName, forKey: .fileName)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encode(fileSize, forKey: .fileSize)
        try container.encode(dateAdded, forKey: .dateAdded)
    }

    var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    var folderRelativePath: String {
        let dir = (relativePath as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    var fileURL: URL {
        MediaItem.documentsDirectory.appendingPathComponent(relativePath)
    }

    var isImage: Bool {
        ["png", "jpg", "jpeg", "heic", "gif", "webp", "bmp"].contains(fileExtension)
    }

    var isArchive: Bool {
        ["zip", "cbz"].contains(fileExtension)
    }

    var isReadableText: Bool {
        ["txt", "md", "rtf", "html", "htm", "log", "json", "xml", "csv"].contains(fileExtension)
    }

    var systemImage: String {
        switch fileExtension {
        case "pdf": return "doc.richtext.fill"
        case "png", "jpg", "jpeg", "heic", "gif", "webp", "bmp": return "photo.fill"
        case "txt", "md", "rtf", "log": return "doc.text.fill"
        case "zip", "cbz", "tar", "gz", "7z": return "archivebox.fill"
        case "csv", "xls", "xlsx", "numbers": return "tablecells.fill"
        case "doc", "docx", "pages": return "doc.fill"
        case "ppt", "pptx", "key": return "rectangle.on.rectangle.angled"
        case "json", "xml", "swift", "py", "js", "html", "htm": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }
}

struct LocalFolder: Identifiable, Hashable {
    let id: UUID
    let name: String
    let relativePath: String
    var itemCount: Int = 0
    var dateModified: Date = .now

    var parentRelativePath: String {
        let dir = (relativePath as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    var folderURL: URL {
        MediaItem.documentsDirectory.appendingPathComponent(relativePath, isDirectory: true)
    }
}

struct Playlist: Identifiable, Hashable, Codable {
    let id: UUID
    var name: String
    var itemFileNames: [String]
    var dateCreated: Date = .now
    var customCoverFileName: String?
}

enum RepeatMode: String, CaseIterable, Codable {
    case off = "off"
    case all = "all"
    case one = "one"

    var label: String {
        switch self {
        case .off: return "Pause After All"
        case .all: return "Loop All"
        case .one: return "Single Loop"
        }
    }

    var systemImage: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

enum DuplicateConflictAction {
    case overwrite
    case keepBoth
}

enum MediaTimeFormatter {
    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
