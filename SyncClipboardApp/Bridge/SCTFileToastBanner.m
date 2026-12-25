#import "SCTFileToastBanner.h"
#import <QuartzCore/QuartzCore.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <notify.h>
#include <math.h>

@interface UIScreen (SCTBannerPrivate)
- (id)displayConfiguration;
- (CGRect)_referenceBounds;
@end

@protocol SCTBannerRootSceneWindowInitProtocol <NSObject>
- (instancetype)initWithDisplayConfiguration:(id)displayConfig;
@end

@protocol SCTBannerFBSOrientationUpdateProtocol <NSObject>
- (UIInterfaceOrientation)orientation;
@end

@protocol SCTBannerFBSOrientationObserverProtocol <NSObject>
- (void)setHandler:(void (^)(id<SCTBannerFBSOrientationUpdateProtocol> update))handler;
- (void)activeInterfaceOrientationWithCompletion:(void (^)(UIInterfaceOrientation orientation))completion;
- (UIInterfaceOrientation)activeInterfaceOrientation;
- (void)invalidate;
@end

@interface SCTWeakViewBox : NSObject
@property (nonatomic, weak, nullable) UIView *view;
@end

@implementation SCTWeakViewBox
@end

static const void *kSCTInteractiveCardAssocKey = &kSCTInteractiveCardAssocKey;

/// 动态注册支持局部交互 + 外部区域 100% 穿透的 UIRootSceneWindow 子类。
/// 仅当点击落在关联的 bannerCardView 内部时拦截事件，其余屏幕区域完全穿透到底层 App。
static Class SCTGetOrCreateInteractiveBannerWindowClass(void) {
    static Class bannerCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class superCls = NSClassFromString(@"UIRootSceneWindow");
        if (!superCls) {
            superCls = [UIWindow class];
        }
        bannerCls = objc_allocateClassPair(superCls, "SCTInteractiveBannerWindow", 0);
        if (bannerCls) {
            IMP pointInsideIMP = imp_implementationWithBlock(^BOOL(id _self, CGPoint point, UIEvent *event) {
                UIWindow *win = (UIWindow *)_self;
                if (win.hidden || win.alpha <= 0.01) {
                    return NO;
                }
                SCTWeakViewBox *box = objc_getAssociatedObject(_self, kSCTInteractiveCardAssocKey);
                UIView *card = box.view;
                if (!card || card.hidden || card.alpha <= 0.01 || !card.superview) {
                    return NO;
                }
                CGPoint cardPt = [win convertPoint:point toView:card];
                return CGRectContainsPoint(card.bounds, cardPt);
            });
            class_addMethod(bannerCls, @selector(pointInside:withEvent:), pointInsideIMP, "B@:{CGPoint=dd}@");

            IMP hitTestIMP = imp_implementationWithBlock(^UIView *(id _self, CGPoint point, UIEvent *event) {
                UIWindow *win = (UIWindow *)_self;
                if (win.hidden || win.alpha <= 0.01) {
                    return nil;
                }
                SCTWeakViewBox *box = objc_getAssociatedObject(_self, kSCTInteractiveCardAssocKey);
                UIView *card = box.view;
                if (!card || card.hidden || card.alpha <= 0.01 || !card.superview) {
                    return nil;
                }
                CGPoint cardPt = [win convertPoint:point toView:card];
                if (!CGRectContainsPoint(card.bounds, cardPt)) {
                    return nil;
                }
                UIView *hit = [card hitTest:cardPt withEvent:event];
                return hit ?: card;
            });
            class_addMethod(bannerCls, @selector(hitTest:withEvent:), hitTestIMP, "@@:{CGPoint=dd}@");

            SEL secureSel = NSSelectorFromString(@"_shouldCreateContextAsSecure");
            IMP yesIMP = imp_implementationWithBlock(^BOOL(id _self) { return YES; });
            class_addMethod(bannerCls, secureSel, yesIMP, "B@:");

            SEL statusBarSel = NSSelectorFromString(@"_canAffectStatusBarAppearance");
            IMP noIMP = imp_implementationWithBlock(^BOOL(id _self) { return NO; });
            class_addMethod(bannerCls, statusBarSel, noIMP, "B@:");

            SEL canBecomeKeySel = NSSelectorFromString(@"_canBecomeKeyWindow");
            class_addMethod(bannerCls, canBecomeKeySel, noIMP, "B@:");

            objc_registerClassPair(bannerCls);
        } else {
            bannerCls = NSClassFromString(@"SCTInteractiveBannerWindow") ?: superCls;
        }
    });
    return bannerCls;
}

@interface SCTBannerRootViewController : UIViewController
@end

@implementation SCTBannerRootViewController
- (void)loadView {
    UIScreen *screen = [UIScreen mainScreen];
    CGRect bounds = [screen respondsToSelector:@selector(_referenceBounds)] ? [screen _referenceBounds] : screen.bounds;
    if (CGRectIsEmpty(bounds)) bounds = screen.bounds;
    UIView *v = [[UIView alloc] initWithFrame:bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = [UIColor clearColor];
    self.view = v;
}
- (BOOL)_canShowWhileLocked {
    return NO;
}
- (BOOL)shouldAutorotate {
    return NO;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}
@end

@interface SCTFileToastBanner () {
    int _lockNotifyToken;
}
@property (nonatomic, strong, nullable) UIWindow *bannerWindow;
@property (nonatomic, strong, nullable) UIView *rotationContainerView;
@property (nonatomic, strong, nullable) UIView *cardShadowView;
@property (nonatomic, strong, nullable) UIVisualEffectView *blurView;
@property (nonatomic, strong, nullable) UIView *tintOverlayView;
@property (nonatomic, strong, nullable) UILabel *titleLabel;
@property (nonatomic, strong, nullable) UIImageView *iconImageView;
@property (nonatomic, strong, nullable) UILabel *subtitleLabel;
@property (nonatomic, strong, nullable) UIButton *shareButton;
@property (nonatomic, strong, nullable) UIButton *deleteButton;

@property (nonatomic, strong, nullable) id orientationObserver;
@property (nonatomic, assign) UIInterfaceOrientation currentOrientation;
@property (nonatomic, assign) BOOL isScreenLocked;
@property (nonatomic, assign) BOOL isBannerVisible;
@property (nonatomic, assign) CGFloat currentTopY;
@property (nonatomic, assign) NSUInteger presentationToken;
@property (nonatomic, assign) NSTimeInterval currentDurationSeconds;

@property (nonatomic, copy, nullable) void (^onShareBlock)(void);
@property (nonatomic, copy, nullable) void (^onDeleteBlock)(void);
@property (nonatomic, strong, nullable) NSTimer *autoDismissTimer;
@end

@implementation SCTFileToastBanner

+ (instancetype)sharedBanner {
    static SCTFileToastBanner *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[SCTFileToastBanner alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lockNotifyToken = NOTIFY_TOKEN_INVALID;
        _currentOrientation = UIInterfaceOrientationPortrait;
        [self setupLockStateObserver];
        [self setupSystemOrientationObserver];
        [self setupForegroundNotifications];
        _currentOrientation = [self resolveCurrentOrientation];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_autoDismissTimer invalidate];
    if (_lockNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(_lockNotifyToken);
        _lockNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if ([self.orientationObserver respondsToSelector:@selector(invalidate)]) {
        [self.orientationObserver invalidate];
    }
}

#pragma mark - 锁屏与横竖屏监听

- (void)setupLockStateObserver {
    __weak typeof(self) weakSelf = self;
    notify_register_dispatch("com.apple.springboard.lockstate", &_lockNotifyToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        weakSelf.isScreenLocked = (state != 0);
        if (weakSelf.isScreenLocked && weakSelf.isBannerVisible) {
            [weakSelf dismissAnimated:NO];
        }
    });
    if (_lockNotifyToken != NOTIFY_TOKEN_INVALID) {
        uint64_t initialState = 0;
        if (notify_get_state(_lockNotifyToken, &initialState) == NOTIFY_STATUS_OK) {
            _isScreenLocked = (initialState != 0);
        }
    }
}

- (UIInterfaceOrientation)activeForegroundSceneOrientation {
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
        return UIInterfaceOrientationUnknown;
    }
    if (@available(iOS 13.0, *)) {
        UIInterfaceOrientation anyOri = UIInterfaceOrientationUnknown;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            UIInterfaceOrientation ori = ws.interfaceOrientation;
            if (ori == UIInterfaceOrientationUnknown) continue;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                return ori;
            }
            if (anyOri == UIInterfaceOrientationUnknown) {
                anyOri = ori;
            }
        }
        return anyOri;
    }
    return UIInterfaceOrientationUnknown;
}

- (UIInterfaceOrientation)resolveCurrentOrientation {
    UIInterfaceOrientation sceneOri = [self activeForegroundSceneOrientation];
    if (sceneOri != UIInterfaceOrientationUnknown) {
        return sceneOri;
    }
    if (self.orientationObserver && [self.orientationObserver respondsToSelector:@selector(activeInterfaceOrientation)]) {
        UIInterfaceOrientation fbsOri = [(id<SCTBannerFBSOrientationObserverProtocol>)self.orientationObserver activeInterfaceOrientation];
        if (fbsOri != UIInterfaceOrientationUnknown) {
            return fbsOri;
        }
    }
    if (self.currentOrientation != UIInterfaceOrientationUnknown) {
        return self.currentOrientation;
    }
    return UIInterfaceOrientationPortrait;
}

- (void)setupForegroundNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(handleOrientationNotification:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleOrientationNotification:) name:UIDeviceOrientationDidChangeNotification object:nil];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(handleOrientationNotification:) name:UISceneDidActivateNotification object:nil];
    }
}

- (void)handleOrientationNotification:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIInterfaceOrientation resolved = [self resolveCurrentOrientation];
        if (resolved != UIInterfaceOrientationUnknown && resolved != self.currentOrientation) {
            self.currentOrientation = resolved;
            if (self.isBannerVisible) {
                [self layoutCardForCurrentOrientation];
            }
        }
    });
}

- (void)setupSystemOrientationObserver {
    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
    Class obsCls = NSClassFromString(@"FBSOrientationObserver");
    if (!obsCls) return;

    id<SCTBannerFBSOrientationObserverProtocol> obs = [[obsCls alloc] init];
    __weak typeof(self) weakSelf = self;
    if ([obs respondsToSelector:@selector(setHandler:)]) {
        [obs setHandler:^(id<SCTBannerFBSOrientationUpdateProtocol> update) {
            if (![update respondsToSelector:@selector(orientation)]) return;
            UIInterfaceOrientation ori = [update orientation];
            if (ori == UIInterfaceOrientationUnknown) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                if (strongSelf.currentOrientation != ori) {
                    strongSelf.currentOrientation = ori;
                    if (strongSelf.isBannerVisible) {
                        [strongSelf layoutCardForCurrentOrientation];
                    }
                }
            });
        }];
    }
    if ([obs respondsToSelector:@selector(activeInterfaceOrientationWithCompletion:)]) {
        [obs activeInterfaceOrientationWithCompletion:^(UIInterfaceOrientation orientation) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                UIInterfaceOrientation sceneOri = [strongSelf activeForegroundSceneOrientation];
                UIInterfaceOrientation target = (sceneOri != UIInterfaceOrientationUnknown) ? sceneOri : orientation;
                if (target != UIInterfaceOrientationUnknown) {
                    strongSelf.currentOrientation = target;
                }
            });
        }];
    }
    self.orientationObserver = obs;
}

#pragma mark - 窗口与 CopyLog 风格卡片构建

- (void)ensureBannerWindowCreated {
    if (self.bannerWindow) return;

    Class winCls = SCTGetOrCreateInteractiveBannerWindowClass();
    UIScreen *screen = [UIScreen mainScreen];
    CGRect refBounds = [screen respondsToSelector:@selector(_referenceBounds)] ? [screen _referenceBounds] : screen.bounds;
    if (CGRectIsEmpty(refBounds)) refBounds = screen.bounds;

    UIWindow *win = nil;
    if ([winCls instancesRespondToSelector:@selector(initWithDisplayConfiguration:)] &&
        [screen respondsToSelector:@selector(displayConfiguration)]) {
        id displayCfg = [screen displayConfiguration];
        win = [(id<SCTBannerRootSceneWindowInitProtocol>)[winCls alloc] initWithDisplayConfiguration:displayCfg];
        win.frame = refBounds;
    } else {
        win = [[winCls alloc] initWithFrame:refBounds];
    }

    win.backgroundColor = [UIColor clearColor];
    win.opaque = NO;
    win.windowLevel = UIWindowLevelStatusBar + 1000.0;
    win.rootViewController = [[SCTBannerRootViewController alloc] init];
    win.hidden = YES;

    UIView *rotContainer = [[UIView alloc] initWithFrame:win.bounds];
    rotContainer.backgroundColor = [UIColor clearColor];
    [win addSubview:rotContainer];

    // 1. 外层阴影容器（严格对齐 CopyLog: masksToBounds = NO, shadowRadius = 48, shadowOpacity = 0.5）
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 95)];
    card.backgroundColor = [UIColor clearColor];
    card.layer.masksToBounds = NO;
    card.layer.shadowColor = [UIColor blackColor].CGColor;
    card.layer.shadowOffset = CGSizeZero;
    card.layer.shadowRadius = 48.0;
    card.layer.shadowOpacity = 0.5;
    [rotContainer addSubview:card];

    SCTWeakViewBox *cardBox = [[SCTWeakViewBox alloc] init];
    cardBox.view = card;
    objc_setAssociatedObject(win, kSCTInteractiveCardAssocKey, cardBox, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 2. 内层磨砂玻璃卡片（UIBlurEffectStyleSystemUltraThinMaterialDark + 深色亚克力底色 + Continuous Squircle 圆角 + 1pt 半透明白边）
    UIBlurEffect *blurEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blurEffect];
    blurView.frame = card.bounds;
    blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blurView.layer.cornerRadius = 14.0;
    if (@available(iOS 13.0, *)) {
        blurView.layer.cornerCurve = kCACornerCurveContinuous;
    }
    blurView.clipsToBounds = YES;
    blurView.layer.borderWidth = 1.0;
    blurView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [card addSubview:blurView];

    UIView *tintOverlay = [[UIView alloc] initWithFrame:blurView.contentView.bounds];
    tintOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tintOverlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    [blurView.contentView addSubview:tintOverlay];

    // 3. 顶部左侧主标题（与 CopyLog 对齐的视觉层级）
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    titleLabel.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBold];
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [blurView.contentView addSubview:titleLabel];

    // 4. 右上角两个快捷操作按钮：分享（左）& 删除（右），大小 38×38
    UIButton *shareBtn = [self makeActionButtonWithSymbol:@"square.and.arrow.up"
                                                tintColor:[UIColor colorWithWhite:1.0 alpha:0.95]
                                           accessibilityLabel:@"分享文件"];
    [shareBtn addTarget:self action:@selector(handleShareTapped) forControlEvents:UIControlEventTouchUpInside];
    [blurView.contentView addSubview:shareBtn];

    UIButton *deleteBtn = [self makeActionButtonWithSymbol:@"trash"
                                                 tintColor:[UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:0.98]
                                            accessibilityLabel:@"删除文件"];
    [deleteBtn addTarget:self action:@selector(handleDeleteTapped) forControlEvents:UIControlEventTouchUpInside];
    [blurView.contentView addSubview:deleteBtn];

    // 5. 下排文件图标 (27×27) + 文件摘要副标题
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.86];
    [blurView.contentView addSubview:iconView];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    subtitleLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular];
    subtitleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [blurView.contentView addSubview:subtitleLabel];

    // 6. 上滑关闭手势
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePanGesture:)];
    [card addGestureRecognizer:pan];

    self.bannerWindow = win;
    self.rotationContainerView = rotContainer;
    self.cardShadowView = card;
    self.blurView = blurView;
    self.tintOverlayView = tintOverlay;
    self.titleLabel = titleLabel;
    self.shareButton = shareBtn;
    self.deleteButton = deleteBtn;
    self.iconImageView = iconView;
    self.subtitleLabel = subtitleLabel;
}

- (UIButton *)makeActionButtonWithSymbol:(NSString *)symbolName
                               tintColor:(UIColor *)tintColor
                      accessibilityLabel:(NSString *)label {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = CGRectMake(0, 0, 38.0, 38.0);
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.11];
    btn.layer.cornerRadius = 10.0;
    if (@available(iOS 13.0, *)) {
        btn.layer.cornerCurve = kCACornerCurveContinuous;
    }
    btn.tintColor = tintColor;
    btn.accessibilityLabel = label;

    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:symbolName withConfiguration:symCfg];
    [btn setImage:img forState:UIControlStateNormal];

    [btn addTarget:self action:@selector(handleButtonTouchDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(handleButtonTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return btn;
}

- (void)handleButtonTouchDown:(UIButton *)sender {
    [UIView animateWithDuration:0.12 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.90, 0.90);
        sender.alpha = 0.75;
    }];
}

- (void)handleButtonTouchUp:(UIButton *)sender {
    [UIView animateWithDuration:0.15 animations:^{
        sender.transform = CGAffineTransformIdentity;
        sender.alpha = 1.0;
    }];
}

#pragma mark - 布局与横竖屏旋转适配

- (void)layoutCardForCurrentOrientation {
    if (!self.bannerWindow || !self.rotationContainerView || !self.cardShadowView) return;

    CGRect winBounds = self.bannerWindow.bounds;
    CGFloat W = winBounds.size.width;
    CGFloat H = winBounds.size.height;
    if (W <= 0 || H <= 0) return;

    UIScreen *screen = self.bannerWindow.screen ?: [UIScreen mainScreen];
    BOOL hasRefBounds = [screen respondsToSelector:@selector(_referenceBounds)];
    CGRect refBounds = hasRefBounds ? [screen _referenceBounds] : CGRectZero;
    BOOL isFixedRefSpace = NO;
    if (hasRefBounds && !CGRectIsEmpty(refBounds)) {
        isFixedRefSpace = (fabs(W - refBounds.size.width) < 1.0 && fabs(H - refBounds.size.height) < 1.0);
    } else {
        isFixedRefSpace = (W <= H);
    }

    UIInterfaceOrientation ori = self.currentOrientation;
    CGFloat angle = 0.0;
    CGFloat logicalW = W;
    CGFloat logicalH = H;

    if (isFixedRefSpace) {
        switch (ori) {
            case UIInterfaceOrientationPortraitUpsideDown:
                angle = M_PI;
                logicalW = W;
                logicalH = H;
                break;
            case UIInterfaceOrientationLandscapeLeft:
                angle = -M_PI_2;
                logicalW = H;
                logicalH = W;
                break;
            case UIInterfaceOrientationLandscapeRight:
                angle = M_PI_2;
                logicalW = H;
                logicalH = W;
                break;
            case UIInterfaceOrientationPortrait:
            default:
                angle = 0.0;
                logicalW = W;
                logicalH = H;
                break;
        }
    }

    self.rotationContainerView.transform = CGAffineTransformIdentity;
    self.rotationContainerView.bounds = CGRectMake(0, 0, logicalW, logicalH);
    self.rotationContainerView.center = CGPointMake(W / 2.0, H / 2.0);
    self.rotationContainerView.transform = CGAffineTransformMakeRotation(angle);

    // 对齐 CopyLog 尺寸与顶部安全距离：width = min(600, screenWidth - 20), height = 95
    CGFloat cardW = fmin(600.0, logicalW - 20.0);
    CGFloat cardH = 95.0;
    CGFloat cardX = (logicalW - cardW) / 2.0;

    CGFloat topSafe = 0.0;
    if (ori == UIInterfaceOrientationPortrait) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)s;
                for (UIWindow *appWin in ws.windows) {
                    if (appWin != self.bannerWindow && !appWin.hidden) {
                        topSafe = MAX(topSafe, appWin.safeAreaInsets.top);
                    }
                }
            }
        }
        if (topSafe <= 0.0) {
            // 未创建前台窗口时对刘海/灵动岛屏幕做安全兜底
            topSafe = (logicalH >= 812.0 && logicalW < 600.0) ? 48.0 : 24.0;
        }
    } else {
        topSafe = 18.0;
    }

    CGFloat topY = fmax(14.0, topSafe - 4.0);
    if (ori == UIInterfaceOrientationPortrait) {
        topY = fmax(20.0, topSafe - 4.0);
    }
    self.currentTopY = topY;

    CGAffineTransform savedTransform = self.cardShadowView.transform;
    self.cardShadowView.transform = CGAffineTransformIdentity;
    self.cardShadowView.frame = CGRectMake(cardX, topY, cardW, cardH);

    // 右上角两个按钮位置（删除在最右，分享在其左侧，间距 8pt）
    CGFloat btnSize = 38.0;
    CGFloat rightMargin = 14.0;
    CGFloat deleteX = cardW - rightMargin - btnSize;
    CGFloat shareX = deleteX - 8.0 - btnSize;
    self.deleteButton.frame = CGRectMake(deleteX, 11.0, btnSize, btnSize);
    self.shareButton.frame = CGRectMake(shareX, 11.0, btnSize, btnSize);

    CGFloat titleRightLimit = shareX - 10.0;
    if (self.shareButton.hidden && self.deleteButton.hidden) {
        titleRightLimit = cardW - 18.0;
    } else if (self.shareButton.hidden) {
        titleRightLimit = deleteX - 10.0;
    }
    self.titleLabel.frame = CGRectMake(18.0, 14.0, MAX(80.0, titleRightLimit - 18.0), 28.0);
    self.iconImageView.frame = CGRectMake(18.0, 52.0, 26.0, 26.0);
    self.subtitleLabel.frame = CGRectMake(54.0, 50.0, MAX(100.0, cardW - 54.0 - 16.0), 28.0);

    self.cardShadowView.transform = savedTransform;
    self.cardShadowView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.cardShadowView.bounds cornerRadius:14.0].CGPath;
}

#pragma mark - 公开展示与关闭接口

- (void)showWithTitle:(NSString *)title
             subtitle:(NSString *)subtitle
           symbolName:(NSString *)symbolName
      durationSeconds:(NSTimeInterval)durationSeconds
              onShare:(nullable void (^)(void))onShare
             onDelete:(nullable void (^)(void))onDelete {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isScreenLocked) {
            return;
        }

        [self ensureBannerWindowCreated];
        [self.autoDismissTimer invalidate];
        self.autoDismissTimer = nil;

        self.presentationToken += 1;
        NSUInteger activeToken = self.presentationToken;
        self.currentDurationSeconds = durationSeconds;

        self.onShareBlock = onShare;
        self.onDeleteBlock = onDelete;
        self.shareButton.hidden = (onShare == nil);
        self.deleteButton.hidden = (onDelete == nil);

        self.titleLabel.text = title.length ? title : @"已接收同步文件";
        self.subtitleLabel.text = subtitle.length ? subtitle : @"";

        NSString *sym = symbolName.length ? symbolName : @"doc.fill";
        UIImageSymbolConfiguration *iconCfg = [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
        UIImage *img = [UIImage systemImageNamed:sym withConfiguration:iconCfg] ?: [UIImage systemImageNamed:@"doc.fill" withConfiguration:iconCfg];
        self.iconImageView.image = img;

        self.currentOrientation = [self resolveCurrentOrientation];
        [self layoutCardForCurrentOrientation];

        self.bannerWindow.hidden = NO;
        self.bannerWindow.userInteractionEnabled = YES;
        self.isBannerVisible = YES;

        // 对齐 CopyLog 弹出动画：CGAffineTransformMakeTranslation(0, -105 - topY) -> spring(0.4s, damping 0.9, velocity 2.0)
        self.cardShadowView.transform = CGAffineTransformMakeTranslation(0.0, -110.0 - self.currentTopY);
        self.cardShadowView.alpha = 0.0;

        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [haptic impactOccurred];

        [UIView animateWithDuration:0.40
                              delay:0.0
             usingSpringWithDamping:0.90
              initialSpringVelocity:2.0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.cardShadowView.transform = CGAffineTransformIdentity;
            self.cardShadowView.alpha = 1.0;
        } completion:nil];

        [self scheduleAutoDismissTimerIfNeededWithToken:activeToken];
    });
}

- (void)scheduleAutoDismissTimerIfNeededWithToken:(NSUInteger)activeToken {
    [self.autoDismissTimer invalidate];
    self.autoDismissTimer = nil;
    if (self.currentDurationSeconds <= 0.1 || !self.isBannerVisible) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.autoDismissTimer = [NSTimer scheduledTimerWithTimeInterval:self.currentDurationSeconds repeats:NO block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.presentationToken != activeToken) return;
        [strongSelf dismissAnimated:YES];
    }];
}

- (void)dismissAnimated:(BOOL)animated {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.autoDismissTimer invalidate];
        self.autoDismissTimer = nil;

        if (!self.bannerWindow || !self.isBannerVisible) {
            return;
        }
        self.isBannerVisible = NO;
        self.bannerWindow.userInteractionEnabled = NO;
        NSUInteger tokenAtDismiss = self.presentationToken;

        void (^hideCleanup)(void) = ^{
            if (self.presentationToken == tokenAtDismiss && !self.isBannerVisible) {
                self.bannerWindow.hidden = YES;
                self.cardShadowView.transform = CGAffineTransformIdentity;
                self.cardShadowView.alpha = 1.0;
            }
        };

        if (!animated) {
            hideCleanup();
            return;
        }

        [UIView animateWithDuration:0.26
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.cardShadowView.transform = CGAffineTransformMakeTranslation(0.0, -115.0 - self.currentTopY);
            self.cardShadowView.alpha = 0.0;
        } completion:^(BOOL finished) {
            hideCleanup();
        }];
    });
}

#pragma mark - 按钮事件与上滑关闭手势

- (void)handleShareTapped {
    void (^action)(void) = [self.onShareBlock copy];
    self.onShareBlock = nil;
    self.onDeleteBlock = nil;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    [self dismissAnimated:YES];
    if (action) {
        action();
    }
}

- (void)handleDeleteTapped {
    void (^action)(void) = [self.onDeleteBlock copy];
    self.onShareBlock = nil;
    self.onDeleteBlock = nil;

    UINotificationFeedbackGenerator *haptic = [[UINotificationFeedbackGenerator alloc] init];
    [haptic notificationOccurred:UINotificationFeedbackTypeWarning];

    [self dismissAnimated:YES];
    if (action) {
        action();
    }
}

- (void)handlePanGesture:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.rotationContainerView];
    CGPoint velocity = [pan velocityInView:self.rotationContainerView];

    if (pan.state == UIGestureRecognizerStateBegan) {
        [self.autoDismissTimer invalidate];
        self.autoDismissTimer = nil;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        // 向上拖拽流畅跟随，向下轻微阻尼弹性
        CGFloat dy = translation.y < 0 ? translation.y : translation.y * 0.22;
        self.cardShadowView.transform = CGAffineTransformMakeTranslation(0.0, dy);
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        if (translation.y < -28.0 || velocity.y < -350.0) {
            self.onShareBlock = nil;
            self.onDeleteBlock = nil;
            [self dismissAnimated:YES];
        } else {
            [UIView animateWithDuration:0.35
                                  delay:0.0
                 usingSpringWithDamping:0.85
                  initialSpringVelocity:1.0
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                self.cardShadowView.transform = CGAffineTransformIdentity;
            } completion:nil];
            // 拖拽未达关闭阈值弹回后恢复自动收起定时器，避免弹窗永久滞留顶部
            [self scheduleAutoDismissTimerIfNeededWithToken:self.presentationToken];
        }
    }
}

@end
