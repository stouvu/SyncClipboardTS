#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SCTClipboardItemKind) {
    SCTClipboardItemKindEmpty = 0,
    SCTClipboardItemKindText = 1,
    SCTClipboardItemKindImage = 2,
    SCTClipboardItemKindFile = 3,
};

@interface SCTClipboardPayload : NSObject
@property (nonatomic, assign) SCTClipboardItemKind kind;
@property (nonatomic, copy, nullable) NSString *text;
@property (nonatomic, strong, nullable) NSData *pngData;
@property (nonatomic, copy, nullable) NSString *imageFileExtension;
@property (nonatomic, copy, nullable) NSArray<NSURL *> *fileURLs;
/// 本次异步提取文件所创建的独立暂存目录；调用方上传或跳过后负责统一删除清理
@property (nonatomic, strong, nullable) NSURL *stagingDirectoryURL;
/// 若文件因超出大小上限或读取失败被跳过，记录可读原因供日志和提示展示
@property (nonatomic, copy, nullable) NSString *skippedReason;
@property (nonatomic, assign) NSInteger changeCount;
@end

typedef void (^SCTPasteboardChangeHandler)(SCTClipboardPayload *payload);

@interface SCTPasteboardMonitor : NSObject

+ (instancetype)sharedMonitor NS_SWIFT_NAME(shared());

/// 单次同步文件大小的字节上限（用于流式物化前拦截超大文件，防止无效拷贝；0 表示不限制）
@property (nonatomic, assign) int64_t maxFileSizeBytes;

/// 剪贴板文件暂存父目录（默认使用系统临时目录；建议由 SyncEngine 设为共享 transfer_cache 目录）
@property (nonatomic, strong, nullable) NSURL *stagingParentDirectoryURL;

/// 启动系统剪贴板静默监听（基于 Darwin 通知 com.apple.pasteboard.notify.changed + 轻量级 changeCount 巡检）
- (void)startMonitoringWithHandler:(SCTPasteboardChangeHandler)handler NS_SWIFT_NAME(startMonitoring(_:));

/// 停止监听并取消所有进行中的异步文件提取任务
- (void)stopMonitoring NS_SWIFT_NAME(stopMonitoring());

/// 异步静默读取当前系统剪贴板内容（完整支持 NSItemProvider 流式物化系统「文件」App 及分享面板拷贝的文件；回调保证在主线程且恰好触发一次）
- (void)readCurrentPayloadAsync:(SCTPasteboardChangeHandler)completion NS_SWIFT_NAME(readCurrentPayloadAsync(_:));

/// 轻量同步读取当前剪贴板（仅用于轮询比对文本/图片哈希；检测到文件项时直接返回 kind=File 且绝不触发文件物化）
- (SCTClipboardPayload *)readLightweightPayloadForMatching NS_SWIFT_NAME(readLightweightPayloadForMatching());

/// 静默将纯文本写入系统剪贴板，并自动标记 changeCount 防止回环触发上传
- (BOOL)writeTextSilently:(NSString *)text NS_SWIFT_NAME(writeTextSilently(_:));

/// 静默将图片数据写入系统剪贴板，并自动标记 changeCount 防止回环触发上传
- (BOOL)writeImageDataSilently:(NSData *)imageData NS_SWIFT_NAME(writeImageDataSilently(_:));

@end

NS_ASSUME_NONNULL_END
