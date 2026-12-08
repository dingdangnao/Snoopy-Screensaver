// Experimental wallpaper extension for WallpaperAgent (macOS 26+).
//
// WallpaperAgent draws the desktop, the lock screen and the screen saver from
// one wallpaper. An extension of the private com.apple.wallpaper extension
// point hands it a remote Core Animation context per wallpaper window; the
// agent keeps compositing it on the desktop, unlike a legacy screen saver.
// The payload types are Swift values inside private Objective-C wrappers, so
// requests are read by reflection and replies are filled in by ivar offset.
import AppKit
import AVFoundation
import ExtensionFoundation
import Foundation
import IOKit.ps
import IOSurface
import ObjectiveC
import QuartzCore
import XPC
import os

let wallpaperLog = Logger(subsystem: "com.dingdangnao.snoopy.wallpaper", category: "extension")

@main
final class SnoopyWallpaperExtension: NSObject, AppExtension {
    required override init() {
        // The payload classes live in WallpaperExtensionKit, which nothing
        // else in this process loads.
        _ = dlopen("/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework/WallpaperExtensionKit", RTLD_LAZY)
        WallpaperRuntime.installSnapshotEncoding()
        super.init()
        wallpaperLog.notice("extension started, pid \(getpid(), privacy: .public)")
    }

    var configuration: some AppExtensionConfiguration { WallpaperConnection() }
}

struct WallpaperConnection: AppExtensionConfiguration {
    func accept(connection: NSXPCConnection) -> Bool {
        let exported = NSXPCInterface(with: WallpaperExtensionXPCProtocol.self)
        WallpaperRuntime.allowPayloadClasses(on: exported)
        let proxy = WallpaperConnectionHandler(owner: WallpaperHandler.shared)
        connection.exportedInterface = exported
        connection.remoteObjectInterface = NSXPCInterface(with: WallpaperExtensionProxyXPCProtocol.self)
        connection.exportedObject = proxy
        connection.invalidationHandler = {
            wallpaperLog.notice("connection invalidated; releasing owned wallpapers")
            proxy.invalidateAllOwned()
        }
        connection.resume()
        wallpaperLog.notice("accepted connection from pid \(connection.processIdentifier, privacy: .public)")
        return true
    }
}

// MARK: - Private payloads

enum WallpaperRuntime {
    private static let payloadClassNames = [
        "WallpaperIDXPC", "WallpaperCreationRequestXPC", "WallpaperUpdateRequestXPC",
        "WallpaperRemoteContextXPC", "WallpaperSnapshotXPC", "WallpaperContentTypeSetXPC",
        "WallpaperChoiceIDXPC", "WallpaperChoiceIDsXPC", "WallpaperExtensionChoiceRequestXPC",
        "WallpaperChoiceRequestAdditionResultXPC", "WallpaperDebugRequestXPC", "WallpaperDebugResponseXPC",
        "WallpaperMigrationVersionXPC", "WallpaperSettingsViewModelsXPC", "AuditTokenXPC",
    ]

    /// Object arguments and reply arguments of every selector.
    private static let objectArguments: [(String, [Int], [Int])] = [
        ("acquireWithId:request:reply:", [0, 1], [0, 1]),
        ("updateWithId:request:reply:", [0, 1], [0]),
        ("invalidateWithId:reply:", [0], [0]),
        ("snapshotWithId:reply:", [0], [0, 1]),
        ("provideSettingsViewModelsWithContentTypes:reply:", [0], [0, 1]),
        ("addChoiceRequestWithChoiceRequest:onBehalfOfProcess:reply:", [0, 1], [0, 1]),
        ("removeChoiceRequestWithChoiceRequest:reply:", [0], [0]),
        ("selectedChoicesDidChangeFor:reply:", [0], [0]),
        ("invokeContextMenuActionWithMenuItemID:groupItemID:reply:", [0, 1], [0]),
        ("isChoiceDownloadedWith:reply:", [0], [1]),
        ("downloadWithChoiceID:reply:", [0], [0]),
        ("pauseDownloadFor:reply:", [0], [0]),
        ("cancelDownloadFor:reply:", [0], [0]),
        ("resumeDownloadFor:reply:", [0], [0]),
        ("removeDownloadFor:reply:", [0], [0]),
        ("migrateSelectedChoiceFor:reply:", [0], [0, 1]),
        ("migrateFrom:to:reply:", [0, 1], [0]),
        ("skipShuffledContentWithId:reply:", [0], [0]),
        ("canSkipShuffledContentWithId:reply:", [0], [1]),
        ("handleDebugRequestFor:reply:", [0], [0, 1]),
        ("handleNotificationWithNamed:reply:", [0], [0]),
    ]

    static func allowPayloadClasses(on interface: NSXPCInterface) {
        var classes: [AnyObject] = [NSString.self, NSNumber.self, NSData.self, NSArray.self,
                                    NSDictionary.self, NSURL.self, NSError.self, NSUUID.self, NSDate.self]
        classes += payloadClassNames.compactMap { objc_getClass($0) as AnyObject? }
        guard let allowed = NSSet(array: classes) as? Set<AnyHashable> else { return }
        for (name, arguments, replyArguments) in objectArguments {
            let selector = NSSelectorFromString(name)
            for (indices, ofReply) in [(arguments, false), (replyArguments, true)] {
                for index in indices {
                    if let exception = SnoopyCatchException({
                        interface.setClasses(allowed, for: selector, argumentIndex: index, ofReply: ofReply)
                    }) {
                        wallpaperLog.error("setClasses \(name, privacy: .public) \(index) \(ofReply): \(exception.reason ?? "", privacy: .public)")
                    }
                }
            }
        }
    }

    private static var snapshotSurfaceAssociationKey: UInt8 = 0

    private static func instance(of className: String, ivar: String) -> (AnyObject, UnsafeMutableRawPointer)? {
        guard let cls = objc_getClass(className) as? AnyClass,
              let variable = class_getInstanceVariable(cls, ivar),
              let created = class_createInstance(cls, 0) else {
            wallpaperLog.error("private SPI missing: \(className, privacy: .public).\(ivar, privacy: .public)")
            return nil
        }
        let object = created as AnyObject
        let offset = ivar_getOffset(variable)
        return (object, Unmanaged.passUnretained(object).toOpaque().advanced(by: offset))
    }

    /// The reply to acquire: the box holds the remote context's 32-bit ID.
    static func remoteContextReply(contextID: UInt32) -> AnyObject? {
        guard let (object, field) = instance(of: "WallpaperRemoteContextXPC", ivar: "box") else { return nil }
        field.storeBytes(of: contextID, as: UInt32.self)
        return object
    }

    /// Associate the IOSurface via ObjC runtime storage instead of writing a
    /// raw retained pointer into private ivar memory, so ARC releases every
    /// surface cleanly and Apple-created instances remain untouched.
    static func snapshotReply(surface: IOSurface) -> AnyObject? {
        guard let cls = objc_getClass("WallpaperSnapshotXPC") as? AnyClass,
              let created = class_createInstance(cls, 0) else { return nil }
        let object = created as AnyObject
        objc_setAssociatedObject(object, &snapshotSurfaceAssociationKey, surface, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return object
    }

    /// The agent decodes a snapshot from the XPC form of its IOSurface under
    /// "surface"; the stock encoder of this wrapper does not write it for an
    /// instance created here.
    static func installSnapshotEncoding() {
        guard let cls = objc_getClass("WallpaperSnapshotXPC") as? AnyClass,
              let method = class_getInstanceMethod(cls, NSSelectorFromString("encodeWithCoder:")) else {
            wallpaperLog.error("WallpaperSnapshotXPC.encodeWithCoder: not found")
            return
        }
        typealias Encode = @convention(c) (AnyObject, Selector, NSCoder) -> Void
        typealias EncodeXPCObject = @convention(c) (AnyObject, Selector, xpc_object_t, NSString) -> Void
        let encodeSelector = NSSelectorFromString("encodeWithCoder:")
        let original = unsafeBitCast(method_getImplementation(method), to: Encode.self)
        let replacement: @convention(block) (AnyObject, NSCoder) -> Void = { object, coder in
            let xpcSelector = NSSelectorFromString("encodeXPCObject:forKey:")
            if let surface = objc_getAssociatedObject(object, &snapshotSurfaceAssociationKey) as? IOSurface,
               let coderClass = object_getClass(coder), class_respondsToSelector(coderClass, xpcSelector) {
                let encodeXPC = unsafeBitCast(class_getMethodImplementation(coderClass, xpcSelector), to: EncodeXPCObject.self)
                encodeXPC(coder, xpcSelector, IOSurfaceCreateXPCObject(unsafeBitCast(surface, to: IOSurfaceRef.self)), "surface")
                return
            }
            original(object, encodeSelector, coder)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    static func wallpaperID(_ value: Any?) -> String? {
        guard let object = value as? NSObject else { return nil }
        let text = String(describing: Mirror(reflecting: object).children.first?.value ?? "")
        return text.range(of: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
                          options: .regularExpression).map { String(text[$0]).uppercased() }
    }

    private static func unwrapped(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first.map { unwrapped($0.value) } ?? nil
    }

    private static func field(_ label: String, in value: Any) -> Any? {
        Mirror(reflecting: value).children.first { $0.label == label }.flatMap { unwrapped($0.value) }
    }

    /// "presentationMode: idle, activityState: active, ..." in the value's description.
    private static func describedValue(_ label: String, in text: String) -> String? {
        guard let start = text.range(of: label + ": ") else { return nil }
        let rest = text[start.upperBound...]
        let end = rest.firstIndex { $0 == "," || $0 == ")" } ?? rest.endIndex
        let cleaned = String(rest[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " \"."))
        return cleaned.split(separator: ".").last.map(String.init) ?? cleaned
    }

    static func request(_ value: Any?) -> WallpaperRequest {
        var request = WallpaperRequest()
        guard let object = value as? NSObject,
              let inner = Mirror(reflecting: object).children.first.flatMap({ unwrapped($0.value) }) else { return request }
        request.isPreview = field("isPreview", in: inner) as? Bool
        if let destination = field("destination", in: inner) {
            if let size = field("size", in: destination) as? CGSize, size.width > 0, size.height > 0 { request.size = size }
            if let scale = field("scaleFactor", in: destination) as? CGFloat, scale > 0 { request.scale = scale }
            if let scale = field("scaleFactor", in: destination) as? Double, scale > 0 { request.scale = CGFloat(scale) }
            request.displayID = field("directDisplayID", in: destination) as? UInt32
        }
        let text = String(describing: inner)
        request.presentationMode = describedValue("presentationMode", in: text)
        request.activityState = describedValue("activityState", in: text)
        return request
    }
}

struct WallpaperRequest {
    /// Missing from updates that only change the presentation mode.
    var size: CGSize?
    var scale: CGFloat?
    var displayID: UInt32?
    var isPreview: Bool?
    var presentationMode: String?
    var activityState: String?
}

// MARK: - Handler

/// Per-connection proxy so disconnecting XPC clients (System Settings preview
/// closing or WallpaperAgent restarting) automatically release their wallpapers.
final class WallpaperConnectionHandler: NSObject, WallpaperExtensionXPCProtocol {
    private let owner: WallpaperHandler
    private let connectionID = UUID()

    init(owner: WallpaperHandler) {
        self.owner = owner
    }

    func invalidateAllOwned() {
        owner.invalidateAll(for: connectionID)
    }

    func acquire(withId wallpaperID: Any?, request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.acquire(withId: wallpaperID, request: request, connectionID: connectionID, reply: reply)
    }
    func update(withId wallpaperID: Any?, request: Any?, reply: @escaping (Error?) -> Void) {
        owner.update(withId: wallpaperID, request: request, reply: reply)
    }
    func invalidate(withId wallpaperID: Any?, reply: @escaping (Error?) -> Void) {
        owner.invalidate(withId: wallpaperID, reply: reply)
    }
    func snapshot(withId wallpaperID: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.snapshot(withId: wallpaperID, reply: reply)
    }
    func provideSettingsViewModels(withContentTypes types: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.provideSettingsViewModels(withContentTypes: types, reply: reply)
    }
    func addChoiceRequest(withChoiceRequest request: Any?, onBehalfOfProcess process: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.addChoiceRequest(withChoiceRequest: request, onBehalfOfProcess: process, reply: reply)
    }
    func removeChoiceRequest(withChoiceRequest request: Any?, reply: @escaping (Error?) -> Void) {
        owner.removeChoiceRequest(withChoiceRequest: request, reply: reply)
    }
    func selectedChoicesDidChange(for wallpaperID: Any?, reply: @escaping (Error?) -> Void) {
        owner.selectedChoicesDidChange(for: wallpaperID, reply: reply)
    }
    func invokeContextMenuAction(withMenuItemID menuItemID: Any?, groupItemID: Any?, reply: @escaping (Error?) -> Void) {
        owner.invokeContextMenuAction(withMenuItemID: menuItemID, groupItemID: groupItemID, reply: reply)
    }
    func isChoiceDownloaded(with choiceID: Any?, reply: @escaping (Bool, Error?) -> Void) {
        owner.isChoiceDownloaded(with: choiceID, reply: reply)
    }
    func download(withChoiceID choiceID: Any?, reply: @escaping (Error?) -> Void) -> Progress? {
        owner.download(withChoiceID: choiceID, reply: reply)
    }
    func pauseDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) {
        owner.pauseDownload(for: choiceID, reply: reply)
    }
    func cancelDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) {
        owner.cancelDownload(for: choiceID, reply: reply)
    }
    func resumeDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) {
        owner.resumeDownload(for: choiceID, reply: reply)
    }
    func removeDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) {
        owner.removeDownload(for: choiceID, reply: reply)
    }
    func migrateSelectedChoice(for wallpaperID: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.migrateSelectedChoice(for: wallpaperID, reply: reply)
    }
    func migrate(from: Any?, to: Any?, reply: @escaping (Error?) -> Void) {
        owner.migrate(from: from, to: to, reply: reply)
    }
    func skipShuffledContent(withId wallpaperID: Any?, reply: @escaping (Error?) -> Void) {
        owner.skipShuffledContent(withId: wallpaperID, reply: reply)
    }
    func canSkipShuffledContent(withId wallpaperID: Any?, reply: @escaping (Bool, Error?) -> Void) {
        owner.canSkipShuffledContent(withId: wallpaperID, reply: reply)
    }
    func handleDebugRequest(for request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        owner.handleDebugRequest(for: request, reply: reply)
    }
    func handleNotification(withNamed name: Any?, reply: @escaping (Error?) -> Void) {
        owner.handleNotification(withNamed: name, reply: reply)
    }
}

final class WallpaperHandler: NSObject, WallpaperExtensionXPCProtocol {
    static let shared = WallpaperHandler()
    private let queue = DispatchQueue(label: "com.dingdangnao.snoopy.wallpaper.handler", qos: .userInitiated)
    private var wallpapers: [String: WallpaperPlayback] = [:]
    private var owners: [String: UUID] = [:]

    private static func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SnoopyWallpaperExtension", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func invalidateAll(for connectionID: UUID) {
        queue.async {
            let owned = self.owners.filter { $0.value == connectionID }.map(\.key)
            for id in owned {
                self.owners.removeValue(forKey: id)
                self.wallpapers.removeValue(forKey: id)?.invalidate()
            }
        }
    }

    func acquire(withId wallpaperID: Any?, request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        acquire(withId: wallpaperID, request: request, connectionID: nil, reply: reply)
    }

    func acquire(withId wallpaperID: Any?, request: Any?, connectionID: UUID?, reply: @escaping (Any?, Error?) -> Void) {
        queue.sync {
            guard let id = WallpaperRuntime.wallpaperID(wallpaperID) else {
                reply(nil, Self.failure(1, "invalid wallpaper ID"))
                return
            }
            let info = WallpaperRuntime.request(request)
            wallpaperLog.notice("acquire \(id, privacy: .public) size \(info.size.map { "\($0.width)x\($0.height)" } ?? "-", privacy: .public)@\(info.scale ?? 2, privacy: .public) display \(info.displayID.map(String.init) ?? "-", privacy: .public) mode \(info.presentationMode ?? "-", privacy: .public) activity \(info.activityState ?? "-", privacy: .public) preview \(info.isPreview.map { $0 ? "yes" : "no" } ?? "-", privacy: .public)")
            wallpapers.removeValue(forKey: id)?.invalidate()
            owners.removeValue(forKey: id)
            guard let playback = WallpaperPlayback.make(request: info) else {
                reply(nil, Self.failure(2, "remote context unavailable"))
                return
            }
            guard let response = WallpaperRuntime.remoteContextReply(contextID: playback.contextID) else {
                playback.invalidate()
                reply(nil, Self.failure(3, "WallpaperRemoteContextXPC unavailable"))
                return
            }
            wallpapers[id] = playback
            if let connectionID { owners[id] = connectionID }
            reply(response, nil)
        }
    }

    func update(withId wallpaperID: Any?, request: Any?, reply: @escaping (Error?) -> Void) {
        queue.sync {
            let info = WallpaperRuntime.request(request)
            let id = WallpaperRuntime.wallpaperID(wallpaperID)
            wallpaperLog.notice("update \(id ?? "-", privacy: .public) size \(info.size.map { "\($0.width)x\($0.height)" } ?? "-", privacy: .public) mode \(info.presentationMode ?? "-", privacy: .public) activity \(info.activityState ?? "-", privacy: .public)")
            if let id, let playback = wallpapers[id] { playback.update(info) }
            reply(nil)
        }
    }

    func invalidate(withId wallpaperID: Any?, reply: @escaping (Error?) -> Void) {
        queue.sync {
            let id = WallpaperRuntime.wallpaperID(wallpaperID)
            wallpaperLog.notice("invalidate \(id ?? "-", privacy: .public)")
            if let id {
                owners.removeValue(forKey: id)
                wallpapers.removeValue(forKey: id)?.invalidate()
            }
            reply(nil)
        }
    }

    func snapshot(withId wallpaperID: Any?, reply: @escaping (Any?, Error?) -> Void) {
        queue.async {
            let id = WallpaperRuntime.wallpaperID(wallpaperID)
            let playback = id.flatMap { self.wallpapers[$0] } ?? self.wallpapers.values.first
            let surface = playback?.snapshotSurface() ?? WallpaperPlayback.placeholderSurface()
            wallpaperLog.notice("snapshot \(id ?? "-", privacy: .public) \(surface == nil ? "failed" : "ok", privacy: .public)")
            reply(surface.flatMap(WallpaperRuntime.snapshotReply), nil)
        }
    }

    func provideSettingsViewModels(withContentTypes types: Any?, reply: @escaping (Any?, Error?) -> Void) {
        let models = WallpaperSettingsModels.make()
        wallpaperLog.notice("provideSettingsViewModels: \(models.map { "\(type(of: $0))" } ?? "nil", privacy: .public)")
        reply(models, nil)
    }

    func addChoiceRequest(withChoiceRequest request: Any?, onBehalfOfProcess process: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }
    func removeChoiceRequest(withChoiceRequest request: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func selectedChoicesDidChange(for wallpaperID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func invokeContextMenuAction(withMenuItemID menuItemID: Any?, groupItemID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func isChoiceDownloaded(with choiceID: Any?, reply: @escaping (Bool, Error?) -> Void) { reply(true, nil) }
    func download(withChoiceID choiceID: Any?, reply: @escaping (Error?) -> Void) -> Progress? { reply(nil); return nil }
    func pauseDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func cancelDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func resumeDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func removeDownload(for choiceID: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func migrateSelectedChoice(for wallpaperID: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }
    func migrate(from: Any?, to: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    /// The system's own "next" for wallpapers that change content. It names
    /// one display. Displays showing one scene move on together: the leading
    /// one decides for all, and still scenes count the request on each.
    func skipShuffledContent(withId wallpaperID: Any?, reply: @escaping (Error?) -> Void) {
        queue.sync {
            let id = WallpaperRuntime.wallpaperID(wallpaperID)
            wallpaperLog.notice("skip \(id ?? "-", privacy: .public)")
            let target = id.flatMap { wallpapers[$0] }
            let all = Array(wallpapers.values)
            DispatchQueue.main.async {
                if let target, !target.sharesScenes { target.advanceToNextScene() }
                else { all.filter { target == nil || $0.sharesScenes }.forEach { $0.advanceToNextScene() } }
            }
            reply(nil)
        }
    }
    func canSkipShuffledContent(withId wallpaperID: Any?, reply: @escaping (Bool, Error?) -> Void) { reply(true, nil) }
    func handleDebugRequest(for request: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }

    func handleNotification(withNamed name: Any?, reply: @escaping (Error?) -> Void) {
        wallpaperLog.notice("notification \(String(describing: name), privacy: .public)")
        reply(nil)
    }
}

// MARK: - Playback

/// One wallpaper window: a remote Core Animation context that shows the top
/// layer of a SnoopySaverView's window. The window is never ordered in, so
/// layout is run on a timer. Apart from creating the context, everything
/// runs on the main thread.
final class WallpaperPlayback {
    let contextID: UInt32
    private let context: NSObject
    /// The window's top layer, shown by the remote context. AppKit can put a
    /// new layer above it later (the frame view's), so it is checked on
    /// every layout pass.
    private var root: CALayer
    private var scale: CGFloat
    private let saver: SnoopySaverView
    /// Never ordered in. AppKit builds the layers of subviews only for views
    /// in a window; the saver's composited scenes are subviews.
    private let window: NSWindow
    private var layoutTimer: Timer?
    private var nextSceneObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var saverObserver: NSObjectProtocol?
    private var saverCover: DispatchWorkItem?
    /// WallpaperAgent no longer shows this wallpaper (display asleep).
    private var suspended = false
    private var invalidated = false
    /// With Unified Displays, one of the displays that show the same scene.
    var sharesScenes: Bool { saver.usesUnifiedDisplays }

    /// The remote context is created on the XPC thread; the AppKit views and
    /// layer attachment run on the main thread so NSWindow/CALayer are never
    /// mutated or deallocated off-main.
    static func make(request: WallpaperRequest) -> WallpaperPlayback? {
        var options: [String: Any] = ["contentsScale": request.scale ?? 2]
        if let display = request.displayID { options["displayId"] = display }
        var created: NSObject?
        let exception = SnoopyCatchException {
            guard let contextClass = NSClassFromString("CAContext") else { return }
            created = (contextClass as AnyObject)
                .perform(NSSelectorFromString("remoteContextWithOptions:"), with: options)?
                .takeUnretainedValue() as? NSObject
        }
        guard let created, exception == nil,
              let id = (created.value(forKey: "contextId") as? NSNumber)?.uint32Value, id != 0 else {
            wallpaperLog.error("CAContext failed: \(exception?.reason ?? "no context", privacy: .public)")
            return nil
        }
        let build = { () -> WallpaperPlayback? in
            guard let playback = WallpaperPlayback(context: created, contextID: id, request: request) else { return nil }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let failure = SnoopyCatchException { created.setValue(playback.root, forKey: "layer") }
            CATransaction.commit()
            CATransaction.flush()
            if let failure {
                wallpaperLog.error("setLayer failed: \(failure.reason ?? "", privacy: .public)")
                playback.window.contentView = nil
                playback.window.close()
                return nil
            }
            return playback
        }
        guard let playback = Thread.isMainThread ? build() : DispatchQueue.main.sync(execute: build) else { return nil }
        DispatchQueue.main.async { playback.start() }
        return playback
    }

    private init?(context created: NSObject, contextID id: UInt32, request: WallpaperRequest) {
        SnoopySaverView.hostedByWallpaperExtension = true
        let frame = CGRect(origin: .zero, size: request.size ?? Self.screenSize(display: request.displayID))
        guard let saver = SnoopySaverView(frame: frame, isPreview: request.isPreview ?? false) else { return nil }
        context = created
        contextID = id
        self.saver = saver
        self.suspended = request.activityState == "suspended"
        saver.wantsLayer = true
        saver.hostDisplayID = request.displayID
        saver.hostPresentationMode = request.presentationMode ?? "default"
        // System Settings previews a wallpaper at the size of the display, so
        // the saver cannot tell it from the real one by size. It is silent.
        if saver.isPreview { saver.hostSuppressesSound = true }
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = saver

        // AppKit keeps the layers of a window's views under the window's top
        // layer and takes them back from any other parent. The top layer of a
        // window that is never ordered in has no context of its own, so it
        // becomes the remote context's layer.
        guard let top = saver.superview?.layer ?? saver.layer else {
            wallpaperLog.error("window has no layer")
            return nil
        }
        root = top
        scale = request.scale ?? 2
        prepare(root)
    }

    /// The display's size in points, for an acquire without a destination.
    private static func screenSize(display: UInt32?) -> CGSize {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let screen = NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == display }
            ?? NSScreen.main
        return screen?.frame.size ?? CGSize(width: 1920, height: 1080)
    }

    private func prepare(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = CGRect(origin: .zero, size: saver.frame.size)
        layer.contentsScale = scale
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        CATransaction.commit()
    }

    /// Shows the window's topmost layer in the context again when AppKit
    /// has put a new layer above the one shown.
    private func followTopLayer() {
        var top = root
        while let parent = top.superlayer { top = parent }
        guard top !== root else { return }
        wallpaperLog.notice("top layer moved: \(type(of: self.root), privacy: .public) -> \(type(of: top), privacy: .public)")
        root = top
        prepare(top)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        _ = SnoopyCatchException { self.context.setValue(top, forKey: "layer") }
        CATransaction.commit()
    }

    private func start() {
        guard !invalidated else { return }
        powerObserver = NotificationCenter.default.addObserver(
            forName: WallpaperPowerState.didChange, object: nil, queue: .main
        ) { [weak self] _ in self?.applyPowerSaving() }
        applyPowerSaving()
        saverObserver = NotificationCenter.default.addObserver(
            forName: WallpaperSaverState.didChange, object: nil, queue: .main
        ) { [weak self] _ in self?.applySaverCover() }
        applySaverCover()
        if !saver.isPreview {
            Self.launchCompanionIfNeeded()
            // The menu bar's "next scene" in Snoopy.app applies to desktop
            // wallpapers, not System Settings previews.
            nextSceneObserver = DistributedNotificationCenter.default().addObserver(
                forName: SnoopyCompanionBridge.nextSceneNotification, object: nil, queue: .main
            ) { [weak self] _ in
                wallpaperLog.notice("next scene requested")
                self?.advanceToNextScene()
            }
        }
        saver.startAnimation()
        saver.layoutSubtreeIfNeeded()
        followTopLayer()
        updateLayoutTimer()
        wallpaperLog.notice("context \(self.contextID, privacy: .public) playing Snoopy, layer \(self.saver.layer == nil ? "missing" : "attached", privacy: .public)")
    }

    /// Run layout polling only while actively animating; pause the timer while
    /// suspended (display asleep) or in still power-saving mode so the CPU can
    /// deep-idle without 4 Hz wakeups.
    private func updateLayoutTimer() {
        let needsTimer = !invalidated && !suspended && !saver.hostPowerSaving
        if needsTimer, layoutTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.saver.layoutSubtreeIfNeeded()
                self.followTopLayer()
                self.root.layoutIfNeeded()
            }
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            layoutTimer = timer
        } else if !needsTimer {
            layoutTimer?.invalidate()
            layoutTimer = nil
        }
    }

    func update(_ request: WallpaperRequest) {
        onMain {
            guard !self.invalidated else { return }
            if let newScale = request.scale, newScale != self.scale {
                self.scale = newScale
                self.prepare(self.root)
            }
            // An update without a size keeps the current one.
            if let size = request.size, size != self.saver.frame.size {
                let frame = CGRect(origin: .zero, size: size)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.window.setContentSize(size)
                self.saver.frame = frame
                self.root.frame = frame
                CATransaction.commit()
                self.saver.needsLayout = true
                self.saver.layoutSubtreeIfNeeded()
                self.followTopLayer()
                self.root.layoutIfNeeded()
            }
            if let mode = request.presentationMode {
                self.saver.hostPresentationMode = mode
                self.applySaverCover()
            }
            switch request.activityState {
            case "suspended": self.suspended = true
            case "active": self.suspended = false
            default: break
            }
            self.applyPowerSaving()
        }
    }

    func advanceToNextScene() {
        onMain {
            guard !self.invalidated else { return }
            self.saver.advanceToNextScene()
            self.saver.layoutSubtreeIfNeeded()
            self.followTopLayer()
            self.root.layoutIfNeeded()
        }
    }

    /// Snoopy.app fetches the weather the scenes follow. It stays running
    /// while the system wallpaper shows Snoopy; after a restart it is not
    /// running until something opens it. Opened once per extension process,
    /// so quitting it from its menu sticks until the next login.
    private static var openedCompanion = false
    private static var launchingCompanion = false
    private static func launchCompanionIfNeeded() {
        let identifier = SnoopyCompanionBridge.identifier
        guard !openedCompanion, !launchingCompanion else { return }
        guard !SnoopyCompanionBridge.isDisabled else { openedCompanion = true; return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty else {
            openedCompanion = true
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              let background = URL(string: "snoopy-screensaver://background") else { return }
        launchingCompanion = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        // A sandboxed caller's launch arguments never arrive, so a URL tells
        // the app it was opened for the weather: menu bar only, no settings.
        NSWorkspace.shared.open([background], withApplicationAt: url, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                Self.launchingCompanion = false
                if let error {
                    wallpaperLog.error("Snoopy.app did not open: \(error.localizedDescription, privacy: .public)")
                } else {
                    Self.openedCompanion = true
                    wallpaperLog.notice("opened Snoopy.app for the weather")
                }
            }
        }
    }

    /// Still scenes on battery or in Low Power Mode when the setting asks
    /// for them, and while nothing shows the wallpaper.
    private func applyPowerSaving() {
        let value = suspended || WallpaperPowerState.shared.savesPower
        if saver.hostPowerSaving != value { saver.hostPowerSaving = value }
        if !value {
            saver.layoutSubtreeIfNeeded()
            followTopLayer()
            root.layoutIfNeeded()
        }
        updateLayoutTimer()
    }

    /// A screen saver that is not this wallpaper covers the desktop without
    /// a change of presentation mode. The desktop is not heard under it, as
    /// Snoopy.app's own desktop is not. The saver's start and end are
    /// announced a moment before or after the mode changes, so silence
    /// waits until both have settled.
    private func applySaverCover() {
        guard !saver.isPreview else { return }
        let covered = WallpaperSaverState.shared.saverRunning && saver.hostPresentationMode != "idle"
        saverCover?.cancel()
        saverCover = nil
        guard covered != saver.hostSuppressesSound else { return }
        guard covered else {
            saver.hostSuppressesSound = false
            wallpaperLog.notice("context \(self.contextID, privacy: .public) no longer under another screen saver")
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.saverCover = nil
            self.saver.hostSuppressesSound = true
            wallpaperLog.notice("context \(self.contextID, privacy: .public) silent under another screen saver")
        }
        saverCover = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    func invalidate() {
        onMain {
            guard !self.invalidated else { return }
            self.invalidated = true
            if let observer = self.saverObserver {
                NotificationCenter.default.removeObserver(observer)
                self.saverObserver = nil
            }
            self.saverCover?.cancel()
            self.saverCover = nil
            if let observer = self.nextSceneObserver {
                DistributedNotificationCenter.default().removeObserver(observer)
                self.nextSceneObserver = nil
            }
            if let observer = self.powerObserver {
                NotificationCenter.default.removeObserver(observer)
                self.powerObserver = nil
            }
            self.layoutTimer?.invalidate()
            self.layoutTimer = nil
            self.saver.stopAnimation()
            self.window.contentView = nil
            self.window.close()
            _ = SnoopyCatchException { self.context.setValue(nil, forKey: "layer") }
            let invalidateSelector = NSSelectorFromString("invalidate")
            if self.context.responds(to: invalidateSelector) {
                _ = SnoopyCatchException { _ = self.context.perform(invalidateSelector) }
            }
            CATransaction.flush()
        }
    }

    private func onMain(_ work: @escaping () -> Void) {
        Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work)
    }

    /// What the layer tree shows, for the lock screen and the login window.
    /// Movie frames are not part of a layer rendering; still scenes and
    /// composited sprites are.
    /// WallpaperAgent exports the snapshot for the login window, which shows
    /// it after a restart before the disk is unlocked (FileVault), and System
    /// Settings shows it as the thumbnail. `CALayer.render(in:)` does not draw
    /// AVPlayerLayer video, so a snapshot of the playing scene came out black;
    /// a fixed still is drawn instead, at the display's pixel size.
    func snapshotSurface() -> IOSurface? {
        let (size, currentScale): (CGSize, CGFloat) = Thread.isMainThread
            ? (root.bounds.size, scale)
            : DispatchQueue.main.sync { (self.root.bounds.size, self.scale) }
        if let image = Self.loginImage {
            // The still is 3840 px wide; a larger surface only costs memory.
            let factor = min(currentScale, 3840 / max(size.width, 1))
            return Self.stillSurface(image, width: Int((size.width * factor).rounded()),
                                     height: Int((size.height * factor).rounded()))
        }
        let render = { () -> IOSurface? in
            let pixelWidth = Int((size.width * currentScale).rounded())
            let pixelHeight = Int((size.height * currentScale).rounded())
            return Self.surface(width: pixelWidth, height: pixelHeight) { context in
                context.scaleBy(x: currentScale, y: currentScale)
                self.root.render(in: context)
            }
        }
        return Thread.isMainThread ? render() : DispatchQueue.main.sync(execute: render)
    }

    static func placeholderSurface() -> IOSurface? {
        if let image = loginImage { return stillSurface(image, width: image.width, height: image.height) }
        return surface(width: 1024, height: 768) { _ in }
    }

    /// LoginWallpaper.png in the extension's resources: the doghouse
    /// (101_IS001) with Snoopy and Woodstock (101_AP004, first Loop frame)
    /// on the default palette colour #FAB85E with the halftone.
    private static let loginImage: CGImage? = Bundle.main.url(forResource: "LoginWallpaper", withExtension: "png")
        .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    /// The still filling the surface, cropped rather than stretched on
    /// displays that are not 16:9.
    private static func stillSurface(_ image: CGImage, width: Int, height: Int) -> IOSurface? {
        surface(width: width, height: height) { context in
            let canvas = CGSize(width: max(width, 1), height: max(height, 1))
            let fill = max(canvas.width / CGFloat(image.width), canvas.height / CGFloat(image.height))
            let drawn = CGSize(width: CGFloat(image.width) * fill, height: CGFloat(image.height) * fill)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: (canvas.width - drawn.width) / 2, y: (canvas.height - drawn.height) / 2,
                                           width: drawn.width, height: drawn.height))
        }
    }

    private static func surface(width: Int, height: Int, draw: (CGContext) -> Void) -> IOSurface? {
        let width = max(width, 1), height = max(height, 1)
        guard let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: 0x4247_5241,
        ]) else { return nil }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let context = CGContext(
            data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: surface.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return surface }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return surface
    }
}

// MARK: - Screen saver

/// Whether a screen saver is up, from the notifications the system posts
/// around it. Main thread only.
final class WallpaperSaverState {
    static let shared = WallpaperSaverState()
    static let didChange = Notification.Name("SnoopyWallpaperSaverStateDidChange")
    private(set) var saverRunning = false
    private var startedAt: TimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var inputWatch: Timer?

    private init() {
        let center = DistributedNotificationCenter.default()
        for (name, running) in [("com.apple.screensaver.didstart", true), ("com.apple.screensaver.willstop", false),
                                ("com.apple.screensaver.didstop", false), ("com.apple.screenIsUnlocked", false)] {
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                WallpaperSaverState.shared.set(running, reason: name)
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { _ in WallpaperSaverState.shared.set(false, reason: "displays woke") })
    }

    private func set(_ running: Bool, reason: String) {
        if running { startedAt = ProcessInfo.processInfo.systemUptime }
        guard running != saverRunning else { return }
        saverRunning = running
        wallpaperLog.notice("screen saver \(running ? "up" : "over", privacy: .public): \(reason, privacy: .public)")
        inputWatch?.invalidate()
        inputWatch = nil
        if running {
            // Any input ends a screen saver. Input well after its start means
            // it is over even if the notification of its end was missed, so
            // the desktop cannot stay silent (except while the screen is locked).
            let timer = Timer(timeInterval: 5, repeats: true) { _ in
                let state = WallpaperSaverState.shared
                if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
                   (session["CGSSessionScreenIsLocked"] as? Bool) == true { return }
                guard let anyInput = CGEventType(rawValue: ~0) else { return }
                let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
                if idle.isFinite, ProcessInfo.processInfo.systemUptime - idle > state.startedAt + 3 {
                    state.set(false, reason: "input")
                }
            }
            timer.tolerance = 1.5
            RunLoop.main.add(timer, forMode: .common)
            inputWatch = timer
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

// MARK: - Power

/// Battery and Low Power Mode, judged as Snoopy.app's own desktop windows
/// judge them, with the same setting. Main thread only.
final class WallpaperPowerState {
    static let shared = WallpaperPowerState()
    static let didChange = Notification.Name("SnoopyWallpaperPowerStateDidChange")
    private(set) var savesPower = false
    private var observers: [NSObjectProtocol] = []
    private var powerSource: CFRunLoopSource?

    private init() {
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { _ in WallpaperPowerState.shared.refresh() })
        // Settings saved in Snoopy.app announce themselves as a command.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: SnoopyCompanionBridge.notification, object: nil, queue: .main
        ) { _ in WallpaperPowerState.shared.refresh() })
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            // A charger unplugged during sleep sends no power notification.
            WallpaperPowerState.shared.refresh()
        })
        if let source = IOPSNotificationCreateRunLoopSource({ _ in
            DispatchQueue.main.async { WallpaperPowerState.shared.refresh() }
        }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSource = source
        }
        savesPower = Self.evaluate()
        wallpaperLog.notice("power saving \(self.savesPower ? "on" : "off", privacy: .public)")
    }

    private static func evaluate() -> Bool {
        guard SnoopyPreferences.wallpaperPowerSavingOnBattery, SnoopyPreferences.hasInternalBattery else { return false }
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = info.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
        return source == kIOPSBatteryPowerValue || ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func refresh() {
        let value = Self.evaluate()
        guard value != savesPower else { return }
        savesPower = value
        wallpaperLog.notice("power saving \(value ? "on" : "off", privacy: .public)")
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
