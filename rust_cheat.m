// rust_cheat.m —— 铁锈战争(Rusted Warfare iOS) 悬浮窗改金币
// 思路：金币每秒都在涨、游戏无暂停 → 用"范围内抓取 + 连续稳定递增追踪"锁定金币槽位
// 编译：clang -target arm64-apple-ios13.0 -dynamiclib -install_name @executable_path/Frameworks/rust_cheat.dylib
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

#define kCap 200000
typedef struct {
    uintptr_t a;
    int8_t    t;        // 0=int32  1=float
    int32_t   v;        // 上次数值
    int32_t   d;        // 上次增量
    int8_t    rounds;   // 已通过轮数
} Cand;

static Cand   *gC = NULL;
static int     gN = 0;
static int     gRounds = 0;
static char   *gBuf = NULL;
static const size_t kChunk = (8u << 20);
static NSString *gLogPath = nil;
static BOOL    gBusy = NO;
static NSTimer *gTrackTimer = nil;
static NSTimer *gLockTimer = nil;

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

static BOOL ReadInt(uintptr_t a, int32_t *out) {
    int32_t v = 0; uint64_t got = 0;
    if (mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)a, 4,
                               (mach_vm_address_t)(uintptr_t)&v, (mach_vm_size_t *)&got) != KERN_SUCCESS) return NO;
    if (got < 4) return NO;
    *out = v; return YES;
}

static int32_t ValOf(int32_t raw, int8_t t) {
    if (t == 0) return raw;
    float f; memcpy(&f, &raw, 4);
    if (f > 2.0e9f) return -1;
    if (f < -2.0e9f) return -1;
    return (int32_t)f;
}

// 抓取 [lo, hi] 范围内所有小整数/整数型 float 槽位
static void scanRange(int32_t lo, int32_t hi) {
    if (!gC) gC = (Cand *)malloc(sizeof(Cand) * kCap);
    if (!gC) { LOG(@"候选表分配失败"); return; }
    if (!gBuf) gBuf = (char *)malloc(kChunk);
    if (!gBuf) { LOG(@"读缓冲分配失败"); return; }
    if (hi < lo) { int32_t t = lo; lo = hi; hi = t; }
    if (hi - lo > 40000) hi = lo + 40000;
    gN = 0; gRounds = 0;
    vm_address_t addr = 0;
    size_t scanned = 0;
    while (1) {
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
        while (off < rsize && gN < kCap) {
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
            for (; i + 4 <= gotn && gN < kCap; i += 4) {
                int32_t cv; memcpy(&cv, gBuf + i, 4);
                if (cv >= lo && cv <= hi) {
                    gC[gN].a = ra + i; gC[gN].t = 0; gC[gN].v = cv; gC[gN].d = 0; gC[gN].rounds = 0; gN++;
                    continue;
                }
                float cf; memcpy(&cf, gBuf + i, 4);
                if (cf >= (float)lo && cf <= (float)hi) {
                    int32_t iv = (int32_t)cf;
                    if ((float)iv == cf) {
                        gC[gN].a = ra + i; gC[gN].t = 1; gC[gN].v = iv; gC[gN].d = 0; gC[gN].rounds = 0; gN++;
                    }
                }
            }
            off += gotn;
        }
    }
    LOG(@"抓取[%d,%d] 扫%dMB 候选%d", lo, hi, (int)(scanned >> 20), gN);
}

// 一轮：只留"比上次增加 1..8000"的；第二轮起要求增量稳定
static void trackRound(void) {
    if (gN == 0) return;
    int before = gN, k = 0;
    for (int i = 0; i < gN; i++) {
        int32_t raw = 0;
        if (!ReadInt(gC[i].a, &raw)) continue;
        int32_t v = ValOf(raw, gC[i].t);
        if (v < 0) continue;
        int32_t d = v - gC[i].v;
        if (d < 1 || d > 8000) continue;
        if (gC[i].rounds > 0) {
            int32_t tol = gC[i].d / 3;
            if (tol < 3) tol = 3;
            if (d - gC[i].d > tol || gC[i].d - d > tol) continue;
        }
        gC[k] = gC[i];
        gC[k].v = v; gC[k].d = d; gC[k].rounds = (int8_t)(gC[i].rounds + 1);
        k++;
    }
    gN = k; gRounds++;
    LOG(@"追踪第%d轮 %d→%d", gRounds, before, gN);
}

static void narrowValue(int32_t v) {
    int k = 0;
    for (int i = 0; i < gN; i++) {
        int32_t raw = 0;
        if (!ReadInt(gC[i].a, &raw)) continue;
        int32_t x = ValOf(raw, gC[i].t);
        if (x == v) { gC[k] = gC[i]; gC[k].v = x; k++; }
    }
    gN = k;
    LOG(@"按值收口 %d", gN);
}

static void applyAll(int32_t iv) {
    int ok = 0;
    for (int i = 0; i < gN; i++) {
        if (gC[i].t == 0) { if (WriteBytes(gC[i].a, &iv, 4)) ok++; }
        else { float f = (float)iv; if (WriteBytes(gC[i].a, &f, 4)) ok++; }
    }
    LOG(@"写入 %d/%d", ok, gN);
}

static void addAll(int delta) {
    int ok = 0;
    for (int i = 0; i < gN; i++) {
        int32_t raw = 0;
        if (!ReadInt(gC[i].a, &raw)) continue;
        if (gC[i].t == 0) { int32_t nv = raw + delta; if (WriteBytes(gC[i].a, &nv, 4)) ok++; }
        else { float cf; memcpy(&cf, &raw, 4); float nf = cf + (float)delta; if (WriteBytes(gC[i].a, &nf, 4)) ok++; }
    }
    LOG(@"加钱 %d/%d", ok, gN);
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
- (void)onStart;
- (void)onMore;
- (void)onNarrow;
- (void)onSetMax;
- (void)onAdd;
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
    NSString *s = [NSString stringWithFormat:@"候选 %d 个 · 已追踪 %d 轮", gN, gRounds];
    if (gN > 30 && gRounds >= 2) s = [s stringByAppendingString:@"\n候选还偏多 → 点「再追一轮」"];
    if (gN > 0 && gN <= 30) s = [s stringByAppendingString:@"\n可以点「改为 999999」了"];
    self.status.text = s;
}

- (void)stopTrack { if (gTrackTimer) { [gTrackTimer invalidate]; gTrackTimer = nil; } }

- (void)oneRound {
    if (gN == 0 && gRounds == 0) return;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        trackRound();
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refresh];
            if (gRounds >= 3) [self stopTrack];
        });
    });
}

- (void)showPanel {
    if (!self.panel) [self buildPanel];
    self.panel.hidden = NO;
    [self refresh];
}

- (void)onStart {
    int32_t v = [self inputValue];
    if (v <= 0) { self.status.text = @"先填一下屏幕上的金币数（大致准确就行）"; return; }
    if (gBusy) { self.status.text = @"正在扫描…"; return; }
    [self.field resignFirstResponder];
    gBusy = YES;
    gN = 0; gRounds = 0;
    self.status.text = @"抓取中…（会卡 1~2 秒）";
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        scanRange(v - 50, v + 15000);
        dispatch_async(dispatch_get_main_queue(), ^{
            gBusy = NO;
            [self refresh];
            [self stopTrack];
            gTrackTimer = [NSTimer scheduledTimerWithTimeInterval:2.2 repeats:YES block:^(NSTimer *t) {
                [self oneRound];
            }];
        });
    });
}

- (void)onMore {
    if (gN == 0) { self.status.text = @"还没有候选，先点①"; return; }
    [self oneRound];
}

- (void)onNarrow {
    int32_t v = [self inputValue];
    if (v <= 0) { self.status.text = @"填当前金币数再收口"; return; }
    narrowValue(v);
    [self refresh];
}

- (void)onSetMax {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    if (gN > 30) { self.status.text = [NSString stringWithFormat:@"候选 %d 还是多，先「再追一轮」", gN]; return; }
    [self stopTrack];
    applyAll(999999);
    self.status.text = [NSString stringWithFormat:@"已写入 999999（%d 处）", gN];
}

- (void)onAdd {
    if (gN == 0) { self.status.text = @"还没有候选"; return; }
    if (gN > 30) { self.status.text = @"候选太多，先「再追一轮」"; return; }
    addAll(100000);
    self.status.text = @"已 +10 万";
}

- (void)onLock {
    if (gN == 0 || gN > 30) { self.status.text = @"先让候选降到 30 以内再锁定"; return; }
    [self stopTrack];
    if (gLockTimer) [gLockTimer invalidate];
    gLockTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        applyAll(999999);
    }];
    self.status.text = @"已锁定 999999（每 0.5 秒刷新）";
}

- (void)onUnlock {
    if (gLockTimer) { [gLockTimer invalidate]; gLockTimer = nil; }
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
    UIView *p = [[UIView alloc] initWithFrame:CGRectMake(12, 80, 306, 372)];
    p.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.80];
    p.layer.cornerRadius = 14;
    p.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 10, 240, 22)];
    title.text = @"铁锈战争 · 金币修改器";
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
    [p addSubview:[self mkBtn:@"再追一轮(收口)" action:@selector(onMore) x:158 y:88 w:136]];

    UILabel *st = [[UILabel alloc] initWithFrame:CGRectMake(14, 128, 278, 52)];
    st.text = @"候选 0 个";
    st.textColor = [UIColor colorWithRed:0.62 green:1.0 blue:0.72 alpha:1.0];
    st.font = [UIFont systemFontOfSize:12.5];
    st.numberOfLines = 3;
    self.status = st;
    [p addSubview:st];

    [p addSubview:[self mkBtn:@"改为 999999" action:@selector(onSetMax) x:14 y:186 w:136]];
    [p addSubview:[self mkBtn:@"加 10 万" action:@selector(onAdd) x:158 y:186 w:136]];
    [p addSubview:[self mkBtn:@"锁定 999999" action:@selector(onLock) x:14 y:228 w:136]];
    [p addSubview:[self mkBtn:@"解除锁定" action:@selector(onUnlock) x:158 y:228 w:136]];
    [p addSubview:[self mkBtn:@"按精确值收口" action:@selector(onNarrow) x:14 y:270 w:280]];

    UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, 310, 278, 54)];
    tip.text = @"金币一直在涨，所以不用暂停：填一次数→点①→等 5 秒它会自动追 3 轮→候选<30 就点锁定。";
    tip.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    tip.font = [UIFont systemFontOfSize:11];
    tip.numberOfLines = 4;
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
        LOG(@"======== rust_cheat v2 启动 ========");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { LOG(@"挂载异常 %@", e); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { attachAll(); } @catch (NSException *e) { }
        });
    }
}
