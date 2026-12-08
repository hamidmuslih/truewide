// edidfix: runtime EDID override for external displays on Apple Silicon Macs.
//
// Commands:
//   edidfix list                 show external displays and their EDID vendor/product
//   edidfix dump <out.bin>       save the current EDID of the display matching --match (or the only external one)
//   edidfix apply <edid.bin>     inject <edid.bin> into every external display with the same vendor/product
//   edidfix reset <edid.bin>     clear the override on displays matching <edid.bin>'s vendor/product
//   edidfix watch <edid.bin>     stay running and re-apply after login, wake, and reconnects (used by the LaunchAgent)
//
// The override lives in the display controller (DCP) only. Nothing is written to the monitor,
// and a reboot or cable unplug clears it. Uses private IOKit symbols, resolved at runtime:
// IOAVServiceCreateWithService, IOAVServiceCopyEDID, IOAVServiceSetVirtualEDIDMode.
// Approach from danii1/force-edid and kdotc2/mac-edid-override.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>

typedef CFTypeRef IOAVServiceRef;
typedef IOAVServiceRef (*CreateFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*CopyEDIDFn)(IOAVServiceRef, CFDataRef *);
typedef IOReturn (*SetVEDIDFn)(IOAVServiceRef, uint32_t, CFDataRef);

static CreateFn gCreate;
static CopyEDIDFn gCopyEDID;
static SetVEDIDFn gSetVEDID;

static void logf_(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logf_(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *ts = [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                  dateStyle:NSDateFormatterNoStyle
                                                  timeStyle:NSDateFormatterMediumStyle];
    printf("[%s] %s\n", ts.UTF8String, s.UTF8String);
    fflush(stdout);
}

static BOOL loadPrivateAPI(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!iokit) return NO;
    gCreate = (CreateFn)dlsym(iokit, "IOAVServiceCreateWithService");
    gCopyEDID = (CopyEDIDFn)dlsym(iokit, "IOAVServiceCopyEDID");
    gSetVEDID = (SetVEDIDFn)dlsym(iokit, "IOAVServiceSetVirtualEDIDMode");
    return gCreate && gCopyEDID && gSetVEDID;
}

static NSString *idOf(NSData *edid) {
    if (edid.length < 12) return @"????:????";
    const uint8_t *b = edid.bytes;
    return [NSString stringWithFormat:@"%02x%02x:%02x%02x", b[8], b[9], b[10], b[11]];
}

static NSString *nameOf(NSData *edid) {
    const uint8_t *b = edid.bytes;
    for (int p = 54; p + 18 <= 126 && (NSUInteger)p + 18 <= edid.length; p += 18) {
        if (b[p] == 0 && b[p + 1] == 0 && b[p + 3] == 0xFC) {
            NSString *n = [[NSString alloc] initWithBytes:b + p + 5 length:13 encoding:NSASCIIStringEncoding];
            return [n stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    return @"(unnamed)";
}

static NSData *loadEDIDFile(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) { fprintf(stderr, "cannot read %s\n", path.UTF8String); return nil; }
    const uint8_t *b = d.bytes;
    static const uint8_t header[8] = {0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0};
    if (d.length < 128 || d.length % 128 || memcmp(b, header, 8) != 0) {
        fprintf(stderr, "%s is not an EDID file\n", path.UTF8String); return nil;
    }
    for (NSUInteger s = 0; s < d.length; s += 128) {
        uint8_t sum = 0;
        for (int i = 0; i < 128; i++) sum += b[s + i];
        if (sum) { fprintf(stderr, "%s: bad checksum in block %lu\n", path.UTF8String, (unsigned long)(s / 128)); return nil; }
    }
    return d;
}

// Calls body(service, currentEDID) for each external display. Return NO from body to stop.
static int forEachExternal(BOOL (^body)(IOAVServiceRef av, NSData *current)) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) != KERN_SUCCESS) return 0;
    int count = 0;
    io_service_t s;
    BOOL go = YES;
    while (go && (s = IOIteratorNext(it))) {
        CFTypeRef loc = IORegistryEntryCreateCFProperty(s, CFSTR("Location"), kCFAllocatorDefault, 0);
        BOOL external = loc && CFEqual(loc, CFSTR("External"));
        if (loc) CFRelease(loc);
        IOAVServiceRef av = external ? gCreate(kCFAllocatorDefault, s) : NULL;
        IOObjectRelease(s);
        if (!av) continue;
        CFDataRef cur = NULL;
        if (gCopyEDID(av, &cur) == kIOReturnSuccess && cur) {
            count++;
            go = body(av, (__bridge_transfer NSData *)cur);
        }
        CFRelease(av);
    }
    IOObjectRelease(it);
    return count;
}

// Returns number of displays changed; *matched gets the number that match the target vendor/product.
static int applyOnce(NSData *edid, int *matched) {
    NSString *want = idOf(edid);
    __block int changed = 0, seen = 0;
    forEachExternal(^BOOL(IOAVServiceRef av, NSData *cur) {
        if (![idOf(cur) isEqualToString:want]) return YES;
        seen++;
        if ([cur isEqualToData:edid]) return YES;  // override already active
        gSetVEDID(av, 0, NULL);
        usleep(500000);
        IOReturn r = gSetVEDID(av, 1, (__bridge CFDataRef)edid);
        logf_(@"%@ %@: apply %s (0x%x)", nameOf(cur), want, r == kIOReturnSuccess ? "ok" : "FAILED", r);
        if (r == kIOReturnSuccess) changed++;
        return YES;
    });
    if (matched) *matched = seen;
    return changed;
}

static NSData *gWatchEDID;
static dispatch_source_t gDebounce;

static void scheduleApply(double delay) {
    if (gDebounce) dispatch_source_cancel(gDebounce);
    gDebounce = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gDebounce, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(gDebounce, ^{ applyOnce(gWatchEDID, NULL); });
    dispatch_resume(gDebounce);
}

static void reconfigCallback(CGDirectDisplayID d, CGDisplayChangeSummaryFlags flags, void *ctx) {
    if (flags & (kCGDisplayAddFlag | kCGDisplayEnabledFlag | kCGDisplaySetModeFlag)) scheduleApply(2.0);
}

static int usage(void) {
    fprintf(stderr,
        "usage: edidfix list\n"
        "       edidfix dump <out.bin> [vendor:product]\n"
        "       edidfix apply <edid.bin>\n"
        "       edidfix reset <edid.bin>\n"
        "       edidfix watch <edid.bin>\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) return usage();
        if (!loadPrivateAPI()) { fprintf(stderr, "private IOAVService API not available (Apple Silicon only)\n"); return 1; }
        NSString *cmd = @(argv[1]);

        if ([cmd isEqualToString:@"list"]) {
            int n = forEachExternal(^BOOL(IOAVServiceRef av, NSData *cur) {
                printf("%s  %-14s  %lu-byte EDID\n", idOf(cur).UTF8String, nameOf(cur).UTF8String, (unsigned long)cur.length);
                return YES;
            });
            if (!n) printf("no external displays found\n");
            return 0;
        }

        if ([cmd isEqualToString:@"dump"]) {
            if (argc < 3) return usage();
            NSString *want = argc > 3 ? [@(argv[3]) lowercaseString] : nil;
            __block NSData *found = nil; __block int candidates = 0;
            forEachExternal(^BOOL(IOAVServiceRef av, NSData *cur) {
                if (want && ![idOf(cur) isEqualToString:want]) return YES;
                candidates++; found = cur; return YES;
            });
            if (candidates != 1) { fprintf(stderr, "found %d matching displays; pass vendor:product (see `edidfix list`)\n", candidates); return 1; }
            [found writeToFile:@(argv[2]) atomically:YES];
            printf("saved %lu bytes from %s (%s)\n", (unsigned long)found.length, nameOf(found).UTF8String, idOf(found).UTF8String);
            return 0;
        }

        if (argc < 3) return usage();
        NSData *edid = loadEDIDFile(@(argv[2]));
        if (!edid) return 2;

        if ([cmd isEqualToString:@"apply"]) {
            int matched = 0;
            int changed = applyOnce(edid, &matched);
            if (!matched) { fprintf(stderr, "no connected display matches %s\n", idOf(edid).UTF8String); return 1; }
            if (!changed) printf("override already active on %d display(s)\n", matched);
            return 0;
        }

        if ([cmd isEqualToString:@"reset"]) {
            NSString *want = idOf(edid);
            __block int n = 0;
            forEachExternal(^BOOL(IOAVServiceRef av, NSData *cur) {
                if (![idOf(cur) isEqualToString:want]) return YES;
                IOReturn r = gSetVEDID(av, 0, NULL);
                printf("%s %s: reset %s\n", nameOf(cur).UTF8String, want.UTF8String, r == kIOReturnSuccess ? "ok" : "FAILED");
                n++; return YES;
            });
            if (!n) { fprintf(stderr, "no connected display matches %s\n", want.UTF8String); return 1; }
            return 0;
        }

        if ([cmd isEqualToString:@"watch"]) {
            gWatchEDID = edid;
            logf_(@"watching for %@ (%@)", nameOf(edid), idOf(edid));
            applyOnce(edid, NULL);
            CGDisplayRegisterReconfigurationCallback(reconfigCallback, NULL);
            NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
            for (NSString *name in @[NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification]) {
                [nc addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) { scheduleApply(3.0); }];
            }
            // Fallback poll: cheap EDID read, re-applies only if the override was lost.
            dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(poll, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), 10 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
            dispatch_source_set_event_handler(poll, ^{ applyOnce(gWatchEDID, NULL); });
            dispatch_resume(poll);
            [[NSRunLoop mainRunLoop] run];
            return 0;
        }
        return usage();
    }
}
