#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <fcntl.h>
#import <sys/file.h>

// MARK: - Test logging

static NSString *const QOLogPath = @"/private/tmp/TrackpadVibe.log";

static void QOLog(NSString *message) {
    NSISO8601DateFormatter *formatter = NSISO8601DateFormatter.new;
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:NSDate.date], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (![NSFileManager.defaultManager fileExistsAtPath:QOLogPath]) {
        [data writeToFile:QOLogPath atomically:YES];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:QOLogPath];
    [handle seekToEndOfFile];
    [handle writeData:data];
    [handle closeFile];
}

// MARK: - Pure four-finger recognizer

typedef struct {
    int32_t identifier;
    float x;
    float y;
} QOTouchPoint;

typedef NS_ENUM(NSInteger, QOGestureAction) {
    QOGestureActionNone = 0,
    QOGestureActionTapRightOption,
    QOGestureActionHoldRightOption,
    QOGestureActionReleaseRightOption,
    QOGestureActionPassThroughMovement,
    QOGestureActionTapReturn,
};

typedef NS_ENUM(NSInteger, QORecognizerState) {
    QORecognizerStateIdle = 0,
    QORecognizerStateCandidate,
    QORecognizerStateReleasing,
    QORecognizerStateHolding,
    QORecognizerStateCancelled,
};

typedef struct {
    QORecognizerState state;
    NSTimeInterval startedAt;
    NSTimeInterval releaseDeadline;
    QOTouchPoint origins[4];
} QORecognizer;

static const NSTimeInterval QOHoldThreshold = 0.35;
static const NSTimeInterval QOReleaseGrace = 0.12;
static const float QOMovementThreshold = 0.022f;

static void QORecognizerReset(QORecognizer *recognizer) {
    memset(recognizer, 0, sizeof(*recognizer));
    recognizer->state = QORecognizerStateIdle;
}

static void QOCopyOrigins(QORecognizer *recognizer, const QOTouchPoint *touches) {
    for (NSInteger index = 0; index < 4; index++) {
        recognizer->origins[index] = touches[index];
    }
}

static BOOL QOHasMoved(const QORecognizer *recognizer, const QOTouchPoint *touches, NSInteger count) {
    if (count != 4) return YES;
    for (NSInteger originIndex = 0; originIndex < 4; originIndex++) {
        QOTouchPoint origin = recognizer->origins[originIndex];
        BOOL found = NO;
        for (NSInteger currentIndex = 0; currentIndex < 4; currentIndex++) {
            QOTouchPoint current = touches[currentIndex];
            if (current.identifier != origin.identifier) continue;
            found = YES;
            float dx = current.x - origin.x;
            float dy = current.y - origin.y;
            if (sqrtf(dx * dx + dy * dy) > QOMovementThreshold) return YES;
            break;
        }
        if (!found) return YES;
    }
    return NO;
}

static QOGestureAction QORecognizerProcess(
    QORecognizer *recognizer,
    const QOTouchPoint *touches,
    NSInteger count,
    NSTimeInterval now
) {
    switch (recognizer->state) {
        case QORecognizerStateIdle:
            if (count == 4) {
                recognizer->state = QORecognizerStateCandidate;
                recognizer->startedAt = now;
                QOCopyOrigins(recognizer, touches);
            }
            return QOGestureActionNone;

        case QORecognizerStateCandidate:
            // A fifth finger means this is a five-finger gesture. Cancel the
            // four-finger recognizer immediately so it cannot fire on release.
            if (count > 4) {
                recognizer->state = QORecognizerStateCancelled;
                return QOGestureActionNone;
            }
            if (count == 4) {
                if (QOHasMoved(recognizer, touches, count)) {
                    recognizer->state = QORecognizerStateCancelled;
                    return QOGestureActionPassThroughMovement;
                }
                if (now - recognizer->startedAt >= QOHoldThreshold) {
                    recognizer->state = QORecognizerStateHolding;
                    return QOGestureActionHoldRightOption;
                }
                return QOGestureActionNone;
            }
            if (count == 0) {
                QORecognizerReset(recognizer);
                return QOGestureActionTapRightOption;
            }
            recognizer->state = QORecognizerStateReleasing;
            recognizer->releaseDeadline = now + QOReleaseGrace;
            return QOGestureActionNone;

        case QORecognizerStateReleasing:
            if (count == 0) {
                QORecognizerReset(recognizer);
                return QOGestureActionTapRightOption;
            }
            if (now >= recognizer->releaseDeadline || count >= 4) {
                recognizer->state = QORecognizerStateCancelled;
            }
            return QOGestureActionNone;

        case QORecognizerStateHolding:
            if (count != 4 || QOHasMoved(recognizer, touches, count)) {
                recognizer->state = count == 0 ? QORecognizerStateIdle : QORecognizerStateCancelled;
                return QOGestureActionReleaseRightOption;
            }
            return QOGestureActionNone;

        case QORecognizerStateCancelled:
            if (count == 0) QORecognizerReset(recognizer);
            return QOGestureActionNone;
    }
}

// Five-finger tap recognizer. Kept separate from the four-finger recognizer so
// the existing right-Option timing and swipe behaviour remain unchanged.
typedef NS_ENUM(NSInteger, QOFiveRecognizerState) {
    QOFiveRecognizerStateIdle = 0,
    QOFiveRecognizerStateCandidate,
    QOFiveRecognizerStateReleasing,
    QOFiveRecognizerStateCancelled,
};

typedef struct {
    QOFiveRecognizerState state;
    NSTimeInterval startedAt;
    NSTimeInterval releaseDeadline;
    QOTouchPoint origins[5];
} QOFiveRecognizer;

static const NSTimeInterval QOFiveTapMaximumDuration = 0.35;

static void QOFiveRecognizerReset(QOFiveRecognizer *recognizer) {
    memset(recognizer, 0, sizeof(*recognizer));
    recognizer->state = QOFiveRecognizerStateIdle;
}

static void QOFiveCopyOrigins(QOFiveRecognizer *recognizer, const QOTouchPoint *touches) {
    for (NSInteger index = 0; index < 5; index++) {
        recognizer->origins[index] = touches[index];
    }
}

static BOOL QOFiveHasMoved(
    const QOFiveRecognizer *recognizer,
    const QOTouchPoint *touches,
    NSInteger count
) {
    if (count != 5) return YES;
    for (NSInteger originIndex = 0; originIndex < 5; originIndex++) {
        QOTouchPoint origin = recognizer->origins[originIndex];
        BOOL found = NO;
        for (NSInteger currentIndex = 0; currentIndex < 5; currentIndex++) {
            QOTouchPoint current = touches[currentIndex];
            if (current.identifier != origin.identifier) continue;
            found = YES;
            float dx = current.x - origin.x;
            float dy = current.y - origin.y;
            if (sqrtf(dx * dx + dy * dy) > QOMovementThreshold) return YES;
            break;
        }
        if (!found) return YES;
    }
    return NO;
}

static QOGestureAction QOFiveRecognizerProcess(
    QOFiveRecognizer *recognizer,
    const QOTouchPoint *touches,
    NSInteger count,
    NSTimeInterval now
) {
    switch (recognizer->state) {
        case QOFiveRecognizerStateIdle:
            if (count == 5) {
                recognizer->state = QOFiveRecognizerStateCandidate;
                recognizer->startedAt = now;
                QOFiveCopyOrigins(recognizer, touches);
            }
            return QOGestureActionNone;

        case QOFiveRecognizerStateCandidate:
            if (count > 5) {
                recognizer->state = QOFiveRecognizerStateCancelled;
                return QOGestureActionNone;
            }
            if (count == 5) {
                if (QOFiveHasMoved(recognizer, touches, count)
                    || now - recognizer->startedAt > QOFiveTapMaximumDuration) {
                    recognizer->state = QOFiveRecognizerStateCancelled;
                }
                return QOGestureActionNone;
            }
            if (count == 0) {
                BOOL isQuickTap = now - recognizer->startedAt <= QOFiveTapMaximumDuration;
                QOFiveRecognizerReset(recognizer);
                return isQuickTap ? QOGestureActionTapReturn : QOGestureActionNone;
            }
            recognizer->state = QOFiveRecognizerStateReleasing;
            recognizer->releaseDeadline = now + QOReleaseGrace;
            return QOGestureActionNone;

        case QOFiveRecognizerStateReleasing:
            if (count == 0) {
                BOOL isQuickTap = now - recognizer->startedAt <= QOFiveTapMaximumDuration;
                QOFiveRecognizerReset(recognizer);
                return isQuickTap ? QOGestureActionTapReturn : QOGestureActionNone;
            }
            if (now >= recognizer->releaseDeadline || count >= 5) {
                recognizer->state = QOFiveRecognizerStateCancelled;
            }
            return QOGestureActionNone;

        case QOFiveRecognizerStateCancelled:
            if (count == 0) QOFiveRecognizerReset(recognizer);
            return QOGestureActionNone;
    }
}

// Coordinate both recognizers so a five-finger sequence owns every frame from
// the first five-contact frame until all fingers have left. Without this gate,
// a normal staggered five-finger release (5 -> 4 -> 0) can start a brand-new
// four-finger candidate on the intermediate four-contact frame and emit both
// Right Option and Return.
static void QOProcessRecognizers(
    QORecognizer *fourRecognizer,
    QOFiveRecognizer *fiveRecognizer,
    const QOTouchPoint *touches,
    NSInteger count,
    NSTimeInterval now,
    QOGestureAction *fourAction,
    QOGestureAction *fiveAction
) {
    *fourAction = QOGestureActionNone;
    *fiveAction = QOGestureActionNone;

    BOOL fiveOwnsCurrentFrame = count >= 5 || fiveRecognizer->state != QOFiveRecognizerStateIdle;
    *fiveAction = QOFiveRecognizerProcess(fiveRecognizer, touches, count, now);

    if (fiveOwnsCurrentFrame) {
        if (fourRecognizer->state == QORecognizerStateHolding) {
            *fourAction = QOGestureActionReleaseRightOption;
        }
        QORecognizerReset(fourRecognizer);
        return;
    }

    *fourAction = QORecognizerProcess(fourRecognizer, touches, count, now);
}

// MARK: - Right Option event output

@interface QORightOptionEmitter : NSObject
@property(nonatomic) BOOL optionIsDown;
@property(nonatomic) CGEventFlags flagsBeforeHold;
- (BOOL)hasPermission;
- (BOOL)requestPermission;
- (void)tap;
- (void)tapReturn;
- (void)keyDown;
- (void)keyUp;
@end

@implementation QORightOptionEmitter

- (BOOL)hasPermission {
    return CGPreflightPostEventAccess();
}

- (BOOL)requestPermission {
    return CGRequestPostEventAccess();
}

- (CGEventFlags)currentFlags {
    return CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
}

- (void)postKeyDown:(BOOL)isKeyDown flags:(CGEventFlags)flags {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef event = CGEventCreateKeyboardEvent(source, 61, isKeyDown);
    if (event) {
        CGEventSetFlags(event, flags);
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
    if (source) CFRelease(source);
}

- (void)tap {
    if (![self hasPermission]) {
        QOLog(@"Right Option tap blocked: Accessibility permission missing");
        return;
    }
    [self postKeyDown:YES flags:[self currentFlags] | kCGEventFlagMaskAlternate];
    [self postKeyDown:NO flags:[self currentFlags] & ~kCGEventFlagMaskAlternate];
    QOLog(@"Right Option tap posted");
}

- (void)tapReturn {
    if (![self hasPermission]) {
        QOLog(@"Return tap blocked: Accessibility permission missing");
        return;
    }
    CGEventFlags flags = [self currentFlags];
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(source, 36, true);
    CGEventRef up = CGEventCreateKeyboardEvent(source, 36, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
        QOLog(@"Return tap posted");
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (source) CFRelease(source);
}

- (void)keyDown {
    if (self.optionIsDown) return;
    if (![self hasPermission]) {
        QOLog(@"Right Option hold blocked: Accessibility permission missing");
        return;
    }
    self.flagsBeforeHold = [self currentFlags];
    [self postKeyDown:YES flags:self.flagsBeforeHold | kCGEventFlagMaskAlternate];
    self.optionIsDown = YES;
    QOLog(@"Right Option keyDown posted");
}

- (void)keyUp {
    if (!self.optionIsDown) return;
    [self postKeyDown:NO flags:self.flagsBeforeHold];
    self.optionIsDown = NO;
    QOLog(@"Right Option keyUp posted");
}

@end

// MARK: - Apple's private MultitouchSupport bindings

typedef void *MTDeviceRef;

typedef struct { float x; float y; } MTPoint;
typedef struct { MTPoint position; MTPoint velocity; } MTVector;
typedef struct {
    int32_t frame;
    double timestamp;
    int32_t pathIndex;
    uint32_t state;
    int32_t fingerID;
    int32_t handID;
    MTVector normalizedVector;
    float zTotal;
    int32_t field9;
    float angle;
    float majorAxis;
    float minorAxis;
    MTVector absoluteVector;
    int32_t field14;
    int32_t field15;
    float zDensity;
} MTTouch;

typedef int32_t (*MTContactCallbackFunction)(MTDeviceRef, MTTouch *, int32_t, double, int32_t);

extern MTDeviceRef MTDeviceCreateDefault(void);
extern void MTDeviceStart(MTDeviceRef device, int32_t mode);
extern void MTDeviceStop(MTDeviceRef device);
extern void MTRegisterContactFrameCallback(MTDeviceRef device, MTContactCallbackFunction callback);
extern void MTUnregisterContactFrameCallback(MTDeviceRef device, MTContactCallbackFunction callback);

@class QOAppDelegate;
static __weak QOAppDelegate *QOActiveDelegate = nil;
static MTDeviceRef QODevice = NULL;
static QORecognizer QOGlobalRecognizer;
static QOFiveRecognizer QOGlobalFiveRecognizer;
static NSLock *QORecognizerLock = nil;
static NSInteger QOLastFingerCount = -1;

@interface QOAppDelegate : NSObject <NSApplicationDelegate>
- (void)handleGestureAction:(QOGestureAction)action;
- (void)handleFingerCount:(NSInteger)count;
@end

static int32_t QOContactFrameCallback(
    MTDeviceRef device,
    MTTouch *touches,
    int32_t count,
    double timestamp,
    int32_t frame
) {
    QOTouchPoint active[16];
    NSInteger activeCount = 0;
    for (int32_t index = 0; index < count && activeCount < 16; index++) {
        MTTouch touch = touches[index];
        if (touch.state != 3 && touch.state != 4) continue;
        active[activeCount++] = (QOTouchPoint) {
            .identifier = touch.fingerID,
            .x = touch.normalizedVector.position.x,
            .y = touch.normalizedVector.position.y,
        };
    }

    [QORecognizerLock lock];
    QOGestureAction action = QOGestureActionNone;
    QOGestureAction fiveFingerAction = QOGestureActionNone;
    QOProcessRecognizers(
        &QOGlobalRecognizer,
        &QOGlobalFiveRecognizer,
        active,
        activeCount,
        NSProcessInfo.processInfo.systemUptime,
        &action,
        &fiveFingerAction
    );
    BOOL fingerCountChanged = activeCount != QOLastFingerCount;
    QOLastFingerCount = activeCount;
    [QORecognizerLock unlock];

    if (fingerCountChanged) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [QOActiveDelegate handleFingerCount:activeCount];
        });
    }
    if (action != QOGestureActionNone) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [QOActiveDelegate handleGestureAction:action];
        });
    }
    if (fiveFingerAction != QOGestureActionNone) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [QOActiveDelegate handleGestureAction:fiveFingerAction];
        });
    }

    // Never consume raw touch data. The operating system still receives the
    // same four-finger swipe, Mission Control and App Expose gestures.
    return 0;
}

// MARK: - Single instance guard

// 用内核级文件锁保证同一时间只有一份实例在跑。
// 锁由内核在进程退出时自动释放，因此不会留下"假锁"卡住下次启动。
// 锁文件路径固定、不含 Bundle ID，这样不同 build 之间也能互斥。
static NSString *QOLockPath(void) {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"TrackpadVibe"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"instance.lock"];
}

static BOOL QOAcquireSingleInstanceLock(void) {
    // 故意不关闭 fd：文件描述符保持打开，锁才持续有效。
    int fd = open(QOLockPath().fileSystemRepresentation, O_CREAT | O_RDWR, 0644);
    if (fd < 0) {
        QOLog(@"Single-instance lock file unavailable; continuing without guard");
        return YES;  // 连锁文件都建不了时不阻止启动，避免把唯一实例也挡在门外
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return NO;
    }
    return YES;
}

// MARK: - Menu bar app

@interface QOAppDelegate ()
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSMenuItem *statusMenuItem;
@property(nonatomic, strong) NSMenuItem *fingerMenuItem;
@property(nonatomic, strong) QORightOptionEmitter *emitter;
@end

@implementation QOAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    QOActiveDelegate = self;
    QORecognizerLock = NSLock.new;
    QORecognizerReset(&QOGlobalRecognizer);
    QOFiveRecognizerReset(&QOGlobalFiveRecognizer);
    self.emitter = QORightOptionEmitter.new;
    [self configureMenu];

    QODevice = MTDeviceCreateDefault();
    if (QODevice) {
        MTRegisterContactFrameCallback(QODevice, QOContactFrameCallback);
        MTDeviceStart(QODevice, 0);
        [self updateStatus:[self.emitter hasPermission] ? @"监听中：等待四指" : @"监听中：需要辅助功能权限"];
        QOLog(@"Multitouch monitoring started");
    } else {
        [self updateStatus:@"没有检测到 Magic Trackpad"];
        QOLog(@"No default multitouch device found");
    }

    if (![self.emitter hasPermission]) [self.emitter requestPermission];
    QOLog([NSString stringWithFormat:@"App launched; accessibility=%d", [self.emitter hasPermission]]);
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.emitter keyUp];
    if (QODevice) {
        MTUnregisterContactFrameCallback(QODevice, QOContactFrameCallback);
        MTDeviceStop(QODevice);
        QODevice = NULL;
    }
    QOLog(@"App terminated");
}

- (void)configureMenu {
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.title = @"4⌥ 5↩";
    self.statusItem.button.toolTip = @"Trackpad Vibe：四指右 Option / 五指回车";

    NSMenu *menu = NSMenu.new;
    self.statusMenuItem = [[NSMenuItem alloc] initWithTitle:@"正在启动…" action:nil keyEquivalent:@""];
    self.statusMenuItem.enabled = NO;
    [menu addItem:self.statusMenuItem];

    self.fingerMenuItem = [[NSMenuItem alloc] initWithTitle:@"当前触点：0" action:nil keyEquivalent:@""];
    self.fingerMenuItem.enabled = NO;
    [menu addItem:self.fingerMenuItem];
    [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem *testItem = [[NSMenuItem alloc] initWithTitle:@"测试一次右 Option" action:@selector(testRightOption:) keyEquivalent:@""];
    testItem.target = self;
    [menu addItem:testItem];

    NSMenuItem *testReturnItem = [[NSMenuItem alloc] initWithTitle:@"测试一次回车" action:@selector(testReturn:) keyEquivalent:@""];
    testReturnItem.target = self;
    [menu addItem:testReturnItem];

    NSMenuItem *permissionItem = [[NSMenuItem alloc] initWithTitle:@"请求辅助功能权限" action:@selector(requestAccessibility:) keyEquivalent:@""];
    permissionItem.target = self;
    [menu addItem:permissionItem];
    [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出测试版" action:@selector(quit:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];
    self.statusItem.menu = menu;
}

- (void)testReturn:(id)sender {
    if ([self.emitter hasPermission]) {
        [self.emitter tapReturn];
        [self updateStatus:@"已发送一次回车"];
    } else {
        [self updateStatus:@"未授权，无法发送按键"];
        [self.emitter requestPermission];
    }
}

- (void)testRightOption:(id)sender {
    if ([self.emitter hasPermission]) {
        [self.emitter tap];
        [self updateStatus:@"已发送一次右 Option"];
    } else {
        [self updateStatus:@"未授权，无法发送按键"];
        [self.emitter requestPermission];
    }
}

- (void)requestAccessibility:(id)sender {
    BOOL granted = [self.emitter requestPermission];
    [self updateStatus:granted ? @"辅助功能已授权" : @"请在系统设置中允许"];
}

- (void)quit:(id)sender {
    [NSApp terminate:nil];
}

- (void)handleGestureAction:(QOGestureAction)action {
    switch (action) {
        case QOGestureActionTapRightOption:
            [self.emitter tap];
            [self updateStatus:@"四指轻点 → 右 Option"];
            break;
        case QOGestureActionHoldRightOption:
            [self.emitter keyDown];
            [self updateStatus:@"四指长按 → Option 按住"];
            break;
        case QOGestureActionReleaseRightOption:
            [self.emitter keyUp];
            [self updateStatus:@"四指离开 → Option 松开"];
            break;
        case QOGestureActionPassThroughMovement:
            [self updateStatus:@"检测到滑动 → 交给 macOS"];
            QOLog(@"Four-finger movement passed through");
            break;
        case QOGestureActionTapReturn:
            [self.emitter tapReturn];
            [self updateStatus:@"五指轻点 → 回车"];
            break;
        case QOGestureActionNone:
            break;
    }
}

- (void)handleFingerCount:(NSInteger)count {
    self.fingerMenuItem.title = [NSString stringWithFormat:@"当前触点：%ld", (long)count];
}

- (void)updateStatus:(NSString *)status {
    self.statusMenuItem.title = status;
    QOLog(status);
}

@end

// MARK: - Automated recognizer tests

static void QOMakeTouches(QOTouchPoint *touches, float offset) {
    float xValues[4] = {0.20f, 0.35f, 0.50f, 0.65f};
    for (NSInteger index = 0; index < 4; index++) {
        touches[index] = (QOTouchPoint) {
            .identifier = (int32_t)index + 1,
            .x = xValues[index] + offset,
            .y = 0.50f,
        };
    }
}

static void QOMakeFiveTouches(QOTouchPoint *touches, float offset) {
    float xValues[5] = {0.15f, 0.30f, 0.45f, 0.60f, 0.75f};
    for (NSInteger index = 0; index < 5; index++) {
        touches[index] = (QOTouchPoint) {
            .identifier = (int32_t)index + 1,
            .x = xValues[index] + offset,
            .y = 0.50f,
        };
    }
}

static BOOL QOExpect(NSString *name, QOGestureAction actual, QOGestureAction expected) {
    if (actual == expected) return YES;
    fprintf(stderr, "FAIL: %s expected %ld got %ld\n", name.UTF8String, (long)expected, (long)actual);
    return NO;
}

static int QORunSelfTests(void) {
    BOOL passed = YES;
    QOTouchPoint touches[4];
    QOMakeTouches(touches, 0);
    QORecognizer recognizer;

    QORecognizerReset(&recognizer);
    passed &= QOExpect(@"tap start", QORecognizerProcess(&recognizer, touches, 4, 0), QOGestureActionNone);
    passed &= QOExpect(@"tap release", QORecognizerProcess(&recognizer, NULL, 0, 0.15), QOGestureActionTapRightOption);

    QORecognizerReset(&recognizer);
    QORecognizerProcess(&recognizer, touches, 4, 0);
    passed &= QOExpect(@"hold threshold", QORecognizerProcess(&recognizer, touches, 4, 0.36), QOGestureActionHoldRightOption);
    passed &= QOExpect(@"hold release", QORecognizerProcess(&recognizer, NULL, 0, 0.50), QOGestureActionReleaseRightOption);

    QORecognizerReset(&recognizer);
    QORecognizerProcess(&recognizer, touches, 4, 0);
    QOMakeTouches(touches, 0.04f);
    passed &= QOExpect(@"swipe cancellation", QORecognizerProcess(&recognizer, touches, 4, 0.10), QOGestureActionPassThroughMovement);
    passed &= QOExpect(@"swipe release", QORecognizerProcess(&recognizer, NULL, 0, 0.20), QOGestureActionNone);

    QOMakeTouches(touches, 0);
    QORecognizerReset(&recognizer);
    QORecognizerProcess(&recognizer, touches, 4, 0);
    QORecognizerProcess(&recognizer, touches, 4, 0.36);
    QOMakeTouches(touches, 0.04f);
    passed &= QOExpect(@"move after hold", QORecognizerProcess(&recognizer, touches, 4, 0.45), QOGestureActionReleaseRightOption);

    QOMakeTouches(touches, 0);
    QORecognizerReset(&recognizer);
    QORecognizerProcess(&recognizer, touches, 4, 0);
    passed &= QOExpect(@"staggered release start", QORecognizerProcess(&recognizer, touches, 2, 0.10), QOGestureActionNone);
    passed &= QOExpect(@"staggered release end", QORecognizerProcess(&recognizer, NULL, 0, 0.15), QOGestureActionTapRightOption);

    // A fifth finger must cancel the pending four-finger action, even if all
    // fingers subsequently disappear in a single frame.
    QOTouchPoint fiveTouches[5];
    QOMakeFiveTouches(fiveTouches, 0);
    QORecognizerReset(&recognizer);
    QORecognizerProcess(&recognizer, fiveTouches, 4, 0);
    passed &= QOExpect(@"four-to-five cancels four", QORecognizerProcess(&recognizer, fiveTouches, 5, 0.04), QOGestureActionNone);
    passed &= QOExpect(@"five release does not emit option", QORecognizerProcess(&recognizer, NULL, 0, 0.15), QOGestureActionNone);

    QOFiveRecognizer fiveRecognizer;
    QOFiveRecognizerReset(&fiveRecognizer);
    passed &= QOExpect(@"five tap start", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0), QOGestureActionNone);
    passed &= QOExpect(@"five tap release", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.16), QOGestureActionTapReturn);

    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    QOMakeFiveTouches(fiveTouches, 0.04f);
    passed &= QOExpect(@"five movement cancels", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.10), QOGestureActionNone);
    passed &= QOExpect(@"five moved release stays silent", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.16), QOGestureActionNone);

    QOMakeFiveTouches(fiveTouches, 0);
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    passed &= QOExpect(@"five hold stays silent", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.40), QOGestureActionNone);
    passed &= QOExpect(@"five hold release stays silent", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.50), QOGestureActionNone);

    // Real trackpad releases are commonly staggered. A five-finger sequence
    // must own all intermediate 4/3-finger frames and emit Return only once.
    QORecognizer coordinatedFour;
    QOFiveRecognizer coordinatedFive;
    QOGestureAction fourAction;
    QOGestureAction fiveAction;

    QORecognizerReset(&coordinatedFour);
    QOFiveRecognizerReset(&coordinatedFive);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 5, 0.00, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-4-0 start four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-4-0 start five silent", fiveAction, QOGestureActionNone);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 4, 0.08, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-4-0 middle four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-4-0 middle five silent", fiveAction, QOGestureActionNone);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, NULL, 0, 0.16, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-4-0 release four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-4-0 release return", fiveAction, QOGestureActionTapReturn);

    QORecognizerReset(&coordinatedFour);
    QOFiveRecognizerReset(&coordinatedFive);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 5, 0.00, &fourAction, &fiveAction);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 3, 0.08, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-3-0 middle four silent", fourAction, QOGestureActionNone);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, NULL, 0, 0.16, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-3-0 release four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-3-0 release return", fiveAction, QOGestureActionTapReturn);

    QORecognizerReset(&coordinatedFour);
    QOFiveRecognizerReset(&coordinatedFive);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 5, 0.00, &fourAction, &fiveAction);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 4, 0.05, &fourAction, &fiveAction);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 3, 0.10, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-4-3-0 middle four silent", fourAction, QOGestureActionNone);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, NULL, 0, 0.17, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-4-3-0 release four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-4-3-0 release return", fiveAction, QOGestureActionTapReturn);

    if (passed) puts("All recognizer self-tests passed");
    return passed ? 0 : 1;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--self-test") == 0) {
            return QORunSelfTests();
        }
        if (!QOAcquireSingleInstanceLock()) {
            QOLog(@"Another instance already running; exiting this one");
            return 0;  // 返回 0，避免 launchd 把正常去重当成启动失败
        }
        NSApplication *app = NSApplication.sharedApplication;
        QOAppDelegate *delegate = QOAppDelegate.new;
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app run];
    }
    return 0;
}
