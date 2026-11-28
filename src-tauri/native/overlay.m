#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>

#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>

// The system volume/brightness popup is drawn by macOS's own OSD service, the
// same one the keyboard volume keys use. OSDManager is private API: every
// lookup is checked at runtime and a missing service just skips the popup.
static id osd_manager(void) {
    static id manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_LAZY)) return;
        Class cls = NSClassFromString(@"OSDManager");
        SEL show = @selector(showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:);
        if (![cls respondsToSelector:@selector(sharedManager)]) return;
        id shared = [cls performSelector:@selector(sharedManager)];
        if ([shared respondsToSelector:show]) manager = [shared retain];
    });
    return manager;
}
// Display under the pointer, matching where the user is looking.
static CGDirectDisplayID pointer_display(void) {
    CGDirectDisplayID display = CGMainDisplayID();
    CGEventRef event = CGEventCreate(NULL);
    if (event) {
        uint32_t count = 0;
        CGDirectDisplayID found = 0;
        if (CGGetDisplaysWithPoint(CGEventGetLocation(event), 1, &found, &count) == kCGErrorSuccess && count)
            display = found;
        CFRelease(event);
    }
    return display;
}
// image: OSD graphic id (1 brightness, 3 speaker, 4 muted speaker).
// level: 0...1, shown with 64 steps (quarter chiclets, as Shift+Option keys do).
// display: 0 for the display under the pointer.
// Returns 0 when the request was queued, -1 when the system popup is unavailable.
int edge_show_system_hud(int image, float level, unsigned int fade_ms, unsigned int display) {
    id manager = osd_manager();
    if (!manager) return -1;
    CGDirectDisplayID target = display ? display : pointer_display();
    unsigned int filled = (unsigned int)lroundf(fminf(1, fmaxf(0, isfinite(level) ? level : 0)) * 64);
    dispatch_async(dispatch_get_main_queue(), ^{
        typedef void (*Show)(id, SEL, long long, CGDirectDisplayID, unsigned int, unsigned int,
                             unsigned int, unsigned int, BOOL);
        SEL show = @selector(showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:);
        ((Show)[manager methodForSelector:show])(manager, show, image, target, 0x1f4,
                                                 fade_ms, filled, 64, NO);
    });
    return 0;
}

// Display brightness through DisplayServices (private), the API the brightness
// keys use. Works for the built-in display and Apple displays that support it.
static int (*get_brightness)(CGDirectDisplayID, float *);
static int (*set_brightness)(CGDirectDisplayID, float);
static bool (*can_change_brightness)(CGDirectDisplayID);
static bool brightness_api(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        if (!lib) return;
        get_brightness = dlsym(lib, "DisplayServicesGetBrightness");
        set_brightness = dlsym(lib, "DisplayServicesSetBrightness");
        can_change_brightness = dlsym(lib, "DisplayServicesCanChangeBrightness");
    });
    return get_brightness && set_brightness && can_change_brightness;
}
// Prefer the display under the pointer, then the built-in display.
static CGDirectDisplayID brightness_display(void) {
    CGDirectDisplayID pointer = pointer_display();
    if (can_change_brightness(pointer)) return pointer;
    CGDirectDisplayID displays[16]; uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess)
        for (uint32_t i = 0; i < count; i++)
            if (CGDisplayIsBuiltin(displays[i]) && can_change_brightness(displays[i])) return displays[i];
    return 0;
}
// Reads the brightness of the display a gesture would adjust. Returns 0 on success.
int edge_brightness(float *value, unsigned int *display) {
    if (!brightness_api()) return -1;
    CGDirectDisplayID d = brightness_display();
    *display = d;
    if (!d) return -2;
    int code = get_brightness(d, value);
    return code ? code : (isfinite(*value) ? 0 : -5);
}
// *display == 0 picks a display and writes it back so a whole swipe stays on one
// display; a non-zero *display that can no longer change brightness fails.
int edge_adjust_brightness(float delta, unsigned int *display, float *before, float *after) {
    if (!brightness_api()) return -1;
    if (!isfinite(delta)) return -5;
    CGDirectDisplayID d = *display ? *display : brightness_display();
    if (!d || !can_change_brightness(d)) return -2;
    *display = d;
    int code = get_brightness(d, before);
    if (code) return code;
    if (!isfinite(*before)) return -5;
    code = set_brightness(d, fminf(1, fmaxf(0, *before + delta)));
    if (code) return code;
    return get_brightness(d, after);
}
// Fallback when the trackpad actuator is unavailable. Runs on the main thread.
void edge_haptic_system(int strong) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSHapticFeedbackManager defaultPerformer]
            performFeedbackPattern:strong ? NSHapticFeedbackPatternLevelChange : NSHapticFeedbackPatternAlignment
                  performanceTime:NSHapticFeedbackPerformanceTimeNow];
    });
}

// Lifecycle notifications are delivered on the AppKit main queue. Modifier
// checks read only current Option state; no keyboard event history is captured.
static NSMutableArray *watchers;
static IONotificationPortRef device_notifications;
static io_iterator_t added_devices, removed_devices;
static void (*system_callback)(int,const char*,const char*);
static void drain_devices(io_iterator_t iterator) {
    io_object_t device;
    while((device=IOIteratorNext(iterator))) IOObjectRelease(device);
}
static void device_changed(void *context,io_iterator_t iterator) {
    (void)context;drain_devices(iterator);
    if(system_callback) system_callback(3,NULL,NULL);
}
void edge_watch_system(void (*callback)(int,const char*,const char*)) {
    system_callback=callback;
    device_notifications=IONotificationPortCreate(kIOMainPortDefault);
    if(device_notifications) {
        CFRunLoopSourceRef source=IONotificationPortGetRunLoopSource(device_notifications);
        if(source) CFRunLoopAddSource(CFRunLoopGetMain(),source,kCFRunLoopCommonModes);
        if(IOServiceAddMatchingNotification(device_notifications,kIOFirstMatchNotification,
            IOServiceMatching("AppleMultitouchDevice"),device_changed,NULL,&added_devices)==KERN_SUCCESS)
            drain_devices(added_devices); // Initial enumeration only arms notifications.
        if(IOServiceAddMatchingNotification(device_notifications,kIOTerminatedNotification,
            IOServiceMatching("AppleMultitouchDevice"),device_changed,NULL,&removed_devices)==KERN_SUCCESS)
            drain_devices(removed_devices);
    }
    watchers=[[NSMutableArray alloc] init];
    NSNotificationCenter *center=[[NSWorkspace sharedWorkspace] notificationCenter];
    for(NSString *notification in @[NSWorkspaceWillSleepNotification,NSWorkspaceSessionDidResignActiveNotification])
        [watchers addObject:[center addObserverForName:notification object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) { (void)note;callback(0,NULL,NULL); }]];
    for(NSString *notification in @[NSWorkspaceDidWakeNotification,NSWorkspaceSessionDidBecomeActiveNotification])
        [watchers addObject:[center addObserverForName:notification object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) { (void)note;callback(1,NULL,NULL); }]];
    [watchers addObject:[center addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            NSRunningApplication *app=note.userInfo[NSWorkspaceApplicationKey];
            callback(2,app.bundleIdentifier.UTF8String,app.localizedName.UTF8String);
        }]];
    NSRunningApplication *app=[NSWorkspace sharedWorkspace].frontmostApplication;
    callback(2,app.bundleIdentifier.UTF8String,app.localizedName.UTF8String);
}
char *edge_running_apps(void) {
    NSMutableArray *apps=[NSMutableArray array];
    for(NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications)
        if(app.activationPolicy==NSApplicationActivationPolicyRegular && app.bundleIdentifier
            && ![app.bundleIdentifier isEqualToString:@"com.edgevolume.app"])
            [apps addObject:@{@"id":app.bundleIdentifier,@"name":app.localizedName?:app.bundleIdentifier}];
    NSData *data=[NSJSONSerialization dataWithJSONObject:apps options:0 error:nil];
    return strdup([[[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] UTF8String]);
}
void edge_free_string(char *value) { free(value); }
