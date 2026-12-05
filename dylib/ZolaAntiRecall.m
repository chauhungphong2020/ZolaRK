#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import "ZolaCompatibility.h"
#import "ZolaMsgEditor.h"
#import "ZolaAIReply.h"
#import "ZolaFakeGPS.h"
#import "ZolaCallRec.h"
#import "ZolaScreenGuard.h"

extern void ZTHOpenSettings(UIViewController *presentingViewController);
extern void ZVOpenSettings(UIViewController *presentingViewController);

static void (*ZAROriginalUpdate)(id, SEL, id) = NULL;
static void (*ZAROriginalHandleUpdateUndo)(id, SEL, id, NSInteger, BOOL, BOOL, id) = NULL;
static BOOL (*ZAROriginalDeleteFileForChat)(id, SEL, id) = NULL;
static void (*ZAROriginalProviderDidUndo)(id, SEL, id, id, id) = NULL;
static void (*ZAROriginalDisplayTalkItem)(id, SEL, id, BOOL) = NULL;
static void (*ZAROriginalCellPrepareForReuse)(id, SEL) = NULL;

static BOOL ZARInstalled = NO;
static os_unfair_lock ZARMediaLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *ZARRecalledMediaIds = nil;
static NSInteger const ZARRecalledBadgeTag = 0x5A415242;

void ZARInstallSettings(void);

static id ZARGet(id obj, NSString *key) {
    if (!obj || !key) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *ZARString(id value) {
    if (!value || value == [NSNull null]) return nil;
    if ([value isKindOfClass:[NSString class]]) return value;
    @try {
        return [value stringValue];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static BOOL ZARValid(NSString *s) {
    return s.length > 0 &&
           ![s isEqualToString:@"<null>"] &&
           ![s isEqualToString:@"<Not Found>"];
}

static BOOL ZARMyRecall(id entity) {
    id value = ZARGet(entity, @"_isRecallDelByMySelf");
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

static NSString *ZARKey(id entity) {
    id messageID = ZARGet(entity, @"messageId");
    NSString *value = ZARString(messageID);

    if (!value.length) {
        value = [messageID description];
    }

    return value.length
        ? [NSString stringWithFormat:@"ZAR.original.%@", value]
        : nil;
}

static BOOL ZARRecallText(NSString *text) {
    if (!ZARValid(text)) return NO;

    return ![text isEqualToString:@"Message recalled"] &&
           ![text isEqualToString:@"消息已撤回"] &&
           ![text isEqualToString:@"Tin nhắn đã được thu hồi"];
}

static void ZARRemember(id entity) {
    NSString *message = ZARString(ZARGet(entity, @"message"));
    NSString *key = ZARKey(entity);

    if (!ZARRecallText(message) || !key) return;

    [[NSUserDefaults standardUserDefaults] setObject:message forKey:key];
}

static NSString *ZAROriginalMessage(id entity) {
    NSString *origin = ZARString(ZARGet(entity, @"originTextRecallMsg"));
    if (ZARRecallText(origin)) return origin;

    NSString *key = ZARKey(entity);
    NSString *cached = key
        ? [[NSUserDefaults standardUserDefaults] stringForKey:key]
        : nil;
    if (ZARRecallText(cached)) return cached;

    NSString *message = ZARString(ZARGet(entity, @"message"));
    if (ZARRecallText(message)) return message;

    return nil;
}

static BOOL ZARSetMessage(id entity, NSString *message) {
    if (!entity || !ZARValid(message)) return NO;

    @try {
        [entity setValue:message forKey:@"message"];
        return [ZARString(ZARGet(entity, @"message")) isEqualToString:message];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static BOOL ZARBoolSelector(id obj, const char *selName) {
    if (!obj) return NO;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static NSUInteger ZARUIntSelector(id obj, const char *selName) {
    if (!obj) return 0;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id ZARIdSelector(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL ZARIsMasterEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    return [defaults objectForKey:@"ZolaAntiRecallEnabled"]
        ? [defaults boolForKey:@"ZolaAntiRecallEnabled"]
        : YES;
}

static BOOL ZARShowMyRecallEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    return [defaults objectForKey:@"ZolaAntiRecallShowMyRecall"]
        ? [defaults boolForKey:@"ZolaAntiRecallShowMyRecall"]
        : YES;
}

static BOOL ZARShouldInterceptRecall(id entity) {
    if (!entity || !ZARIsMasterEnabled()) return NO;
    if (ZARMyRecall(entity) && !ZARShowMyRecallEnabled()) return NO;
    return YES;
}

static NSString *ZARMessageId(id entity) {
    if (!entity) return nil;
    NSString *msgId = ZARString(ZARIdSelector(entity, "messageId"));
    if (ZARValid(msgId) && ![msgId isEqualToString:@"0"]) {
        return msgId;
    }
    NSString *fallback = ZARString(ZARGet(entity, @"messageId"));
    if (ZARValid(fallback) && ![fallback isEqualToString:@"0"]) {
        return fallback;
    }
    return nil;
}

static BOOL ZARIsMediaEntity(id entity) {
    if (!entity) return NO;

    NSUInteger mediaType = ZARUIntSelector(entity, "mediatype");
    if (mediaType > 0) return YES;

    if (ZARBoolSelector(entity, "isPhotoType") ||
        ZARBoolSelector(entity, "isVideoType") ||
        ZARBoolSelector(entity, "isVoiceType") ||
        ZARBoolSelector(entity, "isFileType") ||
        ZARBoolSelector(entity, "isStickerMessage") ||
        ZARBoolSelector(entity, "isGifPhotoType") ||
        ZARBoolSelector(entity, "isDoodleType") ||
        ZARBoolSelector(entity, "isMediaBoxEntity") ||
        ZARBoolSelector(entity, "isMessageMultimedia") ||
        ZARBoolSelector(entity, "isRecommendType")) {
        return YES;
    }

    NSString *mediaID = ZARString(ZARGet(entity, @"mediaId"));
    if (ZARValid(mediaID)) return YES;

    return NO;
}

static NSURL *ZARRecalledMediaStoreURL(void) {
    NSURL *base = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [base URLByAppendingPathComponent:@"ZolaCN" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    return [folder URLByAppendingPathComponent:@"RecalledMediaIds.plist"];
}

static void ZAREnsureMediaStoreLoadedLocked(void) {
    if (ZARRecalledMediaIds) return;
    ZARRecalledMediaIds = [NSMutableSet set];
    NSData *data = [NSData dataWithContentsOfURL:ZARRecalledMediaStoreURL()];
    if (!data.length) return;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:nil
                                                         error:nil];
    if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length) {
                [ZARRecalledMediaIds addObject:item];
            }
        }
    }
}

static void ZARRecordRecalledMediaEntity(id entity) {
    NSString *msgId = ZARMessageId(entity);
    if (!msgId.length) return;

    os_unfair_lock_lock(&ZARMediaLock);
    ZAREnsureMediaStoreLoadedLocked();
    BOOL added = ![ZARRecalledMediaIds containsObject:msgId];
    if (added) {
        [ZARRecalledMediaIds addObject:msgId];
        NSArray<NSString *> *snapshot = ZARRecalledMediaIds.allObjects;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                                  format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0
                                                                   error:nil];
        if (data) {
            [data writeToURL:ZARRecalledMediaStoreURL() atomically:YES];
        }
    }
    os_unfair_lock_unlock(&ZARMediaLock);
}

static BOOL ZARIsRecordedRecalledMediaId(NSString *msgId) {
    if (!msgId.length || !ZARIsMasterEnabled()) return NO;
    os_unfair_lock_lock(&ZARMediaLock);
    ZAREnsureMediaStoreLoadedLocked();
    BOOL hit = (ZARRecalledMediaIds.count > 0 && [ZARRecalledMediaIds containsObject:msgId]);
    os_unfair_lock_unlock(&ZARMediaLock);
    return hit;
}

static BOOL ZARIsRecordedRecalledMediaEntity(id entity) {
    if (!entity || !ZARIsMasterEnabled()) return NO;
    return ZARIsRecordedRecalledMediaId(ZARMessageId(entity));
}

static NSString *ZARLanguage(void) {
    NSString *language =
        [[NSUserDefaults standardUserDefaults]
            stringForKey:@"ZolaAntiRecallInterfaceLanguage"];

    if ([language isEqualToString:@"zh"] ||
        [language isEqualToString:@"en"]) {
        return language;
    }

    return @"vi";
}

static NSString *ZARMediaBadgeText(void) {
    NSString *language = ZARLanguage();
    if ([language isEqualToString:@"vi"]) return @"Đã thu hồi";
    if ([language isEqualToString:@"en"]) return @"Recalled";
    return @"已撤回";
}

static void ZARApplyMediaBadgeToCell(UITableViewCell *cellObj, id entity) {
    if (![cellObj isKindOfClass:[UIView class]]) return;
    UIView *cellView = (UIView *)cellObj;

    BOOL showBadge = (entity && ZARIsMediaEntity(entity) && ZARIsRecordedRecalledMediaEntity(entity));

    UIView *menuBtn = nil;
    id mb = ZARGet(cellView, @"_menuButton");
    if ([mb isKindOfClass:[UIView class]]) {
        menuBtn = (UIView *)mb;
    }
    UIView *host = menuBtn ?: ([cellView respondsToSelector:@selector(contentView)] ? [(id)cellView contentView] : cellView);
    if (!host) return;

    UILabel *badge = (UILabel *)[host viewWithTag:ZARRecalledBadgeTag];
    if (!showBadge) {
        if (badge) badge.hidden = YES;
        // Also check cellView in case host differed previously
        UIView *other = [cellView viewWithTag:ZARRecalledBadgeTag];
        if (other && other != badge) other.hidden = YES;
        return;
    }

    if (!badge) {
        badge = [UILabel new];
        badge.tag = ZARRecalledBadgeTag;
        badge.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
        badge.textColor = [UIColor whiteColor];
        badge.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.86];
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 8.0;
        badge.layer.masksToBounds = YES;
        badge.userInteractionEnabled = NO;
        badge.translatesAutoresizingMaskIntoConstraints = NO;
        [host addSubview:badge];

        [NSLayoutConstraint activateConstraints:@[
            [badge.topAnchor constraintEqualToAnchor:host.topAnchor constant:4.0],
            [badge.trailingAnchor constraintEqualToAnchor:host.trailingAnchor constant:-4.0],
            [badge.heightAnchor constraintEqualToConstant:16.0],
        ]];
    }

    badge.text = [NSString stringWithFormat:@" %@ ", ZARMediaBadgeText()];
    badge.hidden = NO;
    badge.layer.zPosition = 999.0;
    [host bringSubviewToFront:badge];
}

static void ZARFindAndStampVisibleCells(UIView *root, NSString *targetMsgId, Class chatCellCls) {
    if (!root || !targetMsgId.length) return;
    if (chatCellCls && [root isKindOfClass:chatCellCls]) {
        id entity = ZARGet(root, @"chatItem");
        if (!entity) {
            id mb = ZARGet(root, @"_menuButton");
            entity = ZARIdSelector(mb, "chatEntity");
        }
        NSString *cellMsgId = ZARMessageId(entity);
        if (cellMsgId.length && [cellMsgId isEqualToString:targetMsgId]) {
            ZARApplyMediaBadgeToCell((UITableViewCell *)root, entity);
        }
        return;
    }
    for (UIView *sub in root.subviews) {
        ZARFindAndStampVisibleCells(sub, targetMsgId, chatCellCls);
    }
}

static void ZARStampVisibleCellsForMessageId(NSString *msgId) {
    if (!msgId.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        Class chatCellCls = NSClassFromString(@"ALChatTableItemCell");
        if (!chatCellCls) return;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *win in ws.windows) {
                if (!win.hidden) {
                    ZARFindAndStampVisibleCells(win, msgId, chatCellCls);
                }
            }
        }
    });
}

static BOOL ZARHasRichContent(id entity) {
    NSString *message = ZARString(ZARGet(entity, @"message"));
    if (ZARValid(message)) return YES;

    id rich = ZARGet(entity, @"richMsgNormal");
    NSString *richString = ZARString(rich);
    if (rich &&
        rich != [NSNull null] &&
        ZARValid(richString)) {
        return YES;
    }

    NSString *mediaID = ZARString(ZARGet(entity, @"mediaId"));
    if (ZARValid(mediaID)) return YES;

    id mediaType = ZARGet(entity, @"mediatype");
    NSInteger value =
        [mediaType respondsToSelector:@selector(integerValue)]
            ? [mediaType integerValue]
            : [ZARString(mediaType) integerValue];

    return value > 0;
}

static NSString *ZARTag(id entity) {
    BOOL rich = ZARHasRichContent(entity);
    NSString *language = ZARLanguage();

    if ([language isEqualToString:@"vi"]) {
        return rich ? @"【Nội dung đã bị thu hồi】" : @"【Đã bị thu hồi】";
    }

    if ([language isEqualToString:@"en"]) {
        return rich ? @"[Content recalled]" : @"[Recalled]";
    }

    return rich ? @"【内容已撤回】" : @"【已撤回】";
}

static void ZARUpdateUndo(id self, SEL _cmd, id entity) {
    if (!ZARShouldInterceptRecall(entity)) {
        if (ZAROriginalUpdate) {
            ZAROriginalUpdate(self, _cmd, entity);
        }
        return;
    }

    BOOL mine = ZARMyRecall(entity);

    /*
     * Non-text media (sticker, voice, file, photo, video, GIF, rich cards):
     * NEVER mutate entity.message or entity.mediatype — doing so corrupts media
     * payloads/metadata and causes cells to get stuck in a loading state.
     * Instead, record the recalled messageId and show a non-intrusive badge.
     */
    if (ZARIsMediaEntity(entity)) {
        ZARRecordRecalledMediaEntity(entity);
        ZARStampVisibleCellsForMessageId(ZARMessageId(entity));
        NSLog(@"[ZolaRK][AntiRecall] preserved %@ media recall %@",
              mine ? @"self" : @"other-party",
              ZARMessageId(entity));
        return;
    }

    /*
     * Plain text message:
     * Cache the pre-recall message before Zalo overwrites it.
     */
    NSString *beforeMessage = ZARString(ZARGet(entity, @"message"));
    if (ZARRecallText(beforeMessage)) {
        ZARRemember(entity);
    }

    NSString *original = ZAROriginalMessage(entity);

    if (!ZARValid(original)) {
        if (ZARHasRichContent(entity)) {
            NSString *tag = ZARTag(entity);
            if (!ZARSetMessage(entity, tag) && ZAROriginalUpdate) {
                ZAROriginalUpdate(self, _cmd, entity);
            }
        } else if (ZAROriginalUpdate) {
            ZAROriginalUpdate(self, _cmd, entity);
        }
        return;
    }

    NSString *tag = ZARTag(entity);
    NSString *display =
        [original hasSuffix:tag]
            ? original
            : [NSString stringWithFormat:@"%@\n%@", original, tag];

    if (ZARSetMessage(entity, display)) {
        SEL clearMentionSel = sel_registerName("set_cachedMentionParsedString:");
        SEL clearRTFSel = sel_registerName("set_rtfMessage:");
        SEL needSizeSel = sel_registerName("set_needUpdateSize:");
        if ([entity respondsToSelector:clearMentionSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(entity, clearMentionSel, nil);
        }
        if ([entity respondsToSelector:clearRTFSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(entity, clearRTFSel, nil);
        }
        if ([entity respondsToSelector:needSizeSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(entity, needSizeSel, YES);
        }
        NSLog(@"[ZolaRK][AntiRecall] preserved %@ text recall %@",
              mine ? @"self" : @"other-party",
              ZARKey(entity));
        return;
    }

    if (ZAROriginalUpdate) {
        ZAROriginalUpdate(self, _cmd, entity);
    }
}

static void ZARHookHandleUpdateUndo(id self,
                                    SEL _cmd,
                                    id entity,
                                    NSInteger fromSrc,
                                    BOOL shouldDeleteMsg,
                                    BOOL shouldRemovePage,
                                    id completion) {
    if (ZARShouldInterceptRecall(entity) && ZARIsMediaEntity(entity)) {
        ZARRecordRecalledMediaEntity(entity);
        ZARStampVisibleCellsForMessageId(ZARMessageId(entity));
        if (completion) {
            ((void (^)(BOOL))completion)(YES);
        }
        NSLog(@"[ZolaRK][AntiRecall] short-circuited destructive media undo for %@",
              ZARMessageId(entity));
        return;
    }

    if (ZAROriginalHandleUpdateUndo) {
        ZAROriginalHandleUpdateUndo(self, _cmd, entity, fromSrc, shouldDeleteMsg, shouldRemovePage, completion);
    }
}

static BOOL ZARHookDeleteFileForChat(id self, SEL _cmd, id entity) {
    if (ZARIsRecordedRecalledMediaEntity(entity)) {
        return NO;
    }
    return ZAROriginalDeleteFileForChat ? ZAROriginalDeleteFileForChat(self, _cmd, entity) : NO;
}

static void ZARHookProviderDidUndo(id self, SEL _cmd, id provider, id oldItem, id newItem) {
    id entity = ZARIdSelector(oldItem, "chatEntity") ?: ZARIdSelector(newItem, "chatEntity");
    if (ZARShouldInterceptRecall(entity) && ZARIsMediaEntity(entity)) {
        ZARRecordRecalledMediaEntity(entity);
        ZARStampVisibleCellsForMessageId(ZARMessageId(entity));
        return;
    }
    if (ZAROriginalProviderDidUndo) {
        ZAROriginalProviderDidUndo(self, _cmd, provider, oldItem, newItem);
    }
}

static void ZARHookDisplayTalkItem(id self, SEL _cmd, id item, BOOL shouldRetryDownload) {
    if (ZAROriginalDisplayTalkItem) {
        ZAROriginalDisplayTalkItem(self, _cmd, item, shouldRetryDownload);
    }
    id entity = ZARIdSelector(item, "chatEntity");
    ZARApplyMediaBadgeToCell((UITableViewCell *)self, entity);
}

static void ZARHookCellPrepareForReuse(id self, SEL _cmd) {
    if (ZAROriginalCellPrepareForReuse) {
        ZAROriginalCellPrepareForReuse(self, _cmd);
    }
    ZARApplyMediaBadgeToCell((UITableViewCell *)self, nil);
}

static BOOL ZARSwizzleMethod(Class cls, BOOL isClassMethod, SEL selector, IMP replacement, IMP *outOrig) {
    if (!cls || !selector || !replacement) return NO;
    Method m = isClassMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (orig == replacement) return YES;
    if (outOrig) *outOrig = orig;
    method_setImplementation(m, replacement);
    return YES;
}

void ZARInstall(void) {
    if (ZARInstalled) return;

    Class cls = NSClassFromString(@"UndoChatProcessor");
    if (!cls) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ZARInstall();
        });
        return;
    }

    SEL selector = NSSelectorFromString(@"updateUndoMessageContent:");
    Method method = class_getClassMethod(cls, selector);
    if (!method) {
        method = class_getInstanceMethod(cls, selector);
    }
    if (!method) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ZARInstall();
        });
        return;
    }

    IMP original = method_getImplementation(method);
    if (original != (IMP)ZARUpdateUndo) {
        ZAROriginalUpdate = (void (*)(id, SEL, id))original;
        method_setImplementation(method, (IMP)ZARUpdateUndo);
    }

    os_unfair_lock_lock(&ZARMediaLock);
    ZAREnsureMediaStoreLoadedLocked();
    os_unfair_lock_unlock(&ZARMediaLock);

    Class uiMgrCls = NSClassFromString(@"ChatUIManager");
    if (uiMgrCls) {
        ZARSwizzleMethod(uiMgrCls,
                         YES,
                         sel_registerName("handleUpdateUndoWithChatEntity:fromSrc:shouldDeleteMsg:shouldRemovePage:completion:"),
                         (IMP)ZARHookHandleUpdateUndo,
                         (IMP *)&ZAROriginalHandleUpdateUndo);
    }

    Class fileCellCls = NSClassFromString(@"ALFileTableItemCell");
    if (fileCellCls) {
        ZARSwizzleMethod(fileCellCls,
                         YES,
                         sel_registerName("deleteFileForChat:"),
                         (IMP)ZARHookDeleteFileForChat,
                         (IMP *)&ZAROriginalDeleteFileForChat);
    }

    Class baseChatCls = NSClassFromString(@"BaseChatTVC");
    if (baseChatCls) {
        ZARSwizzleMethod(baseChatCls,
                         NO,
                         sel_registerName("provider:didUndoItem:replaceByNewItem:"),
                         (IMP)ZARHookProviderDidUndo,
                         (IMP *)&ZAROriginalProviderDidUndo);
    }

    Class chatCellCls = NSClassFromString(@"ALChatTableItemCell");
    if (chatCellCls) {
        ZARSwizzleMethod(chatCellCls,
                         NO,
                         sel_registerName("displayTalkTableItem:shouldRetryDownload:"),
                         (IMP)ZARHookDisplayTalkItem,
                         (IMP *)&ZAROriginalDisplayTalkItem);
        ZARSwizzleMethod(chatCellCls,
                         NO,
                         @selector(prepareForReuse),
                         (IMP)ZARHookCellPrepareForReuse,
                         (IMP *)&ZAROriginalCellPrepareForReuse);
    }

    ZARInstalled = YES;
    NSLog(@"[ZolaRK][AntiRecall] installed text & media anti-recall hooks");
}

__attribute__((constructor))
static void ZARInit(void) {
    @autoreleasepool {
        if (!ZLCNIsSupportedZaloVersion()) {
            NSLog(@"[ZolaCN][AntiRecall] version %@ is outside the compatibility list; attempting runtime installation anyway",
                  ZLCNCurrentZaloVersion());
        }

        ZARInstall();
        ZARInstallSettings();
    }
}


#pragma mark - Settings Entry

#ifdef __cplusplus
extern "C" {
#endif

static NSInteger const ZARSettingsEntryTag = 0x5A415253;
static NSString * const ZRKVersionString = @"1.0.0";

@interface ZRKNavigationController : UINavigationController
@end

@implementation ZRKNavigationController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.modalPresentationCapturesStatusBarAppearance = YES;
    [self zrk_applyNativeBarAppearance];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self zrk_applyNativeBarAppearance];
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self zrk_applyNativeBarAppearance];
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)zrk_applyNativeBarAppearance {
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithDefaultBackground];
    appearance.titleTextAttributes = @{ NSForegroundColorAttributeName: [UIColor labelColor] };
    appearance.largeTitleTextAttributes = @{ NSForegroundColorAttributeName: [UIColor labelColor] };

    self.navigationBar.standardAppearance = appearance;
    self.navigationBar.scrollEdgeAppearance = appearance;
    self.navigationBar.compactAppearance = appearance;
    self.navigationBar.barStyle = UIBarStyleDefault;
    self.navigationBar.tintColor = [UIColor systemBlueColor];
    self.navigationBar.prefersLargeTitles = YES;
}

- (UIViewController *)childViewControllerForStatusBarStyle {
    return nil;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    if (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
        return UIStatusBarStyleLightContent;
    }
    return UIStatusBarStyleDarkContent;
}

@end

static UIImage *ZRKSettingsIcon(NSString *symbolName, UIColor *bgColor) {
    static NSCache<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
    });
    NSString *key = [NSString stringWithFormat:@"%@_%p", symbolName, bgColor];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    CGSize size = CGSizeMake(29.0, 29.0);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = [UIScreen mainScreen].scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *img = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height)
                                                      cornerRadius:6.5];
        [bgColor setFill];
        [bg fill];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0
                                                                                          weight:UIImageSymbolWeightMedium];
        UIImage *sym = [[UIImage systemImageNamed:symbolName withConfiguration:cfg]
                        imageWithTintColor:[UIColor whiteColor]
                             renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (sym) {
            CGSize s = sym.size;
            CGFloat maxSide = 18.0;
            if (s.width > maxSide || s.height > maxSide) {
                CGFloat scale = maxSide / MAX(s.width, s.height);
                s = CGSizeMake(s.width * scale, s.height * scale);
            }
            CGRect r = CGRectMake((size.width - s.width) * 0.5,
                                  (size.height - s.height) * 0.5,
                                  s.width,
                                  s.height);
            [sym drawInRect:r];
        }
    }];
    UIImage *original = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (original) [cache setObject:original forKey:key];
    return original;
}

@interface ZARSettingsViewController : UITableViewController
@end

@interface ZARSettingsEntryTarget : NSObject
+ (instancetype)shared;
- (void)open;
- (void)openTheme;
- (void)pan:(UIPanGestureRecognizer *)gesture;
@end

static NSString *ZARSettingText(NSString *zh, NSString *vi, NSString *en) {
    NSString *language = ZARLanguage();
    if ([language isEqualToString:@"vi"]) return vi;
    if ([language isEqualToString:@"en"]) return en;
    return zh;
}

static BOOL ZAROutsideEntryEnabled(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d objectForKey:@"ZolaEntryOutsideEnabled"]) return YES;
    return [d boolForKey:@"ZolaEntryOutsideEnabled"];
}

@implementation ZARSettingsViewController {
    UISwitch *_pluginSwitch;
    UISwitch *_myRecallSwitch;
    UISwitch *_clownSwitch;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = 48.0;
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = @"ZolaRK";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZARSettingText(@"关闭", @"Đóng", @"Close")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(closeSettings)];
    self.navigationItem.rightBarButtonItems = nil;

    UIScreenEdgePanGestureRecognizer *edge =
        [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgePan:)];
    edge.edges = UIRectEdgeLeft;
    [self.view addGestureRecognizer:edge];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title = @"ZolaRK";
    self.navigationItem.rightBarButtonItems = nil;
    [self.navigationController setNeedsStatusBarAppearanceUpdate];
    [self.tableView reloadData];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    if (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
        return UIStatusBarStyleLightContent;
    }
    return UIStatusBarStyleDarkContent;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2; // 消息防撤回
    if (section == 1) return 7; // 增强功能
    if (section == 2) return 3; // 外观与语言
    return 3;                   // 关于（GitHub、Telegram 频道、Telegram 群组）
}

- (NSString *)tableView:(UITableView *)tableView
 titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return ZARSettingText(@"消息防撤回", @"Chống thu hồi", @"Anti-Recall");
    if (section == 1) return ZARSettingText(@"增强功能", @"Tính năng mở rộng", @"Enhancements");
    if (section == 2) return ZARSettingText(@"外观与语言", @"Giao diện & Ngôn ngữ", @"Appearance & Language");
    return ZARSettingText(@"关于", @"Giới thiệu", @"About");
}

- (NSString *)tableView:(UITableView *)tableView
 titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return ZARSettingText(
            @"开启后可拦截单聊与群聊中的文字、贴图、语音、文件及媒体撤回；关闭后防撤回不执行。",
            @"Chặn thu hồi tin nhắn văn bản, nhãn dán, thoại, tệp và đa phương tiện trong chat đơn và nhóm.",
            @"Preserves recalled text, stickers, voice notes, files, and media in direct and group chats."
        );
    }
    if (section == 1) {
        return ZARSettingText(
            @"开启小丑模式后，长按聊天文字气泡点击「小丑」即可本地修改显示内容，支持随时恢复原文。",
            @"Bật chế độ Chú hề rồi nhấn giữ tin nhắn văn bản để chỉnh sửa nội dung hiển thị cục bộ.",
            @"With Clown Mode enabled, long-press any text bubble to edit its local display and restore anytime."
        );
    }
    if (section == 3) {
        return [NSString stringWithFormat:@"ZolaRK v%@ · by FadedRK · GPL-3.0", ZRKVersionString];
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
 cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"ZRKSettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:reuse];
    }

    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.textLabel.textColor = [UIColor labelColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.imageView.image = nil;

    if (indexPath.section == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (indexPath.row == 0) {
            cell.textLabel.text = ZARSettingText(@"开启防撤回", @"Bật chống thu hồi", @"Enable Anti-Recall");
            cell.imageView.image = ZRKSettingsIcon(@"shield.lefthalf.filled", [UIColor systemBlueColor]);
            UISwitch *sw = [UISwitch new];
            sw.on = ZARIsMasterEnabled();
            [sw addTarget:self action:@selector(pluginSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            _pluginSwitch = sw;
        } else {
            cell.textLabel.text = ZARSettingText(@"显示自己撤回的消息", @"Hiển thị tin tôi đã thu hồi", @"Show My Recalled Messages");
            cell.imageView.image = ZRKSettingsIcon(@"arrow.uturn.backward", [UIColor systemIndigoColor]);
            UISwitch *sw = [UISwitch new];
            sw.on = ZARShowMyRecallEnabled();
            [sw addTarget:self action:@selector(myRecallSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            _myRecallSwitch = sw;
        }
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = ZARSettingText(@"语音增强", @"Tăng cường giọng nói", @"Voice Enhancements");
            cell.detailTextLabel.text = ZARSettingText(@"语音包与时长", @"Gói thoại & thời lượng", @"Packs & duration");
            cell.imageView.image = ZRKSettingsIcon(@"waveform", [UIColor systemGreenColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = ZARSettingText(@"AI 自动回复", @"Trả lời tự động AI", @"AI Auto-Reply");
            cell.detailTextLabel.text = ZAIRIsEnabled()
                ? ZARSettingText(@"已开启", @"Đang bật", @"On")
                : ZARSettingText(@"已关闭", @"Đang tắt", @"Off");
            cell.imageView.image = ZRKSettingsIcon(@"sparkles", [UIColor systemPurpleColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 2) {
            cell.textLabel.text = ZARSettingText(@"小丑模式", @"Chế độ Chú hề", @"Clown Mode");
            cell.imageView.image = ZRKSettingsIcon(@"pencil", [UIColor systemOrangeColor]);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = ZMEIsEnabled();
            [sw addTarget:self action:@selector(clownSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            _clownSwitch = sw;
        } else if (indexPath.row == 4) {
            cell.textLabel.text = ZARSettingText(@"虚拟定位", @"Vị trí giả (Fake GPS)", @"Fake GPS");
            cell.detailTextLabel.text = ZFGIsEnabled()
                ? ZARSettingText(@"已开启", @"Đang bật", @"On")
                : ZARSettingText(@"已关闭", @"Đang tắt", @"Off");
            cell.imageView.image = ZRKSettingsIcon(@"location.fill", [UIColor systemRedColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 5) {
            cell.textLabel.text = ZARSettingText(@"通话录音", @"Ghi âm cuộc gọi", @"Call Recording");
            cell.detailTextLabel.text = ZCRIsEnabled()
                ? ZARSettingText(@"已开启", @"Đang bật", @"On")
                : ZARSettingText(@"已关闭", @"Đang tắt", @"Off");
            cell.imageView.image = ZRKSettingsIcon(@"phone.fill.arrow.down.left", [UIColor systemGreenColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 6) {
            cell.textLabel.text = ZARSettingText(@"允许截屏/录屏", @"Cho phép chụp/quay màn hình", @"Allow Screenshots");
            cell.imageView.image = ZRKSettingsIcon(@"camera.viewfinder", [UIColor systemTealColor]);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = ZSGIsEnabled();
            [sw addTarget:self action:@selector(screenGuardSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else {
            NSUInteger editedCount = ZMEEditedMessageCount();
            cell.textLabel.text = ZARSettingText(@"清空小丑记录", @"Xóa bản sửa cục bộ", @"Clear Local Edits");
            cell.textLabel.textColor = editedCount > 0 ? [UIColor systemRedColor] : [UIColor secondaryLabelColor];
            cell.detailTextLabel.text = [NSString stringWithFormat:ZARSettingText(@"%lu 条", @"%lu mục", @"%lu"), (unsigned long)editedCount];
            cell.imageView.image = ZRKSettingsIcon(@"trash", [UIColor systemRedColor]);
        }
    } else if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell.textLabel.text = ZARSettingText(@"主题 & 界面", @"Chủ đề & giao diện", @"Themes & Interface");
            cell.imageView.image = ZRKSettingsIcon(@"paintbrush.fill", [UIColor systemPinkColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = ZARSettingText(@"界面语言", @"Ngôn ngữ giao diện", @"Interface Language");
            cell.detailTextLabel.text = ZARSettingText(@"中文", @"Tiếng Việt", @"English");
            cell.imageView.image = ZRKSettingsIcon(@"globe", [UIColor systemTealColor]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = ZARSettingText(@"主界面显示 ZolaRK 按钮", @"Hiện nút ZolaRK ở màn hình chính", @"Show ZolaRK Button on Main Screens");
            cell.imageView.image = ZRKSettingsIcon(@"circle.grid.2x2.fill", [UIColor systemIndigoColor]);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = ZAROutsideEntryEnabled();
            [sw addTarget:self action:@selector(outsideEntrySwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        }
    } else {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"GitHub";
            cell.detailTextLabel.text = @"FadedRK/ZolaRK";
            cell.imageView.image = ZRKSettingsIcon(@"chevron.left.forwardslash.chevron.right",
                                                   [UIColor colorWithRed:0.20 green:0.22 blue:0.26 alpha:1.0]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = ZARSettingText(@"Telegram 频道", @"Kênh Telegram", @"Telegram Channel");
            cell.detailTextLabel.text = @"@zolark6";
            cell.imageView.image = ZRKSettingsIcon(@"paperplane.fill",
                                                   [UIColor colorWithRed:0.15 green:0.65 blue:0.88 alpha:1.0]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = ZARSettingText(@"Telegram 群组", @"Nhóm Telegram", @"Telegram Group");
            cell.detailTextLabel.text = @"@zolark66";
            cell.imageView.image = ZRKSettingsIcon(@"bubble.left.and.bubble.right.fill",
                                                   [UIColor colorWithRed:0.15 green:0.65 blue:0.88 alpha:1.0]);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    }

    return cell;
}

- (void)closeSettings {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)handleEdgePan:(UIScreenEdgePanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateEnded) {
        CGPoint velocity = [gesture velocityInView:self.view];
        if (velocity.x > 0.0) [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)pluginSwitchChanged:(UISwitch *)sender {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:sender.isOn forKey:@"ZolaAntiRecallEnabled"];
    [defaults synchronize];
}

- (void)myRecallSwitchChanged:(UISwitch *)sender {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:sender.isOn forKey:@"ZolaAntiRecallShowMyRecall"];
    [defaults synchronize];
}

- (void)outsideEntrySwitchChanged:(UISwitch *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:sender.isOn forKey:@"ZolaEntryOutsideEnabled"];
    [d synchronize];
}

- (void)screenGuardSwitchChanged:(UISwitch *)sender {
    ZSGSetEnabled(sender.isOn);
}

- (void)clownSwitchChanged:(UISwitch *)sender {
    ZMESetEnabled(sender.isOn);
}

- (void)confirmClearAllClownEdits {
    NSUInteger count = ZMEEditedMessageCount();
    if (count == 0) {
        UIAlertController *info = [UIAlertController alertControllerWithTitle:
            ZARSettingText(@"暂无记录", @"Không có dữ liệu", @"No Records")
            message:ZARSettingText(@"当前没有已修改的小丑记录。",
                                   @"Hiện không có bản sửa cục bộ nào.",
                                   @"There are no edited messages to clear.")
            preferredStyle:UIAlertControllerStyleAlert];
        [info addAction:[UIAlertAction actionWithTitle:ZARSettingText(@"好", @"OK", @"OK")
                                                 style:UIAlertActionStyleDefault
                                               handler:nil]];
        [self presentViewController:info animated:YES completion:nil];
        return;
    }

    NSString *msg = [NSString stringWithFormat:
        ZARSettingText(@"确定清空全部 %lu 条本地修改记录并恢复原文吗？",
                       @"Xóa tất cả %lu bản sửa cục bộ và khôi phục bản gốc?",
                       @"Clear all %lu local message edits and restore originals?"),
        (unsigned long)count];

    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:
        ZARSettingText(@"清空小丑记录", @"Xóa bản sửa cục bộ", @"Clear Local Edits")
        message:msg
        preferredStyle:UIAlertControllerStyleAlert];

    [confirm addAction:[UIAlertAction actionWithTitle:ZARSettingText(@"取消", @"Hủy", @"Cancel")
                                                style:UIAlertActionStyleCancel
                                              handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:ZARSettingText(@"清空", @"Xóa", @"Clear")
                                                style:UIAlertActionStyleDestructive
                                              handler:^(__unused UIAlertAction *action) {
        ZMEClearAllEdits();
        [self.tableView reloadData];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)openExternalURLString:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

- (void)chooseLanguage {
    NSString *title = ZARSettingText(@"界面语言", @"Ngôn ngữ giao diện", @"Interface Language");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *code in @[@"zh", @"vi", @"en"]) {
        NSString *name = [code isEqualToString:@"zh"] ? @"中文" : ([code isEqualToString:@"vi"] ? @"Tiếng Việt" : @"English");
        [alert addAction:[UIAlertAction actionWithTitle:name
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            [[NSUserDefaults standardUserDefaults] setObject:code forKey:@"ZolaAntiRecallInterfaceLanguage"];
            [[NSUserDefaults standardUserDefaults] synchronize];
            [self.tableView reloadData];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:ZARSettingText(@"取消", @"Hủy", @"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.view;
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView
 didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            ZVOpenSettings(self);
        } else if (indexPath.row == 1) {
            ZAIROpenSettings(self);
        } else if (indexPath.row == 3) {
            [self confirmClearAllClownEdits];
        } else if (indexPath.row == 4) {
            ZFGOpenSettings(self);
        } else if (indexPath.row == 5) {
            ZCROpenSettings(self);
        }
    } else if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            ZTHOpenSettings(self);
        } else if (indexPath.row == 1) {
            [self chooseLanguage];
        }
    } else if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            [self openExternalURLString:@"https://github.com/FadedRK/ZolaRK"];
        } else if (indexPath.row == 1) {
            [self openExternalURLString:@"https://t.me/zolark6"];
        } else if (indexPath.row == 2) {
            [self openExternalURLString:@"https://t.me/zolark66"];
        }
    }
}

@end

@implementation ZARSettingsEntryTarget

+ (instancetype)shared {
    static ZARSettingsEntryTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        target = [ZARSettingsEntryTarget new];
    });
    return target;
}

- (void)open {
    UIWindow *window = nil;
    for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *candidate in scene.windows) {
                if (candidate.isKeyWindow) {
                    window = candidate;
                    break;
                }
            }
        }
        if (window) break;
    }
    UIViewController *root = window.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    if ([root isKindOfClass:[UINavigationController class]]) {
        UIViewController *visible = [(UINavigationController *)root visibleViewController];
        if (visible) root = visible;
    }
    if (!root) return;

    ZARSettingsViewController *settings = [ZARSettingsViewController new];
    ZRKNavigationController *nav = [[ZRKNavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [root presentViewController:nav animated:YES completion:nil];
}

- (void)pan:(UIPanGestureRecognizer *)g {
    UIView *btn = g.view;
    UIView *host = btn.superview;
    if (!host) return;
    CGPoint t = [g translationInView:host];
    CGFloat hw = btn.bounds.size.width / 2.0, hh = btn.bounds.size.height / 2.0;
    UIEdgeInsets in = host.safeAreaInsets;
    CGFloat x = MIN(MAX(btn.center.x + t.x, hw + 4), host.bounds.size.width - hw - 4);
    CGFloat y = MIN(MAX(btn.center.y + t.y, in.top + hh), host.bounds.size.height - in.bottom - hh);
    btn.center = CGPointMake(x, y);
    [g setTranslation:CGPointZero inView:host];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        // Snap to the nearest side and remember the position.
        CGFloat sx = (x < host.bounds.size.width / 2.0) ? hw + 6 : host.bounds.size.width - hw - 6;
        [UIView animateWithDuration:0.2 animations:^{ btn.center = CGPointMake(sx, y); }];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setDouble:sx / host.bounds.size.width forKey:@"ZolaEntryButtonX"];
        [d setDouble:y / host.bounds.size.height forKey:@"ZolaEntryButtonY"];
    }
}

- (void)openTheme {
    UIWindow *window = nil;
    for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *candidate in scene.windows) {
                if (candidate.isKeyWindow) {
                    window = candidate;
                    break;
                }
            }
        }
        if (window) break;
    }
    UIViewController *root = window.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    if ([root isKindOfClass:[UINavigationController class]]) {
        UIViewController *visible = [(UINavigationController *)root visibleViewController];
        if (visible) root = visible;
    }
    if (!root) return;
    ZTHOpenSettings(root);
}

@end

static BOOL ZARLooksLikeSettings(UIViewController *vc) {
    if (!vc) return NO;

    NSString *rawClass = NSStringFromClass(vc.class);
    if ([rawClass hasPrefix:@"ZAR"] ||
        [rawClass hasPrefix:@"ZAIR"] ||
        [rawClass hasPrefix:@"ZTH"] ||
        [rawClass hasPrefix:@"ZV"] ||
        [rawClass hasPrefix:@"ZME"] ||
        [rawClass hasPrefix:@"ZFG"] ||
        [rawClass hasPrefix:@"ZCR"] ||
        [rawClass hasPrefix:@"ZSG"] ||
        [rawClass hasPrefix:@"ZRK"]) {
        return NO;
    }

    NSString *className = rawClass.lowercaseString;
    NSString *title = (vc.navigationItem.title ?: vc.title).lowercaseString;

    if ([className containsString:@"setting"]) return YES;

    NSArray<NSString *> *knownTitles = @[
        @"cài đặt",
        @"设置",
        @"settings",
        @"setting"
    ];

    for (NSString *known in knownTitles) {
        if ([title isEqualToString:known]) return YES;
    }

    return NO;
}

static NSInteger const ZAROverlayTag = 0x5A4F5659;

static BOOL ZARIsOurViewController(UIViewController *vc) {
    NSString *n = NSStringFromClass(vc.class);
    for (NSString *p in @[@"ZAR", @"ZAIR", @"ZTH", @"ZV", @"ZME", @"ZFG", @"ZCR", @"ZSG", @"ZRK", @"ZolaVoice"]) {
        if ([n hasPrefix:p]) return YES;
    }
    return NO;
}

// A "main screen" is the root of a non-modal navigation stack (the main tabs / home).
static BOOL ZARIsMainRoot(UIViewController *vc) {
    if (!vc || ZARIsOurViewController(vc) || !vc.isViewLoaded || !vc.view.window) return NO;
    UINavigationController *nav = vc.navigationController;
    if (!nav || nav.viewControllers.firstObject != vc) return NO;
    if (nav.presentingViewController != nil) return NO;
    if ([vc isKindOfClass:[UINavigationController class]] || [vc isKindOfClass:[UITabBarController class]] ||
        [vc isKindOfClass:[UIAlertController class]]) return NO;
    return YES;
}

// Finds the tappable icons in the top-right of Zalo's header (QR scan, "+", ...), in window coordinates.
static void ZARCollectHeaderControls(UIView *v, UIWindow *win, NSMutableArray<UIView *> *out, int depth) {
    if (depth > 16 || v.hidden || v.alpha < 0.1 || v.tag == ZAROverlayTag) return;

    BOOL tappable = [v isKindOfClass:[UIControl class]];
    if (!tappable) {
        for (UIGestureRecognizer *g in v.gestureRecognizers) {
            if ([g isKindOfClass:[UITapGestureRecognizer class]]) { tappable = YES; break; }
        }
    }
    if (tappable) {
        CGRect r = [v convertRect:v.bounds toView:win];
        CGFloat top = win.safeAreaInsets.top;
        if (r.size.width >= 20 && r.size.width <= 64 && r.size.height >= 20 && r.size.height <= 64 &&
            CGRectGetMidY(r) >= top - 30 && CGRectGetMidY(r) <= top + 50 &&
            CGRectGetMidX(r) > win.bounds.size.width * 0.6 &&
            CGRectGetMaxX(r) <= win.bounds.size.width + 1) {
            [out addObject:v];
        }
    }
    for (UIView *sub in v.subviews) ZARCollectHeaderControls(sub, win, out, depth + 1);
}

static UIView *ZARFindOverlay(UIView *v, int depth) {
    if (depth > 16) return nil;
    if (v.tag == ZAROverlayTag && [v isKindOfClass:[UIButton class]]) return v;
    for (UIView *sub in v.subviews) {
        UIView *f = ZARFindOverlay(sub, depth + 1);
        if (f) return f;
    }
    return nil;
}

static void ZARRemoveWindowGear(UIWindow *win) {
    for (UIView *v in [win.subviews copy]) {
        if (v.tag == ZAROverlayTag) [v removeFromSuperview];
    }
}

// A screen that is pushed/presented on its own (not an embedded child page of a tab).
static BOOL ZARIsTopLevelScreen(UIViewController *vc) {
    UIViewController *parent = vc.parentViewController;
    return parent == nil || [parent isKindOfClass:[UINavigationController class]];
}

static UIButton *ZARMakeEntryButton(CGFloat size, BOOL floating) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.tag = ZAROverlayTag;
    btn.bounds = CGRectMake(0, 0, size, size);
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:floating ? 16 : 22
                                                                                        weight:floating ? UIImageSymbolWeightSemibold : UIImageSymbolWeightRegular];
    [btn setImage:[UIImage systemImageNamed:@"gearshape" withConfiguration:cfg] forState:UIControlStateNormal];
    btn.accessibilityLabel = @"ZolaRK";
    [btn addTarget:[ZARSettingsEntryTarget shared] action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    if (floating) {
        btn.layer.cornerRadius = size / 2.0;
        btn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        btn.tintColor = [UIColor whiteColor];
        btn.layer.shadowColor = [UIColor blackColor].CGColor;
        btn.layer.shadowOpacity = 0.3; btn.layer.shadowRadius = 4; btn.layer.shadowOffset = CGSizeMake(0, 2);
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[ZARSettingsEntryTarget shared]
                                                                              action:@selector(pan:)];
        [btn addGestureRecognizer:pan];
    }
    return btn;
}

static void ZARConfigureMainEntry(UIViewController *vc) {
    UIWindow *win = vc.view.window;
    if (!win) return;

    if (!ZAROutsideEntryEnabled()) {
        UIView *old = ZARFindOverlay(win, 0);
        if (old) [old removeFromSuperview];
        return;
    }
    if (!ZARIsMainRoot(vc)) {
        if (ZARIsTopLevelScreen(vc)) ZARRemoveWindowGear(win);
        return;
    }

    // 1) Preferred: sit right next to the QR / "+" icons in Zalo's own header.
    NSMutableArray<UIView *> *controls = [NSMutableArray array];
    ZARCollectHeaderControls(win, win, controls, 0);
    if (controls.count > 0) {
        [controls sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat ax = CGRectGetMidX([a convertRect:a.bounds toView:win]);
            CGFloat bx = CGRectGetMidX([b convertRect:b.bounds toView:win]);
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];
        UIView *anchor = controls.firstObject;
        CGRect ar = [anchor convertRect:anchor.bounds toView:win];
        CGFloat spacing = 46.0;
        if (controls.count > 1) {
            CGRect br = [controls[1] convertRect:controls[1].bounds toView:win];
            CGFloat d = CGRectGetMidX(br) - CGRectGetMidX(ar);
            if (d >= 30 && d <= 90) spacing = d;
        }
        // Added to the window itself so it is always above Zalo's search field and receives its own taps.
        UIButton *btn = nil;
        for (UIView *v in win.subviews) if (v.tag == ZAROverlayTag) { btn = (UIButton *)v; break; }
        UIView *stale = ZARFindOverlay(win, 0);
        if (stale && stale != btn) [stale removeFromSuperview];
        if (!btn) {
            btn = ZARMakeEntryButton(MAX(34.0, MIN(ar.size.height, 44.0)), NO);
            [win addSubview:btn];
        }
        btn.tintColor = ([anchor respondsToSelector:@selector(tintColor)] && anchor.tintColor) ? anchor.tintColor : [UIColor labelColor];
        btn.center = CGPointMake(CGRectGetMidX(ar) - spacing, CGRectGetMidY(ar));
        [win bringSubviewToFront:btn];
        return;
    }

    ZARRemoveWindowGear(win);   // no header icons on this tab: use the floating button instead

    // 2) Fallback (header icons not found): floating draggable button above the tab bar.
    UIView *host = vc.view;
    UIButton *btn = (UIButton *)[host viewWithTag:ZAROverlayTag];
    if (!btn) {
        btn = ZARMakeEntryButton(38.0, YES);
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        CGFloat rx = [d objectForKey:@"ZolaEntryButtonX"] ? [d doubleForKey:@"ZolaEntryButtonX"] : 0.92;
        CGFloat cy = [d objectForKey:@"ZolaEntryButtonY"]
            ? host.bounds.size.height * [d doubleForKey:@"ZolaEntryButtonY"]
            : host.bounds.size.height - host.safeAreaInsets.bottom - 170.0;
        btn.center = CGPointMake(host.bounds.size.width * rx, cy);
        [host addSubview:btn];
    }
    [host bringSubviewToFront:btn];
}

static void ZARConfigureSettingsEntry(UIViewController *vc) {
    if (!ZARLooksLikeSettings(vc)) {
        ZARConfigureMainEntry(vc);
        return;
    }
    if (vc.view.window && ZARIsTopLevelScreen(vc)) ZARRemoveWindowGear(vc.view.window);

    NSMutableArray<UIBarButtonItem *> *items =
        [NSMutableArray arrayWithArray:
            vc.navigationItem.rightBarButtonItems ?: @[]];

    for (UIBarButtonItem *item in items) {
        if (item.tag == ZARSettingsEntryTag) return;
    }

    UIBarButtonItem *item =
        [[UIBarButtonItem alloc]
            initWithTitle:@"ZolaRK"
            style:UIBarButtonItemStylePlain
            target:[ZARSettingsEntryTarget shared]
            action:@selector(open)];

    item.tag = ZARSettingsEntryTag;
    [items addObject:item];

    vc.navigationItem.rightBarButtonItems = items;

    NSLog(@"[ZolaRK] settings entry installed on %@", NSStringFromClass(vc.class));
}

static void ZARSettingsViewDidAppear(UIViewController *self,
                                     SEL _cmd,
                                     BOOL animated) {
    SEL alias =
        sel_registerName("zcn_zar_orig_viewDidAppear:");

    void (*orig)(id, SEL, BOOL) =
        (void (*)(id, SEL, BOOL))
            [self methodForSelector:alias];

    if (orig) {
        orig(self, alias, animated);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        ZARConfigureSettingsEntry(self);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.viewIfLoaded.window) ZARConfigureSettingsEntry(self);
    });
}

void ZARInstallSettings(void) {
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        Class cls = UIViewController.class;
        SEL selector = @selector(viewDidAppear:);
        SEL alias =
            sel_registerName("zcn_zar_orig_viewDidAppear:");

        Method method =
            class_getInstanceMethod(cls, selector);

        if (!method) {
            NSLog(@"[ZolaCN][AntiRecall] viewDidAppear: not found");
            return;
        }

        if (class_getInstanceMethod(cls, alias)) {
            return;
        }

        class_addMethod(
            cls,
            alias,
            method_getImplementation(method),
            method_getTypeEncoding(method)
        );

        method_setImplementation(
            method,
            (IMP)ZARSettingsViewDidAppear
        );

        NSLog(@"[ZolaCN][AntiRecall] settings hook installed");
    });
}

#ifdef __cplusplus
}
#endif
