// Steam card of the setup screen (glue/launcher.m): sign-in (QR code, or account + password + Steam Guard), the
// remembered sign-in in the iOS Keychain, and Workshop mod download. The Steam work itself is steam/NoitaSteam.cs
// (SteamKit2, NativeAOT static library); its C entry points are weak here so a build without it still links.
#import <CoreImage/CoreImage.h>
#import <Security/Security.h>
#define __STDC_WANT_LIB_EXT1__ 1
#include <string.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#define WEAK __attribute__((weak_import))
extern int noita_steam_start(const char *dir, const char *account, const char *token) WEAK;
extern int noita_steam_status(char *buf, int len) WEAK;
extern int noita_steam_take_login(char *account, int alen, char *token, int tlen) WEAK;
extern void noita_steam_login_dropped(void) WEAK;
extern int noita_steam_take_drop(void) WEAK;
extern int noita_steam_password(const char *account, const char *password) WEAK;
extern void noita_steam_code(const char *code) WEAK;
extern int noita_steam_qr(void) WEAK;
extern int noita_steam_sign_out(void) WEAK;
extern int noita_steam_sync_mods(const char *mods) WEAK;
extern void noita_steam_stop(void) WEAK;
extern int noita_steam_cloud_probe(void) WEAK;
extern int noita_steam_cloud_get_save(const char *stage) WEAK;
extern int noita_steam_cloud_put_save(const char *save, const char *synced, int force) WEAK;
extern int noita_steam_cloud_check(const char *save, const char *synced) WEAK;
extern void noita_steam_clear_progress(void) WEAK;

static NSString *steam_dir(void) {
    return [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"steam"];
}
static NSString *cloud_stage(void) { return [steam_dir() stringByAppendingPathComponent:@"cloud-stage"]; }
static NSString *cloud_synced(void) { return [steam_dir() stringByAppendingPathComponent:@"cloud-synced.txt"]; }
static NSString *phone_save(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita/save00"];
}
static NSString *appliedMessage;  // shown once on the main menu after a cloud save was swapped in

// ---- Keychain: one generic-password item, this device only, readable after the first unlock ----
static NSString *const KC_SERVICE = @"noita-ios.steam";

static NSDictionary *kc_query(void) {
    return @{(id)kSecClass : (id)kSecClassGenericPassword, (id)kSecAttrService : KC_SERVICE};
}

static BOOL kc_load(NSString **account, NSString **token) {
    NSMutableDictionary *q = [kc_query() mutableCopy];
    q[(id)kSecReturnAttributes] = @YES;
    q[(id)kSecReturnData] = @YES;
    q[(id)kSecMatchLimit] = (id)kSecMatchLimitOne;
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((CFDictionaryRef)q, &out);
    if (st != errSecSuccess) {
        if (st != errSecItemNotFound) fprintf(stderr, "[steam-ui] keychain read: OSStatus %d\n", (int)st);
        return NO;
    }
    NSDictionary *d = CFBridgingRelease(out);
    *account = d[(id)kSecAttrAccount];
    *token = [[NSString alloc] initWithData:d[(id)kSecValueData] encoding:NSUTF8StringEncoding];
    return (*account).length && (*token).length;
}

static BOOL kc_store(NSString *account, NSString *token) {
    SecItemDelete((CFDictionaryRef)kc_query());
    NSMutableDictionary *q = [kc_query() mutableCopy];
    q[(id)kSecAttrAccount] = account;
    q[(id)kSecValueData] = [token dataUsingEncoding:NSUTF8StringEncoding];
    q[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    OSStatus st = SecItemAdd((CFDictionaryRef)q, NULL);
    fprintf(stderr, "[steam-ui] keychain store: OSStatus %d\n", (int)st);
    return st == errSecSuccess;
}

static void kc_delete(void) {
    OSStatus st = SecItemDelete((CFDictionaryRef)kc_query());
    fprintf(stderr, "[steam-ui] keychain delete: OSStatus %d\n", (int)st);
}

static UIImage *qr_image(NSString *text) {
    CIFilter *f = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [f setValue:[text dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [f setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *img = [f.outputImage imageByApplyingTransform:CGAffineTransformMakeScale(8, 8)];
    CGImageRef cg = [[CIContext context] createCGImage:img fromRect:img.extent];
    UIImage *u = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return u;
}

static BOOL autoSyncFlag;

// Test hooks run only in the Simulator or the dev bundle (a bundle id ending in .dev, installed by dev/dev-install.sh and
// launched by devicectl with environment variables); the AltStore app (another bundle id) never honours them.
static BOOL test_hooks(void) {
    return getenv("SIMULATOR_UDID") || [NSBundle.mainBundle.bundleIdentifier hasSuffix:@".dev"];
}

@interface NoitaSteamCard : NSObject
@property(weak) UIViewController *host;
@property(copy) NSString *(^modsDir)(void);
@property(strong) UIStackView *view;
@property(strong) UILabel *status, *detail;
@property(strong) UIImageView *qrView;
@property(strong) UIButton *openApp, *password, *sync, *cloudSave, *cloudPut, *signOut;
@property BOOL conflictShown;
@property(copy) NSString *shownQr, *shownPrompt;
@property(strong) NSTimer *timer;
@property BOOL busy;
@property(copy) void (^onFinished)(NSString *summary);
@end

static UIButton *steam_button(NSString *t) {
    UIButtonConfiguration *c = UIButtonConfiguration.tintedButtonConfiguration;
    c.title = t;
    c.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    c.baseForegroundColor = [UIColor colorWithRed:1 green:0.7 blue:0.45 alpha:1];
    return [UIButton buttonWithConfiguration:c primaryAction:nil];
}

@implementation NoitaSteamCard

- (instancetype)initWithHost:(UIViewController *)host privateDir:(NSString *)dir modsDir:(NSString * (^)(void))mods {
    self = [super init];
    self.host = host;
    self.modsDir = mods;
    UIColor *dim = [UIColor colorWithWhite:1 alpha:0.7];
    self.status = [UILabel new];
    self.status.font = [UIFont systemFontOfSize:14];
    self.status.textColor = UIColor.whiteColor;
    self.status.numberOfLines = 0;
    self.detail = [UILabel new];
    self.detail.font = [UIFont systemFontOfSize:12];
    self.detail.textColor = dim;
    self.detail.numberOfLines = 0;
    self.qrView = [UIImageView new];
    self.qrView.layer.magnificationFilter = kCAFilterNearest;
    self.qrView.backgroundColor = UIColor.whiteColor;
    self.qrView.layer.cornerRadius = 6;
    self.qrView.clipsToBounds = YES;
    [self.qrView.widthAnchor constraintEqualToConstant:110].active = YES;
    [self.qrView.heightAnchor constraintEqualToConstant:110].active = YES;
    self.qrView.hidden = YES;
    self.openApp = steam_button(@"Open in Steam app");
    self.password = steam_button(@"Use password…");
    self.sync = steam_button(@"Get Workshop mods");
    self.cloudSave = steam_button(@"Get Steam Cloud save…");
    [self.cloudSave addTarget:self action:@selector(askCloudSave) forControlEvents:UIControlEventPrimaryActionTriggered];
    self.cloudPut = steam_button(@"Upload save to Steam Cloud…");
    [self.cloudPut addTarget:self action:@selector(askCloudPut) forControlEvents:UIControlEventPrimaryActionTriggered];
    self.signOut = steam_button(@"Sign out");
    [self.openApp addTarget:self action:@selector(openInApp) forControlEvents:UIControlEventPrimaryActionTriggered];
    [self.password addTarget:self action:@selector(askPassword) forControlEvents:UIControlEventPrimaryActionTriggered];
    [self.sync addTarget:self action:@selector(syncMods) forControlEvents:UIControlEventPrimaryActionTriggered];
    [self.signOut addTarget:self action:@selector(doSignOut) forControlEvents:UIControlEventPrimaryActionTriggered];
    self.view = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.status, self.qrView, self.openApp, self.password, self.sync, self.cloudSave, self.cloudPut, self.signOut, self.detail
    ]];
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.spacing = 8;
    self.view.alignment = UIStackViewAlignmentLeading;
    for (UIView *v in @[ self.openApp, self.password, self.sync, self.cloudSave, self.cloudPut, self.signOut ]) v.hidden = YES;

    if (!noita_steam_start) {
        self.status.text = @"Not in this build (made without Steam). The game runs offline.";
        self.status.textColor = dim;
        return self;
    }
    NSString *acct = nil, *tok = nil;
    BOOL remembered = kc_load(&acct, &tok);
    fprintf(stderr, "[steam-ui] remembered sign-in: %s\n", remembered ? "yes" : "no");
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    noita_steam_start(dir.fileSystemRepresentation, remembered ? acct.UTF8String : NULL, remembered ? tok.UTF8String : NULL);
    self.status.text = @"Connecting to Steam…";
    __weak NoitaSteamCard *weak = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { [weak poll]; }];
    // Test hook (Simulator / dev bundle only): NOITA_STEAM_AUTOSYNC=1 fetches Workshop mods once signed in.
    if (test_hooks() && getenv("NOITA_STEAM_AUTOSYNC")) autoSyncFlag = YES;
    return self;
}

- (void)poll {
    char buf[8192];
    if (noita_steam_status(buf, sizeof buf) <= 0) return;
    NSDictionary *s = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:strlen(buf)] options:0 error:nil];
    if (![s isKindOfClass:NSDictionary.class]) return;
    // A fresh sign-in goes to the Keychain; a refused or signed-out one leaves it.
    char a[256], tk[4096];
    if (noita_steam_take_drop && noita_steam_take_drop() == 1) kc_delete();  // first: a new sign-in below wins
    int took = noita_steam_take_login(a, sizeof a, tk, sizeof tk);
    if (took == 1) kc_store(@(a), @(tk));
    else if (took < 0) fprintf(stderr, "[steam-ui] sign-in too long to keep; it works for this session only\n");
    memset_s(tk, sizeof tk, 0, sizeof tk);
    NSString *state = s[@"state"], *qr = s[@"qr"], *msg = s[@"message"], *acct = s[@"account"], *prog = s[@"progress"];
    BOOL busy = [s[@"busy"] boolValue];
    if (self.busy && !busy && self.onFinished && prog.length)
        self.onFinished([prog componentsSeparatedByString:@"\n"].firstObject);
    self.busy = busy;
    BOOL online = [state isEqualToString:@"online"], signedOut = [state isEqualToString:@"signed_out"];
    NSString *text;
    if (online) text = [NSString stringWithFormat:@"✓ Signed in as %@.", acct];
    else if ([state isEqualToString:@"connecting"] || [state isEqualToString:@"off"]) text = @"Connecting to Steam…";
    else if ([state isEqualToString:@"logging_on"]) text = @"Signing in…";
    else if ([state isEqualToString:@"approve"]) text = @"Approve the sign-in in the Steam app on your phone.";
    else if ([state isEqualToString:@"authenticating"]) text = @"Signing in…";
    else text = qr.length ? @"Sign in for Workshop mods: scan with the Steam app on another device, or:"
                          : @"Sign in to Steam for Workshop mods.";
    if (msg.length) text = [text stringByAppendingFormat:@"\n%@", msg];
    self.status.text = text;
    BOOL showQr = signedOut && qr.length;
    if (showQr && ![qr isEqualToString:self.shownQr]) {
        self.qrView.image = qr_image(qr);
        self.shownQr = qr;
    }
    self.qrView.hidden = !showQr;
    self.openApp.hidden = !showQr;
    self.password.hidden = !signedOut;
    self.sync.hidden = !online;
    // Steam Cloud saves: download (swapped in at the next start, phone save backed up) and upload (asks first).
    self.cloudSave.hidden = !online || !noita_steam_cloud_get_save;
    self.cloudPut.hidden = !online || !noita_steam_cloud_put_save;
    self.cloudPut.enabled = !busy;
    self.signOut.hidden = !online;
    self.sync.enabled = !busy;
    self.cloudSave.enabled = !busy;
    self.signOut.enabled = !busy;
    self.detail.text = prog.length ? prog : (online ? @"Downloads the mods you subscribe to on the Steam Workshop into "
                                                      @"the game's mods folder. New mods start switched off: enable them "
                                                      @"in Noita's Mods menu.\n"
                                                      @"Saves sync by themselves: when Noita starts and when you Save & Quit. "
                                                      @"If the phone and another device both changed the save, you're asked "
                                                      @"which to keep (the other is backed up). The two buttons do it by hand."
                                                    : @"");
    self.detail.hidden = !self.detail.text.length;
    NSString *prompt = s[@"code_prompt"];
    if (prompt.length && ![prompt isEqualToString:self.shownPrompt] && !self.host.presentedViewController) {
        self.shownPrompt = prompt;
        [self askCode:prompt];
    }
    if (!prompt.length) self.shownPrompt = nil;
    static BOOL probed;  // test hook (Simulator / dev bundle): NOITA_STEAM_CLOUDLIST=1 lists Steam Cloud once, read-only
    if (online && !busy && !probed && test_hooks() && getenv("NOITA_STEAM_CLOUDLIST") && noita_steam_cloud_probe) {
        probed = YES;
        noita_steam_cloud_probe();
    }
    if ([s[@"cloud_conflict"] boolValue] && !busy && !self.conflictShown && !self.host.presentedViewController) {
        self.conflictShown = YES;
        if (test_hooks() && getenv("NOITA_STEAM_CLOUDPUT_FORCE")) {
            fprintf(stderr, "[steam-ui] cloud upload conflict: replacing (test hook)\n");
            [self cloudPut:YES];
        } else [self askReplace:prog];
    }
    if (![s[@"cloud_conflict"] boolValue]) self.conflictShown = NO;
    static BOOL cloudPut;
    if (online && !busy && !cloudPut && test_hooks() && getenv("NOITA_STEAM_CLOUDPUT") && noita_steam_cloud_put_save) {
        cloudPut = YES;
        [self cloudPut:NO];
    }
    static BOOL cloudGot;
    if (online && !busy && !cloudGot && test_hooks() && getenv("NOITA_STEAM_CLOUDGET") && noita_steam_cloud_get_save) {
        cloudGot = YES;
        [NSFileManager.defaultManager createDirectoryAtPath:steam_dir() withIntermediateDirectories:YES attributes:nil error:nil];
        noita_steam_cloud_get_save(cloud_stage().fileSystemRepresentation);
    }
    if (online && autoSyncFlag && !busy) {
        autoSyncFlag = NO;
        [self syncMods];
    }
}

- (void)openInApp {
    if (self.shownQr.length) [UIApplication.sharedApplication openURL:[NSURL URLWithString:self.shownQr] options:@{} completionHandler:nil];
}

- (void)askPassword {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Sign in to Steam"
        message:@"Your account name and password go straight to Steam; only the sign-in Steam gives back is kept "
                @"(in this phone's Keychain)."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
      f.placeholder = @"Account name";
      f.autocapitalizationType = UITextAutocapitalizationTypeNone;
      f.autocorrectionType = UITextAutocorrectionTypeNo;
      f.textContentType = UITextContentTypeUsername;
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
      f.placeholder = @"Password";
      f.secureTextEntry = YES;
      f.textContentType = UITextContentTypePassword;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *wa = a;
    [a addAction:[UIAlertAction actionWithTitle:@"Sign in" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
      noita_steam_password(wa.textFields[0].text.UTF8String ?: "", wa.textFields[1].text.UTF8String ?: "");
    }]];
    [self.host presentViewController:a animated:YES completion:nil];
}

- (void)askCode:(NSString *)prompt {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Steam Guard" message:prompt
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
      f.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
      f.autocorrectionType = UITextAutocorrectionTypeNo;
      f.textContentType = UITextContentTypeOneTimeCode;
    }];
    __weak UIAlertController *wa = a;
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
      noita_steam_qr();
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
      noita_steam_code(wa.textFields[0].text.UTF8String ?: "");
    }]];
    [self.host presentViewController:a animated:YES completion:nil];
}

- (void)syncMods {
    NSString *mods = self.modsDir ? self.modsDir() : nil;
    if (!mods) {
        self.detail.text = @"Install the game files first (card 1).";
        self.detail.hidden = NO;
        return;
    }
    noita_steam_sync_mods(mods.fileSystemRepresentation);
}

- (void)askCloudSave {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Get your Steam Cloud save?"
        message:@"Downloads your Noita save from Steam Cloud (the one your PC or Steam Deck uploaded: current run, "
                @"unlocks and stats) and puts it in place the next time Noita starts. The phone's current save is "
                @"moved to a backup first, not deleted. Nothing is uploaded or changed in Steam Cloud."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Download" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
      [NSFileManager.defaultManager createDirectoryAtPath:steam_dir() withIntermediateDirectories:YES attributes:nil error:nil];
      noita_steam_cloud_get_save(cloud_stage().fileSystemRepresentation);
    }]];
    [self.host presentViewController:a animated:YES completion:nil];
}

- (void)cloudPut:(BOOL)force {
    [NSFileManager.defaultManager createDirectoryAtPath:steam_dir() withIntermediateDirectories:YES attributes:nil error:nil];
    noita_steam_cloud_put_save(phone_save().fileSystemRepresentation, cloud_synced().fileSystemRepresentation, force);
}

- (void)askCloudPut {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Upload your save to Steam Cloud?"
        message:@"Sends this phone's Noita save (current run, unlocks and stats) to Steam Cloud, so your PC or Steam Deck "
                @"continues from it the next time Noita starts there. It replaces the save in Steam Cloud. If Steam "
                @"Cloud has a newer save from another device, you'll be asked first."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Upload" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
      [self cloudPut:NO];
    }]];
    [self.host presentViewController:a animated:YES completion:nil];
}

- (void)askReplace:(NSString *)why {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Steam Cloud has a newer save"
        message:[why stringByAppendingString:@"\n\nReplace it with this phone's save? The cloud save would be lost "
                                              @"unless another device still has it. To keep it, use \"Get Steam Cloud save\" instead."]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Keep the cloud save" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Replace it" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
      [self cloudPut:YES];
    }]];
    [self.host presentViewController:a animated:YES completion:nil];
}

- (void)doSignOut { noita_steam_sign_out(); }

- (void)stop {
    [self.timer invalidate];
    if (noita_steam_stop) noita_steam_stop();
}
@end

// For launcher.m: the card body (retained by the returned view through an associated object).
#import <objc/runtime.h>
UIView *ios_steam_card(UIViewController *host, NSString *privateDir, NSString * (^modsDir)(void)) {
    NoitaSteamCard *c = [[NoitaSteamCard alloc] initWithHost:host privateDir:privateDir modsDir:modsDir];
    objc_setAssociatedObject(c.view, "card", c, OBJC_ASSOCIATION_RETAIN);
    return c.view;
}

BOOL ios_steam_card_busy(UIView *v) {
    NoitaSteamCard *c = objc_getAssociatedObject(v, "card");
    return c.busy;
}

void ios_steam_card_stop(UIView *v) {
    NoitaSteamCard *c = objc_getAssociatedObject(v, "card");
    [c stop];
}

// ---- In the game: a Steam button on Noita's main menu ----
// Noita reads its mods folder only at startup, so mods fetched here download in the background while you play and
// load the next time Noita starts (the result says so). The sheet is the same Steam card as the setup screen.
static UIButton *pauseButton;
static UIView *gameCard;
static UILabel *toast;
static BOOL mainMenuShowing;
static UIViewController *sheetVC;  // shown as a plain overlay view on the game window, not presented: presenting a
                                   // view controller over SDL's started a run on the title screen (device, build 11)

@interface NoitaSteamSheet : UIViewController
@end
@implementation NoitaSteamSheet
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.09 green:0.07 blue:0.11 alpha:1];
    UILabel *title = [UILabel new];
    title.text = @"Steam";
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:1 green:0.62 blue:0.32 alpha:1];
    UIButton *done = steam_button(@"Done");
    [done addTarget:self action:@selector(close) forControlEvents:UIControlEventPrimaryActionTriggered];
    UILabel *note = [UILabel new];
    note.text = @"Downloads keep going after you close this. Noita loads mods when it starts, so new or updated mods "
                @"appear after a restart (swipe Noita away in the app switcher, then open it again).";
    note.font = [UIFont systemFontOfSize:12];
    note.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    note.numberOfLines = 0;
    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[ title, [UIView new], done ]];
    head.alignment = UIStackViewAlignmentCenter;
    UIStackView *all = [[UIStackView alloc] initWithArrangedSubviews:@[ head, gameCard, note ]];
    all.axis = UILayoutConstraintAxisVertical;
    all.spacing = 14;
    all.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:all];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:g.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
        [all.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:18],
        [all.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-18],
        [all.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:22],
        [all.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-22],
    ]];
}
- (void)close {
    [self.view removeFromSuperview];
    // a download keeps running: the card's poll timer and the C# task don't belong to this view
    pauseButton.hidden = !mainMenuShowing;
    fprintf(stderr, "[steam-ui] Steam sheet closed\n");
}
@end

static UIWindow *game_window(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) return w;
    return nil;
}

static void show_toast(NSString *text) {
    UIWindow *w = game_window();
    if (!w || !text.length) return;
    if (!toast) {
        toast = [UILabel new];
        toast.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        toast.textColor = UIColor.whiteColor;
        toast.backgroundColor = [UIColor colorWithRed:0.12 green:0.09 blue:0.14 alpha:0.92];
        toast.layer.cornerRadius = 12;
        toast.clipsToBounds = YES;
        toast.numberOfLines = 0;
        toast.textAlignment = NSTextAlignmentCenter;
    }
    toast.text = text;
    CGFloat width = MIN(560, w.bounds.size.width - 80);
    CGSize sz = [toast sizeThatFits:CGSizeMake(width - 24, 400)];
    toast.frame = CGRectMake((w.bounds.size.width - width) / 2, w.safeAreaInsets.top + 16, width, sz.height + 20);
    toast.alpha = 1;
    [w addSubview:toast];
    [UIView animateWithDuration:0.4 delay:8 options:0 animations:^{ toast.alpha = 0; } completion:nil];
}

static NSString *mods_dir(void) {
    const char *g = getenv("NOITA_DIR");
    return g && *g ? [@(g) stringByAppendingPathComponent:@"mods"] : nil;
}

// Results that ended while the sheet was closed. Automatic Workshop checks only speak up when something arrived.
static void ensure_card_toasts(void) {
    NoitaSteamCard *c = objc_getAssociatedObject(gameCard, "card");
    if (!c || c.onFinished) return;
    c.onFinished = ^(NSString *summary) {
      if (sheetVC.view.superview) return;
      if ([summary containsString:@" subscribed: "] && [summary containsString:@": 0 new, 0 updated"]) return;
      if ([summary containsString:@" subscribed: "])
          summary = [@"Workshop: " stringByAppendingString:[summary stringByAppendingString:@" Restart Noita to load new or updated mods."]];
      show_toast(summary);
    };
}

static void open_sheet(void) {
    UIWindow *w = game_window();
    if (!w || sheetVC.view.superview) return;
    if (!gameCard) {
        NSString *priv = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"steam"];
        gameCard = ios_steam_card(w.rootViewController, priv, ^NSString * { return mods_dir(); });
    }
    ensure_card_toasts();
    // Alerts (password, Steam Guard code) still come from the root view controller; only at sign-in.
    ((NoitaSteamCard *)objc_getAssociatedObject(gameCard, "card")).host = w.rootViewController;
    if (!sheetVC) sheetVC = [NoitaSteamSheet new];
    UIView *v = sheetVC.view;
    UIEdgeInsets in = w.safeAreaInsets;
    CGRect area = UIEdgeInsetsInsetRect(w.bounds, UIEdgeInsetsMake(in.top + 20, in.left + 40, in.bottom + 20, in.right + 40));
    CGFloat width = MIN(area.size.width, 720);
    v.frame = CGRectMake(CGRectGetMidX(area) - width / 2, area.origin.y, width, area.size.height);
    v.layer.cornerRadius = 18;
    v.clipsToBounds = YES;
    [w addSubview:v];
    [w bringSubviewToFront:v];
    pauseButton.hidden = YES;  // it would sit on the panel's corner
    fprintf(stderr, "[steam-ui] in-game Steam sheet opened\n");
}

@interface NoitaSteamOpener : NSObject
@end
@implementation NoitaSteamOpener
+ (void)open { open_sheet(); }
@end

// From game_setup.c (main thread), every frame: whether Noita's main menu is showing.
void ios_steam_set_main_menu(int paused) {
    static int last = -1;
    if (!noita_steam_start || paused == last) return;  // a build without Steam, or no change
    last = paused;
    fprintf(stderr, "[steam-ui] main menu %s: Steam button %s\n", paused ? "showing" : "gone", paused ? "shown" : "hidden");
    UIWindow *w = game_window();
    if (!w) return;
    if (!pauseButton) {
        UIButtonConfiguration *c = UIButtonConfiguration.filledButtonConfiguration;
        c.title = @"Steam";
        c.image = [UIImage systemImageNamed:@"cloud.fill"];
        c.imagePadding = 6;
        c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        c.baseBackgroundColor = [UIColor colorWithRed:0.86 green:0.42 blue:0.16 alpha:0.9];
        pauseButton = [UIButton buttonWithConfiguration:c primaryAction:nil];
        [pauseButton addTarget:NoitaSteamOpener.class action:@selector(open) forControlEvents:UIControlEventPrimaryActionTriggered];
    }
    if (paused) {
        CGSize sz = [pauseButton sizeThatFits:CGSizeMake(200, 60)];
        UIEdgeInsets in = w.safeAreaInsets;
        // Bottom right: empty on the title screen and the Mods screen (the top right holds the Mods screen's help).
        pauseButton.frame = CGRectMake(w.bounds.size.width - in.right - sz.width - 20,
                                       w.bounds.size.height - in.bottom - sz.height - 16, sz.width, sz.height);
        [w addSubview:pauseButton];
        [w bringSubviewToFront:pauseButton];
        // Test hook (Simulator / dev bundle only): NOITA_STEAM_SHEET=1 opens the sheet when the main menu shows.
        if (test_hooks() && getenv("NOITA_STEAM_SHEET")) {
            static BOOL once;
            if (!once) { once = YES; dispatch_async(dispatch_get_main_queue(), ^{ open_sheet(); }); }
        }
    }
    mainMenuShowing = paused;
    static BOOL modsChecked;
    if (paused && !modsChecked && gameCard && !(test_hooks() && getenv("NOITA_STEAM_NOAUTO"))) {
        modsChecked = YES;  // the card fetches Workshop mods once it is signed in and idle
        autoSyncFlag = YES;
        fprintf(stderr, "[steam-sync] main menu: automatic Workshop check queued\n");
    }
    if (paused && appliedMessage) {
        show_toast(appliedMessage);
        appliedMessage = nil;
    }
    pauseButton.hidden = !paused || sheetVC.view.superview != nil;
    if (!paused && sheetVC.view.superview) [sheetVC.view removeFromSuperview];  // a run started: the panel goes
}

// From ios_main.c before the game starts: swap in a Steam Cloud save that was downloaded last session. The phone's
// save00 goes to Library/Application Support/steam/save-backups/save00-<time> (the newest 5 are kept).
void ios_steam_apply_cloud_save(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stage = cloud_stage(), *ready = [stage stringByAppendingPathComponent:@"ready"];
    NSString *staged = [stage stringByAppendingPathComponent:@"save00"];
    if (test_hooks() && getenv("NOITA_STEAM_DISCARD_STAGE")) {  // test hook: throw a staged cloud save away
        fprintf(stderr, "[steam-ui] staged cloud save discarded (test hook): %d\n", [fm removeItemAtPath:stage error:nil]);
        return;
    }
    if (![fm fileExistsAtPath:ready] || ![fm fileExistsAtPath:staged]) return;
    NSString *saves = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita"];
    NSString *save = [saves stringByAppendingPathComponent:@"save00"];
    NSString *backups = [steam_dir() stringByAppendingPathComponent:@"save-backups"];
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *backup = [backups stringByAppendingPathComponent:[@"save00-" stringByAppendingString:[df stringFromDate:NSDate.date]]];
    [fm createDirectoryAtPath:backups withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:saves withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *e = nil;
    BOOL had = [fm fileExistsAtPath:save];
    if (had && ![fm moveItemAtPath:save toPath:backup error:&e]) {
        fprintf(stderr, "[steam-ui] cloud save NOT applied: backing up the phone's save failed: %s\n", e.localizedDescription.UTF8String);
        return;
    }
    if (![fm moveItemAtPath:staged toPath:save error:&e]) {
        fprintf(stderr, "[steam-ui] cloud save NOT applied: %s; the phone's save is put back\n", e.localizedDescription.UTF8String);
        if (had) [fm moveItemAtPath:backup toPath:save error:nil];
        return;
    }
    NSArray *info = [[NSString stringWithContentsOfFile:ready encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"];
    NSString *manifest = [stage stringByAppendingPathComponent:@"manifest"];
    [fm removeItemAtPath:cloud_synced() error:nil];
    if ([fm fileExistsAtPath:manifest]) [fm moveItemAtPath:manifest toPath:cloud_synced() error:nil];
    [fm removeItemAtPath:stage error:nil];
    fprintf(stderr, "[steam-ui] cloud save applied (%s files, newest %s); phone save backed up: %s\n",
            info.count > 1 ? [info[1] UTF8String] : "?", info.count > 3 ? [info[3] UTF8String] : "?", had ? "yes" : "none");
    appliedMessage = @"Your Steam Cloud save is in place. The phone's previous save was kept as a backup.";
    // keep the newest 5 phone-save backups and the newest 3 cloud-save copies
    for (NSString *prefix in @[ @"save00-", @"cloud-" ]) {
        NSArray *all = [[[fm contentsOfDirectoryAtPath:backups error:nil] filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", prefix]] sortedArrayUsingSelector:@selector(compare:)];
        NSUInteger keep = [prefix isEqualToString:@"cloud-"] ? 3 : 5;
        for (NSUInteger i = 0; i + keep < all.count; i++) [fm removeItemAtPath:[backups stringByAppendingPathComponent:all[i]] error:nil];
    }
}

// ---- Automatic Steam Cloud save sync ----
// At start-up (before the game reads its save): compare the phone's save, Steam Cloud's and the record of the last sync;
// only the phone changed -> upload, only the cloud changed -> download (swapped in right after), both -> ask. When Noita
// exits (Save & Quit) the phone's save is uploaded unless Steam Cloud changed meanwhile (then the next start asks).

static NSDictionary *steam_state(void) {
    char buf[8192];
    if (!noita_steam_status || noita_steam_status(buf, sizeof buf) <= 0) return @{};
    NSDictionary *s = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:strlen(buf)] options:0 error:nil];
    return [s isKindOfClass:NSDictionary.class] ? s : @{};
}

static void exit_upload(void) {
    static int ran;
    if (ran++) return;
    NSDictionary *s = steam_state();
    fprintf(stderr, "[steam-sync] exit: Steam %s\n", [s[@"state"] UTF8String] ?: "?");
    if (![s[@"state"] isEqualToString:@"online"] || !noita_steam_cloud_put_save) return;
    if ([NSFileManager.defaultManager fileExistsAtPath:[cloud_stage() stringByAppendingPathComponent:@"ready"]]) {
        fprintf(stderr, "[steam-sync] exit: a downloaded save waits to be applied; nothing uploaded\n");
        return;
    }
    for (int i = 0; i < 50 && [steam_state()[@"busy"] boolValue]; i++) usleep(100000);  // let a running job finish
    if (noita_steam_cloud_put_save(phone_save().fileSystemRepresentation, cloud_synced().fileSystemRepresentation, 0) != 0) {
        fprintf(stderr, "[steam-sync] exit: Steam busy, save not uploaded (the next start will)\n");
        return;
    }
    usleep(200000);
    for (int i = 0; i < 450 && [steam_state()[@"busy"] boolValue]; i++) usleep(100000);  // up to 45 s
    s = steam_state();
    fprintf(stderr, "[steam-sync] exit upload: %s\n", [s[@"progress"] UTF8String] ?: "?");
}

// mina4mac's exit/_exit (patches/mina4mac-exit-hook.patch): Noita's Save & Quit ends here, skipping atexit.
void mina4mac_before_exit(int code) {
    fprintf(stderr, "[steam-sync] game exiting (code %d)\n", code);
    if (code == 0) exit_upload();
}

@interface NoitaSyncScreen : UIViewController
@property(strong) UILabel *label;
@property BOOL skipped;
@end
@implementation NoitaSyncScreen
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.05 blue:0.09 alpha:1];
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = UIColor.whiteColor;
    [spin startAnimating];
    self.label = [UILabel new];
    self.label.textColor = UIColor.whiteColor;
    self.label.font = [UIFont systemFontOfSize:15];
    self.label.numberOfLines = 0;
    self.label.textAlignment = NSTextAlignmentCenter;
    self.label.text = @"Steam Cloud: connecting…";
    UIButton *skip = steam_button(@"Play now");
    [skip addTarget:self action:@selector(skip) forControlEvents:UIControlEventPrimaryActionTriggered];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[ spin, self.label, skip ]];
    st.axis = UILayoutConstraintAxisVertical;
    st.alignment = UIStackViewAlignmentCenter;
    st.spacing = 16;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [st.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [st.widthAnchor constraintLessThanOrEqualToConstant:520],
    ]];
}
- (void)skip { self.skipped = YES; }
@end

static void run_for(double seconds) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, true); }

// Waits (running the main loop, so the card's sign-in polling works) until done() or the timeout or Play now.
static BOOL wait_until(NoitaSyncScreen *vc, double timeout, BOOL (^done)(NSDictionary *)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!vc.skipped && end.timeIntervalSinceNow > 0) {
        NSDictionary *s = steam_state();
        if (done(s)) return YES;
        NSString *p = s[@"progress"];
        if (p.length && [s[@"busy"] boolValue]) vc.label.text = p;
        run_for(0.1);
    }
    return NO;
}

static int ask_conflict(NoitaSyncScreen *vc, NSString *cloudTime) {
    __block int choice = 0;  // 1 cloud, 2 phone, 3 later
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Two different Noita saves"
        message:[NSString stringWithFormat:@"Your save changed on this phone and on another device (Steam Cloud, last "
                 @"changed %@) since they were last in sync. Which one do you want to play?\n\nUsing the cloud save "
                 @"keeps this phone's save as a backup. Keeping the phone's save first downloads the cloud save as a "
                 @"backup on this phone, then replaces it in Steam Cloud.", cloudTime.length ? cloudTime : @"recently"]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Use the Steam Cloud save" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) { choice = 1; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Keep this phone's save" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) { choice = 2; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Decide later (play without syncing)" style:UIAlertActionStyleCancel
                                        handler:^(UIAlertAction *x) { choice = 3; }]];
    [vc presentViewController:a animated:YES completion:nil];
    const char *auto_choice = test_hooks() ? getenv("NOITA_STEAM_CONFLICT") : NULL;  // test hook: cloud/phone/later
    NSDate *shown = NSDate.date;
    while (!choice) {
        run_for(0.1);
        if (auto_choice && -shown.timeIntervalSinceNow > 3) {
            choice = !strcmp(auto_choice, "cloud") ? 1 : !strcmp(auto_choice, "phone") ? 2 : 3;
            [a dismissViewControllerAnimated:NO completion:nil];
        }
    }
    fprintf(stderr, "[steam-sync] conflict: %s\n", choice == 1 ? "use the cloud save" : choice == 2 ? "keep the phone's save" : "decide later");
    return choice;
}

static BOOL not_busy(NSDictionary *s) { return ![s[@"busy"] boolValue]; }

void ios_steam_boot_sync(void) {
    if (!noita_steam_start || !noita_steam_cloud_check) return;
    if (test_hooks() && getenv("NOITA_STEAM_NOBOOT")) return;
    NSString *acct = nil, *tok = nil;
    if (!kc_load(&acct, &tok)) {
        fprintf(stderr, "[steam-sync] not signed in to Steam: no automatic sync\n");
        return;
    }
    acct = tok = nil;
    UIWindowScene *scene = nil;
    for (int i = 0; i < 200 && !scene; i++) {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
            if ([sc isKindOfClass:UIWindowScene.class]) scene = (UIWindowScene *)sc;
        if (!scene) run_for(0.05);
    }
    NoitaSyncScreen *vc = [NoitaSyncScreen new];
    UIWindow *w = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.rootViewController = vc;
    [w makeKeyAndVisible];
    [vc loadViewIfNeeded];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:steam_dir() withIntermediateDirectories:YES attributes:nil error:nil];
    gameCard = ios_steam_card(vc, steam_dir(), ^NSString * { return mods_dir(); });  // starts Steam; reused in the game
    ensure_card_toasts();
    static BOOL atexitSet;
    if (!atexitSet) { atexitSet = YES; atexit(exit_upload); }
    NSString *outcome = @"skipped";
    if (!wait_until(vc, 15, ^BOOL(NSDictionary *s) {
            return [s[@"state"] isEqualToString:@"online"] || [s[@"state"] isEqualToString:@"signed_out"]; }) ||
        ![steam_state()[@"state"] isEqualToString:@"online"]) {
        outcome = vc.skipped ? @"Play now before Steam answered" : @"Steam not reachable or signed out: playing offline";
        goto done;
    }
    vc.label.text = @"Steam Cloud: comparing saves…";
    wait_until(vc, 10, ^BOOL(NSDictionary *s) { return not_busy(s); });
    if (vc.skipped || noita_steam_cloud_check(phone_save().fileSystemRepresentation, cloud_synced().fileSystemRepresentation) != 0) goto done;
    if (!wait_until(vc, 30, ^BOOL(NSDictionary *s) {
            NSString *c = s[@"cloud_check"]; return c.length && ![c isEqualToString:@"checking"]; })) goto done;
    {
        NSDictionary *s = steam_state();
        NSString *check = s[@"cloud_check"], *newest = s[@"cloud_newest"];
        outcome = check;
        int choice = 0;
        if ([check isEqualToString:@"both"]) choice = ask_conflict(vc, newest);
        if ([check isEqualToString:@"cloud"] || choice == 1) {
            vc.label.text = [NSString stringWithFormat:@"Steam Cloud: getting your save from %@…", newest];
            noita_steam_cloud_get_save(cloud_stage().fileSystemRepresentation);
            if (!wait_until(vc, 120, ^BOOL(NSDictionary *x) { return not_busy(x); })) {
                // Play now during the download: its result must not replace this session's progress at the next start.
                fprintf(stderr, "[steam-sync] download left running after Play now: it will be discarded\n");
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                  for (int i = 0; i < 1200 && [steam_state()[@"busy"] boolValue]; i++) usleep(100000);
                  [NSFileManager.defaultManager removeItemAtPath:cloud_stage() error:nil];
                });
                outcome = @"download abandoned (Play now)";
            } else outcome = [@"downloaded: " stringByAppendingString:steam_state()[@"progress"] ?: @""];
        } else if ([check isEqualToString:@"phone"] || choice == 2) {
            if (choice == 2) {  // keep a copy of the cloud save on the phone before replacing it
                NSDateFormatter *df = [NSDateFormatter new];
                df.dateFormat = @"yyyyMMdd-HHmmss";
                NSString *keep = [[steam_dir() stringByAppendingPathComponent:@"save-backups"]
                    stringByAppendingPathComponent:[@"cloud-" stringByAppendingString:[df stringFromDate:NSDate.date]]];
                [fm createDirectoryAtPath:keep.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                vc.label.text = @"Steam Cloud: keeping a copy of the cloud save on this phone…";
                noita_steam_cloud_get_save(keep.fileSystemRepresentation);
                BOOL ok = wait_until(vc, 120, ^BOOL(NSDictionary *x) { return not_busy(x); }) &&
                          [fm fileExistsAtPath:[keep stringByAppendingPathComponent:@"ready"]];
                [fm removeItemAtPath:[keep stringByAppendingPathComponent:@"ready"] error:nil];  // inert: never applied
                if (!ok) { outcome = @"cloud backup failed: nothing uploaded"; goto done; }
            }
            vc.label.text = @"Steam Cloud: uploading this phone's save…";
            noita_steam_cloud_put_save(phone_save().fileSystemRepresentation, cloud_synced().fileSystemRepresentation, choice == 2);
            wait_until(vc, 120, ^BOOL(NSDictionary *x) { return not_busy(x); });
            outcome = [@"uploaded: " stringByAppendingString:steam_state()[@"progress"] ?: @""];
        } else if (choice == 3) outcome = @"conflict left for later";
    }
done:
    fprintf(stderr, "[steam-sync] start-up: %s\n", outcome.UTF8String);
    if (noita_steam_clear_progress && ![steam_state()[@"busy"] boolValue]) noita_steam_clear_progress();  // panel starts clean
    w.hidden = YES;
}
