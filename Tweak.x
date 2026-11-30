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
static BOOL gScreenBlanked = NO;
static NSDictionary *gTextAttrs = nil;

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

    CGFloat pillWidth = 116.0;
    CGFloat pillHeight = 14.0;
    CGFloat rightMargin = isLandscape ? 34.0 : 24.0;
    CGFloat centerX = w - rightMargin - (pillWidth / 2.0);
    CGFloat topY = isLandscape ? 1.0 : 4.0;

    gLabel.frame = CGRectMake(centerX - pillWidth / 2.0, topY, pillWidth, pillHeight);
}

static void setStyledText(NSString *text) {
    if (!gLabel || !text) return;
    gLabel.attributedText = [[NSAttributedString alloc] initWithString:text attributes:gTextAttrs];
}

static void refreshData(void) {
    if (gScreenBlanked) return;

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
        if (!gLabel) return;
        setStyledText(text);
    });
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

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor clearColor];
    vc.view.userInteractionEnabled = NO;
    gWindow.rootViewController = vc;

    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightBold];
    gTextAttrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSStrokeColorAttributeName: [UIColor blackColor],
        NSStrokeWidthAttributeName: @(-1.2),
    };

    gLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    gLabel.textAlignment = NSTextAlignmentCenter;
    gLabel.adjustsFontSizeToFitWidth = YES;
    gLabel.minimumScaleFactor = 0.7;
    setStyledText(@"--mA --°C");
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

    int token = 0;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &token, dispatch_get_main_queue(), ^(int tk) {
        uint64_t state = 0;
        notify_get_state(tk, &state);
        gScreenBlanked = (state != 0);
        if (gWindow) gWindow.hidden = gScreenBlanked;
        if (!gScreenBlanked) refreshData();
    });

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 3 * NSEC_PER_SEC, (uint64_t)(0.5 * NSEC_PER_SEC));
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
