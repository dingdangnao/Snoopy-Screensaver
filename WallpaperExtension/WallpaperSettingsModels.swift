// Experimental. What the Wallpaper and Screen Saver panes of System Settings
// list for this extension. WallpaperAgent asks with
// provideSettingsViewModelsWithContentTypes:reply: and expects a
// WallpaperSettingsViewModelsXPC, whose value is a Swift Codable struct of
// WallpaperTypes archived under the key "WallpaperSettingsViewModels".
//
// Apple does not publish those types. The mirrors below encode the same
// keyed containers; their shape follows the open-source Aerial wallpaper
// extension (MIT, AerialScreensaver/Aerial, WallpaperExtension/XPC), which
// matched them against the framework. Enum cases encode as a key holding an
// empty container: `.none` is {"none": {}}.
import AppKit
import Foundation

enum WallpaperSettingsModels {
    static let choiceIdentifier = "snoopy"

    /// One Snoopy entry, in both the Wallpaper and the Screen Saver lists.
    static func make() -> AnyObject? {
        let provider = Bundle.main.bundleIdentifier ?? "com.dingdangnao.snoopy.wallpaper"
        guard let thumbnail = thumbnailURL() else {
            wallpaperLog.error("settings: no thumbnail")
            return nil
        }
        let choiceID = ChoiceID(id: choiceIdentifier, descriptor: ChoiceIDDescriptor(
            provider: provider, identifier: choiceIdentifier, files: [], configuration: Data(choiceIdentifier.utf8)))
        let item = SettingsItem(
            id: choiceID, localizedName: "Snoopy", thumbnail: .image(url: thumbnail),
            choice: ChoiceDescriptor(
                id: choiceID, provider: provider, identifier: choiceIdentifier, name: "Snoopy",
                localizedDescription: "Snoopy", thumbnail: .image(url: thumbnail), isDownloaded: true, options: []),
            contentBadge: .none, showInTopLevel: true, sortOrder: 0, disposability: .none)
        let group = SettingsGroup(
            id: GroupID(id: "snoopy-group"), items: [item], localizedName: "Snoopy", disposability: .none,
            sortOrder: -50, sortID: GroupSortID(id: "com.apple.wallpaper.aerials"), allChoiceID: nil,
            shouldHideItemLabels: false, contextMenu: nil, thumbnail: nil)
        let model = SettingsViewModel(groups: [group], refreshPolicy: .default, isModificationDisabled: false)
        // The agent offers an extension for the screen saver only when
        // `screenSaver` is set.
        return realObject(SettingsViewModels(desktop: model, screenSaver: model))
    }

    /// Archives the mirror under a stand-in class name and reads it back as
    /// WallpaperSettingsViewModelsXPC, whose initWithCoder: decodes the value.
    private static func realObject(_ models: SettingsViewModels) -> AnyObject? {
        guard let realClass = NSClassFromString("WallpaperSettingsViewModelsXPC") else {
            wallpaperLog.error("settings: WallpaperSettingsViewModelsXPC missing")
            return nil
        }
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: Envelope(models), requiringSecureCoding: false)
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
            unarchiver.requiresSecureCoding = false
            unarchiver.decodingFailurePolicy = .setErrorAndReturn
            unarchiver.setClass(realClass, forClassName: Envelope.archivedName)
            let object = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as AnyObject?
            if let error = unarchiver.error { wallpaperLog.error("settings: \(error.localizedDescription, privacy: .public)") }
            unarchiver.finishDecoding()
            return object
        } catch {
            wallpaperLog.error("settings: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static let thumbnailLock = NSLock()

    /// The agent reads the picture from this URL; the extension's own
    /// caches are readable to it. Synchronized and replaced atomically so
    /// concurrent XPC requests never race with WallpaperAgent reading it.
    private static func thumbnailURL() -> URL? {
        guard let source = Bundle.main.url(forResource: "ScreenSaverPreview", withExtension: "png") else { return nil }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return source }
        thumbnailLock.lock()
        defer { thumbnailLock.unlock() }
        let manager = FileManager.default
        try? manager.createDirectory(at: caches, withIntermediateDirectories: true)
        let target = caches.appendingPathComponent("snoopy-wallpaper-thumbnail.png")
        let sourceValues = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let targetValues = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if let sSize = sourceValues?.fileSize, let tSize = targetValues?.fileSize, sSize == tSize,
           let sDate = sourceValues?.contentModificationDate, let tDate = targetValues?.contentModificationDate,
           sDate == tDate {
            return target
        }
        let temp = caches.appendingPathComponent(".tmp-thumbnail-\(UUID().uuidString).png")
        do {
            try manager.copyItem(at: source, to: temp)
            if manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: temp)
            } else {
                try manager.moveItem(at: temp, to: target)
            }
            return target
        } catch {
            try? manager.removeItem(at: temp)
            return manager.fileExists(atPath: target.path) ? target : source
        }
    }

    @objc(SnoopySettingsViewModelsEnvelope)
    private final class Envelope: NSObject, NSSecureCoding {
        static let archivedName = "SnoopySettingsViewModelsEnvelope"
        static let supportsSecureCoding = true
        let models: SettingsViewModels
        init(_ models: SettingsViewModels) { self.models = models }
        required init?(coder: NSCoder) { nil }
        func encode(with coder: NSCoder) {
            do { try (coder as? NSKeyedArchiver)?.encodeEncodable(models, forKey: "WallpaperSettingsViewModels") }
            catch { wallpaperLog.error("settings: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: Mirrors of WallpaperTypes

    struct SettingsViewModels: Encodable { var desktop: SettingsViewModel?; var screenSaver: SettingsViewModel? }
    struct SettingsViewModel: Encodable { var groups: [SettingsGroup]; var refreshPolicy: RefreshPolicy; var isModificationDisabled: Bool }
    struct SettingsGroup: Encodable {
        var id: GroupID
        var items: [SettingsItem]
        var localizedName: String
        var disposability: Disposability
        var sortOrder: Int
        var sortID: GroupSortID
        var allChoiceID: ChoiceID?
        var shouldHideItemLabels: Bool
        var contextMenu: ContextMenu?
        var thumbnail: Data?
    }
    struct GroupID: Encodable { var id: String }
    struct GroupSortID: Encodable { var id: String }
    struct ChoiceID: Encodable { var id: String; var descriptor: ChoiceIDDescriptor }
    struct ChoiceIDDescriptor: Encodable {
        var provider: ProviderID
        var identifier: String
        var files: [URL]
        var configuration: Data
        init(provider: String, identifier: String, files: [URL], configuration: Data) {
            self.provider = ProviderID(provider); self.identifier = identifier; self.files = files; self.configuration = configuration
        }
    }
    struct SettingsItem: Encodable {
        var id: ChoiceID
        var localizedName: String
        var thumbnail: Thumbnail
        var choice: ChoiceDescriptor
        var contentBadge: ContentBadge
        var showInTopLevel: Bool
        var sortOrder: Int
        var disposability: Disposability
    }
    struct ChoiceDescriptor: Encodable {
        var id: ChoiceID
        var provider: ProviderID
        var identifier: String
        var name: String?
        var localizedDescription: String
        var thumbnail: Thumbnail
        var isDownloaded: Bool
        /// Always empty: the agent decodes options as one-key enums.
        var options: [Never]
        init(id: ChoiceID, provider: String, identifier: String, name: String?, localizedDescription: String,
             thumbnail: Thumbnail, isDownloaded: Bool, options: [Never]) {
            self.id = id; self.provider = ProviderID(provider); self.identifier = identifier; self.name = name
            self.localizedDescription = localizedDescription; self.thumbnail = thumbnail
            self.isDownloaded = isDownloaded; self.options = options
        }
    }
    /// A single string.
    struct ProviderID: Encodable {
        let rawValue: String
        init(_ rawValue: String) { self.rawValue = rawValue }
        func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue) }
    }
    struct ContextMenu: Encodable { var items: [ContextMenuItem] }
    struct ContextMenuItem: Encodable { var identifier: String; var name: String }

    enum Thumbnail: Encodable {
        case image(url: URL)
        private enum Keys: String, CodingKey { case image }
        private enum ImageKeys: String, CodingKey { case url }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: Keys.self)
            switch self {
            case let .image(url):
                var nested = container.nestedContainer(keyedBy: ImageKeys.self, forKey: .image)
                try nested.encode(url, forKey: .url)
            }
        }
    }
    enum Disposability: String, Encodable, CodingKey {
        case none
        func encode(to encoder: Encoder) throws { try WallpaperSettingsModels.encodeCase(self, to: encoder) }
    }
    enum ContentBadge: String, Encodable, CodingKey {
        case none, video, dynamic
        func encode(to encoder: Encoder) throws { try WallpaperSettingsModels.encodeCase(self, to: encoder) }
    }
    enum RefreshPolicy: String, Encodable, CodingKey {
        case `default`
        func encode(to encoder: Encoder) throws { try WallpaperSettingsModels.encodeCase(self, to: encoder) }
    }
    fileprivate enum NoKeys: CodingKey {}
    /// A case without values: its name holding an empty container.
    fileprivate static func encodeCase<Key: CodingKey>(_ key: Key, to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        _ = container.nestedContainer(keyedBy: NoKeys.self, forKey: key)
    }
}
