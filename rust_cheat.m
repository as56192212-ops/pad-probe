// rust_cheat.m (v8) —— 铁锈战争 iOS 金币悬浮窗
// v8：两个输入框都加文字标签；全自动改窄下限(300)+候选上限提高，不再卡死；
//     自动试写期间冻结候选池；死数据不再自动锁定；后台低优先级+可中断。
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

#define kGCAP    400000
#define kPERWIN  2000
#define kWinSize (16u << 20)

typedef struct {
    uintptr_t a;
    int8_t    t;
    int32_t   v;
    int32_t   d;
    int32_t   drop;
    int8_t    rounds;
    int32_t   orig;
    float     origf;
} Cand;

static Cand  *gC = NULL;
static int    gN = 0, gRounds = 0, gTry = 0;
static int    gWatch = 0, gAuto = 0, gAutoTrial = 0;
static int    gAutoFallback = -1;
static volatile int gScanCancel = 0, gScanning = 0;
static int32_t gTyped = 0, gTarget = 999999;
static char  *gBuf = NULL, *gBuf2 = NULL;
static const size_t kChunk = (8u << 20);
static NSString *gLogPath = nil;
static NSTimer *gTrackTimer = nil, *gLockTimer = nil, *gVerifyTimer = nil, *gAutoTimer = nil;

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

// 只找"整数值的 double"，值域 [lo, hi]
static void scanRange(int32_t lo, int32_t hi) {
    if (!gC && !(gC = (Cand *)malloc(sizeof(Cand) * kGCAP))) { LOG(@"内存不足"); return; }
    if (!gBuf && !(gBuf = (char *)malloc(kChunk))) { LOG(@"内存不足"); return; }
    if (hi < lo) { int32_t t = lo; lo = hi; hi = t; }
    if (hi - lo < 200) hi = lo + 200;
    gN = 0; gRounds = 0; gTry = 0; gWatch = 0; gAutoTrial = 0; gAutoFallback = -1;
    gScanCancel = 0; gScanning = 1;
    vm_address_t addr = 0;
    size_t scanned = 0;
    int regions = 0;
    while (1) {
        if (gScanCancel) { LOG(@"扫描被取消"); break; }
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
        if (!(info.protection & VM_PROT_WRITE) || rsize <= 4096) continue;
        if (tag == 12) continue;
        regions++;
        int winHit = 0;
        size_t winBase = 0;
        size_t off = 0;
        while (off < rsize && gN < kGCAP) {
            if (gScanCancel) break;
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
                if (((ra + i) & 7) != 0) continue;
                double cd; memcpy(&cd, gBuf + i, 8);
                if (!(cd >= (double)lo && cd <= (double)hi)) continue;
                int32_t iv = (int32_t)cd;
                if ((double)iv != cd) continue;
                gC[gN].a = ra + i; gC[gN].t = 2; gC[gN].v = iv; gC[gN].d = 0; gC[gN].drop = 0; gC[gN].rounds = 0;
                gN++; winHit++;
            }
            off += gotn;
        }
    }
    gScanning = 0;
    LOG(@"抓取[%d,%d] 段%d 扫%dMB 候选%d", lo, hi, regions, (int)(scanned >> 20), gN);
}

static void pollRound(void) {
    if (gN == 0) return;
    int before = gN, k = 0;
    BOOL converge = (gRounds < 6);
    for (int i = 0; i < gN; i++) {
        int32_t v = 0;
        if (!ReadVal(gC[i].a, gC[i].t, &v)) continue;
        int32_t d = v - gC[i].v;
        if (converge) {
            if (d < 1 || d > 500000) continue;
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
    LOG(@"轮%d 收敛%@ %d→%d 下跌%d", gRounds, converge ? @"Y" : @"N", before, gN, drops);
}

static int cmpCand(const void *pa, const void *pb) {
    const Cand *x = (const Cand *)pa, *y = (const Cand *)pb;
    if (gWatch) { if (x->drop != y->drop) return (int)y->drop - (int)x->drop; }
    if (x->rounds != y->rounds) return (int)y->rounds - (int)x->rounds;
    if (gTyped <= 0) return 0;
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
    LOG(@"试写第%d名 0x%lx 原值%d → %d %@", idx + 1, (unsigned long)gC[idx].a, iv, target, ok ? @"OK" : @"FAIL");
    if (msg) *msg = [NSString stringWithFormat:@"第%d名 @0x%lx 原值%d → %d",
                     idx + 1, (unsigned long)gC[idx].a, iv, target];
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
@property (nonatomic, strong) UITextField *tfield;
@property (nonatomic, strong) UILabel *status;
- (void)showPanel;
- (void)buildPanel;
- (void)onAuto;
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

- (int32_t)valueOf:(UITextField *)tf fallback:(int32_t)def {
    if (!tf) return def;
    NSString *t = tf.text ?: @"";
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@""];
    if (t.length == 0) return def;
    double d = [t doubleValue];
    if (d < 1) return def;
    if (d > 1999999999.0) d = 1999999999.0;
    return (int32_t)d;
}

- (int32_t)inputValue { return [self valueOf:self.field fallback:0]; }
- (int32_t)targetValue { return [self valueOf:self.tfield fallback:999999]; }

- (void)refresh {
    int drops = CountDrops();
    int idx = (gN > 0) ? MIN(gTry, gN - 1) : 0;
    NSMutableString *s = [NSMutableString stringWithFormat:@"候选 %d · 已轮 %d · 目标 %d", gN, gRounds, gTarget];
    if (drops > 0) [s appendFormat:@" · 下跌 %d", drops];
    if (gN > 0) {
        int32_t v = 0;
        if (ReadVal(gC[idx].a, gC[idx].t, &v))
            [s appendFormat:@"\n第%d名 现值%d", idx + 1, v];
    }
    if (gWatch && drops == 0) [s appendString:@"\n去造个东西花钱"];
    self.status.text = s;
}

- (void)stopTrack { if (gTrackTimer) { [gTrackTimer invalidate]; gTrackTimer = nil; } }

- (void)startPolling {
    [self stopTrack];
    gTrackTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            pollRound();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gAuto && gRounds >= 6 && !gAutoTrial) {
                    gAutoTrial = 1;
                    [self stopTrack];
                    sortCands();
                    [self autoNext];
                    return;
                }
                sortCands();
                [self refresh];
            });
        });
    }];
}

- (void)showPanel {
    if (!self.panel) [self buildPanel];
    self.panel.hidden = NO;
    [self refresh];
}

- (void)onAuto {
    if (gScanning) { self.status.text = @"上一个扫描还没结束，等一下"; return; }
    [self.field resignFirstResponder];
    [self.tfield resignFirstResponder];
    [self stopTrack];
    [self onUnlock];
    gTarget = [self targetValue];
    gAuto = 1; gAutoTrial = 0; gAutoFallback = -1;
    int32_t typed = [self inputValue];
    gTyped = (typed > 0) ? typed : 0;
    gN = 0; gRounds = 0; gTry = 0;
    int32_t lo = 300, hi = 3000000;
    if (typed > 0) { lo = typed - 200; hi = typed + 20000; }
    self.status.text = [NSString stringWithFormat:@"⚡全自动：抓取 %d~%d", lo, hi];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        scanRange(lo, hi);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gN == 0) {
                self.status.text = @"一个候选都没有：先造几个采集器让金币涨起来，再点⚡";
                gAuto = 0;
                return;
            }
            [self refresh];
            [self startPolling];
        });
    });
}

- (void)autoNext {
    if (gTry >= gN || gTry >= 30) {
        gAuto = 0;
        if (gAutoFallback >= 0) {
            gTry = gAutoFallback;
            [self autoWriteOnce:gAutoFallback];
        } else if (gN > 0) {
            gTry = 0;
            [self autoWriteOnce:0];
        } else {
            self.status.text = @"没筛出候选，先造采集器让金币涨起来";
        }
        return;
    }
    int idx = gTry;
    int32_t iv = 0; float fv = 0;
    if (!ReadOrig(gC[idx].a, gC[idx].t, &iv, &fv)) { gTry++; [self autoNext]; return; }
    gC[idx].orig = iv; gC[idx].origf = fv;
    WriteVal(gC[idx].a, gC[idx].t, gTarget);
    LOG(@"自动试写第%d/%d名 0x%lx 原值%d → %d", idx + 1, gN, (unsigned long)gC[idx].a, iv, gTarget);
    self.status.text = [NSString stringWithFormat:@"自动试写第 %d/%d 个…", idx + 1, gN];

    __block int cnt = 0;
    __block BOOL snapped = NO, grew = NO, same = YES;
    if (gAutoTimer) [gAutoTimer invalidate];
    gAutoTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 repeats:YES block:^(NSTimer *t) {
        int32_t now = 0;
        if (ReadVal(gC[idx].a, gC[idx].t, &now)) {
            if (now < (int32_t)(gTarget * 0.8)) snapped = YES;
            if (now > gTarget) grew = YES;
            if (now != gTarget) same = NO;
        }
        cnt++;
        if (cnt < 4) return;
        [t invalidate];
        if (!snapped && grew) {
            LOG(@"自动命中第%d名 0x%lx", idx + 1, (unsigned long)gC[idx].a);
            gTry = idx;
            gAuto = 0;
            [self onLock];
        } else if (!snapped && same) {
            LOG(@"自动第%d名 值没被改写（疑似死数据），记下", idx + 1);
            if (gAutoFallback < 0) gAutoFallback = idx;
            WriteOrig(gC[idx].a, gC[idx].t, gC[idx].orig, gC[idx].origf);
            gTry++;
            [self autoNext];
        } else {
            LOG(@"自动第%d名 被改写回 %d，放弃", idx + 1, gC[idx].v);
            WriteOrig(gC[idx].a, gC[idx].t, gC[idx].orig, gC[idx].origf);
            gTry++;
            [self autoNext];
        }
    }];
}

- (void)autoWriteOnce:(int)idx {
    int32_t iv = 0; float fv = 0;
    if (!ReadOrig(gC[idx].a, gC[idx].t, &iv, &fv)) { self.status.text = @"读取失败"; return; }
    gC[idx].orig = iv; gC[idx].origf = fv;
    WriteVal(gC[idx].a, gC[idx].t, gTarget);
    LOG(@"兜底写一次第%d名 0x%lx 原值%d → %d", idx + 1, (unsigned long)gC[idx].a, iv, gTarget);
    self.status.text = [NSString stringWithFormat:@"自动没抓住，先写了第%d名一次\n看金币变没变；没变按「还原·试下一个」", idx + 1];
}

- (void)onStart {
    int32_t v = [self inputValue];
    if (v <= 0) { self.status.text = @"手动模式要先在第一个框填屏幕上的金币数"; return; }
    if (gScanning) { self.status.text = @"上一个扫描还没结束，等一下"; return; }
    [self.field resignFirstResponder];
    [self.tfield resignFirstResponder];
    [self stopTrack];
    [self onUnlock];
    gAuto = 0; gAutoTrial = 0;
    gTyped = v;
    gTarget = [self targetValue];
    gN = 0; gRounds = 0; gTry = 0; gWatch = 0;
    self.status.text = @"抓取中…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        scanRange(v - 200, v + 20000);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refresh];
            [self startPolling];
        });
    });
}

- (void)onWatch {
    if (gN == 0) { self.status.text = @"先抓一次"; return; }
    gWatch = 1; gTry = 0;
    self.status.text = @"已开监听：回游戏造个东西花钱，回来看「下跌」";
    LOG(@"开启下跌监听 候选%d", gN);
    if (!gTrackTimer) [self startPolling];
}

- (void)onTry {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    if (gTry >= gN) gTry = 0;
    gTarget = [self targetValue];
    NSString *m = nil;
    BOOL ok = TryOne(gTry, gTarget, &m);
    self.status.text = ok ? [NSString stringWithFormat:@"%@\n看金币变没变", m] : @"写入失败";
    if (ok) {
        int idx = gTry;
        int32_t tv = gTarget;
        if (gVerifyTimer) [gVerifyTimer invalidate];
        gVerifyTimer = [NSTimer scheduledTimerWithTimeInterval:1.3 repeats:NO block:^(NSTimer *t) {
            int32_t now = 0;
            NSString *tail = @"";
            if (ReadVal(gC[idx].a, gC[idx].t, &now)) {
                if (now == tv) tail = @"值仍等于目标（死数据）";
                else tail = [NSString stringWithFormat:@"已被改写为 %d", now];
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
    int32_t tv = gTarget;
    if (gLockTimer) [gLockTimer invalidate];
    [self stopTrack];
    gLockTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        WriteVal(gC[idx].a, gC[idx].t, tv);
    }];
    self.status.text = [NSString stringWithFormat:@"已锁定第%d名 @0x%lx = %d", idx + 1, (unsigned long)gC[idx].a, tv];
    LOG(@"锁定第%d名 0x%lx = %d", idx + 1, (unsigned long)gC[idx].a, tv);
}

- (void)onUnlock {
    if (gLockTimer) { [gLockTimer invalidate]; gLockTimer = nil; }
    if (gVerifyTimer) { [gVerifyTimer invalidate]; gVerifyTimer = nil; }
    if (gAutoTimer) { [gAutoTimer invalidate]; gAutoTimer = nil; }
}

- (void)onClose { if (self.panel) self.panel.hidden = YES; [self.field resignFirstResponder]; [self.tfield resignFirstResponder]; }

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

- (UILabel *)mkLabel:(NSString *)t y:(CGFloat)y {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(15, y, 280, 15)];
    l.text = t;
    l.textColor = [UIColor colorWithRed:0.55 green:0.85 blue:0.95 alpha:1.0];
    l.font = [UIFont boldSystemFontOfSize:11.5];
    return l;
}

- (UITextField *)mkField:(CGRect)r placeholder:(NSString *)ph {
    UITextField *tf = [[UITextField alloc] initWithFrame:r];
    tf.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.93];
    tf.layer.cornerRadius = 8;
    tf.keyboardType = UIKeyboardTypeNumberPad;
    tf.placeholder = ph;
    tf.font = [UIFont systemFontOfSize:15];
    tf.textColor = [UIColor blackColor];
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 1)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    return tf;
}

- (void)buildPanel {
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(10, 40, 314, 520)];
    p.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.83];
    p.layer.cornerRadius = 14;
    p.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 250, 22)];
    title.text = @"铁锈战争 · 金币 v8";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:16];
    [p addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(268, 6, 36, 26);
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.backgroundColor = [UIColor colorWithWhite:0.26 alpha:0.96];
    close.layer.cornerRadius = 8;
    [close addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [p addSubview:close];

    [p addSubview:[self mkLabel:@"① 当前金币 —— 只在「手动追踪」时填（全自动不用填）" y:34]];
    self.field = [self mkField:CGRectMake(14, 51, 286, 34) placeholder:@"例：8650"];
    [p addSubview:self.field];

    [p addSubview:[self mkLabel:@"② 要写入的数值 —— 改金币目标（默认 999999）" y:92]];
    self.tfield = [self mkField:CGRectMake(14, 109, 286, 34) placeholder:@"999999"];
    [p addSubview:self.tfield];

    [p addSubview:[self mkBtn:@"⚡ 全自动（不用填 ①，自动找+锁定）" action:@selector(onAuto) x:14 y:152 w:286]];

    [p addSubview:[self mkBtn:@"① 手动追踪" action:@selector(onStart) x:14 y:194 w:137]];
    [p addSubview:[self mkBtn:@"② 监听下跌" action:@selector(onWatch) x:163 y:194 w:137]];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(14, 234, 286, 54)];
    st.text = @"候选 0";
    st.textColor = [UIColor colorWithRed:0.62 green:1.0 blue:0.72 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12];
    st.numberOfLines = 4;
    self.status = st;
    [p addSubview:st];

    [p addSubview:[self mkBtn:@"试写入" action:@selector(onTry) x:14 y:292 w:137]];
    [p addSubview:[self mkBtn:@"还原·试下一个" action:@selector(onNext) x:163 y:292 w:137]];
    [p addSubview:[self mkBtn:@"锁定" action:@selector(onLock) x:14 y:334 w:137]];
    [p addSubview:[self mkBtn:@"解除锁定" action:@selector(onUnlock) x:163 y:334 w:137]];

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, 376, 286, 136)];
    tip.text = @"⚡ 全自动：不填 ①，扫描 → 筛 6 轮“一直在涨”→ 自动试写判定 → 命中即锁定（约 20~40 秒）。\n想更快：先在 ① 填个大致金币数。\n手动：填 ① → 手动追踪 → 等 12 秒 → 试写入 → 锁定。";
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
        LOG(@"======== rust_cheat v8 启动 ========");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { LOG(@"挂载异常 %@", e); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { }
        });
    }
}
