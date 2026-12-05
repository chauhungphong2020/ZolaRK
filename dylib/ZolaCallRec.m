// ZolaCallRec — record Zalo voice calls to a local stereo .m4a
//   left channel  = your microphone
//   right channel = the other person's voice (what Zalo plays)
//
// Works at the AudioUnit layer (via fishhook), so it does not depend on Zalo's
// private class names. It targets the VoiceProcessingIO unit that VoIP stacks
// normally use; an experimental switch also accepts RemoteIO.
//
// Recordings stay on this device (Application Support/ZolaCN/CallRecords).
// Recording a call may require the other party's consent where you live.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <os/lock.h>
#import "fishhook.h"
#import "ZolaCallRec.h"

static NSString * const ZCREnabledKey  = @"ZolaCallRecEnabled";
static NSString * const ZCRAnyUnitKey  = @"ZolaCallRecAnyUnit";
static NSString * const ZCRLanguageKey = @"ZolaAntiRecallInterfaceLanguage";

static NSString *ZCRText(NSString *zh, NSString *vi, NSString *en) {
    NSString *lang = [[NSUserDefaults standardUserDefaults] stringForKey:ZCRLanguageKey];
    if ([lang isEqualToString:@"zh"]) return zh;
    if ([lang isEqualToString:@"en"]) return en;
    return vi;
}

BOOL ZCRIsEnabled(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:ZCREnabledKey]; }
void ZCRSetEnabled(BOOL on) {
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:ZCREnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
static BOOL ZCRAnyUnit(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:ZCRAnyUnitKey]; }

#pragma mark - Lock-free mono float ring buffers (audio thread -> writer thread)

#define ZCR_RING_FRAMES (1u << 20)

typedef struct {
    float *buf;
    _Atomic uint64_t w;
    _Atomic uint64_t r;
} ZCRRing;

static ZCRRing gMicRing, gSpkRing;
static _Atomic bool gActive = false;          // currently recording
static _Atomic uint32_t gRate = 0;            // sample rate of the recording

static void ZCRRingAlloc(ZCRRing *rg) {
    if (!rg->buf) rg->buf = (float *)calloc(ZCR_RING_FRAMES, sizeof(float)); // never freed: audio threads may still touch it
    atomic_store(&rg->w, 0);
    atomic_store(&rg->r, 0);
}

static void ZCRRingPush(ZCRRing *rg, const float *src, uint32_t n) {
    if (!rg->buf) return;
    uint64_t w = atomic_load_explicit(&rg->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&rg->r, memory_order_acquire);
    uint64_t freeN = ZCR_RING_FRAMES - (w - r);
    if (n > freeN) n = (uint32_t)freeN;
    for (uint32_t i = 0; i < n; i++) rg->buf[(w + i) & (ZCR_RING_FRAMES - 1)] = src[i];
    atomic_store_explicit(&rg->w, w + n, memory_order_release);
}

static uint32_t ZCRRingAvail(ZCRRing *rg) {
    uint64_t w = atomic_load_explicit(&rg->w, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&rg->r, memory_order_relaxed);
    return (uint32_t)(w - r);
}

// Pops up to n frames into dst, zero-filling the tail when fewer are available.
static void ZCRRingPop(ZCRRing *rg, float *dst, uint32_t n) {
    uint32_t avail = ZCRRingAvail(rg);
    uint32_t take = avail < n ? avail : n;
    uint64_t r = atomic_load_explicit(&rg->r, memory_order_relaxed);
    for (uint32_t i = 0; i < take; i++) dst[i] = rg->buf[(r + i) & (ZCR_RING_FRAMES - 1)];
    for (uint32_t i = take; i < n; i++) dst[i] = 0.0f;
    atomic_store_explicit(&rg->r, r + take, memory_order_release);
}

#pragma mark - PCM conversion (any common AudioUnit format -> mono float)

static void ZCRPushAudio(ZCRRing *ring, const AudioBufferList *abl, const AudioStreamBasicDescription *fmt,
                         UInt32 frames, BOOL silent) {
    if (!abl || !fmt || !frames || fmt->mFormatID != kAudioFormatLinearPCM) return;
    uint32_t ch = fmt->mChannelsPerFrame ? fmt->mChannelsPerFrame : 1;
    BOOL nonInter = (fmt->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    BOOL isFloat = (fmt->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    uint32_t bits = fmt->mBitsPerChannel;
    if (!(isFloat && bits == 32) && !(!isFloat && bits == 16)) return; // unsupported layout

    float tmp[2048];
    UInt32 done = 0;
    while (done < frames) {
        UInt32 chunk = frames - done;
        if (chunk > 2048) chunk = 2048;
        for (UInt32 i = 0; i < chunk; i++) {
            float acc = 0.0f;
            if (!silent) {
                for (uint32_t c = 0; c < ch; c++) {
                    const void *base; UInt32 idx;
                    if (nonInter) {
                        if (c >= abl->mNumberBuffers) continue;
                        base = abl->mBuffers[c].mData; idx = done + i;
                    } else {
                        if (abl->mNumberBuffers < 1) continue;
                        base = abl->mBuffers[0].mData; idx = (done + i) * ch + c;
                    }
                    if (!base) continue;
                    acc += isFloat ? ((const float *)base)[idx] : ((const int16_t *)base)[idx] / 32768.0f;
                }
                acc /= (float)ch;
            }
            tmp[i] = acc;
        }
        ZCRRingPush(ring, tmp, chunk);
        done += chunk;
    }
}

#pragma mark - Tracked audio units

#define ZCR_MAX_UNITS 16

typedef struct {
    AudioUnit unit;
    bool relevant;                 // is a call-type unit
    bool running;
    bool haveMicFmt, haveSpkFmt;
    AudioStreamBasicDescription micFmt;   // output scope, element 1
    AudioStreamBasicDescription spkFmt;   // input scope, element 0
} ZCRUnit;

static ZCRUnit gUnits[ZCR_MAX_UNITS];
static os_unfair_lock gUnitsLock = OS_UNFAIR_LOCK_INIT;

static ZCRUnit *ZCRFindUnit(AudioUnit u) {
    for (int i = 0; i < ZCR_MAX_UNITS; i++) if (gUnits[i].unit == u) return &gUnits[i];
    return NULL;
}

typedef struct { AURenderCallback orig; void *origRef; AudioUnit unit; } ZCRWrap;

#pragma mark - Original function pointers

static OSStatus (*orig_AudioUnitRender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                                        UInt32, UInt32, AudioBufferList *);
static OSStatus (*orig_AudioUnitSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement,
                                             const void *, UInt32);
static OSStatus (*orig_AudioComponentInstanceNew)(AudioComponent, AudioComponentInstance *);
static OSStatus (*orig_AudioComponentInstanceDispose)(AudioComponentInstance);
static OSStatus (*orig_AudioOutputUnitStart)(AudioUnit);
static OSStatus (*orig_AudioOutputUnitStop)(AudioUnit);

#pragma mark - Recording session

static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static AVAudioFile *gFile;
static NSURL *gFileURL;
static uint64_t gFramesWritten;
static int gRunningCalls;                       // running call-type units

static NSURL *ZCRDirectory(void) {
    NSURL *base = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                         inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [[base URLByAppendingPathComponent:@"ZolaCN" isDirectory:YES]
                  URLByAppendingPathComponent:@"CallRecords" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void ZCRShowToast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w.isKeyWindow) { win = w; break; }
            if (win) break;
        }
        if (!win) return;
        UILabel *l = [UILabel new];
        l.text = [NSString stringWithFormat:@"  %@  ", text];
        l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
        l.layer.cornerRadius = 14; l.clipsToBounds = YES;
        [l sizeToFit];
        CGRect f = l.frame; f.size.height = 28;
        f.origin.x = (win.bounds.size.width - f.size.width) / 2.0;
        f.origin.y = win.safeAreaInsets.top + 8;
        l.frame = f;
        [win addSubview:l];
        [UIView animateWithDuration:0.4 delay:2.5 options:0 animations:^{ l.alpha = 0; }
                         completion:^(BOOL d) { [l removeFromSuperview]; }];
    });
}

// Runs on gQueue: drains both rings into the stereo file.
static void ZCRDrain(BOOL final) {
    uint32_t rate = atomic_load(&gRate);
    if (!rate) return;
    uint32_t nm = ZCRRingAvail(&gMicRing), ns = ZCRRingAvail(&gSpkRing);
    uint32_t n = nm < ns ? nm : ns;
    uint32_t hi = nm > ns ? nm : ns;
    // One side silent/late for >0.5 s (e.g. muted mic): pad it with zeros.
    if (final || hi - n > rate / 2) n = hi;
    while (n > 0) {
        uint32_t chunk = n > 8192 ? 8192 : n;
        if (!gFile) {
            gFileURL = [ZCRDirectory() URLByAppendingPathComponent:
                        [NSString stringWithFormat:@"Call_%@.m4a",
                         ({ NSDateFormatter *f = [NSDateFormatter new]; f.dateFormat = @"yyyyMMdd_HHmmss";
                            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                            [f stringFromDate:[NSDate date]]; })]];
            NSDictionary *settings = @{ AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                                        AVSampleRateKey: @(rate),
                                        AVNumberOfChannelsKey: @2,
                                        AVEncoderBitRateKey: @96000 };
            NSError *err = nil;
            gFile = [[AVAudioFile alloc] initForWriting:gFileURL settings:settings
                                           commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&err];
            if (!gFile) { NSLog(@"[ZolaRK][CallRec] cannot create file: %@", err); gFileURL = nil; return; }
            gFramesWritten = 0;
            NSLog(@"[ZolaRK][CallRec] recording to %@ @ %u Hz", gFileURL.lastPathComponent, rate);
        }
        AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:gFile.processingFormat frameCapacity:chunk];
        pcm.frameLength = chunk;
        ZCRRingPop(&gMicRing, pcm.floatChannelData[0], chunk);
        ZCRRingPop(&gSpkRing, pcm.floatChannelData[1], chunk);
        NSError *werr = nil;
        if (![gFile writeFromBuffer:pcm error:&werr]) { NSLog(@"[ZolaRK][CallRec] write failed: %@", werr); break; }
        gFramesWritten += chunk;
        n -= chunk;
    }
}

static void ZCRBeginRecording(uint32_t rate) {
    if (atomic_load(&gActive) || !ZCRIsEnabled() || !rate) return;
    ZCRRingAlloc(&gMicRing);
    ZCRRingAlloc(&gSpkRing);
    atomic_store(&gRate, rate);
    atomic_store(&gActive, true);
    dispatch_async(gQueue, ^{
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),
                                  200 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(gTimer, ^{ ZCRDrain(NO); });
        dispatch_resume(gTimer);
    });
    ZCRShowToast(ZCRText(@"● 正在录制通话", @"● Đang ghi âm cuộc gọi", @"● Recording call"));
    NSLog(@"[ZolaRK][CallRec] started");
}

static void ZCREndRecording(void) {
    if (!atomic_exchange(&gActive, false)) return;
    dispatch_async(gQueue, ^{
        if (gTimer) { dispatch_source_cancel(gTimer); gTimer = nil; }
        ZCRDrain(YES);
        double seconds = atomic_load(&gRate) ? (double)gFramesWritten / atomic_load(&gRate) : 0;
        NSURL *url = gFileURL;
        gFile = nil;                      // closes + finalizes the m4a
        gFileURL = nil;
        if (url && seconds < 1.0) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        else if (url) {
            NSLog(@"[ZolaRK][CallRec] saved %@ (%.1fs)", url.lastPathComponent, seconds);
            ZCRShowToast(ZCRText(@"通话录音已保存", @"Đã lưu bản ghi cuộc gọi", @"Call recording saved"));
        }
    });
}

#pragma mark - Hooks

static void ZCRQueryFormats(ZCRUnit *u) {
    UInt32 sz = sizeof(AudioStreamBasicDescription);
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof f);
    if (AudioUnitGetProperty(u->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &f, &sz) == noErr &&
        f.mSampleRate > 0) { u->micFmt = f; u->haveMicFmt = true; }
    sz = sizeof f; memset(&f, 0, sizeof f);
    if (AudioUnitGetProperty(u->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, &sz) == noErr &&
        f.mSampleRate > 0) { u->spkFmt = f; u->haveSpkFmt = true; }
}

static OSStatus ZCRHookInstanceNew(AudioComponent comp, AudioComponentInstance *out) {
    OSStatus st = orig_AudioComponentInstanceNew(comp, out);
    if (st == noErr && out && *out) {
        AudioComponentDescription d; memset(&d, 0, sizeof d);
        AudioComponentGetDescription(comp, &d);
        bool vpio = d.componentType == kAudioUnitType_Output &&
                    d.componentSubType == kAudioUnitSubType_VoiceProcessingIO;
        bool rio  = d.componentType == kAudioUnitType_Output &&
                    d.componentSubType == kAudioUnitSubType_RemoteIO;
        os_unfair_lock_lock(&gUnitsLock);
        for (int i = 0; i < ZCR_MAX_UNITS; i++) {
            if (gUnits[i].unit == NULL) {
                memset(&gUnits[i], 0, sizeof(ZCRUnit));
                gUnits[i].relevant = vpio || (rio && ZCRAnyUnit());
                gUnits[i].unit = *out;
                break;
            }
        }
        os_unfair_lock_unlock(&gUnitsLock);
    }
    return st;
}

static OSStatus ZCRHookInstanceDispose(AudioComponentInstance inst) {
    os_unfair_lock_lock(&gUnitsLock);
    ZCRUnit *u = ZCRFindUnit(inst);
    BOOL wasRunning = u && u->running && u->relevant;
    if (u) memset(u, 0, sizeof(ZCRUnit));
    if (wasRunning && gRunningCalls > 0) gRunningCalls--;
    BOOL none = (gRunningCalls == 0);
    os_unfair_lock_unlock(&gUnitsLock);
    if (wasRunning && none) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            os_unfair_lock_lock(&gUnitsLock); BOOL still = gRunningCalls > 0; os_unfair_lock_unlock(&gUnitsLock);
            if (!still) ZCREndRecording();
        });
    }
    return orig_AudioComponentInstanceDispose(inst);
}

static OSStatus ZCRHookStart(AudioUnit unit) {
    OSStatus st = orig_AudioOutputUnitStart(unit);
    if (st != noErr) return st;
    os_unfair_lock_lock(&gUnitsLock);
    ZCRUnit *u = ZCRFindUnit(unit);
    BOOL begin = NO; uint32_t rate = 0;
    if (u && u->relevant && !u->running) {
        u->running = true;
        gRunningCalls++;
        ZCRQueryFormats(u);
        rate = (uint32_t)(u->haveSpkFmt ? u->spkFmt.mSampleRate : (u->haveMicFmt ? u->micFmt.mSampleRate : 0));
        begin = YES;
    }
    os_unfair_lock_unlock(&gUnitsLock);
    if (begin) ZCRBeginRecording(rate);
    return st;
}

static OSStatus ZCRHookStop(AudioUnit unit) {
    OSStatus st = orig_AudioOutputUnitStop(unit);
    os_unfair_lock_lock(&gUnitsLock);
    ZCRUnit *u = ZCRFindUnit(unit);
    BOOL check = NO;
    if (u && u->relevant && u->running) {
        u->running = false;
        if (gRunningCalls > 0) gRunningCalls--;
        check = YES;
    }
    os_unfair_lock_unlock(&gUnitsLock);
    if (check) {
        // Calls briefly stop/start the unit on route changes: wait before closing the file.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            os_unfair_lock_lock(&gUnitsLock); BOOL still = gRunningCalls > 0; os_unfair_lock_unlock(&gUnitsLock);
            if (!still) ZCREndRecording();
        });
    }
    return st;
}

// Microphone: the app pulls element 1 of the unit with AudioUnitRender.
static OSStatus ZCRHookRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                              UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    OSStatus st = orig_AudioUnitRender(unit, flags, ts, bus, frames, ioData);
    if (st == noErr && bus == 1 && atomic_load_explicit(&gActive, memory_order_relaxed)) {
        ZCRUnit *u = ZCRFindUnit(unit);
        if (u && u->relevant && u->haveMicFmt) {
            BOOL silent = flags && (*flags & kAudioUnitRenderAction_OutputIsSilence);
            ZCRPushAudio(&gMicRing, ioData, &u->micFmt, frames, silent);
        }
    }
    return st;
}

// Remote voice: the unit calls the app's render callback on element 0 to get playback audio.
static OSStatus ZCRRenderWrapper(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                                 UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    ZCRWrap *w = (ZCRWrap *)refCon;
    OSStatus st = w->orig(w->origRef, flags, ts, bus, frames, ioData);
    if (st == noErr && atomic_load_explicit(&gActive, memory_order_relaxed)) {
        ZCRUnit *u = ZCRFindUnit(w->unit);
        if (u && u->haveSpkFmt) {
            BOOL silent = flags && (*flags & kAudioUnitRenderAction_OutputIsSilence);
            ZCRPushAudio(&gSpkRing, ioData, &u->spkFmt, frames, silent);
        }
    }
    return st;
}

static OSStatus ZCRHookSetProperty(AudioUnit unit, AudioUnitPropertyID pid, AudioUnitScope scope,
                                   AudioUnitElement elem, const void *data, UInt32 size) {
    if (pid == kAudioUnitProperty_SetRenderCallback && scope == kAudioUnitScope_Input && elem == 0 &&
        data && size == sizeof(AURenderCallbackStruct)) {
        os_unfair_lock_lock(&gUnitsLock);
        ZCRUnit *u = ZCRFindUnit(unit);
        BOOL relevant = u && u->relevant;
        os_unfair_lock_unlock(&gUnitsLock);
        const AURenderCallbackStruct *cb = (const AURenderCallbackStruct *)data;
        if (relevant && cb->inputProc && cb->inputProc != ZCRRenderWrapper) {
            ZCRWrap *w = (ZCRWrap *)calloc(1, sizeof(ZCRWrap));   // intentionally never freed (RT thread may hold it)
            w->orig = cb->inputProc; w->origRef = cb->inputProcRefCon; w->unit = unit;
            AURenderCallbackStruct wrapped = { ZCRRenderWrapper, w };
            return orig_AudioUnitSetProperty(unit, pid, scope, elem, &wrapped, size);
        }
    }
    return orig_AudioUnitSetProperty(unit, pid, scope, elem, data, size);
}

void ZCRInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gQueue = dispatch_queue_create("com.fadedrk.zolacn.callrec", DISPATCH_QUEUE_SERIAL);
        struct rebinding r[] = {
            { "AudioComponentInstanceNew",     (void *)ZCRHookInstanceNew,     (void **)&orig_AudioComponentInstanceNew },
            { "AudioComponentInstanceDispose", (void *)ZCRHookInstanceDispose, (void **)&orig_AudioComponentInstanceDispose },
            { "AudioOutputUnitStart",          (void *)ZCRHookStart,           (void **)&orig_AudioOutputUnitStart },
            { "AudioOutputUnitStop",           (void *)ZCRHookStop,            (void **)&orig_AudioOutputUnitStop },
            { "AudioUnitRender",               (void *)ZCRHookRender,          (void **)&orig_AudioUnitRender },
            { "AudioUnitSetProperty",          (void *)ZCRHookSetProperty,     (void **)&orig_AudioUnitSetProperty },
        };
        int rc = rebind_symbols(r, sizeof(r) / sizeof(r[0]));
        NSLog(@"[ZolaRK][CallRec] installed (rebind=%d enabled=%d)", rc, ZCRIsEnabled());
    });
}

#pragma mark - Settings UI

@interface ZCRSettingsViewController : UITableViewController
@end

@implementation ZCRSettingsViewController {
    NSArray<NSURL *> *_files;
    AVAudioPlayer *_player;
    NSURL *_playing;
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZCRText(@"通话录音", @"Ghi âm cuộc gọi", @"Call Recording");
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZCRText(@"完成", @"Xong", @"Done") style:UIBarButtonItemStyleDone
                                        target:self action:@selector(done)];
    [self reload];
}

- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [_player stop]; }
- (void)done { [_player stop]; [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)reload {
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:ZCRDirectory()
                          includingPropertiesForKeys:@[NSURLCreationDateKey, NSURLFileSizeKey]
                                             options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    items = [items filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"pathExtension == 'm4a'"]];
    _files = [items sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return s == 0 ? 2 : (NSInteger)MAX(_files.count, 1);
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return s == 0 ? ZCRText(@"设置", @"Cài đặt", @"Settings") : ZCRText(@"录音文件", @"Bản ghi", @"Recordings");
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == 0) return ZCRText(@"左声道为你的麦克风，右声道为对方声音。录音仅保存在本机。部分地区录音需征得对方同意。",
                              @"Kênh trái là micro của bạn, kênh phải là giọng đối phương. Bản ghi chỉ lưu trên máy. Ở một số nơi bạn cần được đối phương đồng ý trước khi ghi âm.",
                              @"Left channel is your mic, right channel is the other person. Recordings stay on this device. Some places require the other party's consent to record.");
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (ip.section == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [UISwitch new];
        if (ip.row == 0) {
            cell.textLabel.text = ZCRText(@"自动录制通话", @"Tự động ghi âm cuộc gọi", @"Record calls automatically");
            sw.on = ZCRIsEnabled();
            [sw addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];
        } else {
            cell.textLabel.text = ZCRText(@"兼容模式 (RemoteIO，实验性)", @"Chế độ tương thích (RemoteIO, thử nghiệm)", @"Compat mode (RemoteIO, experimental)");
            cell.textLabel.numberOfLines = 0;
            sw.on = ZCRAnyUnit();
            [sw addTarget:self action:@selector(anyChanged:) forControlEvents:UIControlEventValueChanged];
        }
        cell.accessoryView = sw;
        return cell;
    }
    if (_files.count == 0) {
        cell.textLabel.text = ZCRText(@"暂无录音", @"Chưa có bản ghi nào", @"No recordings yet");
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSURL *u = _files[ip.row];
    NSDictionary *v = [u resourceValuesForKeys:@[NSURLFileSizeKey] error:nil];
    NSString *name = [[u.lastPathComponent stringByDeletingPathExtension] stringByReplacingOccurrencesOfString:@"Call_" withString:@""];
    NSDateFormatter *in = [NSDateFormatter new]; in.dateFormat = @"yyyyMMdd_HHmmss";
    NSDate *d = [in dateFromString:name];
    NSString *title = d ? [NSDateFormatter localizedStringFromDate:d dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterMediumStyle] : name;
    cell.textLabel.text = title;
    cell.detailTextLabel.text = [NSByteCountFormatter stringFromByteCount:[v[NSURLFileSizeKey] longLongValue]
                                                               countStyle:NSByteCountFormatterCountStyleFile];
    cell.imageView.image = [UIImage systemImageNamed:[_playing isEqual:u] ? @"stop.circle.fill" : @"play.circle.fill"];

    UIButton *shareBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [shareBtn setImage:[UIImage systemImageNamed:@"square.and.arrow.up"] forState:UIControlStateNormal];
    shareBtn.frame = CGRectMake(0, 0, 44, 44);
    shareBtn.tag = ip.row;
    [shareBtn addTarget:self action:@selector(shareTapped:) forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = shareBtn;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section != 1 || _files.count == 0) return;
    NSURL *u = _files[ip.row];
    if ([_playing isEqual:u]) { [_player stop]; _player = nil; _playing = nil; }
    else {
        _player = [[AVAudioPlayer alloc] initWithContentsOfURL:u error:nil];
        _playing = _player ? u : nil;
        [_player play];
    }
    [tv reloadData];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section != 1 || _files.count == 0) return nil;
    NSURL *u = _files[ip.row];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:ZCRText(@"删除", @"Xóa", @"Delete") handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        if ([self->_playing isEqual:u]) { [self->_player stop]; self->_player = nil; self->_playing = nil; }
        [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
        [self reload];
        done(YES);
    }];
    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:ZCRText(@"分享", @"Chia sẻ", @"Share") handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
        vc.popoverPresentationController.sourceView = v;
        [self presentViewController:vc animated:YES completion:nil];
        done(YES);
    }];
    share.backgroundColor = [UIColor systemBlueColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[del, share]];
}

- (void)shareTapped:(UIButton *)sender {
    if (sender.tag < 0 || (NSUInteger)sender.tag >= _files.count) return;
    NSURL *u = _files[sender.tag];
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
    vc.popoverPresentationController.sourceView = sender;
    vc.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:vc animated:YES completion:nil];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tv contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    if (ip.section != 1 || _files.count == 0) return nil;
    NSURL *u = _files[ip.row];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray *s) {
        UIAction *share = [UIAction actionWithTitle:ZCRText(@"分享", @"Chia sẻ", @"Share")
                                              image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                         identifier:nil handler:^(UIAction *a) {
            UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
            UITableViewCell *c = [tv cellForRowAtIndexPath:ip];
            vc.popoverPresentationController.sourceView = c ?: self.view;
            [self presentViewController:vc animated:YES completion:nil];
        }];
        UIAction *del = [UIAction actionWithTitle:ZCRText(@"删除", @"Xóa", @"Delete")
                                            image:[UIImage systemImageNamed:@"trash"]
                                       identifier:nil handler:^(UIAction *a) {
            if ([self->_playing isEqual:u]) { [self->_player stop]; self->_player = nil; self->_playing = nil; }
            [[NSFileManager defaultManager] removeItemAtURL:u error:nil];
            [self reload];
        }];
        del.attributes = UIMenuElementAttributesDestructive;
        return [UIMenu menuWithChildren:@[share, del]];
    }];
}

- (void)enabledChanged:(UISwitch *)s { ZCRSetEnabled(s.isOn); }
- (void)anyChanged:(UISwitch *)s {
    [[NSUserDefaults standardUserDefaults] setBool:s.isOn forKey:ZCRAnyUnitKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:ZCRText(@"需要重启", @"Cần khởi động lại", @"Restart required")
        message:ZCRText(@"请完全退出并重新打开 Zalo 后生效。", @"Hãy thoát hẳn và mở lại Zalo để áp dụng.", @"Fully quit and reopen Zalo to apply.")
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

void ZCROpenSettings(UIViewController *presentingViewController) {
    if (!presentingViewController) return;
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:[ZCRSettingsViewController new]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [presentingViewController presentViewController:nav animated:YES completion:nil];
}
