#import "SiriAIRootListController.h"
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <rootless.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>
#import <fcntl.h>
#import <notify.h>

extern char **environ;

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kModelsDir @"/var/mobile/Library/Application Support/SiriAI/models"
#define kLlamaPath ROOT_PATH_NS(@"/usr/bin/siriai-llama-server")
#define kWhisperPath ROOT_PATH_NS(@"/usr/bin/siriai-whisper-cli")
#define kWhisperModelName @"ggml-tiny.en-q5_1.bin"
#define kLlamaLogPath "/tmp/siriai-llama.log"

static NSString *siriAIStopCodeForError(NSError *error, BOOL isLocal) {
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

static NSString *siriAIStopCodeForHTTP(NSInteger statusCode, BOOL isLocal) {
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

static NSString *siriAINormalizeLocalURL(NSString *rawUrl) {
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

static void siriAIRunCmd(const char *path, char *const argv[]) {
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

static BOOL siriAISpawnDetached(const char *path, char *const argv[]) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, kLlamaLogPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, kLlamaLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &actions, &attr, argv, environ);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    return (rc == 0 && pid > 0);
}

static NSString *siriAIFormatBytes(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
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

@interface SiriAIFilesViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *engines;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *models;
@end

@implementation SiriAIFilesViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Files Installed";
    [self reloadFiles];
}
- (void)reloadFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    self.engines = [NSMutableArray array];
    self.models = [NSMutableArray array];

    NSArray *engineEntries = @[
        @{ @"name": @"siriai-llama-server", @"path": kLlamaPath },
        @{ @"name": @"siriai-whisper-cli", @"path": kWhisperPath }
    ];
    for (NSDictionary *entry in engineEntries) {
        NSString *p = entry[@"path"];
        NSString *sizeStr = @"Not installed";
        if ([fm fileExistsAtPath:p]) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
            sizeStr = siriAIFormatBytes([attrs fileSize]);
        }
        [self.engines addObject:@{ @"name": entry[@"name"], @"detail": sizeStr, @"path": p }];
    }

    NSArray *files = [fm contentsOfDirectoryAtPath:kModelsDir error:nil];
    for (NSString *file in files) {
        if ([file hasPrefix:@"."]) continue;
        NSString *fullPath = [kModelsDir stringByAppendingPathComponent:file];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:fullPath isDirectory:&isDir] && !isDir) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
            [self.models addObject:@{ @"name": file, @"detail": siriAIFormatBytes([attrs fileSize]), @"path": fullPath }];
        }
    }
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"Bundled Engines" : @"Downloaded Models (Swipe to Delete)";
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.engines.count;
    return self.models.count > 0 ? self.models.count : 1;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FileCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"FileCell"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        NSDictionary *item = self.engines[indexPath.row];
        cell.textLabel.text = item[@"name"];
        cell.detailTextLabel.text = item[@"detail"];
        cell.textLabel.textColor = [UIColor labelColor];
    } else if (self.models.count == 0) {
        cell.textLabel.text = @"No models downloaded yet";
        cell.detailTextLabel.text = @"";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
    } else {
        NSDictionary *item = self.models[indexPath.row];
        cell.textLabel.text = item[@"name"];
        cell.detailTextLabel.text = item[@"detail"];
        cell.textLabel.textColor = [UIColor labelColor];
    }
    return cell;
}
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return (indexPath.section == 1 && self.models.count > 0);
}
- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete && indexPath.section == 1 && indexPath.row < self.models.count) {
        [[NSFileManager defaultManager] removeItemAtPath:self.models[indexPath.row][@"path"] error:nil];
        [self reloadFiles];
    }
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
    BOOL useLocalAI = [prefs boolForKey:@"useLocalAI"];
    NSString *provider = [[prefs stringForKey:@"provider"] lowercaseString] ?: @"gemini";
    if ([provider isEqualToString:@"openai"]) provider = @"chatgpt";
    NSString *sysPrompt = [prefs stringForKey:@"systemPrompt"];
    if (sysPrompt.length == 0) sysPrompt = @"You are SiriAI. Answer concisely.";

    BOOL isLocal = (useLocalAI || [provider isEqualToString:@"local"]);
    NSMutableURLRequest *request = nil;

    if (isLocal) {
        NSString *urlStr = siriAINormalizeLocalURL([prefs stringForKey:@"localServerUrl"]);
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) { self.replyLabel.text = @"SIRIAI_LOCAL_BAD_URL — Invalid Local Server URL."; return; }
        request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 120.0;
        request.allowsCellularAccess = YES;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        NSDictionary *body = @{
            @"model": [prefs stringForKey:@"localModel"] ?: @"local-model",
            @"max_tokens": @64,
            @"messages": @[ @{ @"role": @"user", @"content": prompt } ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else if ([provider isEqualToString:@"chatgpt"]) {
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
                NSString *code = siriAIStopCodeForError(error, isLocal);
                NSString *hint = isLocal ? @" Tap Start Local Server and wait 5–10s." : @"";
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@%@", code, error.localizedDescription, hint];
                return;
            }
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSError *parseErr = nil;
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseErr] : nil;
            if (parseErr || ![json isKindOfClass:[NSDictionary class]]) {
                NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_JSON" : siriAIStopCodeForHTTP(httpResp.statusCode, NO);
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", code, (long)httpResp.statusCode];
                return;
            }
            NSDictionary *apiError = json[@"error"];
            if ([apiError isKindOfClass:[NSDictionary class]]) {
                NSString *code = siriAIStopCodeForHTTP(httpResp.statusCode, isLocal);
                NSString *msg = apiError[@"message"] ?: @"Unknown error";
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", code, msg, (long)httpResp.statusCode];
                return;
            }

            NSString *reply = nil;
            if ([provider isEqualToString:@"gemini"] && !isLocal) {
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
                NSString *code = isLocal ? @"SIRIAI_LOCAL_EMPTY_REPLY" : @"SIRIAI_SERVER_ERROR";
                reply = [NSString stringWithFormat:@"%@ — HTTP %ld returned an empty response.", code, (long)httpResp.statusCode];
            }
            self.replyLabel.text = reply;
        });
    }] resume];
}
@end

@interface SiriAIRootListController () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) UIAlertController *downloadAlert;
@property (nonatomic, strong) NSURLSessionDownloadTask *downloadTask;
@property (nonatomic, copy) NSString *downloadFilename;
@property (nonatomic, assign) BOOL downloadingWhisper;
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
- (void)openFilesInstalled {
    [self.navigationController pushViewController:[[SiriAIFilesViewController alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
}
- (void)openTips {
    SiriAIInfoViewController *vc = [[SiriAIInfoViewController alloc] init];
    vc.pageTitle = @"Tips & Features";
    vc.bodyText =
        @"FEATURES & HOW TO ENABLE\n\n"
        @"• Gemini (Default)\n  Pick Gemini under AI Provider, paste your API key, pick Gemini 3.5 Flash Lite or Gemini 3.8 Flash, and tap Apply & Respring. Times out after 60s.\n\n"
        @"• ChatGPT (Paid) (beta)\n  Pick ChatGPT (beta), paste your paid OpenAI API key (sk-...), pick a model, and tap Apply & Respring.\n\n"
        @"• Offline Siri (Local AI + whisper.cpp)\n  Pick a .gguf model (SmolLM2 360M is fastest on A10), tap Download Selected Local Model, tap Download Offline Voice for Siri (32 MB), turn ON Use Local AI (beta), and tap Start Local Server.\n  When you open Siri offline, tap Offline Mic or Type right inside the Siri card!\n\n"
        @"• Use Classic Siri\n  Toggle ON anytime to get normal Apple Siri back.\n\n"
        @"• Allow Cellular Data\n  Leave ON so Gemini and ChatGPT work on mobile data and Wi-Fi.\n\n"
        @"• Files Installed\n  Check bundled engines and swipe left on downloaded models to delete them.";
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
        @"• SIRIAI_NO_INTERNET — Offline, DNS failed, or cellular blocked.\n\n"
        @"LOCAL AI STOP CODES (LLAMA.CPP)\n\n"
        @"• SIRIAI_SERVER_ERROR_LOCAL_AI — Local server crashed / HTTP 500–502.\n"
        @"• SIRIAI_LOCAL_OFFLINE — Could not reach 127.0.0.1:8080.\n"
        @"• SIRIAI_LOCAL_TIMEOUT — Took too long on A10.\n"
        @"• SIRIAI_LOCAL_BAD_URL — Invalid URL (use http://).\n"
        @"• SIRIAI_LOCAL_MODEL_MISSING — HTTP 404 no .gguf loaded.\n"
        @"• SIRIAI_LOCAL_ENGINE_BUSY — HTTP 429 / 503 still loading.\n"
        @"• SIRIAI_LOCAL_BAD_JSON — Unreadable non-JSON output.\n"
        @"• SIRIAI_LOCAL_EMPTY_REPLY — HTTP 200 with blank reply.";
    [self.navigationController pushViewController:vc animated:YES];
}

- (NSString *)resolveLocalModelPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kModelsDir withIntermediateDirectories:YES attributes:nil error:nil];

    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    NSString *selected = [prefs stringForKey:@"localModel"];
    if (selected.length > 0) {
        NSString *preferredPath = [kModelsDir stringByAppendingPathComponent:selected];
        if ([fm fileExistsAtPath:preferredPath]) return preferredPath;
    }

    NSArray *files = [fm contentsOfDirectoryAtPath:kModelsDir error:nil];
    for (NSString *f in files) {
        if ([[f lowercaseString] hasSuffix:@".gguf"]) {
            return [kModelsDir stringByAppendingPathComponent:f];
        }
    }
    return nil;
}

- (void)startLocalServer {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:kLlamaPath]) {
        [self showAlertTitle:@"SIRIAI_LOCAL_OFFLINE" message:[NSString stringWithFormat:@"siriai-llama-server was not found at %@.", kLlamaPath]];
        return;
    }

    NSString *modelPath = [self resolveLocalModelPath];
    if (!modelPath) {
        [self showAlertTitle:@"SIRIAI_LOCAL_MODEL_MISSING" message:@"No .gguf model downloaded yet. Pick a model in Local Model (.gguf) and tap Download Selected Local Model."];
        return;
    }

    const char *killallPath = ROOT_PATH("/usr/bin/killall");
    if (access(killallPath, X_OK) != 0) killallPath = "/usr/bin/killall";
    char *killArgs[] = { "killall", "-9", "siriai-llama-server", NULL };
    siriAIRunCmd(killallPath, killArgs);

    char *serverArgs[] = {
        "siriai-llama-server",
        "-m", (char *)[modelPath fileSystemRepresentation],
        "--host", "127.0.0.1",
        "--port", "8080",
        "-c", "256",
        "-t", "2",
        NULL
    };

    BOOL spawned = siriAISpawnDetached([kLlamaPath fileSystemRepresentation], serverArgs);
    if (!spawned) {
        [self showAlertTitle:@"SIRIAI_SERVER_ERROR_LOCAL_AI" message:@"Failed to launch siriai-llama-server."];
        return;
    }

    NSString *modelName = [modelPath lastPathComponent];
    [self showAlertTitle:@"Starting Local Server" message:[NSString stringWithFormat:@"Loading %@ on 127.0.0.1:8080.\nWait 5–10 seconds on A10, then test with Open SiriAI first or Siri.", modelName]];
}

- (void)stopLocalServer {
    const char *killallPath = ROOT_PATH("/usr/bin/killall");
    if (access(killallPath, X_OK) != 0) killallPath = "/usr/bin/killall";
    char *killArgs[] = { "killall", "-9", "siriai-llama-server", NULL };
    siriAIRunCmd(killallPath, killArgs);
    [self showAlertTitle:@"Local Server Stopped" message:@"siriai-llama-server has been stopped."];
}

- (void)downloadSelectedLocalModel {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    NSString *selected = [prefs stringForKey:@"localModel"];
    if (selected.length == 0) selected = @"qwen2.5-0.5b-instruct-q4_k_m.gguf";

    NSDictionary *urls = @{
        @"smollm2-360m-instruct-q8_0.gguf": @"https://huggingface.co/HuggingFaceTB/SmolLM2-360M-Instruct-GGUF/resolve/main/smollm2-360m-instruct-q8_0.gguf",
        @"qwen2.5-0.5b-instruct-q4_k_m.gguf": @"https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf",
        @"tinyllama-1.1b-chat-v1.0.Q4_K_M.gguf": @"https://huggingface.co/TheBloke/TinyLlama-1.1B-Chat-v1.0-GGUF/resolve/main/tinyllama-1.1b-chat-v1.0.Q4_K_M.gguf",
        @"gemma-3-1b-it-Q4_K_M.gguf": @"https://huggingface.co/ggml-org/gemma-3-1b-it-GGUF/resolve/main/gemma-3-1b-it-Q4_K_M.gguf",
        @"Llama-3.2-1B-Instruct-Q4_K_M.gguf": @"https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf"
    };

    NSString *urlStr = urls[selected];
    if (!urlStr) {
        [self showAlertTitle:@"Unknown Model" message:[NSString stringWithFormat:@"No download URL found for %@.", selected]];
        return;
    }
    self.downloadingWhisper = NO;
    [self startDownloadFromURL:urlStr filename:selected title:[NSString stringWithFormat:@"Downloading %@", selected]];
}

- (void)downloadWhisperModel {
    self.downloadingWhisper = YES;
    [self startDownloadFromURL:@"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.en-q5_1.bin"
                      filename:kWhisperModelName
                         title:@"Downloading Offline Voice (32 MB)"];
}

- (void)startDownloadFromURL:(NSString *)urlStr filename:(NSString *)filename title:(NSString *)title {
    if (self.downloadTask) {
        [self showAlertTitle:@"Download In Progress" message:@"Please wait for the current download to finish or cancel it."];
        return;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:kModelsDir withIntermediateDirectories:YES attributes:nil error:nil];
    self.downloadFilename = filename;

    self.downloadAlert = [UIAlertController alertControllerWithTitle:title message:@"Starting download..." preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [self.downloadAlert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [weakSelf.downloadTask cancel];
        weakSelf.downloadTask = nil;
        weakSelf.downloadAlert = nil;
    }]];
    [self presentViewController:self.downloadAlert animated:YES completion:nil];

    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration] delegate:self delegateQueue:[NSOperationQueue mainQueue]];
    self.downloadTask = [session downloadTaskWithURL:[NSURL URLWithString:urlStr]];
    [self.downloadTask resume];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (totalBytesExpectedToWrite > 0 && self.downloadAlert) {
        double pct = (double)totalBytesWritten * 100.0 / (double)totalBytesExpectedToWrite;
        self.downloadAlert.message = [NSString stringWithFormat:@"%.1f%% (%@ / %@)", pct, siriAIFormatBytes((unsigned long long)totalBytesWritten), siriAIFormatBytes((unsigned long long)totalBytesExpectedToWrite)];
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location {
    NSString *destPath = [kModelsDir stringByAppendingPathComponent:self.downloadFilename];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:destPath error:nil];
    NSError *moveErr = nil;
    BOOL ok = [fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:destPath] error:&moveErr];

    UIAlertController *alert = self.downloadAlert;
    self.downloadAlert = nil;
    self.downloadTask = nil;
    BOOL isWhisper = self.downloadingWhisper;

    void (^doneBlock)(void) = ^{
        if (ok) {
            if (!isWhisper) {
                NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
                [prefs setObject:self.downloadFilename forKey:@"localModel"];
                [prefs synchronize];
                notify_post(kPrefsChangedNotification);
            }
            NSString *nextStep = isWhisper ? @"Offline Siri voice model saved." : @"You can now tap Start Local Server.";
            [self showAlertTitle:@"Download Complete" message:[NSString stringWithFormat:@"Saved %@.\n%@", self.downloadFilename, nextStep]];
        } else {
            [self showAlertTitle:@"Download Failed" message:moveErr.localizedDescription ?: @"Could not save model file."];
        }
    };

    if (alert) {
        [alert dismissViewControllerAnimated:YES completion:doneBlock];
    } else {
        doneBlock();
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (!error) return;
    UIAlertController *alert = self.downloadAlert;
    self.downloadAlert = nil;
    self.downloadTask = nil;
    if (error.code == NSURLErrorCancelled) return;

    void (^errBlock)(void) = ^{
        [self showAlertTitle:@"Download Failed" message:error.localizedDescription];
    };
    if (alert) {
        [alert dismissViewControllerAnimated:YES completion:errBlock];
    } else {
        errBlock();
    }
}

- (void)respring {
    notify_post(kPrefsChangedNotification);
    const char *killallPath = ROOT_PATH("/usr/bin/killall");
    if (access(killallPath, X_OK) != 0) killallPath = "/usr/bin/killall";
    char *killArgs[] = { "killall", "-9", "siriai-llama-server", NULL };
    siriAIRunCmd(killallPath, killArgs);
    const char *sbreloadPath = ROOT_PATH("/usr/bin/sbreload");
    if (access(sbreloadPath, X_OK) != 0) sbreloadPath = "/usr/bin/sbreload";
    char *sbArgs[] = { "sbreload", NULL };
    siriAIRunCmd(sbreloadPath, sbArgs);
}
@end
