#import "SCTPasteboardMonitor.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <notify.h>

static const NSTimeInterval kSCTItemProviderTimeoutSeconds = 20.0;
static const NSUInteger kSCTMaxDirectoryEntryScan = 5000;

#pragma mark - 图像与格式辅助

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

static NSString *SCTFormatByteSize(int64_t bytes) {
    if (bytes < 1024) {
        return [NSString stringWithFormat:@"%lld B", bytes];
    }
    double kb = (double)bytes / 1024.0;
    if (kb < 1024.0) {
        return [NSString stringWithFormat:@"%.1f KB", kb];
    }
    double mb = kb / 1024.0;
    if (mb < 1024.0) {
        return [NSString stringWithFormat:@"%.2f MB", mb];
    }
    return [NSString stringWithFormat:@"%.2f GB", mb / 1024.0];
}

#pragma mark - UTI 分类与文件名净化

static BOOL SCTIsFileProviderMarkerUTI(NSString *uti) {
    NSString *lower = uti.lowercaseString;
    return [lower hasPrefix:@"com.apple.documentmanager."] ||
           [lower hasPrefix:@"com.apple.fileprovider."] ||
           [lower isEqualToString:@"com.apple.uikit.file-provider-item"] ||
           [lower isEqualToString:@"com.apple.uikit.file-url"] ||
           [lower hasPrefix:@"com.apple.finder."];
}

static BOOL SCTIsInternalMetadataUTI(NSString *uti) {
    if (SCTIsFileProviderMarkerUTI(uti)) {
        return YES;
    }
    NSString *lower = uti.lowercaseString;
    return [lower hasPrefix:@"com.apple.pasteboard."] ||
           [lower hasPrefix:@"com.apple.uikit.remote-item"] ||
           [lower hasPrefix:@"com.apple.uikit.internal"] ||
           [lower isEqualToString:@"com.apple.is-remote-clipboard"] ||
           [lower isEqualToString:@"com.apple.shared-pasteboard"] ||
           [lower isEqualToString:@"public.url-name"] ||
           [lower isEqualToString:@"com.apple.uikit.color"] ||
           [lower isEqualToString:@"com.apple.uikit.attributedstring"];
}

static BOOL SCTIsPlainTextOrWebUTI(NSString *uti) {
    static NSSet<NSString *> *textAndWebUTIs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        textAndWebUTIs = [NSSet setWithObjects:
                          @"public.utf8-plain-text",
                          @"public.plain-text",
                          @"public.text",
                          @"public.utf16-plain-text",
                          @"public.utf16-external-plain-text",
                          @"public.url",
                          @"public.html",
                          @"public.xhtml",
                          @"public.rtf",
                          @"com.apple.flat-rtfd",
                          @"com.apple.webarchive",
                          @"apple web archive pasteboard type",
                          @"com.apple.notes.richtext",
                          nil];
    });
    return [textAndWebUTIs containsObject:uti.lowercaseString];
}

static BOOL SCTIsRichTextOrWebLinkUTI(NSString *uti) {
    static NSSet<NSString *> *richOrWebUTIs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        richOrWebUTIs = [NSSet setWithObjects:
                         @"public.url",
                         @"public.html",
                         @"public.xhtml",
                         @"public.rtf",
                         @"com.apple.flat-rtfd",
                         @"com.apple.webarchive",
                         @"apple web archive pasteboard type",
                         @"com.apple.notes.richtext",
                         nil];
    });
    return [richOrWebUTIs containsObject:uti.lowercaseString];
}

static BOOL SCTIsGenericBaseFileUTI(NSString *uti) {
    static NSSet<NSString *> *genericUTIs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        genericUTIs = [NSSet setWithObjects:
                       @"public.data",
                       @"public.content",
                       @"public.item",
                       @"public.file-url",
                       @"public.directory",
                       @"public.folder",
                       nil];
    });
    return [genericUTIs containsObject:uti.lowercaseString];
}

static BOOL SCTIsImageUTI(NSString *uti) {
    NSString *lower = uti.lowercaseString;
    static NSSet<NSString *> *knownImageUTIs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        knownImageUTIs = [NSSet setWithObjects:
                          @"public.png",
                          @"public.jpeg",
                          @"com.compuserve.gif",
                          @"org.webmproject.webp",
                          @"public.heic",
                          @"public.heif",
                          @"public.tiff",
                          @"public.image",
                          @"com.apple.icns",
                          @"public.svg-image",
                          @"com.microsoft.bmp",
                          @"public.camera-raw-image",
                          nil];
    });
    if ([knownImageUTIs containsObject:lower]) {
        return YES;
    }
    UTType *type = [UTType typeWithIdentifier:uti];
    return type && [type conformsToType:UTTypeImage];
}

static BOOL SCTIsStrongBinaryFileUTI(NSString *uti) {
    if (SCTIsInternalMetadataUTI(uti) || SCTIsPlainTextOrWebUTI(uti) || SCTIsImageUTI(uti) || SCTIsGenericBaseFileUTI(uti)) {
        return NO;
    }
    NSString *lower = uti.lowercaseString;
    if ([lower hasPrefix:@"dyn."] || [lower isEqualToString:@"com.apple.itunes.ipa"]) {
        return YES;
    }
    UTType *type = [UTType typeWithIdentifier:uti];
    if (!type) {
        return NO;
    }
    // 注意：不包含宽泛的 UTTypePackage，防止相册 Live Photo 包（com.apple.live-photo-bundle）被误判为压缩包文件
    return [type conformsToType:UTTypeArchive] ||
           [type conformsToType:UTTypePDF] ||
           [type conformsToType:UTTypeAudiovisualContent] ||
           [type conformsToType:UTTypeExecutable] ||
           [type conformsToType:UTTypeDiskImage];
}

static BOOL SCTIsConcreteFileContentUTI(NSString *uti) {
    if (SCTIsInternalMetadataUTI(uti) || SCTIsPlainTextOrWebUTI(uti) || SCTIsImageUTI(uti) || SCTIsGenericBaseFileUTI(uti)) {
        return NO;
    }
    NSString *lower = uti.lowercaseString;
    if ([lower hasPrefix:@"dyn."] || [lower isEqualToString:@"com.apple.itunes.ipa"]) {
        return YES;
    }
    if ([lower containsString:@"live-photo"] || [lower hasPrefix:@"com.apple.photos."]) {
        return NO;
    }
    UTType *type = [UTType typeWithIdentifier:uti];
    if (!type) {
        return NO;
    }
    if ([type conformsToType:UTTypeURL] || [type conformsToType:UTTypeImage]) {
        return NO;
    }
    return [type conformsToType:UTTypeData] ||
           [type conformsToType:UTTypeContent] ||
           [type conformsToType:UTTypeArchive];
}

static BOOL SCTHasPlausibleFileExtension(NSString * _Nullable name) {
    if (!name || name.length == 0 || [name containsString:@"://"]) {
        return NO;
    }
    NSString *ext = name.pathExtension;
    if (ext.length < 1 || ext.length > 12) {
        return NO;
    }
    NSString *stem = name.stringByDeletingPathExtension;
    if (stem.length == 0) {
        return NO;
    }
    static NSCharacterSet *invalidExtChars = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalidExtChars = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet];
    });
    return [ext rangeOfCharacterFromSet:invalidExtChars].location == NSNotFound;
}

static NSString *SCTSanitizeFileName(NSString * _Nullable raw, NSString *fallback) {
    if (!raw || raw.length == 0) {
        return fallback;
    }
    NSString *normalized = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    NSString *leaf = normalized.lastPathComponent;
    if (!leaf || leaf.length == 0) {
        return fallback;
    }

    NSMutableString *cleaned = [NSMutableString stringWithCapacity:leaf.length];
    NSCharacterSet *controlSet = [NSCharacterSet controlCharacterSet];
    for (NSUInteger i = 0; i < leaf.length; i++) {
        unichar ch = [leaf characterAtIndex:i];
        if (ch == '/' || ch == '\\' || ch == 0 || [controlSet characterIsMember:ch]) {
            continue;
        }
        [cleaned appendFormat:@"%C", ch];
    }

    NSString *trimmed = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([trimmed containsString:@".."]) {
        trimmed = [trimmed stringByReplacingOccurrencesOfString:@".." withString:@"_"];
    }
    if (trimmed.length == 0 || [trimmed isEqualToString:@"."] || [trimmed isEqualToString:@".."]) {
        return fallback;
    }
    return trimmed;
}

static NSString *SCTResolveTargetFileName(NSString * _Nullable suggestedName, NSURL *sourceURL, NSString * _Nullable loadedUTI) {
    NSString *sourceLeaf = SCTSanitizeFileName(sourceURL.lastPathComponent, @"");
    NSString *sourceExt = SCTHasPlausibleFileExtension(sourceLeaf) ? sourceLeaf.pathExtension : @"";
    NSString *utiExt = nil;
    if (loadedUTI.length > 0) {
        UTType *type = [UTType typeWithIdentifier:loadedUTI];
        if (type.preferredFilenameExtension.length > 0) {
            utiExt = type.preferredFilenameExtension;
        }
    }

    NSString *cleanSuggested = SCTSanitizeFileName(suggestedName, @"");
    if (cleanSuggested.length > 0) {
        if (sourceExt.length > 0) {
            NSString *dotExt = [@"." stringByAppendingString:sourceExt.lowercaseString];
            if (![cleanSuggested.lowercaseString hasSuffix:dotExt]) {
                return [cleanSuggested stringByAppendingFormat:@".%@", sourceExt];
            }
            return cleanSuggested;
        }
        if (!SCTHasPlausibleFileExtension(cleanSuggested) && utiExt.length > 0) {
            return [cleanSuggested stringByAppendingFormat:@".%@", utiExt];
        }
        return cleanSuggested;
    }

    if (sourceLeaf.length > 0) {
        if (!SCTHasPlausibleFileExtension(sourceLeaf) && utiExt.length > 0) {
            return [sourceLeaf stringByAppendingFormat:@".%@", utiExt];
        }
        return sourceLeaf;
    }

    if (utiExt.length > 0) {
        return [@"PastedFile." stringByAppendingString:utiExt];
    }
    return @"PastedFile";
}

static NSURL *SCTUniqueDestinationURLInDirectory(NSFileManager *fm, NSURL *directoryURL, NSString *fileName) {
    NSURL *candidate = [directoryURL URLByAppendingPathComponent:fileName];
    if (![fm fileExistsAtPath:candidate.path]) {
        return candidate;
    }
    NSString *ext = fileName.pathExtension;
    NSString *stem = ext.length > 0 ? fileName.stringByDeletingPathExtension : fileName;
    for (NSUInteger idx = 2; idx <= 9999; idx++) {
        NSString *altName = ext.length > 0
            ? [NSString stringWithFormat:@"%@ (%lu).%@", stem, (unsigned long)idx, ext]
            : [NSString stringWithFormat:@"%@ (%lu)", stem, (unsigned long)idx];
        NSURL *altURL = [directoryURL URLByAppendingPathComponent:altName];
        if (![fm fileExistsAtPath:altURL.path]) {
            return altURL;
        }
    }
    return [directoryURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_%@", [NSUUID UUID].UUIDString, fileName]];
}

/// 统计文件或目录的总字节数（跳过符号链接防逃逸与环路，达到上限立刻提前终止）
static BOOL SCTComputeSizeAtURL(NSFileManager *fm, NSURL *url, int64_t limitBytes, int64_t *outSize, BOOL *outExceeded) {
    if (outExceeded) *outExceeded = NO;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) {
        return NO;
    }
    if (!isDir) {
        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:url.path error:nil];
        if (!attrs) return NO;
        int64_t sz = [attrs[NSFileSize] longLongValue];
        if (outSize) *outSize = sz;
        if (limitBytes > 0 && sz > limitBytes) {
            if (outExceeded) *outExceeded = YES;
        }
        return YES;
    }

    int64_t total = 0;
    NSUInteger scanned = 0;
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:url
                                          includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey]
                                                             options:0
                                                        errorHandler:nil];
    for (NSURL *childURL in enumerator) {
        @autoreleasepool {
            scanned++;
            if (scanned > kSCTMaxDirectoryEntryScan) {
                if (outSize) *outSize = total;
                if (outExceeded) *outExceeded = YES;
                return YES;
            }
            NSNumber *isSymlink = nil;
            [childURL getResourceValue:&isSymlink forKey:NSURLIsSymbolicLinkKey error:nil];
            if (isSymlink.boolValue) {
                continue;
            }
            NSNumber *isRegular = nil;
            [childURL getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil];
            if (!isRegular.boolValue) {
                continue;
            }
            NSNumber *fileSize = nil;
            [childURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
            total += fileSize.longLongValue;
            if (limitBytes > 0 && total > limitBytes) {
                if (outSize) *outSize = total;
                if (outExceeded) *outExceeded = YES;
                return YES;
            }
        }
    }
    if (outSize) *outSize = total;
    return YES;
}

@interface SCTStageFileResult : NSObject
@property (nonatomic, strong, nullable) NSURL *stagedURL;
@property (nonatomic, assign) int64_t stagedBytes;
@property (nonatomic, copy, nullable) NSString *skippedReason;
@property (nonatomic, assign) BOOL exceededLimit;
@end

@implementation SCTStageFileResult
@end

/// 在回调内同步完成安全大小检查与内核态磁盘拷贝（APFS 上触发 CoW 零内存克隆），绝不将大文件读入 RAM；
/// 使用堆托管结果对象返回，彻底避免 @autoreleasepool 与 __autoreleasing out 参数组合引发的悬垂指针崩溃。
static SCTStageFileResult *SCTStageFileURLSync(
    NSURL *sourceURL,
    BOOL needsSecurityScope,
    NSString * _Nullable suggestedName,
    NSString * _Nullable loadedUTI,
    NSURL *stagingDir,
    int64_t maxFileSizeBytes,
    int64_t accumulatedBytes
) {
    SCTStageFileResult *result = [[SCTStageFileResult alloc] init];
    @autoreleasepool {
        if (!sourceURL || !sourceURL.isFileURL || sourceURL.path.length == 0) {
            return result;
        }
        BOOL didStartScope = NO;
        if (needsSecurityScope) {
            didStartScope = [sourceURL startAccessingSecurityScopedResource];
        }

        NSFileManager *fm = [[NSFileManager alloc] init];
        NSString *targetName = SCTResolveTargetFileName(suggestedName, sourceURL, loadedUTI);

        int64_t itemSize = 0;
        BOOL singleExceeded = NO;
        BOOL exists = SCTComputeSizeAtURL(fm, sourceURL, maxFileSizeBytes, &itemSize, &singleExceeded);
        if (!exists) {
            if (didStartScope) {
                [sourceURL stopAccessingSecurityScopedResource];
            }
            return result;
        }

        if (maxFileSizeBytes > 0 && (singleExceeded || (accumulatedBytes + itemSize) > maxFileSizeBytes)) {
            int64_t displaySize = singleExceeded ? itemSize : (accumulatedBytes + itemSize);
            result.exceededLimit = YES;
            result.skippedReason = [NSString stringWithFormat:@"跳过剪贴板文件 %@：大小 %@ 超出上限 %@",
                                    targetName,
                                    SCTFormatByteSize(displaySize),
                                    SCTFormatByteSize(maxFileSizeBytes)];
            if (didStartScope) {
                [sourceURL stopAccessingSecurityScopedResource];
            }
            return result;
        }

        NSURL *destURL = SCTUniqueDestinationURLInDirectory(fm, stagingDir, targetName);
        NSError *copyError = nil;
        BOOL copied = [fm copyItemAtURL:sourceURL toURL:destURL error:&copyError];
        if (didStartScope) {
            [sourceURL stopAccessingSecurityScopedResource];
        }
        if (!copied) {
            if (copyError) {
                result.skippedReason = [NSString stringWithFormat:@"读取剪贴板文件 %@ 失败：%@", targetName, copyError.localizedDescription];
            }
            return result;
        }
        result.stagedURL = destURL;
        result.stagedBytes = itemSize;
    }
    return result;
}

#pragma mark - NSItemProvider 文件判定与候选 UTI 计划

static BOOL SCTIsProviderLikelyFileItem(NSItemProvider *provider) {
    NSArray<NSString *> *types = provider.registeredTypeIdentifiers ?: @[];
    if (types.count == 0) {
        return NO;
    }

    NSArray<NSString *> *openInPlaceTypes = [provider registeredTypeIdentifiersWithFileOptions:NSItemProviderFileOptionOpenInPlace] ?: @[];

    BOOL hasExplicitFileURL = NO;
    BOOL hasFileProviderMarker = NO;
    BOOL hasStrongBinaryFile = NO;
    BOOL hasConcreteFile = NO;
    BOOL hasRichOrWeb = NO;
    BOOL hasImage = NO;

    for (NSString *uti in types) {
        NSString *lower = uti.lowercaseString;
        if ([lower isEqualToString:@"public.file-url"]) {
            hasExplicitFileURL = YES;
        }
        if (SCTIsFileProviderMarkerUTI(uti)) {
            hasFileProviderMarker = YES;
        }
        if (SCTIsRichTextOrWebLinkUTI(uti)) {
            hasRichOrWeb = YES;
        }
        if (SCTIsImageUTI(uti)) {
            hasImage = YES;
        }
        if (SCTIsStrongBinaryFileUTI(uti)) {
            hasStrongBinaryFile = YES;
        }
        if (SCTIsConcreteFileContentUTI(uti)) {
            hasConcreteFile = YES;
        }
    }

    // 1. 强信号：显式 public.file-url 或系统文件 App FileProvider 标记（无论文件本身是压缩包、.txt 还是图片文件）
    if (hasExplicitFileURL || hasFileProviderMarker) {
        return YES;
    }

    // 2. 压缩包 / IPA / PDF / 音视频 / 动态自定义扩展名等明确二进制文件 UTI（覆盖系统分享面板拷贝）
    if (hasStrongBinaryFile) {
        return YES;
    }

    // 3. 普通图片复制（相册、截图、微信、Safari 等，不含 FileProvider 标记与压缩包 UTI）直接放行至无损图片通道
    if (hasImage) {
        return NO;
    }

    // 4. 若同时带有网页/富文本类型（如 Safari 分享链接、备忘录富文本），排除非文件误判
    if (hasRichOrWeb) {
        return NO;
    }

    // 5. 其他具体文档类 UTI（如 .json/.md/.csv/.py/.yaml 等）
    if (hasConcreteFile) {
        return YES;
    }

    // 6. 支持就地打开的非图片/非富文本文件表示（例如部分 App 分享面板拷贝 .txt 文件）
    for (NSString *uti in openInPlaceTypes) {
        if (!SCTIsInternalMetadataUTI(uti) && !SCTIsImageUTI(uti) && !SCTIsRichTextOrWebLinkUTI(uti)) {
            return YES;
        }
    }

    // 7. 纯文本类文件通过分享面板拷贝（不含网页/富文本/图片，但带有带扩展名的 suggestedName，如 notes.txt）
    if (SCTHasPlausibleFileExtension(provider.suggestedName)) {
        return YES;
    }

    return NO;
}

/// 为文件型 NSItemProvider 构建加载候选 UTI 列表（不包含 public.file-url，避免对其调用 loadFileRepresentation 落盘成 URL 文本）
static NSArray<NSString *> *SCTBuildContentUTICandidates(NSItemProvider *provider) {
    NSArray<NSString *> *allTypes = provider.registeredTypeIdentifiers ?: @[];
    NSArray<NSString *> *openInPlace = [provider registeredTypeIdentifiersWithFileOptions:NSItemProviderFileOptionOpenInPlace] ?: @[];
    NSSet<NSString *> *openInPlaceSet = [NSSet setWithArray:openInPlace];

    NSMutableArray<NSString *> *tier1OpenInPlaceConcrete = [NSMutableArray array];
    NSMutableArray<NSString *> *tier2Concrete = [NSMutableArray array];
    NSMutableArray<NSString *> *tier3TextOrImage = [NSMutableArray array];
    NSMutableArray<NSString *> *tier4Generic = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (NSString *uti in allTypes) {
        if ([seen containsObject:uti]) continue;
        [seen addObject:uti];

        NSString *lower = uti.lowercaseString;
        if (SCTIsInternalMetadataUTI(uti) || [lower isEqualToString:@"public.file-url"] || [lower isEqualToString:@"public.url"]) {
            continue;
        }

        if (SCTIsConcreteFileContentUTI(uti)) {
            if ([openInPlaceSet containsObject:uti]) {
                [tier1OpenInPlaceConcrete addObject:uti];
            } else {
                [tier2Concrete addObject:uti];
            }
        } else if (SCTIsPlainTextOrWebUTI(uti) || SCTIsImageUTI(uti)) {
            // 文件 App 复制的 .txt / .html / .png 文件本身属于文件，放在具体文件 UTI 之后作为内容表示
            if ([openInPlaceSet containsObject:uti]) {
                [tier1OpenInPlaceConcrete addObject:uti];
            } else {
                [tier3TextOrImage addObject:uti];
            }
        } else if ([lower isEqualToString:@"public.data"] || [lower isEqualToString:@"public.content"] || [lower isEqualToString:@"public.item"]) {
            [tier4Generic addObject:uti];
        }
    }

    NSMutableArray<NSString *> *ordered = [NSMutableArray array];
    [ordered addObjectsFromArray:tier1OpenInPlaceConcrete];
    [ordered addObjectsFromArray:tier2Concrete];
    [ordered addObjectsFromArray:tier3TextOrImage];
    [ordered addObjectsFromArray:tier4Generic];

    if (ordered.count == 0 && [provider hasItemConformingToTypeIdentifier:@"public.data"]) {
        [ordered addObject:@"public.data"];
    } else if (ordered.count == 0 && [provider hasItemConformingToTypeIdentifier:@"public.item"]) {
        [ordered addObject:@"public.item"];
    }

    return ordered;
}

static NSURL * _Nullable SCTParseFileURLObject(id _Nullable rawFileVal) {
    if (!rawFileVal) return nil;
    if ([rawFileVal isKindOfClass:[NSURL class]]) {
        return (NSURL *)rawFileVal;
    }
    if ([rawFileVal isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)rawFileVal;
        NSURL *urlFromData = [NSURL URLWithDataRepresentation:data relativeToURL:nil];
        if (urlFromData.isFileURL) {
            return urlFromData;
        }
        NSString *urlStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (urlStr.length > 0) {
            return [NSURL URLWithString:urlStr];
        }
    } else if ([rawFileVal isKindOfClass:[NSString class]]) {
        return [NSURL URLWithString:(NSString *)rawFileVal];
    }
    return nil;
}

#pragma mark - 堆托管的异步文件提取上下文（无裸指针，避免跨异步栈帧逃逸）

@interface SCTFileStageContext : NSObject
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) NSInteger changeCount;
@property (nonatomic, assign) int64_t maxBytes;
@property (nonatomic, assign) int64_t accumulatedBytes;
@property (nonatomic, assign) BOOL sizeLimitHit;
@property (nonatomic, strong) NSURL *stagingDir;
@property (nonatomic, strong) NSMutableArray<NSURL *> *resolvedFiles;
@property (nonatomic, copy, nullable) NSString *firstSkippedReason;
@end

@implementation SCTFileStageContext
- (instancetype)initWithGeneration:(NSUInteger)generation
                       changeCount:(NSInteger)changeCount
                          maxBytes:(int64_t)maxBytes
                        stagingDir:(NSURL *)stagingDir {
    self = [super init];
    if (self) {
        _generation = generation;
        _changeCount = changeCount;
        _maxBytes = maxBytes;
        _accumulatedBytes = 0;
        _sizeLimitHit = NO;
        _stagingDir = stagingDir;
        _resolvedFiles = [NSMutableArray array];
    }
    return self;
}
@end

#pragma mark - 数据模型与监听实现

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
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, assign) NSUInteger readGeneration;
@property (nonatomic, strong, nullable) NSProgress *activeProgress;
@property (nonatomic, copy, nullable) dispatch_block_t pendingCancelCallback;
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
        _readGeneration = 0;
        _maxFileSizeBytes = 20LL * 1024LL * 1024LL;
        _workQueue = dispatch_queue_create("com.troll.syncclipboard.pasteboard.io", DISPATCH_QUEUE_SERIAL);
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
    [self cancelActiveReadOnMainThread];
}

- (void)cancelActiveReadOnMainThread {
    self.readGeneration += 1;
    if (self.activeProgress) {
        [self.activeProgress cancel];
        self.activeProgress = nil;
    }
    if (self.pendingCancelCallback) {
        dispatch_block_t cancelBlock = self.pendingCancelCallback;
        self.pendingCancelCallback = nil;
        cancelBlock();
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

    __weak typeof(self) weakSelf = self;
    [self readCurrentPayloadAsync:^(SCTClipboardPayload *payload) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.changeHandler) {
            if (payload.stagingDirectoryURL) {
                [[NSFileManager defaultManager] removeItemAtURL:payload.stagingDirectoryURL error:nil];
            }
            return;
        }
        if (payload.kind != SCTClipboardItemKindEmpty || payload.skippedReason.length > 0) {
            strongSelf.changeHandler(payload);
        }
    }];
}

#pragma mark - 轻量同步读取（专供轮询比对，绝不物化文件）

- (SCTClipboardPayload *)readLightweightPayloadForMatching {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    SCTClipboardPayload *payload = [[SCTClipboardPayload alloc] init];
    payload.changeCount = pb.changeCount;
    payload.kind = SCTClipboardItemKindEmpty;

    NSArray<NSArray<NSString *> *> *itemTypeSets = [pb pasteboardTypesForItemSet:nil];
    NSArray<NSString *> *firstItemTypes = itemTypeSets.firstObject ?: (pb.pasteboardTypes ?: @[]);

    // 仅检查轻量元数据，若为文件项直接标记为 File 并返回，零文件 I/O、零内存分配
    for (NSItemProvider *provider in (pb.itemProviders ?: @[])) {
        if (SCTIsProviderLikelyFileItem(provider)) {
            payload.kind = SCTClipboardItemKindFile;
            return payload;
        }
    }
    for (NSArray<NSString *> *typeList in itemTypeSets) {
        if ([typeList containsObject:@"public.file-url"]) {
            payload.kind = SCTClipboardItemKindFile;
            return payload;
        }
    }

    return [self readNonFilePayloadFromPasteboard:pb firstItemTypes:firstItemTypes changeCount:payload.changeCount];
}

#pragma mark - 完整异步读取（支持系统文件 App、分享面板拷贝与流式文件物化）

- (void)readCurrentPayloadAsync:(SCTPasteboardChangeHandler)completion {
    void (^runOnMain)(void) = ^{
        [self cancelActiveReadOnMainThread];

        NSUInteger generation = self.readGeneration;
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        NSInteger changeCount = pb.changeCount;
        int64_t maxBytes = self.maxFileSizeBytes;

        NSArray<NSItemProvider *> *allProviders = pb.itemProviders ?: @[];
        NSMutableArray<NSItemProvider *> *fileProviders = [NSMutableArray array];
        for (NSItemProvider *provider in allProviders) {
            if (SCTIsProviderLikelyFileItem(provider)) {
                [fileProviders addObject:provider];
            }
        }

        NSArray<NSArray<NSString *> *> *itemTypeSets = [pb pasteboardTypesForItemSet:nil];
        NSArray<NSString *> *firstItemTypes = itemTypeSets.firstObject ?: (pb.pasteboardTypes ?: @[]);

        BOOL hasLegacyFileURLType = NO;
        for (NSArray<NSString *> *typeList in itemTypeSets) {
            if ([typeList containsObject:@"public.file-url"]) {
                hasLegacyFileURLType = YES;
                break;
            }
        }
        if (!hasLegacyFileURLType && [firstItemTypes containsObject:@"public.file-url"]) {
            hasLegacyFileURLType = YES;
        }

        // 若无文件项，走同步轻量文本/图片分支
        if (fileProviders.count == 0 && !hasLegacyFileURLType) {
            SCTClipboardPayload *payload = [self readNonFilePayloadFromPasteboard:pb
                                                                   firstItemTypes:firstItemTypes
                                                                      changeCount:changeCount];
            completion(payload);
            return;
        }

        // 创建本次提取独占的暂存目录（上传/跳过/取消后均确定性清理）
        NSURL *stagingDir = [self createFreshStagingDirectory];
        if (!stagingDir) {
            SCTClipboardPayload *errPayload = [[SCTClipboardPayload alloc] init];
            errPayload.changeCount = changeCount;
            errPayload.kind = SCTClipboardItemKindEmpty;
            errPayload.skippedReason = @"创建剪贴板文件暂存目录失败";
            completion(errPayload);
            return;
        }

        SCTFileStageContext *context = [[SCTFileStageContext alloc] initWithGeneration:generation
                                                                           changeCount:changeCount
                                                                              maxBytes:maxBytes
                                                                            stagingDir:stagingDir];

        // 保证无论正常完成还是被后续复制打断，completion 在主线程精确触发一次，绝不泄漏 CheckedContinuation
        __block BOOL didComplete = NO;
        __weak typeof(self) weakSelf = self;
        void (^finishOnce)(SCTClipboardPayload *result) = ^(SCTClipboardPayload *result) {
            dispatch_block_t emit = ^{
                if (didComplete) {
                    if (result.stagingDirectoryURL) {
                        [[NSFileManager defaultManager] removeItemAtURL:result.stagingDirectoryURL error:nil];
                    }
                    return;
                }
                didComplete = YES;
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf && strongSelf.readGeneration == generation) {
                    strongSelf.activeProgress = nil;
                    strongSelf.pendingCancelCallback = nil;
                }
                completion(result);
            };
            if ([NSThread isMainThread]) {
                emit();
            } else {
                dispatch_async(dispatch_get_main_queue(), emit);
            }
        };

        self.pendingCancelCallback = ^{
            [[NSFileManager defaultManager] removeItemAtURL:context.stagingDir error:nil];
            SCTClipboardPayload *cancelled = [[SCTClipboardPayload alloc] init];
            cancelled.changeCount = context.changeCount;
            cancelled.kind = SCTClipboardItemKindEmpty;
            finishOnce(cancelled);
        };

        [self stageFileProvidersSequentially:fileProviders
                                       index:0
                                     context:context
                                  completion:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.readGeneration != context.generation) {
                [[NSFileManager defaultManager] removeItemAtURL:context.stagingDir error:nil];
                SCTClipboardPayload *cancelled = [[SCTClipboardPayload alloc] init];
                cancelled.changeCount = context.changeCount;
                cancelled.kind = SCTClipboardItemKindEmpty;
                finishOnce(cancelled);
                return;
            }

            // 兜底：若 itemProviders 未成功提取且未触发超限拦截，但存在旧式 pb.items[@"public.file-url"]（如 Filza 等）
            if (context.resolvedFiles.count == 0 && !context.sizeLimitHit && hasLegacyFileURLType) {
                [strongSelf extractLegacyFileURLsFromPasteboard:pb context:context];
            }

            if (context.resolvedFiles.count > 0) {
                SCTClipboardPayload *payload = [[SCTClipboardPayload alloc] init];
                payload.changeCount = context.changeCount;
                payload.kind = SCTClipboardItemKindFile;
                payload.fileURLs = [context.resolvedFiles copy];
                payload.stagingDirectoryURL = context.stagingDir;
                payload.skippedReason = context.firstSkippedReason;
                finishOnce(payload);
                return;
            }

            // 无有效文件：立刻回收暂存目录
            [[NSFileManager defaultManager] removeItemAtURL:context.stagingDir error:nil];

            if (context.sizeLimitHit || context.firstSkippedReason.length > 0) {
                SCTClipboardPayload *skipped = [[SCTClipboardPayload alloc] init];
                skipped.changeCount = context.changeCount;
                skipped.kind = SCTClipboardItemKindEmpty;
                skipped.skippedReason = context.firstSkippedReason;
                finishOnce(skipped);
                return;
            }

            // 所有文件提取路径均无有效文件且未超限时，回退尝试普通文本/图片（防止某些特殊 App 注册了异常 UTI）
            SCTClipboardPayload *fallback = [strongSelf readNonFilePayloadFromPasteboard:pb
                                                                          firstItemTypes:firstItemTypes
                                                                             changeCount:context.changeCount];
            finishOnce(fallback);
        }];
    };

    if ([NSThread isMainThread]) {
        runOnMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), runOnMain);
    }
}

- (nullable NSURL *)createFreshStagingDirectory {
    NSURL *parent = self.stagingParentDirectoryURL ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtURL:parent withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dirName = [NSString stringWithFormat:@"pb_stage_%@", [NSUUID UUID].UUIDString];
    NSURL *stagingDir = [parent URLByAppendingPathComponent:dirName isDirectory:YES];
    NSError *error = nil;
    if (![fm createDirectoryAtURL:stagingDir withIntermediateDirectories:YES attributes:nil error:&error]) {
        return nil;
    }
    return stagingDir;
}

/// 串行逐个物化 NSItemProvider，确保并发 I/O 与内存占用恒定为 O(1)
- (void)stageFileProvidersSequentially:(NSArray<NSItemProvider *> *)providers
                                 index:(NSUInteger)index
                               context:(SCTFileStageContext *)context
                            completion:(dispatch_block_t)completion {
    if (self.readGeneration != context.generation || index >= providers.count || context.sizeLimitHit) {
        completion();
        return;
    }

    NSItemProvider *provider = providers[index];
    NSArray<NSString *> *contentUTIs = SCTBuildContentUTICandidates(provider);
    BOOL hasFileURL = [provider hasItemConformingToTypeIdentifier:@"public.file-url"];

    __weak typeof(self) weakSelf = self;
    [self stageSingleProvider:provider
                  contentUTIs:contentUTIs
                     utiIndex:0
               tryFileURLNext:hasFileURL
                      context:context
                   completion:^(NSURL * _Nullable stagedURL, int64_t stagedSize, NSString * _Nullable reason, BOOL exceeded) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.readGeneration != context.generation) {
            completion();
            return;
        }
        if (stagedURL) {
            [context.resolvedFiles addObject:stagedURL];
            context.accumulatedBytes += stagedSize;
        } else {
            if (exceeded) {
                context.sizeLimitHit = YES;
            }
            if (reason.length > 0 && (!context.firstSkippedReason || exceeded)) {
                context.firstSkippedReason = reason;
            }
        }
        [strongSelf stageFileProvidersSequentially:providers
                                             index:index + 1
                                           context:context
                                        completion:completion];
    }];
}

/// 针对单个 NSItemProvider：优先按具体文件内容 UTI 走 loadInPlaceFileRepresentation -> loadFileRepresentation；最后才用 loadItem 解析 public.file-url
- (void)stageSingleProvider:(NSItemProvider *)provider
                contentUTIs:(NSArray<NSString *> *)contentUTIs
                   utiIndex:(NSUInteger)utiIndex
             tryFileURLNext:(BOOL)tryFileURLNext
                    context:(SCTFileStageContext *)context
                 completion:(void (^)(NSURL * _Nullable stagedURL, int64_t stagedSize, NSString * _Nullable reason, BOOL exceeded))completion {
    if (self.readGeneration != context.generation) {
        completion(nil, 0, nil, NO);
        return;
    }

    if (utiIndex < contentUTIs.count) {
        NSString *uti = contentUTIs[utiIndex];
        __weak typeof(self) weakSelf = self;
        [self loadProviderFileWithUTI:provider
                                  uti:uti
                        preferInPlace:YES
                              context:context
                           completion:^(NSURL * _Nullable stagedURL, int64_t stagedSize, NSString * _Nullable reason, BOOL exceeded) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.readGeneration != context.generation) {
                completion(nil, 0, nil, NO);
                return;
            }
            if (stagedURL || exceeded) {
                completion(stagedURL, stagedSize, reason, exceeded);
                return;
            }
            // in-place 失败时回退至 loadFileRepresentationForTypeIdentifier
            [strongSelf loadProviderFileWithUTI:provider
                                            uti:uti
                                  preferInPlace:NO
                                        context:context
                                     completion:^(NSURL * _Nullable fallbackURL, int64_t fallbackSize, NSString * _Nullable fallbackReason, BOOL fallbackExceeded) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || innerSelf.readGeneration != context.generation) {
                    completion(nil, 0, nil, NO);
                    return;
                }
                if (fallbackURL || fallbackExceeded) {
                    completion(fallbackURL, fallbackSize, fallbackReason, fallbackExceeded);
                    return;
                }
                // 尝试下一个候选 UTI
                [innerSelf stageSingleProvider:provider
                                   contentUTIs:contentUTIs
                                      utiIndex:utiIndex + 1
                                tryFileURLNext:tryFileURLNext
                                       context:context
                                    completion:completion];
            }];
        }];
        return;
    }

    if (tryFileURLNext) {
        [self loadProviderByFileURLItem:provider context:context completion:completion];
        return;
    }

    completion(nil, 0, nil, NO);
}

- (void)loadProviderFileWithUTI:(NSItemProvider *)provider
                            uti:(NSString *)uti
                  preferInPlace:(BOOL)preferInPlace
                        context:(SCTFileStageContext *)context
                     completion:(void (^)(NSURL * _Nullable stagedURL, int64_t stagedSize, NSString * _Nullable reason, BOOL exceeded))completion {
    __block BOOL settled = NO;
    __block NSProgress *progress = nil;
    NSString *suggestedName = [provider.suggestedName copy];
    NSURL *stagingDir = context.stagingDir;
    int64_t maxBytes = context.maxBytes;
    int64_t accumulatedBytes = context.accumulatedBytes;
    dispatch_queue_t guardQueue = self.workQueue;

    // 可取消的一次性超时定时器：正常完成时立刻 cancel 释放所有捕获对象，绝不滞留内存
    dispatch_source_t timeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, guardQueue);
    dispatch_source_set_timer(timeoutTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSCTItemProviderTimeoutSeconds * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.5 * NSEC_PER_SEC));

    void (^settleOnce)(NSURL * _Nullable url, int64_t size, NSString * _Nullable reason, BOOL exceeded) = ^(NSURL * _Nullable url, int64_t size, NSString * _Nullable reason, BOOL exceeded) {
        dispatch_async(guardQueue, ^{
            if (settled) {
                if (url) {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                }
                return;
            }
            settled = YES;
            dispatch_source_cancel(timeoutTimer);
            progress = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(url, size, reason, exceeded);
            });
        });
    };

    dispatch_source_set_event_handler(timeoutTimer, ^{
        if (settled) return;
        settled = YES;
        dispatch_source_cancel(timeoutTimer);
        [progress cancel];
        progress = nil;
        NSString *name = SCTSanitizeFileName(suggestedName, uti);
        NSString *timeoutMsg = [NSString stringWithFormat:@"读取剪贴板文件 %@ 超时", name];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, 0, timeoutMsg, NO);
        });
    });
    dispatch_resume(timeoutTimer);

    NSProgress *createdProgress = nil;
    if (preferInPlace) {
        createdProgress = [provider loadInPlaceFileRepresentationForTypeIdentifier:uti completionHandler:^(NSURL * _Nullable url, BOOL isInPlace, NSError * _Nullable error) {
            if (!url || error) {
                settleOnce(nil, 0, nil, NO);
                return;
            }
            // 必须在回调闭包内同步完成安全拷贝（当 isInPlace==NO 时回调结束系统会立刻删除临时文件）
            SCTStageFileResult *res = SCTStageFileURLSync(url, isInPlace, suggestedName, uti, stagingDir, maxBytes, accumulatedBytes);
            settleOnce(res.stagedURL, res.stagedBytes, res.skippedReason, res.exceededLimit);
        }];
    } else {
        createdProgress = [provider loadFileRepresentationForTypeIdentifier:uti completionHandler:^(NSURL * _Nullable url, NSError * _Nullable error) {
            if (!url || error) {
                settleOnce(nil, 0, nil, NO);
                return;
            }
            // loadFileRepresentation 返回的 url 仅在本回调执行期间有效，必须同步流式拷贝至暂存目录
            SCTStageFileResult *res = SCTStageFileURLSync(url, NO, suggestedName, uti, stagingDir, maxBytes, accumulatedBytes);
            settleOnce(res.stagedURL, res.stagedBytes, res.skippedReason, res.exceededLimit);
        }];
    }

    dispatch_async(guardQueue, ^{
        if (!settled) {
            progress = createdProgress;
        }
    });

    if (self.readGeneration == context.generation) {
        self.activeProgress = createdProgress;
    } else {
        [createdProgress cancel];
    }
}

/// 专用于 public.file-url：取出真实 NSURL 后再拷贝其指向的文件本体，绝不将 URL 字符串文本当成文件上传
- (void)loadProviderByFileURLItem:(NSItemProvider *)provider
                          context:(SCTFileStageContext *)context
                       completion:(void (^)(NSURL * _Nullable stagedURL, int64_t stagedSize, NSString * _Nullable reason, BOOL exceeded))completion {
    __block BOOL settled = NO;
    NSString *suggestedName = [provider.suggestedName copy];
    NSURL *stagingDir = context.stagingDir;
    int64_t maxBytes = context.maxBytes;
    int64_t accumulatedBytes = context.accumulatedBytes;
    dispatch_queue_t guardQueue = self.workQueue;

    dispatch_source_t timeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, guardQueue);
    dispatch_source_set_timer(timeoutTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSCTItemProviderTimeoutSeconds * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.5 * NSEC_PER_SEC));

    void (^settleOnce)(NSURL * _Nullable url, int64_t size, NSString * _Nullable reason, BOOL exceeded) = ^(NSURL * _Nullable url, int64_t size, NSString * _Nullable reason, BOOL exceeded) {
        dispatch_async(guardQueue, ^{
            if (settled) {
                if (url) {
                    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
                }
                return;
            }
            settled = YES;
            dispatch_source_cancel(timeoutTimer);
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(url, size, reason, exceeded);
            });
        });
    };

    dispatch_source_set_event_handler(timeoutTimer, ^{
        if (settled) return;
        settled = YES;
        dispatch_source_cancel(timeoutTimer);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, 0, nil, NO);
        });
    });
    dispatch_resume(timeoutTimer);

    [provider loadItemForTypeIdentifier:@"public.file-url" options:nil completionHandler:^(id<NSSecureCoding> _Nullable item, NSError * _Nullable error) {
        if (!item || error) {
            settleOnce(nil, 0, nil, NO);
            return;
        }
        NSURL *candidateURL = SCTParseFileURLObject(item);
        if (!candidateURL || !candidateURL.isFileURL) {
            settleOnce(nil, 0, nil, NO);
            return;
        }
        SCTStageFileResult *res = SCTStageFileURLSync(candidateURL, YES, suggestedName, nil, stagingDir, maxBytes, accumulatedBytes);
        settleOnce(res.stagedURL, res.stagedBytes, res.skippedReason, res.exceededLimit);
    }];
}

/// 兼容直接向 UIPasteboard.items 写入 public.file-url 的第三方工具（如 Filza）
- (void)extractLegacyFileURLsFromPasteboard:(UIPasteboard *)pb
                                    context:(SCTFileStageContext *)context {
    NSArray<NSDictionary<NSString *, id> *> *allItems = pb.items;
    for (NSDictionary<NSString *, id> *item in allItems) {
        NSURL *candidateURL = SCTParseFileURLObject(item[@"public.file-url"]);
        if (!candidateURL || !candidateURL.isFileURL) {
            continue;
        }
        SCTStageFileResult *res = SCTStageFileURLSync(candidateURL, YES, nil, nil, context.stagingDir, context.maxBytes, context.accumulatedBytes);
        if (res.stagedURL) {
            [context.resolvedFiles addObject:res.stagedURL];
            context.accumulatedBytes += res.stagedBytes;
        } else if (res.skippedReason.length > 0 && !context.firstSkippedReason) {
            context.firstSkippedReason = res.skippedReason;
            if (res.exceededLimit) {
                context.sizeLimitHit = YES;
                break;
            }
        }
    }
}

#pragma mark - 普通文本与图片读取

- (SCTClipboardPayload *)readNonFilePayloadFromPasteboard:(UIPasteboard *)pb
                                           firstItemTypes:(NSArray<NSString *> *)firstItemTypes
                                              changeCount:(NSInteger)changeCount {
    SCTClipboardPayload *payload = [[SCTClipboardPayload alloc] init];
    payload.changeCount = changeCount;
    payload.kind = SCTClipboardItemKindEmpty;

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

#pragma mark - 静默写入剪贴板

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
