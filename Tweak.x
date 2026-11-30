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

@interface StatusBatteryTempWindow : UIWindow
@end

@implementation StatusBatteryTempWindow
- (BOOL)_canAffectStatusBarAppearance {
    return NO;
}
@end

static StatusBatteryTempWindow *gWindow = nil;
static UILabel *gLabel = nil;
static dispatch_source_t gTimer = nil;
static BOOL gTimerSuspended = NO;
static BOOL gScreenBlanked = NO;
static BOOL gDeviceLocked = NO;
static NSString *gLastText = nil;

static void applyAdaptiveColor(UITraitCollection *traits) {
    if (!gLabel) return;
    UIUserInterfaceStyle style = traits ? traits.userInterfaceStyle : UIScreen.mainScreen.traitCollection.userInterfaceStyle;
    if (style == UIUserInterfaceStyleDark) {
        gLabel.textColor = [UIColor whiteColor];
        gLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.75].CGColor;
    } else {
        gLabel.textColor = [UIColor colorWithWhite:0.08 alpha:0.92];
        gLabel.layer.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.7].CGColor;
    }
    gLabel.layer.shadowOffset = CGSizeMake(0, 0.5);
    gLabel.layer.shadowOpacity = 0.8;
    gLabel.layer.shadowRadius = 1.0;
}

@interface StatusBatteryTempVC : UIViewController
@end

@implementation StatusBatteryTempVC
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (self.traitCollection.userInterfaceStyle != previousTraitCollection.userInterfaceStyle) {
        applyAdaptiveColor(self.traitCollection);
    }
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

    CGFloat pillWidth = 104.0;
    CGFloat pillHeight = 13.0;
    CGFloat rightMargin = isLandscape ? 34.0 : 24.0;
    CGFloat centerX = w - rightMargin - (pillWidth / 2.0);
    CGFloat topY = isLandscape ? 1.0 : 4.0;

    gLabel.frame = CGRectMake(centerX - pillWidth / 2.0, topY, pillWidth, pillHeight);
}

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
    gWindow.userInteractionEnabled = NO;
    gWindow.hidden = NO;

    StatusBatteryTempVC *vc = [[StatusBatteryTempVC alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.view.userInteractionEnabled = NO;
    gWindow.rootViewController = vc;

    gLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    gLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightSemibold];
    gLabel.textAlignment = NSTextAlignmentCenter;
    gLabel.adjustsFontSizeToFitWidth = YES;
    gLabel.minimumScaleFactor = 0.7;
    gLastText = @"--mA --°C";
    gLabel.text = gLastText;
    applyAdaptiveColor(vc.traitCollection);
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
