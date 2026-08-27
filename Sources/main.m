#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <fcntl.h>
#import <sys/file.h>
#import <IOKit/IOKitLib.h>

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
    QOGestureActionLongPressDelete,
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
// 长按删除的下限。0.35~0.70 秒之间是死区，抬手什么都不发：五指落下到开始捏合 /
// 张开之间常有短暂停顿，留出这段缓冲能挡掉大部分误触，而删除是破坏性动作。
static const NSTimeInterval QOFiveLongPressThreshold = 0.70;
// 五指专用的移动阈值，比四指的 0.022（约 3.5mm）宽。长按要按住 0.70 秒以上，
// 手指自然漂移很容易超过 3.5mm；放宽到 0.05（约 8mm）既挡得住漂移，又不影响
// 「有意滑开取消」这个动作——取消时滑开的距离远不止 8mm。
static const float QOFiveMovementThreshold = 0.05f;
// 长按之后手指更放松、抬手更散，0.12 秒的常规宽限可能不够。
static const NSTimeInterval QOFiveLongPressReleaseGrace = 0.30;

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
            if (sqrtf(dx * dx + dy * dy) > QOFiveMovementThreshold) return YES;
            break;
        }
        if (!found) return YES;
    }
    return NO;
}

// 抬手时按按住时长分三档：轻点发回车，死区什么都不发，长按发删除。判定只在全部
// 手指离开的那一帧发生，所以一次触控序列最多发一个动作，天然不会重复触发。
static QOGestureAction QOFiveActionForDuration(NSTimeInterval duration) {
    if (duration <= QOFiveTapMaximumDuration) return QOGestureActionTapReturn;
    if (duration >= QOFiveLongPressThreshold) return QOGestureActionLongPressDelete;
    return QOGestureActionNone;
}

static NSTimeInterval QOFiveReleaseGraceFor(NSTimeInterval duration) {
    return duration >= QOFiveLongPressThreshold ? QOFiveLongPressReleaseGrace : QOReleaseGrace;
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
                // 移动是唯一的取消条件。停留多久都不取消：超过 0.35 秒只是不再算
                // 轻点，按满 0.70 秒之后抬手就是删除。想反悔就把手指滑开。
                if (QOFiveHasMoved(recognizer, touches, count)) {
                    recognizer->state = QOFiveRecognizerStateCancelled;
                }
                return QOGestureActionNone;
            }
            if (count == 0) {
                QOGestureAction action = QOFiveActionForDuration(now - recognizer->startedAt);
                QOFiveRecognizerReset(recognizer);
                return action;
            }
            recognizer->state = QOFiveRecognizerStateReleasing;
            recognizer->releaseDeadline = now + QOFiveReleaseGraceFor(now - recognizer->startedAt);
            return QOGestureActionNone;

        case QOFiveRecognizerStateReleasing:
            if (count == 0) {
                QOGestureAction action = QOFiveActionForDuration(now - recognizer->startedAt);
                QOFiveRecognizerReset(recognizer);
                return action;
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
- (void)tapDelete;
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

// 删除键（keycode 51，即 Delete / Backspace）。用来删掉已经选中的内容——
// 选区由三指拖移之类的原生手势产生，这里只负责按一次删除。
- (void)tapDelete {
    if (![self hasPermission]) {
        QOLog(@"Delete tap blocked: Accessibility permission missing");
        return;
    }
    CGEventFlags flags = [self currentFlags];
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(source, 51, true);
    CGEventRef up = CGEventCreateKeyboardEvent(source, 51, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
        QOLog(@"Delete tap posted");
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

// 重连恢复所需的状态。QOLastFrameUptime 由触控回调更新，菜单用它显示
// 「上次收到触控」，这是判断绑定是否还活着的唯一可靠信号。
static NSTimeInterval QOLastFrameUptime = 0;
static NSTimeInterval QOLastRebindUptime = 0;
static IONotificationPortRef QONotifyPort = NULL;
static io_iterator_t QODeviceAppearedIterator = 0;
static io_iterator_t QODeviceRemovedIterator = 0;

@interface QOAppDelegate : NSObject <NSApplicationDelegate>
- (void)handleGestureAction:(QOGestureAction)action;
- (void)handleFingerCount:(NSInteger)count;
- (void)releaseHeldOption;
- (void)updateStatus:(NSString *)status;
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

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

    [QORecognizerLock lock];
    QOLastFrameUptime = now;
    QOGestureAction action = QOGestureActionNone;
    QOGestureAction fiveFingerAction = QOGestureActionNone;
    QOProcessRecognizers(
        &QOGlobalRecognizer,
        &QOGlobalFiveRecognizer,
        active,
        activeCount,
        now,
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

// MARK: - Device binding and reconnect recovery

// MTDeviceCreateDefault() 只抓住"调用那一刻"的触控板。蓝牙触控板断开重连、或系统
// 睡眠唤醒之后，旧句柄既不报错也不再送来任何触控帧：菜单、图标、辅助功能权限、
// 手动测试按键全都正常，只有手势永远不再触发。2026-08-20 实际发生过一次，静默
// 失效约两小时，日志里连"四指滑动放行"这种不发按键的行都没有——那是唯一的线索。
// 所以必须能重新绑定，并且要有一条不依赖任何系统通知的兜底防线。

// 事件驱动的自动重连可能连续触发（例如断连和重连各来一次通知），这里做个下限节流。
// 菜单里的手动重连不受这个限制——用户点了就必须立刻执行。
static const NSTimeInterval QORebindMinimumInterval = 15.0;

static void QOStopDevice(void) {
    if (!QODevice) return;
    MTUnregisterContactFrameCallback(QODevice, QOContactFrameCallback);
    MTDeviceStop(QODevice);
    // MTDeviceRef 实测是 CF 对象（CFGetTypeID 有效、retainCount 为 1、释放后可再创建），
    // 因此这里必须释放，否则每次重连都会泄漏一个设备对象。
    CFRelease(QODevice);
    QODevice = NULL;
}

static BOOL QOStartDevice(void) {
    if (QODevice) return YES;
    QODevice = MTDeviceCreateDefault();
    if (!QODevice) return NO;
    MTRegisterContactFrameCallback(QODevice, QOContactFrameCallback);
    MTDeviceStart(QODevice, 0);
    return YES;
}

static void QORebindDevice(NSString *reason, BOOL force) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ QORebindDevice(reason, force); });
        return;
    }

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!force && QOLastRebindUptime > 0 && now - QOLastRebindUptime < QORebindMinimumInterval) return;
    QOLastRebindUptime = now;

    QOStopDevice();

    // 重新绑定等于把正在进行的手势序列强行截断：先松开可能按下的 Option，
    // 再清掉两个识别器，否则会残留一个按住的修饰键或半截状态。
    [QOActiveDelegate releaseHeldOption];
    [QORecognizerLock lock];
    QORecognizerReset(&QOGlobalRecognizer);
    QOFiveRecognizerReset(&QOGlobalFiveRecognizer);
    QOLastFingerCount = -1;
    // 给新绑定一个新的计时起点，避免看门狗在下一拍立刻又判定失联。
    QOLastFrameUptime = now;
    [QORecognizerLock unlock];

    BOOL ok = QOStartDevice();
    QOLog([NSString stringWithFormat:@"Device rebind (%@): %@", reason, ok ? @"ok" : @"no device"]);
    [QOActiveDelegate updateStatus:ok ? @"已重新连接触控板" : @"没有检测到 Magic Trackpad"];
}

// IOKit 的匹配通知必须把迭代器排空才会继续投递，所以这个 drain 不能省。
static BOOL QODrainIterator(io_iterator_t iterator) {
    BOOL any = NO;
    io_object_t object;
    while ((object = IOIteratorNext(iterator))) {
        IOObjectRelease(object);
        any = YES;
    }
    return any;
}

static void QODeviceIOKitCallback(void *refcon, io_iterator_t iterator) {
    if (!QODrainIterator(iterator)) return;
    NSString *reason = (__bridge NSString *)refcon;
    // 设备刚在 IOKit 里出现时通常还没完全就绪，等一拍再抓。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        QORebindDevice(reason, NO);
    });
}

static void QOInstallDeviceNotifications(void) {
    QONotifyPort = IONotificationPortCreate(kIOMainPortDefault);
    if (!QONotifyPort) {
        QOLog(@"IOKit notification port unavailable; relying on watchdog only");
        return;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(),
                       IONotificationPortGetRunLoopSource(QONotifyPort),
                       kCFRunLoopDefaultMode);

    // IOServiceMatching 的字典会被调用方接管，两次注册必须各建一份。
    kern_return_t appeared = IOServiceAddMatchingNotification(
        QONotifyPort, kIOMatchedNotification, IOServiceMatching("AppleMultitouchDevice"),
        QODeviceIOKitCallback, (__bridge void *)@"device appeared", &QODeviceAppearedIterator);
    kern_return_t removed = IOServiceAddMatchingNotification(
        QONotifyPort, kIOTerminatedNotification, IOServiceMatching("AppleMultitouchDevice"),
        QODeviceIOKitCallback, (__bridge void *)@"device removed", &QODeviceRemovedIterator);

    // 首次注册返回的是"当前已存在"的对象，必须排空才算完成注册。
    if (appeared == KERN_SUCCESS) QODrainIterator(QODeviceAppearedIterator);
    if (removed == KERN_SUCCESS) QODrainIterator(QODeviceRemovedIterator);
    QOLog([NSString stringWithFormat:@"IOKit device notifications: appeared=%d removed=%d",
           appeared == KERN_SUCCESS, removed == KERN_SUCCESS]);
}

static void QOTeardownRecovery(void) {
    if (QODeviceAppearedIterator) { IOObjectRelease(QODeviceAppearedIterator); QODeviceAppearedIterator = 0; }
    if (QODeviceRemovedIterator) { IOObjectRelease(QODeviceRemovedIterator); QODeviceRemovedIterator = 0; }
    if (QONotifyPort) { IONotificationPortDestroy(QONotifyPort); QONotifyPort = NULL; }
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

@interface QOAppDelegate () <NSMenuDelegate>
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSMenuItem *statusMenuItem;
@property(nonatomic, strong) NSMenuItem *fingerMenuItem;
@property(nonatomic, strong) NSMenuItem *freshnessMenuItem;
@property(nonatomic, strong) QORightOptionEmitter *emitter;
@property(nonatomic, strong) NSMenuItem *pauseMenuItem;
@property(nonatomic) BOOL paused;
@end

@implementation QOAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    QOActiveDelegate = self;
    QORecognizerLock = NSLock.new;
    QORecognizerReset(&QOGlobalRecognizer);
    QOFiveRecognizerReset(&QOGlobalFiveRecognizer);
    self.emitter = QORightOptionEmitter.new;
    [self configureMenu];

    if (QOStartDevice()) {
        [self updateStatus:[self.emitter hasPermission] ? @"监听中：等待四指" : @"监听中：需要辅助功能权限"];
        QOLog(@"Multitouch monitoring started");
    } else {
        [self updateStatus:@"没有检测到 Magic Trackpad"];
        QOLog(@"No default multitouch device found");
    }

    // 触控板断连重连、睡眠唤醒之后旧句柄会静默失效，这两条负责把它重新绑回来；
    // 兜底是菜单里的「重新连接触控板」，由用户手动触发。
    QOInstallDeviceNotifications();
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                      selector:@selector(systemDidWake:)
                                                          name:NSWorkspaceDidWakeNotification
                                                        object:nil];

    if (![self.emitter hasPermission]) [self.emitter requestPermission];
    QOLog([NSString stringWithFormat:@"App launched; accessibility=%d", [self.emitter hasPermission]]);
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.emitter keyUp];
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    QOTeardownRecovery();
    QOStopDevice();
    QOLog(@"App terminated");
}

- (void)systemDidWake:(NSNotification *)notification {
    QORebindDevice(@"system wake", NO);
}

- (void)releaseHeldOption {
    [self.emitter keyUp];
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

    // 绑定失效时界面没有任何征兆，这一行是唯一能一眼看出来的信号：
    // 明明刚碰过触控板，这里却显示很久以前，就说明该点下面那条重新连接了。
    self.freshnessMenuItem = [[NSMenuItem alloc] initWithTitle:@"上次收到触控：—" action:nil keyEquivalent:@""];
    self.freshnessMenuItem.enabled = NO;
    [menu addItem:self.freshnessMenuItem];
    [menu addItem:NSMenuItem.separatorItem];

    self.pauseMenuItem = [[NSMenuItem alloc] initWithTitle:@"暂停手势" action:@selector(togglePause:) keyEquivalent:@""];
    self.pauseMenuItem.target = self;
    [menu addItem:self.pauseMenuItem];
    [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem *rebindItem = [[NSMenuItem alloc] initWithTitle:@"重新连接触控板" action:@selector(rebindDevice:) keyEquivalent:@""];
    rebindItem.target = self;
    [menu addItem:rebindItem];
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

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出" action:@selector(quit:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];
    menu.delegate = self;
    self.statusItem.menu = menu;
    [self refreshPauseUI];
}

// 暂停不写进偏好设置，重启即恢复启用。如果暂停能跨重启存活，某天重启后发现手势
// 不灵时就要先分辨「是我自己暂停了，还是绑定又静默失效了」——那会污染唯一的
// 故障判断信号（看日志涨不涨）。
- (void)togglePause:(id)sender {
    self.paused = !self.paused;
    // 两个方向都要清识别器：暂停时手指可能正按在板上，恢复时那半截手势不该续上。
    [self.emitter keyUp];  // 先松开可能按下的 Option，避免修饰键卡在按下状态
    [QORecognizerLock lock];
    QORecognizerReset(&QOGlobalRecognizer);
    QOFiveRecognizerReset(&QOGlobalFiveRecognizer);
    [QORecognizerLock unlock];
    [self refreshPauseUI];
    [self updateStatus:self.paused ? @"已暂停：手势不发送按键" : @"已恢复：手势正常发送"];
}

- (void)refreshPauseUI {
    self.pauseMenuItem.title = self.paused ? @"恢复手势" : @"暂停手势";
    self.statusItem.button.appearsDisabled = self.paused;
    self.statusItem.button.toolTip = self.paused
        ? @"Trackpad Vibe：已暂停"
        : @"Trackpad Vibe：四指右 Option / 五指回车、五指长按删除";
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

// 菜单每次打开时刷新，避免显示一个早就过期的数字。
- (void)menuWillOpen:(NSMenu *)menu {
    [QORecognizerLock lock];
    NSTimeInterval lastFrame = QOLastFrameUptime;
    [QORecognizerLock unlock];

    if (lastFrame <= 0) {
        self.freshnessMenuItem.title = @"上次收到触控：启动后还没有过";
        return;
    }
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - lastFrame;
    if (age < 60) {
        self.freshnessMenuItem.title = [NSString stringWithFormat:@"上次收到触控：%.0f 秒前", age];
    } else if (age < 3600) {
        self.freshnessMenuItem.title = [NSString stringWithFormat:@"上次收到触控：%.0f 分钟前", age / 60];
    } else {
        self.freshnessMenuItem.title = [NSString stringWithFormat:@"上次收到触控：%.1f 小时前", age / 3600];
    }
}

- (void)rebindDevice:(id)sender {
    QORebindDevice(@"manual menu action", YES);
}

- (void)requestAccessibility:(id)sender {
    BOOL granted = [self.emitter requestPermission];
    [self updateStatus:granted ? @"辅助功能已授权" : @"请在系统设置中允许"];
}

- (void)quit:(id)sender {
    [NSApp terminate:nil];
}

- (void)handleGestureAction:(QOGestureAction)action {
    // 暂停时只拦按键输出，触控监听、触点计数和「上次收到触控」照常更新——恢复
    // 因此是瞬时的，不必再走一次设备重新绑定（那条路径正是静默失效的高危区）。
    if (self.paused) return;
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
        case QOGestureActionLongPressDelete:
            [self.emitter tapDelete];
            [self updateStatus:@"五指长按 → 删除"];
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
    QOMakeFiveTouches(fiveTouches, 0.06f);
    passed &= QOExpect(@"five movement cancels", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.10), QOGestureActionNone);
    passed &= QOExpect(@"five moved release stays silent", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.16), QOGestureActionNone);

    // 死区：0.35~0.70 秒之间抬手什么都不发，这是长按删除的防误触缓冲。
    QOMakeFiveTouches(fiveTouches, 0);
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    passed &= QOExpect(@"five dead zone stays silent", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.40), QOGestureActionNone);
    passed &= QOExpect(@"five dead zone release stays silent", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.50), QOGestureActionNone);

    // 按满 0.70 秒后抬手发删除。按住期间不发，所以还来得及滑开取消。
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    passed &= QOExpect(@"five long press silent while held", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.80), QOGestureActionNone);
    passed &= QOExpect(@"five long press release deletes", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.85), QOGestureActionLongPressDelete);

    // 按住再久也只发一次：判定只在 count==0 那一帧发生，不存在连发删除的路径。
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 1.00);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 2.00);
    passed &= QOExpect(@"five long hold release deletes once", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 2.10), QOGestureActionLongPressDelete);
    passed &= QOExpect(@"five long hold no repeat", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 2.20), QOGestureActionNone);

    // 长按之后滑开 = 取消，抬手什么都不发。这是唯一的反悔通道。
    QOFiveRecognizerReset(&fiveRecognizer);
    QOMakeFiveTouches(fiveTouches, 0);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.80);
    QOMakeFiveTouches(fiveTouches, 0.06f);
    passed &= QOExpect(@"five long press slide cancels", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.90), QOGestureActionNone);
    passed &= QOExpect(@"five long press cancelled release silent", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 1.00), QOGestureActionNone);

    // 阈值回归：0.035（约 5.6mm）是按住 0.70 秒时手指的自然漂移量级，不该取消
    // 长按。旧的 0.022（约 3.5mm）会把它误判成移动，这条用例专门锁住这个放宽。
    QOMakeFiveTouches(fiveTouches, 0);
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    QOMakeFiveTouches(fiveTouches, 0.035f);
    passed &= QOExpect(@"five natural drift does not cancel", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.50), QOGestureActionNone);
    passed &= QOExpect(@"five drifted long press still deletes", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 0.80), QOGestureActionLongPressDelete);

    // 长按之后分批抬手（5→4→3→0）仍要发出删除。常规 0.12 秒宽限在这里不够用，
    // 这条正是 QOFiveLongPressReleaseGrace 的回归保护。
    QOMakeFiveTouches(fiveTouches, 0);
    QOFiveRecognizerReset(&fiveRecognizer);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0);
    QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 5, 0.80);
    passed &= QOExpect(@"five long press staggered 4 silent", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 4, 0.85), QOGestureActionNone);
    // 1.10 落在旧宽限（0.85+0.12=0.97）之外、新宽限（0.85+0.30=1.15）之内。
    // 宽限一旦退回 0.12，这一帧就会把序列判成取消，下一行的删除随之消失。
    passed &= QOExpect(@"five long press staggered 3 silent", QOFiveRecognizerProcess(&fiveRecognizer, fiveTouches, 3, 1.10), QOGestureActionNone);
    passed &= QOExpect(@"five long press staggered release deletes", QOFiveRecognizerProcess(&fiveRecognizer, NULL, 0, 1.20), QOGestureActionLongPressDelete);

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

    // 协调层：长按序列同样要独占 4/3 指的中间帧，不能漏出 Option 或回车。
    QOMakeFiveTouches(fiveTouches, 0);
    QORecognizerReset(&coordinatedFour);
    QOFiveRecognizerReset(&coordinatedFive);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 5, 0.00, &fourAction, &fiveAction);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 5, 0.80, &fourAction, &fiveAction);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, fiveTouches, 4, 0.85, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-hold-4-0 middle four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-hold-4-0 middle five silent", fiveAction, QOGestureActionNone);
    QOProcessRecognizers(&coordinatedFour, &coordinatedFive, NULL, 0, 0.95, &fourAction, &fiveAction);
    passed &= QOExpect(@"5-hold-4-0 release four silent", fourAction, QOGestureActionNone);
    passed &= QOExpect(@"5-hold-4-0 release deletes", fiveAction, QOGestureActionLongPressDelete);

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
