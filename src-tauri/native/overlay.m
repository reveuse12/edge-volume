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
// Returns 0 when the request was queued, -1 when the system popup is unavailable.
int edge_show_system_hud(int image, float level, unsigned int fade_ms) {
    id manager = osd_manager();
    if (!manager) return -1;
    unsigned int filled = (unsigned int)lroundf(fminf(1, fmaxf(0, isfinite(level) ? level : 0)) * 64);
    dispatch_async(dispatch_get_main_queue(), ^{
        typedef void (*Show)(id, SEL, long long, CGDirectDisplayID, unsigned int, unsigned int,
                             unsigned int, unsigned int, BOOL);
        SEL show = @selector(showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:);
        ((Show)[manager methodForSelector:show])(manager, show, image, pointer_display(), 0x1f4,
                                                 fade_ms, filled, 64, NO);
    });
    return 0;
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
