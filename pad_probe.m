// pad_probe.m —— 手柄探针 dylib（v2：运行时 dlopen GameController，避免符号缺失导致启动崩溃）
// 目标：1) 确认 iOS 是否把「冰原狼2」识别为 GCController
//      2) 打印游戏视图层级，找出真正的触摸入口类（GLView 之类）
//      3) 打印这些类里所有 touch/pad 相关方法名
//      4) 打印手柄摇杆/按键实时值
// 日志写到 App 的 Documents/pad_probe.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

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

// ---------- 运行时反射小工具（不产生任何框架符号引用） ----------
static id CLS(NSString *name) {
    Class c = NSClassFromString(name);
    return (id)c;
}

static id MSG(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [obj performSelector:s];
#pragma clang diagnostic pop
}

static double FLT(id obj, NSString *selName) {
    id v = MSG(obj, selName);
    return v ? [v doubleValue] : 0.0;
}

static BOOL BOL(id obj, NSString *selName) {
    id v = MSG(obj, selName);
    return v ? [v boolValue] : NO;
}

static NSString *STR(id obj, NSString *selName) {
    id v = MSG(obj, selName);
    return v ? [v description] : @"(nil)";
}

// ---------- 视图/方法 dump ----------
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

// ---------- 手柄轮询（全部走运行时调用） ----------
static void startPoll(void) {
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
      @try {
        id gcCls = CLS(@"GCController");
        if (!gcCls) return;
        NSArray *cs = MSG(gcCls, @"controllers");
        if (cs.count == 0) {
            double now = [NSDate date].timeIntervalSince1970;
            if (now - gLastLog > 10.0) { gLastLog = now; PL(@"poll: 0 controllers"); }
            return;
        }
        id c = cs.firstObject;
        id p = MSG(c, @"extendedGamepad");
        if (!p) { PL(@"controller has no extendedGamepad profile"); return; }

        double x  = FLT(MSG(MSG(p, @"leftThumbstick"), @"xAxis"), @"value");
        double y  = FLT(MSG(MSG(p, @"leftThumbstick"), @"yAxis"), @"value");
        double rx = FLT(MSG(MSG(p, @"rightThumbstick"), @"xAxis"), @"value");
        double ry = FLT(MSG(MSG(p, @"rightThumbstick"), @"yAxis"), @"value");

        BOOL a  = BOL(MSG(p, @"buttonA"), @"isPressed");
        BOOL b  = BOL(MSG(p, @"buttonB"), @"isPressed");
        BOOL xx = BOL(MSG(p, @"buttonX"), @"isPressed");
        BOOL yy = BOL(MSG(p, @"buttonY"), @"isPressed");
        BOOL l1 = BOL(MSG(p, @"leftShoulder"), @"isPressed");
        BOOL r1 = BOL(MSG(p, @"rightShoulder"), @"isPressed");
        double l2 = FLT(MSG(p, @"leftTrigger"), @"value");
        double r2 = FLT(MSG(p, @"rightTrigger"), @"value");
        BOOL any = a || b || xx || yy || l1 || r1 || l2 > 0.05 || r2 > 0.05;

        static double lx = 0, ly = 0, lrx = 0, lry = 0; static BOOL la = NO;
        if (fabs(x - lx) + fabs(y - ly) + fabs(rx - lrx) + fabs(ry - lry) > 0.03 || any != la) {
            PL(@"pad L=(%.2f,%.2f) R=(%.2f,%.2f) A=%d B=%d X=%d Y=%d L1=%d R1=%d L2=%.2f R2=%.2f",
               x, y, rx, ry, (int)a, (int)b, (int)xx, (int)yy, (int)l1, (int)r1, l2, r2);
            lx = x; ly = y; lrx = rx; lry = ry; la = any;
        }
      } @catch (NSException *e) {
        static int n = 0;
        if (n++ < 3) PL(@"poll 异常: %@", e);
      }
    }];
}

__attribute__((constructor)) static void pad_probe_init(void) {
    @autoreleasepool {
        @try {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            gLogPath = [docs stringByAppendingPathComponent:@"pad_probe.log"];
        } @catch (NSException *e) { }
        PL(@"======== pad_probe 启动 (v3 延迟加载) ========");
        PL(@"dylib 已加载，等待 App 启动完成再接触手柄框架");
        @try {
            PL(@"iOS=%@ model=%@", [[UIDevice currentDevice] systemVersion], [[UIDevice currentDevice] model]);
        } @catch (NSException *e) { }

        // 关键：不在构造函数里 dlopen，推迟到主线程启动 1.2 秒后
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                PL(@"[step1] 准备加载 GameController");
                id pre = CLS(@"GCController");
                if (pre) {
                    PL(@"[step2] 框架已被 App 加载，跳过 dlopen");
                } else {
                    void *h = dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_NOW | RTLD_GLOBAL);
                    if (h) PL(@"[step2] dlopen OK");
                    else PL(@"[step2] dlopen FAIL %s", dlerror());
                }

                id gcCls = CLS(@"GCController");
                PL(@"[step3] GCController 类=%@", gcCls ? @"YES" : @"NO");

                if (gcCls) {
                    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
                    [nc addObserverForName:@"GCControllerDidConnectNotification"
                                    object:nil queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *n) {
                        @try {
                            id c = n.object;
                            PL(@"手柄已连接: vendor=%@ profile=%@", STR(c, @"vendorName"), MSG(c, @"extendedGamepad"));
                        } @catch (NSException *e) { PL(@"连接回调异常: %@", e); }
                    }];
                    [nc addObserverForName:@"GCControllerDidDisconnectNotification"
                                    object:nil queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *n) {
                        PL(@"手柄断开");
                    }];
                    NSArray *cs = MSG(gcCls, @"controllers");
                    PL(@"[step4] 当前已知手柄数=%lu", (unsigned long)cs.count);
                }
                startPoll();
                PL(@"[step5] 轮询已启动");
            } @catch (NSException *e) {
                PL(@"[stepX] 异常: %@", e);
            }
        });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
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
            } @catch (NSException *e) {
                PL(@"视图 dump 异常: %@", e);
            }
        });
    }
}
