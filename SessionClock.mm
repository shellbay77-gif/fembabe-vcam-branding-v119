#import "SessionClock.h"
#import "SessionClockProtocol.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <notify.h>
#import <objc/message.h>
#include <math.h>

static NSTimer *guardTimer;
static NSURLSession *validationSession;
static NSString *guardUsername;
static NSString *guardExpiration;
static __weak UIViewController *guardController;
static __weak UILabel *remainingLabel;
static NSString *remainingPrefix;
static NSString *remainingSuffix;
static BOOL remainingChinese;
static double licenseDeadline;
static double validationDeadline;
static double pendingDeadline;
static double nextValidation;
static NSUInteger generation;
static BOOL requestPending;
static BOOL shuttingDown;
static int leaseToken;
static BOOL leaseRegistered;

static void FemBabePublishValidationLease(NSTimeInterval seconds) {
    if (!leaseRegistered) {
        leaseRegistered = notify_register_check("com.fembabe.vcam.validation.lease", &leaseToken) == NOTIFY_STATUS_OK;
    }
    if (!leaseRegistered) return;
    uint64_t milliseconds = (uint64_t)floor(MAX(0, MIN(seconds, 60)) * 1000);
    if (notify_set_state(leaseToken, milliseconds) == NOTIFY_STATUS_OK)
        notify_post("com.fembabe.vcam.validation.lease");
}

static double FemBabeMonotonicTime(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&timebase); });
    // Includes sleep; changing Date & Time cannot rewind this counter.
    return (double)mach_continuous_time() * timebase.numer / timebase.denom / 1e9;
}

static NSString *FemBabeAuthString(const char *name) {
    NSString *(*function)(void) = (NSString *(*)(void))dlsym(RTLD_DEFAULT, name);
    NSString *value = function ? function() : nil;
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static BOOL FemBabeHasSession(void) {
    bool (*function)(void) = (bool (*)(void))dlsym(RTLD_DEFAULT, "vcam_auth_has_live_session");
    return function && function();
}

static void FemBabeGuardPublishOff(void) {
    FemBabePublishValidationLease(0);
    Class cls = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singleton = NSSelectorFromString(@"sharedInstance");
    if ([cls respondsToSelector:singleton]) {
        id engine = ((id (*)(id, SEL))objc_msgSend)(cls, singleton);
        SEL setLive = NSSelectorFromString(@"setLive:");
        if ([engine respondsToSelector:setLive])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, setLive, NO);
    }
    notify_post("com.x.obsvcamera.live.off");
}

static void FemBabeResetGuard(void) {
    generation++;
    guardUsername = nil;
    guardExpiration = nil;
    licenseDeadline = validationDeadline = pendingDeadline = nextValidation = 0;
    requestPending = NO;
    remainingLabel = nil;
    remainingPrefix = remainingSuffix = nil;
}

static void FemBabeFindRemainingLabel(UIView *view) {
    if (remainingLabel) return;
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        NSString *text = label.text;
        for (NSString *pending in @[@"Validating session…", @"正在验证会话…"]) {
            NSRange range = [text rangeOfString:pending];
            if (text && range.location != NSNotFound) {
                remainingLabel = label;
                remainingPrefix = [text substringToIndex:range.location];
                remainingSuffix = [text substringFromIndex:NSMaxRange(range)];
                remainingChinese = [pending isEqualToString:@"正在验证会话…"];
                return;
            }
        }
    }
    for (UIView *child in view.subviews) FemBabeFindRemainingLabel(child);
}

static void FemBabeRefreshRemainingLabel(void) {
    UIViewController *controller = guardController;
    if (!controller.isViewLoaded || !controller.view.window) return;
    if (!remainingLabel.window) {
        remainingLabel = nil;
        FemBabeFindRemainingLabel(controller.view);
    }
    if (!remainingLabel) return;
    NSString *text = FemBabeSessionGuardRemainingText(guardExpiration, remainingChinese);
    if (text) remainingLabel.text = [NSString stringWithFormat:@"%@%@%@",
                                    remainingPrefix ?: @"", text, remainingSuffix ?: @""];
}

static void FemBabeEndGuardSession(void) {
    if (shuttingDown) return;
    shuttingDown = YES;
    FemBabeGuardPublishOff();
    UIViewController *controller = guardController;
    if ([controller respondsToSelector:@selector(logout:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, @selector(logout:), nil);
    } else {
        void (*logout)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "vcam_auth_logout");
        if (logout) logout();
    }
    FemBabeResetGuard();
    shuttingDown = NO;
}

static void FemBabeValidateSession(void) {
    if (requestPending || !guardUsername.length) return;
    if (!validationSession) {
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForRequest = 10;
        config.timeoutIntervalForResource = 12;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        validationSession = [NSURLSession sessionWithConfiguration:config];
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://v.fembabe.org/api/vcam/heartbeat"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"username": guardUsername}
                                                       options:0 error:nil];
    requestPending = YES;
    NSUInteger requestGeneration = generation;
    double started = FemBabeMonotonicTime();
    [[validationSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *reply = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (requestGeneration != generation || !guardUsername.length) return;
            requestPending = NO;
            nextValidation = FemBabeMonotonicTime() + 5;
            if (error || ![response isKindOfClass:NSHTTPURLResponse.class] ||
                ((NSHTTPURLResponse *)response).statusCode != 200 ||
                ![reply isKindOfClass:NSDictionary.class]) return;
            if ([reply[@"ok"] isKindOfClass:NSNumber.class] && ![reply[@"ok"] boolValue]) {
                FemBabeEndGuardSession();
                return;
            }
            SecKeyRef key = FemBabeCreateServerVerificationKey();
            NSTimeInterval remaining = 0;
            BOOL verified = FemBabeValidateHeartbeat(reply, key, &remaining);
            if (key) CFRelease(key);
            if (!verified) return; // Invalid replies cannot extend either deadline.
            if (![reply[@"expireAt"] isEqualToString:guardExpiration]) {
                FemBabeEndGuardSession();
                return;
            }
            double candidate = started + remaining; // Deduct the whole network round trip.
            licenseDeadline = licenseDeadline > 0 ? MIN(licenseDeadline, candidate) : candidate;
            validationDeadline = MIN(licenseDeadline, FemBabeMonotonicTime() + 60);
            FemBabePublishValidationLease(validationDeadline - FemBabeMonotonicTime());
            nextValidation = FemBabeMonotonicTime() + 20;
            pendingDeadline = 0;
            FemBabeRefreshRemainingLabel();
        });
    }] resume];
}

static void FemBabePollSession(void) {
    NSString *username = FemBabeAuthString("vcam_auth_username");
    NSString *expiration = FemBabeAuthString("vcam_auth_session_exp");
    if (!FemBabeHasSession() || !username.length || !expiration.length) {
        if (guardUsername) { FemBabeGuardPublishOff(); FemBabeResetGuard(); }
        return;
    }
    double now = FemBabeMonotonicTime();
    if (![username isEqualToString:guardUsername] || ![expiration isEqualToString:guardExpiration]) {
        FemBabeResetGuard();
        guardUsername = [username copy];
        guardExpiration = [expiration copy];
        pendingDeadline = now + 15;
        FemBabeGuardPublishOff();
    }
    if ((licenseDeadline > 0 && now >= licenseDeadline) ||
        (validationDeadline > 0 && now >= validationDeadline) ||
        (pendingDeadline > 0 && now >= pendingDeadline)) {
        FemBabeEndGuardSession();
        return;
    }
    if (!requestPending && now >= nextValidation) FemBabeValidateSession();
    FemBabeRefreshRemainingLabel();
}

void FemBabeStartSessionGuard(UIViewController *controller) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FemBabeStartSessionGuard(controller); });
        return;
    }
    if (controller) guardController = controller;
    if (!guardTimer) {
        guardTimer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(__unused NSTimer *timer) {
            FemBabePollSession();
        }];
        [[NSRunLoop mainRunLoop] addTimer:guardTimer forMode:NSRunLoopCommonModes];
    }
    FemBabePollSession();
}

BOOL FemBabeSessionGuardAllowsLive(void) {
    double now = FemBabeMonotonicTime();
    return guardUsername.length && licenseDeadline > now && validationDeadline > now;
}

NSString *FemBabeSessionGuardRemainingText(NSString *expiration, BOOL chinese) {
    if (!NSThread.isMainThread || !guardUsername.length || ![expiration isEqualToString:guardExpiration]) return nil;
    if (licenseDeadline <= 0) return chinese ? @"正在验证会话…" : @"Validating session…";
    long long seconds = (long long)ceil(MAX(0, licenseDeadline - FemBabeMonotonicTime()));
    NSString *duration;
    if (seconds >= 86400) {
        duration = [NSString stringWithFormat:chinese ? @"%lld天 %lld小时" : @"%lldd %lldh", seconds / 86400, (seconds % 86400) / 3600];
    } else if (seconds >= 3600) {
        duration = [NSString stringWithFormat:chinese ? @"%lld小时 %lld分钟" : @"%lldh %lldm", seconds / 3600, (seconds % 3600) / 60];
    } else if (seconds >= 60) {
        duration = [NSString stringWithFormat:chinese ? @"%lld分钟" : @"%lldm", seconds / 60];
    } else {
        duration = chinese ? @"<1分钟" : @"<1m";
    }
    return [NSString stringWithFormat:chinese ? @"到期倒计时：%@" : @"Expires in: %@", duration];
}
