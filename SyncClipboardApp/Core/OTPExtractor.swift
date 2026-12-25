import Foundation

struct OTPExtractionResult: Equatable {
    let code: String?
    let matchedRuleName: String?
    let rejectionReason: String?

    var isMatched: Bool {
        code != nil
    }
}

enum OTPExtractor {
    private static let messagesAndMailBundleIDs: Set<String> = [
        "com.apple.mobilesms",
        "com.apple.mobilemail",
        "com.apple.messages",
        "com.google.gmail",
        "com.microsoft.office.outlook",
        "com.tencent.qqmail",
        "com.netease.mailmaster",
        "com.readdle.smartemail",
        "com.yahoo.aerogram",
    ]

    private static let codeBodyPattern =
        "(?<code>\\d{3}[\\s-]\\d{3}|\\d{4,8}|(?=[A-Za-z0-9]*\\d)(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{5,8})"

    private static let semanticKeywordRegex: NSRegularExpression = {
        let pattern =
            "(?:验证|校验|动态|授权|安全|随机|确认|登录|认证|短信)码|(?<!错误|故障|状态|股票|邮政|地区|异常|返回|响应)代码|动态密码|一次性密码|口令" +
            "|\\b(?:verification|security|login|auth(?:entication)?|confirm(?:ation)?|one[- ]time)\\s*(?:code|passcode|password)\\b" +
            "|\\b(?:passcode|otp|2fa|pin\\s*code)\\b|\\bcode\\b" +
            "|\\b(?:verify\\s+your|complete\\s+verification)\\b"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let strongVerificationRegex: NSRegularExpression = {
        let pattern =
            "(?:验证|校验|动态|安全|确认|登录|认证|短信)码|动态密码|一次性密码" +
            "|\\b(?:verification|security|login|one[- ]time)\\s*(?:code|passcode|password)\\b" +
            "|\\b(?:passcode|otp|2fa)\\b" +
            "|\\b(?:verify\\s+your|complete\\s+verification)\\b"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let exclusiveNonOTPRegex: NSRegularExpression = {
        let pattern = "(?:取件|提货|核销|兑换|优惠|邀请|取餐|排号|提车)码|取餐号|排队号"
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let forwardOTPRegex: NSRegularExpression = {
        let pattern =
            "(?:(?:验证|校验|动态|授权|安全|随机|确认|登录|认证|短信)码|(?<!错误|故障|状态|股票|邮政|地区|异常|返回|响应)代码|动态密码|一次性密码|口令" +
            "|\\b(?:verification|security|login|auth(?:entication)?|confirm(?:ation)?|one[- ]time)\\s*(?:code|passcode|password)\\b" +
            "|\\b(?:passcode|otp|2fa|pin\\s*code|code)\\b)" +
            "[^。！？!;\\n]{0,48}?(?:G-|<#>)?" +
            "[\\(（\\[【\\{「《]?(?<![A-Za-z0-9])" +
            codeBodyPattern +
            "(?![A-Za-z0-9])[」\\}】\\]）\\)》]?"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let reverseOTPRegex: NSRegularExpression = {
        let pattern =
            "(?<![A-Za-z0-9])(?:G-|<#>)?[\\(（\\[【\\{「《]?" +
            codeBodyPattern +
            "(?![A-Za-z0-9])[」\\}】\\]）\\)》]?\\s*(?:是您的|为您的|是|为|[\\(（])?[^。！？!;\\n]{0,18}?" +
            "(?:(?:验证|校验|动态|授权|安全|确认|登录|认证|短信)码|动态密码|一次性密码" +
            "|\\b(?:is\\s+your|your)\\b[^.!?\\n]{0,24}?\\b(?:verification|security|login|auth(?:entication)?|one[- ]time)?\\s*(?:code|passcode|password)\\b" +
            "|\\b(?:otp|2fa)\\b)"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let standaloneLineOTPRegex: NSRegularExpression = {
        let pattern =
            "(?:^|\\n)[ \\t]*(?:G-|<#>)?[\\(（\\[【\\{「《]?" +
            codeBodyPattern +
            "[」\\}】\\]）\\)》]?[ \\t]*(?=\\n|$)"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let colonFallbackOTPRegex: NSRegularExpression = {
        let pattern =
            "[:：]\\s*(?:G-|<#>)?[\\(（\\[【\\{「《]?(?<![A-Za-z0-9])" +
            codeBodyPattern +
            "(?![A-Za-z0-9])[」\\}】\\]）\\)》]?"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let precedingNoiseRegex: NSRegularExpression = {
        let pattern =
            "(?:尾号|卡号|订单号|单号|运单号|运单|致电|热线|客服|拨打|电话|错误代码|故障代码|状态代码|股票代码|邮政代码|地区代码|异常代码|返回代码|响应代码|错误码|状态码|HTTP|Error)\\s*[:：]?\\s*$"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let followingUnitRegex: NSRegularExpression = {
        let pattern = "^(?:年|月|日|分钟|小时|秒|元|美元|%|min\\b|mins\\b|minute\\b|minutes\\b|sec\\b|secs\\b|hour\\b|hours\\b)"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    private static let dateSuffixRegex: NSRegularExpression = {
        let pattern = "^[-/]\\d{1,2}(?!\\d)"
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let timePrefixRegex: NSRegularExpression = {
        let pattern = "\\d:$"
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let timeOrDecimalSuffixRegex: NSRegularExpression = {
        let pattern = "^(?::\\d{2}|\\.\\d)"
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    /// 校验用户自定义正则表达式语法，返回 nil 表示合法或为空，否则返回错误信息。
    static func validateCustomRegex(_ pattern: String) -> String? {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            _ = try NSRegularExpression(pattern: trimmed, options: [])
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func extractFromRawText(_ text: String, config: SyncConfig) -> OTPExtractionResult {
        extract(title: "", subtitle: "", message: text, bundleID: nil, config: config)
    }

    static func extract(
        title: String,
        subtitle: String,
        message: String,
        bundleID: String?,
        config: SyncConfig
    ) -> OTPExtractionResult {
        if let bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
            let lowerID = bundleID.lowercased()
            if lowerID == AppConstants.appBundleID.lowercased() {
                return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "已忽略本应用自身通知")
            }

            switch config.otpFilterMode {
            case .all:
                break
            case .messagesAndMail:
                if !messagesAndMailBundleIDs.contains(lowerID) {
                    return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "来源应用不在信息/邮件白名单中")
                }
            case .customBlacklist:
                let excluded = parseExcludedBundleIDs(config.otpExcludedBundleIDs)
                if excluded.contains(lowerID) {
                    return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "来源应用已在屏蔽列表中")
                }
            }
        }

        let normalized = normalizeText(title: title, subtitle: subtitle, message: message)
        guard !normalized.isEmpty else {
            return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "通知内容为空")
        }

        let customPattern = config.otpCustomRegex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !customPattern.isEmpty {
            do {
                let customRegex = try NSRegularExpression(pattern: customPattern, options: [])
                if let customCode = extractUsingCustomRegex(customRegex, text: normalized) {
                    return OTPExtractionResult(code: customCode, matchedRuleName: "自定义正则", rejectionReason: nil)
                }
                if config.otpCustomRegexOverrideBuiltin {
                    return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "自定义正则未匹配到验证码")
                }
            } catch {
                if config.otpCustomRegexOverrideBuiltin {
                    return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "自定义正则语法无效：\(error.localizedDescription)")
                }
            }
        }

        let nsText = normalized as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if semanticKeywordRegex.firstMatch(in: normalized, options: [], range: fullRange) == nil {
            return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "未包含验证码语义关键词")
        }

        if config.otpExcludePickupCodes,
           exclusiveNonOTPRegex.firstMatch(in: normalized, options: [], range: fullRange) != nil,
           strongVerificationRegex.firstMatch(in: normalized, options: [], range: fullRange) == nil {
            return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "命中非验证码排他词（取件/提货/核销等）")
        }

        if let forwardCode = matchCode(using: forwardOTPRegex, in: normalized, nsText: nsText, fullRange: fullRange) {
            return OTPExtractionResult(code: forwardCode, matchedRuleName: "正向规则（关键词在前）", rejectionReason: nil)
        }

        if let reverseCode = matchCode(using: reverseOTPRegex, in: normalized, nsText: nsText, fullRange: fullRange) {
            return OTPExtractionResult(code: reverseCode, matchedRuleName: "反向规则（验证码在前）", rejectionReason: nil)
        }

        if strongVerificationRegex.firstMatch(in: normalized, options: [], range: fullRange) != nil {
            let linePreservedText = normalizePreservingNewlines(title: title, subtitle: subtitle, message: message)
            let nsLineText = linePreservedText as NSString
            let lineFullRange = NSRange(location: 0, length: nsLineText.length)
            if let standaloneCode = matchCode(using: standaloneLineOTPRegex, in: linePreservedText, nsText: nsLineText, fullRange: lineFullRange) {
                return OTPExtractionResult(code: standaloneCode, matchedRuleName: "独立成行规则", rejectionReason: nil)
            }

            if let colonCode = matchCode(using: colonFallbackOTPRegex, in: normalized, nsText: nsText, fullRange: fullRange) {
                return OTPExtractionResult(code: colonCode, matchedRuleName: "强语义冒号兜底", rejectionReason: nil)
            }
        }

        return OTPExtractionResult(code: nil, matchedRuleName: nil, rejectionReason: "已检测到关键词，但未找到符合格式的验证码")
    }

    // MARK: - 内部匹配与清洗

    private static func matchCode(
        using regex: NSRegularExpression,
        in text: String,
        nsText: NSString,
        fullRange: NSRange
    ) -> String? {
        let matches = regex.matches(in: text, options: [], range: fullRange)
        for match in matches {
            let codeRange = match.range(withName: "code")
            guard codeRange.location != NSNotFound, codeRange.length > 0 else { continue }
            let rawCode = nsText.substring(with: codeRange)
            if isLikelyFalsePositive(rawCode: rawCode, codeRange: codeRange, nsText: nsText) {
                continue
            }
            let cleaned = cleanCode(rawCode)
            if cleaned.count >= 4 && cleaned.count <= 8 && cleaned.rangeOfCharacter(from: .decimalDigits) != nil {
                return cleaned
            }
        }
        return nil
    }

    private static func extractUsingCustomRegex(_ regex: NSRegularExpression, text: String) -> String? {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard let match = regex.firstMatch(in: text, options: [], range: fullRange) else {
            return nil
        }

        let namedRange = match.range(withName: "code")
        if namedRange.location != NSNotFound, namedRange.length > 0 {
            let cleaned = cleanCode(nsText.substring(with: namedRange))
            if !cleaned.isEmpty {
                return cleaned
            }
        }

        if match.numberOfRanges > 1 {
            var fallbackCandidate: String?
            for idx in 1..<match.numberOfRanges {
                let r = match.range(at: idx)
                guard r.location != NSNotFound, r.length > 0 else { continue }
                let cleaned = cleanCode(nsText.substring(with: r))
                guard !cleaned.isEmpty else { continue }
                if cleaned.count >= 4 && cleaned.count <= 10 && cleaned.rangeOfCharacter(from: .decimalDigits) != nil {
                    return cleaned
                }
                fallbackCandidate = cleaned
            }
            if let fallbackCandidate = fallbackCandidate {
                return fallbackCandidate
            }
        }

        let whole = cleanCode(nsText.substring(with: match.range(at: 0)))
        return whole.isEmpty ? nil : whole
    }

    private static func isLikelyFalsePositive(rawCode: String, codeRange: NSRange, nsText: NSString) -> Bool {
        let prefixStart = max(0, codeRange.location - 16)
        let prefixRange = NSRange(location: prefixStart, length: codeRange.location - prefixStart)
        let rawPrefix = nsText.substring(with: prefixRange)
        let trimmedPrefix = stripTrailingWrappersAndSpaces(rawPrefix)

        if let lastChar = trimmedPrefix.last, lastChar == "." || lastChar == "¥" || lastChar == "￥" || lastChar == "$" {
            return true
        }

        if timePrefixRegex.firstMatch(in: trimmedPrefix, options: [], range: NSRange(location: 0, length: (trimmedPrefix as NSString).length)) != nil {
            return true
        }

        if precedingNoiseRegex.firstMatch(in: rawPrefix, options: [], range: NSRange(location: 0, length: (rawPrefix as NSString).length)) != nil {
            return true
        }

        let suffixStart = codeRange.location + codeRange.length
        let suffixLen = min(16, nsText.length - suffixStart)
        if suffixLen > 0 {
            let rawSuffix = nsText.substring(with: NSRange(location: suffixStart, length: suffixLen))
            let trimmedSuffix = stripLeadingWrappersAndSpaces(rawSuffix)
            let trimmedSuffixNS = trimmedSuffix as NSString

            if followingUnitRegex.firstMatch(in: trimmedSuffix, options: [], range: NSRange(location: 0, length: trimmedSuffixNS.length)) != nil {
                return true
            }

            if timeOrDecimalSuffixRegex.firstMatch(in: trimmedSuffix, options: [], range: NSRange(location: 0, length: trimmedSuffixNS.length)) != nil {
                return true
            }

            let isFourDigits = rawCode.count == 4 && rawCode.allSatisfy { $0.isNumber }
            if isFourDigits,
               dateSuffixRegex.firstMatch(in: rawSuffix, options: [], range: NSRange(location: 0, length: (rawSuffix as NSString).length)) != nil {
                return true
            }
        }

        return false
    }

    private static func normalizeText(title: String, subtitle: String, message: String) -> String {
        normalize(title: title, subtitle: subtitle, message: message, preserveNewlines: false)
    }

    private static func normalizePreservingNewlines(title: String, subtitle: String, message: String) -> String {
        normalize(title: title, subtitle: subtitle, message: message, preserveNewlines: true)
    }

    private static func normalize(
        title: String,
        subtitle: String,
        message: String,
        preserveNewlines: Bool
    ) -> String {
        let separator = preserveNewlines ? "\n" : " "
        let joined = [title, subtitle, message]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: separator)

        guard !joined.isEmpty else { return "" }

        let capped = joined.count > 500 ? String(joined.prefix(500)) : joined
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(capped.unicodeScalars.count)

        var previousWasSpace = true
        var previousWasNewline = true
        for scalar in capped.unicodeScalars {
            if scalar.value >= 0xFF10 && scalar.value <= 0xFF19 {
                let asciiDigit = UnicodeScalar(scalar.value - 0xFF10 + 0x30)!
                scalars.append(asciiDigit)
                previousWasSpace = false
                previousWasNewline = false
            } else if preserveNewlines && (scalar == "\n" || scalar == "\r") {
                if !previousWasNewline {
                    if previousWasSpace, scalars.last == " " {
                        scalars.removeLast()
                    }
                    scalars.append("\n")
                    previousWasNewline = true
                    previousWasSpace = true
                }
            } else if scalar == "\r" || scalar == "\n" || scalar == "\t" || scalar.value == 0x3000 || scalar == " " {
                if !previousWasSpace {
                    scalars.append(" ")
                    previousWasSpace = true
                }
            } else {
                scalars.append(scalar)
                previousWasSpace = false
                previousWasNewline = false
            }
        }

        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanCode(_ raw: String) -> String {
        raw.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrailingWrappersAndSpaces(_ s: String) -> String {
        let wrapperSet = CharacterSet(charactersIn: " \t(（[【{「《")
        return s.unicodeScalars.reversed()
            .drop { wrapperSet.contains($0) }
            .reversed()
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    private static func stripLeadingWrappersAndSpaces(_ s: String) -> String {
        let wrapperSet = CharacterSet(charactersIn: " \t)）]】}」》")
        return s.unicodeScalars
            .drop { wrapperSet.contains($0) }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    private static func parseExcludedBundleIDs(_ raw: String) -> Set<String> {
        let separators = CharacterSet(charactersIn: ",，;； \t\r\n")
        let tokens = raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return Set(tokens)
    }
}
