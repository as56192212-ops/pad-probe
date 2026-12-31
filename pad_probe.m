// pad_probe.m —— 手柄映射 dylib（v6：左摇杆走位 + 右摇杆视角 + 5 个 HUD 按钮）
// 关键设计：
//  * 不在构造函数里 dlopen（v3 教训：手柄已连接时会崩）
//  * 手柄对象来自 GCControllerDidConnectNotification（iOS 27 上 +controllers 返回 0）
//  * 用私有 API 构造 UITouch，直接调用 MainGLView 的 touchesBegan/Moved/Ended
//  * 所有引擎调用都包 @try，日志写 Documents/pad_probe.log

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *gLogPath = nil;
static id gCtrl = nil;
static UIView *gView = nil;         // 游戏视图（MainGLView）
static int gLogCount = 0;

// ======== 屏幕坐标（游戏内部 1024x768 坐标系，来自截图测量） ========
static const CGPoint PT_MAIN   = {931, 661};   // 主按钮：跳/荡丝/攻击
static const CGPoint PT_WEB    = {838, 531};   // 战斗蛛丝（战斗状态，白蜘蛛网）
static const CGPoint PT_DODGE  = {755, 660};   // 闪避（战斗）
static const CGPoint PT_FIGHT  = {689, 657};   // 触发战斗（非战斗状态，大号蓝网）
static const CGPoint PT_CAM    = {914, 307};   // 拍照
static const CGPoint STICK_START = {200, 600}; // 左摇杆按下起点
static const CGFloat STICK_R  = 110;           // 摇杆最大拖动半径
static const CGPoint CAM_START = {620, 430};   // 视角拖动起点（避开按钮）
static const CGFloat CAM_K     = 220;          // 右摇杆灵敏度

static void PL(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", [NSDate date].timeIntervalSince1970, s];
    if (!gLogPath) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) {
        [line writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil];
    } else {
        @try { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
        @catch (NSException *e) { }
    }
}

static id CLS(NSString *n) { return (id)NSClassFromString(n); }
static id MSG(id o, NSString *s) {
    if (!o) return nil;
    SEL sel = NSSelectorFromString(s);
    if (![o respondsToSelector:sel]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [o performSelector:sel];
#pragma clang diagnostic pop
}
static double FVAL(id o, NSString *s) {
    if (!o) return 0;
    SEL sel = NSSelectorFromString(s);
    if (![o respondsToSelector:sel]) return 0;
    return ((float (*)(id, SEL))objc_msgSend)(o, sel);
}
static BOOL BVAL(id o, NSString *s) {
    if (!o) return NO;
    SEL sel = NSSelectorFromString(s);
    if (![o respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel);
}

// ======== 合成触摸 ========
static int gTouchFail = 0;
static UITouch *makeTouch(UIView *v, CGPoint p) {
    UITouch *t = [[UITouch alloc] init];
    @try {
        [t setValue:v forKey:@"view"];
        if (![t valueForKey:@"view"]) {
            Ivar iv = class_getInstanceVariable([UITouch class], "_view");
            if (iv) object_setIvar(t, iv, v);
        }
        [t setValue:[NSValue valueWithCGPoint:p] forKey:@"locationInWindow"];
        [t setValue:[NSValue valueWithCGPoint:p] forKey:@"previousLocationInWindow"];
        [t setValue:@(1) forKey:@"tapCount"];
        [t setValue:@([NSDate date].timeIntervalSince1970) forKey:@"timestamp"];
        if (![t valueForKey:@"view"]) {
            if (gTouchFail++ < 2) PL(@"!! 无法给 UITouch 设置 view，合成触摸不可用");
            return nil;
        }
    } @catch (NSException *e) {
        if (gTouchFail++ < 2) PL(@"!! touch 构造异常: %@", e);
        return nil;
    }
    return t;
}

static void moveTouch(UITouch *t, CGPoint p) {
    @try {
        id prev = [t valueForKey:@"locationInWindow"];
        if (prev) [t setValue:prev forKey:@"previousLocationInWindow"];
        [t setValue:[NSValue valueWithCGPoint:p] forKey:@"locationInWindow"];
        [t setValue:@([NSDate date].timeIntervalSince1970) forKey:@"timestamp"];
    } @catch (NSException *e) { }
}

static UIEvent *makeEvent(NSSet *touches) {
    @try {
        Class evc = NSClassFromString(@"UIEvent");
        if (!evc) return nil;
        id e = ((id (*)(id, SEL))objc_msgSend)((id)evc, sel_registerName("alloc"));
        SEL s1 = NSSelectorFromString(@"_initWithEvent:touches:");
        if ([e respondsToSelector:s1])
            return ((id (*)(id, SEL, id, id))objc_msgSend)(e, s1, nil, touches);
        SEL s2 = NSSelectorFromString(@"init");
        if ([e respondsToSelector:s2])
            return ((id (*)(id, SEL))objc_msgSend)(e, s2);
    } @catch (NSException *e) { }
    return nil;
}

static void deliver(UIView *v, NSString *selName, UITouch *t) {
    if (!v || !t) return;
    @try {
        NSSet *set = [NSSet setWithObject:t];
        UIEvent *ev = makeEvent(set);
        SEL s = NSSelectorFromString(selName);
        ((void (*)(id, SEL, id, id))objc_msgSend)(v, s, set, ev);
    } @catch (NSException *e) { PL(@"deliver %@ 异常: %@", selName, e); }
}

// ======== 虚拟触摸状态 ========
static UITouch *gStickTouch = nil;
static UITouch *gCamTouch = nil;
static UITouch *gMainTouch = nil;
static UITouch *gWebTouch = nil;
static UITouch *gDodgeTouch = nil;
static UITouch *gFightTouch = nil;
static UITouch *gCamBtnTouch = nil;
static CGPoint  gCamOffset = {0, 0};

static void buttonSet(UITouch *__strong *slot, BOOL pressed, CGPoint pt, NSString *tag) {
    if (pressed && !*slot) {
        UITouch *t = makeTouch(gView, pt);
        if (!t) return;
        *slot = t;
        deliver(gView, @"touchesBegan:withEvent:", t);
        if (gLogCount++ < 60) PL(@"合成按下 %@ (%.0f,%.0f)", tag, pt.x, pt.y);
    } else if (!pressed && *slot) {
        moveTouch(*slot, pt);
        deliver(gView, @"touchesEnded:withEvent:", *slot);
        *slot = nil;
        if (gLogCount++ < 60) PL(@"合成抬起 %@", tag);
    }
}

static UIView *findGameView(void) {
    @try {
        UIWindow *w = [UIApplication sharedApplication].windows.firstObject;
        if (!w) return nil;
        UIView *best = nil; CGFloat area = 0;
        for (UIView *v in w.subviews) {
            NSString *cn = NSStringFromClass([v class]);
            CGFloat a = v.frame.size.width * v.frame.size.height;
            if (([cn containsString:@"GLView"] || [cn containsString:@"View"]) && a > area) { area = a; best = v; }
        }
        return best;
    } @catch (NSException *e) { return nil; }
}

// ======== 主循环 ========
static void tick(void) {
    @try {
        if (!gView) gView = findGameView();
        if (!gView) return;
        id c = gCtrl;
        if (!c) {
            id gcCls = CLS(@"GCController");
            NSArray *cs = gcCls ? MSG(gcCls, @"controllers") : nil;
            if (cs.count) c = cs.firstObject;
        }
        if (!c) return;
        id p = MSG(c, @"extendedGamepad");
        if (!p) return;

        // ---- 左摇杆：移动 ----
        double lx = FVAL(MSG(MSG(p, @"leftThumbstick"), @"xAxis"), @"value");
        double ly = FVAL(MSG(MSG(p, @"leftThumbstick"), @"yAxis"), @"value");
        double mag = sqrt(lx * lx + ly * ly);
        if (mag > 0.18) {
            CGPoint target = CGPointMake(STICK_START.x + lx * STICK_R, STICK_START.y - ly * STICK_R);
            if (!gStickTouch) {
                UITouch *t0 = makeTouch(gView, STICK_START);
                if (!t0) return;
                gStickTouch = t0;
                deliver(gView, @"touchesBegan:withEvent:", gStickTouch);
                if (gLogCount++ < 60) PL(@"摇杆按下 (%.0f,%.0f)", STICK_START.x, STICK_START.y);
            }
            moveTouch(gStickTouch, target);
            deliver(gView, @"touchesMoved:withEvent:", gStickTouch);
        } else if (gStickTouch) {
            deliver(gView, @"touchesEnded:withEvent:", gStickTouch);
            gStickTouch = nil;
            if (gLogCount++ < 60) PL(@"摇杆抬起");
        }

        // ---- 右摇杆：视角拖动 ----
        double rx = FVAL(MSG(MSG(p, @"rightThumbstick"), @"xAxis"), @"value");
        double ry = FVAL(MSG(MSG(p, @"rightThumbstick"), @"yAxis"), @"value");
        if (fabs(rx) > 0.18 || fabs(ry) > 0.18) {
            if (!gCamTouch) {
                gCamOffset = CGPointZero;
                UITouch *t1 = makeTouch(gView, CAM_START);
                if (!t1) return;
                gCamTouch = t1;
                deliver(gView, @"touchesBegan:withEvent:", gCamTouch);
                if (gLogCount++ < 60) PL(@"视角按下 (%.0f,%.0f)", CAM_START.x, CAM_START.y);
            }
            gCamOffset.x += rx * CAM_K * 0.06;
            gCamOffset.y -= ry * CAM_K * 0.06;
            gCamOffset.x = MAX(-170, MIN(170, gCamOffset.x));
            gCamOffset.y = MAX(-170, MIN(170, gCamOffset.y));
            CGPoint tp = CGPointMake(CAM_START.x + gCamOffset.x, CAM_START.y + gCamOffset.y);
            moveTouch(gCamTouch, tp);
            deliver(gView, @"touchesMoved:withEvent:", gCamTouch);
            if (fabs(gCamOffset.x) > 160 || fabs(gCamOffset.y) > 160) {
                deliver(gView, @"touchesEnded:withEvent:", gCamTouch);
                gCamTouch = nil;
            }
        } else if (gCamTouch) {
            deliver(gView, @"touchesEnded:withEvent:", gCamTouch);
            gCamTouch = nil;
            gCamOffset = CGPointZero;
            if (gLogCount++ < 60) PL(@"视角抬起");
        }

        // ---- 按键 ----
        BOOL a = BVAL(MSG(p, @"buttonA"), @"isPressed");
        BOOL b = BVAL(MSG(p, @"buttonB"), @"isPressed");
        BOOL x = BVAL(MSG(p, @"buttonX"), @"isPressed");
        BOOL y = BVAL(MSG(p, @"buttonY"), @"isPressed");
        BOOL l1 = BVAL(MSG(p, @"leftShoulder"), @"isPressed");
        BOOL r1 = BVAL(MSG(p, @"rightShoulder"), @"isPressed");
        BOOL l2 = FVAL(MSG(p, @"leftTrigger"), @"value") > 0.4;
        BOOL r2 = FVAL(MSG(p, @"rightTrigger"), @"value") > 0.4;
        BOOL menu = BVAL(MSG(p, @"buttonMenu"), @"isPressed");

        buttonSet(&gMainTouch,  a || r2, PT_MAIN, @"主按钮(A/RT)");
        buttonSet(&gDodgeTouch, b || l2, PT_DODGE, @"闪避(B/LT)");
        buttonSet(&gWebTouch,   x,      PT_WEB,   @"战斗蛛丝(X)");
        buttonSet(&gFightTouch, l1 || r1, PT_FIGHT, @"触发战斗(LB/RB)");
        buttonSet(&gCamBtnTouch, y || menu, PT_CAM, @"拍照(Y/START)");
    } @catch (NSException *e) {
        static int n = 0;
        if (n++ < 3) PL(@"tick 异常: %@", e);
    }
}

__attribute__((constructor)) static void pad_probe_init(void) {
    @autoreleasepool {
        @try {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            gLogPath = [docs stringByAppendingPathComponent:@"pad_probe.log"];
        } @catch (NSException *e) { }
        PL(@"======== pad_probe 启动 (v5 映射) ========");

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                if (!CLS(@"GCController")) {
                    void *h = dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_NOW | RTLD_GLOBAL);
                    PL(@"[step2] dlopen %s", h ? "OK" : dlerror());
                } else {
                    PL(@"[step2] 框架已在");
                }
                id gcCls = CLS(@"GCController");
                if (gcCls) {
                    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
                    [nc addObserverForName:@"GCControllerDidConnectNotification" object:nil
                                     queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                        gCtrl = n.object;
                        PL(@"手柄已连接: %@", MSG(gCtrl, @"vendorName"));
                    }];
                    [nc addObserverForName:@"GCControllerDidDisconnectNotification" object:nil
                                     queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                        gCtrl = nil;
                        PL(@"手柄断开");
                    }];
                    NSArray *cs = MSG(gcCls, @"controllers");
                    if (cs.count) gCtrl = cs.firstObject;
                    PL(@"[step4] 手柄数=%lu", (unsigned long)cs.count);
                }
                [NSTimer scheduledTimerWithTimeInterval:0.033 repeats:YES block:^(NSTimer *t) { tick(); }];
                PL(@"[step5] 映射循环已启动（MainGLView=%d）", gView != nil);
            } @catch (NSException *e) {
                PL(@"[stepX] 异常: %@", e);
            }
        });
    }
}
