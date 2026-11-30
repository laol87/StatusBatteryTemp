#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <notify.h>

typedef mach_port_t io_object_t;
typedef io_object_t io_registry_entry_t;
typedef io_object_t io_service_t;
typedef uint32_t IOOptionBits;
typedef int kern_return_t;

extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern io_service_t IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching);
extern kern_return_t IORegistryEntryCreateCFProperties(io_registry_entry_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, IOOptionBits options);
extern kern_return_t IOObjectRelease(io_object_t object);

@class StatusBatteryTempWindow;
static StatusBatteryTempWindow *gWindow = nil;
static UILabel *gLabel = nil;
static dispatch_source_t gTimer = nil;
static BOOL gTimerSuspended = NO;
static BOOL gScreenBlanked = NO;
static BOOL gDeviceLocked = NO;
static NSString *gLastText = nil;
static CGPoint gDragStartPoint = {0, 0};
static CGPoint gDragStartCenter = {0, 0};

@interface StatusBatteryTempWindow : UIWindow
@end

@implementation StatusBatteryTempWindow
- (BOOL)_canAffectStatusBarAppearance {
    return NO;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (gLabel && !gLabel.hidden && CGRectContainsPoint(CGRectInset(gLabel.frame, -8.0, -8.0), point)) {
        return gLabel;
    }
    return nil;
}
@end

static void readBatteryMetrics(double *outTempC, int *outCurrentMA) {
    *outTempC = 0.0;
    *outCurrentMA = 0;

    CFMutableDictionaryRef matching = IOServiceMatching("IOPMPowerSource");
    if (!matching) return;

    io_service_t service = IOServiceGetMatchingService(0, matching);
    if (!service) return;

    CFMutableDictionaryRef props = NULL;
    kern_return_t kr = IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0);
    IOObjectRelease(service);

    if (kr == 0 && props) {
        NSDictionary *dict = (__bridge_transfer NSDictionary *)props;
        NSNumber *tempNum = dict[@"Temperature"];
        if (tempNum) {
            *outTempC = [tempNum doubleValue] / 100.0;
        }
        NSNumber *ampNum = dict[@"InstantAmperage"] ?: dict[@"Amperage"];
        if (ampNum) {
            *outCurrentMA = (int32_t)[ampNum intValue];
        }
    }
}

static UIWindowScene *activeWindowScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return nil;

    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

static void updateLayout(void) {
    if (!gWindow || !gLabel) return;

    UIWindowScene *scene = activeWindowScene();
    if (scene && gWindow.windowScene != scene) {
        gWindow.windowScene = scene;
    }

    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    CGFloat w = CGRectGetWidth(bounds);
    CGFloat h = CGRectGetHeight(bounds);
    BOOL isLandscape = (w > h);

    gWindow.frame = bounds;

    CGFloat pillWidth = 86.0;
    CGFloat pillHeight = 13.0;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *keyX = isLandscape ? @"SBT_LandX" : @"SBT_PortX";
    NSString *keyY = isLandscape ? @"SBT_LandY" : @"SBT_PortY";

    if ([ud objectForKey:keyX] && [ud objectForKey:keyY]) {
        CGFloat cx = [ud doubleForKey:keyX];
        CGFloat cy = [ud doubleForKey:keyY];
        cx = fmax(pillWidth / 2.0, fmin(w - pillWidth / 2.0, cx));
        cy = fmax(pillHeight / 2.0, fmin(h - pillHeight / 2.0, cy));
        gLabel.bounds = CGRectMake(0, 0, pillWidth, pillHeight);
        gLabel.center = CGPointMake(cx, cy);
    } else {
        CGFloat rightMargin = isLandscape ? 38.0 : 32.0;
        CGFloat centerX = w - rightMargin - (pillWidth / 2.0);
        CGFloat topY = isLandscape ? 2.0 : 6.0;
        gLabel.frame = CGRectMake(centerX - pillWidth / 2.0, topY, pillWidth, pillHeight);
    }
}

@interface StatusBatteryTempHandler : NSObject
+ (void)handleLongPress:(UILongPressGestureRecognizer *)gr;
@end

@implementation StatusBatteryTempHandler
+ (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (!gWindow || !gLabel) return;
    CGPoint pt = [gr locationInView:gWindow];
    CGRect bounds = gWindow.bounds;
    CGFloat w = CGRectGetWidth(bounds);
    CGFloat h = CGRectGetHeight(bounds);
    BOOL isLandscape = (w > h);

    if (gr.state == UIGestureRecognizerStateBegan) {
        gDragStartPoint = pt;
        gDragStartCenter = gLabel.center;
        gLabel.layer.borderColor = [UIColor systemGreenColor].CGColor;
        gLabel.layer.borderWidth = 1.0;
        UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [fb impactOccurred];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGFloat nx = gDragStartCenter.x + (pt.x - gDragStartPoint.x);
        CGFloat ny = gDragStartCenter.y + (pt.y - gDragStartPoint.y);
        CGFloat hw = gLabel.bounds.size.width / 2.0;
        CGFloat hh = gLabel.bounds.size.height / 2.0;
        nx = fmax(hw, fmin(w - hw, nx));
        ny = fmax(hh, fmin(h - hh, ny));
        gLabel.center = CGPointMake(nx, ny);
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        gLabel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        gLabel.layer.borderWidth = 0.6;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:gLabel.center.x forKey:(isLandscape ? @"SBT_LandX" : @"SBT_PortX")];
        [ud setDouble:gLabel.center.y forKey:(isLandscape ? @"SBT_LandY" : @"SBT_PortY")];
    }
}
@end

static void refreshData(void) {
    if (gScreenBlanked || gDeviceLocked) return;

    double tempC = 0.0;
    int currentMA = 0;
    readBatteryMetrics(&tempC, &currentMA);

    NSString *curStr = (currentMA > 0)
        ? [NSString stringWithFormat:@"+%dmA", currentMA]
        : [NSString stringWithFormat:@"%dmA", currentMA];
    NSString *text = (tempC > 0.1)
        ? [NSString stringWithFormat:@"%@ %.1f°C", curStr, tempC]
        : curStr;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gLabel || (gLastText && [gLastText isEqualToString:text])) return;
        gLastText = text;
        gLabel.text = text;
    });
}

static void updateActiveState(void) {
    BOOL shouldPause = (gScreenBlanked || gDeviceLocked);
    if (gWindow) {
        gWindow.hidden = shouldPause;
    }
    if (gTimer) {
        if (shouldPause && !gTimerSuspended) {
            dispatch_suspend(gTimer);
            gTimerSuspended = YES;
        } else if (!shouldPause && gTimerSuspended) {
            dispatch_resume(gTimer);
            gTimerSuspended = NO;
            refreshData();
        }
    }
}

static void trySetupOverlay(void) {
    if (gWindow) {
        updateLayout();
        return;
    }

    UIWindowScene *scene = activeWindowScene();
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            trySetupOverlay();
        });
        return;
    }

    gWindow = [[StatusBatteryTempWindow alloc] initWithWindowScene:scene];
    gWindow.windowLevel = UIWindowLevelStatusBar + 100.0;
    gWindow.backgroundColor = [UIColor clearColor];
    gWindow.userInteractionEnabled = YES;
    gWindow.hidden = NO;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.view.userInteractionEnabled = YES;
    gWindow.rootViewController = vc;

    gLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    gLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightSemibold];
    gLabel.textColor = [UIColor whiteColor];
    gLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.10];
    gLabel.layer.cornerRadius = 5.0;
    gLabel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    gLabel.layer.borderWidth = 0.6;
    gLabel.clipsToBounds = YES;
    gLabel.layer.shadowColor = [UIColor blackColor].CGColor;
    gLabel.layer.shadowOffset = CGSizeMake(0, 0.5);
    gLabel.layer.shadowOpacity = 0.7;
    gLabel.layer.shadowRadius = 0.8;
    gLabel.textAlignment = NSTextAlignmentCenter;
    gLabel.adjustsFontSizeToFitWidth = YES;
    gLabel.minimumScaleFactor = 0.7;
    gLabel.userInteractionEnabled = YES;
    gLastText = @"--mA --°C";
    gLabel.text = gLastText;

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:[StatusBatteryTempHandler class]
                action:@selector(handleLongPress:)];
    lp.minimumPressDuration = 0.4;
    lp.allowableMovement = 15.0;
    [gLabel addGestureRecognizer:lp];

    [vc.view addSubview:gLabel];

    updateLayout();
    refreshData();

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidChangeStatusBarOrientationNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        updateLayout();
    }];

    [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        updateLayout();
    }];

    int blankToken = 0;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &blankToken, dispatch_get_main_queue(), ^(int tk) {
        uint64_t state = 0;
        notify_get_state(tk, &state);
        gScreenBlanked = (state != 0);
        updateActiveState();
    });

    int lockToken = 0;
    notify_register_dispatch("com.apple.springboard.lockstate", &lockToken, dispatch_get_main_queue(), ^(int tk) {
        uint64_t state = 0;
        notify_get_state(tk, &state);
        gDeviceLocked = (state != 0);
        updateActiveState();
    });

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 4 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gTimer, ^{
        refreshData();
    });
    dispatch_resume(gTimer);
}

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        trySetupOverlay();
    });
}
%end
