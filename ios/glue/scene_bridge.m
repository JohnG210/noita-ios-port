// UIScene lifecycle bridge for SDL2 (noita-ios). Ported from the Balatro Overhaul iOS port (overhaul_ios.mm).
//
// Apps built with the iOS 27 SDK must use the UIScene lifecycle or UIKit kills them at launch
// (_UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption). SDL 2.32 only knows the app-delegate
// lifecycle: it creates UIWindows with -initWithFrame: and listens for applicationWillResignActive: etc. This:
//  - declares one window scene (Info.plist UIApplicationSceneManifest names NoitaSceneDelegate),
//  - attaches every UIWindow to that scene (windows made before the scene connects are attached when it does),
//  - forwards scene foreground/background events to SDL's app delegate (SDL pauses GL/audio on them),
//  - keeps SDL's view and drawable in step with the scene size (rotation, iPhone Duo fold/unfold).
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <SDL.h>
#include <SDL_syswm.h>
#include <stdio.h>

int SDL_SendWindowEvent(SDL_Window *window, Uint8 windowevent, int data1, int data2);  // SDL internal

static NSHashTable *earlyWindows = nil;
static __weak UIWindowScene *theScene = nil;
static IMP origWindowInit = NULL, origMakeKey = NULL;

static void attachWindow(UIWindow *w, UIWindowScene *scene) {
    if (w.windowScene != scene) w.windowScene = scene;
    w.frame = scene.coordinateSpace.bounds;
}

static id windowInitWithFrame(id self, SEL cmd, CGRect frame) {
    id w = ((id(*)(id, SEL, CGRect))origWindowInit)(self, cmd, frame);
    if (w == nil || ![w isKindOfClass:[UIWindow class]]) return w;
    UIWindowScene *scene = theScene;
    if (scene != nil) {
        attachWindow((UIWindow *)w, scene);
    } else {
        if (earlyWindows == nil) earlyWindows = [NSHashTable weakObjectsHashTable];
        [earlyWindows addObject:w];
    }
    return w;
}

// The scene picks its orientation at connect time (from the launch window); SDL's game window arrives later
// with its own landscape mask, so ask iOS to re-read it.
static void refreshOrientation(UIWindow *w) {
    UIViewController *vc = w.rootViewController;
    UIWindowScene *scene = w.windowScene;
    if (vc == nil || scene == nil) return;
    [vc setNeedsUpdateOfSupportedInterfaceOrientations];
    UIWindowSceneGeometryPreferencesIOS *prefs =
        [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:vc.supportedInterfaceOrientations];
    [scene requestGeometryUpdateWithPreferences:prefs errorHandler:nil];
}

static void windowMakeKeyAndVisible(id self, SEL cmd) {
    ((void (*)(id, SEL))origMakeKey)(self, cmd);
    UIWindow *w = (UIWindow *)self;
    dispatch_async(dispatch_get_main_queue(), ^{ refreshOrientation(w); });
}

static void hook(Class cls, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    *orig = method_getImplementation(m);
    // UIWindow may inherit the method from UIView: add an override on UIWindow rather than replacing UIView's.
    if (!class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) method_setImplementation(m, imp);
}

__attribute__((constructor)) static void installWindowHooks(void) {
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    if ([[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIApplicationSceneManifest"] == nil) return;
    hook([UIWindow class], @selector(initWithFrame:), (IMP)windowInitWithFrame, &origWindowInit);
    hook([UIWindow class], @selector(makeKeyAndVisible), (IMP)windowMakeKeyAndVisible, &origMakeKey);
}

// After rotation/fold, UIKit can leave SDL's root view at the old size; make it fill its window again and
// tell SDL (and so the game) the real size.
static void syncSDLSize(void) {
    SDL_Window *sw = SDL_GL_GetCurrentWindow();
    if (sw == NULL) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(sw, &info) || info.info.uikit.window == nil) return;
    UIView *v = info.info.uikit.window.rootViewController.view;
    UIWindow *win = v.window;
    BOOL reframed = NO;
    if (win != nil && !CGSizeEqualToSize(v.bounds.size, win.bounds.size)) {
        reframed = YES;
        v.bounds = CGRectMake(0, 0, win.bounds.size.width, win.bounds.size.height);  // bounds/center: frame is
        v.center = CGPointMake(CGRectGetMidX(win.bounds), CGRectGetMidY(win.bounds));  // undefined under a transform
    }
    CGSize s = v.bounds.size;
    int w = 0, h = 0;
    SDL_GetWindowSize(sw, &w, &h);
    if (!reframed && abs(w - (int)s.width) <= 1 && abs(h - (int)s.height) <= 1) return;
    [v setNeedsLayout];
    [v layoutIfNeeded];
    SDL_SendWindowEvent(sw, SDL_WINDOWEVENT_RESIZED, (int)s.width, (int)s.height);
    SDL_SendWindowEvent(sw, SDL_WINDOWEVENT_SIZE_CHANGED, (int)s.width, (int)s.height);
}

@interface NoitaSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(strong, nonatomic) UIWindow *window;
@end

@implementation NoitaSceneDelegate

- (void)forward:(SEL)sel {
    UIApplication *app = [UIApplication sharedApplication];
    id<UIApplicationDelegate> d = app.delegate;
    if ([d respondsToSelector:sel]) ((void (*)(id, SEL, id))objc_msgSend)(d, sel, app);
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *ws = (UIWindowScene *)scene;
    theScene = ws;
    UIWindow *key = nil;
    for (UIWindow *w in earlyWindows.allObjects) {
        attachWindow(w, ws);
        if (!w.hidden && (key == nil || [NSStringFromClass([w class]) hasPrefix:@"SDL"])) key = w;
    }
    earlyWindows = nil;
    if (key != nil) [key makeKeyAndVisible];
    self.window = key;
}

- (void)windowScene:(UIWindowScene *)ws didUpdateCoordinateSpace:(id<UICoordinateSpace>)prev
    interfaceOrientation:(UIInterfaceOrientation)o traitCollection:(UITraitCollection *)t {
    // Mid-animation windows carry a rotation transform; fix SDL's view once it settles.
    for (int i = 0; i < 3; i++) {
        double delay = (double[]){0.05, 0.35, 0.8}[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(),
                       ^{ syncSDLSize(); });
    }
}

// Lifecycle lines go to the log (Documents/mina4mac.log) so a device run shows whether the scene became active.
- (void)sceneWillResignActive:(UIScene *)scene { fprintf(stderr, "[ios] scene will resign active\n"); [self forward:@selector(applicationWillResignActive:)]; }
- (void)sceneDidEnterBackground:(UIScene *)scene { fprintf(stderr, "[ios] scene entered background\n"); [self forward:@selector(applicationDidEnterBackground:)]; }
- (void)sceneWillEnterForeground:(UIScene *)scene { fprintf(stderr, "[ios] scene will enter foreground\n"); [self forward:@selector(applicationWillEnterForeground:)]; }
- (void)sceneDidBecomeActive:(UIScene *)scene { fprintf(stderr, "[ios] scene became active\n"); [self forward:@selector(applicationDidBecomeActive:)]; }

@end

// For ios_main.c's focus check (main thread: SDL runs the game on it).
int ios_app_active(void) {
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if (sc.activationState == UISceneActivationStateForegroundActive) return 1;
    return 0;
}

// Launched on the Duo's cover screen, SDL's window can stay portrait (1398x2034 px) although the scene is
// landscape-only: the game picture then lands in the middle of a portrait view and its bottom (the floor) is cut
// off on screen. Called from present() while the drawable is portrait: ask iOS to re-apply the landscape mask and
// resync SDL's view a moment later. Main thread (SDL renders on it).
void ios_fix_orientation(void) {
    SDL_Window *sw = SDL_GL_GetCurrentWindow();
    if (sw == NULL) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(sw, &info) || info.info.uikit.window == nil) return;
    UIWindow *win = info.info.uikit.window;
    fprintf(stderr, "[ios] portrait drawable: window %.0fx%.0f pt, scene orientation %ld: re-requesting landscape\n",
            win.bounds.size.width, win.bounds.size.height, (long)win.windowScene.interfaceOrientation);
    refreshOrientation(win);
    for (int i = 0; i < 3; i++) {
        double delay = (double[]){0.1, 0.4, 1.0}[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(),
                       ^{ syncSDLSize(); });
    }
}
