// rust_cheat.m (v5) —— 铁锈战争 iOS 金币悬浮窗
// v4 关键改动：
//  1. 大段内存不再整段跳过，改成每 16MB 窗口限 400 个，保证超大的 Java 堆也能被覆盖
//  2. 追踪不再只跑 4 轮就停，之后持续监测每个候选的数值变化
//  3. 新增「监听下跌」：金币花掉时会「下跌」，把下跌的候选排到最前面（比"递增"更专一）
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <stdarg.h>

extern kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
extern kern_return_t mach_vm_write(vm_map_t, mach_vm_address_t, vm_offset_t, mach_msg_type_number_t);
extern kern_return_t mach_vm_protect(vm_map_t, mach_vm_address_t, mach_vm_size_t, boolean_t, vm_prot_t);

#define kGCAP    150000
#define kPERWIN  400            // 每个 16MB 窗口最多取这么多个
#define kWinSize (16u << 20)

typedef struct {
    uintptr_t a;
    int8_t    t;       // 0=int32 1=float32 2=float64
    int32_t   v;       // 最近值
    int32_t   d;       // 最近增量
    int32_t   drop;    // 最近一次下跌幅度（正数）
    int8_t    rounds;
    int32_t   orig;
    float     origf;
} Cand;

static Cand  *gC = NULL;
static int    gN = 0, gRounds = 0, gTry = 0;
static int    gWatch = 0;
static char  *gBuf = NULL;
static const size_t kChunk = (8u << 20);
static NSString *gLogPath = nil;
static BOOL   gBusy = NO;
static NSTimer *gTrackTimer = nil, *gLockTimer = nil, *gVerifyTimer = nil;
static int32_t gTyped = 0;

static void LOG(NSString *fmt, ...) {
    if (!gLogPath) return;
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", CFAbsoluteTimeGetCurrent(), s];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) { [d writeToFile:gLogPath atomically:YES]; }
    else { @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (NSException *e) { } }
}

static BOOL WriteBytes(uintptr_t a, const void *src, size_t n) {
    vm_size_t ps = 4096;
    vm_address_t page = (vm_address_t)(a & ~(uintptr_t)(ps - 1));
    vm_size_t sz = (vm_size_t)((a + n) - page);
    sz = (sz + ps - 1) & ~(ps - 1);
    mach_vm_protect(mach_task_self(), (mach_vm_address_t)page, (mach_vm_size_t)sz, FALSE,
                    VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    return mach_vm_write(mach_task_self(), (mach_vm_address_t)a,
                         (vm_offset_t)(uintptr_t)src, (mach_msg_type_number_t)n) == KERN_SUCCESS;
}

static BOOL ReadRaw(uintptr_t a, void *dst, size_t n) {
    uint64_t got = 0;
    if (mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)a, (mach_vm_size_t)n,
                               (mach_vm_address_t)(uintptr_t)dst, (mach_vm_size_t *)&got) != KERN_SUCCESS) return NO;
    return got >= n;
}

static BOOL ReadVal(uintptr_t a, int8_t t, int32_t *outv) {
    if (t == 0) { int32_t x = 0; if (!ReadRaw(a, &x, 4)) return NO; *outv = x; return YES; }
    if (t == 1) {
        float f = 0; if (!ReadRaw(a, &f, 4)) return NO;
        if (f > 2.0e9f || f < -2.0e9f) return NO;
        *outv = (int32_t)f; return YES;
    }
    double dd = 0; if (!ReadRaw(a, &dd, 8)) return NO;
    if (dd > 2.0e9 || dd < -2.0e9) return NO;
    *outv = (int32_t)dd; return YES;
}

static BOOL ReadOrig(uintptr_t a, int8_t t, int32_t *iv, float *fv) {
    if (t == 2) { double dd = 0; if (!ReadRaw(a, &dd, 8)) return NO; *iv = (int32_t)dd; *fv = (float)dd; return YES; }
    int32_t raw = 0; if (!ReadRaw(a, &raw, 4)) return NO;
    if (t == 0) { *iv = raw; *fv = 0.0f; }
    else { float f = 0; memcpy(&f, &raw, 4); *iv = (int32_t)f; *fv = f; }
    return YES;
}

static BOOL WriteVal(uintptr_t a, int8_t t, int32_t iv) {
    if (t == 0) return WriteBytes(a, &iv, 4);
    if (t == 1) { float f = (float)iv; return WriteBytes(a, &f, 4); }
    double dd = (double)iv; return WriteBytes(a, &dd, 8);
}

static BOOL WriteOrig(uintptr_t a, int8_t t, int32_t iv, float fv) {
    if (t == 0) return WriteBytes(a, &iv, 4);
    if (t == 1) return WriteBytes(a, &fv, 4);
    double dd = (double)fv; return WriteBytes(a, &dd, 8);
}

// 抓取：每 16MB 窗口最多 kPERWIN 个，超大堆也能全范围覆盖到
static void scanRange(int32_t lo, int32_t hi) {
    if (!gC) gC = (Cand *)malloc(sizeof(Cand) * kGCAP);
    if (!gBuf) gBuf = (char *)malloc(kChunk);
    if (!gC || !gBuf) { LOG(@"内存不足"); return; }
    if (hi < lo) { int32_t t = lo; lo = hi; hi = t; }
    if (hi - lo < 300) hi = lo + 300;
    gN = 0; gRounds = 0; gTry = 0; gWatch = 0;
    vm_address_t addr = 0;
    size_t scanned = 0;
    int regions = 0, logged = 0;
    while (1) {
        vm_size_t size = 0;
        vm_region_extended_info_data_t info;
        mach_msg_type_number_t cnt = VM_REGION_EXTENDED_INFO_COUNT;
        mach_port_t obj = MACH_PORT_NULL;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &size, VM_REGION_EXTENDED_INFO,
                                        (vm_region_info_t)&info, &cnt, &obj);
        if (kr != KERN_SUCCESS) break;
        if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
        vm_address_t base = addr;
        vm_size_t rsize = size;
        uint32_t tag = info.user_tag;
        addr += size;
        if (rsize >= (8u << 20) && logged < 30) {
            LOG(@"  大段0x%lx %u MB tag=%u prot=%d", (unsigned long)base, (unsigned)(rsize >> 20),
                (unsigned)tag, (int)info.protection);
            logged++;
        }
        if (!(info.protection & VM_PROT_WRITE) || rsize <= 4096) continue;
        if (tag == 12) continue;      // IOKIT：图形/音频缓冲
        regions++;
        int winHit = 0;
        size_t winBase = 0;
        size_t off = 0;
        int abortRegion = 0;
        while (off < rsize && gN < kGCAP && !abortRegion) {
            if (off - winBase >= kWinSize) { winBase = off; winHit = 0; }
            if (winHit >= kPERWIN) { off += kWinSize - (off - winBase); continue; }
            size_t want = (rsize - off) > kChunk ? kChunk : (size_t)(rsize - off);
            uint64_t got = 0;
            kr = mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)(base + off), (mach_vm_size_t)want,
                                        (mach_vm_address_t)(uintptr_t)gBuf, (mach_vm_size_t *)&got);
            if (kr != KERN_SUCCESS || got == 0) { off += want; continue; }
            size_t gotn = (size_t)got;
            scanned += gotn;
            uintptr_t ra = (uintptr_t)(base + off);
            size_t i = 0;
            if (ra & 3) i = (size_t)(4 - (ra & 3));
            for (; i + 8 <= gotn && gN < kGCAP; i += 4) {
                if (winHit >= kPERWIN) break;
                if (((ra + i) & 7) != 0) continue;          // double 必须 8 字节对齐
                double cd; memcpy(&cd, gBuf + i, 8);
                if (!(cd >= (double)lo && cd <= (double)hi)) continue;
                int32_t iv = (int32_t)cd;
                if ((double)iv != cd) continue;             // 只要整数值的 double
                gC[gN].a = ra + i; gC[gN].t = 2; gC[gN].v = iv; gC[gN].d = 0; gC[gN].drop = 0; gC[gN].rounds = 0;
                gN++; winHit++;
            }
            off += gotn;
        }
    }
    LOG(@"抓取[%d,%d] 段%d 扫%dMB 候选%d", lo, hi, regions, (int)(scanned >> 20), gN);
}

// 轮询：前 3 轮用"稳定递增"收口；之后持续监测，发现"下跌"就标记
static void pollRound(void) {
    if (gN == 0) return;
    int before = gN, k = 0;
    BOOL converge = (gRounds < 3);
    for (int i = 0; i < gN; i++) {
        int32_t v = 0;
        if (!ReadVal(gC[i].a, gC[i].t, &v)) continue;
        int32_t d = v - gC[i].v;
        if (converge) {
            if (d < 1 || d > 9000) continue;
            if (gC[i].rounds > 0) {
                int32_t tol = gC[i].d / 4;
                if (tol < 2) tol = 2;
                if (d - gC[i].d > tol || gC[i].d - d > tol) continue;
            }
            gC[k] = gC[i];
            gC[k].v = v; gC[k].d = d; gC[k].rounds = (int8_t)(gC[i].rounds + 1);
            k++;
        } else {
            gC[k] = gC[i];
            gC[k].v = v; gC[k].d = d;
            if (d <= -30) gC[k].drop = -d;
            k++;
        }
    }
    gN = k; gRounds++;
    int drops = 0;
    for (int i = 0; i < gN; i++) if (gC[i].drop > 0) drops++;
    LOG(@"轮%d 收敛%@ %d→%d 下跌命中%d", gRounds, converge ? @"Y" : @"N", before, gN, drops);
}

static int cmpCand(const void *pa, const void *pb) {
    const Cand *x = (const Cand *)pa, *y = (const Cand *)pb;
    if (gWatch) {
        if (x->drop != y->drop) return (int)y->drop - (int)x->drop;
    }
    if (x->rounds != y->rounds) return (int)y->rounds - (int)x->rounds;
    int32_t ax = x->v > gTyped ? x->v - gTyped : gTyped - x->v;
    int32_t ay = y->v > gTyped ? y->v - gTyped : gTyped - y->v;
    return ax - ay;
}

static void sortCands(void) { if (gN > 1) qsort(gC, gN, sizeof(Cand), cmpCand); }

static int CountDrops(void) {
    int n = 0;
    for (int i = 0; i < gN; i++) if (gC[i].drop > 0) n++;
    return n;
}

static BOOL TryOne(int idx, int32_t target, NSString **msg) {
    if (idx < 0 || idx >= gN) return NO;
    int32_t iv = 0; float fv = 0;
    if (!ReadOrig(gC[idx].a, gC[idx].t, &iv, &fv)) return NO;
    gC[idx].orig = iv; gC[idx].origf = fv;
    BOOL ok = WriteVal(gC[idx].a, gC[idx].t, target);
    LOG(@"试写第%d名 addr=0x%lx t=%d 原值=%d drop=%d → %d %@", idx + 1, (unsigned long)gC[idx].a,
        gC[idx].t, iv, gC[idx].drop, target, ok ? @"成功" : @"失败");
    if (msg) *msg = [NSString stringWithFormat:@"第%d名 @0x%lx 原值%d 跌过%d → %d",
                     idx + 1, (unsigned long)gC[idx].a, iv, gC[idx].drop, target];
    return ok;
}

static void RestoreOne(int idx) {
    if (idx < 0 || idx >= gN) return;
    WriteOrig(gC[idx].a, gC[idx].t, gC[idx].orig, gC[idx].origf);
    LOG(@"还原第%d名 = %d", idx + 1, gC[idx].orig);
}

static UIWindow *KeyWin(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in app.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *w in ws.windows) if (w.isKeyWindow) return w;
            if (ws.windows.count > 0) return ws.windows.firstObject;
        }
    }
    return app.keyWindow;
}

@interface RustCheat : NSObject
@property (nonatomic, strong) UIButton *btn;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UITextField *field;
@property (nonatomic, strong) UILabel *status;
- (void)showPanel;
- (void)buildPanel;
- (void)onStart;
- (void)onWatch;
- (void)onTry;
- (void)onNext;
- (void)onLock;
- (void)onUnlock;
- (void)onClose;
- (void)onDrag:(UIPanGestureRecognizer *)g;
@end

static RustCheat *gCtl = nil;

@implementation RustCheat

- (int32_t)inputValue {
    NSString *t = self.field.text ?: @"";
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@""];
    double d = [t doubleValue];
    if (d < 0) d = 0;
    if (d > 1999999999.0) d = 1999999999.0;
    return (int32_t)d;
}

- (void)refresh {
    int drops = CountDrops();
    int idx = (gN > 0) ? MIN(gTry, gN - 1) : 0;
    NSMutableString *s = [NSMutableString stringWithFormat:@"候选 %d · 已轮 %d", gN, gRounds];
    if (drops > 0) [s appendFormat:@" · 下跌命中 %d", drops];
    if (gN > 0) {
        int32_t v = 0;
        if (ReadVal(gC[idx].a, gC[idx].t, &v))
            [s appendFormat:@"\n第%d名 现值%d 跌幅%d", idx + 1, v, gC[idx].drop];
    }
    if (gWatch && drops == 0) [s appendString:@"\n去造个东西花钱，等它跳"];
    self.status.text = s;
}

- (void)stopTrack { if (gTrackTimer) { [gTrackTimer invalidate]; gTrackTimer = nil; } }

- (void)startPolling {
    [self stopTrack];
    gTrackTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *t) {
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            pollRound(); sortCands();
            dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        });
    }];
}

- (void)showPanel {
    if (!self.panel) [self buildPanel];
    self.panel.hidden = NO;
    [self refresh];
}

- (void)onStart {
    int32_t v = [self inputValue];
    if (v <= 0) { self.status.text = @"先填屏幕上的金币数（大致准确就行）"; return; }
    if (gBusy) return;
    [self.field resignFirstResponder];
    gBusy = YES;
    gTyped = v;
    gN = 0; gRounds = 0; gTry = 0; gWatch = 0;
    self.status.text = @"抓取中…（1~3 秒）";
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        scanRange(v - 200, v + 20000);
        sortCands();
        dispatch_async(dispatch_get_main_queue(), ^{
            gBusy = NO;
            [self refresh];
            [self startPolling];
        });
    });
}

- (void)onWatch {
    if (gN == 0) { self.status.text = @"先点「① 开始追踪」"; return; }
    gWatch = 1; gTry = 0;
    self.status.text = @"已开监听：回游戏造个便宜的东西花钱\n花完回来看「下跌命中」";
    LOG(@"开启下跌监听 候选%d", gN);
    if (!gTrackTimer) [self startPolling];
}

- (void)onTry {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    if (gTry >= gN) gTry = 0;
    NSString *m = nil;
    BOOL ok = TryOne(gTry, 999999, &m);
    self.status.text = ok ? [NSString stringWithFormat:@"试写 %@\n看金币变没变", m] : @"写入失败";
    if (ok) {
        int idx = gTry;
        if (gVerifyTimer) [gVerifyTimer invalidate];
        gVerifyTimer = [NSTimer scheduledTimerWithTimeInterval:1.3 repeats:NO block:^(NSTimer *t) {
            int32_t now = 0;
            NSString *tail = @"";
            if (ReadVal(gC[idx].a, gC[idx].t, &now)) {
                if (now == 999999) tail = @"值仍=999999（死数据）";
                else tail = [NSString stringWithFormat:@"已被改写为%d（活数据）", now];
            }
            self.status.text = [NSString stringWithFormat:@"%@\n%@", m, tail];
        }];
    }
}

- (void)onNext {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    if (gTry < gN) RestoreOne(gTry);
    gTry++;
    if (gTry >= gN) { self.status.text = [NSString stringWithFormat:@"%d 个都试完了，重新抓", gN]; gTry = 0; return; }
    [self onTry];
}

- (void)onLock {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    int idx = MIN(gTry, gN - 1);
    if (gLockTimer) [gLockTimer invalidate];
    gLockTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        WriteVal(gC[idx].a, gC[idx].t, 999999);
    }];
    self.status.text = [NSString stringWithFormat:@"已锁定第%d名 @0x%lx", idx + 1, (unsigned long)gC[idx].a];
    LOG(@"锁定第%d名 0x%lx", idx + 1, (unsigned long)gC[idx].a);
}

- (void)onUnlock {
    if (gLockTimer) { [gLockTimer invalidate]; gLockTimer = nil; }
    if (gVerifyTimer) { [gVerifyTimer invalidate]; gVerifyTimer = nil; }
    self.status.text = @"已解除锁定";
}

- (void)onClose { if (self.panel) self.panel.hidden = YES; [self.field resignFirstResponder]; }

- (UIButton *)mkBtn:(NSString *)title action:(SEL)sel x:(CGFloat)x y:(CGFloat)y w:(CGFloat)w {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(x, y, w, 34);
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:13.5];
    b.backgroundColor = [UIColor colorWithWhite:0.26 alpha:0.96];
    b.layer.cornerRadius = 8;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildPanel {
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(12, 66, 306, 402)];
    p.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    p.layer.cornerRadius = 14;
    p.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, 240, 22)];
    title.text = @"铁锈战争 · 金币 v5";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:16];
    [p addSubview:title];

    UIButton *close = [self mkBtn:@"✕" action:@selector(onClose) x:262 y:8 w:32];
    close.frame = CGRectMake(262, 8, 32, 26);
    [p addSubview:close];

    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(14, 42, 278, 38)];
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.93];
    tf.layer.cornerRadius = 8;
    tf.keyboardType = UIKeyboardTypeNumberPad;
    tf.placeholder = @"填屏幕上当前金币，大致准确即可";
    tf.font = [UIFont systemFontOfSize:15];
    tf.textColor = [UIColor blackColor];
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 1)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    self.field = tf;
    [p addSubview:tf];

    [p addSubview:[self mkBtn:@"① 开始追踪" action:@selector(onStart) x:14 y:88 w:136]];
    [p addSubview:[self mkBtn:@"② 监听下跌" action:@selector(onWatch) x:158 y:88 w:136]];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(14, 128, 278, 58)];
    st.text = @"候选 0";
    st.textColor = [UIColor colorWithRed:0.62 green:1.0 blue:0.72 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12];
    st.numberOfLines = 4;
    self.status = st;
    [p addSubview:st];

    [p addSubview:[self mkBtn:@"试写入 999999" action:@selector(onTry) x:14 y:190 w:136]];
    [p addSubview:[self mkBtn:@"还原·试下一个" action:@selector(onNext) x:158 y:190 w:136]];
    [p addSubview:[self mkBtn:@"锁定 999999" action:@selector(onLock) x:14 y:232 w:136]];
    [p addSubview:[self mkBtn:@"解除锁定" action:@selector(onUnlock) x:158 y:232 w:136]];

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, 276, 278, 112)];
    tip.text = @"v5 只找 double（金币就是 double 存的）：\n1) 填金币数 → ① 开始追踪（等 5 秒，候选通常只剩几个）\n2) 点「试写入 999999」看右上角金币变没变\n3) 没变点「还原·试下一个」，通常前两个就中";
    tip.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    tip.font = [UIFont systemFontOfSize:11];
    tip.numberOfLines = 7;
    [p addSubview:tip];

    self.panel = p;
}

- (void)onDrag:(UIPanGestureRecognizer *)g {
    UIView *v = g.view;
    CGPoint t = [g translationInView:v.superview];
    v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    [g setTranslation:CGPointMake(0,0) inView:v.superview];
}

@end

static void attachAll(void) {
    UIWindow *w = KeyWin();
    if (!w) return;
    if (!gCtl) {
        gCtl = [[RustCheat alloc] init];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(w.bounds.size.width - 68, w.bounds.size.height * 0.32, 54, 54);
        b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
        b.layer.cornerRadius = 27;
        b.layer.borderWidth = 1.5;
        b.layer.borderColor = [UIColor colorWithRed:0.4 green:0.9 blue:0.5 alpha:0.9].CGColor;
        [b setTitle:@"💰" forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:26];
        [b addTarget:gCtl action:@selector(showPanel) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:gCtl action:@selector(onDrag:)];
        [b addGestureRecognizer:pan];
        gCtl.btn = b;
        [w addSubview:b];
        LOG(@"悬浮按钮已挂载 %@", NSStringFromCGRect(w.bounds));
    }
    if (gCtl.panel && gCtl.panel.superview == nil) [w addSubview:gCtl.panel];
    if (gCtl.btn.superview == nil) [w addSubview:gCtl.btn];
}

__attribute__((constructor)) static void rust_cheat_init(void) {
    @autoreleasepool {
        @try {
            NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            if (paths.count > 0) gLogPath = [paths[0] stringByAppendingPathComponent:@"rust_cheat.log"];
        } @catch (NSException *e) { }
        LOG(@"======== rust_cheat v5 启动 ========");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { LOG(@"挂载异常 %@", e); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { }
        });
    }
}
