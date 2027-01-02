// rust_cheat.m (v14) —— 铁锈战争 iOS 金币 + 建造加速（同一个面板）
// v14：建造扫描上限提到 30 万（v13 只扫了一半内存就被打满截断）；收敛只做 2 轮，
//      保留几十个“稳定增长”的候选一起压 100%（不再只压 1 个，避免筛掉真进度）。
// v11：兄弟槽不再依赖“也进候选表”——直接读 ±24 字节里值相近的 double 当兄弟，整簇同写；
//      这样即使真值那一半被游戏每帧刷新（候选表里只剩影子槽），两个槽也一起压住。
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#include <stdarg.h>
#include <unistd.h>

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
    int8_t    tried;
} Cand;

static Cand  *gC = NULL;
static int    gN = 0, gRounds = 0, gTry = 0;
static int    gWatch = 0, gAuto = 0, gAutoTrial = 0;
static int    gCluster[8]; static int gClN = 0; static int gTriedGroups = 0;
static uintptr_t gSibA[16]; static int8_t gSibT[16]; static int32_t gSibOrig[16]; static int gSibN = 0;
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
    gN = 0; gRounds = 0; gTry = 0; gWatch = 0; gAutoTrial = 0; gAutoFallback = -1; gClN = 0; gTriedGroups = 0;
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
                gC[gN].a = ra + i; gC[gN].t = 2; gC[gN].v = iv; gC[gN].d = 0; gC[gN].drop = 0; gC[gN].rounds = 0; gC[gN].tried = 0; gC[gN].orig = 0; gC[gN].origf = 0;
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

// 把地址相差 <=24 字节的候选归成一组（同一个对象/数组里的兄弟字段）
// 并且不管邻居有没有进候选表，都直接读 ±24 字节：值相近的 double 就当兄弟槽，一起写
static void findSiblings(int seed) {
    gSibN = 0;
    if (seed < 0 || seed >= gN) return;
    uintptr_t base = gC[seed].a;
    double sv = (double)gC[seed].v;
    if (sv < 300) sv = 300;
    for (int off = -24; off <= 24; off += 8) {
        if (off == 0) continue;
        if (gSibN >= 16) break;
        uintptr_t a = base + off;
        if ((a & 7) != 0) continue;
        double d = 0;
        if (!ReadRaw(a, &d, 8)) continue;
        if (d < 300.0 || d > 5.0e6) continue;
        int32_t iv = (int32_t)d;
        if ((double)iv != d) continue;
        double diff = d - sv; if (diff < 0) diff = -diff;
        double tol = sv * 0.35; if (tol < 500.0) tol = 500.0;
        if (diff > tol) continue;
        int dup = 0;
        for (int k = 0; k < gClN; k++) if (gC[gCluster[k]].a == a) dup = 1;
        for (int k = 0; k < gSibN; k++) if (gSibA[k] == a) dup = 1;
        if (dup) continue;
        gSibA[gSibN] = a; gSibT[gSibN] = 2; gSibOrig[gSibN] = iv; gSibN++;
    }
}

static void buildCluster(int seed) {
    gClN = 0;
    gSibN = 0;
    if (seed < 0 || seed >= gN) return;
    uintptr_t base = gC[seed].a;
    for (int j = 0; j < gN && gClN < 8; j++) {
        uintptr_t a = gC[j].a;
        uintptr_t d = (a > base) ? (a - base) : (base - a);
        if (d <= 24) gCluster[gClN++] = j;
    }
    if (gClN == 0) { gCluster[0] = seed; gClN = 1; }
    findSiblings(seed);
}

// 把整簇写成同一个目标值
static void writeCluster(int32_t tv) {
    for (int k = 0; k < gClN; k++) {
        int j = gCluster[k];
        WriteVal(gC[j].a, gC[j].t, tv);
    }
    for (int k = 0; k < gSibN; k++) WriteVal(gSibA[k], gSibT[k], tv);
}

// 整簇还原
static void restoreCluster(void) {
    for (int k = 0; k < gClN; k++) {
        int j = gCluster[k];
        WriteOrig(gC[j].a, gC[j].t, gC[j].orig, gC[j].origf);
    }
    for (int k = 0; k < gSibN; k++) {
        double dd = (double)gSibOrig[k];
        WriteBytes(gSibA[k], &dd, 8);
    }
}

// 记下整簇原值
static void saveClusterOrig(void) {
    for (int k = 0; k < gClN; k++) {
        int j = gCluster[k];
        int32_t iv = 0; float fv = 0;
        if (ReadOrig(gC[j].a, gC[j].t, &iv, &fv)) { gC[j].orig = iv; gC[j].origf = fv; }
    }
    for (int k = 0; k < gSibN; k++) {
        double d = 0;
        if (ReadRaw(gSibA[k], &d, 8)) gSibOrig[k] = (int32_t)d;
    }
}

// 打印簇地址附近的内存布局，便于下次排查
static void dumpCluster(void) {
    if (gClN == 0) return;
    uintptr_t base = gC[gCluster[0]].a & ~(uintptr_t)7;
    NSMutableString *ms = [NSMutableString string];
    for (int off = -32; off <= 32; off += 8) {
        uintptr_t a = base + off;
        double d = 0; int32_t i32 = 0; float f32 = 0; int64_t i64 = 0;
        if (!ReadRaw(a, &d, 8)) continue;
        memcpy(&i64, &d, 8); memcpy(&i32, &d, 4); memcpy(&f32, &d, 4);
        [ms appendFormat:@"\n  %+d d=%.1f i32=%d f32=%.1f", off, d, i32, (double)f32];
    }
    LOG(@"簇布局 base=0x%lx 簇大小=%d%@", (unsigned long)base, gClN, ms);
}

// 选下一组待试的簇：成对簇（>=2）优先，其次同档里数值小的优先
// 依据：真金币总带着一个 8 字节相邻的兄弟槽；而单调大计数器（几十万上百万那种）通常是孤零零一个
static int pickNextGroup(void) {
    int best = -1;
    long bestScore = -1;
    for (int i = 0; i < gN; i++) {
        if (gC[i].tried) continue;
        buildCluster(i);
        int32_t minv = 0x7fffffff;
        for (int k = 0; k < gClN; k++) {
            int32_t v = gC[gCluster[k]].v;
            if (v < minv) minv = v;
        }
        long score = (long)(((gClN + gSibN) >= 2) ? 2 : 1) * 1000000000L - (long)minv;
        if (score > bestScore) { bestScore = score; best = i; }
    }
    return best;
}

static int CountDrops(void) {
    int n = 0;
    for (int i = 0; i < gN; i++) if (gC[i].drop > 0) n++;
    return n;
}

static BOOL TryOne(int idx, int32_t target, NSString **msg) {
    if (idx < 0 || idx >= gN) return NO;
    buildCluster(idx);
    saveClusterOrig();
    writeCluster(target);
    LOG(@"试写簇 seed=第%d名 0x%lx 簇%d 目标%d", idx + 1, (unsigned long)gC[idx].a, gClN, target);
    if (msg) *msg = [NSString stringWithFormat:@"第%d名 @0x%lx 簇%d → %d",
                     idx + 1, (unsigned long)gC[idx].a, gClN, target];
    return YES;
}

static void RestoreOne(int idx) {
    if (idx < 0 || idx >= gN) return;
    buildCluster(idx);
    restoreCluster();
    LOG(@"还原簇 seed=第%d名 簇%d", idx + 1, gClN);
}

// ================= 建造加速（只影响自己） =================
// 思路：在建单位的“建造进度”是 0~1 的 float，随时间稳定增长。
// 扫 0~1 的 float → 连续 4 轮“稳定增长”收敛 → 每 0.3 秒写 1.0 = 己方在建单位瞬间完成。
#define kFCAP   300000
#define kFPERWIN 2000
typedef struct { uintptr_t a; float v; } FCand;
static FCand *gF = NULL;
static int gFn = 0, gFRounds = 0;
static volatile int gFCancel = 0;
static NSTimer *gBTimer = nil;

static void scanFloats(void) {
    if (!gF && !(gF = (FCand *)malloc(sizeof(FCand) * kFCAP))) { LOG(@"建造：内存不足"); return; }
    if (!gBuf && !(gBuf = (char *)malloc(kChunk))) { LOG(@"建造：内存不足"); return; }
    gFn = 0; gFRounds = 1; gFCancel = 0;
    vm_address_t addr = 0;
    size_t scanned = 0;
    while (1) {
        if (gFCancel) break;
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
        size_t off = 0, winBase = 0;
        int winHit = 0, hits = 0;
        while (off < rsize && gFn < kFCAP) {
            if (gFCancel) break;
            if (off - winBase >= kWinSize) { winBase = off; winHit = 0; }
            if (winHit >= kFPERWIN) { off += kWinSize - (off - winBase); continue; }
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
            for (; i + 4 <= gotn && gFn < kFCAP; i += 4) {
                if (winHit >= kFPERWIN) break;
                float f = 0; memcpy(&f, gBuf + i, 4);
                if (!(f > 0.002f && f < 0.998f)) continue;
                gF[gFn].a = ra + i; gF[gFn].v = f;
                gFn++; winHit++; hits++;
            }
            off += gotn;
        }
    }
    LOG(@"建造抓取：扫%dMB 候选%d（每窗命中上限已生效）", (int)(scanned >> 20), gFn);
}

// 再采样一轮：只留“稳定增长”的
static void filterFloats(int round) {
    int before = gFn, k = 0;
    for (int i = 0; i < gFn; i++) {
        float now = 0;
        if (!ReadRaw(gF[i].a, &now, 4)) continue;
        if (!(now > 0.002f && now < 0.998f)) continue;
        float d = now - gF[i].v;
        if (d < 0.002f || d > 0.45f) continue;
        gF[k].a = gF[i].a; gF[k].v = now; k++;
    }
    gFn = k;
    gFRounds = round;
    LOG(@"建造轮%d 收敛 %d→%d", round, before, gFn);
}

static void writeFloatsOne(void) {
    float one = 0.999f;
    int lim = (gFn > 400) ? 400 : gFn;
    for (int i = 0; i < lim; i++) {
        float cur = 0;
        if (!ReadRaw(gF[i].a, &cur, 4)) continue;
        if (cur >= 0.99f) continue;
        WriteBytes(gF[i].a, &one, 4);
    }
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
@property (nonatomic, strong) UIView *panel2;
@property (nonatomic, strong) UILabel *status2;
- (void)showPanel2;
- (void)buildPanel2;
- (void)onBuildScan;
- (void)onBuildGo;
- (void)onBuildStop;
- (void)refreshBuild;
- (void)hidePanel2;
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
    [self refreshBuild];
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
    int seed = pickNextGroup();
    if (seed < 0 || gTriedGroups >= 30) {
        gAuto = 0;
        int pick = (gAutoFallback >= 0) ? gAutoFallback : -1;
        if (pick < 0) {
            int32_t bestv = 0x7fffffff;
            for (int i = 0; i < gN; i++) {
                if (gC[i].v > 200000 || gC[i].v < 300) continue;
                if (gC[i].v < bestv) { bestv = gC[i].v; pick = i; }
            }
        }
        if (pick >= 0 && gN > 0) {
            gTry = pick;
            [self autoWriteOnce:pick];
        } else if (gN > 0) {
            self.status.text = @"筛出来的都是计数器，没傻瓜金币\n在 ① 里填一下屏幕金币数再点⚡最稳";
            return;
        } else {
            self.status.text = @"没筛出候选，先造采集器让金币涨起来";
        }
        return;
    }
    buildCluster(seed);
    for (int k = 0; k < gClN; k++) gC[gCluster[k]].tried = 1;
    gTriedGroups++;
    saveClusterOrig();
    writeCluster(gTarget);
    LOG(@"自动试写 第%d个 候选簇%d+兄弟%d seed=0x%lx 原值%d 增幅%d 目标%d", gTriedGroups, gClN, gSibN,
        (unsigned long)gC[seed].a, gC[seed].v, gC[seed].d, gTarget);
    self.status.text = [NSString stringWithFormat:@"自动试写第 %d 组（候选%d+兄弟%d 值%d）…", gTriedGroups, gClN, gSibN, gC[seed].v];

    __block int cnt = 0;
    __block BOOL grew = NO, hold = NO, allBack = YES, anyRevert = NO;
    __block int32_t fin = 0;
    if (gAutoTimer) [gAutoTimer invalidate];
    gAutoTimer = [NSTimer scheduledTimerWithTimeInterval:0.6 repeats:YES block:^(NSTimer *t) {
        for (int k = 0; k < gClN + gSibN; k++) {
            uintptr_t aa; int8_t tt;
            if (k < gClN) { aa = gC[gCluster[k]].a; tt = gC[gCluster[k]].t; }
            else { aa = gSibA[k - gClN]; tt = gSibT[k - gClN]; }
            int32_t now = 0;
            if (!ReadVal(aa, tt, &now)) continue;
            if (now > gTarget) { grew = YES; hold = YES; if (now > fin) fin = now; }
            else if (now >= (int32_t)(gTarget * 0.99)) { hold = YES; if (now > fin) fin = now; }
            if (now > (int32_t)(gTarget * 0.5)) allBack = NO;
            if (now < (int32_t)(gTarget * 0.5)) anyRevert = YES;
        }
        cnt++;
        if (cnt < 4) return;
        [t invalidate];
        BOOL paired = ((gClN + gSibN) >= 2);
        BOOL smallGain = (fin - gTarget) <= 600;
        if (paired && (grew || hold)) {
            LOG(@"自动命中 成对簇(候选%d+兄弟%d) seed=0x%lx grew=%d hold=%d revert=%d", gClN, gSibN, (unsigned long)gC[seed].a, grew, hold, anyRevert);
            dumpCluster();
            gTry = seed;
            gAuto = 0;
            [self onLock];
        } else if (!paired && grew && smallGain) {
            LOG(@"自动命中 单槽 seed=0x%lx 小步增长%d", (unsigned long)gC[seed].a, fin - gTarget);
            dumpCluster();
            gTry = seed;
            gAuto = 0;
            [self onLock];
        } else if (!paired && grew) {
            LOG(@"自动 单槽 0x%lx 写入后猛涨%d（像计数器，不是金币），跳过", (unsigned long)gC[seed].a, fin - gTarget);
            if (gAutoFallback < 0) gAutoFallback = seed;
            restoreCluster();
            gTry++;
            [self autoNext];
        } else if (allBack) {
            LOG(@"自动 簇%d 全部被改写回原值，换下一组", gClN);
            restoreCluster();
            gTry++;
            [self autoNext];
        } else {
            LOG(@"自动 簇%d 部分保留，先记下", gClN);
            if (gAutoFallback < 0) gAutoFallback = seed;
            restoreCluster();
            gTry++;
            [self autoNext];
        }
    }];
}

- (void)autoWriteOnce:(int)idx {
    buildCluster(idx);
    saveClusterOrig();
    writeCluster(gTarget);
    LOG(@"兜底写一次 簇%d seed=0x%lx 目标%d", gClN, (unsigned long)gC[idx].a, gTarget);
    self.status.text = [NSString stringWithFormat:@"自动没抓住，先写了第%d名(簇%d)一次\n看金币变没变；没变按「还原·试下一个」", idx + 1, gClN];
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
    buildCluster(idx);
    saveClusterOrig();
    dumpCluster();
    if (gLockTimer) [gLockTimer invalidate];
    [self stopTrack];
    int cl = gClN;
    gLockTimer = [NSTimer scheduledTimerWithTimeInterval:0.35 repeats:YES block:^(NSTimer *t) {
        for (int k = 0; k < cl; k++) {
            int j = gCluster[k];
            WriteVal(gC[j].a, gC[j].t, tv);
        }
    }];
    self.status.text = [NSString stringWithFormat:@"已锁定第%d名(簇%d) @0x%lx = %d",
                        idx + 1, cl, (unsigned long)gC[idx].a, tv];
    LOG(@"锁定 簇%d seed=0x%lx = %d（每0.35秒写整簇）", cl, (unsigned long)gC[idx].a, tv);
}

- (void)onUnlock {
    if (gLockTimer) { [gLockTimer invalidate]; gLockTimer = nil; }
    if (gVerifyTimer) { [gVerifyTimer invalidate]; gVerifyTimer = nil; }
    if (gAutoTimer) { [gAutoTimer invalidate]; gAutoTimer = nil; }
}

// ---------- 建造加速 ----------
- (void)refreshBuild {
    NSMutableString *t = [NSMutableString stringWithFormat:@"候选 %d · 已轮 %d", gFn, gFRounds];
    if (gBTimer) [t appendString:@" · 秒建中"];
    if (gFn > 0) [t appendFormat:@"\n例：0x%lx = %.3f", (unsigned long)gF[0].a, (double)gF[0].v];
    self.status2.text = t;
}

- (void)showPanel2 {
    [self refreshBuild];
}

- (void)onBuildScan {
    if (gFn > 0 && gFRounds >= 2) { [self onBuildGo]; return; }
    self.status2.text = @"采样中：请在游戏里开始造点东西…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        scanFloats();
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshBuild]; });
        for (int r = 2; r <= 3; r++) {
            usleep(1200000);
            filterFloats(r);
            dispatch_async(dispatch_get_main_queue(), ^{ [self refreshBuild]; });
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.status2.text = [NSString stringWithFormat:@"采样完成：候选 %d\n点「② 秒建」试试", gFn];
        });
    });
}

- (void)onBuildGo {
    if (gFn == 0) { self.status2.text = @"先点「① 采样」（要先在游戏里开造）"; return; }
    if (gFn > 400) {
        self.status2.text = [NSString stringWithFormat:@"候选 %d 太多，容易误伤别的数值\n换个“只有自己在造”的时刻重采一次", gFn];
        return;
    }
    if (gBTimer) [gBTimer invalidate];
    gBTimer = [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *t) {
        writeFloatsOne();
    }];
    self.status2.text = [NSString stringWithFormat:@"已开启秒建：压住 %d 个进度值\n回游戏建造看看", gFn];
    LOG(@"建造秒建开启 候选%d", gFn);
    [self refreshBuild];
}

- (void)onBuildStop {
    if (gBTimer) { [gBTimer invalidate]; gBTimer = nil; }
    gFCancel = 1;
    self.status2.text = @"已停止建造加速";
}

- (void)buildPanel2 {
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(10, 40, 314, 336)];
    p.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.88];
    p.layer.cornerRadius = 14;
    p.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 250, 22)];
    title.text = @"建造加速（只影响自己）";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont boldSystemFontOfSize:15.5];
    [p addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(268, 6, 36, 26);
    [close setTitle:@"✕" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.backgroundColor = [UIColor colorWithWhite:0.26 alpha:0.96];
    close.layer.cornerRadius = 8;
    [close addTarget:self action:@selector(onBuildStop) forControlEvents:UIControlEventTouchUpInside];
    [close addTarget:self action:@selector(hidePanel2) forControlEvents:UIControlEventTouchUpInside];
    [p addSubview:close];

    UILabel *l1 = [self mkLabel:@"在游戏里先让 1~2 个工厂开始造东西，再点下面" y:32];
    [p addSubview:l1];

    [p addSubview:[self mkBtn:@"① 采样（扫 0~1 的进度值，约 8 秒）" action:@selector(onBuildScan) x:14 y:54 w:286]];
    [p addSubview:[self mkBtn:@"② 秒建（把进度压到 100%）" action:@selector(onBuildGo) x:14 y:96 w:286]];
    [p addSubview:[self mkBtn:@"停止加速" action:@selector(onBuildStop) x:14 y:138 w:286]];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(14, 180, 286, 52)];
    st.text = @"候选 0";
    st.textColor = [UIColor colorWithRed:0.62 green:1.0 blue:0.72 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12];
    st.numberOfLines = 4;
    self.status2 = st;
    [p addSubview:st];

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, 238, 286, 88)];
    tip.text = @"原理：在建单位有 0~1 的建造进度，只在增长的那个就是它。\n命中的话：造东西会瞬间完成；AI 不受影响（只压自己这台设备里正在增长的进度）。\n如果没效果，重新采样一次（每个新单位进度地址可能不同）。";
    tip.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    tip.font = [UIFont systemFontOfSize:11];
    tip.numberOfLines = 6;
    [p addSubview:tip];

    self.panel2 = p;
}

- (void)hidePanel2 { if (self.panel2) self.panel2.hidden = YES; }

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
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(10, 40, 314, 664)];
    p.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.86];
    p.layer.cornerRadius = 14;
    p.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, 240, 22)];
    title.text = @"铁锈战争 · 金币 v14";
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

    // ============ 金币 ============
    [p addSubview:[self mkLabel:@"① 当前金币 —— 只在「手动追踪」时填（全自动不用填）" y:32]];
    self.field = [self mkField:CGRectMake(14, 49, 286, 34) placeholder:@"例：8650"];
    [p addSubview:self.field];

    [p addSubview:[self mkLabel:@"② 要写入的数值 —— 改金币目标（默认 999999）" y:90]];
    self.tfield = [self mkField:CGRectMake(14, 107, 286, 34) placeholder:@"999999"];
    [p addSubview:self.tfield];

    [p addSubview:[self mkBtn:@"⚡ 全自动（不用填 ①，自动找+锁定）" action:@selector(onAuto) x:14 y:150 w:286]];

    [p addSubview:[self mkBtn:@"① 手动追踪" action:@selector(onStart) x:14 y:192 w:137]];
    [p addSubview:[self mkBtn:@"② 监听下跌" action:@selector(onWatch) x:163 y:192 w:137]];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(14, 232, 286, 48)];
    st.text = @"候选 0";
    st.textColor = [UIColor colorWithRed:0.62 green:1.0 blue:0.72 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12];
    st.numberOfLines = 3;
    self.status = st;
    [p addSubview:st];

    [p addSubview:[self mkBtn:@"试写整簇" action:@selector(onTry) x:14 y:284 w:137]];
    [p addSubview:[self mkBtn:@"还原·试下一个" action:@selector(onNext) x:163 y:284 w:137]];
    [p addSubview:[self mkBtn:@"锁定" action:@selector(onLock) x:14 y:326 w:137]];
    [p addSubview:[self mkBtn:@"解除锁定" action:@selector(onUnlock) x:163 y:326 w:137]];

    // ============ 建造加速（只影响自己） ============
    UILabel *bTitle = [[UILabel alloc] initWithFrame:CGRectMake(14, 368, 286, 16)];
    bTitle.text = @"🏗 建造加速 —— 只影响自己，不影响 AI";
    bTitle.textColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.45 alpha:1.0];
    bTitle.font = [UIFont boldSystemFontOfSize:11.5];
    [p addSubview:bTitle];

    [p addSubview:[self mkBtn:@"① 建造采样" action:@selector(onBuildScan) x:14 y:388 w:137]];
    [p addSubview:[self mkBtn:@"② 秒建" action:@selector(onBuildGo) x:163 y:388 w:137]];
    [p addSubview:[self mkBtn:@"停止建造加速" action:@selector(onBuildStop) x:14 y:430 w:286]];

    UILabel *st2 = [[UILabel alloc] initWithFrame:CGRectMake(14, 470, 286, 44)];
    st2.text = @"建造候选 0";
    st2.textColor = [UIColor colorWithRed:0.85 green:0.85 blue:1.0 alpha:1.0];
    st2.font = [UIFont systemFontOfSize:12];
    st2.numberOfLines = 3;
    self.status2 = st2;
    [p addSubview:st2];

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, 518, 286, 138)];
    tip.text = @"金币：不填 ① 直接点 ⚡，约 12 秒锁定。\n建造：先让 1~2 个工厂开造 → ① 建造采样（约 8 秒，候选会逐轮变小）→ ② 秒建 → 回游戏看是否瞬间造好。\n建造候选太多（>200）会拒绝启动，换个只有自己在造的时刻重采。";
    tip.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    tip.font = [UIFont systemFontOfSize:11];
    tip.numberOfLines = 8;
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
    if (gCtl.panel2 && gCtl.panel2.superview == nil) [w addSubview:gCtl.panel2];
    if (gCtl.btn.superview == nil) [w addSubview:gCtl.btn];
}

__attribute__((constructor)) static void rust_cheat_init(void) {
    @autoreleasepool {
        @try {
            NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            if (paths.count > 0) gLogPath = [paths[0] stringByAppendingPathComponent:@"rust_cheat.log"];
        } @catch (NSException *e) { }
        LOG(@"======== rust_cheat v14 启动 ========");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { LOG(@"挂载异常 %@", e); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { }
        });
    }
}
