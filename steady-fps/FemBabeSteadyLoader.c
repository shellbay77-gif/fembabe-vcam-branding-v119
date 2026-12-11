// FemBabeSteadyLoader - part of the FemBabe package (same .deb).
//
// FemBabeSteadyFPS (the >= 30 fps hold while injecting) is filtered to processes that have AVFoundation
// loaded at launch. Most third-party apps (DoorDash, banking/ID apps, ...) load the camera framework
// later, when the camera screen opens, so the tweak loader never injected SteadyFPS there and their
// camera kept its "may drop to 15 fps in low light" setting (injected stream ~20 fps).
//
// This loader is injected into every app (UIKit filter) and links only CoreFoundation/libSystem. It is
// inert until the app itself loads AVFoundation or AVFCapture, then dlopen()s the unchanged
// FemBabeSteadyFPS.dylib from its own folder (off the dyld lock), which installs its startRunning hook
// before the app starts its capture session. Apps that never use the camera never load anything extra.
// Never runs in SpringBoard or outside .app bundles (no daemons, no extensions).
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

static char gSteadyPath[PATH_MAX];
static atomic_int gRequested;

// Loaded / retrying / gave up. A failed dlopen is retried a few times (0.5 s apart) and logged once.
static atomic_int gAttempts;
static void loadSteady(void *unused) {
    (void)unused;
    if (dlopen(gSteadyPath, RTLD_NOW)) return;
    int attempt = atomic_fetch_add(&gAttempts, 1) + 1;
    if (attempt < 4) {
        dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                         dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, loadSteady);
        return;
    }
    os_log_error(OS_LOG_DEFAULT, "FemBabeSteadyLoader: could not load %{public}s: %{public}s", gSteadyPath, dlerror());
}

static void imageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (atomic_load(&gRequested)) return;
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "/AVFCapture.framework/") && !strstr(info.dli_fname, "/AVFoundation.framework/AVFoundation"))
        return;
    if (atomic_exchange(&gRequested, 1)) return;
    // Not inside the dyld callback: dlopen from a queue once this image load has finished.
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, loadSteady);
}

static int isAppProcess(void) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (!bundle) return 0;
    CFStringRef ident = CFBundleGetIdentifier(bundle);
    if (ident && CFStringCompare(ident, CFSTR("com.apple.springboard"), 0) == kCFCompareEqualTo) return 0;
    CFURLRef url = CFBundleCopyBundleURL(bundle);
    if (!url) return 0;
    char path[PATH_MAX];
    Boolean ok = CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof path);
    CFRelease(url);
    if (!ok) return 0;
    size_t n = strlen(path);
    return n > 4 && strcmp(path + n - 4, ".app") == 0;
}

__attribute__((constructor)) static void FBSteadyLoaderInit(void) {
    if (!isAppProcess()) return;
    Dl_info self;
    if (!dladdr((const void *)&gRequested, &self) || !self.dli_fname) return;
    const char *slash = strrchr(self.dli_fname, '/');
    if (!slash) return;
    size_t dir = (size_t)(slash - self.dli_fname) + 1;
    static const char name[] = "FemBabeSteadyFPS.dylib";
    if (dir + sizeof name > sizeof gSteadyPath) return;
    memcpy(gSteadyPath, self.dli_fname, dir);
    memcpy(gSteadyPath + dir, name, sizeof name);
    if (access(gSteadyPath, R_OK) != 0) return;
    // Called for every image already loaded too, so an app that linked AVFoundation from launch is covered.
    _dyld_register_func_for_add_image(imageAdded);
}
