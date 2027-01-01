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

// ================= v7 附加：pak 解密探针（拦 CCCrypt 抓明文与密钥） =================
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
// iOS SDK 的 <mach/mach_vm.h> 会 #error，这里手工声明所需接口（libSystem 里有实体）
extern kern_return_t mach_vm_read_overwrite(vm_map_t target_task, uint64_t address, uint64_t size,
                                            uint64_t data, uint64_t *outsize);

typedef uint32_t CCCryptorStatus;
typedef struct _CCCryptor *CCCryptorRef;
typedef CCCryptorStatus (*CCCryptFn)(unsigned int op, unsigned int alg, unsigned int options,
                                     const void *key, size_t keyLength, const void *iv,
                                     const void *dataIn, size_t dataInLength, void *dataOut,
                                     size_t dataOutAvailable, size_t *dataOutMoved);

static CCCryptFn gRealCCCrypt = NULL;
static int gCCCount = 0;
static size_t gDumpTotal = 0;
static NSString *gCCLogPath = nil;
static NSString *gCCDumpPath = nil;

static NSString *hexstr(const void *p, size_t n) {
    if (!p || n == 0) return @"-";
    if (n > 32) n = 32;
    const unsigned char *b = (const unsigned char *)p;
    NSMutableString *s = [NSMutableString string];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

static void appendFile(NSString *path, const void *buf, size_t len) {
    if (!path || !buf || !len) return;
    NSData *d = [NSData dataWithBytes:buf length:len];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
        @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (NSException *e) { }
    } else {
        [d writeToFile:path atomically:NO];
    }
}

static CCCryptorStatus my_CCCrypt(unsigned int op, unsigned int alg, unsigned int options,
                                  const void *key, size_t keyLength, const void *iv,
                                  const void *dataIn, size_t dataInLength, void *dataOut,
                                  size_t dataOutAvailable, size_t *dataOutMoved) {
    CCCryptorStatus st = 1;
    if (gRealCCCrypt)
        st = gRealCCCrypt(op, alg, options, key, keyLength, iv, dataIn, dataInLength,
                          dataOut, dataOutAvailable, dataOutMoved);
    @try {
        if (gCCCount < 300) {
            gCCCount++;
            size_t moved = dataOutMoved ? *dataOutMoved : 0;
            NSString *line = [NSString stringWithFormat:
                @"===#%d op=%u alg=%u opt=%u keyLen=%zu key=%@ iv=%@ in=%zu out=%zu st=%d\n",
                gCCCount, op, alg, options, keyLength, hexstr(key, keyLength), hexstr(iv, 16),
                dataInLength, moved, (int)st];
            const char *cs = [line UTF8String];
            appendFile(gCCLogPath, cs, strlen(cs));
            if (st == 0 && moved > 0 && gDumpTotal < (2u << 20)) {
                size_t n = moved > (256u << 10) ? (256u << 10) : moved;
                NSMutableData *blk = [NSMutableData dataWithBytes:"\n---CHUNK---\n" length:13];
                [blk appendBytes:dataOut length:n];
                [blk appendBytes:"\n" length:1];
                appendFile(gCCDumpPath, [blk bytes], [blk length]);
                gDumpTotal += n;
            }
        }
    } @catch (NSException *e) { }
    return st;
}

static int rebindSymbol(const char *sym, void *repl, void **realOut) {
    void *real = dlsym(RTLD_DEFAULT, sym);
    if (!real) {
        void *h = dlopen("/usr/lib/libcommonCrypto.dylib", RTLD_NOW);
        if (!h) dlopen("/usr/lib/system/libcommonCrypto.dylib", RTLD_NOW);
        real = dlsym(RTLD_DEFAULT, sym);
    }
    if (!real || !repl) { PL(@"!! 找不到符号 %s", sym); return -1; }
    *realOut = real;
    int patched = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *mh = _dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        const char *iname = _dyld_get_image_name(i);
        if (!iname || !strstr(iname, "AmazingSpiderMan2")) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct mach_header_64 *h64 = (const struct mach_header_64 *)mh;
        const uint8_t *p = (const uint8_t *)(h64 + 1);
        for (uint32_t c = 0; c < h64->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
                if (strncmp(sg->segname, "__DATA", 6) == 0 && sg->vmsize > 0) {
                    uintptr_t st0 = (uintptr_t)(sg->vmaddr + (uint64_t)slide);
                    vm_protect(mach_task_self(), st0 & ~(uintptr_t)0xFFF,
                               (vm_size_t)(sg->vmsize + 0x2000), 0,
                               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                    uint8_t *q = (uint8_t *)st0;
                    for (uint64_t k = 0; k + 8 <= sg->vmsize; k += 8) {
                        if (*(void **)(q + k) == real) { *(void **)(q + k) = repl; patched++; }
                    }
                }
            }
            p += lc->cmdsize;
        }
    }
    return patched;
}

// ---- CCCryptor* 流式加解密拦截 ----
static void *gRealUpdate = NULL;
static void *gRealFinal = NULL;
static void *gRealCreate = NULL;
static int gCRCount = 0;

static CCCryptorStatus my_CCCryptorCreate(unsigned int op, unsigned int alg, unsigned int options,
                                          const void *key, size_t keyLength, const void *iv,
                                          CCCryptorRef *cryptorRef) {
    CCCryptorStatus st = 1;
    if (gRealCreate)
        st = ((CCCryptorStatus (*)(unsigned int, unsigned int, unsigned int, const void *, size_t,
                                   const void *, CCCryptorRef *))gRealCreate)(op, alg, options, key,
                                                                              keyLength, iv, cryptorRef);
    @try {
        if (gCRCount < 80) {
            gCRCount++;
            NSString *line = [NSString stringWithFormat:
                @"===CR#%d op=%u alg=%u opt=%u keyLen=%zu key=%@ iv=%@ st=%d\n",
                gCRCount, op, alg, options, keyLength, hexstr(key, keyLength), hexstr(iv, 16), (int)st];
            const char *cs = [line UTF8String];
            appendFile(gCCLogPath, cs, strlen(cs));
        }
    } @catch (NSException *e) { }
    return st;
}

static CCCryptorStatus my_CCCryptorUpdate(CCCryptorRef ref, const void *dataIn, size_t dataInLength,
                                          void *dataOut, size_t dataOutAvailable, size_t *dataOutMoved) {
    CCCryptorStatus st = 1;
    if (gRealUpdate)
        st = ((CCCryptorStatus (*)(CCCryptorRef, const void *, size_t, void *, size_t, size_t *))gRealUpdate)(
            ref, dataIn, dataInLength, dataOut, dataOutAvailable, dataOutMoved);
    @try {
        size_t moved = dataOutMoved ? *dataOutMoved : 0;
        if (st == 0 && moved > 0 && gDumpTotal < (6u << 20) && gCCCount < 400) {
            gCCCount++;
            size_t n = moved > (128u << 10) ? (128u << 10) : moved;
            NSMutableData *blk = [NSMutableData dataWithBytes:"\n---UPD---\n" length:11];
            [blk appendBytes:dataOut length:n];
            [blk appendBytes:"\n" length:1];
            appendFile(gCCDumpPath, [blk bytes], [blk length]);
            gDumpTotal += n;
        }
    } @catch (NSException *e) { }
    return st;
}

static CCCryptorStatus my_CCCryptorFinal(CCCryptorRef ref, void *dataOut, size_t dataOutAvailable,
                                         size_t *dataOutMoved) {
    CCCryptorStatus st = 1;
    if (gRealFinal)
        st = ((CCCryptorStatus (*)(CCCryptorRef, void *, size_t, size_t *))gRealFinal)(
            ref, dataOut, dataOutAvailable, dataOutMoved);
    @try {
        size_t moved = dataOutMoved ? *dataOutMoved : 0;
        if (st == 0 && moved > 0 && gDumpTotal < (6u << 20)) {
            NSMutableData *blk = [NSMutableData dataWithBytes:"\n---FIN---\n" length:11];
            [blk appendBytes:dataOut length:(moved > 4096 ? 4096 : moved)];
            [blk appendBytes:"\n" length:1];
            appendFile(gCCDumpPath, [blk bytes], [blk length]);
            gDumpTotal += moved;
        }
    } @catch (NSException *e) { }
    return st;
}

static void installCryptoHooks(void) {
    int a = rebindSymbol("CCCrypt", (void *)&my_CCCrypt, (void **)&gRealCCCrypt);
    int b = rebindSymbol("CCCryptorCreate", (void *)&my_CCCryptorCreate, &gRealCreate);
    int c = rebindSymbol("CCCryptorUpdate", (void *)&my_CCCryptorUpdate, &gRealUpdate);
    int d = rebindSymbol("CCCryptorFinal", (void *)&my_CCCryptorFinal, &gRealFinal);
    PL(@"[cc] 重绑 CCCrypt=%d Create=%d Update=%d Final=%d", a, b, c, d);
}

// ---- 内存扫描：找任务配置的 JSON 文本 ----
static NSString *gMemDumpPath = nil;
static int gMemScanDone = 0;
static size_t gMemScanned = 0;

static void memDumpHit(const char *what, const uint8_t *p, size_t len) {
    NSMutableData *d = [NSMutableData dataWithBytes:"\n===MEMHIT " length:10];
    [d appendBytes:what length:strlen(what)];
    [d appendBytes:"===\n" length:4];
    [d appendBytes:p length:len];
    [d appendBytes:"\n" length:1];
    appendFile(gMemDumpPath, [d bytes], [d length]);
}

static const uint8_t *findBytes(const uint8_t *p, size_t n, const char *nd, size_t nl) {
    if (n < nl) return NULL;
    const uint8_t *q = p;
    size_t left = n - nl;
    while (1) {
        const uint8_t *m = (const uint8_t *)memchr(q, (unsigned char)nd[0], left + 1);
        if (!m) return NULL;
        if (memcmp(m, nd, nl) == 0) return m;
        q = m + 1;
        if ((size_t)(q - p) > left) return NULL;
        left = n - nl - (size_t)(q - p);
    }
}

static const uint8_t *findBytesN(const uint8_t *p, size_t n, const uint8_t *nd, size_t nl) {
    if (n < nl) return NULL;
    const uint8_t *q = p;
    size_t left = n - nl;
    while (1) {
        const uint8_t *m = (const uint8_t *)memchr(q, nd[0], left + 1);
        if (!m) return NULL;
        if (memcmp(m, nd, nl) == 0) return m;
        q = m + 1;
        if ((size_t)(q - p) > left) return NULL;
        left = n - nl - (size_t)(q - p);
    }
}

static uint8_t *gScanBuf = NULL;
static const size_t kChunk = (8u << 20);
// ===== v16: 多副本定位 + 数值跟踪 + 倍率写入 =====
#define kMaxHits 8
static uintptr_t gHitMain[kMaxHits], gHitSide[kMaxHits];
static int gHitMainN = 0, gHitSideN = 0;
static int64_t gPrevMain[kMaxHits], gPrevSide[kMaxHits];
static int gHaveVal = 0;
static int gSeenSideN = -1, gSeenMainN = -1;
static int gMult = 1;
static int gScanRounds = 0;
static volatile int gScanBusy = 0;
static double gLocInterval = 4.5;
static NSTimer *gTimer = nil, *gLocTimer = nil;
static dispatch_queue_t gScanQ = nil;
static NSString *gMultPath = nil;

static void readAround(uintptr_t addr, uint8_t *out) {
    uint64_t got = 0;
    uintptr_t st = addr > 32 ? addr - 32 : addr;
    kern_return_t kr = mach_vm_read_overwrite(mach_task_self(), (uint64_t)st, (uint64_t)64,
                                             (uint64_t)(uintptr_t)out, &got);
    if (kr != KERN_SUCCESS || got < 64) memset(out, 0, 64);
}

static void logHex(const char *tag, uintptr_t addr, const uint8_t *b) {
    NSMutableString *ms = [NSMutableString string];
    for (int i = 0; i < 48; i++) [ms appendFormat:@"%02x", b[i]];
    PL(@"[h] %s @%p-32 %@", tag, (void *)addr, ms);
}

static int64_t readValAt(uintptr_t a) {
    int64_t v = 0; uint64_t got = 0;
    if (mach_vm_read_overwrite(mach_task_self(), (uint64_t)(a + 24), 8,
                               (uint64_t)(uintptr_t)&v, &got) != KERN_SUCCESS || got < 8) return -1;
    return v;
}

static BOOL addrWritable(uintptr_t a) {
    vm_address_t region = a; vm_size_t rsize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &region, &rsize, VM_REGION_BASIC_INFO_64,
                     (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) return NO;
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    return (info.protection & VM_PROT_WRITE) != 0;
}

static void writeValAt(uintptr_t a, int64_t v) {
    uintptr_t pv = a + 24;
    if (!addrWritable(pv)) { PL(@"[x] 不可写 @%p", (void *)pv); return; }
    *(volatile int64_t *)pv = v;
}

static void loadMult(void) {
    if (!gMultPath) return;
    NSString *s = [NSString stringWithContentsOfFile:gMultPath encoding:NSUTF8StringEncoding error:nil];
    int m = s ? (int)[s intValue] : 1;
    if (m < 1) m = 1;
    if (m > 20) m = 20;
    if (m != gMult) { gMult = m; PL(@"[m] 倍率改为 %d", gMult); }
}

static void collectHits(const uint8_t *buf, size_t got, uintptr_t base, const char *key,
                        size_t nl, uintptr_t *arr, int *n) {
    const uint8_t *p = buf;
    size_t left = got;
    while (*n < kMaxHits && left >= nl) {
        const uint8_t *h = findBytesN(p, left, (const uint8_t *)key, nl);
        if (!h) break;
        uintptr_t na = base + (uintptr_t)(h - buf);
        int dup = 0;
        for (int k = 0; k < *n; k++) if (arr[k] == na) { dup = 1; break; }
        if (!dup) { arr[*n] = na; (*n)++; }
        size_t used = (size_t)(h - p) + nl;
        if (used > left) break;
        p += used; left -= used;
    }
}

// ===== v22: 静态副本读当前值 + 全内存候选值监视 =====
#define kMaxCand 6000
static int64_t gCur = INT64_MIN;          // 当前 side 计数
static uintptr_t gStaticValAddr = 0;
static uintptr_t gCand[kMaxCand];
static int gCandN = 0;
static int gSelfLog = 0, gSelfBid = 0;
static volatile int gCandBusy = 0;

static int64_t readI64(uintptr_t a) {
    int64_t v = 0; uint64_t got = 0;
    if (mach_vm_read_overwrite(mach_task_self(), (uint64_t)a, 8,
                               (uint64_t)(uintptr_t)&v, &got) != KERN_SUCCESS || got < 8) return INT64_MIN;
    return v;
}

static void writeI64(uintptr_t a, int64_t v) {
    if (!addrWritable(a)) { PL(@"[x] 不可写 @%p", (void *)a); return; }
    *(volatile int64_t *)a = v;
}

// ---- 1) 找静态副本，读出当前计数 ----
static void scanStatic(int fullMode) {
    if (!gScanBuf) gScanBuf = (uint8_t *)malloc(kChunk);
    if (!gScanBuf) return;
    gScanRounds++;
    const char *needle = "sideMissionFinishedNum";
    size_t nl = strlen(needle);
    vm_address_t addr = 0;
    size_t scanned = 0;
    gSelfLog = 0; gSelfBid = 0;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    double budget = fullMode ? 8.0 : 3.0;
    while (scanned < (3500u << 20)) {
        if (CFAbsoluteTimeGetCurrent() - t0 > budget) break;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &count, &obj);
        if (kr != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        vm_address_t base = addr; vm_size_t rsize = size; addr += size;
        if (!(info.protection & VM_PROT_READ) || rsize <= 4096) continue;
        size_t off = 0;
        while (off < rsize) {
            size_t want = (rsize - off) > kChunk ? kChunk : (size_t)(rsize - off);
            uint64_t got64 = 0;
            kr = mach_vm_read_overwrite(mach_task_self(), (uint64_t)(base + off), (uint64_t)want,
                                        (uint64_t)(uintptr_t)gScanBuf, &got64);
            if (kr != KERN_SUCCESS || got64 == 0) { off += want; continue; }
            size_t got = (size_t)got64;
            scanned += got;
            uintptr_t rbase = (uintptr_t)(base + off);
            const uint8_t *h = findBytesN(gScanBuf, got, (const uint8_t *)needle, nl);
            if (h) {
                uintptr_t endp = rbase + (uintptr_t)(h - gScanBuf) + nl - 1;   // 末字符
                uintptr_t va = endp + 3;
                int64_t v = readI64(va);
                if (v != INT64_MIN && v >= 0 && v < 100000) {
                    gStaticValAddr = va;
                    if (gCur == INT64_MIN) gCur = v;
                    PL(@"[s] 静态副本 计数=%lld 值@%p", v, (void *)va);
                    return;
                }
            }
            if (gSelfLog == 0 && findBytesN(gScanBuf, got, (const uint8_t *)"pad_probe.log", 13)) gSelfLog = 1;
            if (gSelfBid == 0 && findBytesN(gScanBuf, got, (const uint8_t *)"AmazingSpiderMan2", 17)) gSelfBid = 1;
            off += got;
        }
    }
    PL(@"[s] 第%d轮 静态副本未命中（自检 log=%d bid=%d）", gScanRounds, gSelfLog, gSelfBid);
}

// ---- 2) 扫可写内存，收集所有等于当前计数的 8 字节位置 ----
static void scanCands(void) {
    if (gCur == INT64_MIN) return;
    gCandBusy = 1;
    gCandN = 0;
    uint8_t pat[8];
    int64_t c = gCur;
    memcpy(pat, &c, 8);
    vm_address_t addr = 0;
    size_t scanned = 0;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    while (scanned < (3500u << 20) && gCandN < kMaxCand) {
        if (CFAbsoluteTimeGetCurrent() - t0 > 6.0) break;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                                        (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        vm_address_t base = addr; vm_size_t rsize = size; addr += size;
        if (!(info.protection & VM_PROT_WRITE) || rsize <= 4096) continue;
        size_t off = 0;
        while (off < rsize && gCandN < kMaxCand) {
            size_t want = (rsize - off) > kChunk ? kChunk : (size_t)(rsize - off);
            uint64_t got64 = 0;
            kr = mach_vm_read_overwrite(mach_task_self(), (uint64_t)(base + off), (uint64_t)want,
                                        (uint64_t)(uintptr_t)gScanBuf, &got64);
            if (kr != KERN_SUCCESS || got64 == 0) { off += want; continue; }
            size_t got = (size_t)got64;
            scanned += got;
            const uint8_t *p = gScanBuf; size_t left = got;
            while (left >= 8) {
                const uint8_t *h = memmem(p, left, pat, 8);
                if (!h) break;
                uintptr_t a = (uintptr_t)(base + off) + (uintptr_t)(h - gScanBuf);
                if (gCandN < kMaxCand) gCand[gCandN++] = a;
                size_t used = (size_t)(h - p) + 8;
                if (used > left) break;
                p += used; left -= used;
            }
            off += got;
        }
    }
    PL(@"[s] 候选 %d 个（当前值 %lld，扫 %dMB）", gCandN, gCur, (int)(scanned >> 20));
    gCandBusy = 0;
}

// ---- 3) 监视候选，谁变就是它 ----
static void watchTick(void) {
    if (gCur == INT64_MIN || gCandN == 0) return;
    static int tickc = 0;
    tickc++;
    for (int i = 0; i < gCandN; i++) {
        int64_t v = readI64(gCand[i]);
        if (v == INT64_MIN) continue;
        if (v == gCur) continue;
        int64_t d = v - gCur;
        if (d < 1 || d > 8) { gCand[i] = 0; continue; }   // 内存被复用，丢弃
        uint8_t b[96];
        uint64_t got = 0;
        uintptr_t bs = gCand[i] > 48 ? gCand[i] - 48 : gCand[i];
        if (mach_vm_read_overwrite(mach_task_self(), (uint64_t)bs, 96,
                                   (uint64_t)(uintptr_t)b, &got) == KERN_SUCCESS && got == 96) {
            logHex("cand", gCand[i], b);
        }
        PL(@"[!] 命中计数 @%p %lld -> %lld (%+lld)", (void *)gCand[i], gCur, v, d);
        int64_t base = gCur, newv = v;
        gCur = v;
        if (gMult > 1) {
            int64_t target = base + d * gMult;
            writeI64(gCand[i], target);
            int64_t chk = readI64(gCand[i]);
            if (chk != target) { writeI64(gCand[i], target); chk = readI64(gCand[i]); }
            PL(@"[m] 倍率 %lld → %lld (x%d) 读回=%lld %s", newv, target, gMult, chk,
               chk == target ? "OK" : "失败!");
            if (chk != INT64_MIN) gCur = chk;
        }
        // 值变了，重新收集候选（放到后台，避免阻塞）
        dispatch_async(gScanQ, ^{ @try { scanCands(); } @catch (NSException *e) { PL(@"候选异常: %@", e); } });
        break;
    }
    if (tickc % 40 == 0) PL(@"[s] 监视中 值=%lld 候选=%d x%d", gCur, gCandN, gMult);
}

// ---- 4) 调度 ----
static void locateTick(void) {
    if (gScanBusy) return;
    gScanBusy = 1;
    @try { loadMult(); } @catch (NSException *e) { }
    if (gCur == INT64_MIN) {
        @try { scanStatic(gScanRounds % 5 == 4); } @catch (NSException *e) { PL(@"[s] 静态扫描异常: %@", e); }
        if (gCur != INT64_MIN && !gCandBusy) {
            dispatch_async(gScanQ, ^{ @try { scanCands(); } @catch (NSException *e) { } });
        }
    } else if (gCandN == 0 && !gCandBusy) {
        dispatch_async(gScanQ, ^{ @try { scanCands(); } @catch (NSException *e) { } });
    } else {
        @try { loadMult(); } @catch (NSException *e) { }
    }
    gScanBusy = 0;
    if (gScanRounds >= 240) {
        dispatch_async(dispatch_get_main_queue(), ^{ [gLocTimer invalidate]; gLocTimer = nil; });
        PL(@"[s] 停止扫描（240 轮）");
    }
}

__attribute__((constructor)) static void pad_probe_init(void) {
    @autoreleasepool {
        @try {
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
            gLogPath = [docs stringByAppendingPathComponent:@"pad_probe.log"];
            gCCLogPath = [docs stringByAppendingPathComponent:@"cc.log"];
            gCCDumpPath = [docs stringByAppendingPathComponent:@"cc_dump.bin"];
            gMemDumpPath = [docs stringByAppendingPathComponent:@"mem_hits.bin"];
            gMultPath = [docs stringByAppendingPathComponent:@"progress_mult.txt"];
        } @catch (NSException *e) { }
        PL(@"======== pad_probe 启动 (v22 映射+倍率(候选监视)) ========");
        @try { installCryptoHooks(); } @catch (NSException *e) { PL(@"cc 重绑异常: %@", e); }
        gScanQ = dispatch_queue_create("pad.watch", DISPATCH_QUEUE_SERIAL);
        gLocTimer = [NSTimer scheduledTimerWithTimeInterval:4.5 repeats:YES block:^(NSTimer *t) {
            dispatch_async(gScanQ, ^{ @try { locateTick(); } @catch (NSException *e) { PL(@"定位异常: %@", e); } });
        }];
        gTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
            @try { watchTick(); } @catch (NSException *e) { PL(@"watch 异常: %@", e); }
        }];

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
