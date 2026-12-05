#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "ZolaCompatibility.h"

extern const unsigned char ZLCNTranslationsPlist[];
extern const unsigned long ZLCNTranslationsPlistLength;

#ifdef __cplusplus
extern "C" {
#endif
extern void ZARInstall(void);
extern void ZARInstallSettings(void);
extern void ZVInstall(void);
extern void ZMEInstall(void);
extern void ZAIRInstall(void);
extern void ZFGInstall(void);
extern void ZCRInstall(void);
extern void ZSGInstall(void);
#ifdef __cplusplus
}
#endif

#pragma mark - Localization

static NSDictionary *ZLCNTranslations;
static NSUInteger ZLCNHitCount;
static NSString * const ZLCNLanguageKey = @"ZolaAntiRecallInterfaceLanguage";

static NSDictionary *ZLCNTranslationOverrides(void) {
    static NSDictionary *overrides;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        overrides = @{
            @"Forward": @"转发",
            @"Recall": @"撤回",
            @"Recalled": @"已撤回",
            @"Recall request": @"撤回请求",
            @"Recalled message successfully": @"消息撤回成功",
            @"Message recalled": @"消息已撤回",
            @"Message recalled successfully": @"消息撤回成功",
            @"Photo was recalled": @"图片已撤回",
            @"This GIF was recalled": @"此 GIF 已撤回",
            @"Video has been recalled": @"视频已撤回",
            @"Video recalled successfully": @"视频撤回成功",
            @"[Recalled message]": @"[撤回消息]",
            @"recalled a message": @"撤回了一条消息",
            @"Delete for everyone (Recall)": @"为所有人删除（撤回）",
            @"Thu hồi": @"撤回",
            @"Tin nhắn đã được thu hồi": @"消息已撤回",
            @"GIF này đã bị thu hồi": @"此 GIF 已撤回",
            @"Hình ảnh bị thu hồi": @"图片已撤回",
            @"Chuyển tiếp": @"转发",
            @"Block": @"屏蔽",
            @"Mute": @"免打扰",
            @"Archive": @"归档",
            @"ARCHIVE": @"归档",
            @"Unpin": @"取消置顶",
            @"Unmute": @"取消静音",
            @"Đã nhận": @"已送达",
            @"Delivered": @"已送达",
            @"Đã gửi": @"已发送",
            @"Sent": @"已发送",
            @"Đã xem": @"已读",
            @"Seen": @"已读",
            @"Đang gửi": @"发送中",
            @"Sending": @"发送中",
            @"Vị trí": @"位置",
            @"Địa điểm": @"位置",
            @"Location": @"位置",
            @"Tài liệu": @"文件",
            @"Document": @"文件",
            @"Xem bộ Sticker": @"查看贴图包",
            @"Xem bộ sticker": @"查看贴图包",
            @"Chuyển khoản": @"转账",
            @"Gửi số tài khoản": @"发送收款账号",
            @"Trạng thái...": @"状态...",
            @"Tài khoản chuyên nghiệp, mở rộng kết nối": @"专业账号，拓展人脉连接",
            @"Không gian lưu trữ dữ liệu trên đám mây": @"云端数据存储空间",
            @"zStyle – Nổi bật trên Zalo": @"zStyle – 个性装扮",
            @"zStyle - Nổi bật trên Zalo": @"zStyle – 个性装扮",
            @"Hình nền và nhạc cho cuộc gọi Zalo": @"Zalo 通话背景与铃声",
            @"My Documents": @"我的文档",
            @"Ví QR": @"二维码包",
            @"Lưu trữ và xuất trình các mã QR quan trọng": @"保存并出示重要二维码",
            @"Nhật Ký": @"动态",
            @"Nhật ký": @"动态",
            @"Zalo Video": @"短视频",
            @"Ảnh": @"图片",
            @"Video": @"视频",
            @"Album": @"相册",
            @"Nền chữ": @"文字背景",
            @"Bạn đang nghĩ gì?": @"此刻的想法？",
            @"Vừa xong": @"刚刚",
            @"Mới đây": @"刚刚",
            @"Hôm qua": @"昨天",
        };
    });
    return overrides;
}

static NSString *ZLCNTranslateDynamicChinese(NSString *s) {
    if (!s.length || s.length > 80) return nil;
    NSString *trimmed = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return nil;

    // 1. Checkmark + message status prefix (e.g. "✓✓ Đã nhận", "✓ Đã gửi")
    if ([trimmed hasPrefix:@"✓"]) {
        NSUInteger idx = 0;
        while (idx < trimmed.length) {
            unichar ch = [trimmed characterAtIndex:idx];
            if (ch == 0x2713 || ch == 0x2714 || ch == ' ') idx++;
            else break;
        }
        if (idx > 0 && idx < trimmed.length) {
            NSString *prefix = [trimmed substringToIndex:idx];
            NSString *rest = [trimmed substringFromIndex:idx];
            NSString *mapped = ZLCNTranslationOverrides()[rest];
            if (mapped.length) {
                return [prefix stringByAppendingString:mapped];
            }
        }
    }

    // 2. Dynamic relative time: "2 ngày", "5 phút trước", "3 giờ", "1 tuần trước", etc.
    static NSRegularExpression *viRelRegex = nil;
    static NSRegularExpression *enRelRegex = nil;
    static NSRegularExpression *viYesterdayRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        viRelRegex = [NSRegularExpression regularExpressionWithPattern:@"^(\\d+)\\s*(giây|phút|giờ|ngày|tuần|tháng|năm)(\\s+trước)?$"
                                                               options:NSRegularExpressionCaseInsensitive
                                                                 error:nil];
        enRelRegex = [NSRegularExpression regularExpressionWithPattern:@"^(\\d+)\\s*(seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?|months?|years?)(\\s+ago)?$"
                                                               options:NSRegularExpressionCaseInsensitive
                                                                 error:nil];
        viYesterdayRegex = [NSRegularExpression regularExpressionWithPattern:@"^Hôm qua(?:\\s+lúc)?\\s+(\\d{1,2}:\\d{2})$"
                                                                     options:NSRegularExpressionCaseInsensitive
                                                                       error:nil];
    });

    NSTextCheckingResult *m = [viRelRegex firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (m && m.numberOfRanges >= 3) {
        NSString *num = [trimmed substringWithRange:[m rangeAtIndex:1]];
        NSString *unit = [[trimmed substringWithRange:[m rangeAtIndex:2]] lowercaseString];
        NSString *zhUnit = nil;
        if ([unit isEqualToString:@"giây"]) zhUnit = @"秒";
        else if ([unit isEqualToString:@"phút"]) zhUnit = @"分钟";
        else if ([unit isEqualToString:@"giờ"]) zhUnit = @"小时";
        else if ([unit isEqualToString:@"ngày"]) zhUnit = @"天";
        else if ([unit isEqualToString:@"tuần"]) zhUnit = @"周";
        else if ([unit isEqualToString:@"tháng"]) zhUnit = @"个月";
        else if ([unit isEqualToString:@"năm"]) zhUnit = @"年";
        if (zhUnit) {
            return [NSString stringWithFormat:@"%@ %@前", num, zhUnit];
        }
    }

    m = [enRelRegex firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (m && m.numberOfRanges >= 3) {
        NSString *num = [trimmed substringWithRange:[m rangeAtIndex:1]];
        NSString *unit = [[trimmed substringWithRange:[m rangeAtIndex:2]] lowercaseString];
        NSString *zhUnit = nil;
        if ([unit hasPrefix:@"sec"]) zhUnit = @"秒";
        else if ([unit hasPrefix:@"min"]) zhUnit = @"分钟";
        else if ([unit hasPrefix:@"h"]) zhUnit = @"小时";
        else if ([unit hasPrefix:@"d"]) zhUnit = @"天";
        else if ([unit hasPrefix:@"w"]) zhUnit = @"周";
        else if ([unit hasPrefix:@"mo"]) zhUnit = @"个月";
        else if ([unit hasPrefix:@"y"]) zhUnit = @"年";
        if (zhUnit) {
            return [NSString stringWithFormat:@"%@ %@前", num, zhUnit];
        }
    }

    m = [viYesterdayRegex firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (m && m.numberOfRanges >= 2) {
        NSString *hhmm = [trimmed substringWithRange:[m rangeAtIndex:1]];
        return [NSString stringWithFormat:@"昨天 %@", hhmm];
    }

    return nil;
}


static BOOL ZLCNValidString(NSString *s) {
    return [s isKindOfClass:[NSString class]] && s.length > 0 &&
           ![s isEqualToString:@"<null>"] && ![s isEqualToString:@"<Not Found>"];
}

static NSString *ZLCNLanguage(void) {
    NSString *lang = [[NSUserDefaults standardUserDefaults] stringForKey:ZLCNLanguageKey];
    if ([lang isEqualToString:@"zh"] || [lang isEqualToString:@"en"]) return lang;
    return @"vi";
}


static void ZLCNLoadTranslations(void) {
    NSData *data = [NSData dataWithBytes:ZLCNTranslationsPlist length:ZLCNTranslationsPlistLength];
    NSError *error = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:&error];
    if ([obj isKindOfClass:[NSDictionary class]]) {
        ZLCNTranslations = obj;
        NSLog(@"[ZolaCN] loaded %lu translations", (unsigned long)ZLCNTranslations.count);
    } else {
        ZLCNTranslations = @{};
        NSLog(@"[ZolaCN] translation table parse failed: %@", error);
    }
}

/*
 * The supplied 18,823-entry table is source -> Chinese.
 * It does NOT contain a second English translation column.
 * Therefore:
 *   zh = table value
 *   vi = original Zalo source text
 *   en = original source text when available in English; otherwise source fallback
 * This avoids the previous broken scheme where a dictionary was treated as a string.
 */
static NSString *ZLCNTranslate(NSString *s) {
    if (!ZLCNValidString(s)) return s;

    NSString *lang = ZLCNLanguage();
    if (![lang isEqualToString:@"zh"]) {
        // Keep genuine Vietnamese or English source strings untouched when user selects vi/en
        return s;
    }

    NSString *override = ZLCNTranslationOverrides()[s];
    if (!override.length) {
        NSString *trimmed = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (ZLCNValidString(trimmed)) override = ZLCNTranslationOverrides()[trimmed];
    }
    if (override.length) return override;

    NSString *dynamicRes = ZLCNTranslateDynamicChinese(s);
    if (dynamicRes.length) return dynamicRes;

    id entry = ZLCNTranslations[s];
    if (!entry) {
        NSString *trimmed = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (ZLCNValidString(trimmed)) entry = ZLCNTranslations[trimmed];
    }

    NSString *result = s;
    if ([entry isKindOfClass:[NSString class]] && ZLCNValidString(entry)) {
        result = entry;
    }

    if (![result isEqualToString:s] && ++ZLCNHitCount <= 100)
        NSLog(@"[ZolaRK] %@ -> %@ (%@)", s, result, lang);
    return result;
}

static void ZLCNSwizzle(Class c, SEL sel, IMP replacement, SEL alias) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    if (!class_getInstanceMethod(c, alias)) {
        class_addMethod(c, alias, method_getImplementation(m), method_getTypeEncoding(m));
        method_setImplementation(m, replacement);
    }
}

static id ZLCNBundle(id self, SEL cmd, NSString *key, NSString *value, NSString *table) {
    SEL alias = sel_registerName("zlc_orig_bundle_localizedStringForKey:value:table:");
    id (*orig)(id, SEL, NSString *, NSString *, NSString *) =
        (id (*)(id, SEL, NSString *, NSString *, NSString *))[self methodForSelector:alias];
    NSString *result = orig ? orig(self, alias, key, value, table) : (value ?: key);
    return ZLCNTranslate(result);
}

static void ZLCNLabel(UILabel *self, SEL cmd, NSString *text) {
    SEL alias = sel_registerName("zlc_orig_label_setText:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(text));
}

static void ZLCNButton(UIButton *self, SEL cmd, NSString *title, UIControlState state) {
    SEL alias = sel_registerName("zlc_orig_button_setTitle:forState:");
    void (*orig)(id, SEL, NSString *, UIControlState) =
        (void (*)(id, SEL, NSString *, UIControlState))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(title), state);
}

static void ZLCNBar(UIBarButtonItem *self, SEL cmd, NSString *title) {
    SEL alias = sel_registerName("zlc_orig_bar_setTitle:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(title));
}

static void ZLCNNav(UINavigationItem *self, SEL cmd, NSString *title) {
    SEL alias = sel_registerName("zlc_orig_nav_setTitle:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(title));
}

static void ZLCNTab(UITabBarItem *self, SEL cmd, NSString *title) {
    SEL alias = sel_registerName("zlc_orig_tab_setTitle:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(title));
}

static void ZLCNSearch(UISearchBar *self, SEL cmd, NSString *placeholder) {
    SEL alias = sel_registerName("zlc_orig_search_setPlaceholder:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(placeholder));
}

static void ZLCNField(UITextField *self, SEL cmd, NSString *placeholder) {
    SEL alias = sel_registerName("zlc_orig_field_setPlaceholder:");
    void (*orig)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[self methodForSelector:alias];
    if (orig) orig(self, alias, ZLCNTranslate(placeholder));
}

static BOOL ZLCNIsChatMessageBodyLabel(UIView *view) {
    static Class niLabelCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        niLabelCls = NSClassFromString(@"NIAttributedLabel");
    });
    return (niLabelCls && [view isKindOfClass:niLabelCls]);
}

static NSAttributedString *ZLCNTranslateAttributed(NSAttributedString *attr) {
    if (!attr || attr.length == 0 || attr.length > 120) return attr;
    NSString *plain = attr.string;
    if (!ZLCNValidString(plain)) return attr;
    NSString *translated = ZLCNTranslate(plain);
    if (!translated || [translated isEqualToString:plain]) return attr;

    NSDictionary *attrs = [attr attributesAtIndex:0 effectiveRange:NULL];
    return [[NSAttributedString alloc] initWithString:translated attributes:attrs];
}

static void ZLCNLabelAttr(UILabel *self, SEL cmd, NSAttributedString *attr) {
    SEL alias = sel_registerName("zlc_orig_label_setAttributedText:");
    void (*orig)(id, SEL, NSAttributedString *) =
        (void (*)(id, SEL, NSAttributedString *))[self methodForSelector:alias];
    if (!orig) return;
    if (attr.length > 0 && attr.length <= 120 && !ZLCNIsChatMessageBodyLabel(self)) {
        orig(self, alias, ZLCNTranslateAttributed(attr));
    } else {
        orig(self, alias, attr);
    }
}

static void ZLCNButtonAttr(UIButton *self, SEL cmd, NSAttributedString *title, UIControlState state) {
    SEL alias = sel_registerName("zlc_orig_button_setAttributedTitle:forState:");
    void (*orig)(id, SEL, NSAttributedString *, UIControlState) =
        (void (*)(id, SEL, NSAttributedString *, UIControlState))[self methodForSelector:alias];
    if (!orig) return;
    if (title.length > 0 && title.length <= 120) {
        orig(self, alias, ZLCNTranslateAttributed(title), state);
    } else {
        orig(self, alias, title, state);
    }
}

static id ZLCNStringLocalized(NSString *self, SEL cmd) {
    SEL alias = sel_registerName("zlc_orig_string_zlc_localized");
    id (*orig)(id, SEL) = (id (*)(id, SEL))[self methodForSelector:alias];
    NSString *result = orig ? orig(self, alias) : self;
    return ZLCNTranslate(result);
}

static void ZLCNInstallUIKit(void) {
    ZLCNSwizzle(NSBundle.class, @selector(localizedStringForKey:value:table:), (IMP)ZLCNBundle, sel_registerName("zlc_orig_bundle_localizedStringForKey:value:table:"));
    ZLCNSwizzle(NSString.class, sel_registerName("zlc_localized"), (IMP)ZLCNStringLocalized, sel_registerName("zlc_orig_string_zlc_localized"));
    ZLCNSwizzle(UILabel.class, @selector(setText:), (IMP)ZLCNLabel, sel_registerName("zlc_orig_label_setText:"));
    ZLCNSwizzle(UILabel.class, @selector(setAttributedText:), (IMP)ZLCNLabelAttr, sel_registerName("zlc_orig_label_setAttributedText:"));
    ZLCNSwizzle(UIButton.class, @selector(setTitle:forState:), (IMP)ZLCNButton, sel_registerName("zlc_orig_button_setTitle:forState:"));
    ZLCNSwizzle(UIButton.class, @selector(setAttributedTitle:forState:), (IMP)ZLCNButtonAttr, sel_registerName("zlc_orig_button_setAttributedTitle:forState:"));
    ZLCNSwizzle(UIBarButtonItem.class, @selector(setTitle:), (IMP)ZLCNBar, sel_registerName("zlc_orig_bar_setTitle:"));
    ZLCNSwizzle(UINavigationItem.class, @selector(setTitle:), (IMP)ZLCNNav, sel_registerName("zlc_orig_nav_setTitle:"));
    ZLCNSwizzle(UITabBarItem.class, @selector(setTitle:), (IMP)ZLCNTab, sel_registerName("zlc_orig_tab_setTitle:"));
    ZLCNSwizzle(UISearchBar.class, @selector(setPlaceholder:), (IMP)ZLCNSearch, sel_registerName("zlc_orig_search_setPlaceholder:"));
    ZLCNSwizzle(UITextField.class, @selector(setPlaceholder:), (IMP)ZLCNField, sel_registerName("zlc_orig_field_setPlaceholder:"));
}

#pragma mark - Init

__attribute__((constructor))
static void ZLCNInit(void) {
    @autoreleasepool {
        BOOL supported = ZLCNIsSupportedZaloVersion();
        if (!supported) {
            NSLog(@"[ZolaCN] version %@ is outside the compatibility list; continuing module initialization for runtime-compatible features",
                  ZLCNCurrentZaloVersion());
        }

        NSLog(@"[ZolaCN] constructor entered (Zalo %@)",
              ZLCNCurrentZaloVersion());

        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        if (![d objectForKey:ZLCNLanguageKey]) {
            [d setObject:@"vi" forKey:ZLCNLanguageKey];
        }
        if (![d objectForKey:@"ZolaAntiRecallEnabled"]) {
            [d setBool:YES forKey:@"ZolaAntiRecallEnabled"];
        }
        if (![d objectForKey:@"ZolaAntiRecallShowMyRecall"]) {
            [d setBool:YES forKey:@"ZolaAntiRecallShowMyRecall"];
        }

        ZLCNLoadTranslations();
        ZLCNInstallUIKit();
        ZARInstall();
        ZARInstallSettings();
        ZVInstall();
        ZMEInstall();
        ZAIRInstall();
        ZFGInstall();
        ZCRInstall();
        ZSGInstall();

        NSLog(@"[ZolaCN] initialization complete (%lu translations), language=%@",
              (unsigned long)ZLCNTranslations.count,
              ZLCNLanguage());
    }
}
