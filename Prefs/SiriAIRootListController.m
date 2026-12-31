#import "SiriAIRootListController.h"
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <rootless.h>
#import <notify.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"

static NSString *siriAIStopCodeForError(NSError *error) {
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

static NSString *siriAIStopCodeForHTTP(NSInteger statusCode) {
    if (statusCode == 401 || statusCode == 403) return @"SIRIAI_INVALID_KEY";
    if (statusCode == 404) return @"SIRIAI_BAD_MODEL";
    if (statusCode == 429) return @"SIRIAI_RATE_LIMIT";
    return @"SIRIAI_SERVER_ERROR";
}

static void siriAIRunCmd(const char *path, char *const argv[]) {
    pid_t pid = 0;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0 && pid > 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

@interface SiriAIInfoViewController : UIViewController
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, copy) NSString *bodyText;
@end

@implementation SiriAIInfoViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.pageTitle;
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [UIFont systemFontOfSize:15.0];
    textView.textColor = [UIColor labelColor];
    textView.text = self.bodyText;
    textView.textContainerInset = UIEdgeInsetsMake(16, 16, 24, 16);

    [self.view addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
}
@end

@interface SiriAIChatViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UILabel *replyLabel;
@property (nonatomic, strong) UITextField *inputField;
@property (nonatomic, strong) UIView *orbView;
@property (nonatomic, strong) UIButton *sendButton;
@end

@implementation SiriAIChatViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SiriAI";
    self.view.backgroundColor = [UIColor clearColor];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
    UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:blur];
    bg.frame = self.view.bounds;
    bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:bg];

    self.orbView = [[UIView alloc] initWithFrame:CGRectZero];
    self.orbView.translatesAutoresizingMaskIntoConstraints = NO;
    self.orbView.layer.cornerRadius = 45.0;
    self.orbView.backgroundColor = [UIColor systemIndigoColor];
    [self.view addSubview:self.orbView];

    [UIView animateWithDuration:1.2 delay:0 options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse | UIViewAnimationOptionAllowUserInteraction animations:^{
        self.orbView.transform = CGAffineTransformMakeScale(1.12, 1.12);
        self.orbView.alpha = 0.8;
    } completion:nil];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.layer.cornerRadius = 18.0;
    scroll.backgroundColor = [[UIColor secondarySystemBackgroundColor] colorWithAlphaComponent:0.65];
    [self.view addSubview:scroll];

    self.replyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.replyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.replyLabel.numberOfLines = 0;
    self.replyLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    self.replyLabel.textColor = [UIColor labelColor];
    self.replyLabel.text = @"Ask SiriAI anything...";
    [scroll addSubview:self.replyLabel];

    self.inputField = [[UITextField alloc] initWithFrame:CGRectZero];
    self.inputField.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputField.placeholder = @"Message SiriAI...";
    self.inputField.borderStyle = UITextBorderStyleRoundedRect;
    self.inputField.returnKeyType = UIReturnKeySend;
    self.inputField.delegate = self;
    [self.view addSubview:self.inputField];

    self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.sendButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sendButton setTitle:@"Send" forState:UIControlStateNormal];
    self.sendButton.titleLabel.font = [UIFont boldSystemFontOfSize:16.0];
    [self.sendButton addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.sendButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.orbView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:28.0],
        [self.orbView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.orbView.widthAnchor constraintEqualToConstant:90.0],
        [self.orbView.heightAnchor constraintEqualToConstant:90.0],
        [scroll.topAnchor constraintEqualToAnchor:self.orbView.bottomAnchor constant:24.0],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [scroll.bottomAnchor constraintEqualToAnchor:self.inputField.topAnchor constant:-16.0],
        [self.replyLabel.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:14.0],
        [self.replyLabel.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-14.0],
        [self.replyLabel.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:14.0],
        [self.replyLabel.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-14.0],
        [self.replyLabel.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-28.0],
        [self.inputField.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.inputField.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16.0],
        [self.inputField.heightAnchor constraintEqualToConstant:40.0],
        [self.sendButton.leadingAnchor constraintEqualToAnchor:self.inputField.trailingAnchor constant:10.0],
        [self.sendButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.sendButton.centerYAnchor constraintEqualToAnchor:self.inputField.centerYAnchor],
        [self.sendButton.widthAnchor constraintEqualToConstant:52.0]
    ]];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self sendTapped];
    return YES;
}

- (void)sendTapped {
    NSString *prompt = [self.inputField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (prompt.length == 0) return;
    self.inputField.text = @"";
    [self.inputField resignFirstResponder];
    self.replyLabel.text = @"Thinking...";

    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];

    id cellularVal = [prefs objectForKey:@"allowCellularData"];
    BOOL allowCellular = cellularVal ? [cellularVal boolValue] : YES;
    NSString *provider = [[prefs stringForKey:@"provider"] lowercaseString] ?: @"gemini";
    if ([provider isEqualToString:@"openai"]) provider = @"chatgpt";
    NSString *sysPrompt = [prefs stringForKey:@"systemPrompt"];
    if (sysPrompt.length == 0) sysPrompt = @"You are SiriAI. Answer concisely.";

    NSMutableURLRequest *request = nil;

    if ([provider isEqualToString:@"chatgpt"]) {
        NSString *apiKey = [[prefs stringForKey:@"openaiApiKey"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        if (apiKey.length == 0) { self.replyLabel.text = @"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI."; return; }
        NSString *model = [prefs stringForKey:@"chatgptModel"] ?: @"gpt-4.1-mini";
        request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 60.0;
        request.allowsCellularAccess = allowCellular;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
        NSDictionary *body = @{
            @"model": model,
            @"messages": @[
                @{ @"role": @"system", @"content": sysPrompt },
                @{ @"role": @"user", @"content": prompt }
            ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else {
        NSString *apiKey = [[prefs stringForKey:@"apiKey"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        if (apiKey.length == 0) { self.replyLabel.text = @"SIRIAI_NO_API_KEY — Please paste your Gemini API key in Settings → SiriAI."; return; }
        NSString *model = [prefs stringForKey:@"model"] ?: @"gemini-3.5-flash-lite";
        NSString *think = [[prefs stringForKey:@"thinkingLevel"] lowercaseString] ?: @"low";
        BOOL isG4 = [[model lowercaseString] hasPrefix:@"gemini-4"];
        NSString *thinkLevel = [think isEqualToString:@"off"] ? (isG4 ? @"LOW" : @"MINIMAL") :
                               [think isEqualToString:@"medium"] ? @"MEDIUM" :
                               [think isEqualToString:@"high"] ? @"HIGH" : @"LOW";
        NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent", model];
        request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 60.0;
        request.allowsCellularAccess = allowCellular;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:apiKey forHTTPHeaderField:@"x-goog-api-key"];
        NSDictionary *body = @{
            @"systemInstruction": @{ @"parts": @[@{ @"text": sysPrompt }] },
            @"generationConfig": @{ @"thinkingConfig": @{ @"thinkingLevel": thinkLevel } },
            @"contents": @[ @{ @"role": @"user", @"parts": @[@{ @"text": prompt }] } ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    }

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@", siriAIStopCodeForError(error), error.localizedDescription];
                return;
            }
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSError *parseErr = nil;
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseErr] : nil;
            if (parseErr || ![json isKindOfClass:[NSDictionary class]]) {
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", siriAIStopCodeForHTTP(httpResp.statusCode), (long)httpResp.statusCode];
                return;
            }
            NSDictionary *apiError = json[@"error"];
            if ([apiError isKindOfClass:[NSDictionary class]]) {
                NSString *code = siriAIStopCodeForHTTP(httpResp.statusCode);
                NSString *msg = apiError[@"message"] ?: @"Unknown error";
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", code, msg, (long)httpResp.statusCode];
                return;
            }

            NSString *reply = nil;
            if (![provider isEqualToString:@"chatgpt"]) {
                NSArray *parts = json[@"candidates"][0][@"content"][@"parts"];
                NSMutableString *buf = [NSMutableString string];
                for (NSDictionary *p in parts) {
                    if ([p[@"text"] isKindOfClass:[NSString class]]) [buf appendString:p[@"text"]];
                }
                reply = [buf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            } else {
                NSString *c = json[@"choices"][0][@"message"][@"content"];
                reply = [c isKindOfClass:[NSString class]] ? [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
            }

            if (reply.length == 0) {
                reply = [NSString stringWithFormat:@"SIRIAI_SERVER_ERROR — HTTP %ld returned an empty response.", (long)httpResp.statusCode];
            }
            self.replyLabel.text = reply;
        });
    }] resume];
}
@end

@implementation SiriAIRootListController
- (NSArray *)specifiers {
    if (!_specifiers) { _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self]; }
    return _specifiers;
}
- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
    });
}
- (void)openSiriAIChat {
    [self.navigationController pushViewController:[[SiriAIChatViewController alloc] init] animated:YES];
}
- (void)openTips {
    SiriAIInfoViewController *vc = [[SiriAIInfoViewController alloc] init];
    vc.pageTitle = @"Tips & Features";
    vc.bodyText =
        @"FEATURES & HOW TO ENABLE\n\n"
        @"• Gemini (Default)\n  Pick Gemini under AI Provider, paste your API key, pick Gemini 3.5 Flash Lite or Gemini 3.8 Flash, and tap Apply & Respring. Times out after 60s.\n\n"
        @"• ChatGPT (Paid) (beta)\n  Pick ChatGPT (beta), paste your paid OpenAI API key (sk-...), pick a model, and tap Apply & Respring.\n\n"
        @"• Use Classic Siri\n  Toggle ON anytime to get normal Apple Siri back.\n\n"
        @"• Allow Cellular Data\n  Leave ON so Gemini and ChatGPT work on mobile data and Wi-Fi.";
    [self.navigationController pushViewController:vc animated:YES];
}
- (void)openStopCodes {
    SiriAIInfoViewController *vc = [[SiriAIInfoViewController alloc] init];
    vc.pageTitle = @"Stop Codes";
    vc.bodyText =
        @"ONLINE STOP CODES (GEMINI / CHATGPT)\n\n"
        @"• SIRIAI_NO_API_KEY — API key is empty.\n"
        @"• SIRIAI_INVALID_KEY — HTTP 401 / 403 wrong or expired key.\n"
        @"• SIRIAI_BAD_MODEL — HTTP 404 or blocked model (< Gemini 3.x).\n"
        @"• SIRIAI_RATE_LIMIT — HTTP 429 quota hit or too many requests.\n"
        @"• SIRIAI_TIMEOUT — Online request took longer than 60s.\n"
        @"• SIRIAI_SERVER_ERROR — HTTP 500–503 server issue.\n"
        @"• SIRIAI_NO_INTERNET — Offline, DNS failed, or cellular blocked.";
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)respring {
    notify_post(kPrefsChangedNotification);
    const char *sbreloadPath = ROOT_PATH("/usr/bin/sbreload");
    if (access(sbreloadPath, X_OK) != 0) sbreloadPath = "/usr/bin/sbreload";
    char *sbArgs[] = { "sbreload", NULL };
    siriAIRunCmd(sbreloadPath, sbArgs);
}
@end
