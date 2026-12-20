    [self.server addHandlerForMethod:@"POST" path:@"/api/ax/point" requestClass:[GCDWebServerDataRequest class] processBlock:^GCDWebServerResponse *(GCDWebServerDataRequest *request) {
        ZXRemoteDashboardServer *owner = weakSelf;
        if (!owner || ![owner requestIsAuthorized:request]) return [owner unauthorizedResponse];
        NSDictionary *body = [request.jsonObject isKindOfClass:[NSDictionary class]] ? request.jsonObject : @{};
        id x = body[@"x"], y = body[@"y"];
        if (![x isKindOfClass:[NSNumber class]] || ![y isKindOfClass:[NSNumber class]] ||
            !isfinite([x doubleValue]) || !isfinite([y doubleValue]) ||
            [x doubleValue] < 0 || [y doubleValue] < 0 || [x doubleValue] > 10000 || [y doubleValue] > 10000)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"坐标格式错误" } status:400];
        NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithDictionary:@{ @"x": x, @"y": y }];
        id coordUnit = body[@"coordUnit"];
        if (coordUnit && (![coordUnit isKindOfClass:[NSString class]] ||
            (![coordUnit isEqualToString:@"logical"] && ![coordUnit isEqualToString:@"physical"])))
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"坐标单位须为 logical 或 physical" } status:400];
        if (coordUnit) payload[@"coordUnit"] = coordUnit;
        id budgetMs = body[@"budgetMs"];
        if (budgetMs) {
            if (![budgetMs isKindOfClass:[NSNumber class]] || !isfinite([budgetMs doubleValue]) ||
                [budgetMs intValue] < 500 || [budgetMs intValue] > 15000)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"预算须为 500 到 15000 毫秒" } status:400];
            payload[@"budgetMs"] = @([budgetMs intValue]);
        }
        id attrScope = body[@"attrScope"];
        if (attrScope && (![attrScope isKindOfClass:[NSString class]] ||
            ![@[@"numeric", @"string", @"both"] containsObject:attrScope]))
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"属性来源须为 numeric、string 或 both" } status:400];
        if (attrScope) payload[@"attrScope"] = attrScope;
        id allowSystemWide = body[@"allowSystemWide"];
        if (allowSystemWide) {
            if (![allowSystemWide isKindOfClass:[NSNumber class]])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"系统兜底开关须为布尔值" } status:400];
            payload[@"allowSystemWide"] = @([allowSystemWide boolValue]);
        }
        NSData *parameters = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        NSString *command = [@"34" stringByAppendingString:[parameters base64EncodedStringWithOptions:0]];
        NSString *failure = nil;
        NSData *result = [owner framedSocketCommand:command mime:@"application/json" error:&failure];
        if (!result) return [owner jsonResponse:@{ @"ok": @NO, @"error": failure ?: @"该位置没有元素" } status:502];
        NSDictionary *hit = [NSJSONSerialization JSONObjectWithData:result options:0 error:nil];
        return [owner jsonResponse:@{ @"ok": @YES, @"result": hit ?: @{} } status:200];
    }];

    [self.server addHandlerForMethod:@"POST" path:@"/api/image/templates" requestClass:[GCDWebServerMultiPartFormRequest class] processBlock:^GCDWebServerResponse *(GCDWebServerMultiPartFormRequest *request) {
        ZXRemoteDashboardServer *owner = weakSelf;
        if (!owner || ![owner requestIsAuthorized:request]) return [owner unauthorizedResponse];
        GCDWebServerMultiPartFile *upload = [request firstFileForControlName:@"asset"];
        NSString *name = upload.fileName.lastPathComponent;
        if (!upload || ![owner isSafeAssetFileName:name] || ![name.pathExtension.lowercaseString isEqualToString:@"png"])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"请选择 PNG 模板或掩模" } status:400];
        unsigned long long length = [[[NSFileManager defaultManager] attributesOfItemAtPath:upload.temporaryPath error:nil] fileSize];
        if (!length || length > ZXDashboardMaximumAssetSize)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"模板需小于 25 MB" } status:413];
        NSString *destinationType = [[request firstArgumentForControlName:@"destination"] string];
        NSString *directory = @"/var/mobile/Library/ZXTouch/templates";
        if (destinationType.length && ![destinationType isEqualToString:@"template"] &&
            ![destinationType isEqualToString:@"script"])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"保存位置无效" } status:400];
        if ([destinationType isEqualToString:@"script"]) {
            NSString *script = [[request firstArgumentForControlName:@"script"] string];
            directory = [owner bundlePathForRelativePath:script];
            if (!directory) return [owner jsonResponse:@{ @"ok": @NO, @"error": @"脚本包不存在" } status:400];
        }
        NSFileManager *files = [NSFileManager defaultManager];
        NSError *failure = nil;
        if (![files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:&failure])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": failure.localizedDescription ?: @"创建模板库失败" } status:500];
        NSString *destination = [directory stringByAppendingPathComponent:name];
        if (destinationType.length && [files fileExistsAtPath:destination])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"文件已存在，请更换文件名" } status:409];
        NSData *content = [NSData dataWithContentsOfFile:upload.temporaryPath];
        if (![content writeToFile:destination options:NSDataWritingAtomic error:&failure])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": failure.localizedDescription ?: @"上传模板失败" } status:500];
        owner.lastAction = @"上传模板";
        return [owner jsonResponse:@{ @"ok": @YES, @"name": name, @"path": destination } status:200];
    }];

    [self.server addHandlerForMethod:@"POST" path:@"/api/image/matches" requestClass:[GCDWebServerDataRequest class] processBlock:^GCDWebServerResponse *(GCDWebServerDataRequest *request) {
        ZXRemoteDashboardServer *owner = weakSelf;
        if (!owner || ![owner requestIsAuthorized:request]) return [owner unauthorizedResponse];
        NSDictionary *body = [request.jsonObject isKindOfClass:[NSDictionary class]] ? request.jsonObject : @{};
        NSArray *entries = body[@"templates"], *maskEntries = body[@"masks"];
        if (![entries isKindOfClass:[NSArray class]] || !entries.count || entries.count > 12 ||
            (maskEntries && (![maskEntries isKindOfClass:[NSArray class]] || maskEntries.count != entries.count)))
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"模板与掩模数量不一致" } status:400];
        NSMutableArray *paths = [NSMutableArray array], *maskPaths = [NSMutableArray array];
        NSMutableArray *allEntries = [entries mutableCopy];
        if (maskEntries) [allEntries addObjectsFromArray:maskEntries];
        NSString *standalone = [[@"/var/mobile/Library/ZXTouch/templates" stringByStandardizingPath] stringByResolvingSymlinksInPath];
        for (id entry in allEntries) {
            if (entry == [NSNull null]) { [maskPaths addObject:[NSNull null]]; continue; }
            if (![entry isKindOfClass:[NSDictionary class]])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"图片选项格式错误" } status:400];
            NSString *name = entry[@"name"], *bundle = nil;
            if (![name isKindOfClass:[NSString class]] || ![owner isSafeAssetFileName:name] ||
                ![name.pathExtension.lowercaseString isEqualToString:@"png"])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"图片必须是 PNG" } status:400];
            NSString *directory = entry[@"script"] ? [owner bundlePathForRelativePath:entry[@"script"]] : standalone;
            if (!directory) return [owner jsonResponse:@{ @"ok": @NO, @"error": @"脚本包不存在" } status:400];
            bundle = [[directory stringByAppendingPathComponent:name] stringByResolvingSymlinksInPath];
            if (![bundle hasPrefix:[directory stringByAppendingString:@"/"]] || ![[NSFileManager defaultManager] fileExistsAtPath:bundle])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"模板图片不存在" } status:404];
            if ([paths count] < entries.count) [paths addObject:bundle]; else [maskPaths addObject:bundle];
        }
        NSMutableDictionary *parameters = [NSMutableDictionary dictionaryWithObject:paths forKey:@"templates"];
        if (maskEntries) parameters[@"masks"] = maskPaths;
        NSString *snapshot = body[@"snapshot"];
        if (snapshot) {
            if (![snapshot isKindOfClass:NSString.class] || ![owner isSafeAssetFileName:snapshot] ||
                ![snapshot.pathExtension.lowercaseString isEqualToString:@"png"])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"截图名称无效" } status:400];
            NSString *path = [[standalone stringByAppendingPathComponent:snapshot] stringByResolvingSymlinksInPath];
            if (![path hasPrefix:[standalone stringByAppendingString:@"/"]] || ![[NSFileManager defaultManager] fileExistsAtPath:path])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"截图不存在" } status:404];
            parameters[@"screenshot"] = path;
        }
        for (NSString *key in @[@"threshold", @"maxResults", @"minScale", @"maxScale", @"steps"]) {
            id value = body[key];
            if (value) {
                if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue]))
                    return [owner jsonResponse:@{ @"ok": @NO, @"error": @"找图参数必须是数字" } status:400];
                parameters[key] = value;
            }
        }
        id grayValue = body[@"gray"];
        if (grayValue && grayValue != [NSNull null]) {
            if (![grayValue isKindOfClass:[NSNumber class]])
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"gray 参数必须是布尔值" } status:400];
            parameters[@"gray"] = @([grayValue boolValue]);
        }
        id engineValue = body[@"engine"];
        if (engineValue && engineValue != [NSNull null]) {
            if (![engineValue isKindOfClass:[NSString class]] ||
                (![engineValue isEqualToString:@"opencv"] && ![engineValue isEqualToString:@"legacy_ssd"]))
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"engine 参数仅支持 opencv 或 legacy_ssd" } status:400];
            parameters[@"engine"] = engineValue;
        }
        id frameIdValue = body[@"frameId"];
        if (frameIdValue && frameIdValue != [NSNull null]) {
            if (![frameIdValue isKindOfClass:[NSNumber class]] || [frameIdValue longLongValue] <= 0)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"frameId 必须是正整数" } status:400];
            parameters[@"frameId"] = frameIdValue;
        }
        id slotValue = body[@"captureSlot"];
        if (slotValue && slotValue != [NSNull null]) {
            if (![slotValue isKindOfClass:[NSString class]] ||
                (![slotValue isEqualToString:@"cur"] && ![slotValue isEqualToString:@"prev"]))
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"captureSlot 仅支持 cur 或 prev" } status:400];
            parameters[@"captureSlot"] = slotValue;
        }
        id region = body[@"region"];
        if (region) {
            if (![region isKindOfClass:[NSArray class]] || [region count] != 4)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"区域格式错误" } status:400];
            for (id value in region) if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue]))
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"区域坐标必须是数字" } status:400];
            parameters[@"region"] = region;
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:parameters options:0 error:nil];
        NSString *command = [@"33" stringByAppendingString:[data base64EncodedStringWithOptions:0]];
        NSString *failure = nil;
        NSData *result = [owner framedSocketCommand:command mime:@"application/json" error:&failure];
        if (!result) return [owner jsonResponse:@{ @"ok": @NO, @"error": failure ?: @"原生找图失败" } status:502];
        NSDictionary *hits = [NSJSONSerialization JSONObjectWithData:result options:0 error:nil];
        return [owner jsonResponse:@{ @"ok": @YES, @"result": hits ?: @{} } status:200];
    }];

    [self.server addHandlerForMethod:@"POST" path:@"/api/ocr" requestClass:[GCDWebServerDataRequest class] processBlock:^GCDWebServerResponse *(GCDWebServerDataRequest *request) {
        ZXRemoteDashboardServer *owner = weakSelf;
        if (!owner || ![owner requestIsAuthorized:request]) return [owner unauthorizedResponse];
        NSDictionary *body = [request.jsonObject isKindOfClass:[NSDictionary class]] ? request.jsonObject : @{};
        NSArray *region = body[@"region"] ?: @[@0, @0, @0, @0];
        if (![region isKindOfClass:[NSArray class]] || region.count != 4)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"OCR 区域格式错误" } status:400];
        for (id value in region) if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue]) ||
                                    [value doubleValue] < 0 || [value doubleValue] > 10000)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"OCR 坐标超出范围" } status:400];
        NSString *engine = body[@"engine"] ?: @"vision";
        if (![engine isKindOfClass:NSString.class] || ![@[@"vision", @"paddleocr"] containsObject:engine])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"OCR 引擎无效" } status:400];
        if ([engine isEqualToString:@"paddleocr"]) {
#if ZX_DASHBOARD_SPRINGBOARD_SERVER
            double minConfidence = 0.3;
            id confidenceValue = body[@"minConfidence"] ?: body[@"min_confidence"];
            if (confidenceValue && confidenceValue != [NSNull null]) {
                if (![confidenceValue isKindOfClass:[NSNumber class]] || !isfinite([confidenceValue doubleValue]) ||
                    [confidenceValue doubleValue] < 0.0 || [confidenceValue doubleValue] > 1.0)
                    return [owner jsonResponse:@{ @"ok": @NO, @"error": @"minConfidence 必须在 0 到 1 之间" } status:400];
                minConfidence = [confidenceValue doubleValue];
            }
            NSString *captureError = nil;
            NSData *png = [owner framedSocketCommand:@"30" mime:@"image/png" error:&captureError];
            if (!png) return [owner jsonResponse:@{ @"ok": @NO, @"error": captureError ?: @"截图失败" } status:502];
            NSString *failure = nil;
            NSDictionary *result = [[ZXPaddleOCRBridge sharedBridge] recognizePNG:png region:region
                                                                    minConfidence:minConfidence error:&failure];
            if (!result) return [owner jsonResponse:@{ @"ok": @NO, @"error": failure ?: @"PaddleOCR 失败" } status:502];
            return [owner jsonResponse:@{ @"ok": @YES, @"texts": result[@"texts"], @"engine": @"paddleocr",
                                          @"provider": result[@"provider"], @"worker_pid": result[@"worker_pid"] } status:200];
#else
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"PaddleOCR 需要 SpringBoard 服务" } status:503];
#endif
        }
        NSString *rect = [NSString stringWithFormat:@"%d,,%d,,%d,,%d", [region[0] intValue],
                          [region[1] intValue], [region[2] intValue], [region[3] intValue]];
        NSString *reply = [owner sendSocketCommand:[NSString stringWithFormat:@"271;;%@;;;;0;;0;;;;0;;", rect] expectsReply:YES];
        NSArray *parts = [[reply stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsSeparatedByString:@";;"];
        if (!parts.count || ![parts[0] isEqualToString:@"0"])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": reply ?: @"OCR 识别失败" } status:502];
        NSMutableArray *texts = [NSMutableArray array];
        for (NSUInteger i = 1; i < parts.count; i++) {
            NSArray *fields = [parts[i] componentsSeparatedByString:@",,"];
            if (fields.count >= 5) [texts addObject:@{ @"text": fields[0], @"x": fields[1],
                                                @"y": fields[2], @"width": fields[3], @"height": fields[4] }];
        }
        return [owner jsonResponse:@{ @"ok": @YES, @"texts": texts } status:200];
    }];

    [self.server addHandlerForMethod:@"POST" path:@"/api/image/crop" requestClass:[GCDWebServerMultiPartFormRequest class] processBlock:^GCDWebServerResponse *(GCDWebServerMultiPartFormRequest *request) {
        ZXRemoteDashboardServer *owner = weakSelf;
        if (!owner || ![owner requestIsAuthorized:request]) return [owner unauthorizedResponse];
        GCDWebServerMultiPartFile *upload = [request firstFileForControlName:@"image"];
        if (!upload || !upload.temporaryPath.length)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"请提供 image 文件字段" } status:400];
        NSArray<NSString *> *keys = @[@"x", @"y", @"width", @"height"];
        NSInteger vals[4] = {0, 0, 0, 0};
        for (NSUInteger i = 0; i < 4; i++) {
            NSString *raw = [[request firstArgumentForControlName:keys[i]] string];
            if (!raw.length)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"裁剪区域必须同时提供 x、y、width、height" } status:400];
            NSScanner *scanner = [NSScanner scannerWithString:raw];
            if (![scanner scanInteger:&vals[i]] || !scanner.isAtEnd)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"裁剪坐标必须为整数" } status:400];
        }
        if (vals[0] < 0 || vals[1] < 0 || vals[2] <= 0 || vals[3] <= 0 ||
            vals[0] > 10000 || vals[1] > 10000 || vals[2] > 10000 || vals[3] > 10000)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"裁剪坐标超出范围" } status:400];
        NSString *fmt = [[[request firstArgumentForControlName:@"format"] string] lowercaseString] ?: @"jpeg";
        BOOL useJPEG = [fmt isEqualToString:@"jpeg"] || [fmt isEqualToString:@"jpg"];
        if (!useJPEG && ![fmt isEqualToString:@"png"])
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"format 必须为 png 或 jpeg" } status:400];
        NSInteger qualityVal = 80;
        NSString *qStr = [[request firstArgumentForControlName:@"quality"] string];
        if (qStr.length) {
            NSScanner *qScan = [NSScanner scannerWithString:qStr];
            if (![qScan scanInteger:&qualityVal] || !qScan.isAtEnd || qualityVal < 1 || qualityVal > 100)
                return [owner jsonResponse:@{ @"ok": @NO, @"error": @"quality 必须为 1 到 100 的整数" } status:400];
        }
        NSData *srcData = [NSData dataWithContentsOfFile:upload.temporaryPath];
        UIImage *srcImage = srcData.length ? [UIImage imageWithData:srcData] : nil;
        CGImageRef cg = srcImage.CGImage;
        if (!cg) return [owner jsonResponse:@{ @"ok": @NO, @"error": @"无法解码源图片" } status:400];
        size_t imgW = CGImageGetWidth(cg), imgH = CGImageGetHeight(cg);
        if ((size_t)vals[0] >= imgW || (size_t)vals[1] >= imgH ||
            (size_t)vals[0] + (size_t)vals[2] > imgW || (size_t)vals[1] + (size_t)vals[3] > imgH)
            return [owner jsonResponse:@{ @"ok": @NO, @"error": @"裁剪区域超出图片范围" } status:400];
        CGImageRef croppedCG = CGImageCreateWithImageInRect(cg, CGRectMake((CGFloat)vals[0], (CGFloat)vals[1], (CGFloat)vals[2], (CGFloat)vals[3]));
        if (!croppedCG) return [owner jsonResponse:@{ @"ok": @NO, @"error": @"图片裁剪失败" } status:500];
        UIImage *outImage = [UIImage imageWithCGImage:croppedCG scale:1.0 orientation:UIImageOrientationUp];
        CGImageRelease(croppedCG);
        NSData *outData = useJPEG ? UIImageJPEGRepresentation(outImage, (CGFloat)qualityVal / 100.0) : UIImagePNGRepresentation(outImage);
        if (!outData.length) return [owner jsonResponse:@{ @"ok": @NO, @"error": @"图片编码失败" } status:500];
        return [GCDWebServerDataResponse responseWithData:outData contentType:(useJPEG ? @"image/jpeg" : @"image/png")];
    }];
