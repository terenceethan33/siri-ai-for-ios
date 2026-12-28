#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <rootless.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>
#import <fcntl.h>
#import <notify.h>

extern char **environ;

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kReloadPrefsNotification "com.terenceethan33.siriai/ReloadPrefs"
#define kModelsDir @"/var/mobile/Library/Application Support/SiriAI/models"
#define kWhisperPath ROOT_PATH_NS(@"/usr/bin/siriai-whisper-cli")
#define kWhisperModelName @"ggml-tiny.en-q5_1.bin"
#define kSiriWavPath @"/tmp/siriai-siri-mic.wav"
#define kSiriWhisperOutPath "/tmp/siriai-siri-whisper.txt"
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

@interface SiriSharedUICompactConversationView : UIView
@end

@interface SiriSharedUICompactAdditionalContentView : UIView
@end

@interface SiriSharedUICompactUserUtteranceView : UIView
@end

@interface SiriSharedUICompactServerUtteranceView : UIView
@end

@interface SiriUIContentPlatterView : UIView
@end

@interface SiriAIOverlayWindow : UIWindow
@end

@implementation SiriAIOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

static BOOL gEnabled = YES;
static BOOL gAlwaysUseGemini = YES;
static BOOL gUseClassicSiri = NO;
static BOOL gAllowCellularData = YES;
static BOOL gSpeakResponse = YES;
static BOOL gUseLocalAI = NO;
static NSString *gProvider = @"gemini";
static NSString *gAPIKey = @"";
static NSString *gOpenAIAPIKey = @"";
static NSString *gModel = @"gemini-3.5-flash-lite";
static NSString *gChatGPTModel = @"gpt-4.1-mini";
static NSString *gLocalServerUrl = @"http://127.0.0.1:8080/v1/chat/completions";
static NSString *gLocalModel = @"qwen2.5-0.5b-instruct-q4_k_m.gguf";
static NSString *gThinkingLevel = @"low";
static NSString *gVoiceId = @"";
static NSString *gSystemPrompt = @"You are SiriAI. Answer concisely in 1 to 3 clear sentences suitable for voice playback.";

static AVSpeechSynthesizer *gSynthesizer = nil;
static AVAudioRecorder *gSiriRecorder = nil;
static BOOL gSiriRecording = NO;
static BOOL gWaitingForAI = NO;
static NSString *gLastHandledQuery = nil;
static NSDate *gLastHandledDate = nil;
static NSUInteger gActiveQueryId = 0;
static __weak UIViewController *gActiveSiriVC = nil;
static SiriAIOverlayWindow *gOverlayWindow = nil;
static NSString *gPendingQuery = nil;
static NSString *gPendingReply = nil;
static id gOfflineActionHelper = nil;

static NSString *formatStopCodeForError(NSError *error, BOOL isLocal) {
    if (!error) return isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut:
                return isLocal ? @"SIRIAI_LOCAL_TIMEOUT" : @"SIRIAI_TIMEOUT";
            case NSURLErrorBadURL:
            case NSURLErrorUnsupportedURL:
                return isLocal ? @"SIRIAI_LOCAL_BAD_URL" : @"SIRIAI_BAD_MODEL";
            case NSURLErrorCannotConnectToHost:
                return isLocal ? @"SIRIAI_LOCAL_OFFLINE" : @"SIRIAI_NO_INTERNET";
            case NSURLErrorNotConnectedToInternet:
            case NSURLErrorNetworkConnectionLost:
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
            case NSURLErrorDataNotAllowed:
                return isLocal ? @"SIRIAI_LOCAL_OFFLINE" : @"SIRIAI_NO_INTERNET";
            default:
                break;
        }
    }
    return isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
}

static NSString *formatStopCodeForHTTP(NSInteger statusCode, BOOL isLocal) {
    if (isLocal) {
        if (statusCode == 404) return @"SIRIAI_LOCAL_MODEL_MISSING";
        if (statusCode == 429 || statusCode == 503) return @"SIRIAI_LOCAL_ENGINE_BUSY";
        return @"SIRIAI_SERVER_ERROR_LOCAL_AI";
    }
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

static NSString *normalizeLocalURL(NSString *rawUrl) {
    NSString *u = rawUrl ? [rawUrl stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (u.length == 0) return @"http://127.0.0.1:8080/v1/chat/completions";
    if ([u hasPrefix:@"https://127.0.0.1"] || [u hasPrefix:@"https://localhost"]) {
        u = [@"http://" stringByAppendingString:[u substringFromIndex:8]];
    }
    if (![u hasPrefix:@"http://"] && ![u hasPrefix:@"https://"]) {
        u = [@"http://" stringByAppendingString:u];
    }
    return u;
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
    id localVal = [prefs objectForKey:@"useLocalAI"];
    gUseLocalAI = localVal ? [localVal boolValue] : NO;

    NSString *prov = [firstNonEmptyString(prefs, @[@"provider"]) lowercaseString];
    if ([prov isEqualToString:@"openai"]) prov = @"chatgpt";
    gProvider = (prov.length > 0) ? prov : @"gemini";
    gAPIKey = firstNonEmptyString(prefs, @[@"apiKey", @"geminiApiKey"]);
    gOpenAIAPIKey = firstNonEmptyString(prefs, @[@"openaiApiKey", @"chatgptApiKey"]);
    gModel = normalizeModelId(firstNonEmptyString(prefs, @[@"model", @"geminiModel"]));
    NSString *gptModel = firstNonEmptyString(prefs, @[@"chatgptModel", @"openaiModel"]);
    gChatGPTModel = (gptModel.length > 0) ? gptModel : @"gpt-4.1-mini";
    gLocalServerUrl = normalizeLocalURL(firstNonEmptyString(prefs, @[@"localServerUrl", @"localURL"]));
    NSString *lModel = firstNonEmptyString(prefs, @[@"localModel"]);
    gLocalModel = (lModel.length > 0) ? lModel : @"qwen2.5-0.5b-instruct-q4_k_m.gguf";
    NSString *think = firstNonEmptyString(prefs, @[@"thinkingLevel", @"geminiThinking"]);
    gThinkingLevel = (think.length > 0) ? think : @"low";
    gVoiceId = firstNonEmptyString(prefs, @[@"voiceId"]);
    NSString *sysPrompt = firstNonEmptyString(prefs, @[@"systemPrompt"]);
    if (sysPrompt.length > 0) gSystemPrompt = sysPrompt;
}

static void prefsChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    loadPreferences();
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

static NSString *siriAIRunAndCapture(const char *path, const char *const argv[], const char *outPath) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc == 0 && pid > 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
    NSString *raw = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:outPath] encoding:NSUTF8StringEncoding error:nil];
    return raw ? [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
}

static UIWindowScene *activeSiriWindowScene(void) {
    if (gActiveSiriVC && gActiveSiriVC.view.window.windowScene) {
        return gActiveSiriVC.view.window.windowScene;
    }
    UIWindowScene *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
            if (!fallback) fallback = ws;
        }
    }
    return fallback;
}

static UIView *hostViewForSiriBox(void) {
    UIWindowScene *ws = activeSiriWindowScene();
    if (!gOverlayWindow) {
        gOverlayWindow = ws ? [[SiriAIOverlayWindow alloc] initWithWindowScene:ws]
                            : [[SiriAIOverlayWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        gOverlayWindow.windowLevel = UIWindowLevelAlert + 50;
        gOverlayWindow.backgroundColor = [UIColor clearColor];
        UIViewController *vc = [[UIViewController alloc] init];
        vc.view.backgroundColor = [UIColor clearColor];
        gOverlayWindow.rootViewController = vc;
    } else if (ws && gOverlayWindow.windowScene != ws) {
        gOverlayWindow.windowScene = ws;
    }
    gOverlayWindow.frame = [UIScreen mainScreen].bounds;
    gOverlayWindow.hidden = NO;
    return gOverlayWindow.rootViewController.view;
}

static void removeSiriAIBottomBox(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gPendingQuery = nil;
        gPendingReply = nil;
        if (gOverlayWindow) {
            [[gOverlayWindow.rootViewController.view viewWithTag:kSiriAIBoxTag] removeFromSuperview];
            gOverlayWindow.hidden = YES;
        }
    });
}

static void dispatchAIQuery(NSString *query);
static void showSiriAIBottomBox(NSString *queryText, NSString *replyText);

@interface SiriAIOfflineActionHelper : NSObject
- (void)offlineMicTapped;
- (void)offlineTypeTapped;
@end

@implementation SiriAIOfflineActionHelper
- (void)offlineMicTapped {
    if (gSiriRecording) {
        gSiriRecording = NO;
        [gSiriRecorder stop];
        gSiriRecorder = nil;
        showSiriAIBottomBox(@"Offline Voice", @"Transcribing with whisper.cpp...");
        NSString *whisperModel = [kModelsDir stringByAppendingPathComponent:kWhisperModelName];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const char *args[] = {
                "siriai-whisper-cli",
                "-m", [whisperModel fileSystemRepresentation],
                "-t", "2",
                "-f", [kSiriWavPath fileSystemRepresentation],
                "-np", "-nt",
                NULL
            };
            NSString *transcript = siriAIRunAndCapture([kWhisperPath fileSystemRepresentation], args, kSiriWhisperOutPath);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (transcript.length == 0) {
                    showSiriAIBottomBox(@"Offline Voice", @"Whisper heard nothing. Tap Offline Mic and speak closer, or tap Type.");
                    return;
                }
                gLastHandledQuery = nil;
                dispatchAIQuery(transcript);
            });
        });
        return;
    }

    NSString *whisperModel = [kModelsDir stringByAppendingPathComponent:kWhisperModelName];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:kWhisperPath] || ![fm fileExistsAtPath:whisperModel]) {
        showSiriAIBottomBox(@"Offline Siri", @"Download Offline Voice for Siri (32 MB) in Settings → SiriAI first, or tap Type.");
        return;
    }

    AVAudioSessionRecordPermission perm = [[AVAudioSession sharedInstance] recordPermission];
    BOOL hasUsageDesc = ([[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"] != nil);
    if (perm == AVAudioSessionRecordPermissionDenied || (perm == AVAudioSessionRecordPermissionUndetermined && !hasUsageDesc)) {
        showSiriAIBottomBox(@"Offline Siri", @"Mic unavailable in this view. Tap Type to ask Local AI offline.");
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayAndRecord error:nil];
    [session setActive:YES error:nil];

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @16000.0,
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsFloatKey: @NO
    };
    NSError *err = nil;
    gSiriRecorder = [[AVAudioRecorder alloc] initWithURL:[NSURL fileURLWithPath:kSiriWavPath] settings:settings error:&err];
    if (err || ![gSiriRecorder record]) {
        showSiriAIBottomBox(@"Offline Siri", @"Could not access mic while Siri is listening. Tap Type to ask offline.");
        return;
    }
    gSiriRecording = YES;
    showSiriAIBottomBox(@"Listening Offline...", @"Speak now, then tap Stop & Ask.");
}

- (void)offlineTypeTapped {
    UIViewController *presenter = gOverlayWindow.rootViewController ?: gActiveSiriVC;
    if (!presenter) return;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Ask SiriAI" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Type your question...";
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Ask" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *txt = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (txt.length > 0) {
            gLastHandledQuery = nil;
            dispatchAIQuery(txt);
        }
    }]];
    [presenter presentViewController:ac animated:YES completion:nil];
}
@end

static void showSiriAIBottomBox(NSString *queryText, NSString *replyText) {
    dispatch_async(dispatch_get_main_queue(), ^{
        loadPreferences();
        gPendingQuery = [queryText copy];
        gPendingReply = [replyText copy];
        UIView *hostView = hostViewForSiriBox();
        if (!hostView) return;
        [[hostView viewWithTag:kSiriAIBoxTag] removeFromSuperview];
        if (!gOfflineActionHelper) gOfflineActionHelper = [[SiriAIOfflineActionHelper alloc] init];

        UIVisualEffectView *box = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        box.tag = kSiriAIBoxTag;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.layer.cornerRadius = 22.0;
        box.layer.masksToBounds = YES;
        box.alpha = 0.0;

        UIStackView *stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 8.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        if (queryText.length > 0) {
            UILabel *q = [[UILabel alloc] init];
            q.text = queryText;
            q.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
            q.textColor = [UIColor systemBlueColor];
            q.numberOfLines = 2;
            [stack addArrangedSubview:q];
        }

        UIScrollView *sv = [[UIScrollView alloc] init];
        sv.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *r = [[UILabel alloc] init];
        r.translatesAutoresizingMaskIntoConstraints = NO;
        r.text = replyText;
        r.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
        r.textColor = [UIColor labelColor];
        r.numberOfLines = 0;
        [sv addSubview:r];

        [NSLayoutConstraint activateConstraints:@[
            [r.topAnchor constraintEqualToAnchor:sv.contentLayoutGuide.topAnchor],
            [r.bottomAnchor constraintEqualToAnchor:sv.contentLayoutGuide.bottomAnchor],
            [r.leadingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.leadingAnchor],
            [r.trailingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.trailingAnchor],
            [r.widthAnchor constraintEqualToAnchor:sv.frameLayoutGuide.widthAnchor]
        ]];
        NSLayoutConstraint *hc = [sv.heightAnchor constraintEqualToAnchor:r.heightAnchor];
        hc.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[hc, [sv.heightAnchor constraintLessThanOrEqualToConstant:200.0]]];
        [stack addArrangedSubview:sv];

        BOOL showOfflineControls = (gUseLocalAI || [gProvider isEqualToString:@"local"] || [replyText containsString:@"SIRIAI_NO_INTERNET"] || gSiriRecording);
        if (showOfflineControls) {
            UIStackView *btnRow = [[UIStackView alloc] init];
            btnRow.axis = UILayoutConstraintAxisHorizontal;
            btnRow.spacing = 10.0;
            btnRow.distribution = UIStackViewDistributionFillEqually;

            UIButton *micBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [micBtn setTitle:(gSiriRecording ? @"Stop & Ask" : @"Offline Mic") forState:UIControlStateNormal];
            micBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
            micBtn.backgroundColor = gSiriRecording ? [[UIColor systemRedColor] colorWithAlphaComponent:0.2] : [[UIColor systemIndigoColor] colorWithAlphaComponent:0.16];
            micBtn.layer.cornerRadius = 10.0;
            [micBtn addTarget:gOfflineActionHelper action:@selector(offlineMicTapped) forControlEvents:UIControlEventTouchUpInside];

            UIButton *typeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [typeBtn setTitle:@"Type" forState:UIControlStateNormal];
            typeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
            typeBtn.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.16];
            typeBtn.layer.cornerRadius = 10.0;
            [typeBtn addTarget:gOfflineActionHelper action:@selector(offlineTypeTapped) forControlEvents:UIControlEventTouchUpInside];

            [btnRow addArrangedSubview:micBtn];
            [btnRow addArrangedSubview:typeBtn];
            [btnRow.heightAnchor constraintEqualToConstant:34.0].active = YES;
            [stack addArrangedSubview:btnRow];
        }

        [box.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:14.0],
            [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-14.0],
            [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-16.0]
        ]];

        [hostView addSubview:box];
        [hostView bringSubviewToFront:box];

        CGFloat targetWidth = MIN([UIScreen mainScreen].bounds.size.width - 32.0, 500.0);
        [NSLayoutConstraint activateConstraints:@[
            [box.centerXAnchor constraintEqualToAnchor:hostView.centerXAnchor],
            [box.widthAnchor constraintEqualToConstant:targetWidth],
            [box.bottomAnchor constraintEqualToAnchor:hostView.safeAreaLayoutGuide.bottomAnchor constant:-96.0]
        ]];
        [UIView animateWithDuration:0.18 animations:^{ box.alpha = 1.0; }];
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
        if (err) { if (completion) completion([NSString stringWithFormat:@"%@ — %@", formatStopCodeForError(err, NO), err.localizedDescription], err); return; }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", formatStopCodeForHTTP(hr.statusCode, NO), (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode, NO), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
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

static void queryOpenAICompatible(NSURL *url, NSString *apiKey, NSString *model, NSString *prompt, NSString *label, BOOL isLocal, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (!url) { if (completion) completion([NSString stringWithFormat:@"%@ — Invalid %@ server URL.", isLocal ? @"SIRIAI_LOCAL_BAD_URL" : @"SIRIAI_BAD_MODEL", label], nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = isLocal ? 120.0 : 60.0;
    req.allowsCellularAccess = isLocal ? YES : gAllowCellularData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (apiKey.length > 0) [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    NSDictionary *body = isLocal
        ? @{ @"model": model ?: @"local-model", @"max_tokens": @64, @"messages": @[ @{ @"role": @"user", @"content": prompt ?: @"" } ] }
        : @{ @"model": model ?: @"gpt-4.1-mini", @"messages": @[ @{ @"role": @"system", @"content": gSystemPrompt }, @{ @"role": @"user", @"content": prompt ?: @"" } ] };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) {
            NSString *hint = isLocal ? @" Open Settings → SiriAI → Tap Start Local Server and wait 5–10s." : @"";
            if (completion) completion([NSString stringWithFormat:@"%@ — %@%@", formatStopCodeForError(err, isLocal), err.localizedDescription, hint], err);
            return;
        }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_JSON" : formatStopCodeForHTTP(hr.statusCode, NO);
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", code, (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode, isLocal), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
            return;
        }
        NSString *c = json[@"choices"][0][@"message"][@"content"];
        NSString *res = [c isKindOfClass:[NSString class]] ? [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if (res.length == 0) res = [NSString stringWithFormat:@"%@ — %@ HTTP %ld returned an empty response.", isLocal ? @"SIRIAI_LOCAL_EMPTY_REPLY" : @"SIRIAI_SERVER_ERROR", label, (long)hr.statusCode];
        if (completion) completion(res, nil);
    }] resume];
}

static void queryAIWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    loadPreferences();
    if (gUseLocalAI || [gProvider isEqualToString:@"local"]) {
        queryOpenAICompatible([NSURL URLWithString:normalizeLocalURL(gLocalServerUrl)], @"", gLocalModel, prompt, @"Local AI (beta)", YES, completion);
        return;
    }
    if ([gProvider isEqualToString:@"chatgpt"]) {
        if (gOpenAIAPIKey.length == 0) { if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI.", nil); return; }
        queryOpenAICompatible([NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"], gOpenAIAPIKey, gChatGPTModel, prompt, @"ChatGPT (beta)", NO, completion);
        return;
    }
    queryGeminiWithPrompt(prompt, completion);
}

static BOOL shouldHandleQuery(NSString *query) {
    loadPreferences();
    if (!gEnabled || !gAlwaysUseGemini || gUseClassicSiri || !query || query.length == 0) return NO;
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
    gWaitingForAI = YES;
    NSUInteger qid = gActiveQueryId;
    __block UIBackgroundTaskIdentifier bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithExpirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
    }];
    showSiriAIBottomBox(query, @"Thinking...");
    queryAIWithPrompt(query, ^(NSString *reply, NSError *error) {
        gWaitingForAI = NO;
        if (bgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            bgTask = UIBackgroundTaskInvalid;
        }
        if (qid != gActiveQueryId || !reply) return;
        speakTextIfEnabled(reply);
        showSiriAIBottomBox(query, reply);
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

%group SiriAIHooks
%hook AFUISiriCompactViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gActiveSiriVC = self;
    loadPreferences();
    if (gPendingReply.length > 0) {
        showSiriAIBottomBox(gPendingQuery, gPendingReply);
    } else if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && (gUseLocalAI || [gProvider isEqualToString:@"local"])) {
        showSiriAIBottomBox(@"Local AI (Offline)", @"Speak normally if online, or tap Offline Mic / Type below.");
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gWaitingForAI = NO;
    gActiveQueryId++;
    if (gSiriRecording) { gSiriRecording = NO; [gSiriRecorder stop]; gSiriRecorder = nil; }
    removeSiriAIBottomBox();
    if (gSynthesizer && gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    releaseAudioSession();
}
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(id)completion {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
}
- (void)siriDidDeactivate {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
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
    if (gPendingReply.length > 0) {
        showSiriAIBottomBox(gPendingQuery, gPendingReply);
    } else if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && (gUseLocalAI || [gProvider isEqualToString:@"local"])) {
        showSiriAIBottomBox(@"Local AI (Offline)", @"Speak normally if online, or tap Offline Mic / Type below.");
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gWaitingForAI = NO;
    gActiveQueryId++;
    if (gSiriRecording) { gSiriRecording = NO; [gSiriRecorder stop]; gSiriRecorder = nil; }
    removeSiriAIBottomBox();
    if (gSynthesizer && gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    releaseAudioSession();
}
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(id)completion {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
}
- (void)siriDidDeactivate {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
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
- (void)end {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
}
- (void)endWithError:(id)error {
    if (gWaitingForAI && gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return;
    %orig;
}
- (void)performAceCommand:(id)command conflictTracker:(id)tracker {
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && command) {
        if ([command isKindOfClass:NSClassFromString(@"SAUISayIt")] ||
            [command isKindOfClass:NSClassFromString(@"SAUICloseAssistant")]) {
            return;
        }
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
- (void)setText:(NSString *)text { if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) { %orig(@""); return; } %orig; }
- (void)setSpeakableText:(NSString *)speakableText { if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) { %orig(@""); return; } %orig; }
- (NSString *)text { if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return @""; return %orig; }
- (NSString *)speakableText { if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) return @""; return %orig; }
%end

%hook SAUIAddViews
- (void)setViews:(NSArray *)views {
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && [views isKindOfClass:[NSArray class]]) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (id item in views) {
            if ([item isKindOfClass:NSClassFromString(@"SAUIUserUtteranceView")] && [item respondsToSelector:@selector(text)]) {
                NSString *ut = [item valueForKey:@"text"];
                if ([ut isKindOfClass:[NSString class]] && ut.length > 0) dispatchAIQuery(ut);
            } else if ([item isKindOfClass:NSClassFromString(@"SAUIAssistantUtteranceView")]) {
                [item setValue:@"" forKey:@"text"];
                [item setValue:@"" forKey:@"speakableText"];
                [filtered addObject:item];
            }
        }
        %orig(filtered);
        return;
    }
    %orig;
}
- (NSArray *)views {
    NSArray *origViews = %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && [origViews isKindOfClass:[NSArray class]]) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (id item in origViews) {
            if ([item isKindOfClass:NSClassFromString(@"SAUIUserUtteranceView")] && [item respondsToSelector:@selector(text)]) {
                NSString *ut = [item valueForKey:@"text"];
                if ([ut isKindOfClass:[NSString class]] && ut.length > 0) dispatchAIQuery(ut);
            } else if ([item isKindOfClass:NSClassFromString(@"SAUIAssistantUtteranceView")]) {
                [filtered addObject:item];
            }
        }
        return filtered;
    }
    return origViews;
}
%end

%hook SiriSharedUICompactUserUtteranceView
- (void)layoutSubviews {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        NSString *t = extractAnyTextFromView(self);
        if (t.length > 0) dispatchAIQuery(t);
        self.hidden = YES;
    }
}
- (void)setSpeechRecognitionHypothesis:(id)hypothesis {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && hypothesis) {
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

%hook SiriSharedUICompactServerUtteranceView
- (void)layoutSubviews { %orig; if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) self.hidden = YES; }
%end

%hook SiriSharedUICompactConversationView
- (void)layoutSubviews { %orig; if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) self.hidden = YES; }
%end
%hook SiriSharedUICompactAdditionalContentView
- (void)layoutSubviews { %orig; if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) self.hidden = YES; }
%end
%hook SiriUIContentPlatterView
- (void)layoutSubviews { %orig; if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) self.hidden = YES; }
%end
%end

%ctor {
    loadPreferences();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kPrefsChangedNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kReloadPrefsNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    %init(SiriAIHooks);
}
