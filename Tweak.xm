#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <rootless.h>
#import <notify.h>

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kReloadPrefsNotification "com.terenceethan33.siriai/ReloadPrefs"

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
static NSString *gPendingReply = nil;
static NSString *gClassicAssistantText = nil;
static NSString *gClassicSpeakableText = nil;
static SAUIAssistantUtteranceView *gAssistantUtterance = nil;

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
    gPendingReply = nil;
    gClassicAssistantText = nil;
    gClassicSpeakableText = nil;
    gAssistantUtterance = nil;
    NSUInteger qid = gActiveQueryId;
    __block UIBackgroundTaskIdentifier bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];
    queryAIWithPrompt(query, ^(NSString *reply, NSError *error) {
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (qid != gActiveQueryId) return;
            gAIRequestPending = NO;
            if (!reply || [reply hasPrefix:@"SIRIAI_"]) {
                gPendingReply = nil;
                if (gAssistantUtterance) {
                    gAssistantUtterance.text = gClassicAssistantText ?: @"";
                    gAssistantUtterance.speakableText = gClassicSpeakableText ?: @"";
                }
                return;
            }
            gPendingReply = [reply copy];
            if (gAssistantUtterance) {
                gAssistantUtterance.text = reply;
                gAssistantUtterance.speakableText = reply;
            }
            speakTextIfEnabled(reply);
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
    Class assistantUtteranceClass = NSClassFromString(@"SAUIAssistantUtteranceView");
    NSMutableArray *keptViews = [NSMutableArray array];
    for (id view in views) {
        if ((userUtteranceClass && [view isKindOfClass:userUtteranceClass]) ||
            (assistantUtteranceClass && [view isKindOfClass:assistantUtteranceClass])) {
            [keptViews addObject:view];
        }
    }
    return keptViews;
}

%group SiriAIHooks
%hook AFUISiriCompactViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    loadPreferences();
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    gAIRequestPending = NO;
    gPendingReply = nil;
    gAssistantUtterance = nil;
    gClassicAssistantText = nil;
    gClassicSpeakableText = nil;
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
    loadPreferences();
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    gAIRequestPending = NO;
    gPendingReply = nil;
    gAssistantUtterance = nil;
    gClassicAssistantText = nil;
    gClassicSpeakableText = nil;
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
- (void)setText:(NSString *)text {
    if (shouldReplaceSiriWithAI() && gAIRequestPending) {
        gAssistantUtterance = self;
        if (text.length > 0 && gClassicAssistantText.length == 0) gClassicAssistantText = [text copy];
        %orig(@"");
        return;
    }
    if (shouldReplaceSiriWithAI() && gPendingReply.length > 0) {
        %orig(gPendingReply);
        return;
    }
    %orig;
}
- (void)setSpeakableText:(NSString *)speakableText {
    if (shouldReplaceSiriWithAI() && gAIRequestPending) {
        gAssistantUtterance = self;
        if (speakableText.length > 0 && gClassicSpeakableText.length == 0) gClassicSpeakableText = [speakableText copy];
        %orig(@"");
        return;
    }
    if (shouldReplaceSiriWithAI() && gPendingReply.length > 0) {
        %orig(gPendingReply);
        return;
    }
    %orig;
}
%end

%hook SAUIAddViews
- (void)setViews:(NSArray *)views {
    if (shouldReplaceSiriWithAI() && (gAIRequestPending || gPendingReply.length > 0)) {
        %orig(siriAIFilterNativeResults(views));
        return;
    }
    %orig;
}
- (NSArray *)views {
    NSArray *views = %orig;
    if (shouldReplaceSiriWithAI() && (gAIRequestPending || gPendingReply.length > 0)) {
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

%end

%ctor {
    loadPreferences();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kPrefsChangedNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kReloadPrefsNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    %init(SiriAIHooks);
}
