// noita-ios launcher: the setup screen shown before the game when the game files are missing (or when asked for
// with NOITA_LAUNCHER=1). It walks through the three parts of a working install:
//   1. Game files: import Noita-for-iPhone.zip (or any zip of the Noita folder) from Files; it is unpacked here with
//      progress, checked (noita.exe of the supported Steam/GOG build, data/data.wak), and put in Documents/noita.
//      Copying the folder in with Finder/Files still works too.
//   2. Sound: whether FMOD is built into this app (it can only be linked at build time on iOS).
//   3. Steam: sign-in and Workshop mods (glue/steam_ui.m); Steam Cloud saves in a later build.
// Runs on the main thread before the game starts, inside SDL's UIKit app, with a nested run loop.
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <dirent.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/stat.h>
#include "unzip.h"

// noita.exe builds this app's recompiled code supports: the Steam build of Jan 25 2025 (depot 881101).
static const char *SUPPORTED_EXE[] = {
    "808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd",  // Steam, Jan 25 2025
};

static int file_exists(NSString *p) { struct stat st; return stat(p.fileSystemRepresentation, &st) == 0; }

static NSString *sha256_file(NSString *path) {
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return nil;
    CC_SHA256_CTX c;
    CC_SHA256_Init(&c);
    static unsigned char buf[1 << 16];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) CC_SHA256_Update(&c, buf, (CC_LONG)n);
    fclose(f);
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(d, &c);
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [s appendFormat:@"%02x", d[i]];
    return s;
}

// A game folder: noita.exe + data/data.wak. Searches dir and up to two levels below it.
static NSString *find_game_in(NSString *dir, int depth) {
    if (file_exists([dir stringByAppendingPathComponent:@"noita.exe"]) &&
        file_exists([dir stringByAppendingPathComponent:@"data/data.wak"]))
        return dir;
    if (depth <= 0) return nil;
    for (NSString *e in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if ([e hasPrefix:@"."]) continue;
        NSString *sub = [dir stringByAppendingPathComponent:e];
        BOOL isDir = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:sub isDirectory:&isDir] || !isDir) continue;
        NSString *g = find_game_in(sub, depth - 1);
        if (g) return g;
    }
    return nil;
}

typedef NS_ENUM(int, GameState) { GameMissing, GameUnsupported, GameReady };

@interface NoitaLauncher : UIViewController <UIDocumentPickerDelegate>
@property(copy) NSString *docs;
@property(copy) NSString *gameDir, *exeHash;
@property GameState state;
@property BOOL done, busy;
@property(strong) UILabel *gameStatus, *soundStatus, *steamStatus, *progressLabel;
@property(strong) UIProgressView *progress;
@property(strong) UIButton *importButton, *playButton;
@property(strong) UIStackView *cards;
@property(strong) UIView *steamView;
@end

extern UIView *ios_steam_card(UIViewController *host, NSString *privateDir, NSString * (^modsDir)(void));
extern BOOL ios_steam_card_busy(UIView *v);
extern void ios_steam_card_stop(UIView *v);

@implementation NoitaLauncher

static UILabel *label(NSString *t, UIFont *f, UIColor *c) {
    UILabel *l = [UILabel new];
    l.text = t;
    l.font = f;
    l.textColor = c;
    l.numberOfLines = 0;
    return l;
}

static UIButton *button(NSString *t, BOOL primary) {
    UIButtonConfiguration *c = primary ? UIButtonConfiguration.filledButtonConfiguration
                                       : UIButtonConfiguration.tintedButtonConfiguration;
    c.title = t;
    c.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    c.baseBackgroundColor = primary ? [UIColor colorWithRed:0.86 green:0.42 blue:0.16 alpha:1] : nil;
    c.baseForegroundColor = primary ? UIColor.whiteColor : [UIColor colorWithRed:1 green:0.7 blue:0.45 alpha:1];
    return [UIButton buttonWithConfiguration:c primaryAction:nil];
}

static UIView *card(NSString *title, NSString *symbol, UIView *body) {
    UIView *v = [UIView new];
    v.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    v.layer.cornerRadius = 14;
    UIImageView *icon = [[UIImageView alloc]
        initWithImage:[UIImage systemImageNamed:symbol
                              withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20]]];
    icon.tintColor = [UIColor colorWithRed:1 green:0.6 blue:0.3 alpha:1];
    UILabel *t = label(title, [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold], UIColor.whiteColor);
    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[ icon, t ]];
    head.spacing = 10;
    head.alignment = UIStackViewAlignmentCenter;
    UIStackView *s = [[UIStackView alloc] initWithArrangedSubviews:@[ head, body ]];
    s.axis = UILayoutConstraintAxisVertical;
    s.spacing = 8;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:s];
    [NSLayoutConstraint activateConstraints:@[
        [s.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:16],
        [s.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-16],
        [s.topAnchor constraintEqualToAnchor:v.topAnchor constant:14],
        [s.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-14],
    ]];
    return v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.05 blue:0.09 alpha:1];
    UIColor *dim = [UIColor colorWithWhite:1 alpha:0.7];
    UIFont *body = [UIFont systemFontOfSize:14];

    UILabel *title = label(@"Noita for iPhone", [UIFont systemFontOfSize:24 weight:UIFontWeightBold],
                           [UIColor colorWithRed:1 green:0.62 blue:0.32 alpha:1]);
    UILabel *sub = label(@"Setup: add your own copy of the game once; after that Noita starts straight away.",
                         [UIFont systemFontOfSize:13], dim);

    // 1. game files
    self.gameStatus = label(@"", body, UIColor.whiteColor);
    UILabel *gameHelp = label(@"Your Noita folder (Steam, Windows, Jan 25 2025 build) as a zip, e.g. "
                              @"in iCloud Drive or on a network share (Files app). Or copy the folder into On My iPhone > Noita.",
                              [UIFont systemFontOfSize:12], dim);
    self.importButton = button(@"Import zip…", NO);
    [self.importButton addTarget:self action:@selector(pickZip) forControlEvents:UIControlEventPrimaryActionTriggered];
    self.progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progress.progressTintColor = [UIColor colorWithRed:1 green:0.55 blue:0.25 alpha:1];
    self.progress.hidden = YES;
    self.progressLabel = label(@"", [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular], dim);
    self.progressLabel.hidden = YES;
    UIStackView *gameBody = [[UIStackView alloc]
        initWithArrangedSubviews:@[ self.gameStatus, gameHelp, self.importButton, self.progress, self.progressLabel ]];
    gameBody.axis = UILayoutConstraintAxisVertical;
    gameBody.spacing = 8;
    gameBody.alignment = UIStackViewAlignmentLeading;
    [self.progress.widthAnchor constraintEqualToAnchor:gameBody.widthAnchor].active = YES;

    // 2. sound
    BOOL fmod = dlsym(RTLD_DEFAULT, "FMOD_Studio_System_Create") != NULL;
    self.soundStatus = label(fmod ? @"✓ Built into this app (FMOD). Nothing to do."
                                  : @"Not in this build, so the game runs silent. iOS only runs code that was built into the "
                                    @"app, so sound can't be added here. To get it: sign up free at fmod.com, download "
                                    @"\"FMOD Engine\" 2.01.x for iOS (Download > Older), set FMOD_SDK to that file in your "
                                    @"build runner's .env (or run setup-fmod-ios.sh), and build the app again. "
                                    @"The README's \"Sound (FMOD)\" section has the details.",
                             body, fmod ? UIColor.whiteColor : dim);

    // 3. steam
    NSString *priv = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"steam"];
    __weak NoitaLauncher *ws = self;
    self.steamView = ios_steam_card(self, priv, ^NSString * {
      NoitaLauncher *me = ws;
      return me.gameDir ? [me.gameDir stringByAppendingPathComponent:@"mods"] : nil;
    });

    self.playButton = button(@"Play", YES);
    [self.playButton addTarget:self action:@selector(play) forControlEvents:UIControlEventPrimaryActionTriggered];

    UIView *c1 = card(@"1  Game files", @"shippingbox.fill", gameBody);
    UIView *c2 = card(@"2  Sound", @"speaker.wave.2.fill", self.soundStatus);
    UIView *c3 = card(@"3  Steam", @"cloud.fill", self.steamView);
    UIStackView *cols = [[UIStackView alloc] initWithArrangedSubviews:@[ c1, c2, c3 ]];
    cols.axis = UILayoutConstraintAxisVertical;
    cols.spacing = 12;
    cols.alignment = UIStackViewAlignmentTop;
    self.cards = cols;
    UIStackView *all = [[UIStackView alloc] initWithArrangedSubviews:@[ title, sub, cols ]];
    all.axis = UILayoutConstraintAxisVertical;
    all.spacing = 10;
    all.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    [scroll addSubview:all];
    self.playButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.playButton];  // always visible, below the scrolling cards
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.playButton.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.playButton.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
        [self.playButton.widthAnchor constraintGreaterThanOrEqualToConstant:160],
        [scroll.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:g.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.playButton.topAnchor constant:-8],
        [all.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:8],
        [all.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [all.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [all.widthAnchor constraintEqualToAnchor:scroll.widthAnchor multiplier:0.9],
        [all.widthAnchor constraintLessThanOrEqualToConstant:1100],
    ]];
    [self refresh];
    // Test hook (Simulator): NOITA_LAUNCHER_ZIP=<path> imports that zip as if picked in Files.
    const char *z = getenv("NOITA_LAUNCHER_ZIP");
    if (z && *z) {  // absolute, or relative to Documents
        NSString *zp = z[0] == '/' ? @(z) : [self.docs stringByAppendingPathComponent:@(z)];
        [self installZip:[NSURL fileURLWithPath:zp]];
    }
    const char *autoplay = getenv("NOITA_LAUNCHER_AUTOPLAY");
    if (autoplay && *autoplay) {
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
          if (self.state == GameReady && !self.busy) { [t invalidate]; [self play]; }
        }];
    }
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGSize vs = self.view.bounds.size;  // landscape: the three cards side by side
    BOOL wide = vs.width > vs.height && vs.width >= 600;
    self.cards.axis = wide ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    self.cards.distribution = wide ? UIStackViewDistributionFillEqually : UIStackViewDistributionFill;
    self.cards.alignment = wide ? UIStackViewAlignmentTop : UIStackViewAlignmentFill;
}

- (void)refresh {
    self.gameDir = find_game_in(self.docs, 2);
    if (!self.gameDir) {
        self.state = GameMissing;
        self.gameStatus.text = @"No game files yet.";
    } else {
        NSString *h = sha256_file([self.gameDir stringByAppendingPathComponent:@"noita.exe"]);
        BOOL ok = NO;
        for (size_t i = 0; i < sizeof SUPPORTED_EXE / sizeof *SUPPORTED_EXE; i++)
            if ([h isEqualToString:@(SUPPORTED_EXE[i])]) ok = YES;
        self.state = ok ? GameReady : GameUnsupported;
        NSString *where = [self.gameDir substringFromIndex:MIN(self.docs.length + 1, self.gameDir.length)];
        self.gameStatus.text = ok ? [NSString stringWithFormat:@"✓ Ready (Noita > %@).", where]
                                  : [NSString stringWithFormat:@"Found %@, but its noita.exe is a different build "
                                                               @"(%@…). This app needs the Jan 25 2025 build.",
                                                               where, [h substringToIndex:MIN((NSUInteger)8, h.length)]];
        fprintf(stderr, "[launcher] game %s: noita.exe %s\n", self.gameDir.fileSystemRepresentation,
                ok ? "supported" : h.UTF8String);
    }
    self.gameStatus.textColor = self.state == GameReady ? UIColor.whiteColor : [UIColor colorWithRed:1 green:0.6 blue:0.5 alpha:1];
    self.playButton.enabled = self.state == GameReady && !self.busy;
    self.importButton.enabled = !self.busy;
}

- (void)pickZip {
    UIDocumentPickerViewController *p =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeZIP ] asCopy:NO];
    p.delegate = self;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *u = urls.firstObject;
    if (u) [self installZip:u];
}

- (void)installZip:(NSURL *)url {
    self.busy = YES;
    [self refresh];
    self.progress.hidden = self.progressLabel.hidden = NO;
    self.progress.progress = 0;
    self.progressLabel.text = @"Opening the zip…";
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *zip = url.path, *docs = self.docs;
    NSString *stage = [docs stringByAppendingPathComponent:@".noita-unzip"];
    fprintf(stderr, "[launcher] importing %s\n", zip.fileSystemRepresentation);
    NSTimer *t = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
      long long d = 0, n = 0;
      port17_install_progress(&d, &n);
      if (n > 0) {
          self.progress.progress = (float)d / n;
          self.progressLabel.text = [NSString stringWithFormat:@"Unpacking: %lld of %lld files", d, n];
      }
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSFileManager *fm = NSFileManager.defaultManager;
      [fm removeItemAtPath:stage error:nil];
      int rc = port17_unzip(zip.fileSystemRepresentation, stage.fileSystemRepresentation);
      if (scoped) [url stopAccessingSecurityScopedResource];
      NSString *found = rc == 0 ? find_game_in(stage, 3) : nil, *msg;
      if (rc != 0) {
          msg = [NSString stringWithFormat:@"Couldn't unpack that zip (error %d). Is it complete? Try copying it again.", rc];
      } else if (!found) {
          msg = @"That zip has no Noita folder in it (noita.exe and data/data.wak).";
      } else {
          // Put it in place as Documents/noita; an existing one steps aside and is deleted once the new one is in.
          NSString *dest = [docs stringByAppendingPathComponent:@"noita"], *old = [docs stringByAppendingPathComponent:@".noita-old"];
          [fm removeItemAtPath:old error:nil];
          if (file_exists(dest)) [fm moveItemAtPath:dest toPath:old error:nil];
          NSError *e = nil;
          if ([fm moveItemAtPath:found toPath:dest error:&e]) {
              // keep the player's own mods from the old copy; the old copy is only deleted if every mod made it
              NSString *o = [old stringByAppendingPathComponent:@"mods"], *n = [dest stringByAppendingPathComponent:@"mods"];
              BOOL modsOK = YES;
              if (file_exists(o)) {
                  [fm createDirectoryAtPath:n withIntermediateDirectories:YES attributes:nil error:nil];
                  for (NSString *m in [fm contentsOfDirectoryAtPath:o error:nil]) {
                      NSString *to = [n stringByAppendingPathComponent:m];
                      if (!file_exists(to) && ![fm moveItemAtPath:[o stringByAppendingPathComponent:m] toPath:to error:nil])
                          modsOK = NO;
                  }
              }
              if (modsOK) [fm removeItemAtPath:old error:nil];
              else fprintf(stderr, "[launcher] some mods could not be moved; kept Documents/.noita-old\n");
              msg = @"Installed.";
              // A zip that was copied into the app's own folder has done its job: free the 1.5 GB.
              NSString *zr = zip.stringByResolvingSymlinksInPath, *dr = docs.stringByResolvingSymlinksInPath;
              if ([zr hasPrefix:[dr stringByAppendingString:@"/"]] && [fm removeItemAtPath:zip error:nil])
                  fprintf(stderr, "[launcher] removed the imported zip from Documents\n");
          } else {
              if (file_exists(old)) [fm moveItemAtPath:old toPath:dest error:nil];
              msg = [NSString stringWithFormat:@"Couldn't move the game into place: %@", e.localizedDescription];
          }
      }
      [fm removeItemAtPath:stage error:nil];
      dispatch_async(dispatch_get_main_queue(), ^{
        [t invalidate];
        fprintf(stderr, "[launcher] import: %s\n", msg.UTF8String);
        self.busy = NO;
        self.progress.progress = 1;
        self.progressLabel.text = msg;
        self.progress.hidden = YES;
        [self refresh];
        if (self.state == GameReady)
            self.progressLabel.text = file_exists(zip) ? @"Installed. You can delete the zip from Files now to free 1.5 GB."
                                                       : @"Installed.";
      });
    });
}

- (void)play {
    if (ios_steam_card_busy(self.steamView)) {  // a Workshop download writes into mods/: let it finish first
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Workshop download running"
            message:@"Wait for it to finish (see the Steam card), then tap Play." preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        if (!self.presentedViewController) [self presentViewController:a animated:YES completion:nil];
        return;
    }
    fprintf(stderr, "[launcher] play\n");
    ios_steam_card_stop(self.steamView);
    self.done = YES;
}
@end

// Shows the launcher if needed and returns the game folder to use (NULL if the user hasn't installed one yet, which
// can't happen: the screen stays until Play). Main thread, before the game starts.
const char *ios_launcher_run(const char *docsPath, int force) {
    static char result[4096];
    // Settings > Noita > "Show setup screen at next launch" (app/Settings.bundle); one-shot.
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:@"noita-ios.showSetup"]) {
        force = 1;
        [ud setBool:NO forKey:@"noita-ios.showSetup"];
    }
    NSString *docs = @(docsPath);
    NSString *g = find_game_in(docs, 2);
    if (g && !force) {
        snprintf(result, sizeof result, "%s", g.fileSystemRepresentation);
        return result;
    }
    // Wait for the app's window scene (SDL calls SDL_main as the app finishes launching).
    UIWindowScene *scene = nil;
    for (int i = 0; i < 200 && !scene; i++) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
            if ([s isKindOfClass:UIWindowScene.class]) scene = (UIWindowScene *)s;
        if (!scene) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
    NoitaLauncher *vc = [NoitaLauncher new];
    vc.docs = docs;
    UIWindow *w = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.rootViewController = vc;
    [w makeKeyAndVisible];
    fprintf(stderr, "[launcher] shown (%s)\n", g ? "asked for" : "no game files");
    while (!vc.done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    w.hidden = YES;
    snprintf(result, sizeof result, "%s", vc.gameDir.fileSystemRepresentation);
    return result;
}
