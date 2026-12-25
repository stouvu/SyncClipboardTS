#import "SCTKeepAliveRuntime.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#include <dlfcn.h>
#include <notify.h>
#include <unistd.h>
#include <objc/message.h>

@protocol SCTFGOpenOptionsProtocol <NSObject>
+ (instancetype)optionsWithDictionary:(NSDictionary *)dictionary;
@end

@protocol SCTFGOpenServiceProtocol <NSObject>
+ (instancetype)serviceWithDefaultShellEndpoint;
- (void)openApplication:(NSString *)bundleID
            withOptions:(id)options
             completion:(void (^)(id _Nullable process, NSError * _Nullable error))completion;
@end

@protocol SCTLSWorkspaceProtocol <NSObject>
+ (instancetype)defaultWorkspace;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end

// XNU memorystatus 常量定义
#define MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK 5
#define MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT      6

typedef int (*sct_memorystatus_control_fn)(uint32_t command, int32_t pid, uint32_t flags, void * _Nullable buffer, size_t buffersize);
typedef void (*sct_FBSystemShellInitialize_fn)(id _Nullable block);

void SCTElevateJetsamLimits(void) {
    sct_memorystatus_control_fn memCtl = (sct_memorystatus_control_fn)dlsym(RTLD_DEFAULT, "memorystatus_control");
    if (memCtl) {
        pid_t pid = getpid();
        // 将后台驻留内存上限提升至 384MB，避免 iPad 多任务切换或大型应用运行时被 Jetsam 回收
        memCtl(MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT, pid, 384, NULL, 0);
        memCtl(MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK, pid, 384, NULL, 0);
    }
}

void SCTInitializeFrontBoardSystemShell(void) {
    void *fbHandle = dlopen("/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard", RTLD_NOW);
    if (fbHandle) {
        sct_FBSystemShellInitialize_fn initFn = (sct_FBSystemShellInitialize_fn)dlsym(fbHandle, "FBSystemShellInitialize");
        if (initFn) {
            // 参考 ImmortalizerTS：向 runningboardd 注册 FBSystemShell 断言，切后台及锁屏永不挂起
            initFn(nil);
        }
    }
}

@interface SCTKeepAliveRuntime ()
@property (nonatomic, strong, nullable) AVAudioPlayer *silentPlayer;
@property (nonatomic, assign) BOOL audioEnabled;
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTask;
@end

@implementation SCTKeepAliveRuntime

+ (instancetype)sharedRuntime {
    static SCTKeepAliveRuntime *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[SCTKeepAliveRuntime alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bgTask = UIBackgroundTaskInvalid;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAudioInterruption:)
                                                     name:AVAudioSessionInterruptionNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidEnterBackground)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
    }
    return self;
}

- (void)handleAppDidEnterBackground {
    UIApplication *app = [UIApplication sharedApplication];
    if (self.bgTask != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:self.bgTask];
        self.bgTask = UIBackgroundTaskInvalid;
    }
    __weak typeof(self) weakSelf = self;
    self.bgTask = [app beginBackgroundTaskWithName:@"SCTSyncKeepAlive" expirationHandler:^{
        if (weakSelf.bgTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:weakSelf.bgTask];
            weakSelf.bgTask = UIBackgroundTaskInvalid;
        }
    }];
}

- (void)setSilentAudioKeepAliveEnabled:(BOOL)enabled {
    BOOL wasActive = self.audioEnabled || (self.silentPlayer != nil);
    self.audioEnabled = enabled;
    if (!enabled) {
        if (!wasActive) {
            return;
        }
        if (self.silentPlayer) {
            [self.silentPlayer stop];
            self.silentPlayer = nil;
        }
        [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
        return;
    }

    if (self.silentPlayer.isPlaying) {
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:nil];
    [session setActive:YES error:nil];

    NSData *wavData = [self generateOneSecondSilentWavData];
    NSError *err = nil;
    AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:wavData error:&err];
    if (player && !err) {
        player.numberOfLoops = -1;
        player.volume = 0.0;
        [player prepareToPlay];
        [player play];
        self.silentPlayer = player;
    }
}

- (void)handleAudioInterruption:(NSNotification *)note {
    if (!self.audioEnabled) return;
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (typeNum.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        [self.silentPlayer play];
    }
}

/// 纯内存构造 1 秒 8000Hz 16-bit 单声道全零静音 WAV，无需外部音频资源文件
- (NSData *)generateOneSecondSilentWavData {
    uint32_t sampleRate = 8000;
    uint16_t numChannels = 1;
    uint16_t bitsPerSample = 16;
    uint32_t dataSize = sampleRate * numChannels * (bitsPerSample / 8);
    uint32_t riffChunkSize = 36 + dataSize;
    uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
    uint16_t blockAlign = numChannels * (bitsPerSample / 8);
    uint32_t fmtSize = 16;
    uint16_t audioFormat = 1; // PCM

    NSMutableData *wav = [NSMutableData dataWithCapacity:(44 + dataSize)];
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&riffChunkSize length:4];
    [wav appendBytes:"WAVE" length:4];
    [wav appendBytes:"fmt " length:4];
    [wav appendBytes:&fmtSize length:4];
    [wav appendBytes:&audioFormat length:2];
    [wav appendBytes:&numChannels length:2];
    [wav appendBytes:&sampleRate length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&blockAlign length:2];
    [wav appendBytes:&bitsPerSample length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataSize length:4];
    [wav increaseLengthBy:dataSize]; // 全零静音采样
    return wav;
}

- (int)registerDarwinNotification:(NSString *)name handler:(void (^)(void))handler {
    if (!name.length || !handler) return NOTIFY_TOKEN_INVALID;
    int token = NOTIFY_TOKEN_INVALID;
    notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int t) {
        handler();
    });
    return token;
}

- (void)postDarwinNotification:(NSString *)name {
    if (!name.length) return;
    notify_post(name.UTF8String);
}

- (void)activateAppToForegroundWithCompletion:(void (^ _Nullable)(BOOL success))completion {
    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    if (!bundleID.length) {
        if (completion) completion(NO);
        return;
    }

    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
    Class svcCls = NSClassFromString(@"FBSOpenApplicationService");
    Class optCls = NSClassFromString(@"FBSOpenApplicationOptions");

    if (svcCls && optCls &&
        [svcCls respondsToSelector:@selector(serviceWithDefaultShellEndpoint)] &&
        [optCls respondsToSelector:@selector(optionsWithDictionary:)]) {
        id options = [(id<SCTFGOpenOptionsProtocol>)optCls optionsWithDictionary:@{}];
        id<SCTFGOpenServiceProtocol> service = [(id<SCTFGOpenServiceProtocol>)svcCls serviceWithDefaultShellEndpoint];
        if (service) {
            [service openApplication:bundleID withOptions:options completion:^(id _Nullable process, NSError * _Nullable error) {
                BOOL ok = (error == nil);
                if (!ok) {
                    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
                    if (wsCls && [wsCls respondsToSelector:@selector(defaultWorkspace)]) {
                        id<SCTLSWorkspaceProtocol> ws = [(id<SCTLSWorkspaceProtocol>)wsCls defaultWorkspace];
                        if ([ws respondsToSelector:@selector(openApplicationWithBundleID:)]) {
                            ok = [ws openApplicationWithBundleID:bundleID];
                        }
                    }
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(ok);
                });
            }];
            return;
        }
    }

    BOOL fallbackOK = NO;
    Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
    if (wsCls && [wsCls respondsToSelector:@selector(defaultWorkspace)]) {
        id<SCTLSWorkspaceProtocol> ws = [(id<SCTLSWorkspaceProtocol>)wsCls defaultWorkspace];
        if ([ws respondsToSelector:@selector(openApplicationWithBundleID:)]) {
            fallbackOK = [ws openApplicationWithBundleID:bundleID];
        }
    }
    if (completion) completion(fallbackOK);
}

@end
