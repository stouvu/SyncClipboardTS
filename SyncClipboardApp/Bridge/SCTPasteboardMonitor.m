#import "SCTPasteboardMonitor.h"
#import <ImageIO/ImageIO.h>
#include <notify.h>

static BOOL SCTDetectImageMetadata(NSData *data, NSString * _Nullable * _Nullable outUTI, NSUInteger * _Nullable outFrameCount) {
    if (!data || data.length == 0) {
        return NO;
    }
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        return NO;
    }
    size_t count = CGImageSourceGetCount(source);
    if (count == 0) {
        CFRelease(source);
        return NO;
    }
    CFStringRef cfType = CGImageSourceGetType(source);
    if (outUTI) {
        *outUTI = cfType ? [(__bridge NSString *)cfType copy] : nil;
    }
    if (outFrameCount) {
        *outFrameCount = (NSUInteger)count;
    }
    CFRelease(source);
    return YES;
}

static BOOL SCTIsPassthroughPasteboardImageUTI(NSString * _Nullable uti) {
    if (!uti || uti.length == 0) {
        return NO;
    }
    static NSSet<NSString *> *supportedUTIs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        supportedUTIs = [NSSet setWithObjects:
                         @"public.png",
                         @"com.compuserve.gif",
                         @"public.jpeg",
                         @"org.webmproject.webp",
                         @"public.heic",
                         @"public.tiff",
                         nil];
    });
    return [supportedUTIs containsObject:uti.lowercaseString];
}

@implementation SCTClipboardPayload
@end

@interface SCTPasteboardMonitor () {
    int _darwinNotifyToken;
    BOOL _isMonitoring;
    BOOL _isWritingSelf;
}
@property (nonatomic, copy, nullable) SCTPasteboardChangeHandler changeHandler;
@property (nonatomic, assign) NSInteger lastObservedChangeCount;
@property (nonatomic, assign) NSInteger lastSelfWrittenChangeCount;
@property (nonatomic, strong, nullable) dispatch_source_t fallbackTimer;
@end

@implementation SCTPasteboardMonitor

+ (instancetype)sharedMonitor {
    static SCTPasteboardMonitor *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SCTPasteboardMonitor alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _darwinNotifyToken = NOTIFY_TOKEN_INVALID;
        _lastObservedChangeCount = [UIPasteboard generalPasteboard].changeCount;
        _lastSelfWrittenChangeCount = -1;
        _isWritingSelf = NO;
    }
    return self;
}

- (void)startMonitoringWithHandler:(SCTPasteboardChangeHandler)handler {
    self.changeHandler = handler;
    if (_isMonitoring) {
        return;
    }
    _isMonitoring = YES;
    _lastObservedChangeCount = [UIPasteboard generalPasteboard].changeCount;

    __weak typeof(self) weakSelf = self;

    // 1. 订阅 iOS 系统剪贴板变更 Darwin 广播（零轮询开销，毫秒级触发）
    notify_register_dispatch(
        "com.apple.pasteboard.notify.changed",
        &_darwinNotifyToken,
        dispatch_get_main_queue(),
        ^(int token) {
            [weakSelf checkPasteboardIfNeeded];
        }
    );

    // 2. 低频轻量兜底检查整数 changeCount（主路径已有 Darwin 广播毫秒级触发，10 秒轮询 + 2 秒容差大幅减少主线程唤醒）
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), 10 * NSEC_PER_SEC, (uint64_t)(2.0 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf checkPasteboardIfNeeded];
    });
    self.fallbackTimer = timer;
    dispatch_resume(timer);
}

- (void)stopMonitoring {
    _isMonitoring = NO;
    if (_darwinNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(_darwinNotifyToken);
        _darwinNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.fallbackTimer) {
        dispatch_source_cancel(self.fallbackTimer);
        self.fallbackTimer = nil;
    }
}

- (void)checkPasteboardIfNeeded {
    if (_isWritingSelf) {
        return;
    }
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    NSInteger currentCount = pb.changeCount;
    if (currentCount == self.lastObservedChangeCount) {
        return;
    }
    self.lastObservedChangeCount = currentCount;

    // 精准过滤由本程序静默写入剪贴板引发的回环变更（不使用全局时间窗，避免吞掉用户紧随其后的主动复制）
    if (currentCount == self.lastSelfWrittenChangeCount) {
        return;
    }

    SCTClipboardPayload *payload = [self readCurrentPayload];
    if (payload.kind != SCTClipboardItemKindEmpty && self.changeHandler) {
        self.changeHandler(payload);
    }
}

- (SCTClipboardPayload *)readCurrentPayload {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    SCTClipboardPayload *payload = [[SCTClipboardPayload alloc] init];
    payload.changeCount = pb.changeCount;
    payload.kind = SCTClipboardItemKindEmpty;

    // 先仅拉取轻量 UTI 类型元数据（不拷贝实际内容字节），避免对大图片/富文本触发冗余跨进程反序列化
    NSArray<NSArray<NSString *> *> *itemTypeSets = [pb pasteboardTypesForItemSet:nil];
    NSArray<NSString *> *firstItemTypes = itemTypeSets.firstObject ?: (pb.pasteboardTypes ?: @[]);

    BOOL hasFileURLType = NO;
    for (NSArray<NSString *> *typeList in itemTypeSets) {
        if ([typeList containsObject:@"public.file-url"]) {
            hasFileURLType = YES;
            break;
        }
    }
    if (!hasFileURLType && [firstItemTypes containsObject:@"public.file-url"]) {
        hasFileURLType = YES;
    }

    // 0. 仅当元数据明确包含 public.file-url 时才读取文件项，兼容 iPadOS 文件 App 复制单个/多个文件
    if (hasFileURLType) {
        NSMutableArray<NSURL *> *resolvedFiles = [NSMutableArray array];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSDictionary<NSString *, id> *> *allItems = pb.items;
        for (NSDictionary<NSString *, id> *item in allItems) {
            id rawFileVal = item[@"public.file-url"];
            if (!rawFileVal) continue;
            NSURL *candidateURL = nil;
            if ([rawFileVal isKindOfClass:[NSURL class]]) {
                candidateURL = (NSURL *)rawFileVal;
            } else if ([rawFileVal isKindOfClass:[NSData class]]) {
                NSString *urlStr = [[NSString alloc] initWithData:(NSData *)rawFileVal encoding:NSUTF8StringEncoding];
                if (urlStr.length > 0) {
                    candidateURL = [NSURL URLWithString:urlStr];
                }
            } else if ([rawFileVal isKindOfClass:[NSString class]]) {
                candidateURL = [NSURL URLWithString:(NSString *)rawFileVal];
            }
            if (candidateURL && candidateURL.isFileURL && candidateURL.path.length > 0 && [fm fileExistsAtPath:candidateURL.path]) {
                [resolvedFiles addObject:candidateURL];
            }
        }
        if (resolvedFiles.count > 0) {
            payload.kind = SCTClipboardItemKindFile;
            payload.fileURLs = [resolvedFiles copy];
            return payload;
        }
    }

    // 判断首个剪贴板项的类型优先级（区分纯图片复制与带富文本的字符串复制）
    BOOL hasTextKey = NO;
    BOOL hasImageKey = NO;
    for (NSString *uti in firstItemTypes) {
        NSString *lower = uti.lowercaseString;
        if ([lower containsString:@"utf8"] || [lower containsString:@"text"] || [lower containsString:@"string"] || [lower isEqualToString:@"public.url"]) {
            hasTextKey = YES;
        }
        if ([lower containsString:@"png"] || [lower containsString:@"jpeg"] || [lower containsString:@"tiff"] || [lower containsString:@"image"] || [lower containsString:@"heic"] || [lower containsString:@"gif"] || [lower containsString:@"webp"]) {
            hasImageKey = YES;
        }
    }

    // 若包含图片且不含普通文本（例如截图、相册复制图片、网页右键复制图片），优先保留原始动图/无损字节
    if ((hasImageKey && !hasTextKey) || (pb.hasImages && !pb.hasStrings)) {
        NSString *ext = nil;
        NSData *imgData = [self extractBestImageDataFromPasteboard:pb availableTypes:firstItemTypes outExtension:&ext];
        if (imgData.length > 0) {
            payload.kind = SCTClipboardItemKindImage;
            payload.pngData = imgData;
            payload.imageFileExtension = ext ?: @"png";
            return payload;
        }
    }

    // 读取文本（兼容 URL 类型的剪贴板）
    NSString *str = pb.string;
    if ((!str || str.length == 0) && pb.hasURLs && pb.URL) {
        str = pb.URL.absoluteString;
    }
    if (str.length > 0) {
        payload.kind = SCTClipboardItemKindText;
        payload.text = str;
        return payload;
    }

    // 兜底：若文本为空但仍有图片（如富文本容器内仅有单张图片）
    if (pb.hasImages) {
        NSString *ext = nil;
        NSData *imgData = [self extractBestImageDataFromPasteboard:pb availableTypes:firstItemTypes outExtension:&ext];
        if (imgData.length > 0) {
            payload.kind = SCTClipboardItemKindImage;
            payload.pngData = imgData;
            payload.imageFileExtension = ext ?: @"png";
            return payload;
        }
    }

    return payload;
}

- (nullable NSData *)extractBestImageDataFromPasteboard:(UIPasteboard *)pb
                                         availableTypes:(NSArray<NSString *> *)availableTypes
                                           outExtension:(NSString * _Nullable * _Nullable)outExt {
    NSSet<NSString *> *typeSet = [NSSet setWithArray:availableTypes ?: @[]];
    BOOL checkAll = (typeSet.count == 0);

    NSData *pngData = nil;
    BOOL pngValid = NO;
    if (checkAll || [typeSet containsObject:@"public.png"]) {
        pngData = [pb dataForPasteboardType:@"public.png"];
        NSUInteger pngFrames = 0;
        pngValid = SCTDetectImageMetadata(pngData, NULL, &pngFrames);
        if (pngValid && pngFrames > 1) {
            if (outExt) *outExt = @"png";
            return pngData;
        }
    }

    if (checkAll || [typeSet containsObject:@"com.compuserve.gif"]) {
        NSData *gifData = [pb dataForPasteboardType:@"com.compuserve.gif"];
        if (SCTDetectImageMetadata(gifData, NULL, NULL)) {
            if (outExt) *outExt = @"gif";
            return gifData;
        }
    }

    NSData *webpData = nil;
    BOOL webpValid = NO;
    if (checkAll || [typeSet containsObject:@"org.webmproject.webp"]) {
        webpData = [pb dataForPasteboardType:@"org.webmproject.webp"];
        NSUInteger webpFrames = 0;
        webpValid = SCTDetectImageMetadata(webpData, NULL, &webpFrames);
        if (webpValid && webpFrames > 1) {
            if (outExt) *outExt = @"webp";
            return webpData;
        }
    }

    if (pngValid) {
        if (outExt) *outExt = @"png";
        return pngData;
    }
    if (webpValid) {
        if (outExt) *outExt = @"webp";
        return webpData;
    }

    if (checkAll || [typeSet containsObject:@"public.jpeg"]) {
        NSData *jpegData = [pb dataForPasteboardType:@"public.jpeg"];
        if (SCTDetectImageMetadata(jpegData, NULL, NULL)) {
            if (outExt) *outExt = @"jpg";
            return jpegData;
        }
    }

    UIImage *img = pb.image;
    NSData *fallbackPNG = img ? UIImagePNGRepresentation(img) : nil;
    if (fallbackPNG.length > 0) {
        if (outExt) *outExt = @"png";
        return fallbackPNG;
    }
    return nil;
}

- (BOOL)writeTextSilently:(NSString *)text {
    if (!text) return NO;
    __block BOOL ok = NO;
    void (^work)(void) = ^{
        self->_isWritingSelf = YES;
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        pb.string = text;
        NSInteger afterCount = pb.changeCount;
        self.lastSelfWrittenChangeCount = afterCount;
        self.lastObservedChangeCount = afterCount;
        self->_isWritingSelf = NO;
        ok = YES;
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return ok;
}

- (BOOL)writeImageDataSilently:(NSData *)imageData {
    if (!imageData || imageData.length == 0) return NO;

    NSString *detectedUTI = nil;
    NSUInteger frameCount = 0;
    BOOL validSource = SCTDetectImageMetadata(imageData, &detectedUTI, &frameCount);

    NSString *pasteboardType = nil;
    NSData *dataToWrite = nil;

    if (validSource && SCTIsPassthroughPasteboardImageUTI(detectedUTI)) {
        // 原生支持的格式（含 APNG/PNG、GIF、WebP、JPEG、HEIC、TIFF）直接无损透传字节流，防止 UIImage 解码丢失动图帧
        pasteboardType = detectedUTI;
        dataToWrite = imageData;
    } else {
        UIImage *image = [UIImage imageWithData:imageData];
        if (!image) return NO;
        NSData *pngData = UIImagePNGRepresentation(image);
        if (!pngData || pngData.length == 0) return NO;
        pasteboardType = @"public.png";
        dataToWrite = pngData;
    }

    __block BOOL ok = NO;
    void (^work)(void) = ^{
        self->_isWritingSelf = YES;
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        pb.items = @[@{ pasteboardType: dataToWrite }];
        NSInteger afterCount = pb.changeCount;
        self.lastSelfWrittenChangeCount = afterCount;
        self.lastObservedChangeCount = afterCount;
        self->_isWritingSelf = NO;
        ok = YES;
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return ok;
}

@end
