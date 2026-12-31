#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <rootless.h>
#import <notify.h>

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kReloadPrefsNotification "com.terenceethan33.siriai/ReloadPrefs"
#define kSiriAIBoxTag 933015

@interface AFRequestInfo : NSObject
@property (nonatomic, copy) NSString *text;
@end

@interface AFConnection : NSObject
@end

@interface AFUISiriSession : NSObject
@end

@interface SASSpeechRecognized : NSObject
@property (nonatomic, strong) id recognition;
- (NSString *)af_bestTextInterpretation;
@end

@interface SAUIUserUtteranceView : UIView
@property (nonatomic, copy) NSString *text;
@end

@interface SAUIAssistantUtteranceView : UIView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *speakableText;
@end

@interface SAUIAddViews : NSObject
@property (nonatomic, copy) NSArray *views;
@end

@interface AFUISiriCompactViewController : UIViewController
@end

@interface AFUISiriViewController : UIViewController
@end

@interface SiriSharedUICompactUserUtteranceView : UIView
@end

@interface SiriSharedUICompactConversationView : UIView
@end

@interface SiriSharedUICompactAdditionalContentView : UIView
@end

@interface SiriUIContentPlatterView : UIView
@end

static BOOL gEnabled = YES;
static BOOL gAlwaysUseGemini = YES;
static BOOL gUseClassicSiri = NO;
static BOOL gAllowCellularData = YES;
static BOOL gSpeakResponse = YES;
static NSString *gProvider = @"gemini";
static NSString *gAPIKey = @"";
static NSString *gOpenAIAPIKey = @"";
static NSString *gModel = @"gemini-3.5-flash-lite";
static NSString *gChatGPTModel = @"gpt-4.1-mini";
static NSString *gThinkingLevel = @"low";
static NSString *gVoiceId = @"";
static NSString *gSystemPrompt = @"You are SiriAI. Answer concisely in 1 to 3 clear sentences suitable for voice playback.";

static AVSpeechSynthesizer *gSynthesizer = nil;
static BOOL gAIRequestPending = NO;
static NSString *gLastHandledQuery = nil;
static NSDate *gLastHandledDate = nil;
static NSUInteger gActiveQueryId = 0;
static __weak UIViewController *gActiveSiriVC = nil;
static NSString *gPendingReply = nil;
static NSString *gPendingQuery = nil;

static NSString *formatStopCodeForError(NSError *error) {
    if (!error) return @"SIRIAI_SERVER_ERROR";
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut:
                return @"SIRIAI_TIMEOUT";
            case NSURLErrorBadURL:
            case NSURLErrorUnsupportedURL:
                return @"SIRIAI_BAD_MODEL";
            case NSURLErrorCannotConnectToHost:
                return @"SIRIAI_NO_INTERNET";
            case NSURLErrorNotConnectedToInternet:
            case NSURLErrorNetworkConnectionLost:
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
            case NSURLErrorDataNotAllowed:
                return @"SIRIAI_NO_INTERNET";
            default:
                break;
        }
    }
    return @"SIRIAI_SERVER_ERROR";
}

static NSString *formatStopCodeForHTTP(NSInteger statusCode) {
    if (statusCode == 401 || statusCode == 403) return @"SIRIAI_INVALID_KEY";
    if (statusCode == 404) return @"SIRIAI_BAD_MODEL";
    if (statusCode == 429) return @"SIRIAI_RATE_LIMIT";
    return @"SIRIAI_SERVER_ERROR";
}

static NSString *normalizeModelId(NSString *rawModel) {
    if (!rawModel || rawModel.length == 0) return @"gemini-3.5-flash-lite";
    NSString *trimmed = [[rawModel stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    NSDictionary *map = @{
        @"gemini-4-carbon": @"gemini-4-carbon",
        @"gemini-4-neon": @"gemini-4-neon",
        @"gemini-4-hydrogen": @"gemini-4-hydrogen",
        @"gemini-helium": @"gemini-helium",
        @"gemini-3.8-flash": @"gemini-3.8-flash",
        @"gemini-3.7-flash": @"gemini-3.8-flash",
        @"gemini-3.6-flash": @"gemini-3.6-flash",
        @"gemini-3.5-flash": @"gemini-3.6-flash",
        @"gemini-3.5-flash-lite": @"gemini-3.5-flash-lite",
        @"gemini-3.1-pro": @"gemini-3.1-pro-preview",
        @"gemini-3.1-pro-preview": @"gemini-3.1-pro-preview",
        @"gemini-3.1-flash-lite": @"gemini-3.1-flash-lite",
        @"gemini-3.1-flash-lite-preview": @"gemini-3.1-flash-lite"
    };
    return map[trimmed] ?: trimmed;
}

static BOOL isModelBlocked(NSString *modelId) {
    if (!modelId || modelId.length == 0) return YES;
    NSString *lower = [modelId lowercaseString];
    if ([lower isEqualToString:@"gemini-helium"]) return NO;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^gemini-([0-9]+)(?:\\.([0-9]+))?" options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:lower options:0 range:NSMakeRange(0, lower.length)];
    if (!match) return YES;
    return ([[lower substringWithRange:[match rangeAtIndex:1]] integerValue] < 3);
}

static NSString *resolvedGeminiThinkingLevel(NSString *modelId, NSString *prefLevel) {
    NSString *lvl = [prefLevel lowercaseString] ?: @"low";
    BOOL isGemini4 = [[modelId lowercaseString] hasPrefix:@"gemini-4"];
    if ([lvl isEqualToString:@"off"]) return isGemini4 ? @"LOW" : @"MINIMAL";
    if ([lvl isEqualToString:@"medium"]) return @"MEDIUM";
    if ([lvl isEqualToString:@"high"]) return @"HIGH";
    return @"LOW";
}

static NSString *firstNonEmptyString(NSUserDefaults *prefs, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        id v = [prefs objectForKey:k];
        if ([v isKindOfClass:[NSString class]]) {
            NSString *t = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length > 0) return t;
        }
    }
    return @"";
}

static void loadPreferences(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    id enabledVal = [prefs objectForKey:@"enabled"];
    gEnabled = enabledVal ? [enabledVal boolValue] : YES;
    id alwaysVal = [prefs objectForKey:@"alwaysUseGemini"] ?: [prefs objectForKey:@"alwaysAskGemini"];
    gAlwaysUseGemini = alwaysVal ? [alwaysVal boolValue] : YES;
    id classicVal = [prefs objectForKey:@"useClassicSiri"];
    gUseClassicSiri = classicVal ? [classicVal boolValue] : NO;
    id cellularVal = [prefs objectForKey:@"allowCellularData"];
    gAllowCellularData = cellularVal ? [cellularVal boolValue] : YES;
    id speakVal = [prefs objectForKey:@"speakResponse"];
    gSpeakResponse = speakVal ? [speakVal boolValue] : YES;
    NSString *prov = [firstNonEmptyString(prefs, @[@"provider"]) lowercaseString];
    if ([prov isEqualToString:@"openai"]) prov = @"chatgpt";
    gProvider = [prov isEqualToString:@"chatgpt"] ? @"chatgpt" : @"gemini";
    gAPIKey = firstNonEmptyString(prefs, @[@"apiKey", @"geminiApiKey"]);
    gOpenAIAPIKey = firstNonEmptyString(prefs, @[@"openaiApiKey", @"chatgptApiKey"]);
    gModel = normalizeModelId(firstNonEmptyString(prefs, @[@"model", @"geminiModel"]));
    NSString *gptModel = firstNonEmptyString(prefs, @[@"chatgptModel", @"openaiModel"]);
    gChatGPTModel = (gptModel.length > 0) ? gptModel : @"gpt-4.1-mini";
    NSString *think = firstNonEmptyString(prefs, @[@"thinkingLevel", @"geminiThinking"]);
    gThinkingLevel = (think.length > 0) ? think : @"low";
    gVoiceId = firstNonEmptyString(prefs, @[@"voiceId"]);
    NSString *sysPrompt = firstNonEmptyString(prefs, @[@"systemPrompt"]);
    if (sysPrompt.length > 0) gSystemPrompt = sysPrompt;
}

static void prefsChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    loadPreferences();
}

static BOOL shouldReplaceSiriWithAI(void) {
    if (!gEnabled || !gAlwaysUseGemini || gUseClassicSiri) return NO;
    if ([gProvider isEqualToString:@"chatgpt"]) return gOpenAIAPIKey.length > 0;
    return gAPIKey.length > 0 && !isModelBlocked(gModel);
}

static void releaseAudioSession(void) {
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

static void speakTextIfEnabled(NSString *text) {
    if (!gSpeakResponse || text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSynthesizer) gSynthesizer = [[AVSpeechSynthesizer alloc] init];
        if (gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionDuckOthers error:nil];
        [session setActive:YES error:nil];
        AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:text];
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate;
        if ([gVoiceId isEqualToString:@"preset:voice1"]) { utterance.pitchMultiplier = 1.15; utterance.rate *= 1.03; }
        else if ([gVoiceId isEqualToString:@"preset:voice2"]) { utterance.pitchMultiplier = 0.85; utterance.rate *= 0.96; }
        else if ([gVoiceId isEqualToString:@"preset:voice3"]) { utterance.pitchMultiplier = 1.0; utterance.rate *= 1.12; }
        else if (gVoiceId.length > 0) {
            AVSpeechSynthesisVoice *v = [AVSpeechSynthesisVoice voiceWithIdentifier:gVoiceId];
            if (v) utterance.voice = v;
        }
        [gSynthesizer speakUtterance:utterance];
    });
}

static void dispatchAIQuery(NSString *query);

static UIView *topSiriWindow(void) {
    UIWindow *topWindow = nil;
    CGFloat highestWindowLevel = -CGFLOAT_MAX;
    UIApplication *application = [UIApplication sharedApplication];
    for (UIScene *scene in application.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            if (window.hidden || window.alpha <= 0.0) continue;
            if (window.isKeyWindow) return window;
            if (window.windowLevel >= highestWindowLevel) {
                highestWindowLevel = window.windowLevel;
                topWindow = window;
            }
        }
    }
    return topWindow;
}

static UIView *hostViewForSiriBox(void) {
    UIView *siriView = gActiveSiriVC.isViewLoaded ? gActiveSiriVC.view : nil;
    if (siriView) return siriView;
    return topSiriWindow();
}

static void removeSiriAIBottomBox(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *siriView = gActiveSiriVC.isViewLoaded ? gActiveSiriVC.view : nil;
        [[siriView viewWithTag:kSiriAIBoxTag] removeFromSuperview];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                [[window viewWithTag:kSiriAIBoxTag] removeFromSuperview];
            }
        }
        gPendingQuery = nil;
        gPendingReply = nil;
    });
}

static void showSiriAIBottomBox(NSString *queryText, NSString *replyText) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *hostView = hostViewForSiriBox();
        if (!hostView) return;
        [[hostView viewWithTag:kSiriAIBoxTag] removeFromSuperview];
        gPendingQuery = [queryText copy];
        gPendingReply = [replyText copy];

        UIVisualEffectView *box = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        box.tag = kSiriAIBoxTag;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.layer.cornerRadius = 22.0;
        box.layer.masksToBounds = YES;

        UIStackView *stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 8.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *queryLabel = [[UILabel alloc] init];
        queryLabel.text = queryText;
        queryLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
        queryLabel.textColor = [UIColor systemBlueColor];
        queryLabel.numberOfLines = 2;
        [stack addArrangedSubview:queryLabel];

        UIScrollView *scrollView = [[UIScrollView alloc] init];
        scrollView.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *replyLabel = [[UILabel alloc] init];
        replyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        replyLabel.text = replyText;
        replyLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
        replyLabel.textColor = [UIColor labelColor];
        replyLabel.numberOfLines = 0;
        [scrollView addSubview:replyLabel];
        [NSLayoutConstraint activateConstraints:@[
            [replyLabel.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor],
            [replyLabel.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor],
            [replyLabel.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor],
            [replyLabel.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor],
            [replyLabel.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor]
        ]];
        NSLayoutConstraint *scrollHeight = [scrollView.heightAnchor constraintEqualToAnchor:replyLabel.heightAnchor];
        scrollHeight.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[
            scrollHeight,
            [scrollView.heightAnchor constraintLessThanOrEqualToConstant:200.0]
        ]];
        [stack addArrangedSubview:scrollView];

        [box.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:14.0],
            [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-14.0],
            [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-16.0]
        ]];

        [hostView addSubview:box];
        [hostView bringSubviewToFront:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor constant:16.0],
            [box.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor constant:-16.0],
            [box.bottomAnchor constraintEqualToAnchor:hostView.safeAreaLayoutGuide.bottomAnchor constant:-96.0]
        ]];
    });
}

static void queryGeminiWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (isModelBlocked(gModel)) {
        if (completion) completion([NSString stringWithFormat:@"SIRIAI_BAD_MODEL — Blocked model: %@. Select Gemini 3.x or 4.x in Settings → SiriAI.", gModel], nil);
        return;
    }
    if (gAPIKey.length == 0) {
        if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your Gemini API key in Settings → SiriAI.", nil);
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent", gModel]];
    if (!url) { if (completion) completion(@"SIRIAI_BAD_MODEL — Invalid Gemini model name in Settings.", nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60.0;
    req.allowsCellularAccess = gAllowCellularData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:gAPIKey forHTTPHeaderField:@"x-goog-api-key"];
    NSDictionary *body = @{
        @"systemInstruction": @{ @"parts": @[@{ @"text": gSystemPrompt }] },
        @"generationConfig": @{ @"thinkingConfig": @{ @"thinkingLevel": resolvedGeminiThinkingLevel(gModel, gThinkingLevel) } },
        @"contents": @[ @{ @"role": @"user", @"parts": @[@{ @"text": prompt ?: @"" }] } ]
    };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) { if (completion) completion([NSString stringWithFormat:@"%@ — %@", formatStopCodeForError(err), err.localizedDescription], err); return; }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", formatStopCodeForHTTP(hr.statusCode), (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
            return;
        }
        NSMutableString *buf = [NSMutableString string];
        for (NSDictionary *p in json[@"candidates"][0][@"content"][@"parts"]) {
            if ([p[@"text"] isKindOfClass:[NSString class]]) [buf appendString:p[@"text"]];
        }
        NSString *res = [buf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (res.length == 0) res = @"SIRIAI_SERVER_ERROR — Gemini returned an empty response.";
        if (completion) completion(res, nil);
    }] resume];
}

static void queryOpenAI(NSString *apiKey, NSString *model, NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    NSURL *url = [NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60.0;
    req.allowsCellularAccess = gAllowCellularData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (apiKey.length > 0) [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    NSDictionary *body = @{ @"model": model ?: @"gpt-4.1-mini", @"messages": @[ @{ @"role": @"system", @"content": gSystemPrompt }, @{ @"role": @"user", @"content": prompt ?: @"" } ] };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@", formatStopCodeForError(err), err.localizedDescription], err);
            return;
        }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", formatStopCodeForHTTP(hr.statusCode), (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
            return;
        }
        NSString *c = json[@"choices"][0][@"message"][@"content"];
        NSString *res = [c isKindOfClass:[NSString class]] ? [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if (res.length == 0) res = [NSString stringWithFormat:@"SIRIAI_SERVER_ERROR — ChatGPT HTTP %ld returned an empty response.", (long)hr.statusCode];
        if (completion) completion(res, nil);
    }] resume];
}

static void queryAIWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    loadPreferences();
    if ([gProvider isEqualToString:@"chatgpt"]) {
        if (gOpenAIAPIKey.length == 0) { if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI.", nil); return; }
        queryOpenAI(gOpenAIAPIKey, gChatGPTModel, prompt, completion);
        return;
    }
    queryGeminiWithPrompt(prompt, completion);
}

static BOOL shouldHandleQuery(NSString *query) {
    loadPreferences();
    if (!shouldReplaceSiriWithAI() || !query || query.length == 0) return NO;
    NSString *trimmed = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [trimmed isEqualToString:@"..."] || [trimmed isEqualToString:@"…"]) return NO;
    if (gLastHandledQuery && [gLastHandledQuery isEqualToString:trimmed] && gLastHandledDate && [[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 3.0) return NO;
    gLastHandledQuery = [trimmed copy];
    gLastHandledDate = [NSDate date];
    return YES;
}

static void dispatchAIQuery(NSString *query) {
    if (!shouldHandleQuery(query)) return;
    gActiveQueryId++;
    gAIRequestPending = YES;
    gPendingQuery = [query copy];
    gPendingReply = @"Thinking...";
    NSUInteger qid = gActiveQueryId;
    __block UIBackgroundTaskIdentifier bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];
    showSiriAIBottomBox(query, @"Thinking...");
    queryAIWithPrompt(query, ^(NSString *reply, NSError *error) {
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (qid != gActiveQueryId) return;
            gAIRequestPending = NO;
            NSString *answer = reply ?: @"SIRIAI_SERVER_ERROR — SiriAI did not receive a response.";
            showSiriAIBottomBox(gPendingQuery ?: query, answer);
            if (![answer hasPrefix:@"SIRIAI_"]) speakTextIfEnabled(answer);
        });
    });
}

static NSString *extractAnyTextFromView(UIView *view) {
    if (!view) return nil;
    NSString *raw = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        raw = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UITextView class]]) {
        raw = ((UITextView *)view).text;
    } else if ([view respondsToSelector:@selector(text)]) {
        id val = [view valueForKey:@"text"];
        if ([val isKindOfClass:[NSString class]]) raw = val;
    } else if ([view respondsToSelector:@selector(attributedText)]) {
        id val = [view valueForKey:@"attributedText"];
        if ([val isKindOfClass:[NSAttributedString class]]) raw = [(NSAttributedString *)val string];
    }
    if (raw) {
        NSString *t = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length > 0 && ![t isEqualToString:@"..."] && ![t isEqualToString:@"…"]) return t;
    }
    for (UIView *sub in view.subviews) {
        NSString *found = extractAnyTextFromView(sub);
        if (found.length > 0) return found;
    }
    return nil;
}

static NSString *extractTextFromSpeechPhrases(NSArray *phrases) {
    if (![phrases isKindOfClass:[NSArray class]] || phrases.count == 0) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    for (id phrase in phrases) {
        id best = [phrase respondsToSelector:@selector(bestInterpretation)] ? [phrase valueForKey:@"bestInterpretation"] :
                  ([phrase respondsToSelector:@selector(interpretations)] ? [[phrase valueForKey:@"interpretations"] firstObject] : nil);
        if ([best respondsToSelector:@selector(text)]) {
            NSString *t = [best valueForKey:@"text"];
            if ([t isKindOfClass:[NSString class]] && t.length > 0) { [parts addObject:t]; continue; }
        }
        if ([best respondsToSelector:@selector(tokens)]) {
            NSMutableArray *ts = [NSMutableArray array];
            for (id tok in [best valueForKey:@"tokens"]) {
                if ([tok respondsToSelector:@selector(text)]) {
                    NSString *tt = [tok valueForKey:@"text"];
                    if ([tt isKindOfClass:[NSString class]] && tt.length > 0) [ts addObject:tt];
                }
            }
            if (ts.count > 0) [parts addObject:[ts componentsJoinedByString:@" "]];
        }
    }
    NSString *joined = [[parts componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return joined.length > 0 ? joined : nil;
}

static NSArray *siriAIFilterNativeResults(NSArray *views) {
    if (![views isKindOfClass:[NSArray class]]) return views;
    Class userUtteranceClass = NSClassFromString(@"SAUIUserUtteranceView");
    NSMutableArray *keptViews = [NSMutableArray array];
    for (id view in views) {
        if (userUtteranceClass && [view isKindOfClass:userUtteranceClass]) {
            NSString *text = [view respondsToSelector:@selector(text)] ? [view valueForKey:@"text"] : nil;
            if ([text isKindOfClass:[NSString class]] && text.length > 0) dispatchAIQuery(text);
            [keptViews addObject:view];
        }
    }
    return keptViews;
}

%group SiriAIHooks
%hook AFUISiriCompactViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gActiveSiriVC = self;
    loadPreferences();
    if (gPendingQuery.length > 0) {
        showSiriAIBottomBox(gPendingQuery, gPendingReply ?: @"Thinking...");
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    gAIRequestPending = NO;
    removeSiriAIBottomBox();
    gActiveSiriVC = nil;
    if (gSynthesizer && gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    releaseAudioSession();
}
- (void)siriSession:(id)session didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig; NSString *t = extractTextFromSpeechPhrases(phrases); if (t) dispatchAIQuery(t);
}
%end

%hook AFUISiriViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gActiveSiriVC = self;
    loadPreferences();
    if (gPendingQuery.length > 0) {
        showSiriAIBottomBox(gPendingQuery, gPendingReply ?: @"Thinking...");
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    gAIRequestPending = NO;
    removeSiriAIBottomBox();
    gActiveSiriVC = nil;
    if (gSynthesizer && gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    releaseAudioSession();
}
- (void)siriSession:(id)session didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig; NSString *t = extractTextFromSpeechPhrases(phrases); if (t) dispatchAIQuery(t);
}
%end

%hook AFConnection
- (void)_tellDelegateDidRecognizeSpeechPhrases:(id)phrases correctionIdentifier:(id)identifier {
    %orig;
    NSString *t = extractTextFromSpeechPhrases(phrases);
    if (t) dispatchAIQuery(t);
}
%end

%hook AFUISiriSession
- (void)performAceCommand:(id)command conflictTracker:(id)tracker {
    if (shouldReplaceSiriWithAI() && command &&
        [command isKindOfClass:NSClassFromString(@"SAUISayIt")] &&
        (gAIRequestPending || gPendingReply.length > 0)) {
        return;
    }
    if (shouldReplaceSiriWithAI() && gAIRequestPending && command &&
        [command isKindOfClass:NSClassFromString(@"SAUICloseAssistant")]) {
        return;
    }
    %orig;
}
- (void)speechRecognized:(id)speech {
    %orig;
    if ([speech respondsToSelector:@selector(phrases)]) {
        NSString *t = extractTextFromSpeechPhrases([speech valueForKey:@"phrases"]);
        if (t) dispatchAIQuery(t);
    }
}
- (void)assistantConnection:(id)connection didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig;
    NSString *t = extractTextFromSpeechPhrases(phrases);
    if (t) dispatchAIQuery(t);
}
- (void)assistantConnection:(id)connection receivedCommand:(id)command {
    %orig;
    if ([command isKindOfClass:NSClassFromString(@"SASSpeechRecognized")]) {
        if ([command respondsToSelector:@selector(af_bestTextInterpretation)]) {
            NSString *t = [command af_bestTextInterpretation];
            if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
        }
    }
}
- (void)siriSession:(id)session didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig; NSString *t = extractTextFromSpeechPhrases(phrases); if (t) dispatchAIQuery(t);
}
%end

%hook SASSpeechRecognized
- (NSString *)af_bestTextInterpretation {
    NSString *t = %orig;
    if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
    return t;
}
- (void)setRecognition:(id)recognition {
    %orig;
    if ([self respondsToSelector:@selector(af_bestTextInterpretation)]) {
        NSString *t = [self af_bestTextInterpretation];
        if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
    }
}
%end

%hook AFRequestInfo
- (void)setText:(NSString *)text { %orig; dispatchAIQuery(text); }
%end

%hook SAUIUserUtteranceView
- (void)setText:(NSString *)text { %orig; dispatchAIQuery(text); }
- (NSString *)text {
    NSString *t = %orig;
    if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
    return t;
}
%end

%hook SAUIAssistantUtteranceView
- (void)setText:(NSString *)text { %orig(shouldReplaceSiriWithAI() ? @"" : text); }
- (void)setSpeakableText:(NSString *)speakableText { %orig(shouldReplaceSiriWithAI() ? @"" : speakableText); }
%end

%hook SAUIAddViews
- (void)setViews:(NSArray *)views {
    if (shouldReplaceSiriWithAI()) {
        %orig(siriAIFilterNativeResults(views));
        return;
    }
    %orig;
}
- (NSArray *)views {
    NSArray *views = %orig;
    if (shouldReplaceSiriWithAI()) {
        return siriAIFilterNativeResults(views);
    }
    return views;
}
%end

%hook SiriSharedUICompactUserUtteranceView
- (void)layoutSubviews {
    %orig;
    if (shouldReplaceSiriWithAI()) {
        NSString *t = extractAnyTextFromView(self);
        if (t.length > 0) dispatchAIQuery(t);
        self.hidden = YES;
    }
}
- (void)setSpeechRecognitionHypothesis:(id)hypothesis {
    %orig;
    if (shouldReplaceSiriWithAI() && hypothesis) {
        if ([hypothesis respondsToSelector:@selector(userUtterance)]) {
            id uu = [hypothesis valueForKey:@"userUtterance"];
            if ([uu respondsToSelector:@selector(bestTextInterpretation)]) {
                NSString *t = [uu valueForKey:@"bestTextInterpretation"];
                if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
            }
        }
    }
}
%end

%hook SiriSharedUICompactConversationView
- (void)layoutSubviews { %orig; if (shouldReplaceSiriWithAI()) self.hidden = YES; }
%end

%hook SiriSharedUICompactAdditionalContentView
- (void)layoutSubviews { %orig; if (shouldReplaceSiriWithAI()) self.hidden = YES; }
%end

%hook SiriUIContentPlatterView
- (void)layoutSubviews { %orig; if (shouldReplaceSiriWithAI()) self.hidden = YES; }
%end

%end

%ctor {
    loadPreferences();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kPrefsChangedNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kReloadPrefsNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    %init(SiriAIHooks);
}
