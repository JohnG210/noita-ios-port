// On-screen controls for noita-ios: Apple's GCVirtualController, which SDL's MFi backend sees as an ordinary
// gamepad, so Noita runs in its own controller mode (left stick move, right stick aim, triggers/buttons as on a
// pad). Physical controllers go through the same path; the
// virtual one hides while a physical one is connected.
// Visibility: hidden automatically while the game is in a menu (no world frames, reported by the noita_ios mod via
// ios_controls_set_menu), so taps reach menu buttons it would cover. A two-finger tap flips the current state;
// the flip resets at the next menu/world change. Three-finger tap = Escape (pause menu / back), four-finger
// tap = Tab (inventory): GCVirtualController can't draw Menu/Options buttons.
// NOITA_VIRTUAL_PAD=0 disables it; NOITA_VIRTUAL_PAD=force shows it even with a physical controller (testing: the
// Simulator forwards the Mac's gamepad).
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// NOITA_TOUCH=apple uses Apple's GCVirtualController (below); the default is the app's own controls
// (touch_overlay.m: labelled buttons, fire modes), which act as an SDL virtual game controller.
void touch_overlay_create(UIWindow *win);
void touch_overlay_set_visible(BOOL v);
void touch_overlay_attach(BOOL on);
static BOOL custom = YES, customCreated;
static GCVirtualController *pad;
static __weak GCController *padController;  // the virtual pad's own GCController (once known)
static BOOL connecting, connected, autoHidden, manualFlip, forceShow;

// The virtual pad appears in GCController.controllers like any other controller, and its connect notification
// can arrive before connectWithReplyHandler's reply sets pad.controller. It must never count as "physical".
static BOOL is_pad(GCController *c) { return c == padController || (pad != nil && c == pad.controller); }

static void log_controllers(const char *why) {
    for (GCController *c in GCController.controllers)
        fprintf(stderr, "[ios] controller (%s): %s / %s%s\n", why, c.vendorName.UTF8String ?: "?",
                c.productCategory.UTF8String ?: "?", is_pad(c) ? " [on-screen pad]" : "");
}

static BOOL physical_controller_present(void) {
    if (forceShow) return NO;
    for (GCController *c in GCController.controllers)
        if (!is_pad(c)) return YES;
    return NO;
}

static void update_pad(void) {
    if (custom) {
        if (!customCreated) return;
        BOOL physical = physical_controller_present();
        touch_overlay_attach(!physical);
        touch_overlay_set_visible(!physical && autoHidden == manualFlip);
        if (physical) log_controllers("physical present, touch controls hidden");
        return;
    }
    if (pad == nil || connecting) return;
    if (autoHidden != manualFlip) {  // hidden: in a menu (unless flipped), or flipped in the world
        if (connected) [pad disconnect];
        connected = NO;
        return;
    }
    if (physical_controller_present()) {
        if (connected) [pad disconnect];
        connected = NO;
        log_controllers("physical present, on-screen pad hidden");
        return;
    }
    if (connected) return;
    connecting = YES;
    [pad connectWithReplyHandler:^(NSError *e) {
      connecting = NO;
      if (e) {
          fprintf(stderr, "[ios] on-screen pad failed: %s\n", e.localizedDescription.UTF8String);
          return;
      }
      connected = YES;
      if (pad.controller) padController = pad.controller;
      fprintf(stderr, "[ios] on-screen pad connected\n");
      update_pad();  // the visibility may have changed while connecting
    }];
}

extern void ios_key(int scancode, int down);  // glue/ios_main.c
static void press_key(int sc) {  // down now, up 100 ms later (the game samples keys once a frame)
    ios_key(sc, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(),
                   ^{ ios_key(sc, 0); });
}

@interface PadToggle : NSObject
@end
@implementation PadToggle
- (void)toggle:(UITapGestureRecognizer *)g {
    manualFlip = !manualFlip;
    fprintf(stderr, "[ios] on-screen pad %s by two-finger tap\n", autoHidden != manualFlip ? "hidden" : "shown");
    update_pad();
}
- (void)escape:(UITapGestureRecognizer *)g {
    fprintf(stderr, "[ios] three-finger tap: Escape\n");
    press_key(41);  // SDL_SCANCODE_ESCAPE
}
- (void)inventory:(UITapGestureRecognizer *)g {
    fprintf(stderr, "[ios] four-finger tap: Tab\n");
    press_key(43);  // SDL_SCANCODE_TAB
}
@end

void ios_controls_toggle(void) {  // the same toggle, for the NOITA_PAD_SCRIPT test hook ("t:p0=0")
    dispatch_async(dispatch_get_main_queue(), ^{ [[PadToggle new] toggle:nil]; });
}

// From the render thread when the game enters (1) or leaves (0) its menus.
void ios_controls_set_menu(int in_menu) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (autoHidden == (in_menu != 0)) return;
      autoHidden = in_menu != 0;
      manualFlip = NO;
      fprintf(stderr, "[ios] %s: on-screen pad %s\n", in_menu ? "menu" : "in world", in_menu ? "hidden" : "shown");
      update_pad();
    });
}

void touch_overlay_set_inventory(BOOL inv);
void touch_overlay_set_target(int seen, CGFloat dx, CGFloat dy);
void ios_controls_set_target(int seen, int dx, int dy) {  // every frame from the render loop (SDL's main thread)
    if (NSThread.isMainThread) touch_overlay_set_target(seen, dx, dy);
    else dispatch_async(dispatch_get_main_queue(), ^{ touch_overlay_set_target(seen, dx, dy); });
}
void ios_controls_set_inventory(int open) {  // render thread
    dispatch_async(dispatch_get_main_queue(), ^{ touch_overlay_set_inventory(open != 0); });
}

// Landscape aspect ratio (long side / short side) of the screen the app's scene is on, in pixels.
double ios_screen_aspect(void) {
    __block double a = 0;
    void (^f)(void) = ^{
      UIScreen *s = nil;
      for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
          if ([sc isKindOfClass:UIWindowScene.class]) { s = ((UIWindowScene *)sc).screen; break; }
      const char *src = "scene";
      if (!s) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
          s = UIScreen.mainScreen;
#pragma clang diagnostic pop
          src = "main screen";
      }
      CGSize n = s.nativeBounds.size;
      double w = MAX(n.width, n.height), h = MIN(n.width, n.height);
      a = h > 0 ? w / h : 0;
      fprintf(stderr, "[ios] screen (%s): %.0fx%.0f px, aspect %.3f\n", src, w, h, a);
    };
    if (NSThread.isMainThread) f();
    else dispatch_sync(dispatch_get_main_queue(), f);
    return a;
}

void ios_controls_start(void) {
    const char *env = getenv("NOITA_VIRTUAL_PAD");
    if (env && !strcmp(env, "0")) return;
    forceShow = env && !strcmp(env, "force");
    const char *t = getenv("NOITA_TOUCH");
    custom = !(t && !strcmp(t, "apple"));
    // Called from SDL_CreateWindow on the main thread. The overlay needs a foreground-active scene with a key
    // window, which exists only once SDL's window is up: create it a moment later (SDL pumps the main queue).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (pad != nil) return;
      for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
          fprintf(stderr, "[ios] scene state %ld (0 = foreground active)\n", (long)sc.activationState);
      log_controllers("before on-screen pad");
      UIWindow *keyWin = nil;
      for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
          if ([sc isKindOfClass:UIWindowScene.class])
              for (UIWindow *w in ((UIWindowScene *)sc).windows)
                  if (w.isKeyWindow) keyWin = w;
      if (custom && keyWin) {
          touch_overlay_create(keyWin);
          customCreated = YES;
          for (NSNotificationName n in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification])
              [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil queue:NSOperationQueue.mainQueue
                                                            usingBlock:^(NSNotification *note) { update_pad(); }];
          update_pad();
      } else {
      custom = NO;
      GCVirtualControllerConfiguration *cfg = [GCVirtualControllerConfiguration new];
      cfg.elements = [NSSet setWithArray:@[
          GCInputLeftThumbstick, GCInputRightThumbstick, GCInputButtonA, GCInputButtonB, GCInputButtonX,
          GCInputButtonY, GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger, GCInputRightTrigger
      ]];  // GCInputButtonMenu/Options make GCVirtualController throw at init (iOS 27.2): pause/inventory are gestures
      pad = [[GCVirtualController alloc] initWithConfiguration:cfg];
      for (NSNotificationName n in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification])
          [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil queue:NSOperationQueue.mainQueue
                                                        usingBlock:^(NSNotification *note) {
                                                          GCController *c = note.object;
                                                          if (connecting && padController == nil &&
                                                              [n isEqualToString:GCControllerDidConnectNotification])
                                                              padController = c;  // appeared while connecting: the pad
                                                          if (!is_pad(c)) update_pad();
                                                        }];
      update_pad();
      }
      // Two-finger tap anywhere flips the pad. Doesn't cancel touches, so SDL still sees them.
      UIWindow *win = nil;
      for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
          if ([sc isKindOfClass:UIWindowScene.class])
              for (UIWindow *w in ((UIWindowScene *)sc).windows)
                  if (w.isKeyWindow) win = w;
      if (win) {
          static id target;
          target = [PadToggle new];
          UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(toggle:)];
          tap.numberOfTouchesRequired = 2;
          tap.cancelsTouchesInView = NO;
          UITapGestureRecognizer *esc = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(escape:)];
          esc.numberOfTouchesRequired = 3;
          esc.cancelsTouchesInView = NO;
          UITapGestureRecognizer *inv = [[UITapGestureRecognizer alloc] initWithTarget:target action:@selector(inventory:)];
          inv.numberOfTouchesRequired = 4;
          inv.cancelsTouchesInView = NO;
          // Never hold back touch-ends from SDL or the on-screen pad while a gesture is being decided.
          tap.delaysTouchesEnded = esc.delaysTouchesEnded = inv.delaysTouchesEnded = NO;
          [tap requireGestureRecognizerToFail:esc];  // a 3-finger tap mustn't also count as 2
          [esc requireGestureRecognizerToFail:inv];
          [win addGestureRecognizer:tap];
          [win addGestureRecognizer:esc];
          [win addGestureRecognizer:inv];
          fprintf(stderr, "[ios] gestures: 2 fingers pad, 3 Escape, 4 Tab\n");
      }
    });
}


// Audio session for FMOD (FMOD 2.x on iOS leaves AVAudioSession to the app): Ambient mixes with other audio and
// follows the mute switch, as games usually do. Re-activated after an interruption (call, Siri) ends.
#import <AVFoundation/AVFoundation.h>
void ios_audio_session(void) {
    AVAudioSession *s = AVAudioSession.sharedInstance;
    NSError *e = nil;
    if (![s setCategory:AVAudioSessionCategoryAmbient error:&e] || ![s setActive:YES error:&e])
        fprintf(stderr, "[ios] audio session: %s\n", e.localizedDescription.UTF8String);
    else
        fprintf(stderr, "[ios] audio session: ambient, %.0f Hz\n", s.sampleRate);
    [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification object:s
                                                       queue:NSOperationQueue.mainQueue
                                                  usingBlock:^(NSNotification *n) {
      NSUInteger t = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
      fprintf(stderr, "[ios] audio interruption %s\n", t == AVAudioSessionInterruptionTypeBegan ? "began" : "ended");
      if (t == AVAudioSessionInterruptionTypeEnded) [AVAudioSession.sharedInstance setActive:YES error:nil];
    }];
}
