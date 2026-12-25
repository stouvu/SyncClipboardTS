#import "SCTOverlayIndicator.h"
#import <QuartzCore/QuartzCore.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <notify.h>

@interface UIScreen (SCTPrivate)
- (id)displayConfiguration;
- (CGRect)_referenceBounds;
@end

@protocol SCTRootSceneWindowInitProtocol <NSObject>
- (instancetype)initWithDisplayConfiguration:(id)displayConfig;
@end

@protocol SCTFBSOrientationUpdateProtocol <NSObject>
- (UIInterfaceOrientation)orientation;
@end

@protocol SCTFBSOrientationObserverProtocol <NSObject>
- (void)setHandler:(void (^)(id<SCTFBSOrientationUpdateProtocol> update))handler;
- (void)activeInterfaceOrientationWithCompletion:(void (^)(UIInterfaceOrientation orientation))completion;
- (UIInterfaceOrientation)activeInterfaceOrientation;
- (void)invalidate;
@end

// 动态注册继承自 UIRootSceneWindow 的完全触摸穿透窗口类（无需编译期链接私有库符号，且不干扰主程序键盘焦点）
static Class SCTGetOrCreatePassthroughRootWindowClass(void) {
    static Class passthroughCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class superCls = NSClassFromString(@"UIRootSceneWindow");
        if (!superCls) {
            superCls = [UIWindow class];
        }
        passthroughCls = objc_allocateClassPair(superCls, "SCTPassthroughRootWindow", 0);
        if (passthroughCls) {
            // 1. 触摸 100% 穿透，绝不拦截左下角手势或按钮点击
            IMP hitTestIMP = imp_implementationWithBlock(^UIView *(id _self, CGPoint point, UIEvent *event) {
                return nil;
            });
            class_addMethod(passthroughCls, @selector(hitTest:withEvent:), hitTestIMP, "@@:{CGPoint=dd}@");

            IMP pointInsideIMP = imp_implementationWithBlock(^BOOL(id _self, CGPoint point, UIEvent *event) {
                return NO;
            });
            class_addMethod(passthroughCls, @selector(pointInside:withEvent:), pointInsideIMP, "B@:{CGPoint=dd}@");

            // 2. 允许在安全/系统级合成层显示
            SEL secureSel = NSSelectorFromString(@"_shouldCreateContextAsSecure");
            IMP secureIMP = imp_implementationWithBlock(^BOOL(id _self) {
                return YES;
            });
            class_addMethod(passthroughCls, secureSel, secureIMP, "B@:");

            // 3. 不影响前台 App 状态栏样式，也不抢夺外接键盘/软键盘 KeyWindow 焦点
            SEL statusBarSel = NSSelectorFromString(@"_canAffectStatusBarAppearance");
            IMP noIMP = imp_implementationWithBlock(^BOOL(id _self) {
                return NO;
            });
            class_addMethod(passthroughCls, statusBarSel, noIMP, "B@:");

            SEL canBecomeKeySel = NSSelectorFromString(@"_canBecomeKeyWindow");
            class_addMethod(passthroughCls, canBecomeKeySel, noIMP, "B@:");

            objc_registerClassPair(passthroughCls);
        } else {
            passthroughCls = NSClassFromString(@"SCTPassthroughRootWindow") ?: superCls;
        }
    });
    return passthroughCls;
}

@interface SCTPassthroughRootViewController : UIViewController
@end

@interface SCTOverlayIndicator () {
    int _lockNotifyToken;
}
@property (nonatomic, strong, nullable) UIWindow *overlayWindow;
@property (nonatomic, strong, nullable) UIView *dotView;
@property (nonatomic, strong, nullable) id orientationObserver;

@property (nonatomic, assign) BOOL isEnabled;
@property (nonatomic, assign) BOOL followOrientation;
@property (nonatomic, assign) CGFloat offsetX;
@property (nonatomic, assign) CGFloat offsetY;
@property (nonatomic, assign) CGFloat diameter;
@property (nonatomic, assign) CGFloat maxOpacity;
@property (nonatomic, assign) BOOL hideWhenLocked;
@property (nonatomic, assign) BOOL isWarning;
@property (nonatomic, assign) BOOL isScreenLocked;
@property (nonatomic, assign) UIInterfaceOrientation currentOrientation;

- (void)handleOverlayLayoutChanged;
@end

@implementation SCTPassthroughRootViewController
- (void)loadView {
    UIScreen *screen = [UIScreen mainScreen];
    CGRect bounds = [screen respondsToSelector:@selector(_referenceBounds)] ? [screen _referenceBounds] : screen.bounds;
    if (CGRectIsEmpty(bounds)) {
        bounds = screen.bounds;
    }
    UIView *v = [[UIView alloc] initWithFrame:bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = [UIColor clearColor];
    v.userInteractionEnabled = NO;
    self.view = v;
}
- (BOOL)_canShowWhileLocked {
    return YES;
}
- (BOOL)shouldAutorotate {
    return NO;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [[SCTOverlayIndicator sharedIndicator] handleOverlayLayoutChanged];
}
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [[SCTOverlayIndicator sharedIndicator] handleOverlayLayoutChanged];
    }];
}
@end

@implementation SCTOverlayIndicator

+ (instancetype)sharedIndicator {
    static SCTOverlayIndicator *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[SCTOverlayIndicator alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lockNotifyToken = NOTIFY_TOKEN_INVALID;
        _offsetX = 18.0;
        _offsetY = 18.0;
        _diameter = 8.0;
        _maxOpacity = 0.85;
        _followOrientation = YES;
        _hideWhenLocked = YES;
        _currentOrientation = UIInterfaceOrientationPortrait;
        [self setupLockStateObserver];
        [self setupSystemOrientationObserver];
        [self setupForegroundOrientationNotifications];
        _currentOrientation = [self resolveCurrentOrientation];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_lockNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(_lockNotifyToken);
        _lockNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if ([self.orientationObserver respondsToSelector:@selector(invalidate)]) {
        [self.orientationObserver invalidate];
    }
}

- (void)setupLockStateObserver {
    __weak typeof(self) weakSelf = self;
    notify_register_dispatch("com.apple.springboard.lockstate", &_lockNotifyToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        weakSelf.isScreenLocked = (state != 0);
        [weakSelf refreshVisibilityAndAnimation];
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
        UIInterfaceOrientation anySceneOri = UIInterfaceOrientationUnknown;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            UIInterfaceOrientation ori = ws.interfaceOrientation;
            if (ori == UIInterfaceOrientationUnknown) continue;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                return ori;
            }
            if (anySceneOri == UIInterfaceOrientationUnknown) {
                anySceneOri = ori;
            }
        }
        if (anySceneOri != UIInterfaceOrientationUnknown) {
            return anySceneOri;
        }
    }
    return UIInterfaceOrientationUnknown;
}

- (UIInterfaceOrientation)resolveCurrentOrientation {
    // 1. 前台时优先使用当前活跃 UIWindowScene 的真实界面方向（同步、零延迟）
    UIInterfaceOrientation sceneOri = [self activeForegroundSceneOrientation];
    if (sceneOri != UIInterfaceOrientationUnknown) {
        return sceneOri;
    }

    // 2. 后台或 Scene 尚未激活时，尝试同步查询 FBSOrientationObserver
    if (self.orientationObserver && [self.orientationObserver respondsToSelector:@selector(activeInterfaceOrientation)]) {
        UIInterfaceOrientation fbsOri = [(id<SCTFBSOrientationObserverProtocol>)self.orientationObserver activeInterfaceOrientation];
        if (fbsOri != UIInterfaceOrientationUnknown) {
            return fbsOri;
        }
    }

    // 3. 回退到最近一次观测到的有效方向
    if (self.currentOrientation != UIInterfaceOrientationUnknown) {
        return self.currentOrientation;
    }
    return UIInterfaceOrientationPortrait;
}

- (void)setupForegroundOrientationNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(handleOrientationOrSceneNotification:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleOrientationOrSceneNotification:) name:UIDeviceOrientationDidChangeNotification object:nil];
    if (@available(iOS 13.0, *)) {
        [nc addObserver:self selector:@selector(handleOrientationOrSceneNotification:) name:UISceneDidActivateNotification object:nil];
    }
}

- (void)refreshOrientation {
    dispatch_block_t work = ^{
        UIInterfaceOrientation resolved = [self resolveCurrentOrientation];
        if (resolved != UIInterfaceOrientationUnknown && resolved != self.currentOrientation) {
            self.currentOrientation = resolved;
            [self updateDotFrameAnimated:YES];
        } else {
            [self updateDotFrameAnimated:NO];
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)handleOrientationOrSceneNotification:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshOrientation];
    });
}

- (void)handleOverlayLayoutChanged {
    if (!self.overlayWindow || !self.dotView) return;
    UIInterfaceOrientation resolved = [self resolveCurrentOrientation];
    if (resolved != UIInterfaceOrientationUnknown) {
        self.currentOrientation = resolved;
    }
    [self updateDotFrameAnimated:NO];
}

- (void)setupSystemOrientationObserver {
    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
    Class obsCls = NSClassFromString(@"FBSOrientationObserver");
    if (obsCls) {
        id<SCTFBSOrientationObserverProtocol> obs = [[obsCls alloc] init];
        __weak typeof(self) weakSelf = self;
        if ([obs respondsToSelector:@selector(setHandler:)]) {
            [obs setHandler:^(id<SCTFBSOrientationUpdateProtocol> update) {
                if ([update respondsToSelector:@selector(orientation)]) {
                    UIInterfaceOrientation ori = [update orientation];
                    if (ori != UIInterfaceOrientationUnknown) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            __strong typeof(weakSelf) strongSelf = weakSelf;
                            if (!strongSelf) return;
                            if (strongSelf.currentOrientation != ori) {
                                strongSelf.currentOrientation = ori;
                                [strongSelf updateDotFrameAnimated:YES];
                            }
                        });
                    }
                }
            }];
        }
        if ([obs respondsToSelector:@selector(activeInterfaceOrientationWithCompletion:)]) {
            [obs activeInterfaceOrientationWithCompletion:^(UIInterfaceOrientation orientation) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) return;
                    // 前台优先以 UIWindowScene.interfaceOrientation 为准，避免启动初期异步回调覆盖真实前台方向
                    UIInterfaceOrientation sceneOri = [strongSelf activeForegroundSceneOrientation];
                    UIInterfaceOrientation target = (sceneOri != UIInterfaceOrientationUnknown) ? sceneOri : orientation;
                    if (target != UIInterfaceOrientationUnknown && strongSelf.currentOrientation != target) {
                        strongSelf.currentOrientation = target;
                        [strongSelf updateDotFrameAnimated:NO];
                    }
                });
            }];
        }
        self.orientationObserver = obs;
    }
}

- (void)ensureOverlayWindowCreated {
    if (self.overlayWindow) return;

    Class winCls = SCTGetOrCreatePassthroughRootWindowClass();
    UIScreen *screen = [UIScreen mainScreen];
    CGRect refBounds = [screen respondsToSelector:@selector(_referenceBounds)] ? [screen _referenceBounds] : screen.bounds;
    if (CGRectIsEmpty(refBounds)) {
        refBounds = screen.bounds;
    }

    UIWindow *win = nil;
    if ([winCls instancesRespondToSelector:@selector(initWithDisplayConfiguration:)] &&
        [screen respondsToSelector:@selector(displayConfiguration)]) {
        id displayCfg = [screen displayConfiguration];
        win = [(id<SCTRootSceneWindowInitProtocol>)[winCls alloc] initWithDisplayConfiguration:displayCfg];
        win.frame = refBounds;
    } else {
        win = [[winCls alloc] initWithFrame:refBounds];
    }

    win.backgroundColor = [UIColor clearColor];
    win.userInteractionEnabled = NO;
    win.opaque = NO;
    win.windowLevel = UIWindowLevelStatusBar + 500.0;
    win.rootViewController = [[SCTPassthroughRootViewController alloc] init];

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.diameter, self.diameter)];
    dot.userInteractionEnabled = NO;
    dot.layer.cornerRadius = self.diameter / 2.0;
    dot.layer.shadowOffset = CGSizeZero;
    dot.layer.shadowRadius = 4.5;
    dot.layer.shadowOpacity = 0.75;
    dot.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:dot.bounds].CGPath;

    // 直接挂在 overlayWindow 上，保证 dotView.superview 与 overlayWindow.bounds 完全同坐标系
    [win addSubview:dot];
    self.overlayWindow = win;
    self.dotView = dot;

    UIInterfaceOrientation resolved = [self resolveCurrentOrientation];
    if (resolved != UIInterfaceOrientationUnknown) {
        self.currentOrientation = resolved;
    }

    [self applyDotAppearance];
    [self updateDotFrameAnimated:NO];
}

- (void)applyEnabled:(BOOL)enabled
   followOrientation:(BOOL)followOrientation
             offsetX:(CGFloat)offsetX
             offsetY:(CGFloat)offsetY
            diameter:(CGFloat)diameter
          maxOpacity:(CGFloat)maxOpacity
      hideWhenLocked:(BOOL)hideWhenLocked {
    dispatch_block_t work = ^{
        self.isEnabled = enabled;
        self.followOrientation = followOrientation;
        self.offsetX = offsetX;
        self.offsetY = offsetY;
        self.diameter = MAX(4.0, MIN(32.0, diameter));
        self.maxOpacity = MAX(0.15, MIN(1.0, maxOpacity));
        self.hideWhenLocked = hideWhenLocked;

        if (!enabled) {
            if (self.overlayWindow) {
                [self.dotView.layer removeAllAnimations];
                self.overlayWindow.hidden = YES;
            }
            return;
        }

        [self ensureOverlayWindowCreated];
        UIInterfaceOrientation resolved = [self resolveCurrentOrientation];
        if (resolved != UIInterfaceOrientationUnknown) {
            self.currentOrientation = resolved;
        }
        [self applyDotAppearance];
        [self updateDotFrameAnimated:NO];
        [self refreshVisibilityAndAnimation];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)setWarningState:(BOOL)isWarning {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isWarning == isWarning) return;
        self.isWarning = isWarning;
        [self applyDotAppearance];
    });
}

- (void)pulseSyncFlash {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isEnabled || !self.dotView || self.overlayWindow.hidden) return;
        CABasicAnimation *flash = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        flash.fromValue = @1.0;
        flash.toValue = @1.65;
        flash.duration = 0.18;
        flash.autoreverses = YES;
        flash.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [self.dotView.layer addAnimation:flash forKey:@"sctSyncPulse"];
    });
}

- (void)applyDotAppearance {
    if (!self.dotView) return;
    // 正常存活为柔和翠绿色 (#30D158)，连接异常为柔和琥珀色 (#FF9F0A)
    UIColor *color = self.isWarning
        ? [UIColor colorWithRed:1.00 green:0.62 blue:0.04 alpha:1.0]
        : [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];

    self.dotView.backgroundColor = color;
    self.dotView.layer.cornerRadius = self.diameter / 2.0;
    self.dotView.layer.shadowColor = color.CGColor;
}

- (void)updateDotFrameAnimated:(BOOL)animated {
    if (!self.overlayWindow || !self.dotView) return;

    CGRect winBounds = self.overlayWindow.bounds;
    CGFloat W = winBounds.size.width;
    CGFloat H = winBounds.size.height;
    if (W <= 0 || H <= 0) return;

    CGFloat d = self.diameter;
    CGFloat r = d / 2.0;
    CGFloat dx = self.offsetX;
    CGFloat dy = self.offsetY;

    // 判断 overlayWindow 当前是否处于未旋转的物理参考坐标系
    UIScreen *screen = self.overlayWindow.screen ?: [UIScreen mainScreen];
    BOOL hasRefBounds = [screen respondsToSelector:@selector(_referenceBounds)];
    CGRect refBounds = hasRefBounds ? [screen _referenceBounds] : CGRectZero;
    BOOL isIdentityTransform = CGAffineTransformIsIdentity(self.overlayWindow.transform) &&
                               CATransform3DIsIdentity(self.overlayWindow.layer.transform);
    BOOL isWindowInFixedRefSpace = NO;
    if (hasRefBounds && !CGRectIsEmpty(refBounds)) {
        BOOL matchesRefSize = (fabs(W - refBounds.size.width) < 1.0 &&
                               fabs(H - refBounds.size.height) < 1.0);
        isWindowInFixedRefSpace = isIdentityTransform && matchesRefSize;
    } else {
        isWindowInFixedRefSpace = isIdentityTransform && (W <= H);
    }

    CGPoint center = CGPointMake(dx + r, H - dy - r);

    if (self.followOrientation && isWindowInFixedRefSpace) {
        switch (self.currentOrientation) {
            case UIInterfaceOrientationPortraitUpsideDown:
                center = CGPointMake(W - dx - r, dy + r);
                break;
            case UIInterfaceOrientationLandscapeRight:
                // 设备逆时针转 90°（顶部朝左，底部朝右），物理左上角对应当前视觉左下角
                center = CGPointMake(dy + r, dx + r);
                break;
            case UIInterfaceOrientationLandscapeLeft:
                // 设备顺时针转 90°（顶部朝右，底部朝左），物理右下角对应当前视觉左下角
                center = CGPointMake(W - dy - r, H - dx - r);
                break;
            case UIInterfaceOrientationPortrait:
            default:
                center = CGPointMake(dx + r, H - dy - r);
                break;
        }
    }

    // 边界钳制，防止滑块调过大超出屏幕不可见
    center.x = MAX(r + 2.0, MIN(W - r - 2.0, center.x));
    center.y = MAX(r + 2.0, MIN(H - r - 2.0, center.y));

    void (^updateBlock)(void) = ^{
        CGRect dotBounds = CGRectMake(0, 0, d, d);
        self.dotView.bounds = dotBounds;
        self.dotView.layer.cornerRadius = r;
        self.dotView.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:dotBounds].CGPath;
        self.dotView.center = center;
    };

    if (animated) {
        [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:updateBlock completion:nil];
    } else {
        updateBlock();
    }
}

- (void)refreshVisibilityAndAnimation {
    if (!self.overlayWindow || !self.dotView) return;

    BOOL shouldShow = self.isEnabled && !(self.hideWhenLocked && self.isScreenLocked);
    if (!shouldShow) {
        [self.dotView.layer removeAnimationForKey:@"sctBreathingOpacity"];
        [self.dotView.layer removeAnimationForKey:@"sctBreathingScale"];
        self.overlayWindow.hidden = YES;
        return;
    }

    self.overlayWindow.hidden = NO;
    [self startBreathingAnimation];
}

- (void)startBreathingAnimation {
    if (!self.dotView) return;
    [self.dotView.layer removeAnimationForKey:@"sctBreathingOpacity"];
    [self.dotView.layer removeAnimationForKey:@"sctBreathingScale"];

    // 缓慢呼吸透明度变化（完全由 GPU / RenderServer 驱动，后台 0% CPU 占用）
    CABasicAnimation *opacityAnim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    opacityAnim.fromValue = @(self.maxOpacity * 0.25);
    opacityAnim.toValue = @(self.maxOpacity);
    opacityAnim.duration = 2.4;
    opacityAnim.autoreverses = YES;
    opacityAnim.repeatCount = HUGE_VALF;
    opacityAnim.removedOnCompletion = NO;
    opacityAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];

    CABasicAnimation *scaleAnim = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scaleAnim.fromValue = @0.88;
    scaleAnim.toValue = @1.06;
    scaleAnim.duration = 2.4;
    scaleAnim.autoreverses = YES;
    scaleAnim.repeatCount = HUGE_VALF;
    scaleAnim.removedOnCompletion = NO;
    scaleAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];

    [self.dotView.layer addAnimation:opacityAnim forKey:@"sctBreathingOpacity"];
    [self.dotView.layer addAnimation:scaleAnim forKey:@"sctBreathingScale"];
}

@end
