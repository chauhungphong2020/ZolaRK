// ZolaFakeGPS — spoof the location Zalo receives from CoreLocation.
//
// Pure Objective-C runtime (no Substrate/ElleKit), same style as the other
// ZolaRK modules. Hooks:
//   -[CLLocationManager location]
//   -[CLLocationManager setDelegate:]  -> lazily hooks the delegate's class:
//       locationManager:didUpdateLocations:
//       locationManager:didUpdateToLocation:fromLocation:   (legacy)
//
// Only affects what the Zalo process sees. Server-side signals (IP address,
// Wi-Fi/cell positioning done by Zalo's backend) are not touched.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <MapKit/MapKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "ZolaFakeGPS.h"

static NSString * const ZFGEnabledKey   = @"ZolaFakeGPSEnabled";
static NSString * const ZFGLatKey       = @"ZolaFakeGPSLatitude";
static NSString * const ZFGLonKey       = @"ZolaFakeGPSLongitude";
static NSString * const ZFGJitterKey    = @"ZolaFakeGPSJitter";
static NSString * const ZFGLanguageKey  = @"ZolaAntiRecallInterfaceLanguage";

#pragma mark - Preferences

static NSString *ZFGText(NSString *zh, NSString *vi, NSString *en) {
    NSString *lang = [[NSUserDefaults standardUserDefaults] stringForKey:ZFGLanguageKey];
    if ([lang isEqualToString:@"zh"]) return zh;
    if ([lang isEqualToString:@"en"]) return en;
    return vi;
}

BOOL ZFGIsEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:ZFGEnabledKey];
}

void ZFGSetEnabled(BOOL enabled) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:enabled forKey:ZFGEnabledKey];
    [d synchronize];
}

static BOOL ZFGJitterEnabled(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d boolForKey:ZFGJitterKey];   // default OFF: exact coordinate
}

static BOOL ZFGValidCoordinate(double lat, double lon) {
    return lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0 &&
           !(lat == 0.0 && lon == 0.0);
}

static BOOL ZFGGetCoordinate(double *lat, double *lon) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d objectForKey:ZFGLatKey] || ![d objectForKey:ZFGLonKey]) return NO;
    double la = [d doubleForKey:ZFGLatKey];
    double lo = [d doubleForKey:ZFGLonKey];
    if (!ZFGValidCoordinate(la, lo)) return NO;
    if (lat) *lat = la;
    if (lon) *lon = lo;
    return YES;
}

static void ZFGSetCoordinate(double lat, double lon) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setDouble:lat forKey:ZFGLatKey];
    [d setDouble:lon forKey:ZFGLonKey];
    [d synchronize];
}

#pragma mark - Location synthesis

// Builds the fake CLLocation based on the real one (keeps altitude/course/speed
// shape) but at the configured coordinate. Returns the original when spoofing
// is off or no valid coordinate is configured.
static CLLocation *ZFGFakeLocation(CLLocation *real) {
    if (!ZFGIsEnabled()) return real;
    double lat = 0, lon = 0;
    if (!ZFGGetCoordinate(&lat, &lon)) return real;

    if (ZFGJitterEnabled()) {
        // ~±3 m so the position does not look frozen to the pixel.
        double dLat = ((double)arc4random_uniform(2001) - 1000.0) / 1000.0 * 0.000027;
        double dLon = ((double)arc4random_uniform(2001) - 1000.0) / 1000.0 * 0.000027;
        lat += dLat;
        lon += dLon;
    }

    CLLocationCoordinate2D coord = CLLocationCoordinate2DMake(lat, lon);
    double alt = real ? real.altitude : 5.0;
    double hAcc = 5.0 + (double)arc4random_uniform(60) / 10.0;   // 5.0–11.0 m
    double vAcc = 4.0 + (double)arc4random_uniform(40) / 10.0;
    return [[CLLocation alloc] initWithCoordinate:coord
                                         altitude:alt
                               horizontalAccuracy:hAcc
                                 verticalAccuracy:vAcc
                                           course:-1.0
                                            speed:-1.0
                                        timestamp:[NSDate date]];
}

static NSArray *ZFGFakeLocations(NSArray *locations) {
    if (!ZFGIsEnabled()) return locations;
    CLLocation *last = [locations isKindOfClass:[NSArray class]] ? locations.lastObject : nil;
    CLLocation *fake = ZFGFakeLocation(last);
    if (!fake || fake == last) return locations;
    return @[fake];
}

#pragma mark - Swizzling helpers

// Finds the class in c's hierarchy that really owns `sel` (instance method).
static Class ZFGOwnerOfMethod(Class c, SEL sel) {
    for (Class cur = c; cur; cur = class_getSuperclass(cur)) {
        unsigned int n = 0;
        Method *list = class_copyMethodList(cur, &n);
        BOOL found = NO;
        for (unsigned int i = 0; i < n; i++) {
            if (method_getName(list[i]) == sel) { found = YES; break; }
        }
        free(list);
        if (found) return cur;
    }
    return Nil;
}

// Replaces sel on its owning class and keeps the original reachable as `alias`.
// Returns YES when newly installed.
static BOOL ZFGSwizzle(Class c, SEL sel, IMP replacement, SEL alias) {
    Class owner = ZFGOwnerOfMethod(c, sel);
    if (!owner) return NO;
    Method m = class_getInstanceMethod(owner, sel);
    if (!m) return NO;
    // class_addMethod fails when `alias` already exists on owner => already hooked.
    if (!class_addMethod(owner, alias, method_getImplementation(m), method_getTypeEncoding(m))) {
        return NO;
    }
    method_setImplementation(m, replacement);
    return YES;
}

#pragma mark - Delegate callbacks

static SEL ZFGAliasUpdateLocations(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zfg_orig_locationManager:didUpdateLocations:"); });
    return s;
}

static SEL ZFGAliasUpdateToLocation(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zfg_orig_locationManager:didUpdateToLocation:fromLocation:"); });
    return s;
}

static void ZFGHookDidUpdateLocations(id self, SEL _cmd, CLLocationManager *manager, NSArray *locations) {
    SEL alias = ZFGAliasUpdateLocations();
    void (*orig)(id, SEL, id, id) = (void (*)(id, SEL, id, id))[self methodForSelector:alias];
    if (!orig) return;
    orig(self, alias, manager, ZFGFakeLocations(locations));
}

static void ZFGHookDidUpdateToLocation(id self, SEL _cmd, CLLocationManager *manager,
                                       CLLocation *newLocation, CLLocation *oldLocation) {
    SEL alias = ZFGAliasUpdateToLocation();
    void (*orig)(id, SEL, id, id, id) = (void (*)(id, SEL, id, id, id))[self methodForSelector:alias];
    if (!orig) return;
    orig(self, alias, manager, ZFGFakeLocation(newLocation), oldLocation);
}

static void ZFGHookDelegateClass(Class cls) {
    if (!cls) return;
    SEL s1 = @selector(locationManager:didUpdateLocations:);
    SEL s2 = @selector(locationManager:didUpdateToLocation:fromLocation:);
    if (ZFGSwizzle(cls, s1, (IMP)ZFGHookDidUpdateLocations, ZFGAliasUpdateLocations())) {
        NSLog(@"[ZolaRK][FakeGPS] hooked didUpdateLocations on %@", NSStringFromClass(cls));
    }
    if (ZFGSwizzle(cls, s2, (IMP)ZFGHookDidUpdateToLocation, ZFGAliasUpdateToLocation())) {
        NSLog(@"[ZolaRK][FakeGPS] hooked didUpdateToLocation on %@", NSStringFromClass(cls));
    }
}

#pragma mark - CLLocationManager hooks

static SEL ZFGAliasLocation(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zfg_orig_location"); });
    return s;
}

static SEL ZFGAliasSetDelegate(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zfg_orig_setDelegate:"); });
    return s;
}

static CLLocation *ZFGHookLocation(CLLocationManager *self, SEL _cmd) {
    SEL alias = ZFGAliasLocation();
    CLLocation *(*orig)(id, SEL) = (CLLocation *(*)(id, SEL))[self methodForSelector:alias];
    CLLocation *real = orig ? orig(self, alias) : nil;
    return ZFGFakeLocation(real);
}

static void ZFGHookSetDelegate(CLLocationManager *self, SEL _cmd, id delegate) {
    SEL alias = ZFGAliasSetDelegate();
    void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))[self methodForSelector:alias];
    if (delegate) ZFGHookDelegateClass(object_getClass(delegate));
    if (orig) orig(self, alias, delegate);
}

void ZFGInstall(void) {
    Class mgr = [CLLocationManager class];
    ZFGSwizzle(mgr, @selector(location), (IMP)ZFGHookLocation, ZFGAliasLocation());
    ZFGSwizzle(mgr, @selector(setDelegate:), (IMP)ZFGHookSetDelegate, ZFGAliasSetDelegate());
    NSLog(@"[ZolaRK][FakeGPS] installed (enabled=%d)", ZFGIsEnabled());
}

#pragma mark - Map picker

@interface ZFGMapPickerViewController : UIViewController <MKMapViewDelegate, UISearchBarDelegate>
@end

@implementation ZFGMapPickerViewController {
    MKMapView *_map;
    UIView *_pin;
    UILabel *_coordLabel;
    UISearchBar *_search;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZFGText(@"在地图上选择", @"Chọn trên bản đồ", @"Pick on Map");
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    double lat = 21.0285, lon = 105.8542;   // Hà Nội by default
    ZFGGetCoordinate(&lat, &lon);

    _map = [[MKMapView alloc] initWithFrame:self.view.bounds];
    _map.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _map.delegate = self;
    _map.showsCompass = YES;
    _map.pointOfInterestFilter = nil;
    [_map setRegion:MKCoordinateRegionMakeWithDistance(CLLocationCoordinate2DMake(lat, lon), 1500, 1500) animated:NO];
    [self.view addSubview:_map];

    // Crosshair whose centre is exactly the chosen coordinate (a pin icon has padding and drifts).
    _pin = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 36)];
    _pin.userInteractionEnabled = NO;
    _pin.layer.cornerRadius = 18;
    _pin.layer.borderWidth = 2.5;
    _pin.layer.borderColor = [UIColor systemRedColor].CGColor;
    _pin.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.12];
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(15, 15, 6, 6)];
    dot.layer.cornerRadius = 3;
    dot.backgroundColor = [UIColor systemRedColor];
    [_pin addSubview:dot];
    [self.view addSubview:_pin];

    _search = [UISearchBar new];
    _search.delegate = self;
    _search.searchBarStyle = UISearchBarStyleMinimal;
    _search.placeholder = ZFGText(@"搜索地点或地址", @"Tìm địa điểm hoặc địa chỉ", @"Search place or address");
    _search.returnKeyType = UIReturnKeySearch;
    self.navigationItem.titleView = _search;

    // Bottom panel
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:
                                 [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.layer.cornerRadius = 16;
    panel.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    panel.clipsToBounds = YES;
    [self.view addSubview:panel];

    _coordLabel = [UILabel new];
    _coordLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _coordLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    _coordLabel.textAlignment = NSTextAlignmentCenter;
    [panel.contentView addSubview:_coordLabel];

    UIButtonConfiguration *bc = [UIButtonConfiguration filledButtonConfiguration];
    bc.title = ZFGText(@"使用此位置", @"Dùng vị trí này", @"Use this location");
    bc.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    UIButton *confirm = [UIButton buttonWithConfiguration:bc primaryAction:nil];
    confirm.translatesAutoresizingMaskIntoConstraints = NO;
    [confirm addTarget:self action:@selector(confirmTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel.contentView addSubview:confirm];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [panel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [panel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [panel.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_coordLabel.topAnchor constraintEqualToAnchor:panel.contentView.topAnchor constant:14],
        [_coordLabel.leadingAnchor constraintEqualToAnchor:panel.contentView.leadingAnchor constant:16],
        [_coordLabel.trailingAnchor constraintEqualToAnchor:panel.contentView.trailingAnchor constant:-16],
        [confirm.topAnchor constraintEqualToAnchor:_coordLabel.bottomAnchor constant:12],
        [confirm.leadingAnchor constraintEqualToAnchor:panel.contentView.leadingAnchor constant:16],
        [confirm.trailingAnchor constraintEqualToAnchor:panel.contentView.trailingAnchor constant:-16],
        [confirm.heightAnchor constraintEqualToConstant:50],
        [confirm.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
    ]];
    [self updateLabel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _pin.center = [self.view convertPoint:[self mapMidPoint] fromView:_map];
}

- (CGPoint)mapMidPoint {
    return CGPointMake(CGRectGetMidX(_map.bounds), CGRectGetMidY(_map.bounds));
}

- (CLLocationCoordinate2D)selectedCoordinate {
    return [_map convertPoint:[self mapMidPoint] toCoordinateFromView:_map];
}

- (void)updateLabel {
    CLLocationCoordinate2D c = [self selectedCoordinate];
    _coordLabel.text = [NSString stringWithFormat:@"%.6f, %.6f", c.latitude, c.longitude];
}

- (void)mapViewDidChangeVisibleRegion:(MKMapView *)mapView { [self updateLabel]; }
- (void)mapView:(MKMapView *)mapView regionDidChangeAnimated:(BOOL)animated { [self updateLabel]; }

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    NSString *q = [searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return;

    // Allow pasting "lat, lon" straight into the search box.
    NSArray *parts = [q componentsSeparatedByString:@","];
    if (parts.count == 2) {
        double la = [parts[0] doubleValue], lo = [parts[1] doubleValue];
        if (ZFGValidCoordinate(la, lo)) {
            [_map setRegion:MKCoordinateRegionMakeWithDistance(CLLocationCoordinate2DMake(la, lo), 800, 800) animated:YES];
            return;
        }
    }

    MKLocalSearchRequest *req = [MKLocalSearchRequest new];
    req.naturalLanguageQuery = q;
    req.region = _map.region;
    MKLocalSearch *s = [[MKLocalSearch alloc] initWithRequest:req];
    __weak typeof(self) weakSelf = self;
    [s startWithCompletionHandler:^(MKLocalSearchResponse *resp, NSError *err) {
        ZFGMapPickerViewController *me = weakSelf;
        if (!me) return;
        MKMapItem *item = resp.mapItems.firstObject;
        if (item) {
            [me->_map setRegion:MKCoordinateRegionMakeWithDistance(item.placemark.coordinate, 1500, 1500) animated:YES];
        } else {
            UIAlertController *a = [UIAlertController alertControllerWithTitle:
                ZFGText(@"未找到地点", @"Không tìm thấy địa điểm", @"No results")
                message:nil preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [me presentViewController:a animated:YES completion:nil];
        }
    }];
}

- (void)confirmTapped {
    CLLocationCoordinate2D c = [self selectedCoordinate];
    if (!ZFGValidCoordinate(c.latitude, c.longitude)) return;
    ZFGSetCoordinate(c.latitude, c.longitude);
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - Settings UI

typedef struct { const char *zh; const char *vi; const char *en; double lat; double lon; } ZFGPreset;

static const ZFGPreset ZFGPresets[] = {
    { "河内",   "Hà Nội",       "Hanoi",        21.0285, 105.8542 },
    { "胡志明市", "TP. Hồ Chí Minh", "Ho Chi Minh City", 10.7769, 106.7009 },
    { "岘港",   "Đà Nẵng",      "Da Nang",      16.0544, 108.2022 },
    { "顺化",   "Huế",          "Hue",          16.4637, 107.5909 },
    { "海防",   "Hải Phòng",    "Hai Phong",    20.8449, 106.6881 },
    { "芹苴",   "Cần Thơ",      "Can Tho",      10.0452, 105.7469 },
    { "芽庄",   "Nha Trang",    "Nha Trang",    12.2388, 109.1967 },
    { "大叻",   "Đà Lạt",       "Da Lat",       11.9404, 108.4583 },
};
static const NSUInteger ZFGPresetCount = sizeof(ZFGPresets) / sizeof(ZFGPresets[0]);

static NSString *ZFGPresetName(const ZFGPreset *p) {
    return ZFGText([NSString stringWithUTF8String:p->zh],
                   [NSString stringWithUTF8String:p->vi],
                   [NSString stringWithUTF8String:p->en]);
}

@interface ZFGSettingsViewController : UITableViewController <UITextFieldDelegate>
@end

@implementation ZFGSettingsViewController {
    UITextField *_latField;
    UITextField *_lonField;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZFGText(@"虚拟定位", @"Vị trí giả (Fake GPS)", @"Fake GPS");
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZFGText(@"完成", @"Xong", @"Done")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(done)];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tap.cancelsTouchesInView = NO;
    [self.tableView addGestureRecognizer:tap];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];   // pick up coordinates chosen on the map
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self commitFields];
}

- (void)done {
    [self commitFields];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)dismissKeyboard { [self.view endEditing:YES]; }

- (NSString *)formatted:(double)v { return [NSString stringWithFormat:@"%.6f", v]; }

// Parses both fields; stores them only when they form a valid coordinate.
- (BOOL)commitFields {
    NSString *latStr = [_latField.text stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSString *lonStr = [_lonField.text stringByReplacingOccurrencesOfString:@"," withString:@"."];
    if (!latStr.length && !lonStr.length) return NO;
    double lat = latStr.doubleValue, lon = lonStr.doubleValue;
    if (!ZFGValidCoordinate(lat, lon)) return NO;
    ZFGSetCoordinate(lat, lon);
    return YES;
}

- (void)alertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;                 // switch, jitter
    if (section == 1) return 4;                 // map, lat, lon, paste
    return (NSInteger)ZFGPresetCount;           // presets
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return ZFGText(@"虚拟定位", @"Fake GPS", @"Fake GPS");
    if (section == 1) return ZFGText(@"坐标", @"Tọa độ", @"Coordinates");
    return ZFGText(@"常用地点", @"Địa điểm có sẵn", @"Presets");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return ZFGText(@"仅对 Zalo 生效。若正在定位界面，请退出后重新进入以应用新坐标。",
                       @"Chỉ áp dụng trong Zalo. Nếu đang ở màn hình vị trí, hãy thoát ra vào lại để áp dụng tọa độ mới.",
                       @"Applies inside Zalo only. If you are on a location screen, leave and re-enter it to pick up the new coordinates.");
    }
    if (section == 1) {
        return ZFGText(@"可从谷歌地图复制「纬度, 经度」后点击粘贴。",
                       @"Có thể copy \"vĩ độ, kinh độ\" từ Google Maps rồi bấm Dán.",
                       @"Copy \"latitude, longitude\" from Google Maps and tap Paste.");
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) {
        UISwitch *sw = [UISwitch new];
        if (indexPath.row == 0) {
            cell.textLabel.text = ZFGText(@"开启虚拟定位", @"Bật Fake GPS", @"Enable Fake GPS");
            sw.on = ZFGIsEnabled();
            [sw addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];
        } else {
            cell.textLabel.text = ZFGText(@"轻微随机漂移 (±3 米)", @"Nhiễu nhẹ (±3 m)", @"Slight jitter (±3 m)");
            sw.on = ZFGJitterEnabled();
            [sw addTarget:self action:@selector(jitterChanged:) forControlEvents:UIControlEventValueChanged];
        }
        cell.accessoryView = sw;
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = ZFGText(@"在地图上选择", @"Chọn trên bản đồ", @"Pick on Map");
            cell.imageView.image = [UIImage systemImageNamed:@"map.fill"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else if (indexPath.row == 3) {
            cell.textLabel.text = ZFGText(@"从剪贴板粘贴", @"Dán từ clipboard", @"Paste from clipboard");
            cell.textLabel.textColor = self.view.tintColor;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        } else {
            BOOL isLat = (indexPath.row == 1);
            cell.textLabel.text = isLat ? ZFGText(@"纬度", @"Vĩ độ (lat)", @"Latitude")
                                        : ZFGText(@"经度", @"Kinh độ (lon)", @"Longitude");
            UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 170, 32)];
            tf.textAlignment = NSTextAlignmentRight;
            tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            tf.returnKeyType = UIReturnKeyDone;
            tf.placeholder = isLat ? @"21.028500" : @"105.854200";
            tf.delegate = self;
            double lat = 0, lon = 0;
            if (ZFGGetCoordinate(&lat, &lon)) tf.text = [self formatted:isLat ? lat : lon];
            cell.accessoryView = tf;
            if (isLat) _latField = tf; else _lonField = tf;
        }
    } else {
        const ZFGPreset *p = &ZFGPresets[indexPath.row];
        cell.textLabel.text = ZFGPresetName(p);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%.4f, %.4f", p->lat, p->lon];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self.view endEditing:YES];

    if (indexPath.section == 1 && indexPath.row == 0) {
        [self commitFields];
        [self.navigationController pushViewController:[ZFGMapPickerViewController new] animated:YES];
    } else if (indexPath.section == 1 && indexPath.row == 3) {
        NSString *clip = [UIPasteboard generalPasteboard].string;
        NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@", ;\n\t"];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *s in [clip componentsSeparatedByCharactersInSet:sep]) {
            if (s.length) [parts addObject:s];
        }
        if (parts.count >= 2 && ZFGValidCoordinate(parts[0].doubleValue, parts[1].doubleValue)) {
            ZFGSetCoordinate(parts[0].doubleValue, parts[1].doubleValue);
            [self.tableView reloadData];
        } else {
            [self alertTitle:ZFGText(@"无效坐标", @"Tọa độ không hợp lệ", @"Invalid coordinates")
                     message:ZFGText(@"剪贴板内容格式应为「纬度, 经度」。",
                                     @"Nội dung clipboard cần có dạng \"vĩ độ, kinh độ\".",
                                     @"Clipboard should look like \"latitude, longitude\".")];
        }
    } else if (indexPath.section == 2) {
        const ZFGPreset *p = &ZFGPresets[indexPath.row];
        ZFGSetCoordinate(p->lat, p->lon);
        [self.tableView reloadData];
    }
}

#pragma mark Controls

- (void)enabledChanged:(UISwitch *)sender {
    [self commitFields];
    if (sender.isOn) {
        double lat, lon;
        if (!ZFGGetCoordinate(&lat, &lon)) {
            sender.on = NO;
            [self alertTitle:ZFGText(@"请先设置坐标", @"Chưa có tọa độ", @"No coordinates set")
                     message:ZFGText(@"请输入经纬度或选择一个常用地点。",
                                     @"Hãy nhập vĩ độ/kinh độ hoặc chọn một địa điểm có sẵn.",
                                     @"Enter latitude/longitude or pick a preset.")];
            return;
        }
    }
    ZFGSetEnabled(sender.isOn);
}

- (void)jitterChanged:(UISwitch *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:sender.isOn forKey:ZFGJitterKey];
    [d synchronize];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    [self commitFields];
}

@end

void ZFGOpenSettings(UIViewController *presentingViewController) {
    if (!presentingViewController) return;
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:[ZFGSettingsViewController new]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [presentingViewController presentViewController:nav animated:YES completion:nil];
}
