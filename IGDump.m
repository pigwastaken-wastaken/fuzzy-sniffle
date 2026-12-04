// IGDump.m — inject into a sideloaded Instagram (e.g. XInstagram) to export YOUR OWN DMs.
//
// Two capture paths, no class names needed (safe against obfuscation):
//   1. Passive: hook +[NSJSONSerialization JSONObjectWithData:options:error:] and save any
//      response body that looks like a direct thread / inbox page. Zero effort: scroll
//      your chats, everything the app loads is captured.
//   2. Active: a "DM" button that paginates the inbox + every thread through the app's
//      own cookies and saves each page. No manual scrolling, no proxy, no pinning issues
//      because the requests come from inside the app.
//
// Output: <app>/Documents/IGDump/*.json  (+ dump.log)
// Long-press the button to hand every file to the iOS share sheet ("Save to Files").
//
// Build: see Makefile. Injection: TrollFools (or Azule/cyan).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <stdarg.h>
#import <string.h>

static NSString *const kDumpFolder = @"IGDump";
static NSString *const kAppID = @"936619743392459";   // public web/app id
static NSString *const kASBD  = @"129477";
static const NSTimeInterval kMinDelay = 2.0;
static const NSTimeInterval kMaxDelay = 6.0;
static const NSUInteger kMaxPagesPerThread = 400;     // ~8000 messages

static dispatch_queue_t gQ;
static BOOL gRunning = NO;
static BOOL gSkipCapture = NO;
static NSUInteger gSeq = 0;
static NSMutableArray<NSString *> *gIDs;
static NSUInteger gIdx = 0;

static UILabel *gStatus;
static UIButton *gBtn;

@class IGDControl;

// ------------------------------------------------------------------ helpers

static NSString *IGDDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        dir = [docs stringByAppendingPathComponent:kDumpFolder];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    return dir;
}

static void IGDLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[IGDump] %@", msg);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSString *path = [IGDDir() stringByAppendingPathComponent:@"dump.log"];
    FILE *f = fopen(path.fileSystemRepresentation, "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); }
}

static NSString *IGDSetStatus(NSString *text) {
    IGDLog(@"%@", text);
    dispatch_async(dispatch_get_main_queue(), ^{
        gStatus.text = [NSString stringWithFormat:@"DM: %@", text];
    });
    return text;
}

static const uint8_t *IGDFind(const uint8_t *hay, size_t n, const char *needle) {
    size_t m = strlen(needle);
    if (!hay || n < m || m == 0) return NULL;
    for (size_t i = 0; i + m <= n; i++) {
        if (hay[i] == (const uint8_t)needle[0] && memcmp(hay + i, needle, m) == 0) return hay + i;
    }
    return NULL;
}

static NSString *IGDThreadID(const uint8_t *b, size_t n) {
    const uint8_t *p = IGDFind(b, n, "\"thread_id\"");
    if (!p) return nil;
    p += strlen("\"thread_id\"");
    while (p < b + n && (*p == ':' || *p == ' ' || *p == '"')) p++;
    size_t off = (size_t)(p - b), len = 0;
    while (off + len < n && b[off + len] >= '0' && b[off + len] <= '9' && len < 32) len++;
    if (len < 5) return nil;
    return [[NSString alloc] initWithBytes:(b + off) length:len encoding:NSUTF8StringEncoding];
}

static NSString *IGDSave(NSData *data, NSString *kind, NSString *tid) {
    if (!data.length) return nil;
    gSeq++;
    unsigned long long ms = (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSString *name = [NSString stringWithFormat:@"%@_%llu_%04lu_%@.json", kind, ms,
                      (unsigned long)gSeq, tid.length ? tid : @"x"];
    NSString *path = [IGDDir() stringByAppendingPathComponent:name];
    [data writeToFile:path atomically:YES];
    return path;
}

// ------------------------------------------------------------------ passive capture

static IMP gOrigJSON;

static id IGDJSON(id self, SEL _cmd, NSData *data, NSJSONReadingOptions opt, NSError **err) {
    id result = ((id (*)(id, SEL, NSData *, NSJSONReadingOptions, NSError **))gOrigJSON)(self, _cmd, data, opt, err);

    if (gSkipCapture || data.length < 512 || data.length > 24 * 1024 * 1024) return result;
    const uint8_t *b = data.bytes;
    size_t n = data.length, m = MIN(n, (size_t)8192);
    BOOL thread = IGDFind(b, m, "\"thread_id\"") && (IGDFind(b, m, "\"items\"") || IGDFind(b, m, "\"has_older\""));
    BOOL inbox  = IGDFind(b, m, "\"threads\"") && IGDFind(b, m, "\"has_older\"");
    BOOL items  = IGDFind(b, m, "\"item_type\"") && IGDFind(b, m, "\"user_id\"");
    if (!thread && !inbox && !items) return result;

    NSData *copy = [data copy];
    dispatch_async(gQ, ^{
        NSString *tid = thread ? IGDThreadID(copy.bytes, copy.length) : nil;
        NSString *p = IGDSave(copy, inbox ? @"inbox" : @"thread", tid);
        if (p) IGDLog(@"captured %@", p.lastPathComponent);
    });
    return result;
}

static NSDictionary *IGDDecode(NSData *data) {
    gSkipCapture = YES;
    id j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    gSkipCapture = NO;
    return [j isKindOfClass:[NSDictionary class]] ? j : nil;
}

// ------------------------------------------------------------------ networking

static NSString *IGDCookie(NSString *name) {
    for (NSHTTPCookie *c in [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies]) {
        if ([c.name isEqualToString:name]) return c.value;
    }
    return nil;
}

static NSString *IGDUserAgent(void) {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"300.0.0";
    return [NSString stringWithFormat:
            @"Instagram %@ (iPhone14,3; iOS %@; en_US; en-US; scale=3.00; 1284x2778; 500000000)",
            ver, [[UIDevice currentDevice] systemVersion]];
}

static NSURLSession *IGDSession(void) {
    static NSURLSession *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.HTTPCookieStorage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
        cfg.HTTPShouldSetCookies = YES;
        cfg.timeoutIntervalForRequest = 45;
        cfg.timeoutIntervalForResource = 90;
        s = [NSURLSession sessionWithConfiguration:cfg];
    });
    return s;
}

static NSString *IGDEscape(NSString *s) {
    return [s stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: s;
}

static void IGDGET(NSString *url, void (^done)(NSData *data, NSInteger status)) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.timeoutInterval = 45;
    [req setValue:kAppID forHTTPHeaderField:@"X-IG-App-ID"];
    [req setValue:kASBD  forHTTPHeaderField:@"X-ASBD-ID"];
    [req setValue:@"0"    forHTTPHeaderField:@"X-IG-WWW-Claim"];
    [req setValue:@"XMLHttpRequest" forHTTPHeaderField:@"X-Requested-With"];
    [req setValue:@"en-US,en;q=0.9" forHTTPHeaderField:@"Accept-Language"];
    [req setValue:IGDUserAgent() forHTTPHeaderField:@"User-Agent"];
    NSString *csrf = IGDCookie(@"csrftoken");
    if (csrf) [req setValue:csrf forHTTPHeaderField:@"X-CSRFToken"];
    [[IGDSession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSInteger st = [(NSHTTPURLResponse *)r statusCode];
        if (e) IGDLog(@"net error %@ (%@)", url, e.localizedDescription);
        dispatch_async(gQ, ^{ done(d, st); });
    }] resume];
}

static void IGDAfter(NSTimeInterval sec, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), gQ, block);
}

static NSTimeInterval IGDRand(void) {
    return kMinDelay + ((double)arc4random_uniform(1000) / 1000.0) * (kMaxDelay - kMinDelay);
}

// ------------------------------------------------------------------ pager

static void IGDStart(void);
static void IGDListInbox(NSString *cursor);
static void IGDNextThread(void);
static void IGDFetchThread(NSString *tid, NSString *cursor, NSUInteger page);

static void IGDFinish(NSString *reason) {
    gRunning = NO;
    IGDSetStatus(reason);
    NSString *msg = [NSString stringWithFormat:@"%@\n%lu JSON files in Documents/%@.\n\nLong-press the DM button to save them (share sheet -> Save to Files), or pull them with Filza/SSH.", reason, (unsigned long)gSeq, kDumpFolder];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"DM dump" message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        UIViewController *vc = [[[UIApplication sharedApplication] keyWindow] rootViewController];
        while (vc.presentedViewController) vc = vc.presentedViewController;
        [vc presentViewController:a animated:YES completion:nil];
    });
}

static void IGDStart(void) {
    if (gRunning) { IGDSetStatus(@"already running"); return; }
    gRunning = YES;
    gIDs = [NSMutableArray array];
    gIdx = 0;
    IGDSetStatus(@"starting");
    if (!IGDCookie(@"sessionid")) {
        IGDFinish(@"no sessionid cookie visible - use passive capture (scroll chats)");
        return;
    }
    IGDListInbox(nil);
}

static void IGDListInbox(NSString *cursor) {
    if (!gRunning) return;
    NSMutableString *u = [NSMutableString stringWithString:
        @"https://i.instagram.com/api/v1/direct_v2/inbox/?visual_message_return_type=unseen"
        @"&thread_message_limit=20&persistentBadging=true&limit=20&is_prefetching=false"];
    if (cursor.length) [u appendFormat:@"&cursor=%@", IGDEscape(cursor)];
    IGDSetStatus([NSString stringWithFormat:@"inbox, %lu threads so far", (unsigned long)gIDs.count]);
    IGDGET(u, ^(NSData *data, NSInteger status) {
        if (!gRunning) return;
        if (status != 200 || !data.length) { IGDFinish([NSString stringWithFormat:@"inbox HTTP %ld", (long)status]); return; }
        IGDSave(data, @"inbox", nil);
        NSDictionary *j = IGDDecode(data);
        NSDictionary *inbox = j[@"inbox"];
        if (![inbox isKindOfClass:[NSDictionary class]]) { IGDFinish(@"inbox payload not JSON"); return; }
        for (NSDictionary *t in inbox[@"threads"]) {
            if (t[@"thread_id"]) [gIDs addObject:[t[@"thread_id"] description]];
        }
        id next = inbox[@"next_cursor"] ?: inbox[@"oldest_cursor"];
        if ([inbox[@"has_older"] boolValue] && next) {
            IGDAfter(IGDRand(), ^{ IGDListInbox([next description]); });
        } else {
            IGDSetStatus([NSString stringWithFormat:@"%lu threads", (unsigned long)gIDs.count]);
            IGDAfter(1.0, ^{ IGDNextThread(); });
        }
    });
}

static void IGDNextThread(void) {
    if (!gRunning) return;
    if (gIdx >= gIDs.count) { IGDFinish(@"done"); return; }
    NSString *tid = gIDs[gIdx++];
    IGDSetStatus([NSString stringWithFormat:@"thread %lu/%lu", (unsigned long)gIdx, (unsigned long)gIDs.count]);
    IGDAfter(IGDRand(), ^{ IGDFetchThread(tid, nil, 1); });
}

static void IGDFetchThread(NSString *tid, NSString *cursor, NSUInteger page) {
    if (!gRunning) return;
    NSMutableString *u = [NSMutableString stringWithFormat:
        @"https://i.instagram.com/api/v1/direct_v2/threads/%@/?limit=20&direction=older", tid];
    if (cursor.length) [u appendFormat:@"&cursor=%@", IGDEscape(cursor)];
    IGDGET(u, ^(NSData *data, NSInteger status) {
        if (!gRunning) return;
        if (status != 200 || !data.length) {
            IGDLog(@"thread %@ page %lu HTTP %ld - skipping", tid, (unsigned long)page, (long)status);
            IGDAfter(IGDRand(), ^{ IGDNextThread(); });
            return;
        }
        IGDSave(data, @"thread", tid);
        NSDictionary *j = IGDDecode(data);
        NSDictionary *th = j[@"thread"];
        BOOL more = [th[@"has_older"] boolValue];
        id next = th[@"oldest_cursor"];
        if (more && next && page < kMaxPagesPerThread) {
            IGDSetStatus([NSString stringWithFormat:@"thread %lu/%lu p%lu", (unsigned long)gIdx, (unsigned long)gIDs.count, (unsigned long)(page + 1)]);
            IGDAfter(IGDRand(), ^{ IGDFetchThread(tid, [next description], page + 1); });
        } else {
            IGDAfter(IGDRand(), ^{ IGDNextThread(); });
        }
    });
}

// ------------------------------------------------------------------ UI

@interface IGDControl : NSObject
@end

static UIViewController *IGDTopVC(void) {
    UIWindow *key = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) { key = w; break; }
    }
    UIViewController *vc = key.rootViewController ?: [[[UIApplication sharedApplication] windows] firstObject].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

@implementation IGDControl

+ (void)installIfNeeded {
    if (gBtn.superview) return;
    UIWindow *w = nil;
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        if (win.windowLevel == UIWindowLevelNormal && !win.isHidden) { w = win; break; }
    }
    if (!w) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self installIfNeeded]; }); return; }

    CGFloat y = 110;
    gBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    gBtn.frame = CGRectMake(8, y, 46, 46);
    gBtn.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    gBtn.layer.cornerRadius = 23;
    gBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [gBtn setTitle:@"DM" forState:UIControlStateNormal];
    [gBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gBtn addTarget:self action:@selector(tap:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPress:)];
    [gBtn addGestureRecognizer:lp];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
    [gBtn addGestureRecognizer:pan];
    [w addSubview:gBtn];

    gStatus = [[UILabel alloc] initWithFrame:CGRectMake(60, y + 12, MIN(320, w.bounds.size.width - 70), 22)];
    gStatus.font = [UIFont systemFontOfSize:10];
    gStatus.textColor = [UIColor colorWithWhite:1 alpha:0.85];
    gStatus.backgroundColor = [UIColor clearColor];
    gStatus.text = @"DM: idle (tap = dump, long-press = save files)";
    gStatus.userInteractionEnabled = NO;
    [w addSubview:gStatus];

    IGDLog(@"button installed");
}

+ (void)tap:(UIButton *)b {
    IGDSetStatus(@"tap received");
    dispatch_async(gQ, ^{ IGDStart(); });
}

+ (void)pan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:g.view.superview];
    g.view.center = CGPointMake(g.view.center.x + t.x, g.view.center.y + t.y);
    gStatus.frame = CGRectMake(g.view.frame.origin.x + 52, g.view.frame.origin.y + 12, gStatus.frame.size.width, gStatus.frame.size.height);
    [g setTranslation:CGPointZero inView:g.view.superview];
}

+ (void)longPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:IGDDir() error:NULL];
    for (NSString *f in [files sortedArrayUsingSelector:@selector(compare:)]) {
        if ([f hasSuffix:@".json"]) [urls addObject:[NSURL fileURLWithPath:[IGDDir() stringByAppendingPathComponent:f]]];
    }
    if (!urls.count) { IGDSetStatus(@"nothing saved yet"); return; }
    if (urls.count > 150) {   // keep the share sheet sane
        urls = [[urls subarrayWithRange:NSMakeRange(0, 150)] mutableCopy];
        IGDSetStatus(@"sharing first 150 files");
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
        avc.popoverPresentationController.sourceView = gBtn;
        [IGDTopVC() presentViewController:avc animated:YES completion:nil];
    });
}

@end

// ------------------------------------------------------------------ boot

__attribute__((constructor)) static void IGDInit(void) {
    gQ = dispatch_queue_create("com.igdump.worker", DISPATCH_QUEUE_SERIAL);
    Method m = class_getClassMethod(objc_getClass("NSJSONSerialization"),
                                    @selector(JSONObjectWithData:options:error:));
    if (m) {
        gOrigJSON = method_getImplementation(m);   // must be captured first
        method_setImplementation(m, (IMP)IGDJSON);
    }
    IGDLog(@"loaded (json hook %@)", m ? @"ok" : @"FAILED");
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                     object:nil queue:[NSOperationQueue mainQueue]
                                                 usingBlock:^(NSNotification *note) {
        [IGDControl installIfNeeded];
    }];
}
