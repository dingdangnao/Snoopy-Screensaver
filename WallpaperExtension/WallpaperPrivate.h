// Experimental. WallpaperAgent (macOS 26+) talks to wallpaper extensions of
// the com.apple.wallpaper extension point over NSXPC with these selectors.
// Apple does not publish the extension point; the selectors and type
// encodings were read from WallpaperExtensionKit at run time.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol WallpaperExtensionXPCProtocol <NSObject>
- (void)acquireWithId:(nullable id)wallpaperID request:(nullable id)request reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)updateWithId:(nullable id)wallpaperID request:(nullable id)request reply:(void (^)(NSError * _Nullable))reply;
- (void)invalidateWithId:(nullable id)wallpaperID reply:(void (^)(NSError * _Nullable))reply;
- (void)snapshotWithId:(nullable id)wallpaperID reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)provideSettingsViewModelsWithContentTypes:(nullable id)types reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)addChoiceRequestWithChoiceRequest:(nullable id)request onBehalfOfProcess:(nullable id)process reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)removeChoiceRequestWithChoiceRequest:(nullable id)request reply:(void (^)(NSError * _Nullable))reply;
- (void)selectedChoicesDidChangeFor:(nullable id)wallpaperID reply:(void (^)(NSError * _Nullable))reply;
- (void)invokeContextMenuActionWithMenuItemID:(nullable id)menuItemID groupItemID:(nullable id)groupItemID reply:(void (^)(NSError * _Nullable))reply;
- (void)isChoiceDownloadedWith:(nullable id)choiceID reply:(void (^)(BOOL, NSError * _Nullable))reply;
- (nullable NSProgress *)downloadWithChoiceID:(nullable id)choiceID reply:(void (^)(NSError * _Nullable))reply;
- (void)pauseDownloadFor:(nullable id)choiceID reply:(void (^)(NSError * _Nullable))reply;
- (void)cancelDownloadFor:(nullable id)choiceID reply:(void (^)(NSError * _Nullable))reply;
- (void)resumeDownloadFor:(nullable id)choiceID reply:(void (^)(NSError * _Nullable))reply;
- (void)removeDownloadFor:(nullable id)choiceID reply:(void (^)(NSError * _Nullable))reply;
- (void)migrateSelectedChoiceFor:(nullable id)wallpaperID reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)migrateFrom:(nullable id)from to:(nullable id)to reply:(void (^)(NSError * _Nullable))reply;
- (void)skipShuffledContentWithId:(nullable id)wallpaperID reply:(void (^)(NSError * _Nullable))reply;
- (void)canSkipShuffledContentWithId:(nullable id)wallpaperID reply:(void (^)(BOOL, NSError * _Nullable))reply;
- (void)handleDebugRequestFor:(nullable id)request reply:(void (^)(id _Nullable, NSError * _Nullable))reply;
- (void)handleNotificationWithNamed:(nullable id)name reply:(void (^)(NSError * _Nullable))reply;
@end

@protocol WallpaperExtensionProxyXPCProtocol <NSObject>
- (void)pingWithId:(nullable id)wallpaperID;
- (void)updateSettingsViewModels:(nullable id)models reply:(void (^)(NSError * _Nullable))reply;
- (void)requestReadOnlyAccessTo:(nullable id)url reply:(void (^)(id _Nullable))reply;
- (void)invalidateSnapshotsWithReply:(void (^)(NSError * _Nullable))reply;
@end

/// Runs the block; returns the Objective-C exception it raised, if any.
/// Private interfaces raise rather than return errors when they change.
NSException * _Nullable SnoopyCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
