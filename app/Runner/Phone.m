// Adapted from iCTRL (Apache-2.0). See NOTICE.
#import "Phone.h"
#import <objc/message.h>
#import <objc/runtime.h>

#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

extern void _XCTSetApplicationStateTimeout(NSTimeInterval timeout) __attribute__((weak_import));

static void skipIdle(id self, SEL _cmd, BOOL animations) {}
static void skipIdlePre(id self, SEL _cmd, BOOL animations, BOOL pre) {}

static id axClient(void) {
    id device = [NSClassFromString(@"XCUIDevice") performSelector:NSSelectorFromString(@"sharedDevice")];
    SEL s = NSSelectorFromString(@"accessibilityInterface");
    return [device respondsToSelector:s] ? [device performSelector:s] : nil;
}

static id text(id node, NSString *name) {
    SEL s = NSSelectorFromString(name);
    id v = [node respondsToSelector:s] ? [node performSelector:s] : nil;
    return [v isKindOfClass:NSString.class] ? v : @"";
}

// "end" is the index of the node's last descendant in out.
static void collect(id node, NSInteger depth, CGRect view, NSMutableArray *out, NSMutableArray *beyond) {
    if (!node || depth > 60 || out.count >= 1500) return;
    NSInteger type = 0;
    CGRect f = CGRectZero;
    SEL s = NSSelectorFromString(@"elementType");
    if ([node respondsToSelector:s]) type = (NSInteger)((NSUInteger(*)(id, SEL))objc_msgSend)(node, s);
    s = NSSelectorFromString(@"frame");
    if ([node respondsToSelector:s]) f = ((CGRect(*)(id, SEL))objc_msgSend)(node, s);
    NSMutableDictionary *entry = nil;
    if (f.size.width > 0 && f.size.height > 0 && CGRectContainsPoint(view, CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f)))) {
        entry = [@{@"type": @(type), @"label": text(node, @"label"), @"value": text(node, @"value"),
                   @"x": @(f.origin.x), @"y": @(f.origin.y), @"w": @(f.size.width), @"h": @(f.size.height)} mutableCopy];
        [out addObject:entry];
    } else if (beyond && f.size.width > 0 && f.size.height > 0 && CGRectGetMidX(f) >= CGRectGetMinX(view) && CGRectGetMidX(f) < CGRectGetMaxX(view)) {
        NSString *label = text(node, @"label");
        if (label.length) [beyond addObject:@{@"type": @(type), @"label": label, @"x": @(f.origin.x), @"y": @(f.origin.y), @"w": @(f.size.width), @"h": @(f.size.height)}];
    }
    s = NSSelectorFromString(@"children");
    NSArray *kids = [node respondsToSelector:s] ? [node performSelector:s] : nil;
    if ([kids isKindOfClass:NSArray.class])
        for (id k in kids) collect(k, depth + 1, view, out, beyond);
    entry[@"end"] = @(out.count - 1);
}

@implementation Phone

+ (void)load {
    // XCTest records the whole test as video by default. This test never ends.
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"DisableDiagnosticScreenRecordings": @YES, @"DisableDiagnosticScreenshots": @YES}];
    Class c = NSClassFromString(@"XCUIApplicationProcess");
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"waitForQuiescenceIncludingAnimationsIdle:"));
    if (m) method_setImplementation(m, (IMP)skipIdle);
    m = class_getInstanceMethod(c, NSSelectorFromString(@"waitForQuiescenceIncludingAnimationsIdle:isPreEvent:"));
    if (m) method_setImplementation(m, (IMP)skipIdlePre);
}

+ (NSString *)catching:(void (^)(void))block {
    @try { block(); return nil; } @catch (NSException *e) { return e.reason ?: e.name; }
}

+ (void)shortenWaits {
    if (_XCTSetApplicationStateTimeout != NULL) _XCTSetApplicationStateTimeout(2);
    [self catching:^{
        id client = axClient();
        SEL s = NSSelectorFromString(@"_setAXTimeout:error:");
        NSError *err = nil;
        if ([client respondsToSelector:s]) ((BOOL(*)(id, SEL, double, NSError **))objc_msgSend)(client, s, 5, &err);
    }];
}

static pid_t pidOf(id element) { return [[element valueForKey:@"processIdentifier"] intValue]; }

// Asking takes 0.2 s, so elementsOf: uses the answer that activeApps got.
static NSDictionary *lastActive;

static NSArray *active(void) {
    id apps = [axClient() performSelector:NSSelectorFromString(@"activeApplications")];
    return [apps isKindOfClass:NSArray.class] ? apps : @[];
}

+ (NSArray<NSNumber *> *)activeApps {
    NSMutableArray *out = [NSMutableArray array];
    [self catching:^{
        NSMutableDictionary *now = [NSMutableDictionary dictionary];
        for (id a in active()) { [out addObject:@(pidOf(a))]; now[@(pidOf(a))] = a; }
        lastActive = now;
    }];
    return out;
}

+ (pid_t)processOf:(NSString *)bundleID {
    __block pid_t pid = 0;
    [self catching:^{
        id app = [[XCUIApplication alloc] initWithBundleIdentifier:bundleID];
        SEL s = NSSelectorFromString(@"processID");
        if ([app respondsToSelector:s]) pid = ((pid_t(*)(id, SEL))objc_msgSend)(app, s);
    }];
    return pid;
}

+ (void)closeApp:(NSString *)bundleID {
    [self catching:^{ [[[XCUIApplication alloc] initWithBundleIdentifier:bundleID] terminate]; }];
}

+ (BOOL)openApp:(NSString *)bundleID {
    __block BOOL ok = NO;
    [self catching:^{
        id ws = [NSClassFromString(@"LSApplicationWorkspace") performSelector:NSSelectorFromString(@"defaultWorkspace")];
        SEL s = NSSelectorFromString(@"openApplicationWithBundleID:");
        if ([ws respondsToSelector:s]) ok = ((BOOL(*)(id, SEL, id))objc_msgSend)(ws, s, bundleID);
    }];
    return ok;
}

+ (BOOL)askSiri:(NSString *)words {
    NSString *reason = [self catching:^{ [XCUIDevice.sharedDevice.siriService activateWithVoiceRecognitionText:words]; }];
    // Siri got the words also when XCTest can't see it on the screen.
    return !reason || [reason containsString:@"waiting for Siri"] || [reason containsString:@"has not loaded accessibility"];
}

+ (BOOL)isInFront:(NSString *)bundleID {
    __block BOOL front = NO;
    [self catching:^{ front = [[XCUIApplication alloc] initWithBundleIdentifier:bundleID].state == XCUIApplicationStateRunningForeground; }];
    return front;
}

+ (BOOL)mediaKey:(unsigned int)usage {
    __block BOOL ok = NO;
    [self catching:^{
        // As WDA does. 0x0C is the page for media keys.
        Class c = NSClassFromString(@"XCDeviceEvent");
        SEL make = NSSelectorFromString(@"deviceEventWithPage:usage:duration:"), perform = NSSelectorFromString(@"performDeviceEvent:error:");
        id device = XCUIDevice.sharedDevice;
        if (![c respondsToSelector:make] || ![device respondsToSelector:perform]) return;
        id event = ((id(*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(c, make, 0x0C, usage, 0.05);
        NSError *err = nil;
        ok = ((BOOL(*)(id, SEL, id, NSError **))objc_msgSend)(device, perform, event, &err);
    }];
    return ok;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)elementsOf:(pid_t)pid screen:(CGRect)screen { return [self elementsOf:pid screen:screen beyond:nil]; }

+ (NSArray<NSDictionary<NSString *, id> *> *)elementsOf:(pid_t)pid screen:(CGRect)screen beyond:(NSMutableArray *)beyond {
    __block NSMutableArray *out = nil;
    [self catching:^{
        id element = lastActive[@(pid)];
        if (!element) for (id a in active()) if (pidOf(a) == pid) element = a;
        id client = axClient();
        SEL request = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:error:");
        if (!element || ![client respondsToSelector:request]) return;
        id names = [XCUIElement.class performSelector:NSSelectorFromString(@"standardAttributeNames")];
        NSMutableArray *want = [NSMutableArray arrayWithArray:[names isKindOfClass:NSSet.class] ? [names allObjects] : names];
        for (NSString *k in @[@"Label", @"Value", @"Identifier", @"PlaceholderValue", @"Frame"]) {
            NSString *full = [@"XC_kAXXCAttribute" stringByAppendingString:k];
            if (![want containsObject:full]) [want addObject:full];
        }
        NSError *err = nil;
        // The app itself applies these limits, so a long list stays fast.
        NSDictionary *limits = @{@"maxDepth": @60, @"maxChildren": @200, @"maxArrayCount": @200};
        id result = ((id(*)(id, SEL, id, id, id, NSError **))objc_msgSend)(client, request, element, want, limits, &err);
        id root = result ? [result performSelector:NSSelectorFromString(@"rootElementSnapshot")] : nil;
        if (!root) return;
        out = [NSMutableArray array];
        collect(root, 0, screen, out, beyond);
    }];
    return out;
}
@end

// XCTest presses Home at startup, to get the runner out of the way, unless the app is already in the background.
// Until the test starts, the app says it is in the background, so it stays in front.
static BOOL starting = YES;
static NSMutableArray<NSString *> *startNotes;
static IMP realState, realPress;

static NSInteger fakeState(id self, SEL _cmd) {
    NSInteger s = ((NSInteger (*)(id, SEL))realState)(self, _cmd);
    if (!starting) return s;
    @synchronized (startNotes) { if (startNotes.count < 20) [startNotes addObject:[NSString stringWithFormat:@"state asked (really %ld)", (long)s]]; }
    return 2; // UIApplicationStateBackground
}

static void notePress(id self, SEL _cmd, NSInteger button) {
    if (starting) @synchronized (startNotes) { [startNotes addObject:[NSString stringWithFormat:@"button %ld pressed during startup", (long)button]]; }
    ((void (*)(id, SEL, NSInteger))realPress)(self, _cmd, button);
}

@implementation Phone (Startup)
+ (void)load {
    startNotes = [NSMutableArray new];
    Method m = class_getInstanceMethod(NSClassFromString(@"UIApplication"), NSSelectorFromString(@"applicationState"));
    if (m) realState = method_setImplementation(m, (IMP)fakeState);
    Method p = class_getInstanceMethod(NSClassFromString(@"XCUIDevice"), NSSelectorFromString(@"_silentPressButton:"));
    if (p) realPress = method_setImplementation(p, (IMP)notePress);
    [startNotes addObject:[NSString stringWithFormat:@"startup hooks: state %d, press %d", m != nil, p != nil]];
    [self performSelector:NSSelectorFromString(@"hookLinks")];
}

+ (NSArray<NSString *> *)startupDone {
    starting = NO;
    @synchronized (startNotes) { return [startNotes copy]; }
}
@end

// Links like airswipe://voice, from Shortcuts. XCTest's app delegate gets them, so it is given a method for them.
static NSMutableArray<NSURL *> *links;
static IMP realOpenURL;

static BOOL openLink(id self, SEL _cmd, id app, NSURL *url, NSDictionary *options) {
    @synchronized (links) { [links addObject:url]; }
    dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:@"AirswipeLink" object:nil]; });
    if (realOpenURL) ((BOOL (*)(id, SEL, id, NSURL *, NSDictionary *))realOpenURL)(self, _cmd, app, url, options);
    return YES;
}

static IMP realSceneURL;
static void sceneLinks(id self, SEL _cmd, id scene, NSSet *contexts) {
    for (id c in contexts) openLink(nil, nil, nil, [c valueForKey:@"URL"], nil);
    if (realSceneURL) ((void (*)(id, SEL, id, NSSet *))realSceneURL)(self, _cmd, scene, contexts);
}

static IMP realConnect;
static void connectLinks(id self, SEL _cmd, id scene, id session, id options) {
    for (id c in [options valueForKey:@"URLContexts"]) openLink(nil, nil, nil, [c valueForKey:@"URL"], nil);
    if (realConnect) ((void (*)(id, SEL, id, id, id))realConnect)(self, _cmd, scene, session, options);
}

@implementation Phone (Links)
+ (void)hookLinks {
    links = [NSMutableArray new];
    id app = [NSClassFromString(@"UIApplication") performSelector:NSSelectorFromString(@"sharedApplication")];
    id delegate = [app performSelector:NSSelectorFromString(@"delegate")];
    SEL s = NSSelectorFromString(@"application:openURL:options:");
    Class c = [delegate class];
    if (!c) { [startNotes addObject:@"links: no app delegate yet"]; return; }
    Method m = class_getInstanceMethod(c, s);
    if (m) realOpenURL = method_setImplementation(m, (IMP)openLink);
    else class_addMethod(c, s, (IMP)openLink, "B@:@@@");
    [startNotes addObject:[NSString stringWithFormat:@"links: %@ %@", NSStringFromClass(c), m ? @"had the method" : @"was given the method"]];
    // It is also the scene's delegate, which gets links while the app runs.
    SEL sc = NSSelectorFromString(@"scene:openURLContexts:");
    Method ms = class_getInstanceMethod(c, sc);
    if (ms) realSceneURL = method_setImplementation(ms, (IMP)sceneLinks);
    else class_addMethod(c, sc, (IMP)sceneLinks, "v@:@@");
    [startNotes addObject:[NSString stringWithFormat:@"links: scene method %@", ms ? @"replaced" : @"added"]];
    // On a fresh start the link comes with the scene's connection.
    SEL wc = NSSelectorFromString(@"scene:willConnectToSession:options:");
    Method mw = class_getInstanceMethod(c, wc);
    if (mw) realConnect = method_setImplementation(mw, (IMP)connectLinks);
    else class_addMethod(c, wc, (IMP)connectLinks, "v@:@@@");
    id scenes = [app performSelector:NSSelectorFromString(@"connectedScenes")];
    [startNotes addObject:[NSString stringWithFormat:@"links: connect method %@, %lu scenes connected already", mw ? @"replaced" : @"added", (unsigned long)[scenes count]]];
}

+ (NSArray<NSURL *> *)takeLinks {
    @synchronized (links) { NSArray *a = [links copy]; [links removeAllObjects]; return a ?: @[]; }
}
@end

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

@implementation Phone (Bundles)
+ (nullable NSString *)bundleOfProcess:(pid_t)pid {
    char path[4096];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) return nil;
    NSString *p = [NSString stringWithUTF8String:path];
    // From the executable up to its .app folder.
    while (p.length > 1 && ![p.pathExtension isEqualToString:@"app"]) p = p.stringByDeletingLastPathComponent;
    return [NSBundle bundleWithPath:p].bundleIdentifier;
}
@end
