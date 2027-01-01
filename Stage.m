#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <notify.h>
#import <CallKit/CallKit.h>
#import <AudioToolbox/AudioToolbox.h>

// Private SpringBoard / FrontBoard / RunningBoard interfaces used here
@interface HSMSettings : NSObject
- (CGRect)frame;
- (void)setFrame:(CGRect)frame;
- (NSInteger)interfaceOrientation;
- (void)setInterfaceOrientation:(NSInteger)orientation;
- (void)setForeground:(BOOL)foreground;
- (BOOL)isForeground;
@end
@interface HSMPresenter : NSObject
- (UIView *)presentationView;
- (void)activate;
- (void)invalidate;
@end
@interface HSMPresentationManager : NSObject
- (HSMPresenter *)createPresenterWithIdentifier:(NSString *)identifier;
@end
@interface HSMLayerHost : UIView
- (instancetype)initWithSceneLayer:(id)layer;
- (instancetype)initWithKeyboardLayer:(id)layer owningScene:(id)scene;
@end
@interface FBScene : NSObject
- (NSString *)identifier;
- (HSMSettings *)settings;
- (void)updateSettingsWithBlock:(void (^)(HSMSettings *settings))block;
- (HSMPresentationManager *)uiPresentationManager;
@end
@interface FBSceneManager : NSObject
+ (instancetype)sharedInstance;
- (void)enumerateScenesWithBlock:(void (^)(FBScene *scene))block;
@end
@interface HSMProcessState : NSObject
- (int)pid;
@end
@interface SBApplication : NSObject
- (NSString *)bundleIdentifier;
- (HSMProcessState *)processState;
- (NSString *)displayName;
- (id)mainSceneHandle;
@end
@interface UIApplication (HSM)
- (SBApplication *)_accessibilityFrontMostApplication;
- (NSInteger)activeInterfaceOrientation;
- (void)_simulateHomeButtonPress;
- (BOOL)launchApplicationWithIdentifier:(NSString *)identifier suspended:(BOOL)suspended;
@end
@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)identifier;
@end
@interface UIImage (HSM)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)identifier format:(int)format scale:(CGFloat)scale;
@end
@interface RBSTarget : NSObject
+ (instancetype)targetWithPid:(int)pid;
@end
@interface RBSDomainAttribute : NSObject
+ (instancetype)attributeWithDomain:(NSString *)domain name:(NSString *)name;
@end
@interface RBSAssertion : NSObject
- (instancetype)initWithExplanation:(NSString *)explanation target:(RBSTarget *)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (void)invalidate;
@end

static void HSMLog(NSString *text) {
    NSString *path = @"/var/mobile/Documents/stage.log";
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], text];
    NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!file) {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [file seekToEndOfFile];
    [file writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [file closeFile];
}

static const CGFloat HSMBar = 32.0;
static CFStringRef const HSMDomain = CFSTR("com.stageproto.prefs");

// Settings page and Control Centre toggle write these
static double HSMPref(NSString *key, double fallback) {
    CFPreferencesAppSynchronize(HSMDomain);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, HSMDomain));
    return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
}

// Same transition as the Home gesture
static void HSMGoHome(void) {
    Class workspaceClass = NSClassFromString(@"SBMainWorkspace");
    Class homeClass = NSClassFromString(@"SBHomeScreenEntity");
    id workspace = [workspaceClass respondsToSelector:@selector(sharedInstance)]
        ? ((id (*)(id, SEL))objc_msgSend)(workspaceClass, @selector(sharedInstance)) : nil;
    SEL request = NSSelectorFromString(@"requestTransitionWithOptions:builder:validator:");
    BOOL done = NO;
    if (homeClass && [workspace respondsToSelector:request]) {
        id home = [homeClass new];
        void (^builder)(id) = ^(id transition) {
            SEL modify = NSSelectorFromString(@"modifyApplicationContext:");
            if (![transition respondsToSelector:modify]) return;
            void (^change)(id) = ^(id context) {
                SEL activate = NSSelectorFromString(@"setActivatingEntity:");
                if ([context respondsToSelector:activate]) ((void (*)(id, SEL, id))objc_msgSend)(context, activate, home);
            };
            ((void (*)(id, SEL, id))objc_msgSend)(transition, modify, change);
        };
        BOOL (^validator)(id) = ^BOOL(id transition) { return YES; };
        done = ((BOOL (*)(id, SEL, NSUInteger, id, id))objc_msgSend)(workspace, request, 0, builder, validator);
    }
    HSMLog([NSString stringWithFormat:@"home transition ok=%d", done]);
    if (!done && [[UIApplication sharedApplication] respondsToSelector:@selector(_simulateHomeButtonPress)]) {
        [[UIApplication sharedApplication] _simulateHomeButtonPress];
    }
}

// Touches outside our views fall through to SpringBoard
@interface HSMWindow : UIWindow
@end
@implementation HSMWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self || hit == self.rootViewController.view) ? nil : hit;
}
@end

// Full-screen keyboard holder: only the lower part takes touches, so windows above it stay usable
@interface HSMKeyboardView : UIView
@end
@implementation HSMKeyboardView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return self.subviews.count > 0 && point.y > self.bounds.size.height * 0.45;
}
@end

static NSArray *HSMLayers(FBScene *scene, id *manager) {
    id layerManager = nil;
    id raw = nil;
    @try {
        layerManager = [(NSObject *)scene valueForKey:@"layerManager"];
        raw = [layerManager valueForKey:@"layers"];
    } @catch (NSException *e) { HSMLog(e.reason ?: @"layer error"); }
    if (manager) *manager = layerManager;
    if ([raw isKindOfClass:[NSArray class]]) return raw;
    if ([raw isKindOfClass:[NSSet class]]) return [(NSSet *)raw allObjects];
    if ([raw isKindOfClass:[NSOrderedSet class]]) return [(NSOrderedSet *)raw array];
    return @[];
}

static NSString *HSMSignature(NSArray *layers) {
    NSMutableString *out = [NSMutableString string];
    for (id layer in layers) {
        NSString *d = [layer description];
        [out appendString:[d stringByReplacingOccurrencesOfString:@"FBSceneLayer: 0x[0-9a-fA-F]+" withString:@"L"
                                                          options:NSRegularExpressionSearch
                                                            range:NSMakeRange(0, d.length)]];
    }
    return out;
}

static id HSMStored(NSString *key) {
    CFPreferencesAppSynchronize(HSMDomain);
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, HSMDomain));
}

static void HSMStore(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, HSMDomain);
    CFPreferencesAppSynchronize(HSMDomain);
}

static NSDictionary *HSMAppChoices(NSString *bundleID) {
    NSDictionary *all = HSMStored(@"apps");
    return (bundleID ? all[bundleID] : nil) ?: @{};
}

static void HSMSetAppChoice(NSString *bundleID, NSString *key, id value) {
    if (!bundleID) return;
    NSMutableDictionary *all = [HSMStored(@"apps") ?: @{} mutableCopy];
    NSMutableDictionary *one = [HSMAppChoices(bundleID) mutableCopy];
    one[key] = value;
    all[bundleID] = one;
    HSMStore(@"apps", all);
}

// Frames are kept as fractions of the screen, so they survive rotation
static NSArray *HSMPack(CGRect f, CGSize s) {
    return @[@(f.origin.x / s.width), @(f.origin.y / s.height), @(f.size.width / s.width), @(f.size.height / s.height)];
}

static CGRect HSMUnpack(NSArray *a, CGSize s) {
    if (a.count != 4) return CGRectZero;
    CGFloat w = MAX(320, MIN([a[2] doubleValue] * s.width, s.width));
    CGFloat h = MAX(240, MIN([a[3] doubleValue] * s.height, s.height - 24));
    return CGRectMake([a[0] doubleValue] * s.width, MAX(0, [a[1] doubleValue] * s.height), w, h);
}

// The one spring used for every movement
static void HSMAnimate(void (^changes)(void), void (^done)(BOOL finished)) {
    [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:changes completion:done];
}

// One windowed app
@interface HSMApp : NSObject
@property (nonatomic, strong) FBScene *scene;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *content;
@property (nonatomic, strong) UIView *bar;
@property (nonatomic, strong) UIView *skin;
@property (nonatomic, strong) NSMutableArray<UIView *> *handles;
@property (nonatomic, strong) UITapGestureRecognizer *twice;
@property (nonatomic, assign) NSInteger style;
@property (nonatomic, strong) UIView *cover;
@property (nonatomic, strong) HSMKeyboardView *keyboard;
@property (nonatomic, strong) RBSAssertion *assertion;
@property (nonatomic, strong) id layerManager;
@property (nonatomic, copy) NSString *signature;
@property (nonatomic, assign) CGRect originalFrame;
@property (nonatomic, assign) CGRect sceneFrame;
@property (nonatomic, assign) CGRect startFrame;
@property (nonatomic, assign) CGRect restoreFrame;
@property (nonatomic, assign) BOOL swapAxes;
@property (nonatomic, assign) BOOL minimized;
@property (nonatomic, assign) BOOL refreshPending;
@property (nonatomic, assign) BOOL wasMinimized;
@property (nonatomic, assign) BOOL closed;
@property (nonatomic, assign) BOOL ready;
@property (nonatomic, assign) NSInteger orientation;
@property (nonatomic, copy) NSString *name;
@end

@implementation HSMApp

// The keyboard layer is drawn in the panel's portrait coordinates, so turn it to match the screen
- (void)placeKeyboard:(UIView *)host {
    id<UICoordinateSpace> panel = [UIScreen mainScreen].fixedCoordinateSpace;
    CGPoint a = [self.keyboard convertPoint:CGPointZero fromCoordinateSpace:panel];
    CGPoint b = [self.keyboard convertPoint:CGPointMake(100, 0) fromCoordinateSpace:panel];
    CGFloat angle = atan2(b.y - a.y, b.x - a.x);
    if (fabs(angle) < 0.1 && self.keyboard.bounds.size.width > self.keyboard.bounds.size.height) {
        NSInteger o = [[UIApplication sharedApplication] activeInterfaceOrientation];
        angle = (o == UIInterfaceOrientationLandscapeLeft) ? M_PI_2 : -M_PI_2;
    }
    if (self.keyboard.bounds.size.height > self.keyboard.bounds.size.width) {
        NSInteger o = [[UIApplication sharedApplication] activeInterfaceOrientation];
        angle = (o == UIInterfaceOrientationPortraitUpsideDown) ? M_PI : 0;
    }
    if (HSMPref(@"flipKeyboard", 0) > 0) angle += M_PI;
    CGRect fixed = panel.bounds;
    host.bounds = CGRectMake(0, 0, MIN(fixed.size.width, fixed.size.height), MAX(fixed.size.width, fixed.size.height));
    host.center = CGPointMake(CGRectGetMidX(self.keyboard.bounds), CGRectGetMidY(self.keyboard.bounds));
    host.transform = CGAffineTransformMakeRotation(angle);
    HSMLog([NSString stringWithFormat:@"keyboard angle %.2f", angle]);
}

// Window layers go into the card, keyboard layers go onto the full screen
- (void)rebuild {
    if (self.closed) return;
    id manager = nil;
    NSArray *layers = HSMLayers(self.scene, &manager);
    if (manager && !self.layerManager) {
        self.layerManager = manager;
        [manager addObserver:self forKeyPath:@"layers" options:0 context:NULL];
    }
    NSString *signature = HSMSignature(layers);
    if ([signature isEqualToString:self.signature]) return;
    self.signature = signature;

    NSArray *stale = [self.content.subviews arrayByAddingObjectsFromArray:self.keyboard.subviews];
    for (id layer in layers) {
        BOOL isKeyboard = [[layer description] containsString:@"type: keyboard"];
        Class cls = NSClassFromString(isKeyboard ? @"_UIKeyboardLayerHostView" : @"_UIContextLayerHostView");
        HSMLayerHost *host = nil;
        @try {
            if (isKeyboard && [cls instancesRespondToSelector:@selector(initWithKeyboardLayer:owningScene:)]) {
                host = [[cls alloc] initWithKeyboardLayer:layer owningScene:self.scene];
            } else if ([cls instancesRespondToSelector:@selector(initWithSceneLayer:)]) {
                host = [[cls alloc] initWithSceneLayer:layer];
            }
        } @catch (NSException *e) { HSMLog(e.reason ?: @"host error"); }
        HSMLog([NSString stringWithFormat:@"layer %@ host=%@", [layer description], NSStringFromClass([host class])]);
        if (!host) continue;
        UIView *parent = isKeyboard ? (UIView *)self.keyboard : self.content;
        [parent addSubview:host];
        if (isKeyboard) {
            [self placeKeyboard:host];
        } else {
            host.frame = parent.bounds;
            host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        }
    }
    [stale makeObjectsPerformSelector:@selector(removeFromSuperview)];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.refreshPending) return;
        self.refreshPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.refreshPending = NO;
            [self rebuild];
        });
    });
}

- (void)pushSettings {
    CGRect frame = self.sceneFrame;
    NSInteger orientation = self.orientation;
    [self.scene updateSettingsWithBlock:^(HSMSettings *settings) {
        [settings setInterfaceOrientation:orientation];
        [settings setForeground:YES];
        [settings setFrame:frame];
    }];
}

// Gives the app a new real size, so that it lays itself out again
- (void)applySize {
    CGSize size = self.content.bounds.size;
    self.sceneFrame = CGRectMake(0, 0, self.swapAxes ? size.height : size.width, self.swapAxes ? size.width : size.height);
    [self pushSettings];
    if ([HSMAppChoices(self.bundleID)[@"remember"] boolValue] && self.card.superview
        && CGAffineTransformIsIdentity(self.card.transform)) {
        HSMSetAppChoice(self.bundleID, @"frame", HSMPack(self.card.frame, self.card.superview.bounds.size));
    }
    for (UIView *view in self.content.subviews) {
        view.transform = CGAffineTransformIdentity;
        view.frame = self.content.bounds;
    }
}

- (void)closeInBackground:(BOOL)background {
    self.closed = YES;
    [self.layerManager removeObserver:self forKeyPath:@"layers"];
    self.layerManager = nil;
    FBScene *scene = self.scene;
    RBSAssertion *assertion = self.assertion;
    UIView *card = self.card;
    CGRect frame = self.originalFrame;
    card.userInteractionEnabled = NO;
    [self.keyboard removeFromSuperview];
    HSMAnimate(^{
        card.alpha = 0;
        card.transform = CGAffineTransformScale(card.transform, 0.85, 0.85);
    }, ^(BOOL finished) {
        [scene updateSettingsWithBlock:^(HSMSettings *settings) {
            [settings setFrame:frame];
            if (background) [settings setForeground:NO];
        }];
        [assertion invalidate];
        [card removeFromSuperview];
    });
}

@end

@interface HSMController : NSObject <UIScrollViewDelegate, UIDropInteractionDelegate, UIDragInteractionDelegate>
@property (nonatomic, strong) HSMWindow *window;
@property (nonatomic, strong) NSMutableArray<HSMApp *> *apps;
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) UIView *tab;
@property (nonatomic, strong) UIView *edge;
@property (nonatomic, strong) UIScrollView *strip;
@property (nonatomic, assign) BOOL thumbnailsHidden;
@property (nonatomic, copy) NSString *lastFront;
@property (nonatomic, copy) NSString *pendingFront;
@property (nonatomic, assign) CFAbsoluteTime busyUntil;
@property (nonatomic, weak) HSMApp *active;
@property (nonatomic, copy) NSString *launching;
@property (nonatomic, strong) UIView *corner;
@property (nonatomic, strong) UIView *outline;
@property (nonatomic, strong) UIView *topStrip;
@property (nonatomic, strong) UIView *menu;
@property (nonatomic, strong) UIView *tiles;
@property (nonatomic, strong) UIView *island;
@property (nonatomic, assign) BOOL islandOpen;
@property (nonatomic, copy) NSString *nowPlaying;
@property (nonatomic, strong) UIView *bottomStrip;
@property (nonatomic, strong) UIView *expose;
@property (nonatomic, strong) NSMutableArray *clips;
@property (nonatomic, strong) CXCallObserver *calls;
@property (nonatomic, strong) NSDate *callStart;
@property (nonatomic, strong) NSDate *timerEnd;
@property (nonatomic, copy) NSString *lastLive;
@property (nonatomic, assign) NSInteger lastOrientation;
@property (nonatomic, strong) UIScrollView *sidebar;
@property (nonatomic, strong) NSMutableArray<NSString *> *recents;
@property (nonatomic, assign) BOOL editingRecents;
@property (nonatomic, copy) NSString *seenFront;
@property (nonatomic, assign) BOOL locked;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *queue;
- (void)handleKey:(UIKeyCommand *)command;
- (void)minimizeAll;
- (BOOL)interceptLaunch:(NSString *)bundleID;
@end

@implementation HSMController

+ (instancetype)shared {
    static HSMController *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [HSMController new]; });
    return shared;
}

- (void)install {
    self.apps = [NSMutableArray array];
    self.window = [[HSMWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] && ((UIWindowScene *)scene).screen == [UIScreen mainScreen]) {
            self.window.windowScene = (UIWindowScene *)scene;
            break;
        }
    }
    self.window.windowLevel = UIWindowLevelStatusBar + 400.0;
    self.window.rootViewController = [UIViewController new];
    self.window.hidden = NO;

    UIView *root = self.window.rootViewController.view;
    CGRect screen = [UIScreen mainScreen].bounds;
    CGFloat width = MAX(screen.size.width, screen.size.height), height = MIN(screen.size.width, screen.size.height);

    self.button = [UIButton buttonWithType:UIButtonTypeSystem];
    self.button.frame = CGRectMake(width - 72, height / 2.0 - 22, 44, 44);
    self.button.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.75];
    self.button.layer.cornerRadius = 22;
    self.button.tintColor = [UIColor whiteColor];
    self.button.hidden = YES;
    [self.button setTitle:@"\u25A3" forState:UIControlStateNormal];
    [self.button addTarget:self action:@selector(openFrontApp) forControlEvents:UIControlEventTouchUpInside];

    self.tab = [[UIView alloc] initWithFrame:CGRectMake(width - 18, height / 2.0 - 40, 18, 80)];
    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(9, 16, 5, 48)];
    pill.backgroundColor = [UIColor colorWithWhite:0.6 alpha:0.8];
    pill.layer.cornerRadius = 2.5;
    [self.tab addSubview:pill];
    [self.tab addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(showButton)]];

    self.edge = [[UIView alloc] initWithFrame:CGRectMake(0, 60, 14, height - 120)];
    self.edge.hidden = YES;
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(edgeHeld:)];
    hold.minimumPressDuration = 0.3;
    hold.allowableMovement = 2000;
    [self.edge addGestureRecognizer:hold];

    [root addSubview:self.tab];
    [root addSubview:self.button];
    [root addSubview:self.edge];

    self.strip = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 24, 116, height - 24)];
    self.strip.delegate = self;
    self.strip.clipsToBounds = NO;
    self.strip.showsVerticalScrollIndicator = YES;
    self.strip.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.strip.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.strip.hidden = YES;
    [root addSubview:self.strip];

    self.corner = [[UIView alloc] initWithFrame:CGRectMake(width - 34, height - 34, 34, 34)];
    UILabel *grip = [[UILabel alloc] initWithFrame:self.corner.bounds];
    grip.text = @"\u25E2";
    grip.font = [UIFont systemFontOfSize:26];
    grip.textAlignment = NSTextAlignmentCenter;
    grip.textColor = [UIColor colorWithWhite:0.5 alpha:0.9];
    [self.corner addSubview:grip];
    [self.corner addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(cornerDrag:)]];
    self.corner.hidden = YES;
    [root addSubview:self.corner];

    self.topStrip = [[UIView alloc] initWithFrame:CGRectMake(width / 2.0 - 150, 0, 300, 16)];
    UILongPressGestureRecognizer *top = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(topHeld:)];
    top.minimumPressDuration = 0.3;
    top.allowableMovement = 2000;
    [self.topStrip addGestureRecognizer:top];
    [root addSubview:self.topStrip];
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;

    self.island = [[UIView alloc] initWithFrame:CGRectZero];
    self.island.clipsToBounds = YES;
    [self.island addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(islandTapped)]];
    [root addSubview:self.island];
    self.clips = [NSMutableArray array];
    [self.island addInteraction:[[UIDropInteraction alloc] initWithDelegate:self]];
    self.calls = [CXCallObserver new];

    self.bottomStrip = [[UIView alloc] initWithFrame:CGRectZero];
    UISwipeGestureRecognizer *up = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(showExpose)];
    up.direction = UISwipeGestureRecognizerDirectionUp;
    up.numberOfTouchesRequired = 3;
    [self.bottomStrip addGestureRecognizer:up];
    [root insertSubview:self.bottomStrip atIndex:0];
    UISwipeGestureRecognizer *home = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(minimizeAll)];
    home.direction = UISwipeGestureRecognizerDirectionUp;
    [self.bottomStrip addGestureRecognizer:home];

    self.recents = [NSMutableArray array];
    self.queue = [NSMutableArray array];
    static int lockToken;
    notify_register_dispatch("com.apple.springboard.lockstate", &lockToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        [self setScreenLocked:state != 0];
    });
    self.sidebar = [[UIScrollView alloc] initWithFrame:CGRectZero];
    self.sidebar.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.75];
    self.sidebar.layer.cornerRadius = 18;
    self.sidebar.hidden = YES;
    [root addSubview:self.sidebar];
    [self orient];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(rotated)
                                                 name:UIDeviceOrientationDidChangeNotification object:nil];
    [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

- (void)rotated {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!CGSizeEqualToSize(self.window.bounds.size, [UIScreen mainScreen].bounds.size)) [self orient];
    });
}

// SpringBoard already turns its windows, so ours only follows the screen size
- (void)orient {
    [self endExpose:nil];
    self.lastOrientation = [[UIApplication sharedApplication] activeInterfaceOrientation];
    CGRect b = [UIScreen mainScreen].bounds;
    self.window.frame = b;
    self.window.rootViewController.view.frame = self.window.bounds;
    [self layoutChrome];
    NSInteger now = [[UIApplication sharedApplication] activeInterfaceOrientation];
    for (HSMApp *item in self.apps) {
        item.orientation = now;
        item.swapAxes = UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)now);
        item.keyboard.frame = self.window.bounds;
        item.signature = nil;
        if (!item.minimized) {
            CGRect f = item.card.frame;
            f.size.width = MIN(f.size.width, b.size.width);
            f.size.height = MIN(f.size.height, b.size.height - 24);
            f.origin.x = MAX(0, MIN(f.origin.x, b.size.width - f.size.width));
            f.origin.y = MAX(24, MIN(f.origin.y, b.size.height - f.size.height));
            [self layout:item frame:f];
        }
        if (item.ready) {
            [item applySize];
            [item rebuild];
        }
    }
    [self layoutThumbnails];
    HSMLog([NSString stringWithFormat:@"screen %@ orientation %ld", NSStringFromCGRect(b), (long)now]);
}

// Everything pinned to a screen edge
- (void)layoutChrome {
    CGSize s = self.window.bounds.size;
    self.button.transform = CGAffineTransformIdentity;
    self.button.frame = CGRectMake(s.width - 136, s.height / 2.0 - 22, 44, 44);
    self.sidebar.hidden = YES;
    self.tab.frame = CGRectMake(s.width - 18, s.height / 2.0 - 40, 18, 80);
    self.edge.frame = CGRectMake(0, 60, 14, s.height - 120);
    CGRect strip = self.strip.frame;
    strip.size.height = s.height - 24;
    self.strip.frame = strip;
    self.corner.frame = CGRectMake(s.width - 34, s.height - 34, 34, 34);
    self.topStrip.frame = CGRectMake(0, 0, s.width / 2.0 - 140, 16);
    self.bottomStrip.frame = CGRectMake(60, s.height - 28, s.width - 120, 28);
    [self hideMenu];
    [self islandCollapse];
}

- (void)showButton {
    if (self.button.hidden) {
        self.button.alpha = 0;
        self.button.transform = CGAffineTransformMakeTranslation(50, 0);
    }
    self.button.hidden = NO;
    HSMAnimate(^{
        self.button.alpha = 1;
        self.button.transform = CGAffineTransformIdentity;
    }, nil);
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideButton) object:nil];
    [self performSelector:@selector(hideButton) withObject:nil afterDelay:HSMPref(@"hideDelay", 4)];
    [self showSidebar];
}

- (void)hideButton {
    [self hideSidebar];
    HSMAnimate(^{
        self.button.alpha = 0;
        self.button.transform = CGAffineTransformMakeTranslation(50, 0);
    }, ^(BOOL finished) {
        if (self.button.alpha == 0) self.button.hidden = YES;
    });
}

- (void)remember:(NSString *)bundleID {
    if (!bundleID) return;
    [self.recents removeObject:bundleID];
    [self.recents insertObject:bundleID atIndex:0];
    if (self.recents.count > 8) [self.recents removeLastObject];
}

// Open windows first, then recently used apps
- (void)showSidebar {
    NSMutableOrderedSet<NSString *> *list = [NSMutableOrderedSet orderedSet];
    for (HSMApp *item in self.apps) [list addObject:item.bundleID];
    [list addObjectsFromArray:self.recents];
    if (list.count == 0) return;
    [self.sidebar.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    CGSize s = self.window.bounds.size;
    CGFloat height = MIN(list.count * 56 + 8, s.height - 120);
    self.sidebar.frame = CGRectMake(s.width - 82, (s.height - height) / 2.0, 60, height);
    self.sidebar.contentSize = CGSizeMake(60, list.count * 56 + 8);
    for (NSUInteger i = 0; i < list.count; i++) {
        NSString *bundleID = list[i];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = CGRectMake(8, 8 + i * 56, 44, 44);
        UIImage *icon = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:2
                                                                    scale:[UIScreen mainScreen].scale];
        [button setImage:icon forState:UIControlStateNormal];
        button.accessibilityIdentifier = bundleID;
        button.alpha = [self itemFor:bundleID] ? 1.0 : 0.55;
        [button addTarget:self action:@selector(switchTapped:) forControlEvents:UIControlEventTouchUpInside];
        [button addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(recentHeld:)]];
        [self.sidebar addSubview:button];
        // Minus badge for recent apps that have no open window
        if (self.editingRecents && ![self itemFor:bundleID]) {
            UIButton *badge = [self menuButton:@"\u2212" frame:CGRectMake(36, i * 56 + 2, 22, 22)
                                        action:@selector(removeRecent:)];
            badge.backgroundColor = [UIColor systemRedColor];
            badge.layer.cornerRadius = 11;
            badge.accessibilityIdentifier = bundleID;
            [self.sidebar addSubview:badge];
        }
    }
    if (self.sidebar.hidden) self.sidebar.transform = CGAffineTransformMakeTranslation(90, 0);
    self.sidebar.hidden = NO;
    HSMAnimate(^{ self.sidebar.transform = CGAffineTransformIdentity; }, nil);
    [self raiseStrip];
}

- (void)hideSidebar {
    self.editingRecents = NO;
    if (self.sidebar.hidden) return;
    HSMAnimate(^{ self.sidebar.transform = CGAffineTransformMakeTranslation(90, 0); }, ^(BOOL finished) {
        if (self.sidebar.transform.tx > 0) self.sidebar.hidden = YES;
    });
}

- (void)keepSidebarOpen {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideButton) object:nil];
    [self performSelector:@selector(hideButton) withObject:nil afterDelay:8];
}

- (void)recentHeld:(UILongPressGestureRecognizer *)hold {
    if (hold.state != UIGestureRecognizerStateBegan) return;
    self.editingRecents = YES;
    [self keepSidebarOpen];
    [self showSidebar];
}

- (void)removeRecent:(UIButton *)sender {
    [self.recents removeObject:sender.accessibilityIdentifier];
    [self keepSidebarOpen];
    if (self.apps.count == 0 && self.recents.count == 0) [self hideButton];
    else [self showSidebar];
}

- (void)switchTapped:(UIButton *)sender {
    NSString *bundleID = sender.accessibilityIdentifier;
    // While badges are showing, a tap on an icon just leaves editing
    if (self.editingRecents) {
        self.editingRecents = NO;
        [self showSidebar];
        return;
    }
    [self hideButton];
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    if ([bundleID isEqualToString:front]) return;
    [self openBundle:bundleID goHome:(front != nil) frame:CGRectZero];
}

- (void)minimizeAll {
    [self endExpose:nil];
    [self hideMenu];
    for (HSMApp *item in self.apps) if (item.ready) [self minimize:item];
}

// Opaque, frosted or glass title bar
- (void)buildSkin:(HSMApp *)item {
    [item.skin removeFromSuperview];
    item.skin = nil;
    NSInteger texture = (NSInteger)HSMPref(@"texture", 0);
    item.card.backgroundColor = texture ? [UIColor clearColor] : [UIColor secondarySystemBackgroundColor];
    item.card.layer.borderWidth = texture == 2 ? 1.5 : 0;
    item.card.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.55].CGColor;
    if (!texture) return;
    UIBlurEffectStyle style = texture == 2 ? UIBlurEffectStyleSystemUltraThinMaterial : UIBlurEffectStyleSystemThickMaterial;
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    glass.frame = CGRectMake(0, 0, item.card.bounds.size.width, HSMBar);
    glass.userInteractionEnabled = NO;
    if (texture == 2) {
        // A bright sheen along the top edge, fading downwards
        CAGradientLayer *sheen = [CAGradientLayer layer];
        sheen.frame = CGRectMake(0, 0, 2000, HSMBar);
        sheen.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.45].CGColor,
                         (id)[UIColor colorWithWhite:1 alpha:0.05].CGColor,
                         (id)[UIColor colorWithWhite:1 alpha:0.18].CGColor];
        [glass.contentView.layer addSublayer:sheen];
        glass.clipsToBounds = YES;
    }
    item.skin = glass;
    [item.card insertSubview:glass atIndex:0];
}

- (void)openFrontApp {
    [self hideButton];
    NSString *bundleID = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    if (bundleID) [self openBundle:bundleID goHome:YES frame:CGRectZero];
}

- (SBApplication *)application:(NSString *)bundleID {
    id controller = [NSClassFromString(@"SBApplicationController") sharedInstance];
    return [controller applicationWithBundleIdentifier:bundleID];
}

- (HSMApp *)itemFor:(NSString *)bundleID {
    for (HSMApp *item in self.apps) if ([item.bundleID isEqualToString:bundleID]) return item;
    return nil;
}

- (FBScene *)sceneFor:(NSString *)bundleID {
    __block FBScene *found = nil;
    NSString *wanted = [bundleID stringByAppendingString:@"-"];
    id manager = [NSClassFromString(@"FBSceneManager") sharedInstance];
    [manager enumerateScenesWithBlock:^(FBScene *scene) {
        if (!found && [[scene identifier] containsString:wanted]) found = scene;
    }];
    return found;
}

- (void)openBundle:(NSString *)bundleID goHome:(BOOL)goHome frame:(CGRect)frame {
    [self endExpose:nil];
    HSMApp *existing = [self itemFor:bundleID];
    if (existing) {
        [self restoreItem:existing];
        [self raise:existing];
        return;
    }
    if (self.launching) return;
    [self remember:bundleID];
    self.lastFront = nil;
    self.launching = bundleID;
    self.busyUntil = CFAbsoluteTimeGetCurrent() + 6.0;
    if (goHome) HSMGoHome();
    if (![[[self application:bundleID] processState] pid]) {
        [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleID suspended:YES];
    }
    [self waitFor:bundleID frame:frame attempt:0];
}

// A cold app needs a moment before it has a process and a scene
- (void)waitFor:(NSString *)bundleID frame:(CGRect)frame attempt:(int)attempt {
    SBApplication *app = [self application:bundleID];
    int pid = [[app processState] pid];
    FBScene *scene = [self sceneFor:bundleID];
    if (scene && pid > 0 && attempt >= 3) {
        [self attach:bundleID scene:scene pid:pid frame:frame];
        return;
    }
    if (attempt >= 30) {
        HSMLog([NSString stringWithFormat:@"launch timed out %@", bundleID]);
        self.launching = nil;
        self.busyUntil = CFAbsoluteTimeGetCurrent() + 1.0;
        self.lastFront = bundleID;
        [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleID suspended:NO];
        return;
    }
    if (attempt == 3 || attempt == 10) {
        id handle = [app respondsToSelector:@selector(mainSceneHandle)] ? [app mainSceneHandle] : nil;
        for (NSString *name in @[@"_createSceneIfNeeded", @"_activateSceneIfNeeded"]) {
            SEL sel = NSSelectorFromString(name);
            if ([handle respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(handle, sel);
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self waitFor:bundleID frame:frame attempt:attempt + 1];
    });
}

- (void)attach:(NSString *)bundleID scene:(FBScene *)scene pid:(int)pid frame:(CGRect)frame {
    HSMApp *item = [HSMApp new];
    item.scene = scene;
    item.bundleID = bundleID;
    item.name = [[self application:bundleID] displayName] ?: bundleID;
    item.originalFrame = [[scene settings] frame];
    if (CGRectIsEmpty(item.originalFrame)) item.originalFrame = [UIScreen mainScreen].fixedCoordinateSpace.bounds;
    NSInteger now = [[UIApplication sharedApplication] activeInterfaceOrientation];
    item.orientation = now > 0 ? now : UIInterfaceOrientationPortrait;
    item.swapAxes = UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)item.orientation);
    HSMLog([NSString stringWithFormat:@"open %@ frame=%@", bundleID, NSStringFromCGRect(item.originalFrame)]);

    id target = [NSClassFromString(@"RBSTarget") targetWithPid:pid];
    id attribute = [NSClassFromString(@"RBSDomainAttribute") attributeWithDomain:@"com.apple.frontboard"
                                                                            name:@"Workspace-ForegroundFocal"];
    if (target && attribute) {
        item.assertion = [[NSClassFromString(@"RBSAssertion") alloc] initWithExplanation:@"StageProto"
                                                                                 target:target
                                                                             attributes:@[attribute]];
        NSError *error = nil;
        if (![item.assertion acquireWithError:&error]) HSMLog([error description] ?: @"assertion failed");
    }

    [self buildCard:item];
    item.card.alpha = 0;
    [self.apps addObject:item];
    if (!CGRectIsEmpty(frame)) [self layout:item frame:frame];
    else if (HSMPref(@"mode", 0) > 1) [self layout:item frame:[self tileFrame:7]];
    else if ([HSMAppChoices(bundleID)[@"remember"] boolValue]) {
        CGRect saved = HSMUnpack(HSMAppChoices(bundleID)[@"frame"], self.window.bounds.size);
        if (!CGRectIsEmpty(saved)) [self layout:item frame:saved];
    }
    [self raise:item];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.launching = nil;
        self.busyUntil = CFAbsoluteTimeGetCurrent() + 0.5;
        if (item.closed) return;
        [item applySize];
        [item rebuild];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (item.closed) return;
            item.ready = YES;
            [UIView animateWithDuration:0.2 animations:^{ item.card.alpha = 1; }];
        });
    });
}

// Returns YES when the tap was turned into a window
- (BOOL)interceptLaunch:(NSString *)bundleID {
    if (HSMPref(@"mode", 0) < 1 || !bundleID || [HSMAppChoices(bundleID)[@"exclude"] boolValue]) return NO;
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    if ([front isEqualToString:bundleID]) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self openBundle:bundleID goHome:(front != nil) frame:CGRectZero];
    });
    return YES;
}

// Tiles: 0 left, 1 right, 2 top left, 3 top right, 4 bottom left, 5 bottom right, 6 full, 7 centre
- (CGRect)tileFrame:(NSInteger)tile {
    CGSize s = self.window.bounds.size;
    CGFloat top = 24, w = s.width / 2.0, h = s.height - top, half = h / 2.0;
    switch (tile) {
        case 0: return s.width > s.height ? CGRectMake(0, top, w, h) : CGRectMake(0, top, s.width, half);
        case 1: return s.width > s.height ? CGRectMake(w, top, w, h) : CGRectMake(0, top + half, s.width, half);
        case 2: return CGRectMake(0, top, w, half);
        case 3: return CGRectMake(w, top, w, half);
        case 4: return CGRectMake(0, top + half, w, half);
        case 5: return CGRectMake(w, top + half, w, half);
        case 6: return CGRectMake(0, top, s.width, h);
        default: return CGRectMake((s.width - MIN(760, s.width - 60)) / 2.0, (s.height - MIN(560, s.height - 120)) / 2.0,
                                   MIN(760, s.width - 60), MIN(560, s.height - 120));
    }
}

// Places a card and its contents; applySize afterwards makes the app lay out again
- (void)layout:(HSMApp *)item frame:(CGRect)f {
    item.card.frame = f;
    CGFloat w = f.size.width, h = f.size.height;
    if (item.bar.bounds.size.width != w) {
        item.bar.frame = CGRectMake(0, 0, w, HSMBar);
        [self buildControls:item];
    }
    item.content.frame = CGRectMake(0, HSMBar, w, h - HSMBar);
    item.skin.frame = CGRectMake(0, 0, w, HSMBar);
    for (UIView *handle in item.handles) {
        CGFloat side = handle.bounds.size.width;
        handle.center = CGPointMake((handle.tag % 2) ? w - side / 2.0 : side / 2.0,
                                    handle.tag > 1 ? h - side / 2.0 : side / 2.0);
    }
}

// Drag the corner of a full screen app to turn it into a window
- (void)cornerDrag:(UIPanGestureRecognizer *)pan {
    UIView *root = self.window.rootViewController.view;
    CGPoint p = [pan locationInView:root];
    CGSize s = root.bounds.size;
    CGFloat w = MAX(320, MIN(p.x, s.width - 40)), h = MAX(240, MIN(p.y, s.height - 40));
    CGRect f = CGRectMake((s.width - w) / 2.0, (s.height - h) / 2.0, w, h);
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.outline = [[UIView alloc] initWithFrame:f];
        self.outline.layer.borderWidth = 3;
        self.outline.layer.borderColor = [UIColor systemBlueColor].CGColor;
        self.outline.layer.cornerRadius = 12;
        [root addSubview:self.outline];
    }
    self.outline.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        [self.outline removeFromSuperview];
        NSString *bundleID = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
        if (pan.state == UIGestureRecognizerStateEnded && bundleID) [self openBundle:bundleID goHome:YES frame:f];
    }
}

- (UIButton *)menuButton:(NSString *)title frame:(CGRect)frame action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;
    button.tintColor = [UIColor whiteColor];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UILabel *)menuLabel:(NSString *)text frame:(CGRect)frame align:(NSTextAlignment)align {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.text = text;
    label.textColor = [UIColor whiteColor];
    label.textAlignment = align;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    return label;
}

- (void)fillMenu:(UIView *)view color:(UIColor *)color {
    CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
    SBApplication *front = [[UIApplication sharedApplication] _accessibilityFrontMostApplication];
    NSString *name = [front displayName] ?: (self.active.name ?: @"Home");
    NSString *time = [NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterNoStyle
                                                    timeStyle:NSDateFormatterShortStyle];
    float level = [UIDevice currentDevice].batteryLevel;
    NSString *right = level < 0 ? time : [NSString stringWithFormat:@"%@  %.0f%%", time, level * 100];
    UILabel *left = [self menuLabel:name frame:CGRectMake(16, 0, 106, h) align:NSTextAlignmentLeft];
    UILabel *end = [self menuLabel:right frame:CGRectMake(w - 134, 0, 120, h) align:NSTextAlignmentRight];
    NSArray *items = @[left,
        [self menuButton:@"Window" frame:CGRectMake(126, 0, 70, h) action:@selector(windowMenu)],
        [self menuButton:@"Tile" frame:CGRectMake(198, 0, 44, h) action:@selector(tileMenu)],
        [self menuButton:@"Timer" frame:CGRectMake(244, 0, 56, h) action:@selector(timerMenu)],
        [self menuButton:@"Stored Clipboard" frame:CGRectMake(302, 0, 136, h) action:@selector(showClips)],
        [self menuButton:@"\u266B" frame:CGRectMake(440, 0, 42, h) action:@selector(musicMenu)],
        end];
    left.textColor = color;
    end.textColor = color;
    for (UIView *item in items) {
        item.tintColor = color;
        [view addSubview:item];
    }
}

- (void)topHeld:(UILongPressGestureRecognizer *)hold {
    if (hold.state != UIGestureRecognizerStateBegan) return;
    [self hideMenu];
    [self islandCollapse];
    UIVisualEffectView *bar = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    bar.frame = CGRectMake(0, 0, self.window.bounds.size.width, 36);
    [self fillMenu:bar.contentView color:[UIColor labelColor]];
    self.menu = bar;
    [self.window.rootViewController.view addSubview:bar];
    [self appear:bar];
    [self performSelector:@selector(hideMenu) withObject:nil afterDelay:HSMPref(@"hideDelay", 4)];
}

// The idle pill shows what is playing or charging
- (NSString *)clock:(NSInteger)seconds {
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

- (NSString *)liveText {
    if (self.timerEnd) {
        NSInteger left = (NSInteger)ceil([self.timerEnd timeIntervalSinceNow]);
        return left > 0 ? [@"\u23F1 " stringByAppendingString:[self clock:left]] : @"\u23F0 Time\u2019s up";
    }
    if (self.callStart) {
        return [@"\U0001F4DE " stringByAppendingString:[self clock:(NSInteger)-[self.callStart timeIntervalSinceNow]]];
    }
    if (self.nowPlaying.length) return [@"\u266B " stringByAppendingString:self.nowPlaying];
    UIDevice *device = [UIDevice currentDevice];
    if (device.batteryState == UIDeviceBatteryStateCharging) {
        return [NSString stringWithFormat:@"\u26A1 %.0f%%", device.batteryLevel * 100];
    }
    return @"";
}

// Called by the half-second watcher
- (void)updateActivities {
    BOOL calling = NO;
    for (CXCall *call in self.calls.calls) if (!call.hasEnded) calling = YES;
    if (!calling) self.callStart = nil;
    else if (!self.callStart) self.callStart = [NSDate date];
    if (self.timerEnd) {
        NSTimeInterval left = [self.timerEnd timeIntervalSinceNow];
        if (left <= 0 && ![self.lastLive hasPrefix:@"\u23F0"]) AudioServicesPlayAlertSound(1005);
        if (left < -10) self.timerEnd = nil;
    }
    NSString *text = [self liveText];
    if ([text isEqualToString:self.lastLive]) return;
    self.lastLive = text;
    if (!self.islandOpen) [self showIdlePill];
}

- (void)timerMenu {
    [self dropdown:@[@"1 min", @"5 min", @"10 min", @"25 min", @"Stop"] columns:5 action:@selector(timerPicked:)];
}

- (void)timerPicked:(UIButton *)sender {
    NSInteger minutes[5] = {1, 5, 10, 25, 0};
    NSInteger value = minutes[sender.tag];
    self.timerEnd = value ? [NSDate dateWithTimeIntervalSinceNow:value * 60] : nil;
    [self hideMenu];
    [self islandCollapse];
}

- (void)keepClip:(id)object {
    if (!object) return;
    [self.clips removeObject:object];
    [self.clips insertObject:object atIndex:0];
    if (self.clips.count > 20) [self.clips removeLastObject];
}

- (BOOL)dropInteraction:(UIDropInteraction *)interaction canHandleSession:(id<UIDropSession>)session {
    return [session canLoadObjectsOfClass:[UIImage class]] || [session canLoadObjectsOfClass:[NSString class]];
}

- (UIDropProposal *)dropInteraction:(UIDropInteraction *)interaction sessionDidUpdate:(id<UIDropSession>)session {
    return [[UIDropProposal alloc] initWithDropOperation:UIDropOperationCopy];
}

- (void)dropInteraction:(UIDropInteraction *)interaction performDrop:(id<UIDropSession>)session {
    Class kind = [session canLoadObjectsOfClass:[UIImage class]] ? [UIImage class] : [NSString class];
    [session loadObjectsOfClass:kind completion:^(NSArray *objects) {
        for (id object in objects) [self keepClip:object];
        HSMLog([NSString stringWithFormat:@"dropped %lu", (unsigned long)objects.count]);
    }];
}

- (void)saveCopied {
    UIPasteboard *board = [UIPasteboard generalPasteboard];
    [self keepClip:board.hasImages ? (id)board.image : (id)board.string];
    [self showClips];
}

// Horizontal list: tap an item to copy it, or hold and drag it out
- (void)showClips {
    [self vanish:self.tiles];
    CGFloat w = MIN(620, self.window.bounds.size.width - 24);
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake((self.window.bounds.size.width - w) / 2.0, 52, w, 136)];
    panel.backgroundColor = [UIColor secondarySystemBackgroundColor];
    panel.layer.cornerRadius = 16;
    UIButton *save = [self menuButton:@"+ Save copied item" frame:CGRectMake(0, 0, w, 34) action:@selector(saveCopied)];
    save.tintColor = [UIColor labelColor];
    [panel addSubview:save];
    UIScrollView *list = [[UIScrollView alloc] initWithFrame:CGRectMake(8, 38, w - 16, 90)];
    for (NSUInteger i = 0; i < self.clips.count; i++) {
        id object = self.clips[i];
        UIView *cell = [[UIView alloc] initWithFrame:CGRectMake(i * 108, 0, 100, 90)];
        cell.backgroundColor = [UIColor tertiarySystemBackgroundColor];
        cell.layer.cornerRadius = 10;
        cell.clipsToBounds = YES;
        cell.tag = (NSInteger)i;
        if ([object isKindOfClass:[UIImage class]]) {
            UIImageView *image = [[UIImageView alloc] initWithFrame:cell.bounds];
            image.image = object;
            image.contentMode = UIViewContentModeScaleAspectFill;
            [cell addSubview:image];
        } else {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectInset(cell.bounds, 6, 6)];
            label.text = object;
            label.numberOfLines = 5;
            label.font = [UIFont systemFontOfSize:11];
            label.textColor = [UIColor labelColor];
            [cell addSubview:label];
        }
        UIDragInteraction *drag = [[UIDragInteraction alloc] initWithDelegate:self];
        drag.enabled = YES;
        [cell addInteraction:drag];
        [cell addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(copyClip:)]];
        [list addSubview:cell];
    }
    list.contentSize = CGSizeMake(self.clips.count * 108, 90);
    [panel addSubview:list];
    self.tiles = panel;
    [self.window.rootViewController.view addSubview:panel];
    [self appear:panel];
    SEL hide = self.islandOpen ? @selector(islandCollapse) : @selector(hideMenu);
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:hide object:nil];
    [self performSelector:hide withObject:nil afterDelay:20];
}

- (void)copyClip:(UITapGestureRecognizer *)tap {
    if (tap.view.tag >= (NSInteger)self.clips.count) return;
    id object = self.clips[tap.view.tag];
    UIPasteboard *board = [UIPasteboard generalPasteboard];
    if ([object isKindOfClass:[UIImage class]]) board.image = object;
    else board.string = object;
    tap.view.alpha = 0.4;
    HSMAnimate(^{ tap.view.alpha = 1; }, nil);
}

- (NSArray<UIDragItem *> *)dragInteraction:(UIDragInteraction *)interaction itemsForBeginningSession:(id<UIDragSession>)session {
    NSInteger index = interaction.view.tag;
    if (index >= (NSInteger)self.clips.count) return @[];
    id<NSItemProviderWriting> object = self.clips[index];
    return @[[[UIDragItem alloc] initWithItemProvider:[[NSItemProvider alloc] initWithObject:object]]];
}

// All open windows in a grid
- (void)showExpose {
    if (self.expose || self.apps.count == 0) return;
    [self hideMenu];
    [self islandCollapse];
    UIView *root = self.window.rootViewController.view;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    blur.frame = root.bounds;
    [blur addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(exposeDismissed)]];
    [root addSubview:blur];
    self.expose = blur;

    NSInteger count = self.apps.count, columns = (NSInteger)ceil(sqrt((double)count));
    NSInteger rows = (count + columns - 1) / columns;
    CGFloat cw = (root.bounds.size.width - 40) / columns, ch = (root.bounds.size.height - 80) / rows;
    for (NSInteger i = 0; i < count; i++) {
        HSMApp *item = self.apps[i];
        item.wasMinimized = item.minimized;
        if (item.minimized) {
            CGPoint center = [self.strip convertPoint:item.card.center toView:root];
            [root addSubview:item.card];
            item.card.center = center;
            item.minimized = NO;
        } else {
            item.startFrame = item.card.frame;
            [root bringSubviewToFront:item.card];
        }
        [item.cover removeFromSuperview];
        item.cover = [[UIView alloc] initWithFrame:item.card.bounds];
        item.cover.backgroundColor = [UIColor colorWithWhite:0 alpha:0.02];
        [item.cover addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(exposePicked:)]];
        [item.card addSubview:item.cover];
        item.content.userInteractionEnabled = NO;
        item.keyboard.hidden = YES;
        CGFloat scale = MIN(1.0, MIN(cw * 0.9 / item.card.bounds.size.width, ch * 0.9 / item.card.bounds.size.height));
        CGPoint spot = CGPointMake(20 + cw * (i % columns + 0.5), 40 + ch * (i / columns + 0.5));
        HSMAnimate(^{
            item.card.transform = CGAffineTransformMakeScale(scale, scale);
            item.card.center = spot;
        }, nil);
    }
    [self layoutThumbnails];
}

- (void)exposePicked:(UITapGestureRecognizer *)tap {
    [self endExpose:[self appForView:tap.view]];
}

- (void)exposeDismissed {
    [self endExpose:nil];
}

- (void)endExpose:(HSMApp *)chosen {
    if (!self.expose) return;
    UIView *blur = self.expose;
    self.expose = nil;
    [blur removeFromSuperview];
    for (HSMApp *item in [self.apps copy]) {
        [item.cover removeFromSuperview];
        item.cover = nil;
        item.content.userInteractionEnabled = YES;
        item.keyboard.hidden = NO;
        if (item.wasMinimized && item != chosen) {
            item.card.transform = CGAffineTransformIdentity;
            item.card.frame = item.startFrame;
            [self minimize:item];
        } else {
            HSMAnimate(^{
                item.card.transform = CGAffineTransformIdentity;
                item.card.frame = item.startFrame;
            }, nil);
        }
    }
    if (chosen) [self raise:chosen];
    [self layoutThumbnails];
}

- (void)showIdlePill {
    NSString *text = [self liveText];
    CGFloat w = text.length ? 230 : 126;
    [self.island.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    self.island.frame = CGRectMake((self.window.bounds.size.width - w) / 2.0, 2, w, 22);
    self.island.backgroundColor = [UIColor blackColor];
    self.island.layer.cornerRadius = 11;
    [self.island addSubview:[self menuLabel:text frame:CGRectInset(self.island.bounds, 10, 0) align:NSTextAlignmentCenter]];
}

- (void)islandCollapse {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(islandCollapse) object:nil];
    if (self.islandOpen) {
        [self vanish:self.tiles];
        self.tiles = nil;
    }
    self.islandOpen = NO;
    HSMAnimate(^{ [self showIdlePill]; }, nil);
}

- (void)islandTapped {
    if (self.islandOpen) return;
    [self hideMenu];
    self.islandOpen = YES;
    CGFloat w = MIN(620, self.window.bounds.size.width - 24);
    [self.island.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    HSMAnimate(^{
        self.island.frame = CGRectMake((self.window.bounds.size.width - w) / 2.0, 4, w, 42);
        self.island.layer.cornerRadius = 21;
    }, ^(BOOL finished) {
        if (self.islandOpen && self.island.subviews.count == 0) [self fillMenu:self.island color:[UIColor whiteColor]];
    });
    [self performSelector:@selector(islandCollapse) withObject:nil afterDelay:HSMPref(@"hideDelay", 4)];
}

- (void)refreshLive {
    static void (*info)(dispatch_queue_t, void (^)(CFDictionaryRef));
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *media = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        if (media) info = (void (*)(dispatch_queue_t, void (^)(CFDictionaryRef)))dlsym(media, "MRMediaRemoteGetNowPlayingInfo");
    });
    if (!info) return;
    info(dispatch_get_main_queue(), ^(CFDictionaryRef dictionary) {
        NSDictionary *d = (__bridge NSDictionary *)dictionary;
        BOOL playing = [d[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"] doubleValue] > 0;
        NSString *title = playing ? d[@"kMRMediaRemoteNowPlayingInfoTitle"] : nil;
        if (title == self.nowPlaying || [title isEqualToString:self.nowPlaying]) return;
        self.nowPlaying = title;
        if (!self.islandOpen) HSMAnimate(^{ [self showIdlePill]; }, nil);
    });
}

- (void)appear:(UIView *)view {
    view.transform = CGAffineTransformMakeTranslation(0, -40);
    HSMAnimate(^{ view.transform = CGAffineTransformIdentity; }, nil);
}

- (void)vanish:(UIView *)view {
    if (!view) return;
    view.userInteractionEnabled = NO;
    HSMAnimate(^{
        view.alpha = 0;
        view.transform = CGAffineTransformMakeTranslation(0, -40);
    }, ^(BOOL finished) {
        [view removeFromSuperview];
    });
}

- (void)dropdown:(NSArray<NSString *> *)titles columns:(NSInteger)columns action:(SEL)action {
    [self vanish:self.tiles];
    CGFloat w = columns * 104 + 16, h = ((titles.count + columns - 1) / columns) * 42 + 10;
    self.tiles = [[UIView alloc] initWithFrame:CGRectMake((self.window.bounds.size.width - w) / 2.0, 52, w, h)];
    self.tiles.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.tiles.layer.cornerRadius = 16;
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        UIButton *button = [self menuButton:titles[i]
                                      frame:CGRectMake(8 + (i % columns) * 104, 5 + (i / columns) * 42, 104, 40)
                                     action:action];
        button.tag = i;
        button.tintColor = [UIColor labelColor];
        button.titleLabel.adjustsFontSizeToFitWidth = YES;
        [self.tiles addSubview:button];
    }
    [self.window.rootViewController.view addSubview:self.tiles];
    [self appear:self.tiles];
    SEL hide = self.islandOpen ? @selector(islandCollapse) : @selector(hideMenu);
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:hide object:nil];
    [self performSelector:hide withObject:nil afterDelay:8];
}

- (void)tileMenu {
    [self dropdown:@[@"Half 1", @"Half 2", @"Top L", @"Top R", @"Bottom L", @"Bottom R", @"Fill", @"Centre"]
           columns:4 action:@selector(tileTapped:)];
}

- (void)windowMenu {
    [self dropdown:@[@"Minimize", @"Minimize All", @"Full Screen", @"Close", @"Layouts", @"This App"] columns:1
            action:@selector(windowAction:)];
}

- (void)windowAction:(UIButton *)sender {
    HSMApp *item = self.active;
    NSInteger choice = sender.tag;
    if (choice == 4) {
        [self layoutMenu];
        return;
    }
    if (choice == 5) {
        [self appMenu];
        return;
    }
    [self hideMenu];
    [self islandCollapse];
    if (choice == 1) {
        for (HSMApp *other in self.apps) [self minimize:other];
    } else if (item && !item.closed) {
        if (choice == 0) [self minimize:item];
        else {
            [self restoreItem:item];
            if (choice == 2) [self goFullScreen:item];
            else [self close:item background:YES];
        }
    }
}

- (void)layoutMenu {
    [self dropdown:@[@"Save 1", @"Open 1", @"Save 2", @"Open 2", @"Save 3", @"Open 3"] columns:2
            action:@selector(layoutPicked:)];
}

- (void)layoutPicked:(UIButton *)sender {
    NSString *key = [NSString stringWithFormat:@"layout%ld", (long)(sender.tag / 2 + 1)];
    BOOL save = sender.tag % 2 == 0;
    [self hideMenu];
    [self islandCollapse];
    CGSize screen = self.window.bounds.size;
    if (save) {
        NSMutableArray *entries = [NSMutableArray array];
        for (HSMApp *item in self.apps) {
            if (item.minimized || !item.ready) continue;
            [entries addObject:@{@"id": item.bundleID, @"frame": HSMPack(item.card.frame, screen)}];
        }
        // Saving with no window open keeps the old layout
        if (entries.count) HSMStore(key, entries);
    } else {
        [self.queue removeAllObjects];
        [self.queue addObjectsFromArray:HSMStored(key) ?: @[]];
    }
}

// Opens saved windows one at a time
- (void)openQueued {
    if (self.launching || self.queue.count == 0) return;
    NSDictionary *entry = self.queue.firstObject;
    [self.queue removeObjectAtIndex:0];
    NSString *bundleID = entry[@"id"];
    if (![self application:bundleID]) return;
    CGRect frame = HSMUnpack(entry[@"frame"], self.window.bounds.size);
    HSMApp *item = [self itemFor:bundleID];
    if (item) {
        [self restoreItem:item];
        [self raise:item];
        [self animate:item to:frame];
        return;
    }
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    [self openBundle:bundleID goHome:(front != nil) frame:frame];
}

- (NSString *)targetBundle {
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    return front ?: self.active.bundleID;
}

- (void)appMenu {
    NSDictionary *choices = HSMAppChoices([self targetBundle]);
    NSString *remember = [choices[@"remember"] boolValue] ? @"\u2713 Remember Size" : @"Remember Size";
    NSString *exclude = [choices[@"exclude"] boolValue] ? @"\u2713 Never Window" : @"Never Window";
    [self dropdown:@[remember, exclude] columns:2 action:@selector(appPicked:)];
}

- (void)appPicked:(UIButton *)sender {
    NSString *bundleID = [self targetBundle];
    NSString *key = sender.tag == 0 ? @"remember" : @"exclude";
    BOOL on = ![HSMAppChoices(bundleID)[key] boolValue];
    HSMSetAppChoice(bundleID, key, @(on));
    HSMApp *item = [self itemFor:bundleID];
    if (sender.tag == 0 && on && item && !item.minimized) {
        HSMSetAppChoice(bundleID, @"frame", HSMPack(item.card.frame, self.window.bounds.size));
    }
    [self appMenu];
}

- (void)musicMenu {
    [self dropdown:@[@"\u23EE", @"\u23EF", @"\u23ED"] columns:3 action:@selector(musicPicked:)];
}

- (void)musicPicked:(UIButton *)sender {
    Boolean (*send)(int, CFDictionaryRef) = NULL;
    void *media = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (media) send = (Boolean (*)(int, CFDictionaryRef))dlsym(media, "MRMediaRemoteSendCommand");
    int commands[3] = {5, 2, 4};  // previous, play or pause, next
    if (send) send(commands[sender.tag], NULL);
}

// Windows vanish on the lock screen and come back after unlocking
- (void)setScreenLocked:(BOOL)locked {
    if (locked == self.locked) return;
    self.locked = locked;
    if (locked) {
        [self endExpose:nil];
        [self hideMenu];
        [self hideButton];
        [self islandCollapse];
        [self.queue removeAllObjects];
    }
    self.window.hidden = locked;
    for (HSMApp *item in self.apps) {
        if (!item.ready) continue;
        if (locked) {
            [item.scene updateSettingsWithBlock:^(HSMSettings *settings) { [settings setForeground:NO]; }];
        } else {
            [item pushSettings];
            item.signature = nil;
            [item rebuild];
        }
    }
    HSMLog(locked ? @"locked" : @"unlocked");
}

- (void)handleKey:(UIKeyCommand *)command {
    if (self.locked) return;
    NSString *input = command.input;
    HSMApp *item = self.active;
    if ([input isEqualToString:@"o"]) {
        [self showExpose];
        return;
    }
    if (!item || item.closed || !item.ready) return;
    if ([input isEqualToString:@"w"]) [self close:item background:YES];
    else if ([input isEqualToString:@"m"]) [self minimize:item];
    else {
        NSInteger tile = [input isEqualToString:UIKeyInputLeftArrow] ? 0
                         : ([input isEqualToString:UIKeyInputRightArrow] ? 1 : 6);
        [self restoreItem:item];
        [self raise:item];
        [self animate:item to:[self tileFrame:tile]];
    }
}

- (void)hideMenu {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideMenu) object:nil];
    [self vanish:self.menu];
    [self vanish:self.tiles];
    self.menu = nil;
    self.tiles = nil;
}

- (void)tileTapped:(UIButton *)sender {
    CGRect f = [self tileFrame:sender.tag];
    [self hideMenu];
    [self islandCollapse];
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    HSMApp *item = self.active;
    if (front) {
        [self openBundle:front goHome:YES frame:f];
    } else if (item && !item.closed) {
        [self restoreItem:item];
        [self raise:item];
        [self animate:item to:f];
    }
}

- (UIButton *)barButton:(NSString *)title x:(CGFloat)x action:(SEL)action {
    UIButton *button = [self menuButton:title frame:CGRectMake(x, 0, 44, HSMBar) action:action];
    button.tintColor = [UIColor labelColor];
    return button;
}

// 0 default, 1 pill, 2 Mac
- (void)buildControls:(HSMApp *)item {
    [item.bar.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    NSInteger style = (NSInteger)HSMPref(@"controlStyle", 0);
    CGFloat w = item.bar.bounds.size.width;
    NSArray *actions = @[@"closeTapped:", @"minimizeTapped:", @"fullScreenTapped:"];
    if (style == 2) {
        NSArray *colors = @[[UIColor systemRedColor], [UIColor systemYellowColor], [UIColor systemGreenColor]];
        for (NSInteger i = 0; i < 3; i++) {
            UIButton *button = [self menuButton:@"" frame:CGRectMake(30 + i * 24, 0, 24, HSMBar)
                                         action:NSSelectorFromString(actions[i])];
            UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(5, 9, 14, 14)];
            dot.backgroundColor = colors[i];
            dot.layer.cornerRadius = 7;
            dot.userInteractionEnabled = NO;
            [button addSubview:dot];
            [item.bar addSubview:button];
        }
    } else if (style == 1) {
        UIView *hit = [[UIView alloc] initWithFrame:CGRectMake(w / 2.0 - 60, 0, 120, HSMBar)];
        UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(28, 13, 64, 6)];
        pill.backgroundColor = [UIColor secondaryLabelColor];
        pill.layer.cornerRadius = 3;
        [hit addSubview:pill];
        UITapGestureRecognizer *once = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(pillTapped:)];
        [once requireGestureRecognizerToFail:item.twice];
        [hit addGestureRecognizer:once];
        [item.bar addSubview:hit];
    } else {
        [item.bar addSubview:[self barButton:@"\u2715" x:26 action:@selector(closeTapped:)]];
        [item.bar addSubview:[self barButton:@"\u2212" x:70 action:@selector(minimizeTapped:)]];
        [item.bar addSubview:[self barButton:@"\u2922" x:114 action:@selector(fullScreenTapped:)]];
    }
}

- (void)pillTapped:(UITapGestureRecognizer *)tap {
    HSMApp *item = [self appForView:tap.view];
    if (!item) return;
    [item.bar.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    UIView *capsule = [[UIView alloc] initWithFrame:CGRectMake(item.bar.bounds.size.width / 2.0 - 22, 2, 44, HSMBar - 4)];
    capsule.backgroundColor = [UIColor tertiarySystemFillColor];
    capsule.layer.cornerRadius = (HSMBar - 4) / 2.0;
    capsule.clipsToBounds = YES;
    NSArray *titles = @[@"\u2715", @"\u2212", @"\u2922"];
    NSArray *actions = @[@"closeTapped:", @"minimizeTapped:", @"fullScreenTapped:"];
    for (NSInteger i = 0; i < 3; i++) {
        UIButton *button = [self menuButton:titles[i] frame:CGRectMake(i * 50, 0, 50, HSMBar - 4)
                                     action:NSSelectorFromString(actions[i])];
        button.tintColor = [UIColor labelColor];
        [capsule addSubview:button];
    }
    [item.bar addSubview:capsule];
    HSMAnimate(^{ capsule.frame = CGRectMake(item.bar.bounds.size.width / 2.0 - 75, 2, 150, HSMBar - 4); }, nil);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (capsule.superview && !item.closed) [self buildControls:item];
    });
}

// Tags: 0 top left, 1 top right, 2 bottom left, 3 bottom right. Styles: 0 box, 1 curve, 2 invisible
- (void)buildHandles:(HSMApp *)item {
    [item.handles makeObjectsPerformSelector:@selector(removeFromSuperview)];
    item.handles = [NSMutableArray array];
    NSInteger style = (NSInteger)HSMPref(@"handleStyle", 0);
    for (NSInteger tag = 0; tag < 4; tag++) {
        CGFloat side = tag < 2 ? 26 : 34;
        UIView *handle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, side, side)];
        handle.tag = tag;
        if (style == 0) {
            handle.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.5];
            handle.layer.cornerRadius = 9;
        } else {
            handle.backgroundColor = [UIColor colorWithWhite:1 alpha:0.02];
        }
        if (style == 1) {
            CGPoint centres[4] = {{14, 14}, {side - 14, 14}, {14, side - 14}, {side - 14, side - 14}};
            CGFloat starts[4] = {M_PI, 1.5 * M_PI, 0.5 * M_PI, 0};
            CAShapeLayer *arc = [CAShapeLayer layer];
            arc.path = [UIBezierPath bezierPathWithArcCenter:centres[tag] radius:9 startAngle:starts[tag]
                                                    endAngle:starts[tag] + M_PI_2 clockwise:YES].CGPath;
            arc.strokeColor = [UIColor whiteColor].CGColor;
            arc.fillColor = [UIColor clearColor].CGColor;
            arc.lineWidth = 4;
            arc.lineCap = kCALineCapRound;
            [handle.layer addSublayer:arc];
            handle.layer.compositingFilter = @"differenceBlendMode";
        }
        [handle addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resize:)]];
        [item.card addSubview:handle];
        [item.handles addObject:handle];
    }
}

- (void)buildCard:(HSMApp *)item {
    CGFloat step = (self.apps.count % 5) * 40.0;
    CGSize s = self.window.bounds.size;
    CGFloat w = MIN(HSMPref(@"windowWidth", 600), s.width - 40), h = MIN(472, s.height - 120);
    item.card = [[UIView alloc] initWithFrame:CGRectMake(MIN(190 + step, s.width - w), 60 + step, w, h)];
    item.card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    item.card.layer.cornerRadius = 14;
    item.card.clipsToBounds = YES;

    item.bar = [[UIView alloc] initWithFrame:CGRectZero];
    [item.bar addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(move:)]];
    item.twice = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(barDoubleTapped:)];
    item.twice.numberOfTapsRequired = 2;
    item.twice.cancelsTouchesInView = NO;
    [item.bar addGestureRecognizer:item.twice];
    [item.card addSubview:item.bar];

    item.content = [[UIView alloc] initWithFrame:CGRectZero];
    item.content.clipsToBounds = YES;
    [item.card addSubview:item.content];
    [self buildHandles:item];
    [self buildSkin:item];
    item.style = (NSInteger)(HSMPref(@"texture", 0) * 100 + HSMPref(@"controlStyle", 0) * 10 + HSMPref(@"handleStyle", 0));
    [self layout:item frame:item.card.frame];

    UIView *root = self.window.rootViewController.view;
    item.keyboard = [[HSMKeyboardView alloc] initWithFrame:root.bounds];
    [root addSubview:item.card];
    [root addSubview:item.keyboard];
    [self raiseStrip];
}

- (HSMApp *)appForView:(UIView *)view {
    for (HSMApp *item in self.apps) if ([view isDescendantOfView:item.card]) return item;
    return nil;
}

- (void)raise:(HSMApp *)item {
    UIView *root = self.window.rootViewController.view;
    self.active = item;
    if (HSMPref(@"mode", 0) > 1) {
        for (HSMApp *other in self.apps) if (other != item) [self minimize:other];
    }
    [root bringSubviewToFront:item.card];
    for (HSMApp *other in self.apps) [root bringSubviewToFront:other.keyboard];
    [self raiseStrip];
}

// Thumbnails are the same live views, scaled down and stacked on the left
- (void)layoutThumbnails {
    CGFloat y = 12, wide = HSMPref(@"thumbWidth", 100);
    NSInteger count = 0;
    for (HSMApp *item in self.apps) {
        if (!item.minimized) continue;
        count++;
        CGFloat scale = wide / item.card.bounds.size.width;
        CGFloat height = item.card.bounds.size.height * scale;
        item.card.transform = CGAffineTransformMakeScale(scale, scale);
        item.card.center = CGPointMake(8 + wide / 2.0, y + height / 2.0);
        y += height + 10;
    }
    CGRect frame = self.strip.frame;
    frame.size.width = wide + 16;
    frame.origin.x = self.thumbnailsHidden ? -(wide + 16) : 0;
    self.strip.frame = frame;
    self.strip.contentSize = CGSizeMake(wide + 16, y);
    self.strip.hidden = count == 0;
    self.edge.hidden = !(count > 0 && self.thumbnailsHidden);
    [self raiseStrip];
}

// Above the keyboard holders, which would otherwise take the taps
- (void)raiseStrip {
    UIView *root = self.window.rootViewController.view;
    [root bringSubviewToFront:self.strip];
    [root bringSubviewToFront:self.edge];
    [root bringSubviewToFront:self.bottomStrip];
    [root bringSubviewToFront:self.sidebar];
    [root bringSubviewToFront:self.button];
    [root bringSubviewToFront:self.island];
    if (self.menu) [root bringSubviewToFront:self.menu];
    if (self.tiles) [root bringSubviewToFront:self.tiles];
}

// Do not hide the strip while it is being scrolled
- (void)scrollViewWillBeginDragging:(UIScrollView *)scroll {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideThumbnails) object:nil];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scroll willDecelerate:(BOOL)decelerate {
    [self performSelector:@selector(hideThumbnails) withObject:nil afterDelay:HSMPref(@"hideDelay", 4)];
}

- (void)showThumbnails {
    self.thumbnailsHidden = NO;
    HSMAnimate(^{ [self layoutThumbnails]; }, nil);
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideThumbnails) object:nil];
    [self performSelector:@selector(hideThumbnails) withObject:nil afterDelay:HSMPref(@"hideDelay", 4)];
}

- (void)hideThumbnails {
    self.thumbnailsHidden = YES;
    HSMAnimate(^{ [self layoutThumbnails]; }, nil);
}

- (void)edgeHeld:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) [self showThumbnails];
}

- (void)minimizeTapped:(UIButton *)sender {
    [self minimize:[self appForView:sender]];
}

- (void)minimize:(HSMApp *)item {
    if (!item || item.minimized) return;
    item.startFrame = item.card.frame;
    item.minimized = YES;
    item.keyboard.hidden = YES;
    item.cover = [[UIView alloc] initWithFrame:item.card.bounds];
    item.cover.backgroundColor = [UIColor colorWithWhite:0 alpha:0.02];
    item.content.userInteractionEnabled = NO;
    CGPoint center = [item.card.superview convertPoint:item.card.center toView:self.strip];
    [self.strip addSubview:item.card];
    item.card.center = center;
    [item.cover addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(restore:)]];
    [item.card addSubview:item.cover];
    [self showThumbnails];
}

- (void)restore:(UITapGestureRecognizer *)tap {
    HSMApp *item = [self appForView:tap.view];
    [self restoreItem:item];
    if (item) [self raise:item];
}

- (void)restoreItem:(HSMApp *)item {
    if (!item.minimized) return;
    item.minimized = NO;
    item.keyboard.hidden = NO;
    [item.cover removeFromSuperview];
    item.cover = nil;
    item.content.userInteractionEnabled = YES;
    UIView *root = self.window.rootViewController.view;
    CGPoint center = [self.strip convertPoint:item.card.center toView:root];
    [root addSubview:item.card];
    item.card.center = center;
    [self raiseStrip];
    HSMAnimate(^{
        item.card.transform = CGAffineTransformIdentity;
        item.card.frame = item.startFrame;
        [self layoutThumbnails];
    }, nil);
}

- (void)move:(UIPanGestureRecognizer *)pan {
    HSMApp *item = [self appForView:pan.view];
    if (!item) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        item.startFrame = item.card.frame;
        [self raise:item];
    }
    CGPoint t = [pan translationInView:item.card.superview];
    CGRect f = CGRectOffset(item.startFrame, t.x, t.y);
    CGSize limit = item.card.superview.bounds.size;
    f.origin.x = MAX(150 - f.size.width, MIN(f.origin.x, limit.width - 60));
    f.origin.y = MAX(0, MIN(f.origin.y, limit.height - HSMBar));
    item.card.frame = f;
    if (pan.state == UIGestureRecognizerStateEnded) {
        CGPoint p = [pan locationInView:item.card.superview];
        BOOL left = p.x < 12, right = p.x > limit.width - 12, up = p.y < 90, down = p.y > limit.height - 90;
        NSInteger tile = -1;
        if (left) tile = up ? 2 : (down ? 4 : 0);
        else if (right) tile = up ? 3 : (down ? 5 : 1);
        if (tile >= 0) {
            item.restoreFrame = item.startFrame;
            [self animate:item to:[self tileFrame:tile]];
        }
    }
}

// Stretch while dragging, re-layout on release; the opposite corner stays put
- (void)resize:(UIPanGestureRecognizer *)pan {
    HSMApp *item = [self appForView:pan.view];
    if (!item || item.minimized) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        item.startFrame = item.card.frame;
        [self raise:item];
    }
    CGPoint t = [pan translationInView:item.card.superview];
    BOOL left = (pan.view.tag % 2) == 0, top = pan.view.tag < 2;
    CGRect start = item.startFrame;
    CGSize limit = item.card.superview.bounds.size;
    CGFloat w = MAX(320, MIN(start.size.width + (left ? -t.x : t.x), limit.width));
    CGFloat h = MAX(240, MIN(start.size.height + (top ? -t.y : t.y), limit.height));
    CGFloat x = left ? CGRectGetMaxX(start) - w : start.origin.x;
    CGFloat y = top ? CGRectGetMaxY(start) - h : start.origin.y;
    if (y < 0) {
        h += y;
        y = 0;
    }
    CGRect target = CGRectMake(x, y, w, h);
    BOOL finished = pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled;
    if (HSMPref(@"flexResize", 0) < 1) {
        if (!self.outline.superview) {
            self.outline = [[UIView alloc] initWithFrame:start];
            self.outline.layer.borderWidth = 3;
            self.outline.layer.borderColor = [UIColor systemBlueColor].CGColor;
            self.outline.layer.cornerRadius = 14;
            self.outline.userInteractionEnabled = NO;
            [item.card.superview addSubview:self.outline];
        }
        self.outline.frame = target;
        if (finished) {
            [self.outline removeFromSuperview];
            [self animate:item to:target];
        }
        return;
    }
    [self layout:item frame:target];
    CGSize now = item.content.bounds.size;
    for (UIView *view in item.content.subviews) {
        CGSize old = view.bounds.size;
        if (old.width <= 0 || old.height <= 0) continue;
        view.center = CGPointMake(now.width / 2.0, now.height / 2.0);
        view.transform = CGAffineTransformMakeScale(now.width / old.width, now.height / old.height);
    }
    if (finished) [item applySize];
}

// Moves a window smoothly, then lets the app lay out at its new size
- (void)animate:(HSMApp *)item to:(CGRect)f {
    HSMAnimate(^{
        [self layout:item frame:f];
        if (HSMPref(@"flexResize", 0) < 1) return;
        CGSize now = item.content.bounds.size;
        for (UIView *view in item.content.subviews) {
            CGSize old = view.bounds.size;
            if (old.width <= 0 || old.height <= 0) continue;
            view.center = CGPointMake(now.width / 2.0, now.height / 2.0);
            view.transform = CGAffineTransformMakeScale(now.width / old.width, now.height / old.height);
        }
    }, ^(BOOL finished) {
        if (!item.closed) [item applySize];
    });
}

// Fill the screen, or go back to the earlier size
- (void)barDoubleTapped:(UITapGestureRecognizer *)tap {
    HSMApp *item = [self appForView:tap.view];
    if (!item || item.minimized) return;
    NSInteger style = (NSInteger)HSMPref(@"controlStyle", 0);
    CGFloat x = [tap locationInView:tap.view].x;
    if ((style == 0 && x < 160) || (style == 2 && x < 104)) return;
    if (style != 0) {
        [self goFullScreen:item];
        return;
    }
    [self raise:item];
    CGRect full = [self tileFrame:6];
    if (CGRectEqualToRect(item.card.frame, full) && !CGRectIsEmpty(item.restoreFrame)) {
        [self animate:item to:item.restoreFrame];
    } else {
        item.restoreFrame = item.card.frame;
        [self animate:item to:full];
    }
}

// Grow to the whole screen, then hand the app back to iPadOS
- (void)fullScreenTapped:(UIButton *)sender {
    [self goFullScreen:[self appForView:sender]];
}

- (void)goFullScreen:(HSMApp *)item {
    if (!item || !item.ready) return;
    NSString *bundleID = item.bundleID;
    [self raise:item];
    item.ready = NO;  // stops the watcher from shrinking the app again
    item.card.userInteractionEnabled = NO;
    CGRect original = item.originalFrame;
    [item.scene updateSettingsWithBlock:^(HSMSettings *settings) { [settings setFrame:original]; }];
    self.busyUntil = CFAbsoluteTimeGetCurrent() + 2.5;
    self.lastFront = bundleID;
    self.pendingFront = nil;
    HSMAnimate(^{
        item.card.frame = self.window.bounds;
        item.card.layer.cornerRadius = 0;
    }, ^(BOOL finished) {
        [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleID suspended:NO];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self close:item background:NO];
        });
    });
}

- (void)closeTapped:(UIButton *)sender {
    [self close:[self appForView:sender] background:YES];
}

- (void)close:(HSMApp *)item background:(BOOL)background {
    if (!item) return;
    [item closeInBackground:background];
    [self.apps removeObject:item];
    [self layoutThumbnails];
}

// Window mode, giving apps back, and re-applying settings that iPadOS has reset
- (void)tick {
    if (self.locked) {
        [self updateActivities];
        return;
    }
    [self openQueued];
    NSString *front = [[[UIApplication sharedApplication] _accessibilityFrontMostApplication] bundleIdentifier];
    NSInteger turn = [[UIApplication sharedApplication] activeInterfaceOrientation];
    if (turn != self.lastOrientation
        || !CGSizeEqualToSize(self.window.bounds.size, [UIScreen mainScreen].bounds.size)) [self orient];
    if (front) [self endExpose:nil];
    [self updateActivities];
    if (front && ![front isEqualToString:self.seenFront]) [self remember:front];
    self.seenFront = front;
    self.island.hidden = front != nil;
    if (front && self.islandOpen) [self islandCollapse];
    [self refreshLive];
    NSInteger style = (NSInteger)(HSMPref(@"texture", 0) * 100 + HSMPref(@"controlStyle", 0) * 10 + HSMPref(@"handleStyle", 0));
    for (HSMApp *item in self.apps) {
        if (item.style == style) continue;
        item.style = style;
        [self buildControls:item];
        [self buildHandles:item];
        [self buildSkin:item];
        if (!item.minimized) [self layout:item frame:item.card.frame];
    }
    self.corner.hidden = !(HSMPref(@"mode", 0) > 0 && front && ![self itemFor:front]);
    for (HSMApp *item in self.apps) {
        if (!item.ready) continue;
        if ([[[self application:item.bundleID] processState] pid] <= 0) {
            [self close:item background:NO];
            return;
        }
        if (![[item.scene settings] isForeground]
            || !CGSizeEqualToSize([[item.scene settings] frame].size, item.sceneFrame.size)) [item pushSettings];
    }
    if (CFAbsoluteTimeGetCurrent() < self.busyUntil) return;
    if (!front) {
        if (self.lastFront) [self minimizeAll];
        self.lastFront = nil;
        self.pendingFront = nil;
        return;
    }
    BOOL windowMode = HSMPref(@"mode", 0) > 0;
    for (HSMApp *item in [self.apps copy]) {
        if (!item.ready || ![item.bundleID isEqualToString:front]) continue;
        if (windowMode) {
            self.busyUntil = CFAbsoluteTimeGetCurrent() + 1.5;
            self.lastFront = nil;
            HSMGoHome();
            [self restoreItem:item];
            [self raise:item];
        } else {
            [self close:item background:NO];
        }
        return;
    }
    // Only an app opened from the Home Screen or Dock, once it has settled
    if (windowMode && !self.lastFront && ![HSMAppChoices(front)[@"exclude"] boolValue]) {
        if ([front isEqualToString:self.pendingFront]) {
            self.lastFront = front;
            self.pendingFront = nil;
            [self openBundle:front goHome:YES frame:CGRectZero];
        } else {
            self.pendingFront = front;
        }
        return;
    }
    self.lastFront = front;
}

@end

static void (*HSMOriginalActivate)(id, SEL, void *, void *, void *, void *, void *);

static void HSMActivate(id self, SEL _cmd, void *app, void *icon, void *location, void *settings, void *actions) {
    id application = (__bridge id)app;
    NSString *bundleID = [application respondsToSelector:@selector(bundleIdentifier)] ? [application bundleIdentifier] : nil;
    HSMLog([NSString stringWithFormat:@"icon tap %@", bundleID]);
    if ([[HSMController shared] interceptLaunch:bundleID]) return;
    HSMOriginalActivate(self, _cmd, app, icon, location, settings, actions);
}

static void (*HSMOriginalHome)(id, SEL);

static void HSMHomePressed(id self, SEL _cmd) {
    HSMOriginalHome(self, _cmd);
    [[HSMController shared] minimizeAll];
}

static void HSMHookHomeButton(void) {
    Method method = class_getInstanceMethod(NSClassFromString(@"SBHomeHardwareButtonActions"),
                                            NSSelectorFromString(@"performSinglePressUpActions"));
    if (!method || method_getNumberOfArguments(method) != 2) {
        HSMLog(@"home button hook unavailable");
        return;
    }
    HSMOriginalHome = (void (*)(id, SEL))method_getImplementation(method);
    method_setImplementation(method, (IMP)HSMHomePressed);
    HSMLog(@"home button hook installed");
}

static NSArray *(*HSMOriginalKeys)(id, SEL);

static NSArray *HSMKeyCommands(id self, SEL _cmd) {
    NSMutableArray *commands = [NSMutableArray array];
    if (HSMOriginalKeys) [commands addObjectsFromArray:HSMOriginalKeys(self, _cmd) ?: @[]];
    for (NSString *input in @[@"w", @"m", @"o", UIKeyInputLeftArrow, UIKeyInputRightArrow, UIKeyInputUpArrow]) {
        UIKeyCommand *command = [UIKeyCommand keyCommandWithInput:input
                                                    modifierFlags:UIKeyModifierControl | UIKeyModifierAlternate
                                                           action:NSSelectorFromString(@"hsm_key:")];
        command.wantsPriorityOverSystemBehavior = YES;
        [commands addObject:command];
    }
    return commands;
}

static void HSMKey(id self, SEL _cmd, UIKeyCommand *command) {
    [[HSMController shared] handleKey:command];
}

// Control + Option shortcuts, delivered while SpringBoard has the keyboard
static void HSMHookKeys(void) {
    Class cls = [[UIApplication sharedApplication] class];
    SEL sel = @selector(keyCommands);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    HSMOriginalKeys = (NSArray *(*)(id, SEL))method_getImplementation(method);
    class_addMethod(cls, NSSelectorFromString(@"hsm_key:"), (IMP)HSMKey, "v@:@");
    // Add to SpringBoard's own class so other UIApplication subclasses are untouched
    if (!class_addMethod(cls, sel, (IMP)HSMKeyCommands, method_getTypeEncoding(method))) {
        method_setImplementation(method, (IMP)HSMKeyCommands);
    }
}

static void HSMHookIconTap(void) {
    SEL sel = NSSelectorFromString(@"activateApplication:fromIcon:location:activationSettings:actions:");
    Method method = class_getInstanceMethod(NSClassFromString(@"SBUIController"), sel);
    if (!method || method_getNumberOfArguments(method) != 7) {
        HSMLog(@"icon tap hook unavailable");
        return;
    }
    HSMOriginalActivate = (void (*)(id, SEL, void *, void *, void *, void *, void *))method_getImplementation(method);
    method_setImplementation(method, (IMP)HSMActivate);
    HSMLog(@"icon tap hook installed");
}

__attribute__((constructor)) static void HSMStart(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[HSMController shared] install];
        HSMHookIconTap();
        HSMHookHomeButton();
        HSMHookKeys();
    });
}
