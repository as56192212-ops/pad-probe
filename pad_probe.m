// pad_probe.m —— 手柄探针 dylib（v4）
// v4 修复点：
//  1) 用 objc_msgSend 正确读 float/BOOL（v3 用 performSelector 读标量导致异常）
//  2) 手柄对象来自 GCControllerDidConnectNotification（iOS 27 上 +controllers 返回 0）
//  3) hook GenericView 的 touchesBegan/Ended，记录游戏真实收到的触摸坐标
// 日志：Documents/pad_probe.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *gLogPath = nil;
static double gLastLog = 0;
static id gCtrl = nil;          // 从通知里拿到的手柄对象
static int gTouchLog = 0;       // 触摸日志条数上限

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

static id CLS(NSString *name) { return (id)NSClassFromString(name); }

// 对象返回值（对象返回用 performSelector 最稳，标量绝不能用它）
static id MSG(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [obj performSelector:s];
#pragma clang diagnostic pop
}
// float/double 返回值（必须用正确签名，不能用 performSelector）
static double FVAL(id obj, NSString *selName) {
    if (!obj) return 0.0;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return 0.0;
    return ((float (*)(id, SEL))objc_msgSend)(obj, s);
}
// BOOL 返回值
static BOOL BVAL(id obj, NSString *selName) {
    if (!obj) return NO;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, s);
}
static NSString *STR(id obj, NSString *selName) {
    id v = MSG(obj, selName);
    return v ? [v description] : @"(nil)";
}

// ---------- GenericView 触摸 hook ----------
static IMP gOrigBegan = NULL;
static IMP gOrigEnded = NULL;

static void myTouchesBegan(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    @try {
        if (gTouchLog < 20) {
            gTouchLog++;
            for (UITouch *t in touches) {
                CGPoint p = [t locationInView:(UIView *)self];
                PL(@"[touch] BEGAN at (%.1f, %.1f) class=%@", p.x, p.y, NSStringFromClass([self class]));
            }
        }
    } @catch (NSException *e) { }
    if (gOrigBegan) ((void (*)(id, SEL, NSSet *, UIEvent *))gOrigBegan)(self, _cmd, touches, event);
}

static void myTouchesEnded(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    @try {
        if (gTouchLog < 20) {
            gTouchLog++;
            for (UITouch *t in touches) {
                CGPoint p = [t locationInView:(UIView *)self];
                PL(@"[touch] ENDED at (%.1f, %.1f)", p.x, p.y);
            }
        }
    } @catch (NSException *e) { }
    if (gOrigEnded) ((void (*)(id, SEL, NSSet *, UIEvent *))gOrigEnded)(self, _cmd, touches, event);
}

static void installTouchHooks(void) {
    Class c = NSClassFromString(@"GenericView");
    if (!c) { PL(@"[hook] 没找到 GenericView 类"); return; }
    Method m1 = class_getInstanceMethod(c, @selector(touchesBegan:withEvent:));
    Method m2 = class_getInstanceMethod(c, @selector(touchesEnded:withEvent:));
    if (m1) { gOrigBegan = method_setImplementation(m1, (IMP)myTouchesBegan); PL(@"[hook] touchesBegan 已挂"); }
    if (m2) { gOrigEnded = method_setImplementation(m2, (IMP)myTouchesEnded); PL(@"[hook] touchesEnded 已挂"); }
}

// ---------- 手柄轮询（从通知对象读值） ----------
static void startPoll(void) {
    [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
        @try {
            id c = gCtrl;
            if (!c) {
                id gcCls = CLS(@"GCController");
                NSArray *cs = gcCls ? MSG(gcCls, @"controllers") : nil;
                if (cs.count) c = cs.firstObject;
            }
            if (!c) {
                double now = [NSDate date].timeIntervalSince1970;
                if (now - gLastLog > 10.0) { gLastLog = now; PL(@"poll: 0 controllers"); }
                return;
            }
            id p = MSG(c, @"extendedGamepad");
            if (!p) { PL(@"controller 无 extendedGamepad"); return; }

            id ls = MSG(p, @"leftThumbstick");
            id rs = MSG(p, @"rightThumbstick");
            double x  = FVAL(MSG(ls, @"xAxis"), @"value");
            double y  = FVAL(MSG(ls, @"yAxis"), @"value");
            double rx = FVAL(MSG(rs, @"xAxis"), @"value");
            double ry = FVAL(MSG(rs, @"yAxis"), @"value");

            BOOL a  = BVAL(MSG(p, @"buttonA"), @"isPressed");
            BOOL b  = BVAL(MSG(p, @"buttonB"), @"isPressed");
            BOOL xx = BVAL(MSG(p, @"buttonX"), @"isPressed");
            BOOL yy = BVAL(MSG(p, @"buttonY"), @"isPressed");
            BOOL l1 = BVAL(MSG(p, @"leftShoulder"), @"isPressed");
            BOOL r1 = BVAL(MSG(p, @"rightShoulder"), @"isPressed");
            double l2 = FVAL(MSG(p, @"leftTrigger"), @"value");
            double r2 = FVAL(MSG(p, @"rightTrigger"), @"value");
            BOOL menu = BVAL(MSG(p, @"buttonMenu"), @"isPressed");

            static double lx = 9, ly = 9, lrx = 9, lry = 9; static BOOL la = NO;
            if (fabs(x - lx) + fabs(y - ly) + fabs(rx - lrx) + fabs(ry - lry) > 0.03 ||
                a != la || b || xx || yy || l1 || r1 || l2 > 0.05 || r2 > 0.05 || menu) {
                PL(@"pad L=(%.2f,%.2f) R=(%.2f,%.2f) A=%d B=%d X=%d Y=%d L1=%d R1=%d L2=%.2f R2=%.2f MENU=%d",
                   x, y, rx, ry, (int)a, (int)b, (int)xx, (int)yy, (int)l1, (int)r1, l2, r2, (int)menu);
                lx = x; ly = y; lrx = rx; lry = ry; la = a;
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
        PL(@"======== pad_probe 启动 (v4) ========");

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                PL(@"[step1] 准备加载 GameController");
                id pre = CLS(@"GCController");
                if (!pre) {
                    void *h = dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_NOW | RTLD_GLOBAL);
                    PL(@"[step2] dlopen %s", h ? "OK" : dlerror());
                } else {
                    PL(@"[step2] 框架已被 App 加载");
                }
                id gcCls = CLS(@"GCController");
                PL(@"[step3] GCController 类=%@", gcCls ? @"YES" : @"NO");

                if (gcCls) {
                    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
                    [nc addObserverForName:@"GCControllerDidConnectNotification"
                                    object:nil queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *n) {
                        @try {
                            gCtrl = n.object;
                            PL(@"手柄已连接 -> 已记住对象：vendor=%@", STR(gCtrl, @"vendorName"));
                        } @catch (NSException *e) { }
                    }];
                    [nc addObserverForName:@"GCControllerDidDisconnectNotification"
                                    object:nil queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *n) {
                        gCtrl = nil;
                        PL(@"手柄断开");
                    }];
                    NSArray *cs = MSG(gcCls, @"controllers");
                    PL(@"[step4] +controllers 返回=%lu 条", (unsigned long)cs.count);
                    if (cs.count) gCtrl = cs.firstObject;
                }
                installTouchHooks();
                startPoll();
                PL(@"[step5] 轮询已启动");
            } @catch (NSException *e) {
                PL(@"[stepX] 异常: %@", e);
            }
        });
    }
}
