#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <notify.h>

typedef mach_port_t io_object_t;
typedef io_object_t io_registry_entry_t;
typedef io_object_t io_service_t;
typedef uint32_t IOOptionBits;
typedef int kern_return_t;

extern CFMutableDictionaryRef IOServiceMatching(const char *name);
extern io_service_t IOServiceGetMatchingService(mach_port_t mainPort, CFDictionaryRef matching);
extern CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options);
extern kern_return_t IOObjectRelease(io_object_t object);

@interface CABackdropLayer : CALayer
@property (assign) double scale;
@end

@interface CAFilter : NSObject
+ (instancetype)filterWithName:(NSString *)name;
@end

@class StatusBatteryTempWindow;
static StatusBatteryTempWindow *gWindow = nil;
static UIView *gContainer = nil;
static CABackdropLayer *gBackdrop = nil;
static CATextLayer *gTextLayer = nil;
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
    if (gContainer && !gContainer.hidden && CGRectContainsPoint(CGRectInset(gContainer.frame, -8.0, -8.0), point)) {
        return gContainer;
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

    CFTypeRef tempRef = IORegistryEntryCreateCFProperty(service, CFSTR("Temperature"), kCFAllocatorDefault, 0);
    if (tempRef) {
        id tempObj = (__bridge_transfer id)tempRef;
        if ([tempObj isKindOfClass:[NSNumber class]]) {
            *outTempC = [(NSNumber *)tempObj doubleValue] / 100.0;
        }
    }

    CFTypeRef ampRef = IORegistryEntryCreateCFProperty(service, CFSTR("InstantAmperage"), kCFAllocatorDefault, 0);
    if (!ampRef) {
        ampRef = IORegistryEntryCreateCFProperty(service, CFSTR("Amperage"), kCFAllocatorDefault, 0);
    }
    if (ampRef) {
        id ampObj = (__bridge_transfer id)ampRef;
        if ([ampObj isKindOfClass:[NSNumber class]]) {
            *outCurrentMA = (int32_t)[(NSNumber *)ampObj intValue];
        }
    }

    IOObjectRelease(service);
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
    if (!gWindow || !gContainer) return;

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
        gContainer.bounds = CGRectMake(0, 0, pillWidth, pillHeight);
        gContainer.center = CGPointMake(cx, cy);
    } else {
        CGFloat rightMargin = isLandscape ? 38.0 : 32.0;
        CGFloat centerX = w - rightMargin - (pillWidth / 2.0);
        CGFloat topY = isLandscape ? 2.0 : 6.0;
        gContainer.frame = CGRectMake(centerX - pillWidth / 2.0, topY, pillWidth, pillHeight);
    }

    if (gBackdrop) gBackdrop.frame = gContainer.bounds;
    if (gTextLayer) gTextLayer.frame = gContainer.bounds;
}

@interface StatusBatteryTempHandler : NSObject
+ (void)handleLongPress:(UILongPressGestureRecognizer *)gr;
@end

@implementation StatusBatteryTempHandler
+ (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (!gWindow || !gContainer) return;
    CGPoint pt = [gr locationInView:gWindow];
    CGRect bounds = gWindow.bounds;
    CGFloat w = CGRectGetWidth(bounds);
    CGFloat h = CGRectGetHeight(bounds);
    BOOL isLandscape = (w > h);

    if (gr.state == UIGestureRecognizerStateBegan) {
        gDragStartPoint = pt;
        gDragStartCenter = gContainer.center;
        gContainer.layer.borderColor = [UIColor systemGreenColor].CGColor;
        gContainer.layer.borderWidth = 1.0;
        gContainer.layer.cornerRadius = 4.0;
        UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [fb impactOccurred];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGFloat nx = gDragStartCenter.x + (pt.x - gDragStartPoint.x);
        CGFloat ny = gDragStartCenter.y + (pt.y - gDragStartPoint.y);
        CGFloat hw = gContainer.bounds.size.width / 2.0;
        CGFloat hh = gContainer.bounds.size.height / 2.0;
        nx = fmax(hw, fmin(w - hw, nx));
        ny = fmax(hh, fmin(h - hh, ny));
        gContainer.center = CGPointMake(nx, ny);
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        gContainer.layer.borderWidth = 0.0;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:gContainer.center.x forKey:(isLandscape ? @"SBT_LandX" : @"SBT_PortX")];
        [ud setDouble:gContainer.center.y forKey:(isLandscape ? @"SBT_LandY" : @"SBT_PortY")];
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
        if (!gTextLayer || (gLastText && [gLastText isEqualToString:text])) return;
        gLastText = text;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        gTextLayer.string = text;
        [CATransaction commit];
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

    gContainer = [[UIView alloc] initWithFrame:CGRectZero];
    gContainer.backgroundColor = [UIColor clearColor];
    gContainer.userInteractionEnabled = YES;
    gContainer.alpha = 0.85;

    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    Class filterCls = NSClassFromString(@"CAFilter");

    gTextLayer = [CATextLayer layer];
    gTextLayer.contentsScale = UIScreen.mainScreen.scale;
    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightSemibold];
    gTextLayer.font = (__bridge CFTypeRef)font;
    gTextLayer.fontSize = 9.0;
    gTextLayer.alignmentMode = kCAAlignmentCenter;
    gTextLayer.truncationMode = kCATruncationEnd;
    gLastText = @"--mA --°C";
    gTextLayer.string = gLastText;

    if (backdropCls && filterCls) {
        gBackdrop = [backdropCls layer];
        gBackdrop.scale = 0.1;

        id saturate = [filterCls filterWithName:@"colorSaturate"];
        [saturate setValue:@(0.0) forKey:@"inputAmount"];

        id bright = [filterCls filterWithName:@"colorBrightness"];
        [bright setValue:@(-0.08) forKey:@"inputAmount"];

        id c1 = [filterCls filterWithName:@"colorContrast"];
        [c1 setValue:@(4.0) forKey:@"inputAmount"];

        id c2 = [filterCls filterWithName:@"colorContrast"];
        [c2 setValue:@(4.0) forKey:@"inputAmount"];

        id invert = [filterCls filterWithName:@"colorInvert"];

        gBackdrop.filters = @[saturate, bright, c1, c2, invert];
        gTextLayer.foregroundColor = [UIColor blackColor].CGColor;
        gBackdrop.mask = gTextLayer;
        [gContainer.layer addSublayer:gBackdrop];
    } else {
        gTextLayer.foregroundColor = [UIColor whiteColor].CGColor;
        [gContainer.layer addSublayer:gTextLayer];
    }

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
        initWithTarget:[StatusBatteryTempHandler class]
                action:@selector(handleLongPress:)];
    lp.minimumPressDuration = 0.4;
    lp.allowableMovement = 15.0;
    [gContainer addGestureRecognizer:lp];

    [vc.view addSubview:gContainer];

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
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 1 * NSEC_PER_SEC, (uint64_t)(0.2 * NSEC_PER_SEC));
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
