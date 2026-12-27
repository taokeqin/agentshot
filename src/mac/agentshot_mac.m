// Objective-C bridge for agentshot.
//
// A narrow C ABI over AppKit, CoreGraphics, CoreText, ImageIO and ScreenCaptureKit. The Blood side
// owns CLI parsing, annotation lists, JSON output and exit codes; this file captures images,
// draws annotations in image pixels and delivers PNG data to a file and/or the clipboard.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <limits.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

enum {
    SHOT_OK = 0,
    SHOT_ERR_PERMISSION = 1,
    SHOT_ERR_NOT_FOUND = 2,
    SHOT_ERR_CAPTURE = 3,
    SHOT_ERR_INVALID_ARG = 4,
    SHOT_ERR_INTERNAL = 5,
};

enum {
    SHOT_FLAG_CLIPBOARD = 1u << 0,
    SHOT_FLAG_CURSOR = 1u << 1,
};

typedef struct {
    char os_version[64];
    char arch[16];
    char executable[1024];
    char bundle_id[256];
    int32_t bundled;
} shot_info;

typedef struct {
    uint32_t id;
    int32_t is_main;
    double x;
    double y;
    double width;
    double height;
    uint32_t pixel_width;
    uint32_t pixel_height;
    double scale;
    int32_t rotation;
    char name[128];
} shot_display;

typedef struct {
    uint32_t id;
    int32_t pid;
    int32_t layer;
    int32_t on_screen;
    double x;
    double y;
    double width;
    double height;
    double alpha;
    char app[256];
    char title[512];
} shot_window;

typedef struct {
    int32_t width;
    int32_t height;
    double scale;
    char path[1024];
    int32_t clipboard;
    int32_t saved;
} shot_capture;

typedef struct {
    int32_t width;
    int32_t height;
    char path[1024];
} shot_open_info;

typedef struct shot_image {
    CGImageRef source;
    CGContextRef ctx;
    size_t width;
    size_t height;
    double scale;
} shot_image;

static int32_t shot_status = SHOT_OK;
static char shot_message[1024] = "";

static int32_t shot_fail(int32_t status, NSString *message) {
    shot_status = status;
    const char *utf8 = message.UTF8String;
    snprintf(shot_message, sizeof(shot_message), "%s", utf8 != NULL ? utf8 : "");
    return status;
}

const char *shot_last_error(void) { return shot_message; }

int32_t shot_last_status(void) { return shot_status; }

static void shot_clear(void) {
    shot_status = SHOT_OK;
    shot_message[0] = '\0';
}

// Copies a UTF-8 string without splitting a code point. Truncation is silent; callers only read
// these buffers as display metadata.
static void shot_copy(char *dst, size_t cap, NSString *text) {
    if (cap == 0) {
        return;
    }
    const char *utf8 = text.UTF8String;
    if (utf8 == NULL) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(utf8);
    if (n >= cap) {
        n = cap - 1;
        while (n > 0 && (((unsigned char)utf8[n] & 0xC0u) == 0x80u)) {
            n--;
        }
    }
    memcpy(dst, utf8, n);
    dst[n] = '\0';
}

int32_t shot_screen_capture_permission(void) {
    return CGPreflightScreenCaptureAccess() ? 1 : 0;
}

int32_t shot_request_screen_capture(void) {
    BOOL requested = CGRequestScreenCaptureAccess();
    return (requested || CGPreflightScreenCaptureAccess()) ? 1 : 0;
}

int32_t shot_info_get(shot_info *out) {
    if (out == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"info output is null");
    }
    shot_clear();
    memset(out, 0, sizeof(*out));

    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    snprintf(out->os_version, sizeof(out->os_version), "%ld.%ld.%ld",
             (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion);

#if defined(__arm64__)
    snprintf(out->arch, sizeof(out->arch), "arm64");
#elif defined(__x86_64__)
    snprintf(out->arch, sizeof(out->arch), "x86_64");
#else
    snprintf(out->arch, sizeof(out->arch), "unknown");
#endif

    char raw[PATH_MAX];
    uint32_t raw_size = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &raw_size) == 0 && raw[0] != '\0') {
        char resolved[PATH_MAX];
        if (realpath(raw, resolved) != NULL) {
            shot_copy(out->executable, sizeof(out->executable), [NSString stringWithUTF8String:resolved]);
        } else {
            shot_copy(out->executable, sizeof(out->executable), [NSString stringWithUTF8String:raw]);
        }
    }

    NSString *bundle_id = [[NSBundle mainBundle] bundleIdentifier];
    if (bundle_id != nil) {
        shot_copy(out->bundle_id, sizeof(out->bundle_id), bundle_id);
    }
    out->bundled = strstr(out->executable, ".app/Contents/MacOS/") != NULL ? 1 : 0;
    return SHOT_OK;
}

static int32_t shot_active_displays(CGDirectDisplayID *ids, uint32_t cap, uint32_t *count) {
    CGError err = CGGetActiveDisplayList(cap, ids, count);
    if (err != kCGErrorSuccess) {
        return shot_fail(SHOT_ERR_INTERNAL,
                         [NSString stringWithFormat:@"CGGetActiveDisplayList failed (%d)", (int)err]);
    }
    return SHOT_OK;
}

int64_t shot_displays_count(void) {
    shot_clear();
    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    if (shot_active_displays(ids, 64, &count) != SHOT_OK) {
        return -1;
    }
    return (int64_t)count;
}

int32_t shot_display_at(int64_t index, shot_display *out) {
    if (out == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"display output is null");
    }
    shot_clear();
    memset(out, 0, sizeof(*out));

    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    if (shot_active_displays(ids, 64, &count) != SHOT_OK) {
        return shot_status;
    }
    if (index < 0 || (uint64_t)index >= (uint64_t)count) {
        return shot_fail(SHOT_ERR_NOT_FOUND, @"display index out of range");
    }
    CGDirectDisplayID display_id = ids[index];

    CGRect bounds = CGDisplayBounds(display_id);
    size_t pixel_width = (size_t)CGDisplayPixelsWide(display_id);
    size_t pixel_height = (size_t)CGDisplayPixelsHigh(display_id);
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display_id);
    if (mode != NULL) {
        pixel_width = CGDisplayModeGetPixelWidth(mode);
        pixel_height = CGDisplayModeGetPixelHeight(mode);
        CFRelease(mode);
    }

    NSString *name = @"";
    for (NSScreen *screen in [NSScreen screens]) {
        NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
        if (number != nil && number.unsignedIntValue == display_id) {
            name = screen.localizedName ?: @"";
            break;
        }
    }

    out->id = (uint32_t)display_id;
    out->is_main = CGDisplayIsMain(display_id) ? 1 : 0;
    out->x = (double)bounds.origin.x;
    out->y = (double)bounds.origin.y;
    out->width = (double)bounds.size.width;
    out->height = (double)bounds.size.height;
    out->pixel_width = (uint32_t)pixel_width;
    out->pixel_height = (uint32_t)pixel_height;
    out->scale = bounds.size.width > 0.0 ? (double)pixel_width / (double)bounds.size.width : 1.0;
    out->rotation = (int32_t)llround((double)CGDisplayRotation(display_id));
    shot_copy(out->name, sizeof(out->name), name);
    return SHOT_OK;
}

static NSArray<NSDictionary *> *shot_window_snapshot = nil;

int64_t shot_windows_count(void) {
    shot_clear();
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    if (list == nil) {
        shot_window_snapshot = nil;
        shot_fail(SHOT_ERR_INTERNAL, @"CGWindowListCopyWindowInfo returned no window list");
        return -1;
    }
    shot_window_snapshot = (NSArray<NSDictionary *> *)list;
    return (int64_t)shot_window_snapshot.count;
}

int32_t shot_window_at(int64_t index, shot_window *out) {
    if (out == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"window output is null");
    }
    shot_clear();
    memset(out, 0, sizeof(*out));
    if (shot_window_snapshot == nil) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"window list was not loaded");
    }
    if (index < 0 || (uint64_t)index >= (uint64_t)shot_window_snapshot.count) {
        return shot_fail(SHOT_ERR_NOT_FOUND, @"window index out of range");
    }

    NSDictionary *info = shot_window_snapshot[(NSUInteger)index];
    out->id = [info[(id)kCGWindowNumber] unsignedIntValue];
    out->pid = [info[(id)kCGWindowOwnerPID] intValue];
    out->layer = [info[(id)kCGWindowLayer] intValue];
    out->on_screen = [info[(id)kCGWindowIsOnscreen] boolValue] ? 1 : 0;
    out->alpha = [info[(id)kCGWindowAlpha] doubleValue];

    CGRect bounds = CGRectZero;
    NSDictionary *bounds_dict = info[(id)kCGWindowBounds];
    if ([bounds_dict isKindOfClass:NSDictionary.class]) {
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds_dict, &bounds);
    }
    out->x = (double)bounds.origin.x;
    out->y = (double)bounds.origin.y;
    out->width = (double)bounds.size.width;
    out->height = (double)bounds.size.height;

    NSString *app = info[(id)kCGWindowOwnerName];
    if (![app isKindOfClass:NSString.class]) {
        app = @"";
    }
    NSString *title = info[(id)kCGWindowName];
    if (![title isKindOfClass:NSString.class]) {
        title = @"";
    }
    shot_copy(out->app, sizeof(out->app), app);
    shot_copy(out->title, sizeof(out->title), title);
    return SHOT_OK;
}

static int32_t shot_map_sc_error(NSError *error, NSString *what) {
    if (!CGPreflightScreenCaptureAccess()) {
        return shot_fail(SHOT_ERR_PERMISSION,
                         @"Screen Recording permission is not granted. Enable it for the host app "
                         @"(Terminal or agentshot) in System Settings > Privacy & Security > "
                         @"Screen Recording, then retry.");
    }
    if (error != nil && [error.domain isEqualToString:SCStreamErrorDomain]) {
        if (error.code == SCStreamErrorUserDeclined) {
            return shot_fail(SHOT_ERR_PERMISSION,
                             @"Screen Recording permission was declined. Allow it in System "
                             @"Settings > Privacy & Security > Screen Recording, then retry.");
        }
        if (error.code == SCStreamErrorNoCaptureSource) {
            return shot_fail(SHOT_ERR_NOT_FOUND,
                             [NSString stringWithFormat:@"%@: no capture source (%@)", what,
                                                        error.localizedDescription ?: @"unknown"]);
        }
    }
    NSString *detail = error.localizedDescription ?: @"unknown ScreenCaptureKit error";
    return shot_fail(SHOT_ERR_CAPTURE, [NSString stringWithFormat:@"%@: %@", what, detail]);
}

// ScreenCaptureKit should answer in well under a second. Bound every wait so a wedged daemon
// reports a capture error instead of hanging the CLI or the menu bar app forever.
static const int64_t SHOT_SCK_TIMEOUT_NS = 10LL * NSEC_PER_SEC;

static BOOL shot_wait_semaphore(dispatch_semaphore_t sem) {
    return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, SHOT_SCK_TIMEOUT_NS)) == 0;
}

static int32_t shot_shareable_content(SCShareableContent **out_content) {
    __block SCShareableContent *content = nil;
    __block NSError *error = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        content = c;
        error = e;
        dispatch_semaphore_signal(sem);
    }];
    BOOL finished = shot_wait_semaphore(sem);
    if (!finished) {
        return shot_fail(SHOT_ERR_CAPTURE, @"screen capture timed out while enumerating displays");
    }
    if (content == nil || error != nil) {
        return shot_map_sc_error(error, @"could not enumerate shareable content");
    }
    *out_content = content;
    return SHOT_OK;
}

static CGImageRef shot_take_filtered_image(SCContentFilter *filter, SCStreamConfiguration *config,
                                           int32_t *out_status) {
    __block CGImageRef image = NULL;
    __block NSError *error = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:filter
                                 configuration:config
                             completionHandler:^(CGImageRef img, NSError *err) {
                               if (img != NULL) {
                                   image = CGImageRetain(img);
                               }
                               error = err;
                               dispatch_semaphore_signal(sem);
                             }];
    BOOL finished = shot_wait_semaphore(sem);
    if (!finished) {
        *out_status = shot_fail(SHOT_ERR_CAPTURE, @"screen capture timed out");
        return NULL;
    }
    if (error != nil || image == NULL) {
        if (image != NULL) {
            CGImageRelease(image);
        }
        *out_status = shot_map_sc_error(error, @"screen capture failed");
        return NULL;
    }
    *out_status = SHOT_OK;
    return image;
}

static CGImageRef shot_take_rect_image(CGRect rect, int32_t *out_status) {
    if (@available(macOS 15.2, *)) {
        __block CGImageRef image = NULL;
        __block NSError *error = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [SCScreenshotManager captureImageInRect:rect
                             completionHandler:^(CGImageRef img, NSError *err) {
                               if (img != NULL) {
                                   image = CGImageRetain(img);
                               }
                               error = err;
                               dispatch_semaphore_signal(sem);
                             }];
        BOOL finished = shot_wait_semaphore(sem);
        if (!finished) {
            *out_status = shot_fail(SHOT_ERR_CAPTURE, @"rect capture timed out");
            return NULL;
        }
        if (error != nil || image == NULL) {
            if (image != NULL) {
                CGImageRelease(image);
            }
            *out_status = shot_map_sc_error(error, @"rect capture failed");
            return NULL;
        }
        *out_status = SHOT_OK;
        return image;
    }
    *out_status = shot_fail(SHOT_ERR_CAPTURE, @"rect capture needs macOS 15.2 or newer");
    return NULL;
}

static NSData *shot_encode_png(CGImageRef image, NSError **out_error) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    if (dest == NULL) {
        if (out_error != NULL) {
            *out_error = [NSError errorWithDomain:@"agentshot" code:1
                                         userInfo:@{NSLocalizedDescriptionKey: @"could not create PNG encoder"}];
        }
        return nil;
    }
    CGImageDestinationAddImage(dest, image, NULL);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    if (!ok) {
        if (out_error != NULL) {
            *out_error = [NSError errorWithDomain:@"agentshot" code:2
                                         userInfo:@{NSLocalizedDescriptionKey: @"could not encode PNG"}];
        }
        return nil;
    }
    return data;
}

static BOOL shot_copy_png_to_clipboard(NSData *png) {
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    return [pasteboard setData:png forType:NSPasteboardTypePNG];
}

// Returns nil when a path was supplied but cannot be decoded. An empty path is represented by a
// zero-length value and returns nil with *had_path = NO.
static NSString *shot_decode_path(const uint8_t *bytes, uint64_t len, BOOL *had_path) {
    if (had_path != NULL) {
        *had_path = len > 0;
    }
    if (len == 0) {
        return nil;
    }
    if (bytes == NULL || len > 4096 || memchr(bytes, 0, (size_t)len) != NULL) {
        return nil;
    }
    NSString *path = [[NSString alloc] initWithBytes:bytes
                                              length:(NSUInteger)len
                                            encoding:NSUTF8StringEncoding];
    if (path == nil) {
        return nil;
    }
    path = path.stringByStandardizingPath;
    if (!path.isAbsolutePath) {
        NSString *cwd = [NSFileManager.defaultManager currentDirectoryPath];
        if (cwd == nil) {
            return nil;
        }
        path = [cwd stringByAppendingPathComponent:path].stringByStandardizingPath;
    }
    return path;
}

static int32_t shot_permission_preflight(void) {
    if (!CGPreflightScreenCaptureAccess()) {
        return shot_fail(SHOT_ERR_PERMISSION,
                         @"Screen Recording permission is not granted. Enable it for the host app "
                         @"(Terminal or agentshot) in System Settings > Privacy & Security > "
                         @"Screen Recording, then retry.");
    }
    return SHOT_OK;
}

static shot_image *shot_image_from_owned(CGImageRef image, double scale) {
    shot_image *img = (shot_image *)calloc(1, sizeof(shot_image));
    if (img == NULL) {
        CGImageRelease(image);
        shot_fail(SHOT_ERR_INTERNAL, @"out of memory while preparing an image");
        return NULL;
    }
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) {
        CGImageRelease(image);
        free(img);
        shot_fail(SHOT_ERR_CAPTURE, @"captured image has no pixels");
        return NULL;
    }
    img->source = image;
    img->ctx = NULL;
    img->width = width;
    img->height = height;
    img->scale = (isfinite(scale) && scale > 0.0) ? scale : 1.0;
    return img;
}

static shot_image *shot_image_of(void *handle) {
    if (handle == NULL) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"image handle is null");
        return NULL;
    }
    return (shot_image *)handle;
}

// Creates the RGBA bitmap used for annotations, copying the source pixels into it, and releases
// the source CGImage afterwards. The original image is never mutated.
static int32_t shot_image_ensure_context(shot_image *img) {
    if (img->ctx != NULL) {
        return SHOT_OK;
    }
    if (img->source == NULL) {
        return shot_fail(SHOT_ERR_INTERNAL, @"image source is missing");
    }

    CGColorSpaceRef source_space = CGImageGetColorSpace(img->source);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGColorSpaceRef use_space = source_space;
    if (use_space == NULL || CGColorSpaceGetModel(use_space) != kCGColorSpaceModelRGB) {
        use_space = srgb;
    }
    uint32_t bitmap_info = (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big;
    CGContextRef ctx = CGBitmapContextCreate(NULL, img->width, img->height, 8, img->width * 4u,
                                             use_space, bitmap_info);
    if (ctx == NULL && srgb != NULL && use_space != srgb) {
        ctx = CGBitmapContextCreate(NULL, img->width, img->height, 8, img->width * 4u, srgb,
                                    bitmap_info);
    }
    if (srgb != NULL) {
        CFRelease(srgb);
    }
    if (ctx == NULL) {
        return shot_fail(SHOT_ERR_INTERNAL, @"could not allocate a bitmap context for annotations");
    }

    CGRect full = CGRectMake(0.0, 0.0, (CGFloat)img->width, (CGFloat)img->height);
    CGContextClearRect(ctx, full);
    CGContextDrawImage(ctx, full, img->source);
    CGImageRelease(img->source);
    img->source = NULL;
    img->ctx = ctx;
    return SHOT_OK;
}

const uint32_t SHOT_DEFAULT_ACCENT_RGB = 0xFF3B30u;

static void shot_rgb_components(uint32_t rgb, double *r, double *g, double *b) {
    *r = (double)((rgb >> 16) & 0xFFu) / 255.0;
    *g = (double)((rgb >> 8) & 0xFFu) / 255.0;
    *b = (double)(rgb & 0xFFu) / 255.0;
}

// Opaque decorative redaction palette derived from the chosen tint. Both colors are fully opaque;
// no underlying pixels are ever read or blended for redaction.
static void shot_redact_palette(uint32_t rgb, double *br, double *bg, double *bb,
                                double *ar, double *ag, double *ab) {
    double r = 0.0;
    double g = 0.0;
    double b = 0.0;
    shot_rgb_components(rgb, &r, &g, &b);
    *br = r * 0.26 + 0.07;
    *bg = g * 0.26 + 0.07;
    *bb = b * 0.26 + 0.07;
    double max_c = fmax(r, fmax(g, b));
    if (max_c < 0.22) {
        double lift = 0.30 - max_c;
        *ar = fmin(1.0, r + lift);
        *ag = fmin(1.0, g + lift);
        *ab = fmin(1.0, b + lift);
    } else {
        *ar = fmin(1.0, r * 0.95 + 0.05);
        *ag = fmin(1.0, g * 0.95 + 0.05);
        *ab = fmin(1.0, b * 0.95 + 0.05);
    }
}

static void shot_set_rgb(CGContextRef ctx, uint32_t rgb, int fill) {
    double r = 0.0;
    double g = 0.0;
    double b = 0.0;
    shot_rgb_components(rgb, &r, &g, &b);
    if (fill) {
        CGContextSetRGBFillColor(ctx, r, g, b, 1.0);
    } else {
        CGContextSetRGBStrokeColor(ctx, r, g, b, 1.0);
    }
}

// --- capture image creation ------------------------------------------------------------------

// Captures one display as a frozen CGImage (+1) for both plain capture and the interactive
// picker overlay. out_point_width/out_point_height are in screen points.
static CGImageRef shot_capture_display_frozen(uint32_t display_id, uint32_t flags,
                                               double *out_point_width, double *out_point_height) {
    shot_clear();
    if (shot_permission_preflight() != SHOT_OK) {
        return NULL;
    }
    SCShareableContent *content = nil;
    if (shot_shareable_content(&content) != SHOT_OK) {
        return NULL;
    }
    SCDisplay *target = nil;
    for (SCDisplay *display in content.displays) {
        if (display.displayID == display_id) {
            target = display;
            break;
        }
    }
    if (target == nil) {
        shot_fail(SHOT_ERR_NOT_FOUND,
                  [NSString stringWithFormat:@"display %u was not found", display_id]);
        return NULL;
    }

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
    double pixel_scale = filter.pointPixelScale > 0.0 ? (double)filter.pointPixelScale : 1.0;
    CGRect content_rect = filter.contentRect;
    double point_width = content_rect.size.width > 0.0 ? (double)content_rect.size.width : (double)target.width;
    double point_height = content_rect.size.height > 0.0 ? (double)content_rect.size.height : (double)target.height;

    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    config.width = (size_t)llround(point_width * pixel_scale);
    config.height = (size_t)llround(point_height * pixel_scale);
    config.showsCursor = (flags & SHOT_FLAG_CURSOR) != 0;
    config.capturesAudio = NO;
    config.scalesToFit = YES;
    if (@available(macOS 14.0, *)) {
        config.ignoreShadowsDisplay = YES;
        config.captureResolution = SCCaptureResolutionBest;
    }

    int32_t status = SHOT_OK;
    CGImageRef image = shot_take_filtered_image(filter, config, &status);
    if (image == NULL) {
        return NULL;
    }
    if (out_point_width != NULL) {
        *out_point_width = point_width;
    }
    if (out_point_height != NULL) {
        *out_point_height = point_height;
    }
    return image;
}

void *shot_capture_display_image(uint32_t display_id, uint32_t flags) {
    double point_width = 0.0;
    double point_height = 0.0;
    CGImageRef image = shot_capture_display_frozen(display_id, flags, &point_width, &point_height);
    if (image == NULL) {
        return NULL;
    }
    double scale = point_width > 0.0 ? (double)CGImageGetWidth(image) / point_width : 1.0;
    return shot_image_from_owned(image, scale);
}

void *shot_capture_window_image(uint32_t window_id, uint32_t flags) {
    shot_clear();
    (void)flags;
    if (shot_permission_preflight() != SHOT_OK) {
        return NULL;
    }
    SCShareableContent *content = nil;
    if (shot_shareable_content(&content) != SHOT_OK) {
        return NULL;
    }
    SCWindow *target = nil;
    for (SCWindow *window in content.windows) {
        if (window.windowID == window_id) {
            target = window;
            break;
        }
    }
    if (target == nil) {
        shot_fail(SHOT_ERR_NOT_FOUND,
                  [NSString stringWithFormat:@"window %u was not found", window_id]);
        return NULL;
    }

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
    double pixel_scale = filter.pointPixelScale > 0.0 ? (double)filter.pointPixelScale : 1.0;
    CGRect content_rect = filter.contentRect;
    double point_width = content_rect.size.width > 0.0 ? (double)content_rect.size.width : (double)target.frame.size.width;
    double point_height = content_rect.size.height > 0.0 ? (double)content_rect.size.height : (double)target.frame.size.height;
    if (point_width <= 0.0 || point_height <= 0.0) {
        shot_fail(SHOT_ERR_NOT_FOUND,
                  [NSString stringWithFormat:@"window %u has an empty frame", window_id]);
        return NULL;
    }

    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    config.width = (size_t)llround(point_width * pixel_scale);
    config.height = (size_t)llround(point_height * pixel_scale);
    config.showsCursor = NO;
    config.capturesAudio = NO;
    config.scalesToFit = YES;
    if (@available(macOS 14.0, *)) {
        config.ignoreShadowsSingleWindow = YES;
        config.includeChildWindows = NO;
        config.captureResolution = SCCaptureResolutionBest;
    }

    int32_t status = SHOT_OK;
    CGImageRef image = shot_take_filtered_image(filter, config, &status);
    if (image == NULL) {
        return NULL;
    }
    double scale = point_width > 0.0 ? (double)CGImageGetWidth(image) / point_width : pixel_scale;
    return shot_image_from_owned(image, scale);
}

void *shot_capture_rect_image(double x, double y, double width, double height, uint32_t flags) {
    shot_clear();
    (void)flags;
    if (!isfinite(x) || !isfinite(y) || !isfinite(width) || !isfinite(height) || width <= 0.0 ||
        height <= 0.0) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"rect needs finite coordinates and positive width and height");
        return NULL;
    }
    if (shot_permission_preflight() != SHOT_OK) {
        return NULL;
    }
    int32_t status = SHOT_OK;
    CGImageRef image = shot_take_rect_image(CGRectMake(x, y, width, height), &status);
    if (image == NULL) {
        return NULL;
    }
    double scale = width > 0.0 ? (double)CGImageGetWidth(image) / width : 1.0;
    return shot_image_from_owned(image, scale);
}

void *shot_image_open(const uint8_t *path_bytes, uint64_t path_len, shot_open_info *out_info) {
    shot_clear();
    if (out_info == NULL) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"open info output is null");
        return NULL;
    }
    memset(out_info, 0, sizeof(*out_info));

    BOOL had_path = NO;
    NSString *path = shot_decode_path(path_bytes, path_len, &had_path);
    if (path == nil) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"input image path is missing or not valid UTF-8");
        return NULL;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
        shot_fail(SHOT_ERR_NOT_FOUND,
                  [NSString stringWithFormat:@"input image not found: %@", path]);
        return NULL;
    }

    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (source == NULL) {
        shot_fail(SHOT_ERR_CAPTURE,
                  [NSString stringWithFormat:@"could not open image: %@", path]);
        return NULL;
    }
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (image == NULL) {
        shot_fail(SHOT_ERR_CAPTURE,
                  [NSString stringWithFormat:@"could not decode image: %@", path]);
        return NULL;
    }
    shot_image *img = shot_image_from_owned(image, 1.0);
    if (img == NULL) {
        return NULL;
    }
    out_info->width = (int32_t)img->width;
    out_info->height = (int32_t)img->height;
    shot_copy(out_info->path, sizeof(out_info->path), path);
    return img;
}

// --- annotations (all coordinates are image pixels, origin top-left) -------------------------

// style: 0 = solid, 1 = opaque stripes, 2 = opaque dots. All styles overwrite every pixel in
// the pixel-aligned rect with opaque colors.
int32_t shot_image_redact_ex(void *handle, double x, double y, double width, double height,
                             int32_t style, uint32_t rgb) {
    shot_clear();
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    if (!isfinite(x) || !isfinite(y) || !isfinite(width) || !isfinite(height) || width <= 0.0 ||
        height <= 0.0) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"redact needs finite coordinates and positive width and height");
    }
    if (style < 0 || style > 2) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"redact style must be solid, stripes or dots");
    }
    int32_t status = shot_image_ensure_context(img);
    if (status != SHOT_OK) {
        return status;
    }
    // Expand to whole pixels so a fractional rect cannot leave semi-transparent edge pixels that
    // reveal what is underneath.
    double x0 = floor(x);
    double y0 = floor(y);
    double x1 = ceil(x + width);
    double y1 = ceil(y + height);
    if (x1 <= x0 || y1 <= y0) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"redact rect is empty after pixel alignment");
    }
    CGRect rect = CGRectMake(x0, (double)img->height - y1, x1 - x0, y1 - y0);
    CGContextRef ctx = img->ctx;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, rect);
    CGContextSetShouldAntialias(ctx, false);
    if (style == 0) {
        double r = 0.0;
        double g = 0.0;
        double b = 0.0;
        shot_rgb_components(rgb, &r, &g, &b);
        CGContextSetRGBFillColor(ctx, r, g, b, 1.0);
        CGContextFillRect(ctx, rect);
        CGContextRestoreGState(ctx);
        return SHOT_OK;
    }
    double br = 0.0, bg = 0.0, bb = 0.0, ar = 0.0, ag = 0.0, ab = 0.0;
    shot_redact_palette(rgb, &br, &bg, &bb, &ar, &ag, &ab);
    CGContextSetRGBFillColor(ctx, br, bg, bb, 1.0);
    CGContextFillRect(ctx, rect);
    CGContextSetShouldAntialias(ctx, true);
    if (style == 1) {
        CGContextSetRGBStrokeColor(ctx, ar, ag, ab, 1.0);
        CGContextSetLineWidth(ctx, 10.0);
        double w = rect.size.width;
        double h = rect.size.height;
        for (double d = -h; d < w; d += 24.0) {
            CGContextMoveToPoint(ctx, rect.origin.x + d, rect.origin.y);
            CGContextAddLineToPoint(ctx, rect.origin.x + d + h, rect.origin.y + h);
        }
        CGContextStrokePath(ctx);
    } else {
        CGContextSetRGBFillColor(ctx, ar, ag, ab, 1.0);
        const double spacing = 20.0;
        const double radius = 3.5;
        for (double cy = rect.origin.y + spacing * 0.5; cy < rect.origin.y + rect.size.height;
             cy += spacing) {
            for (double cx = rect.origin.x + spacing * 0.5; cx < rect.origin.x + rect.size.width;
                 cx += spacing) {
                CGContextFillEllipseInRect(ctx, CGRectMake(cx - radius, cy - radius,
                                                           radius * 2.0, radius * 2.0));
            }
        }
    }
    CGContextRestoreGState(ctx);
    return SHOT_OK;
}

int32_t shot_image_redact(void *handle, double x, double y, double width, double height) {
    return shot_image_redact_ex(handle, x, y, width, height, 0, 0x000000u);
}

int32_t shot_image_box_rgb(void *handle, double x, double y, double width, double height,
                                  uint32_t rgb) {
    shot_clear();
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    if (!isfinite(x) || !isfinite(y) || !isfinite(width) || !isfinite(height) || width <= 0.0 ||
        height <= 0.0) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"box needs finite coordinates and positive width and height");
    }
    int32_t status = shot_image_ensure_context(img);
    if (status != SHOT_OK) {
        return status;
    }
    CGRect rect = CGRectMake(x, (double)img->height - y - height, width, height);
    CGContextSaveGState(img->ctx);
    CGContextSetShouldAntialias(img->ctx, true);
    CGContextSetLineWidth(img->ctx, 4.0);
    CGContextSetLineJoin(img->ctx, kCGLineJoinMiter);
    shot_set_rgb(img->ctx, rgb, 0);
    CGContextStrokeRect(img->ctx, rect);
    CGContextRestoreGState(img->ctx);
    return SHOT_OK;
}

int32_t shot_image_box(void *handle, double x, double y, double width, double height) {
    return shot_image_box_rgb(handle, x, y, width, height, SHOT_DEFAULT_ACCENT_RGB);
}

static int32_t shot_image_arrow_rgb(void *handle, double x1, double y1, double x2, double y2,
                                    uint32_t rgb) {
    shot_clear();
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    if (!isfinite(x1) || !isfinite(y1) || !isfinite(x2) || !isfinite(y2)) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"arrow needs finite coordinates");
    }
    double ax = x1;
    double ay = (double)img->height - y1;
    double bx = x2;
    double by = (double)img->height - y2;
    double dx = bx - ax;
    double dy = by - ay;
    double len = hypot(dx, dy);
    if (len < 0.5) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"arrow endpoints must differ");
    }
    int32_t status = shot_image_ensure_context(img);
    if (status != SHOT_OK) {
        return status;
    }

    double ux = dx / len;
    double uy = dy / len;
    double head_len = fmin(26.0, len * 0.6);
    double head_half = head_len * 0.5;
    double base_x = bx - ux * head_len;
    double base_y = by - uy * head_len;
    double px = -uy;
    double py = ux;

    CGContextSaveGState(img->ctx);
    CGContextSetShouldAntialias(img->ctx, true);
    CGContextSetLineWidth(img->ctx, 6.0);
    CGContextSetLineCap(img->ctx, kCGLineCapRound);
    shot_set_rgb(img->ctx, rgb, 0);
    CGContextMoveToPoint(img->ctx, ax, ay);
    CGContextAddLineToPoint(img->ctx, base_x, base_y);
    CGContextStrokePath(img->ctx);

    shot_set_rgb(img->ctx, rgb, 1);
    CGContextMoveToPoint(img->ctx, bx, by);
    CGContextAddLineToPoint(img->ctx, base_x + px * head_half, base_y + py * head_half);
    CGContextAddLineToPoint(img->ctx, base_x - px * head_half, base_y - py * head_half);
    CGContextClosePath(img->ctx);
    CGContextFillPath(img->ctx);
    CGContextRestoreGState(img->ctx);
    return SHOT_OK;
}

int32_t shot_image_arrow(void *handle, double x1, double y1, double x2, double y2) {
    return shot_image_arrow_rgb(handle, x1, y1, x2, y2, SHOT_DEFAULT_ACCENT_RGB);
}

static int32_t shot_image_text_rgb(void *handle, double x, double y, const uint8_t *text_bytes,
                                   uint64_t text_len, double font_size, uint32_t rgb) {
    shot_clear();
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    if (!isfinite(x) || !isfinite(y) || !isfinite(font_size) || font_size <= 0.0 || font_size > 1024.0) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"text needs finite coordinates and a font size in (0, 1024]");
    }
    if (text_bytes == NULL || text_len == 0 || text_len > 16384 ||
        memchr(text_bytes, 0, (size_t)text_len) != NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"text content is missing or invalid");
    }
    NSString *text = [[NSString alloc] initWithBytes:text_bytes
                                               length:(NSUInteger)text_len
                                             encoding:NSUTF8StringEncoding];
    if (text == nil) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"text content is not valid UTF-8");
    }
    int32_t status = shot_image_ensure_context(img);
    if (status != SHOT_OK) {
        return status;
    }

    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, (CGFloat)font_size, NULL);
    if (font == NULL) {
        font = CTFontCreateWithName(CFSTR("Helvetica"), (CGFloat)font_size, NULL);
    }
    if (font == NULL) {
        return shot_fail(SHOT_ERR_INTERNAL, @"could not create a font for text annotations");
    }
    double cr = 0.0;
    double cg = 0.0;
    double cb = 0.0;
    shot_rgb_components(rgb, &cr, &cg, &cb);
    CGColorRef fill = CGColorCreateGenericRGB(cr, cg, cb, 1.0);
    NSDictionary *attrs = @{
        (__bridge NSString *)kCTFontAttributeName : (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorAttributeName : (__bridge id)fill,
    };
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);

    int32_t result = SHOT_OK;
    if (line == NULL) {
        result = shot_fail(SHOT_ERR_INTERNAL, @"could not lay out text annotation");
    } else {
        CGFloat ascent = 0.0;
        CGFloat descent = 0.0;
        CGFloat leading = 0.0;
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        double baseline_x = x;
        double baseline_y = (double)img->height - (y + (double)ascent);

        CGContextSaveGState(img->ctx);
        CGContextSetShouldAntialias(img->ctx, true);
        CGContextSetTextMatrix(img->ctx, CGAffineTransformIdentity);
        // Solid color text, no outline.
        CGContextSetTextDrawingMode(img->ctx, kCGTextFill);
        CGContextSetFillColorWithColor(img->ctx, fill);
        CGContextSetTextPosition(img->ctx, baseline_x, baseline_y);
        CTLineDraw(line, img->ctx);
        CGContextRestoreGState(img->ctx);
        CFRelease(line);
    }
    CGColorRelease(fill);
    CFRelease(font);
    return result;
}

int32_t shot_image_text(void *handle, double x, double y, const uint8_t *text_bytes,
                        uint64_t text_len, double font_size) {
    return shot_image_text_rgb(handle, x, y, text_bytes, text_len, font_size,
                               SHOT_DEFAULT_ACCENT_RGB);
}

// --- delivery and lifetime -------------------------------------------------------------------

int32_t shot_image_deliver(void *handle, uint32_t flags, const uint8_t *path_bytes, uint64_t path_len,
                           shot_capture *out) {
    if (out == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"capture output is null");
    }
    shot_clear();
    memset(out, 0, sizeof(*out));
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    BOOL want_clipboard = (flags & SHOT_FLAG_CLIPBOARD) != 0;
    if (!want_clipboard && path_len == 0) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"capture needs --out or --clipboard");
    }
    NSString *path = nil;
    if (path_len > 0) {
        BOOL had_path = NO;
        path = shot_decode_path(path_bytes, path_len, &had_path);
        if (path == nil && had_path) {
            return shot_fail(SHOT_ERR_INVALID_ARG, @"output path is not valid UTF-8 or is too long");
        }
    }

    CGImageRef final = img->ctx != NULL ? CGBitmapContextCreateImage(img->ctx) : CGImageRetain(img->source);
    if (final == NULL) {
        return shot_fail(SHOT_ERR_CAPTURE, @"could not finalize the image");
    }
    NSError *encode_error = nil;
    NSData *png = shot_encode_png(final, &encode_error);
    CGImageRelease(final);
    if (png == nil) {
        return shot_fail(SHOT_ERR_CAPTURE, encode_error.localizedDescription ?: @"PNG encoding failed");
    }

    if (path != nil) {
        NSError *write_error = nil;
        if (![png writeToFile:path options:NSDataWritingAtomic error:&write_error]) {
            return shot_fail(SHOT_ERR_CAPTURE,
                             [NSString stringWithFormat:@"could not write %@: %@", path,
                                                        write_error.localizedDescription ?: @"write failed"]);
        }
        shot_copy(out->path, sizeof(out->path), path);
        out->saved = 1;
    }
    if (want_clipboard) {
        if (!shot_copy_png_to_clipboard(png)) {
            return shot_fail(SHOT_ERR_INTERNAL, @"could not write PNG data to the clipboard");
        }
        out->clipboard = 1;
    }
    out->width = (int32_t)img->width;
    out->height = (int32_t)img->height;
    out->scale = img->scale;
    return SHOT_OK;
}

void shot_image_free(void *handle) {
    if (handle == NULL) {
        return;
    }
    shot_image *img = (shot_image *)handle;
    if (img->ctx != NULL) {
        CGContextRelease(img->ctx);
    }
    if (img->source != NULL) {
        CGImageRelease(img->source);
    }
    free(img);
}

// --- interactive region picker ----------------------------------------------------------------

typedef struct {
    int32_t cancelled;
    double x;
    double y;
    double width;
    double height;
    int32_t target_kind; // 0 = region rect, 1 = window
    uint32_t window_id;
    char app[256];
    char title[512];
} shot_pick_result;

@interface AgentshotPickerWindow : NSWindow
@end

@implementation AgentshotPickerWindow
- (BOOL)canBecomeKeyWindow {
    return YES;
}
- (BOOL)canBecomeMainWindow {
    return YES;
}
@end

@interface AgentshotPickerView : NSView
@property (nonatomic, strong) NSImage *frozenImage;
@property (nonatomic, assign) CGSize imagePixelSize;
@property (nonatomic, assign) NSRect selection;
@property (nonatomic, assign) BOOL hasSelection;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, assign) NSPoint dragStart;
@property (nonatomic, assign) BOOL dragMoved;
@property (nonatomic, strong) NSArray<NSDictionary *> *candidateWindows;
@property (nonatomic, strong) NSDictionary *hoveredWindow;
@property (nonatomic, strong) NSDictionary *clickedWindow;
@property (nonatomic, strong) NSTrackingArea *hoverTrackingArea;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL confirmed;
@end

@implementation AgentshotPickerView

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:[NSCursor crosshairCursor]];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverTrackingArea != nil) {
        [self removeTrackingArea:self.hoverTrackingArea];
    }
    NSTrackingAreaOptions options = NSTrackingMouseMoved | NSTrackingActiveInKeyWindow |
                                    NSTrackingInVisibleRect;
    self.hoverTrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                          options:options
                                                            owner:self
                                                         userInfo:nil];
    [self addTrackingArea:self.hoverTrackingArea];
}

- (NSDictionary *)windowAtViewPoint:(NSPoint)p {
    for (NSDictionary *info in self.candidateWindows) {
        NSRect r = [info[@"rect"] rectValue];
        if (NSPointInRect(p, r)) {
            return info;
        }
    }
    return nil;
}

- (void)mouseMoved:(NSEvent *)event {
    if (self.dragging) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSDictionary *win = [self windowAtViewPoint:p];
    if (win != self.hoveredWindow) {
        self.hoveredWindow = win;
        [self setNeedsDisplay:YES];
    }
}

- (NSRect)selectionPixelRect {
    double sx = (double)self.imagePixelSize.width / (double)self.bounds.size.width;
    double sy = (double)self.imagePixelSize.height / (double)self.bounds.size.height;
    double x0 = floor(self.selection.origin.x * sx);
    double y0 = floor(self.selection.origin.y * sy);
    double x1 = ceil((self.selection.origin.x + self.selection.size.width) * sx);
    double y1 = ceil((self.selection.origin.y + self.selection.size.height) * sy);
    double max_x = (double)self.imagePixelSize.width;
    double max_y = (double)self.imagePixelSize.height;
    if (x0 < 0.0) x0 = 0.0;
    if (y0 < 0.0) y0 = 0.0;
    if (x1 > max_x) x1 = max_x;
    if (y1 > max_y) y1 = max_y;
    if (x1 <= x0 || y1 <= y0) {
        return NSZeroRect;
    }
    return NSMakeRect(x0, y0, x1 - x0, y1 - y0);
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [self.frozenImage drawInRect:self.bounds
                         fromRect:NSZeroRect
                        operation:NSCompositingOperationCopy
                         fraction:1.0
                   respectFlipped:YES
                            hints:nil];
    if (self.hasSelection) {
        NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
        [dim appendBezierPathWithRect:self.selection];
        dim.windingRule = NSWindingRuleEvenOdd;
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.48] setFill];
        [dim fill];

        NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(self.selection, 0.5, 0.5)];
        border.lineWidth = 3.0;
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.65] setStroke];
        [border stroke];
        border.lineWidth = 2.0;
        [[NSColor colorWithSRGBRed:1.0 green:0.231 blue:0.188 alpha:1.0] setStroke];
        [border stroke];

        NSRect px = [self selectionPixelRect];
        NSString *label = [NSString stringWithFormat:@"%ld x %ld px", (long)px.size.width, (long)px.size.height];
        NSDictionary *attrs = @{
            NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:13.0 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName : NSColor.whiteColor,
        };
        NSSize text_size = [label sizeWithAttributes:attrs];
        NSPoint text_at = NSMakePoint(self.selection.origin.x + 6.0, self.selection.origin.y - text_size.height - 10.0);
        if (text_at.y < 42.0) {
            text_at.y = self.selection.origin.y + 6.0;
        }
        NSRect pill = NSMakeRect(text_at.x - 6.0, text_at.y - 3.0, text_size.width + 12.0, text_size.height + 6.0);
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.72] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:4.0 yRadius:4.0] fill];
        [label drawAtPoint:text_at withAttributes:attrs];
    } else if (self.hoveredWindow != nil) {
        NSRect wr = [self.hoveredWindow[@"rect"] rectValue];
        NSBezierPath *dim = [NSBezierPath bezierPathWithRect:self.bounds];
        [dim appendBezierPathWithRect:wr];
        dim.windingRule = NSWindingRuleEvenOdd;
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.48] setFill];
        [dim fill];

        NSBezierPath *border = [NSBezierPath bezierPathWithRect:NSInsetRect(wr, 0.5, 0.5)];
        border.lineWidth = 3.0;
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.65] setStroke];
        [border stroke];
        border.lineWidth = 2.0;
        [[NSColor colorWithSRGBRed:0.25 green:0.66 blue:1.0 alpha:1.0] setStroke];
        [border stroke];

        NSString *app = self.hoveredWindow[@"app"] ?: @"";
        NSString *title = self.hoveredWindow[@"title"] ?: @"";
        NSString *label = title.length > 0
            ? [NSString stringWithFormat:@"%@ — %@", app, title] : app;
        if (label.length == 0) {
            label = @"Window";
        }
        if (label.length > 60) {
            label = [[label substringToIndex:59] stringByAppendingString:@"…"];
        }
        NSDictionary *label_attrs = @{
            NSFontAttributeName : [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName : NSColor.whiteColor,
        };
        NSSize lsize = [label sizeWithAttributes:label_attrs];
        CGFloat lx = wr.origin.x + 6.0;
        CGFloat ly = wr.origin.y - lsize.height - 10.0;
        if (ly < 42.0) {
            ly = wr.origin.y + 6.0;
        }
        if (lx + lsize.width + 12.0 > self.bounds.size.width - 6.0) {
            lx = fmax(6.0, self.bounds.size.width - 6.0 - lsize.width - 12.0);
        }
        if (lx < 6.0) {
            lx = 6.0;
        }
        NSRect pill = NSMakeRect(lx - 6.0, ly - 3.0, lsize.width + 12.0, lsize.height + 6.0);
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.72] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:4.0 yRadius:4.0] fill];
        [label drawAtPoint:NSMakePoint(lx, ly) withAttributes:label_attrs];
    } else {
        [[NSColor colorWithCalibratedWhite:0.0 alpha:0.25] setFill];
        [[NSBezierPath bezierPathWithRect:self.bounds] fill];
    }

    NSString *hint = @"Drag to select an area  ·  Click a window to capture it  ·  Esc to cancel";
    NSDictionary *hint_attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:14.0 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName : NSColor.whiteColor,
    };
    NSSize hint_size = [hint sizeWithAttributes:hint_attrs];
    const CGFloat pad_h = 16.0;
    const CGFloat pad_v = 8.0;
    CGFloat pill_w = hint_size.width + 2.0 * pad_h;
    CGFloat pill_h = hint_size.height + 2.0 * pad_v;
    NSRect hint_pill = NSMakeRect((self.bounds.size.width - pill_w) / 2.0,
                                  self.bounds.size.height - 18.0 - pill_h, pill_w, pill_h);
    [[NSColor colorWithCalibratedWhite:0.0 alpha:0.72] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:hint_pill xRadius:pill_h / 2.0 yRadius:pill_h / 2.0] fill];
    [hint drawAtPoint:NSMakePoint(hint_pill.origin.x + pad_h, hint_pill.origin.y + pad_v) withAttributes:hint_attrs];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.dragStart = p;
    self.dragging = YES;
    self.dragMoved = NO;
    self.hasSelection = NO;
    self.selection = NSMakeRect(p.x, p.y, 0.0, 0.0);
    [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    if (!self.dragging) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!self.dragMoved && hypot(p.x - self.dragStart.x, p.y - self.dragStart.y) < 3.0) {
        return;
    }
    self.dragMoved = YES;
    self.selection = NSMakeRect(fmin(self.dragStart.x, p.x), fmin(self.dragStart.y, p.y),
                                fabs(p.x - self.dragStart.x), fabs(p.y - self.dragStart.y));
    self.hasSelection = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (!self.dragging) {
        return;
    }
    self.dragging = NO;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!self.dragMoved) {
        // A click without dragging captures the window under the pointer.
        NSDictionary *win = [self windowAtViewPoint:p];
        if (win != nil) {
            self.hoveredWindow = win;
            self.clickedWindow = win;
            self.hasSelection = NO;
            self.confirmed = YES;
            self.finished = YES;
        } else {
            self.hasSelection = NO;
            NSBeep();
        }
        [self setNeedsDisplay:YES];
        return;
    }
    NSRect rect = NSMakeRect(fmin(self.dragStart.x, p.x), fmin(self.dragStart.y, p.y),
                             fabs(p.x - self.dragStart.x), fabs(p.y - self.dragStart.y));
    if (rect.size.width >= 2.0 && rect.size.height >= 2.0) {
        self.selection = rect;
        self.hasSelection = YES;
        // Releasing a valid drag goes straight into the annotation editor.
        self.confirmed = YES;
        self.finished = YES;
    } else {
        self.hasSelection = NO;
        NSBeep();
    }
    [self setNeedsDisplay:YES];
}

- (void)keyDown:(NSEvent *)event {
    unsigned short key = event.keyCode;
    if (key == 36u || key == 76u) {
        if (self.hasSelection) {
            self.confirmed = YES;
            self.finished = YES;
        } else if (self.hoveredWindow != nil) {
            self.clickedWindow = self.hoveredWindow;
            self.confirmed = YES;
            self.finished = YES;
        } else {
            NSBeep();
        }
    } else if (key == 53u) {
        self.confirmed = NO;
        self.finished = YES;
    } else {
        [super keyDown:event];
    }
}

@end

// --- manual annotation editor ------------------------------------------------------------------

typedef NS_ENUM(NSInteger, AgentshotTool) {
    AgentshotToolBox = 0,
    AgentshotToolArrow = 1,
    AgentshotToolText = 2,
    AgentshotToolRedact = 3,
    AgentshotToolSelect = 4,
};

typedef NS_ENUM(NSInteger, AgentshotShapeKind) {
    AgentshotShapeBox = 0,
    AgentshotShapeArrow = 1,
    AgentshotShapeText = 2,
    AgentshotShapeRedact = 3,
};

typedef NS_ENUM(NSInteger, AgentshotRedactStyle) {
    AgentshotRedactSolid = 0,
    AgentshotRedactStripes = 1,
    AgentshotRedactDots = 2,
};

typedef NS_ENUM(NSInteger, AgentshotToolbarAction) {
    AgentshotActionUndo = 10,
    AgentshotActionSave = 11,
    AgentshotActionCancel = 12,
};

@interface AgentshotShape : NSObject
@property (nonatomic, assign) AgentshotShapeKind kind;
@property (nonatomic, assign) NSRect rect; // image pixels, top-left origin
@property (nonatomic, assign) NSPoint p1;  // arrow tail or text top-left, image pixels
@property (nonatomic, assign) NSPoint p2;  // arrow head, image pixels
@property (nonatomic, assign) uint32_t colorRGB;
@property (nonatomic, assign) NSInteger redactStyle;
@property (nonatomic, strong) NSString *text;
@end

@implementation AgentshotShape
@end

static NSColor *shot_color_from_rgb(uint32_t rgb) {
    return [NSColor colorWithSRGBRed:(CGFloat)((rgb >> 16) & 0xFFu) / 255.0
                               green:(CGFloat)((rgb >> 8) & 0xFFu) / 255.0
                                blue:(CGFloat)(rgb & 0xFFu) / 255.0
                               alpha:1.0];
}

static NSColor *shot_annotator_accent(void) {
    return shot_color_from_rgb(SHOT_DEFAULT_ACCENT_RGB);
}

@interface AgentshotAnnotatorView : NSView <NSTextInputClient>
@property (nonatomic, assign) void *imageHandle;
@property (nonatomic, assign) NSInteger imageWidth;
@property (nonatomic, assign) NSInteger imageHeight;
@property (nonatomic, strong) NSImage *previewImage;
@property (nonatomic, assign) NSRect imageRect;
@property (nonatomic, assign) CGFloat viewScale;
@property (nonatomic, assign) double fontSize;
@property (nonatomic, assign) uint32_t currentColorRGB;
@property (nonatomic, assign) NSInteger currentRedactStyle;
@property (nonatomic, assign) AgentshotTool tool;
@property (nonatomic, strong) NSMutableArray<AgentshotShape *> *shapes;
@property (nonatomic, assign) BOOL saveCopies;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, assign) NSPoint dragStartView;
@property (nonatomic, assign) NSPoint dragCurrentView;
@property (nonatomic, assign) BOOL editingText;
@property (nonatomic, strong) NSMutableString *textBuffer;
@property (nonatomic, strong) NSMutableString *markedText;
@property (nonatomic, assign) NSPoint textAnchorImage;
@property (nonatomic, strong) AgentshotShape *selectedShape;
@property (nonatomic, strong) AgentshotShape *editingTextShape;
@property (nonatomic, assign) BOOL moving;
@property (nonatomic, assign) BOOL resizing;
@property (nonatomic, assign) NSInteger resizeHandle;
@property (nonatomic, assign) BOOL gestureSnapshotRecorded;
@property (nonatomic, assign) NSRect moveOriginalRect;
@property (nonatomic, assign) NSPoint moveOriginalP1;
@property (nonatomic, assign) NSPoint moveOriginalP2;
@property (nonatomic, assign) NSRect moveOriginalBounds;
@property (nonatomic, strong) NSMutableArray<NSArray<AgentshotShape *> *> *historyStack;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL saved;
- (instancetype)initWithFrame:(NSRect)frame handle:(void *)handle saveCopies:(BOOL)saveCopies;
- (int32_t)applyAnnotationsToHandle:(void *)handle;
@end

@implementation AgentshotAnnotatorView

- (instancetype)initWithFrame:(NSRect)frame handle:(void *)handle saveCopies:(BOOL)saveCopies {
    self = [super initWithFrame:frame];
    if (self == nil) {
        return nil;
    }
    _saveCopies = saveCopies;
    shot_image *img = (shot_image *)handle;
    _imageHandle = handle;
    _imageWidth = (NSInteger)img->width;
    _imageHeight = (NSInteger)img->height;
    _previewImage = [[NSImage alloc] initWithCGImage:img->source
                                               size:NSMakeSize((CGFloat)_imageWidth, (CGFloat)_imageHeight)];
    _fontSize = round(fmax(28.0, fmin(64.0, (double)_imageWidth / 45.0)));
    _currentColorRGB = SHOT_DEFAULT_ACCENT_RGB;
    _currentRedactStyle = AgentshotRedactStripes;
    _tool = AgentshotToolBox;
    _shapes = [NSMutableArray array];
    _dragging = NO;
    _editingText = NO;
    _textBuffer = nil;
    _markedText = nil;
    _selectedShape = nil;
    _editingTextShape = nil;
    _moving = NO;
    _resizing = NO;
    _gestureSnapshotRecorded = NO;
    _historyStack = [NSMutableArray array];
    _finished = NO;
    _saved = NO;
    [self computeImageRect];
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)resetCursorRects {
    for (NSDictionary *info in [self toolbarButtons]) {
        NSRect rect = [info[@"rect"] rectValue];
        [self addCursorRect:rect cursor:[NSCursor arrowCursor]];
    }
    for (NSDictionary *info in [self colorSwatches]) {
        NSRect rect = [info[@"rect"] rectValue];
        [self addCursorRect:NSInsetRect(rect, -3.0, -3.0) cursor:[NSCursor arrowCursor]];
    }
    if ([self showRedactStyleControl]) {
        [self addCursorRect:NSInsetRect([self redactStyleButtonRect], -3.0, -3.0)
                     cursor:[NSCursor arrowCursor]];
    }
    if (!NSIsEmptyRect(self.imageRect)) {
        NSCursor *image_cursor = self.tool == AgentshotToolSelect
            ? [NSCursor pointingHandCursor] : [NSCursor crosshairCursor];
        [self addCursorRect:self.imageRect cursor:image_cursor];
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self computeImageRect];
}

- (void)computeImageRect {
    // Keep the top margin below the notch/menu bar area; the toolbar lives at the bottom.
    const CGFloat top = 44.0;
    const CGFloat bottom = 118.0;
    const CGFloat side = 24.0;
    CGFloat avail_w = fmax(1.0, self.bounds.size.width - 2.0 * side);
    CGFloat avail_h = fmax(1.0, self.bounds.size.height - top - bottom);
    CGFloat s = fmin(avail_w / (CGFloat)self.imageWidth, avail_h / (CGFloat)self.imageHeight);
    if (s > 1.0) {
        s = 1.0;
    }
    if (s <= 0.0) {
        s = 0.1;
    }
    self.viewScale = s;
    CGFloat w = (CGFloat)self.imageWidth * s;
    CGFloat h = (CGFloat)self.imageHeight * s;
    self.imageRect = NSMakeRect((self.bounds.size.width - w) / 2.0,
                                top + (avail_h - h) / 2.0, w, h);
}

- (NSPoint)imagePointFromView:(NSPoint)p {
    return NSMakePoint((p.x - self.imageRect.origin.x) / self.viewScale,
                       (p.y - self.imageRect.origin.y) / self.viewScale);
}

- (NSPoint)viewPointFromImage:(NSPoint)p {
    return NSMakePoint(self.imageRect.origin.x + p.x * self.viewScale,
                       self.imageRect.origin.y + p.y * self.viewScale);
}

- (NSRect)viewRectFromImage:(NSRect)r {
    return NSMakeRect(self.imageRect.origin.x + r.origin.x * self.viewScale,
                      self.imageRect.origin.y + r.origin.y * self.viewScale,
                      r.size.width * self.viewScale, r.size.height * self.viewScale);
}

- (void)drawArrowInViewFrom:(NSPoint)p1 to:(NSPoint)p2 color:(NSColor *)color {
    CGFloat dx = p2.x - p1.x;
    CGFloat dy = p2.y - p1.y;
    CGFloat len = hypot(dx, dy);
    if (len < 0.5) {
        return;
    }
    CGFloat ux = dx / len;
    CGFloat uy = dy / len;
    CGFloat head_len = fmin(26.0 * self.viewScale, len * 0.6);
    if (head_len < 1.5) {
        head_len = len * 0.6;
    }
    CGFloat head_half = head_len * 0.5;
    CGFloat base_x = p2.x - ux * head_len;
    CGFloat base_y = p2.y - uy * head_len;
    CGFloat px = -uy;
    CGFloat py = ux;

    NSBezierPath *line = [NSBezierPath bezierPath];
    line.lineWidth = fmax(2.0, 6.0 * self.viewScale);
    line.lineCapStyle = NSLineCapStyleRound;
    [line moveToPoint:p1];
    [line lineToPoint:NSMakePoint(base_x, base_y)];
    [color setStroke];
    [line stroke];

    NSBezierPath *head = [NSBezierPath bezierPath];
    [head moveToPoint:p2];
    [head lineToPoint:NSMakePoint(base_x + px * head_half, base_y + py * head_half)];
    [head lineToPoint:NSMakePoint(base_x - px * head_half, base_y - py * head_half)];
    [head closePath];
    [color setFill];
    [head fill];
}

- (BOOL)showRedactStyleControl {
    return self.tool == AgentshotToolRedact ||
           (self.selectedShape != nil && self.selectedShape.kind == AgentshotShapeRedact);
}

- (NSString *)redactStyleName:(NSInteger)style {
    if (style == AgentshotRedactStripes) {
        return @"Stripes";
    }
    if (style == AgentshotRedactDots) {
        return @"Dots";
    }
    return @"Solid";
}

- (NSRect)redactStyleButtonRect {
    if (![self showRedactStyleControl]) {
        return NSZeroRect;
    }
    NSArray<NSDictionary *> *swatches = [self colorSwatches];
    if (swatches.count == 0) {
        return NSZeroRect;
    }
    NSRect last = [swatches.lastObject[@"rect"] rectValue];
    NSString *label = [NSString stringWithFormat:@"Pattern: %@",
                                                 [self redactStyleName:self.currentRedactStyle]];
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold],
    };
    NSSize ts = [label sizeWithAttributes:attrs];
    CGFloat width = ceil(ts.width) + 24.0;
    const CGFloat height = 28.0;
    return NSMakeRect(NSMaxX(last) + 24.0,
                      last.origin.y + (last.size.height - height) / 2.0, width, height);
}

- (void)drawRedactionInRect:(NSRect)r style:(NSInteger)style rgb:(uint32_t)rgb {
    if (r.size.width <= 0.0 || r.size.height <= 0.0) {
        return;
    }
    NSGraphicsContext *gc = [NSGraphicsContext currentContext];
    [gc saveGraphicsState];
    [[NSBezierPath bezierPathWithRect:r] addClip];
    if (style == AgentshotRedactSolid) {
        [shot_color_from_rgb(rgb) setFill];
        NSRectFill(r);
    } else {
        double br = 0.0, bg = 0.0, bb = 0.0, ar = 0.0, ag = 0.0, ab = 0.0;
        shot_redact_palette(rgb, &br, &bg, &bb, &ar, &ag, &ab);
        NSColor *base = [NSColor colorWithSRGBRed:(CGFloat)br green:(CGFloat)bg blue:(CGFloat)bb alpha:1.0];
        NSColor *accent = [NSColor colorWithSRGBRed:(CGFloat)ar green:(CGFloat)ag blue:(CGFloat)ab alpha:1.0];
        [base setFill];
        NSRectFill(r);
        if (style == AgentshotRedactStripes) {
            [accent setStroke];
            NSBezierPath *path = [NSBezierPath bezierPath];
            path.lineWidth = fmax(2.0, 10.0 * self.viewScale);
            double spacing = fmax(8.0, 24.0 * self.viewScale);
            double h = r.size.height;
            for (double d = -h; d < r.size.width; d += spacing) {
                [path moveToPoint:NSMakePoint(r.origin.x + d, NSMaxY(r))];
                [path lineToPoint:NSMakePoint(r.origin.x + d + h, NSMinY(r))];
            }
            [path stroke];
        } else {
            [accent setFill];
            double spacing = fmax(8.0, 20.0 * self.viewScale);
            double radius = fmax(1.5, 3.5 * self.viewScale);
            for (double y = r.origin.y + spacing * 0.5; y < NSMaxY(r); y += spacing) {
                for (double x = r.origin.x + spacing * 0.5; x < NSMaxX(r); x += spacing) {
                    NSRect dot = NSMakeRect(x - radius, y - radius, radius * 2.0, radius * 2.0);
                    [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
                }
            }
        }
    }
    [gc restoreGraphicsState];
}

- (void)drawShape:(AgentshotShape *)shape {
    switch (shape.kind) {
    case AgentshotShapeBox: {
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:[self viewRectFromImage:shape.rect]];
        p.lineWidth = fmax(1.5, 4.0 * self.viewScale);
        [shot_color_from_rgb(shape.colorRGB) setStroke];
        [p stroke];
        break;
    }
    case AgentshotShapeArrow:
        [self drawArrowInViewFrom:[self viewPointFromImage:shape.p1]
                               to:[self viewPointFromImage:shape.p2]
                            color:shot_color_from_rgb(shape.colorRGB)];
        break;
    case AgentshotShapeText: {
        CGFloat font_px = fmax(6.0, self.fontSize * self.viewScale);
        NSFont *font = [NSFont systemFontOfSize:font_px];
        NSPoint pt = [self viewPointFromImage:shape.p1];
        NSDictionary *fill_attrs = @{
            NSFontAttributeName : font,
            NSForegroundColorAttributeName : shot_color_from_rgb(shape.colorRGB),
        };
        [shape.text drawAtPoint:pt withAttributes:fill_attrs];
        break;
    }
    case AgentshotShapeRedact:
        [self drawRedactionInRect:[self viewRectFromImage:shape.rect]
                            style:shape.redactStyle
                              rgb:shape.colorRGB];
        break;
    }
}

- (void)drawDraft {
    if (!self.dragging) {
        return;
    }
    NSPoint a = self.dragStartView;
    NSPoint b = self.dragCurrentView;
    switch (self.tool) {
    case AgentshotToolBox: {
        NSRect r = NSMakeRect(fmin(a.x, b.x), fmin(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
        NSBezierPath *p = [NSBezierPath bezierPathWithRect:r];
        p.lineWidth = fmax(1.5, 4.0 * self.viewScale);
        [shot_color_from_rgb(self.currentColorRGB) setStroke];
        [p stroke];
        break;
    }
    case AgentshotToolArrow:
        [self drawArrowInViewFrom:a to:b color:shot_color_from_rgb(self.currentColorRGB)];
        break;
    case AgentshotToolRedact: {
        NSRect r = NSMakeRect(fmin(a.x, b.x), fmin(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
        [self drawRedactionInRect:r style:self.currentRedactStyle rgb:self.currentColorRGB];
        break;
    }
    case AgentshotToolText:
    case AgentshotToolSelect:
        break;
    }
}

- (NSArray<NSDictionary *> *)colorSwatches {
    NSArray<NSNumber *> *colors = @[
        @(0xFF3B30u), @(0xFF9500u), @(0xFFCC00u), @(0x34C759u),
        @(0x0A84FFu), @(0xAF52DEu), @(0xFFFFFFu),
    ];
    const CGFloat size = 22.0;
    const CGFloat gap = 10.0;
    const CGFloat label_gap = 12.0;
    NSFont *label_font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    NSSize label_size = [@"Color" sizeWithAttributes:@{NSFontAttributeName : label_font}];
    CGFloat total = ceil(label_size.width) + label_gap +
                    (CGFloat)colors.count * size + (CGFloat)(colors.count - 1) * gap;
    CGFloat x = floor((self.bounds.size.width - total) / 2.0) + ceil(label_size.width) + label_gap;
    CGFloat y = self.bounds.size.height - 98.0;
    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:colors.count];
    for (NSUInteger i = 0; i < colors.count; i++) {
        NSRect rect = NSMakeRect(x + (CGFloat)i * (size + gap), y, size, size);
        [result addObject:@{
            @"rgb" : colors[i],
            @"rect" : [NSValue valueWithRect:rect],
        }];
    }
    return result;
}

- (void)drawColorSwatches {
    NSFont *label_font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    NSDictionary *label_attrs = @{
        NSFontAttributeName : label_font,
        NSForegroundColorAttributeName : [NSColor colorWithCalibratedWhite:1.0 alpha:0.62],
    };
    NSArray<NSDictionary *> *swatches = [self colorSwatches];
    if (swatches.count > 0) {
        NSRect first = [swatches[0][@"rect"] rectValue];
        NSSize ls = [@"Color" sizeWithAttributes:label_attrs];
        [@"Color" drawAtPoint:NSMakePoint(first.origin.x - 12.0 - ls.width,
                                          first.origin.y + (first.size.height - ls.height) / 2.0)
                 withAttributes:label_attrs];
    }
    for (NSDictionary *info in swatches) {
        NSRect rect = [info[@"rect"] rectValue];
        uint32_t rgb = [info[@"rgb"] unsignedIntValue];
        BOOL active = rgb == self.currentColorRGB;
        if (active) {
            NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(rect, -2.5, -2.5)];
            ring.lineWidth = 2.0;
            [NSColor.whiteColor setStroke];
            [ring stroke];
        }
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:rect];
        [shot_color_from_rgb(rgb) setFill];
        [dot fill];
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.35] setStroke];
        dot.lineWidth = 1.0;
        [dot stroke];
    }
    if ([self showRedactStyleControl]) {
        NSRect r = [self redactStyleButtonRect];
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:6.0 yRadius:6.0];
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.16] setFill];
        [path fill];
        [[NSColor colorWithCalibratedWhite:1.0 alpha:0.18] setStroke];
        path.lineWidth = 1.0;
        [path stroke];
        NSString *label = [NSString stringWithFormat:@"Pattern: %@",
                                                     [self redactStyleName:self.currentRedactStyle]];
        NSDictionary *attrs = @{
            NSFontAttributeName : [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName : NSColor.whiteColor,
        };
        NSSize ts = [label sizeWithAttributes:attrs];
        [label drawAtPoint:NSMakePoint(r.origin.x + (r.size.width - ts.width) / 2.0,
                                       r.origin.y + (r.size.height - ts.height) / 2.0)
            withAttributes:attrs];
    }
}

- (NSArray<NSDictionary *> *)toolbarButtons {
    NSArray<NSString *> *titles = @[@"Select", @"Box", @"Arrow", @"Redact", @"Text", @"Undo", @"Save", @"Cancel"];
    NSArray<NSNumber *> *actions = @[
        @(AgentshotToolSelect), @(AgentshotToolBox), @(AgentshotToolArrow), @(AgentshotToolRedact),
        @(AgentshotToolText), @(AgentshotActionUndo), @(AgentshotActionSave), @(AgentshotActionCancel),
    ];
    NSFont *font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    NSDictionary *attrs = @{NSFontAttributeName : font};
    const CGFloat pad_x = 12.0;
    const CGFloat gap = 6.0;
    const CGFloat group_gap = 14.0;
    const CGFloat y = self.bounds.size.height - 42.0;
    const CGFloat h = 30.0;
    CGFloat widths[8];
    CGFloat total = 0.0;
    for (NSUInteger i = 0; i < titles.count; i++) {
        NSString *title = titles[i];
        if ([actions[i] integerValue] == AgentshotActionSave && self.saveCopies) {
            title = @"Save & Copy";
        }
        NSSize ts = [title sizeWithAttributes:attrs];
        widths[i] = ceil(ts.width) + 2.0 * pad_x;
        total += widths[i];
        if (i > 0) {
            total += ((i == 1 || i == 5) ? group_gap : gap);
        }
    }
    CGFloat x = floor((self.bounds.size.width - total) / 2.0);
    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:titles.count];
    for (NSUInteger i = 0; i < titles.count; i++) {
        if (i > 0) {
            x += ((i == 1 || i == 5) ? group_gap : gap);
        }
        NSString *title = titles[i];
        if ([actions[i] integerValue] == AgentshotActionSave && self.saveCopies) {
            title = @"Save & Copy";
        }
        NSRect rect = NSMakeRect(x, y, widths[i], h);
        [result addObject:@{
            @"title" : title,
            @"action" : actions[i],
            @"rect" : [NSValue valueWithRect:rect],
        }];
        x += widths[i];
    }
    return result;
}

- (void)drawToolbar {
    NSFont *font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    for (NSDictionary *info in [self toolbarButtons]) {
        NSRect rect = [info[@"rect"] rectValue];
        NSInteger action = [info[@"action"] integerValue];
        NSString *title = info[@"title"];
        BOOL active = action <= 4 && action == (NSInteger)self.tool;
        BOOL primary = action == AgentshotActionSave;
        BOOL disabled = action == AgentshotActionUndo && self.historyStack.count == 0 && !self.editingText;

        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:6.0 yRadius:6.0];
        NSColor *fill = nil;
        NSColor *text_color = NSColor.whiteColor;
        if (active) {
            fill = shot_annotator_accent();
        } else if (primary) {
            fill = NSColor.whiteColor;
            text_color = NSColor.blackColor;
        } else if (disabled) {
            fill = [NSColor colorWithCalibratedWhite:1.0 alpha:0.06];
            text_color = [NSColor colorWithCalibratedWhite:1.0 alpha:0.35];
        } else {
            fill = [NSColor colorWithCalibratedWhite:1.0 alpha:0.16];
        }
        [fill setFill];
        [path fill];
        if (!active && !primary && !disabled) {
            [[NSColor colorWithCalibratedWhite:1.0 alpha:0.18] setStroke];
            path.lineWidth = 1.0;
            [path stroke];
        }
        NSDictionary *attrs = @{NSFontAttributeName : font, NSForegroundColorAttributeName : text_color};
        NSSize ts = [title sizeWithAttributes:attrs];
        NSPoint p = NSMakePoint(rect.origin.x + (rect.size.width - ts.width) / 2.0,
                                rect.origin.y + (rect.size.height - ts.height) / 2.0);
        [title drawAtPoint:p withAttributes:attrs];
    }

    [self drawColorSwatches];

    NSString *hint;
    if (self.editingText) {
        hint = @"Type label (IME / ⌘V paste), Enter adds it  ·  Esc cancels  ·  ⌫ delete";
    } else if (self.tool == AgentshotToolRedact) {
        hint = @"Drag to redact  ·  Click a color to tint  ·  Click Pattern to cycle Solid / Stripes / Dots";
    } else if (self.tool == AgentshotToolSelect) {
        if (self.selectedShape != nil && self.selectedShape.kind == AgentshotShapeRedact) {
            hint = @"Drag to move  ·  Click a color or Pattern to restyle  ·  Delete removes";
        } else if (self.selectedShape != nil && self.selectedShape.kind == AgentshotShapeText) {
            hint = @"Drag to move  ·  Double-click text to edit wording  ·  Click a color to recolor  ·  Delete removes";
        } else {
            hint = @"Click an annotation to select it, drag to move  ·  Click a color to recolor  ·  Delete removes it";
        }
    } else {
        hint = @"Pick a tool, then drag on the image  ·  Color applies to Box, Arrow, Text and Redact";
    }
    NSDictionary *hint_attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName : [NSColor colorWithCalibratedWhite:1.0
                                                                      alpha:self.editingText ? 0.95 : 0.62],
    };
    NSSize hint_size = [hint sizeWithAttributes:hint_attrs];
    [hint drawAtPoint:NSMakePoint(floor((self.bounds.size.width - hint_size.width) / 2.0),
                                  self.bounds.size.height - 65.0)
       withAttributes:hint_attrs];
}

- (NSRect)viewBoundsForShape:(AgentshotShape *)shape {
    switch (shape.kind) {
    case AgentshotShapeBox:
    case AgentshotShapeRedact:
        return [self viewRectFromImage:shape.rect];
    case AgentshotShapeArrow: {
        NSPoint a = [self viewPointFromImage:shape.p1];
        NSPoint b = [self viewPointFromImage:shape.p2];
        return NSMakeRect(fmin(a.x, b.x), fmin(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
    }
    case AgentshotShapeText: {
        CGFloat font_px = fmax(6.0, self.fontSize * self.viewScale);
        NSFont *font = [NSFont systemFontOfSize:font_px];
        NSSize ts = [shape.text sizeWithAttributes:@{NSFontAttributeName : font}];
        NSPoint p = [self viewPointFromImage:shape.p1];
        return NSMakeRect(p.x, p.y, ts.width, ts.height);
    }
    }
    return NSZeroRect;
}

- (NSRect)imageBoundsForShape:(AgentshotShape *)shape {
    switch (shape.kind) {
    case AgentshotShapeBox:
    case AgentshotShapeRedact:
        return shape.rect;
    case AgentshotShapeArrow:
        return NSMakeRect(fmin(shape.p1.x, shape.p2.x), fmin(shape.p1.y, shape.p2.y),
                          fabs(shape.p2.x - shape.p1.x), fabs(shape.p2.y - shape.p1.y));
    case AgentshotShapeText: {
        NSFont *font = [NSFont systemFontOfSize:self.fontSize];
        NSSize ts = [shape.text sizeWithAttributes:@{NSFontAttributeName : font}];
        return NSMakeRect(shape.p1.x, shape.p1.y, ts.width, ts.height);
    }
    }
    return NSZeroRect;
}

static CGFloat shot_distance_to_segment(NSPoint p, NSPoint a, NSPoint b) {
    CGFloat dx = b.x - a.x;
    CGFloat dy = b.y - a.y;
    CGFloat len2 = dx * dx + dy * dy;
    if (len2 <= 1e-6) {
        return hypot(p.x - a.x, p.y - a.y);
    }
    CGFloat t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2;
    t = fmax(0.0, fmin(1.0, t));
    return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy));
}

- (BOOL)point:(NSPoint)p hitsShape:(AgentshotShape *)shape {
    const CGFloat tol = 8.0;
    switch (shape.kind) {
    case AgentshotShapeRedact: {
        NSRect r = [self viewRectFromImage:shape.rect];
        return NSPointInRect(p, NSInsetRect(r, -2.0, -2.0));
    }
    case AgentshotShapeBox: {
        NSRect r = [self viewRectFromImage:shape.rect];
        if (!NSPointInRect(p, NSInsetRect(r, -tol, -tol))) {
            return NO;
        }
        if (r.size.width <= 2.0 * tol || r.size.height <= 2.0 * tol) {
            return YES;
        }
        return !NSPointInRect(p, NSInsetRect(r, tol, tol));
    }
    case AgentshotShapeArrow: {
        NSPoint a = [self viewPointFromImage:shape.p1];
        NSPoint b = [self viewPointFromImage:shape.p2];
        return shot_distance_to_segment(p, a, b) <= tol + 2.0;
    }
    case AgentshotShapeText: {
        NSRect r = [self viewBoundsForShape:shape];
        return NSPointInRect(p, NSInsetRect(r, -tol, -tol));
    }
    }
    return NO;
}

- (AgentshotShape *)hitTestShape:(NSPoint)p {
    // Same priority as visual stacking: redactions on top, then text, arrows, boxes; later-created
    // shapes are above earlier ones within a kind.
    const NSInteger kinds[4] = {
        AgentshotShapeRedact, AgentshotShapeText, AgentshotShapeArrow, AgentshotShapeBox,
    };
    for (int k = 0; k < 4; k++) {
        for (NSInteger i = (NSInteger)self.shapes.count - 1; i >= 0; i--) {
            AgentshotShape *shape = self.shapes[(NSUInteger)i];
            if ((NSInteger)shape.kind == kinds[k] && [self point:p hitsShape:shape]) {
                return shape;
            }
        }
    }
    return nil;
}

- (void)drawHandleAtPoint:(NSPoint)p color:(NSColor *)color {
    const CGFloat hs = 9.0;
    NSRect r = NSMakeRect(p.x - hs / 2.0, p.y - hs / 2.0, hs, hs);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:2.0 yRadius:2.0];
    [color setFill];
    [path fill];
    [[NSColor whiteColor] setStroke];
    path.lineWidth = 1.0;
    [path stroke];
}

- (NSInteger)handleAtViewPoint:(NSPoint)p forShape:(AgentshotShape *)shape {
    if (shape == nil) {
        return -1;
    }
    if (shape.kind == AgentshotShapeArrow) {
        NSPoint a = [self viewPointFromImage:shape.p1];
        NSPoint b = [self viewPointFromImage:shape.p2];
        CGFloat da = hypot(p.x - a.x, p.y - a.y);
        CGFloat db = hypot(p.x - b.x, p.y - b.y);
        const CGFloat tol = 11.0;
        if (da <= tol && da <= db) {
            return 10;
        }
        if (db <= tol) {
            return 11;
        }
        return -1;
    }
    if (shape.kind == AgentshotShapeBox || shape.kind == AgentshotShapeRedact) {
        NSRect r = [self viewRectFromImage:shape.rect];
        NSPoint corners[4] = {
            NSMakePoint(NSMinX(r), NSMinY(r)), NSMakePoint(NSMaxX(r), NSMinY(r)),
            NSMakePoint(NSMinX(r), NSMaxY(r)), NSMakePoint(NSMaxX(r), NSMaxY(r)),
        };
        NSInteger best = -1;
        CGFloat best_d = 11.0;
        for (int i = 0; i < 4; i++) {
            CGFloat d = hypot(p.x - corners[i].x, p.y - corners[i].y);
            if (d <= best_d) {
                best_d = d;
                best = i;
            }
        }
        return best;
    }
    return -1;
}

- (void)drawSelectionHighlight {
    if (self.selectedShape == nil) {
        return;
    }
    NSColor *sel = [NSColor colorWithSRGBRed:0.25 green:0.66 blue:1.0 alpha:1.0];
    if (self.selectedShape.kind == AgentshotShapeArrow) {
        NSPoint a = [self viewPointFromImage:self.selectedShape.p1];
        NSPoint b = [self viewPointFromImage:self.selectedShape.p2];
        NSBezierPath *line = [NSBezierPath bezierPath];
        [line moveToPoint:a];
        [line lineToPoint:b];
        line.lineWidth = 1.5;
        CGFloat dash[2] = {5.0, 3.0};
        [line setLineDash:dash count:2 phase:0.0];
        [sel setStroke];
        [line stroke];
        [self drawHandleAtPoint:a color:sel];
        [self drawHandleAtPoint:b color:sel];
        return;
    }
    NSRect b = [self viewBoundsForShape:self.selectedShape];
    if (b.size.width < 4.0 && b.size.height < 4.0) {
        b = NSInsetRect(b, -5.0, -5.0);
    }
    NSRect outline = (self.selectedShape.kind == AgentshotShapeText) ? NSInsetRect(b, -4.0, -4.0) : b;
    NSBezierPath *path = [NSBezierPath bezierPathWithRect:outline];
    path.lineWidth = 1.5;
    CGFloat dash[2] = {5.0, 3.0};
    [path setLineDash:dash count:2 phase:0.0];
    [sel setStroke];
    [path stroke];
    if (self.selectedShape.kind == AgentshotShapeBox ||
        self.selectedShape.kind == AgentshotShapeRedact) {
        NSRect r = [self viewRectFromImage:self.selectedShape.rect];
        [self drawHandleAtPoint:NSMakePoint(NSMinX(r), NSMinY(r)) color:sel];
        [self drawHandleAtPoint:NSMakePoint(NSMaxX(r), NSMinY(r)) color:sel];
        [self drawHandleAtPoint:NSMakePoint(NSMinX(r), NSMaxY(r)) color:sel];
        [self drawHandleAtPoint:NSMakePoint(NSMaxX(r), NSMaxY(r)) color:sel];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor colorWithCalibratedWhite:0.10 alpha:1.0] setFill];
    NSRectFill(self.bounds);

    [self.previewImage drawInRect:self.imageRect
                         fromRect:NSZeroRect
                        operation:NSCompositingOperationCopy
                         fraction:1.0
                   respectFlipped:YES
                            hints:nil];

    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithRect:self.imageRect] addClip];
    for (NSInteger kind = 0; kind <= 3; kind++) {
        for (AgentshotShape *shape in self.shapes) {
            if ((NSInteger)shape.kind == kind) {
                if (!(self.editingText && shape == self.editingTextShape)) {
                    [self drawShape:shape];
                }
            }
        }
        if (self.dragging && (NSInteger)self.tool == kind) {
            [self drawDraft];
        }
    }
    [self drawSelectionHighlight];
    [NSGraphicsContext restoreGraphicsState];

    [self drawTextEditor];
    [self drawToolbar];
}

- (void)drawTextEditor {
    if (!self.editingText) {
        return;
    }
    NSString *display_text = [self editorDisplayText];
    BOOL placeholder = display_text.length == 0;
    NSString *shown = placeholder ? @"Type label…" : display_text;
    CGFloat font_px = fmax(14.0, fmin(28.0, self.fontSize * self.viewScale));
    NSFont *font = placeholder ? [NSFont systemFontOfSize:13.0]
                               : [NSFont systemFontOfSize:font_px weight:NSFontWeightMedium];
    NSDictionary *attrs = @{
        NSFontAttributeName : font,
        NSForegroundColorAttributeName : placeholder
            ? [NSColor colorWithCalibratedWhite:1.0 alpha:0.65] : NSColor.whiteColor,
    };
    NSMutableAttributedString *styled = [[NSMutableAttributedString alloc] initWithString:shown
                                                                               attributes:attrs];
    if (!placeholder && self.markedText.length > 0) {
        NSRange marked_range = NSMakeRange(self.textBuffer.length, self.markedText.length);
        if (NSMaxRange(marked_range) <= styled.length) {
            [styled addAttributes:@{
                NSUnderlineStyleAttributeName : @(NSUnderlineStyleSingle),
                NSForegroundColorAttributeName : [NSColor colorWithSRGBRed:1.0 green:0.86 blue:0.35 alpha:1.0],
            } range:marked_range];
        }
    }
    NSSize text_size = [styled size];
    NSPoint anchor = [self viewPointFromImage:self.textAnchorImage];
    const CGFloat pad_x = 7.0;
    const CGFloat pad_y = 5.0;
    CGFloat pill_w = text_size.width + 2.0 * pad_x;
    CGFloat pill_h = text_size.height + 2.0 * pad_y;
    CGFloat x = anchor.x;
    CGFloat y = anchor.y;
    if (x + pill_w > self.bounds.size.width - 8.0) {
        x = self.bounds.size.width - 8.0 - pill_w;
    }
    if (x < 8.0) {
        x = 8.0;
    }
    if (y + pill_h > self.bounds.size.height - 8.0) {
        y = self.bounds.size.height - 8.0 - pill_h;
    }
    if (y < 8.0) {
        y = 8.0;
    }
    NSRect pill = NSMakeRect(x, y, pill_w, pill_h);
    [[NSColor colorWithCalibratedWhite:0.0 alpha:0.78] setFill];
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:4.0 yRadius:4.0];
    [bg fill];
    if (!placeholder) {
        [shot_color_from_rgb(self.currentColorRGB) setStroke];
        bg.lineWidth = 1.5;
        [bg stroke];
    }
    [styled drawAtPoint:NSMakePoint(x + pad_x, y + pad_y)];
}

- (AgentshotShape *)cloneShape:(AgentshotShape *)shape {
    AgentshotShape *copy = [[AgentshotShape alloc] init];
    copy.kind = shape.kind;
    copy.rect = shape.rect;
    copy.p1 = shape.p1;
    copy.p2 = shape.p2;
    copy.colorRGB = shape.colorRGB;
    copy.redactStyle = shape.redactStyle;
    copy.text = [shape.text copy];
    return copy;
}

- (NSArray<AgentshotShape *> *)snapshotShapes {
    NSMutableArray<AgentshotShape *> *copy = [NSMutableArray arrayWithCapacity:self.shapes.count];
    for (AgentshotShape *shape in self.shapes) {
        [copy addObject:[self cloneShape:shape]];
    }
    return copy;
}

- (void)recordUndoSnapshot {
    [self.historyStack addObject:[self snapshotShapes]];
    if (self.historyStack.count > 100) {
        [self.historyStack removeObjectAtIndex:0];
    }
}

- (void)cycleRedactStyle {
    NSInteger next = (self.currentRedactStyle + 1) % 3;
    self.currentRedactStyle = next;
    if (self.selectedShape != nil && self.selectedShape.kind == AgentshotShapeRedact &&
        self.selectedShape.redactStyle != next) {
        [self recordUndoSnapshot];
        self.selectedShape.redactStyle = next;
    }
    [self setNeedsDisplay:YES];
}

- (void)undoLast {
    if (self.historyStack.count == 0) {
        NSBeep();
        return;
    }
    NSArray<AgentshotShape *> *snapshot = self.historyStack.lastObject;
    [self.historyStack removeLastObject];
    NSMutableArray<AgentshotShape *> *restored =
        [NSMutableArray arrayWithCapacity:snapshot.count];
    for (AgentshotShape *shape in snapshot) {
        [restored addObject:[self cloneShape:shape]];
    }
    self.shapes = restored;
    self.selectedShape = nil;
    self.moving = NO;
    self.resizing = NO;
    self.dragging = NO;
    self.editingTextShape = nil;
    if (self.window != nil) {
        [self.window invalidateCursorRectsForView:self];
    }
    [self setNeedsDisplay:YES];
}

- (void)deleteSelected {
    if (self.selectedShape == nil) {
        [self undoLast];
        return;
    }
    [self recordUndoSnapshot];
    [self.shapes removeObjectIdenticalTo:self.selectedShape];
    self.selectedShape = nil;
    self.moving = NO;
    self.resizing = NO;
    [self setNeedsDisplay:YES];
}

- (void)activateTool:(AgentshotTool)tool {
    if (tool != AgentshotToolSelect) {
        self.selectedShape = nil;
        self.moving = NO;
    }
    self.tool = tool;
    if (self.window != nil) {
        [self.window invalidateCursorRectsForView:self];
    }
    [self setNeedsDisplay:YES];
}

- (void)chooseColor:(uint32_t)rgb {
    self.currentColorRGB = rgb;
    if (self.editingText) {
        // Keep typing: a new label picks up currentColorRGB on commit, and an existing label
        // being edited is recolored immediately.
        if (self.editingTextShape != nil && self.editingTextShape.colorRGB != rgb) {
            [self recordUndoSnapshot];
            self.editingTextShape.colorRGB = rgb;
        }
    } else if (self.selectedShape != nil && self.selectedShape.colorRGB != rgb) {
        [self recordUndoSnapshot];
        self.selectedShape.colorRGB = rgb;
    }
    [self setNeedsDisplay:YES];
}

- (void)beginTextAtViewPoint:(NSPoint)p {
    NSPoint ip = [self imagePointFromView:p];
    ip.x = fmax(0.0, fmin((CGFloat)self.imageWidth - 1.0, ip.x));
    ip.y = fmax(0.0, fmin((CGFloat)self.imageHeight - 1.0, ip.y));
    self.textAnchorImage = ip;
    self.textBuffer = [NSMutableString string];
    self.markedText = nil;
    self.editingTextShape = nil;
    self.editingText = YES;
    [self setNeedsDisplay:YES];
}

- (void)beginEditingExistingText:(AgentshotShape *)shape {
    self.editingTextShape = shape;
    self.selectedShape = shape;
    self.moving = NO;
    self.textAnchorImage = shape.p1;
    self.textBuffer = [NSMutableString stringWithString:shape.text ?: @""];
    self.markedText = nil;
    self.currentColorRGB = shape.colorRGB;
    self.editingText = YES;
    [self setNeedsDisplay:YES];
}

- (NSString *)sanitizedText:(NSString *)raw {
    if (raw.length == 0) {
        return @"";
    }
    NSMutableString *clean = [NSMutableString stringWithString:raw];
    [clean replaceOccurrencesOfString:@"\r\n" withString:@" " options:0 range:NSMakeRange(0, clean.length)];
    [clean replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, clean.length)];
    [clean replaceOccurrencesOfString:@"\r" withString:@" " options:0 range:NSMakeRange(0, clean.length)];
    [clean replaceOccurrencesOfString:@"\t" withString:@" " options:0 range:NSMakeRange(0, clean.length)];
    NSMutableString *filtered = [NSMutableString string];
    for (NSUInteger i = 0; i < clean.length; i++) {
        unichar c = [clean characterAtIndex:i];
        if (c >= 0x20 && c != 0x7f) {
            [filtered appendFormat:@"%C", c];
        }
    }
    return filtered;
}

- (NSString *)editorDisplayText {
    if (self.textBuffer == nil) {
        return @"";
    }
    if (self.markedText.length > 0) {
        return [self.textBuffer stringByAppendingString:self.markedText];
    }
    return self.textBuffer;
}

- (void)appendText:(NSString *)raw {
    if (raw.length == 0 || self.textBuffer == nil) {
        return;
    }
    NSString *filtered = [self sanitizedText:raw];
    if (filtered.length == 0) {
        return;
    }
    NSData *existing = [self.textBuffer dataUsingEncoding:NSUTF8StringEncoding];
    NSData *extra = [filtered dataUsingEncoding:NSUTF8StringEncoding];
    if (existing.length + extra.length <= 4096) {
        [self.textBuffer appendString:filtered];
    } else {
        NSBeep();
    }
    [self setNeedsDisplay:YES];
}

- (void)pasteText {
    NSString *pasted = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (pasted.length > 0) {
        self.markedText = nil;
        [self appendText:pasted];
    }
}

- (void)deleteTextBackward {
    if (self.markedText.length > 0) {
        NSRange range = [self.markedText rangeOfComposedCharacterSequenceAtIndex:self.markedText.length - 1];
        [self.markedText deleteCharactersInRange:range];
        if (self.markedText.length == 0) {
            self.markedText = nil;
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (self.textBuffer.length == 0) {
        NSBeep();
        return;
    }
    NSRange range = [self.textBuffer rangeOfComposedCharacterSequenceAtIndex:self.textBuffer.length - 1];
    [self.textBuffer deleteCharactersInRange:range];
    [self setNeedsDisplay:YES];
}

- (void)commitTextEditing {
    if (!self.editingText) {
        return;
    }
    if (self.markedText.length > 0) {
        NSString *marked = [self.markedText copy];
        self.markedText = nil;
        [self appendText:marked];
    }
    NSString *trimmed = [self.textBuffer
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (self.editingTextShape != nil) {
        if (trimmed.length > 0) {
            if (![self.editingTextShape.text isEqualToString:trimmed]) {
                [self recordUndoSnapshot];
                self.editingTextShape.text = trimmed;
            }
            self.selectedShape = self.editingTextShape;
        } else {
            NSBeep();
        }
        self.editingTextShape = nil;
    } else if (trimmed.length > 0) {
        [self recordUndoSnapshot];
        AgentshotShape *shape = [[AgentshotShape alloc] init];
        shape.kind = AgentshotShapeText;
        shape.p1 = self.textAnchorImage;
        shape.text = trimmed;
        shape.colorRGB = self.currentColorRGB;
        [self.shapes addObject:shape];
    } else {
        NSBeep();
    }
    self.editingText = NO;
    self.textBuffer = nil;
    [self setNeedsDisplay:YES];
}

- (void)cancelTextEditing {
    self.editingTextShape = nil;
    self.editingText = NO;
    self.textBuffer = nil;
    self.markedText = nil;
    [self setNeedsDisplay:YES];
}

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    if (!self.editingText) {
        return;
    }
    NSString *text = nil;
    if ([string isKindOfClass:[NSAttributedString class]]) {
        text = [(NSAttributedString *)string string];
    } else if ([string isKindOfClass:[NSString class]]) {
        text = (NSString *)string;
    }
    if (text.length == 0) {
        return;
    }
    self.markedText = nil;
    [self appendText:text];
    [self setNeedsDisplay:YES];
}

- (void)setMarkedText:(id)string selectedRange:(NSRange)selectedRange replacementRange:(NSRange)replacementRange {
    (void)selectedRange;
    (void)replacementRange;
    if (!self.editingText) {
        return;
    }
    NSString *text = nil;
    if ([string isKindOfClass:[NSAttributedString class]]) {
        text = [(NSAttributedString *)string string];
    } else if ([string isKindOfClass:[NSString class]]) {
        text = (NSString *)string;
    }
    NSString *filtered = [self sanitizedText:text ?: @""];
    self.markedText = filtered.length > 0 ? [filtered mutableCopy] : nil;
    [self setNeedsDisplay:YES];
}

- (void)unmarkText {
    if (self.markedText.length > 0) {
        NSString *marked = [self.markedText copy];
        self.markedText = nil;
        [self appendText:marked];
        [self setNeedsDisplay:YES];
    }
}

- (BOOL)hasMarkedText {
    return self.markedText.length > 0;
}

- (NSRange)markedRange {
    if (self.markedText.length == 0 || self.textBuffer == nil) {
        return NSMakeRange(NSNotFound, 0);
    }
    return NSMakeRange(self.textBuffer.length, self.markedText.length);
}

- (NSRange)selectedRange {
    NSUInteger len = (self.textBuffer != nil ? self.textBuffer.length : 0) +
                     (self.markedText != nil ? self.markedText.length : 0);
    return NSMakeRange(len, 0);
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    NSString *full = [self editorDisplayText];
    if (range.location == NSNotFound) {
        return nil;
    }
    NSRange valid = NSIntersectionRange(range, NSMakeRange(0, full.length));
    if (actualRange != NULL) {
        *actualRange = valid;
    }
    if (valid.location == NSNotFound || valid.location >= full.length) {
        return [[NSAttributedString alloc] initWithString:@""];
    }
    NSString *sub = [full substringWithRange:valid];
    NSDictionary *attrs = @{NSFontAttributeName : [NSFont systemFontOfSize:13.0]};
    return [[NSAttributedString alloc] initWithString:sub attributes:attrs];
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    NSString *full = [self editorDisplayText];
    if (actualRange != NULL) {
        *actualRange = NSMakeRange(0, full.length);
    }
    CGFloat font_px = fmax(14.0, fmin(28.0, self.fontSize * self.viewScale));
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:font_px weight:NSFontWeightMedium],
    };
    NSSize ts = [full sizeWithAttributes:attrs];
    NSPoint anchor = [self viewPointFromImage:self.textAnchorImage];
    NSPoint caret = NSMakePoint(anchor.x + ts.width + 2.0, anchor.y + 4.0);
    NSRect local = NSMakeRect(caret.x, caret.y, 2.0, fmax(16.0, font_px + 6.0));
    NSRect win_rect = [self convertRect:local toView:nil];
    if (self.window != nil) {
        return [self.window convertRectToScreen:win_rect];
    }
    return win_rect;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void)point;
    return [self editorDisplayText].length;
}

- (NSInteger)windowLevel {
    return self.window != nil ? (NSInteger)self.window.level : 0;
}

- (void)doCommandBySelector:(SEL)selector {
    if (selector == @selector(insertNewline:) ||
        selector == @selector(insertNewlineIgnoringFieldEditor:) ||
        selector == @selector(insertParagraphSeparator:)) {
        [self commitTextEditing];
    } else if (selector == @selector(cancelOperation:)) {
        [self cancelTextEditing];
    } else if (selector == @selector(deleteBackward:) ||
               selector == @selector(deleteBackwardByDecomposingPreviousCharacter:)) {
        [self deleteTextBackward];
    }
}

- (void)keyDown:(NSEvent *)event {
    unsigned short key = event.keyCode;
    NSUInteger mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    BOOL cmd = (mods & NSEventModifierFlagCommand) != 0;
    if (self.editingText) {
        if (cmd && [[event.charactersIgnoringModifiers lowercaseString] isEqualToString:@"v"]) {
            [self pasteText];
            return;
        }
        // While an IME composition is active, let the input context handle Return/Esc/Delete
        // (commit candidate, cancel composition, delete a composition character). With no marked
        // text, handle these keys directly so the editor does not depend on the input context
        // synthesizing doCommandBySelector in the manual event loop.
        if (self.markedText.length == 0) {
            if (key == 36u || key == 76u) {
                [self commitTextEditing];
                return;
            }
            if (key == 53u) {
                [self cancelTextEditing];
                return;
            }
            if (key == 51u || key == 117u) {
                [self deleteTextBackward];
                return;
            }
        }
        // Route through the system input context so standard keyboard layouts and IME text
        // composition (candidate window, marked text) work on the custom inline editor.
        [self interpretKeyEvents:@[event]];
        return;
    }
    if (cmd && [[event.charactersIgnoringModifiers lowercaseString] isEqualToString:@"z"]) {
        [self undoLast];
        return;
    }
    if (key == 9u) { // kVK_ANSI_V -> select/move tool
        [self activateTool:AgentshotToolSelect];
    } else if (key == 15u) { // kVK_ANSI_R
        [self activateTool:AgentshotToolRedact];
    } else if (key == 11u) { // kVK_ANSI_B
        [self activateTool:AgentshotToolBox];
    } else if (key == 0u) { // kVK_ANSI_A
        [self activateTool:AgentshotToolArrow];
    } else if (key == 17u) { // kVK_ANSI_T
        [self activateTool:AgentshotToolText];
    } else if (key == 51u || key == 117u) { // Delete / forward delete
        if (self.selectedShape != nil) {
            [self deleteSelected];
        } else {
            [self undoLast];
        }
    } else if (key == 36u || key == 76u) { // Return / keypad Enter
        self.saved = YES;
        self.finished = YES;
    } else if (key == 53u) { // Esc
        self.saved = NO;
        self.finished = YES;
    } else {
        [super keyDown:event];
    }
}

- (NSPoint)clampViewPointToImage:(NSPoint)p {
    return NSMakePoint(fmax(self.imageRect.origin.x, fmin(NSMaxX(self.imageRect), p.x)),
                       fmax(self.imageRect.origin.y, fmin(NSMaxY(self.imageRect), p.y)));
}

- (void)performToolbarAction:(NSInteger)action {
    switch (action) {
    case AgentshotToolSelect:
    case AgentshotToolBox:
    case AgentshotToolArrow:
    case AgentshotToolRedact:
    case AgentshotToolText:
        if (self.editingText) {
            [self commitTextEditing];
        }
        [self activateTool:(AgentshotTool)action];
        break;
    case AgentshotActionUndo:
        if (self.editingText) {
            [self cancelTextEditing];
        } else {
            [self undoLast];
        }
        break;
    case AgentshotActionSave:
        if (self.editingText) {
            [self commitTextEditing];
        }
        self.saved = YES;
        self.finished = YES;
        break;
    case AgentshotActionCancel:
        self.editingText = NO;
        self.textBuffer = nil;
        self.saved = NO;
        self.finished = YES;
        break;
    }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    for (NSDictionary *info in [self toolbarButtons]) {
        NSRect rect = [info[@"rect"] rectValue];
        if (NSPointInRect(p, rect)) {
            [self performToolbarAction:[info[@"action"] integerValue]];
            return;
        }
    }
    for (NSDictionary *info in [self colorSwatches]) {
        NSRect rect = [info[@"rect"] rectValue];
        if (NSPointInRect(p, NSInsetRect(rect, -3.0, -3.0))) {
            [self chooseColor:[info[@"rgb"] unsignedIntValue]];
            return;
        }
    }
    if ([self showRedactStyleControl] &&
        NSPointInRect(p, NSInsetRect([self redactStyleButtonRect], -3.0, -3.0))) {
        [self cycleRedactStyle];
        return;
    }
    if (self.editingText) {
        [self commitTextEditing];
        return;
    }
    if (!NSPointInRect(p, self.imageRect)) {
        return;
    }
    if (self.tool == AgentshotToolSelect) {
        if (self.selectedShape != nil) {
            NSInteger handle = [self handleAtViewPoint:p forShape:self.selectedShape];
            if (handle >= 0) {
                self.resizing = YES;
                self.resizeHandle = handle;
                self.moving = NO;
                self.gestureSnapshotRecorded = NO;
                self.dragStartView = p;
                self.moveOriginalRect = self.selectedShape.rect;
                self.moveOriginalP1 = self.selectedShape.p1;
                self.moveOriginalP2 = self.selectedShape.p2;
                self.moveOriginalBounds = [self imageBoundsForShape:self.selectedShape];
                [[NSCursor crosshairCursor] set];
                [self setNeedsDisplay:YES];
                return;
            }
        }
        AgentshotShape *hit = [self hitTestShape:p];
        if (hit != nil && hit.kind == AgentshotShapeText && event.clickCount >= 2) {
            [self beginEditingExistingText:hit];
            return;
        }
        self.selectedShape = hit;
        self.moving = (hit != nil);
        self.resizing = NO;
        if (self.window != nil) {
            [self.window invalidateCursorRectsForView:self];
        }
        if (hit != nil) {
            self.dragStartView = p;
            self.gestureSnapshotRecorded = NO;
            self.moveOriginalRect = hit.rect;
            self.moveOriginalP1 = hit.p1;
            self.moveOriginalP2 = hit.p2;
            self.moveOriginalBounds = [self imageBoundsForShape:hit];
            [[NSCursor closedHandCursor] set];
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (self.tool == AgentshotToolText) {
        [self beginTextAtViewPoint:p];
        return;
    }
    self.dragStartView = p;
    self.dragCurrentView = p;
    self.dragging = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.resizing && self.selectedShape != nil) {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        double dx = (p.x - self.dragStartView.x) / self.viewScale;
        double dy = (p.y - self.dragStartView.y) / self.viewScale;
        if (!self.gestureSnapshotRecorded && (dx != 0.0 || dy != 0.0)) {
            [self recordUndoSnapshot];
            self.gestureSnapshotRecorded = YES;
        }
        if (!self.gestureSnapshotRecorded) {
            return;
        }
        AgentshotShape *shape = self.selectedShape;
        if (shape.kind == AgentshotShapeBox || shape.kind == AgentshotShapeRedact) {
            NSRect o = self.moveOriginalRect;
            double min_w = fmin(4.0, o.size.width);
            double min_h = fmin(4.0, o.size.height);
            double left = o.origin.x;
            double top = o.origin.y;
            double right = o.origin.x + o.size.width;
            double bottom = o.origin.y + o.size.height;
            if (self.resizeHandle == 0) {
                double nx = fmax(0.0, fmin(right - min_w, left + dx));
                double ny = fmax(0.0, fmin(bottom - min_h, top + dy));
                shape.rect = NSMakeRect(nx, ny, right - nx, bottom - ny);
            } else if (self.resizeHandle == 1) {
                double nr = fmax(left + min_w, fmin((double)self.imageWidth, right + dx));
                double ny = fmax(0.0, fmin(bottom - min_h, top + dy));
                shape.rect = NSMakeRect(left, ny, nr - left, bottom - ny);
            } else if (self.resizeHandle == 2) {
                double nx = fmax(0.0, fmin(right - min_w, left + dx));
                double nb = fmax(top + min_h, fmin((double)self.imageHeight, bottom + dy));
                shape.rect = NSMakeRect(nx, top, right - nx, nb - top);
            } else {
                double nr = fmax(left + min_w, fmin((double)self.imageWidth, right + dx));
                double nb = fmax(top + min_h, fmin((double)self.imageHeight, bottom + dy));
                shape.rect = NSMakeRect(left, top, nr - left, nb - top);
            }
        } else if (shape.kind == AgentshotShapeArrow) {
            double x = fmax(0.0, fmin((double)self.imageWidth,
                                      (self.resizeHandle == 10 ? self.moveOriginalP1.x : self.moveOriginalP2.x) + dx));
            double y = fmax(0.0, fmin((double)self.imageHeight,
                                      (self.resizeHandle == 10 ? self.moveOriginalP1.y : self.moveOriginalP2.y) + dy));
            if (self.resizeHandle == 10) {
                shape.p1 = NSMakePoint(x, y);
                shape.p2 = self.moveOriginalP2;
            } else {
                shape.p2 = NSMakePoint(x, y);
                shape.p1 = self.moveOriginalP1;
            }
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (self.moving && self.selectedShape != nil) {
        NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
        CGFloat dx = (p.x - self.dragStartView.x) / self.viewScale;
        CGFloat dy = (p.y - self.dragStartView.y) / self.viewScale;
        // Keep the whole shape inside the image bounds.
        CGFloat min_dx = -self.moveOriginalBounds.origin.x;
        CGFloat max_dx = (CGFloat)self.imageWidth - NSMaxX(self.moveOriginalBounds);
        CGFloat min_dy = -self.moveOriginalBounds.origin.y;
        CGFloat max_dy = (CGFloat)self.imageHeight - NSMaxY(self.moveOriginalBounds);
        if (max_dx < min_dx) {
            max_dx = min_dx = 0.0;
        }
        if (max_dy < min_dy) {
            max_dy = min_dy = 0.0;
        }
        dx = fmax(min_dx, fmin(max_dx, dx));
        dy = fmax(min_dy, fmin(max_dy, dy));
        if (!self.gestureSnapshotRecorded) {
            if (dx == 0.0 && dy == 0.0) {
                return;
            }
            [self recordUndoSnapshot];
            self.gestureSnapshotRecorded = YES;
        }
        AgentshotShape *shape = self.selectedShape;
        switch (shape.kind) {
        case AgentshotShapeBox:
        case AgentshotShapeRedact:
            shape.rect = NSMakeRect(self.moveOriginalRect.origin.x + dx,
                                    self.moveOriginalRect.origin.y + dy,
                                    self.moveOriginalRect.size.width,
                                    self.moveOriginalRect.size.height);
            break;
        case AgentshotShapeArrow:
            shape.p1 = NSMakePoint(self.moveOriginalP1.x + dx, self.moveOriginalP1.y + dy);
            shape.p2 = NSMakePoint(self.moveOriginalP2.x + dx, self.moveOriginalP2.y + dy);
            break;
        case AgentshotShapeText:
            shape.p1 = NSMakePoint(self.moveOriginalP1.x + dx, self.moveOriginalP1.y + dy);
            break;
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (!self.dragging) {
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.dragCurrentView = [self clampViewPointToImage:p];
    [self setNeedsDisplay:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (self.resizing) {
        self.resizing = NO;
        if (self.window != nil) {
            [self.window invalidateCursorRectsForView:self];
        }
        [[NSCursor pointingHandCursor] set];
        return;
    }
    if (self.moving) {
        self.moving = NO;
        if (self.window != nil) {
            [self.window invalidateCursorRectsForView:self];
        }
        [[NSCursor pointingHandCursor] set];
        return;
    }
    if (!self.dragging) {
        return;
    }
    self.dragging = NO;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.dragCurrentView = [self clampViewPointToImage:p];
    NSPoint a = [self imagePointFromView:self.dragStartView];
    NSPoint b = [self imagePointFromView:self.dragCurrentView];
    a.x = fmax(0.0, fmin((CGFloat)self.imageWidth, a.x));
    a.y = fmax(0.0, fmin((CGFloat)self.imageHeight, a.y));
    b.x = fmax(0.0, fmin((CGFloat)self.imageWidth, b.x));
    b.y = fmax(0.0, fmin((CGFloat)self.imageHeight, b.y));

    if (self.tool == AgentshotToolBox || self.tool == AgentshotToolRedact) {
        NSRect r = NSMakeRect(fmin(a.x, b.x), fmin(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
        if (r.size.width >= 2.0 && r.size.height >= 2.0) {
            [self recordUndoSnapshot];
            AgentshotShape *shape = [[AgentshotShape alloc] init];
            shape.kind = self.tool == AgentshotToolRedact ? AgentshotShapeRedact : AgentshotShapeBox;
            shape.rect = r;
            shape.colorRGB = self.currentColorRGB;
            shape.redactStyle = self.currentRedactStyle;
            [self.shapes addObject:shape];
        } else {
            NSBeep();
        }
    } else if (self.tool == AgentshotToolArrow) {
        if (hypot(b.x - a.x, b.y - a.y) >= 4.0) {
            [self recordUndoSnapshot];
            AgentshotShape *shape = [[AgentshotShape alloc] init];
            shape.kind = AgentshotShapeArrow;
            shape.p1 = a;
            shape.p2 = b;
            shape.colorRGB = self.currentColorRGB;
            [self.shapes addObject:shape];
        } else {
            NSBeep();
        }
    }
    [self setNeedsDisplay:YES];
}

- (int32_t)applyAnnotationsToHandle:(void *)handle {
    for (NSInteger pass = 0; pass <= 3; pass++) {
        for (AgentshotShape *shape in self.shapes) {
            if ((NSInteger)shape.kind != pass) {
                continue;
            }
            int32_t status = SHOT_OK;
            switch (shape.kind) {
            case AgentshotShapeBox:
                status = shot_image_box_rgb(handle, shape.rect.origin.x, shape.rect.origin.y,
                                            shape.rect.size.width, shape.rect.size.height,
                                            shape.colorRGB);
                break;
            case AgentshotShapeArrow:
                status = shot_image_arrow_rgb(handle, shape.p1.x, shape.p1.y, shape.p2.x, shape.p2.y,
                                              shape.colorRGB);
                break;
            case AgentshotShapeText: {
                NSData *utf8 = [shape.text dataUsingEncoding:NSUTF8StringEncoding];
                status = shot_image_text_rgb(handle, shape.p1.x, shape.p1.y,
                                             (const uint8_t *)utf8.bytes, (uint64_t)utf8.length,
                                             self.fontSize, shape.colorRGB);
                break;
            }
            case AgentshotShapeRedact:
                status = shot_image_redact_ex(handle, shape.rect.origin.x, shape.rect.origin.y,
                                              shape.rect.size.width, shape.rect.size.height,
                                              (int32_t)shape.redactStyle, shape.colorRGB);
                break;
            }
            if (status != SHOT_OK) {
                return status;
            }
        }
    }
    return SHOT_OK;
}

@end

// Shows the annotation editor for an existing shot_image on `screen`. Returns 1 when the user
// accepts (annotations applied to handle in deterministic order), 0 when cancelled, -1 on error.
static int32_t shot_edit_annotations(void *handle, NSScreen *screen, BOOL save_copies) {
    if (handle == NULL) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"annotator handle is null");
        return -1;
    }
    if (screen == nil) {
        shot_fail(SHOT_ERR_INTERNAL, @"annotator has no screen");
        return -1;
    }
    shot_clear();
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        if (!app.isRunning) {
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            [app finishLaunching];
        }

        AgentshotAnnotatorView *view = [[AgentshotAnnotatorView alloc]
            initWithFrame:NSMakeRect(0.0, 0.0, screen.frame.size.width, screen.frame.size.height)
                   handle:handle
               saveCopies:save_copies];
        AgentshotPickerWindow *window = [[AgentshotPickerWindow alloc]
            initWithContentRect:screen.frame
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.level = NSScreenSaverWindowLevel;
        window.opaque = YES;
        window.backgroundColor = [NSColor colorWithCalibratedWhite:0.10 alpha:1.0];
        window.hasShadow = NO;
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary;
        window.contentView = view;
        window.acceptsMouseMovedEvents = YES;

        [app activateIgnoringOtherApps:YES];
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [window invalidateCursorRectsForView:view];
        [[NSCursor crosshairCursor] set];

        while (!view.finished) {
            @autoreleasepool {
                NSEvent *event = [app nextEventMatchingMask:NSEventMaskAny
                                                  untilDate:[NSDate distantFuture]
                                                     inMode:NSDefaultRunLoopMode
                                                    dequeue:YES];
                if (event != nil) {
                    [app sendEvent:event];
                }
            }
        }
        BOOL saved = view.saved;
        [window orderOut:nil];
        [[NSCursor arrowCursor] set];
        if (!saved) {
            return 0;
        }
        int32_t status = [view applyAnnotationsToHandle:handle];
        return status == SHOT_OK ? 1 : -1;
    }
}

// Freezes one display, shows a full-display interactive selection overlay, and returns a cropped
// shot_image handle (+1) on Enter. Returns NULL with out_result->cancelled = 1 on Esc.
void *shot_pick_region(uint32_t display_id, shot_pick_result *out_result, int32_t save_copies) {
    if (out_result == NULL) {
        shot_fail(SHOT_ERR_INVALID_ARG, @"pick result output is null");
        return NULL;
    }
    shot_clear();
    memset(out_result, 0, sizeof(*out_result));
    @autoreleasepool {
        double point_width = 0.0;
        double point_height = 0.0;
        CGImageRef frozen = shot_capture_display_frozen(display_id, 0u, &point_width, &point_height);
        if (frozen == NULL) {
            return NULL;
        }
        NSScreen *screen = nil;
        for (NSScreen *candidate in [NSScreen screens]) {
            NSNumber *number = candidate.deviceDescription[@"NSScreenNumber"];
            if (number != nil && number.unsignedIntValue == display_id) {
                screen = candidate;
                break;
            }
        }
        if (screen == nil) {
            CGImageRelease(frozen);
            shot_fail(SHOT_ERR_NOT_FOUND,
                      [NSString stringWithFormat:@"no screen found for display %u", display_id]);
            return NULL;
        }

        NSApplication *app = [NSApplication sharedApplication];
        if (!app.isRunning) {
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            [app finishLaunching];
        }
        size_t image_w = CGImageGetWidth(frozen);
        size_t image_h = CGImageGetHeight(frozen);
        NSImage *image = [[NSImage alloc] initWithCGImage:frozen size:NSMakeSize((CGFloat)image_w, (CGFloat)image_h)];

        // Collect normal on-screen windows (front-to-back from CGWindowList) in display-local
        // points for click-to-capture and hover highlighting.
        NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
        NSArray *window_info = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        CGRect display_bounds_for_windows = CGDisplayBounds(display_id);
        for (NSDictionary *info in window_info) {
            NSNumber *layer_num = info[(id)kCGWindowLayer];
            if (layer_num == nil || layer_num.intValue != 0) {
                continue;
            }
            NSNumber *wid = info[(id)kCGWindowNumber];
            NSDictionary *bounds_dict = info[(id)kCGWindowBounds];
            if (wid == nil || bounds_dict == nil) {
                continue;
            }
            CGRect wb = CGRectZero;
            if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds_dict, &wb)) {
                continue;
            }
            if (wb.size.width < 8.0 || wb.size.height < 8.0) {
                continue;
            }
            if (!CGRectIntersectsRect(wb, display_bounds_for_windows)) {
                continue;
            }
            NSRect local = NSMakeRect(wb.origin.x - display_bounds_for_windows.origin.x,
                                      wb.origin.y - display_bounds_for_windows.origin.y,
                                      wb.size.width, wb.size.height);
            NSString *app = info[(id)kCGWindowOwnerName];
            if (![app isKindOfClass:NSString.class]) {
                app = @"";
            }
            NSString *title = info[(id)kCGWindowName];
            if (![title isKindOfClass:NSString.class]) {
                title = @"";
            }
            [candidates addObject:@{
                @"id" : wid,
                @"app" : app,
                @"title" : title,
                @"rect" : [NSValue valueWithRect:local],
            }];
        }

        AgentshotPickerView *view = [[AgentshotPickerView alloc]
            initWithFrame:NSMakeRect(0.0, 0.0, screen.frame.size.width, screen.frame.size.height)];
        view.frozenImage = image;
        view.imagePixelSize = CGSizeMake((CGFloat)image_w, (CGFloat)image_h);
        view.hasSelection = NO;
        view.candidateWindows = candidates;

        AgentshotPickerWindow *window = [[AgentshotPickerWindow alloc]
            initWithContentRect:screen.frame
                      styleMask:NSWindowStyleMaskBorderless
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.level = NSScreenSaverWindowLevel;
        window.opaque = YES;
        window.backgroundColor = NSColor.blackColor;
        window.hasShadow = NO;
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary;
        window.contentView = view;
        window.acceptsMouseMovedEvents = YES;

        [app activateIgnoringOtherApps:YES];
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [window invalidateCursorRectsForView:view];
        [[NSCursor crosshairCursor] set];

        // Avoid -runModalForWindow: it drops the window to NSModalPanelWindowLevel (below the
        // system menu bar) for the whole modal session. A manual event loop keeps the overlay at
        // NSScreenSaverWindowLevel so selection can start anywhere, including the menu bar/Dock.
        while (!view.finished) {
            @autoreleasepool {
                NSEvent *event = [app nextEventMatchingMask:NSEventMaskAny
                                                  untilDate:[NSDate distantFuture]
                                                     inMode:NSDefaultRunLoopMode
                                                    dequeue:YES];
                if (event != nil) {
                    [app sendEvent:event];
                }
            }
        }
        NSDictionary *clicked_window = view.clickedWindow;
        BOOL rect_selected = view.hasSelection && clicked_window == nil;
        BOOL confirmed = view.confirmed && (rect_selected || clicked_window != nil);

        NSRect pixel_rect = rect_selected ? [view selectionPixelRect] : NSZeroRect;
        // Do not call -close here: under ARC a closed NSWindow can be released by AppKit while
        // the local strong reference still exists, which over-releases when this scope exits.
        [window orderOut:nil];
        [[NSCursor arrowCursor] set];

        if (!confirmed) {
            CGImageRelease(frozen);
            out_result->cancelled = 1;
            return NULL;
        }
        if (clicked_window != nil) {
            uint32_t window_id = [clicked_window[@"id"] unsignedIntValue];
            NSRect local = [clicked_window[@"rect"] rectValue];
            NSString *app_name = clicked_window[@"app"] ?: @"";
            NSString *window_title = clicked_window[@"title"] ?: @"";
            CGImageRelease(frozen);
            CGRect db = CGDisplayBounds(display_id);
            out_result->target_kind = 1;
            out_result->window_id = window_id;
            out_result->x = db.origin.x + local.origin.x;
            out_result->y = db.origin.y + local.origin.y;
            out_result->width = local.size.width;
            out_result->height = local.size.height;
            shot_copy(out_result->app, sizeof(out_result->app), app_name);
            shot_copy(out_result->title, sizeof(out_result->title), window_title);
            void *window_handle = shot_capture_window_image(window_id, 0u);
            if (window_handle == NULL) {
                return NULL;
            }
            shot_image *window_img = (shot_image *)window_handle;
            int32_t edited = shot_edit_annotations(window_img, screen, save_copies != 0);
            if (edited == 1) {
                return window_img;
            }
            shot_image_free(window_img);
            if (edited == 0) {
                out_result->cancelled = 1;
            }
            return NULL;
        }
        if (pixel_rect.size.width <= 0.0 || pixel_rect.size.height <= 0.0) {
            CGImageRelease(frozen);
            out_result->cancelled = 1;
            return NULL;
        }
        CGImageRef cropped = CGImageCreateWithImageInRect(
            frozen, CGRectMake(pixel_rect.origin.x, pixel_rect.origin.y,
                               pixel_rect.size.width, pixel_rect.size.height));
        CGImageRelease(frozen);
        if (cropped == NULL) {
            shot_fail(SHOT_ERR_CAPTURE, @"could not crop the selected region");
            return NULL;
        }
        CGRect display_bounds = CGDisplayBounds(display_id);
        double sx = screen.frame.size.width > 0.0 ? (double)image_w / (double)screen.frame.size.width : 1.0;
        double sy = screen.frame.size.height > 0.0 ? (double)image_h / (double)screen.frame.size.height : 1.0;
        out_result->x = (double)display_bounds.origin.x + (double)pixel_rect.origin.x / sx;
        out_result->y = (double)display_bounds.origin.y + (double)pixel_rect.origin.y / sy;
        out_result->width = (double)pixel_rect.size.width / sx;
        out_result->height = (double)pixel_rect.size.height / sy;
        double scale = out_result->width > 0.0 ? (double)pixel_rect.size.width / out_result->width : 1.0;
        shot_image *result_img = shot_image_from_owned(cropped, scale);
        if (result_img == NULL) {
            return NULL;
        }
        int32_t edited = shot_edit_annotations(result_img, screen, save_copies != 0);
        if (edited == 1) {
            return result_img;
        }
        shot_image_free(result_img);
        if (edited == 0) {
            out_result->cancelled = 1;
        }
        return NULL;
    }
}

// --- menu bar resident + global hotkey -------------------------------------------------------

typedef struct {
    char directory[1024];
} shot_menubar_info;

@interface AgentshotMenuBarController : NSObject
@property (nonatomic, strong) NSString *directory;
@property (nonatomic, strong) NSString *lastPath;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *revealItem;
@property (nonatomic, assign) BOOL capturing;
- (instancetype)initWithDirectory:(NSString *)directory;
- (void)captureRegion:(id)sender;
- (void)captureFullScreen:(id)sender;
- (void)revealLast:(id)sender;
- (void)quitApp:(id)sender;
@end

@implementation AgentshotMenuBarController

- (instancetype)initWithDirectory:(NSString *)directory {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _directory = directory;
    _lastPath = nil;
    _capturing = NO;

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"agentshot"];
    NSMenuItem *region = [[NSMenuItem alloc] initWithTitle:@"Capture Area…   ⌘⇧2"
                                                    action:@selector(captureRegion:)
                                             keyEquivalent:@""];
    region.target = self;
    [menu addItem:region];

    NSMenuItem *full = [[NSMenuItem alloc] initWithTitle:@"Capture Full Screen"
                                                  action:@selector(captureFullScreen:)
                                           keyEquivalent:@""];
    full.target = self;
    [menu addItem:full];
    [menu addItem:[NSMenuItem separatorItem]];

    _revealItem = [[NSMenuItem alloc] initWithTitle:@"Reveal Last Screenshot"
                                             action:@selector(revealLast:)
                                      keyEquivalent:@""];
    _revealItem.target = self;
    _revealItem.enabled = NO;
    [menu addItem:_revealItem];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit agentshot"
                                                  action:@selector(quitApp:)
                                           keyEquivalent:@""];
    quit.target = self;
    [menu addItem:quit];

    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"camera.viewfinder"
                              accessibilityDescription:@"agentshot"];
    if (icon == nil) {
        icon = [NSImage imageWithSystemSymbolName:@"viewfinder"
                         accessibilityDescription:@"agentshot"];
    }
    if (icon != nil) {
        icon.template = YES;
        _statusItem.button.image = icon;
    } else {
        _statusItem.button.title = @"AS";
    }
    _statusItem.button.toolTip = @"agentshot — Capture Area (⌘⇧2)";
    _statusItem.menu = menu;
    return self;
}

- (NSString *)nextPath {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *base = [NSString stringWithFormat:@"agentshot-%@",
                                                [formatter stringFromDate:[NSDate date]]];
    NSString *path = [self.directory stringByAppendingPathComponent:
                                         [base stringByAppendingString:@".png"]];
    long suffix = 2;
    while ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        path = [self.directory stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"%@-%ld.png", base, suffix]];
        suffix++;
    }
    return path;
}

- (BOOL)deliverHandle:(void *)handle toPath:(NSString *)path {
    NSData *path_data = [path dataUsingEncoding:NSUTF8StringEncoding];
    shot_capture out;
    int32_t rc = shot_image_deliver(handle, SHOT_FLAG_CLIPBOARD, path_data.bytes, path_data.length, &out);
    if (rc != SHOT_OK) {
        fprintf(stderr, "agentshot: %s\n", shot_last_error());
        NSBeep();
        return NO;
    }
    self.lastPath = path;
    self.revealItem.enabled = YES;
    [[NSSound soundNamed:@"Tink"] play];
    return YES;
}

- (void)captureRegion:(id)sender {
    (void)sender;
    if (self.capturing) {
        return;
    }
    self.capturing = YES;
    @autoreleasepool {
        shot_pick_result result;
        memset(&result, 0, sizeof(result));
        void *handle = shot_pick_region(CGMainDisplayID(), &result, 1);
        if (handle != NULL) {
            [self deliverHandle:handle toPath:[self nextPath]];
            shot_image_free(handle);
        } else if (!result.cancelled) {
            fprintf(stderr, "agentshot: %s\n", shot_last_error());
            NSBeep();
        }
    }
    self.capturing = NO;
}

- (void)captureFullScreen:(id)sender {
    (void)sender;
    if (self.capturing) {
        return;
    }
    self.capturing = YES;
    @autoreleasepool {
        uint32_t display_id = CGMainDisplayID();
        void *handle = shot_capture_display_image(display_id, 0u);
        if (handle != NULL) {
            NSScreen *screen = nil;
            for (NSScreen *candidate in [NSScreen screens]) {
                NSNumber *number = candidate.deviceDescription[@"NSScreenNumber"];
                if (number != nil && number.unsignedIntValue == display_id) {
                    screen = candidate;
                    break;
                }
            }
            if (screen == nil) {
                screen = [NSScreen mainScreen];
            }
            int32_t edited = shot_edit_annotations(handle, screen, YES);
            if (edited == 1) {
                [self deliverHandle:handle toPath:[self nextPath]];
            } else if (edited < 0) {
                fprintf(stderr, "agentshot: %s\n", shot_last_error());
                NSBeep();
            }
            shot_image_free(handle);
        } else {
            fprintf(stderr, "agentshot: %s\n", shot_last_error());
            NSBeep();
        }
    }
    self.capturing = NO;
}

- (void)revealLast:(id)sender {
    (void)sender;
    if (self.lastPath != nil) {
        [[NSWorkspace sharedWorkspace]
            activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:self.lastPath]]];
    }
}

- (void)quitApp:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

@end

static AgentshotMenuBarController *g_menu_controller = nil;
static EventHandlerRef g_hotkey_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;

static OSStatus agentshot_hotkey_callback(EventHandlerCallRef next_handler, EventRef event,
                                          void *user_data) {
    (void)next_handler;
    (void)user_data;
    EventHotKeyID hotkey_id;
    memset(&hotkey_id, 0, sizeof(hotkey_id));
    OSStatus err = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                                     sizeof(hotkey_id), NULL, &hotkey_id);
    if (err == noErr && hotkey_id.id == 1u) {
        AgentshotMenuBarController *controller = g_menu_controller;
        if (controller != nil) {
            // Leave the Carbon event dispatch before starting a nested modal session.
            dispatch_async(dispatch_get_main_queue(), ^{
              [controller captureRegion:nil];
            });
        }
    }
    return noErr;
}

int32_t shot_menubar_init(const uint8_t *dir_bytes, uint64_t dir_len, shot_menubar_info *out_info) {
    shot_clear();
    if (out_info == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"menubar info output is null");
    }
    memset(out_info, 0, sizeof(*out_info));
    @autoreleasepool {
        NSString *directory = nil;
        if (dir_len > 0) {
            BOOL had_path = NO;
            directory = shot_decode_path(dir_bytes, dir_len, &had_path);
            if (directory == nil) {
                return shot_fail(SHOT_ERR_INVALID_ARG, @"--dir is not a valid path");
            }
        } else {
            directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Pictures/agentshot"];
        }
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:directory
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:&error]) {
            return shot_fail(SHOT_ERR_INTERNAL,
                             [NSString stringWithFormat:@"could not create %@: %@", directory,
                                                        error.localizedDescription ?: @"unknown error"]);
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        if (g_menu_controller == nil) {
            g_menu_controller = [[AgentshotMenuBarController alloc] initWithDirectory:directory];
        }
        if (g_hotkey_ref == NULL) {
            EventTypeSpec event_type;
            event_type.eventClass = kEventClassKeyboard;
            event_type.eventKind = kEventHotKeyPressed;
            OSStatus err = InstallEventHandler(GetApplicationEventTarget(),
                                               &agentshot_hotkey_callback, 1, &event_type, NULL,
                                               &g_hotkey_handler);
            if (err != noErr) {
                return shot_fail(SHOT_ERR_INTERNAL,
                                 [NSString stringWithFormat:@"could not install hotkey handler (%d)",
                                                            (int)err]);
            }
            EventHotKeyID hotkey_id;
            hotkey_id.signature = 'AGSH';
            hotkey_id.id = 1u;
            err = RegisterEventHotKey((UInt32)kVK_ANSI_2, (UInt32)(cmdKey | shiftKey), hotkey_id,
                                      GetApplicationEventTarget(), 0, &g_hotkey_ref);
            if (err != noErr) {
                g_hotkey_ref = NULL;
                return shot_fail(SHOT_ERR_INTERNAL,
                                 [NSString stringWithFormat:
                                               @"could not register ⌘⇧2 for region capture (%d); "
                                               @"another app may already own it",
                                               (int)err]);
            }
        }
        shot_copy(out_info->directory, sizeof(out_info->directory), directory);
    }
    return SHOT_OK;
}

int32_t shot_menubar_run(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app run];
    }
    return 0;
}

// --- exported helpers for Blood (colors + image metadata) ------------------------------------

typedef struct {
    int32_t width;
    int32_t height;
    double scale;
} shot_image_meta;

int32_t shot_image_meta_get(void *handle, shot_image_meta *out) {
    if (out == NULL) {
        return shot_fail(SHOT_ERR_INVALID_ARG, @"image metadata output is null");
    }
    shot_clear();
    shot_image *img = shot_image_of(handle);
    if (img == NULL) {
        return shot_status;
    }
    out->width = (int32_t)img->width;
    out->height = (int32_t)img->height;
    out->scale = img->scale;
    return SHOT_OK;
}

int32_t shot_image_box_color(void *handle, double x, double y, double width, double height,
                             uint32_t rgb) {
    return shot_image_box_rgb(handle, x, y, width, height, rgb);
}

int32_t shot_image_arrow_color(void *handle, double x1, double y1, double x2, double y2,
                               uint32_t rgb) {
    return shot_image_arrow_rgb(handle, x1, y1, x2, y2, rgb);
}

int32_t shot_image_text_color(void *handle, double x, double y, const uint8_t *text_bytes,
                              uint64_t text_len, double font_size, uint32_t rgb) {
    return shot_image_text_rgb(handle, x, y, text_bytes, text_len, font_size, rgb);
}
