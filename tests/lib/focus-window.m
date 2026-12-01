/* Native focus control for the Wine activation regressions. */
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    @autoreleasepool
    {
        if (argc != 2) return 2;
        if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess() || !CGPreflightScreenCaptureAccess())
        {
            fprintf(stderr, "Focus tests require Accessibility and Screen Recording access for the host terminal.\n");
            return 2;
        }
        NSString *title = [NSString stringWithUTF8String:argv[1]];
        if ([title isEqualToString:@"--check"]) return 0;
        if ([title isEqualToString:@"--away"])
        {
            NSRunningApplication *finder = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"].firstObject;
            if (!finder || ![finder activateWithOptions:0]) return 2;
            for (int i = 0; i < 50; ++i)
            {
                if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == finder.processIdentifier)
                    return 0;
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
            }
            return 2;
        }

        /* Wine may fork during prefix initialization; its launcher PID need not
         * own the window. Resolve the actual owner by the probe's exact title. */
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly,
                                                                      kCGNullWindowID));
        for (NSDictionary *info in windows)
        {
            if (![info[(id)kCGWindowName] isEqualToString:title]) continue;
            pid_t pid = [info[(id)kCGWindowOwnerPID] intValue];
            AXUIElementRef app = AXUIElementCreateApplication(pid);
            AXUIElementSetMessagingTimeout(app, 3);
            CFArrayRef list = NULL;
            AXError error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&list);
            if (error || !list) { CFRelease(app); return 2; }
            for (CFIndex i = 0; i < CFArrayGetCount(list); ++i)
            {
                AXUIElementRef window = (AXUIElementRef)CFArrayGetValueAtIndex(list, i);
                CFStringRef candidate = NULL;
                AXUIElementCopyAttributeValue(window, kAXTitleAttribute, (CFTypeRef *)&candidate);
                BOOL match = candidate && [(__bridge NSString *)candidate isEqualToString:title];
                if (candidate) CFRelease(candidate);
                if (!match) continue;
                CGPoint point = {120, 100};
                AXValueRef position = AXValueCreate(kAXValueCGPointType, &point);
                AXUIElementSetAttributeValue(window, kAXPositionAttribute, position);
                CFRelease(position);
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
                AXUIElementPerformAction(window, kAXRaiseAction);
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.3, false);
                position = NULL;
                error = AXUIElementCopyAttributeValue(window, kAXPositionAttribute, (CFTypeRef *)&position);
                BOOL located = !error && position && AXValueGetValue(position, kAXValueCGPointType, &point);
                if (position) CFRelease(position);
                CFRelease(list);
                CFRelease(app);
                if (!located) return 2;
                /* A real title-bar click also gives Wine's window the foreground;
                 * merely activating the native application does not guarantee it. */
                point.x += 160;
                point.y += 12;
                CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
                CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
                if (!down || !up)
                {
                    if (down) CFRelease(down);
                    if (up) CFRelease(up);
                    return 2;
                }
                CGEventPost(kCGHIDEventTap, down);
                usleep(80000);
                CGEventPost(kCGHIDEventTap, up);
                CFRelease(down);
                CFRelease(up);
                return 0;
            }
            CFRelease(list);
            CFRelease(app);
        }
        fprintf(stderr, "Probe window not found: %s\n", argv[1]);
        return 2;
    }
}
