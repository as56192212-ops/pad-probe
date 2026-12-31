// pad_probe.m —— 手柄探针 dylib（第一阶段：只做诊断，不改游戏逻辑）
// 目标：1) 确认 iOS 是否把「冰原狼2」识别为 GCController
//      2) 打印游戏视图层级，找出真正的触摸入口类（GLView 之类）
//      3) 打印这些类里所有 touch/pad 相关方法名
//      4) 打印手柄摇杆/按键实时值
// 日志写到 App 的 Documents/pad_probe.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>

static NSString *gLogPath = nil;
static double gLastLog = 0;

static void PL(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", [NSDate date].timeIntervalSince1970, s];
    NSLog(@"[padprobe] %@", s);
    if (!gLogPath) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) {
        [line writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil];
    } else {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } @catch (NSException *e) { }
    }
}

static void dumpView(UIView *v, int depth) {
    NSString *pad = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    PL(@"%@%@ frame=%@ hidden=%d", pad, NSStringFromClass([v class]), NSStringFromCGRect(v.frame), (int)v.hidden);
    for (UIView *s in v.subviews) dumpView(s, depth + 1);
}

static void dumpMethodsOnly(Class c);

static void dumpMethods(Class c, NSString *filter) {
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *sel = NSStringFromSelector(method_getName(ms[i]));
        NSString *low = sel.lowercaseString;
        BOOL hit = [low containsString:filter] || [low containsString:@"touch"] ||
                   [low containsString:@"input"] || [low containsString:@"pad"] ||
                   [low containsString:@"stick"] || [low containsString:@"key"];
        if (hit) PL(@"    %@ -> %@", NSStringFromClass(c), sel);
    }
    free(ms);
    Class super = class_getSuperclass(c);
    int guard = 0;
    while (super && super != [NSObject class] && guard++ < 4) {
        dumpMethodsOnly(super);
        super = class_getSuperclass(super);
    }
}

static void dumpMethodsOnly(Class c) {
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *sel = NSStringFromSelector(method_getName(ms[i]));
        NSString *low = sel.lowercaseString;
        if ([low containsString:@"touch"] || [low containsString:@"input"] || [low containsString:@"pad"])
            PL(@"    %@ -> %@", NSStringFromClass(c), sel);
    }
    free(ms);
}

static void startPoll(void) {
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        NSArray *cs = [GCController controllers];
        if (cs.count == 0) {
            double now = [NSDate date].timeIntervalSince1970;
            if (now - gLastLog > 10.0) { gLastLog = now; PL(@"poll: 0 controllers"); }
            return;
        }
        GCController *c = cs.firstObject;
        GCExtendedGamepad *p = c.extendedGamepad;
        if (!p) { PL(@"controller has no extendedGamepad profile"); return; }
        double x = p.leftThumbstick.xAxis.value;
        double y = p.leftThumbstick.yAxis.value;
        double rx = p.rightThumbstick.xAxis.value;
        double ry = p.rightThumbstick.yAxis.value;
        BOOL any = p.buttonA.isPressed || p.buttonB.isPressed || p.buttonX.isPressed || p.buttonY.isPressed ||
                   p.leftShoulder.isPressed || p.rightShoulder.isPressed ||
                   p.leftTrigger.isPressed || p.rightTrigger.isPressed ||
                   p.buttonMenu.isPressed;
        static double lx = 0, ly = 0; static BOOL la = NO;
        if (fabs(x - lx) + fabs(y - ly) > 0.03 || any != la) {
            PL(@"pad L=(%.2f,%.2f) R=(%.2f,%.2f) A=%d B=%d X=%d Y=%d L1=%d R1=%d L2=%.2f R2=%.2f",
               x, y, rx, ry, (int)p.buttonA.isPressed, (int)p.buttonB.isPressed,
               (int)p.buttonX.isPressed, (int)p.buttonY.isPressed,
               (int)p.leftShoulder.isPressed, (int)p.rightShoulder.isPressed,
               p.leftTrigger.value, p.rightTrigger.value);
            lx = x; ly = y; la = any;
        }
    }];
}

__attribute__((constructor)) static void pad_probe_init(void) {
    @autoreleasepool {
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [docs stringByAppendingPathComponent:@"pad_probe.log"];
        PL(@"======== pad_probe 启动 ========");
        PL(@"iOS=%@ model=%@", [[UIDevice currentDevice] systemVersion], [[UIDevice currentDevice] model]);
        PL(@"GCController 可用=%@", NSClassFromString(@"GCController") ? @"YES" : @"NO");

        [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *n) {
            GCController *c = n.object;
            PL(@"手柄已连接: vendor=%@ profile=%@ extended=%d",
               c.vendorName, NSStringFromClass([c class]), c.extendedGamepad != nil);
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidDisconnectNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *n) {
            PL(@"手柄断开: %@", n.object);
        }];

        dispatch_async(dispatch_get_main_queue(), ^{
            PL(@"当前已知手柄数=%lu", (unsigned long)[GCController controllers].count);
            [GCController startWirelessControllerDiscoveryWithCompletionHandler:^{
                PL(@"无线手柄搜索结束，手柄数=%lu", (unsigned long)[GCController controllers].count);
            }];
            startPoll();
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            PL(@"======== 视图层级 ========");
            UIWindow *key = nil;
            for (UIWindow *w in [UIApplication sharedApplication].windows) if (w.isKeyWindow) { key = w; break; }
            if (!key) key = [UIApplication sharedApplication].windows.firstObject;
            if (!key) { PL(@"没有拿到 window"); return; }
            dumpView(key, 0);

            PL(@"======== 可疑类方法 ========");
            NSMutableSet *classes = [NSMutableSet set];
            __block void (^walk)(UIView *, int);
            walk = ^(UIView *v, int d) {
                [classes addObject:NSStringFromClass([v class])];
                for (UIView *sub in v.subviews) walk(sub, d + 1);
            };
            walk(key, 0);
            for (NSString *cn in classes) {
                Class c = NSClassFromString(cn);
                if (!c) continue;
                NSString *low = cn.lowercaseString;
                if ([low containsString:@"gl"] || [low containsString:@"view"] || [low containsString:@"render"])
                    dumpMethods(c, @"");
            }
            PL(@"======== 探针结束，日志在 Documents/pad_probe.log ========");
        });
    }
}
