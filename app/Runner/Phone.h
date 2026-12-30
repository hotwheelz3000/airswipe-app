// Adapted from iCTRL (Apache-2.0). See NOTICE.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

/// XCTest's private parts that control the phone. Every call catches XCTest's exceptions,
/// which Swift can't, and which would otherwise end the app.
@interface Phone : NSObject
/// Runs block. Returns the reason if it threw an Objective-C exception.
+ (nullable NSString *)catching:(void (^)(void))block;
/// Shortens XCTest's waits. Only after the test has started: doing it earlier breaks its start.
+ (void)shortenWaits;
/// The process IDs of the apps on screen. SpringBoard is the Home Screen and system alerts.
+ (NSArray<NSNumber *> *)activeApps;
/// The process ID of an app, or 0 if it isn't running.
+ (pid_t)processOf:(NSString *)bundleID;
+ (void)closeApp:(NSString *)bundleID;
+ (BOOL)openApp:(NSString *)bundleID;
/// Added in hotwheelz3000/airswipe-app: gives Siri these words, as if they were said to it. Returns what XCTest complained about.
+ (nullable NSString *)askSiri:(NSString *)words;
/// Whether an app shows, also over another one, as Siri does.
+ (BOOL)isInFront:(NSString *)bundleID NS_SWIFT_NAME(isInFront(_:));
/// Added in hotwheelz3000/airswipe-app: presses a media key of a remote control, such as 0xCD for play or pause. The app that played last gets it.
+ (BOOL)mediaKey:(unsigned int)usage;
/// Ends pretending to be in the background, and says what happened at startup.
+ (NSArray<NSString *> *)startupDone;
/// Links opened since the last call, like airswipe://voice.
+ (NSArray<NSURL *> *)takeLinks;
/// The bundle ID of a running app, from its path.
+ (nullable NSString *)bundleOfProcess:(pid_t)pid NS_SWIFT_NAME(bundle(ofProcess:));
/// What an active app shows, depth first: {type, label, value, x, y, w, h, end}. Nil if it can't be read.
+ (nullable NSArray<NSDictionary<NSString *, id> *> *)elementsOf:(pid_t)pid screen:(CGRect)screen;
/// What the app says is above or below the screen goes to beyond. A long list often only has the rows on the screen.
+ (nullable NSArray<NSDictionary<NSString *, id> *> *)elementsOf:(pid_t)pid screen:(CGRect)screen beyond:(nullable NSMutableArray<NSDictionary<NSString *, id> *> *)beyond;
@end

@class XCPointerEventPath;
@interface XCSynthesizedEventRecord : NSObject
- (instancetype)initWithName:(NSString *)name;
- (void)addPointerEventPath:(XCPointerEventPath *)eventPath;
- (BOOL)synthesizeWithError:(NSError *_Nullable *_Nullable)error;
@end

@interface XCPointerEventPath : NSObject
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (void)pressDownAtOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (instancetype)initForTextInput;
- (instancetype)initForMouseEventsAtLocation:(CGPoint)point;
- (void)typeText:(NSString *)text atOffset:(NSTimeInterval)offset typingSpeed:(NSUInteger)speed shouldRedact:(BOOL)redact;
@end

NS_ASSUME_NONNULL_END
