// noita-ios custom touch controls: drawn by the app (UIKit layers, SF Symbols), fed to the game as an SDL virtual
// game controller, so Noita runs in its own controller mode with its standard pad bindings:
//   left stick = move (pushed up past half way also levitates: LT; down past 3/4 = down/eat),
//   right stick = aim, and the wand (RT) fires by the fire mode:
//     RING  fire while the aim stick is pushed past its inner ring (default)
//     AIM   fire whenever the aim stick is held in any direction
//     SEEK  RING when you aim yourself (fires past the ring); with your thumb off the aim stick it aims at the
//           nearest enemy the noita_ios mod sees on screen with a clear line from the player (no walls) and fires
//     AUTO  fire continuously in the world, aiming where the aim stick last pointed (digging, beams)
//   buttons: Kick (B), Throw (Y), Interact (A), Inventory (Back), Levitate (LT), previous/next item (LB/RB),
//   Pause (Start), and the fire-mode button. While the inventory is open only Inventory stays (it closes it).
// Touches not on a control fall through to SDL's view: the game's mouse (menus, inventory drag, pointing).
// Noita switches between mouse and controller mode by the last input; after mouse input the first stick touch sends
// a short Guide press (unbound in Noita) so the stick works at once.
// Test hook: NOITA_TOUCH_SCRIPT="t:<control>=<x>,<y>;t:<control>=up;..." (t = seconds after the overlay appears in
// the world; x,y = offset from the control's centre in units of its radius) drives the same handlers as fingers.
#import <UIKit/UIKit.h>
#include <SDL.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { K_MOVE, K_AIM, K_BUTTON, K_FIREMODE };
enum { FIRE_RING, FIRE_AIM, FIRE_SEEK, FIRE_AUTO, FIRE_MODES };
static const char *fire_names[] = {"RING", "AIM", "SEEK", "AUTO"};

typedef struct {
    const char *id;
    int kind;
    int button;  // SDL_CONTROLLER_BUTTON_*, or -1
    int axis;    // trigger axis it holds (levitate), or -1
    const char *symbol, *label;
    CGFloat ax, ay, size;  // centre in points from the left/top (positive) or right/bottom (negative) edge,
                           // or a fraction of the view when |value| <= 1; diameter in points
    BOOL inventory;        // stays while the inventory is open
} Ctl;

#define NCTL 11
// Compact layout: each cluster hugs its stick in the bottom corners (checked for overlaps on the Duo's inner and
// cover screens and a 874x402 pt phone).
static Ctl ctls[NCTL] = {
    {"move", K_MOVE, -1, -1, NULL, NULL, 88, -92, 120, NO},
    {"aim", K_AIM, -1, -1, "scope", NULL, -88, -92, 120, NO},
    {"kick", K_BUTTON, SDL_CONTROLLER_BUTTON_B, -1, "shoeprints.fill", "Kick", -190, -56, 48, NO},
    {"throw", K_BUTTON, SDL_CONTROLLER_BUTTON_Y, -1, "arrow.up.forward", "Throw", -186, -126, 48, NO},
    {"interact", K_BUTTON, SDL_CONTROLLER_BUTTON_A, -1, "hand.point.up.left.fill", "Use", -146, -184, 48, NO},
    {"inventory", K_BUTTON, SDL_CONTROLLER_BUTTON_BACK, -1, "bag.fill", "Items", -84, -206, 48, YES},
    {"levitate", K_BUTTON, -1, SDL_CONTROLLER_AXIS_TRIGGERLEFT, "wind", "Fly", 190, -56, 52, NO},
    {"prev", K_BUTTON, SDL_CONTROLLER_BUTTON_LEFTSHOULDER, -1, "chevron.left", NULL, 58, -206, 40, NO},
    {"next", K_BUTTON, SDL_CONTROLLER_BUTTON_RIGHTSHOULDER, -1, "chevron.right", NULL, 116, -206, 40, NO},
    {"pause", K_BUTTON, SDL_CONTROLLER_BUTTON_START, -1, "pause.fill", NULL, 0.62, 30, 38, NO},
    {"firemode", K_FIREMODE, -1, -1, "flame.fill", "RING", -26, -178, 44, NO},
};

static const CGFloat MOVE_WALK = 0.25, MOVE_FLY = 0.5, MOVE_DOWN = 0.75;  // of the stick's radius
static const CGFloat AIM_DEAD = 0.15, AIM_RING = 0.55, AIM_LEAST = 0.6;   // game's stick threshold is 0.5
static const double MIN_PRESS = 0.1;                                       // the game samples once a frame

static SDL_Joystick *js;
static int jsDevice = -1;
static int fireMode;
static BOOL shown, inInventory, mouseSincePad = YES;
static BOOL stickFly, buttonFly, firing, aimHeld;
static int targetSeen;               // SEEK: the noita_ios mod sees an enemy in line of sight, on screen
static CGFloat targetX, targetY;     // its direction from the player (world units, y down)
static CGFloat lastAimX, lastAimY;
static double pressedAt[NCTL];
static int pressCount[NCTL];

static double now_s(void) { return CACurrentMediaTime(); }

static void set_axis(int a, CGFloat v) {  // v in [-1, 1]
    if (js && SDL_JoystickSetVirtualAxis(js, a, (Sint16)lround(fmax(-1, fmin(1, v)) * 32767)) < 0)
        fprintf(stderr, "[ios] touch: axis %d: %s\n", a, SDL_GetError());
}
static void set_trigger(int a, BOOL on) {
    if (js) SDL_JoystickSetVirtualAxis(js, a, on ? 32767 : -32768);  // the trigger mapping is -32768 at rest
}
static void set_button(int b, BOOL on) {
    if (js) SDL_JoystickSetVirtualButton(js, b, on ? 1 : 0);
}
static void log_aim(const char *what, CGFloat m) {
    static double lastAt = -10;
    double t = now_s();
    if (t - lastAt < 0.5) return;
    lastAt = t;
    fprintf(stderr, "[ios] aim %s: m=%.2f fired=%d seek=%d\n", what, m, firing, fireMode == FIRE_SEEK);
}
static void wake(void) {  // after mouse input: a Guide press puts the game back into controller mode
    if (!mouseSincePad || !js) return;
    mouseSincePad = NO;
    set_button(SDL_CONTROLLER_BUTTON_GUIDE, YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MIN_PRESS * NSEC_PER_SEC)), dispatch_get_main_queue(),
                   ^{ set_button(SDL_CONTROLLER_BUTTON_GUIDE, NO); });
}
void touch_overlay_mouse_used(void) { mouseSincePad = YES; }  // from the SDL event filter (touch -> mouse)

static void update_fly(void) { set_trigger(SDL_CONTROLLER_AXIS_TRIGGERLEFT, stickFly || buttonFly); }
static void update_fire(void) {
    BOOL f = shown && !inInventory &&
             (fireMode == FIRE_AUTO || firing || (fireMode == FIRE_SEEK && targetSeen && !aimHeld));
    set_trigger(SDL_CONTROLLER_AXIS_TRIGGERRIGHT, f);
}

static void seek_aim(void) {  // aim at the target the mod reported (full deflection: exact direction)
    CGFloat m = hypot(targetX, targetY);
    if (m < 1) return;
    set_axis(SDL_CONTROLLER_AXIS_RIGHTX, targetX / m);
    set_axis(SDL_CONTROLLER_AXIS_RIGHTY, targetY / m);
}

@interface NIOverlay : UIView
@property(nonatomic, strong) NSMutableArray<CALayer *> *bases, *knobs;
@property(nonatomic, strong) NSMapTable<UITouch *, NSNumber *> *owner;
@property(nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@end

static NIOverlay *overlay;

static UIColor *ink(void) { return [UIColor colorWithRed:0.07 green:0.06 blue:0.13 alpha:0.55]; }
static UIColor *rim(void) { return [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:0.85]; }
static UIColor *lit(void) { return [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:0.85]; }
static UIColor *autoLit(void) { return [UIColor colorWithRed:1.0 green:0.55 blue:0.25 alpha:0.9]; }

@implementation NIOverlay

- (instancetype)initWithFrame:(CGRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _owner = [NSMapTable weakToStrongObjectsMapTable];
    _bases = [NSMutableArray new];
    _knobs = [NSMutableArray new];
    _haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    for (int i = 0; i < NCTL; i++) {
        Ctl *c = &ctls[i];
        CALayer *base = [CALayer layer];
        base.backgroundColor = ink().CGColor;
        base.borderColor = rim().CGColor;
        base.borderWidth = c->kind == K_MOVE || c->kind == K_AIM ? 2 : 1.5;
        [self.layer addSublayer:base];
        [_bases addObject:base];
        CALayer *knob = [CALayer layer];
        if (c->kind == K_MOVE || c->kind == K_AIM) {
            knob.backgroundColor = [rim() colorWithAlphaComponent:0.45].CGColor;
            knob.borderColor = rim().CGColor;
            knob.borderWidth = 1.5;
            if (c->kind == K_AIM) {  // the fire ring
                CAShapeLayer *ring = [CAShapeLayer layer];
                ring.fillColor = UIColor.clearColor.CGColor;
                ring.strokeColor = [rim() colorWithAlphaComponent:0.5].CGColor;
                ring.lineDashPattern = @[ @4, @4 ];
                ring.lineWidth = 1.5;
                ring.name = @"ring";
                [base addSublayer:ring];
            }
        }
        [base addSublayer:knob];
        [_knobs addObject:knob];
        if (c->symbol) {
            UIImageSymbolConfiguration *cfg =
                [UIImageSymbolConfiguration configurationWithPointSize:c->size * (c->kind == K_AIM ? 0.16 : 0.34)
                                                                weight:UIImageSymbolWeightSemibold];
            UIImage *img = [[UIImage systemImageNamed:@(c->symbol) withConfiguration:cfg]
                imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
            if (img) {
                UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:img.size];
                UIImage *flat = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                  [img drawAtPoint:CGPointZero];
                }];
                CALayer *icon = [CALayer layer];
                icon.contents = (id)flat.CGImage;
                icon.contentsGravity = kCAGravityResizeAspect;
                icon.bounds = (CGRect){CGPointZero, img.size};
                icon.name = @"icon";
                icon.opacity = 0.9;
                [base addSublayer:icon];
            }
        }
        if (c->label) {
            CATextLayer *t = [CATextLayer layer];
            t.string = @(c->label);
            t.fontSize = 9;
            t.font = (__bridge CFTypeRef)[UIFont systemFontOfSize:9 weight:UIFontWeightBold];
            t.foregroundColor = UIColor.whiteColor.CGColor;
            t.alignmentMode = kCAAlignmentCenter;
            t.contentsScale = UIScreen.mainScreen.scale;
            t.name = @"label";
            [base addSublayer:t];
        }
    }
    return self;
}

- (CGPoint)centerOf:(int)i {
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, x = ctls[i].ax, y = ctls[i].ay;
    return CGPointMake(fabs(x) <= 1 ? x * W : (x > 0 ? x : W + x), fabs(y) <= 1 ? y * H : (y > 0 ? y : H + y));
}

- (BOOL)active:(int)i {
    return shown && (!inInventory || ctls[i].inventory);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < NCTL; i++) {
        Ctl *c = &ctls[i];
        CALayer *b = _bases[i];
        CGFloat s = c->size;
        b.bounds = CGRectMake(0, 0, s, s);
        b.cornerRadius = s / 2;
        b.position = [self centerOf:i];
        b.hidden = ![self active:i];
        CALayer *k = _knobs[i];
        BOOL stick = c->kind == K_MOVE || c->kind == K_AIM;
        k.bounds = stick ? CGRectMake(0, 0, s * 0.42, s * 0.42) : CGRectZero;
        k.cornerRadius = s * 0.21;
        if (!_owner.count || ![self touchFor:i]) k.position = CGPointMake(s / 2, s / 2);
        for (CALayer *sub in b.sublayers) {
            if ([sub.name isEqualToString:@"ring"]) {
                CGFloat r = s / 2 * AIM_RING;
                ((CAShapeLayer *)sub).path = CGPathCreateWithEllipseInRect(CGRectMake(s / 2 - r, s / 2 - r, 2 * r, 2 * r), NULL);
                sub.frame = b.bounds;
                sub.hidden = fireMode != FIRE_RING && fireMode != FIRE_SEEK;
                ((CAShapeLayer *)sub).strokeColor = [rim() colorWithAlphaComponent:fireMode == FIRE_SEEK ? 0.8 : 0.5].CGColor;
                ((CAShapeLayer *)sub).lineWidth = fireMode == FIRE_SEEK ? 2 : 1.5;
            } else if ([sub.name isEqualToString:@"icon"]) {
                sub.position = CGPointMake(s / 2, c->label ? s / 2 - 5 : s / 2);
            } else if ([sub.name isEqualToString:@"label"]) {
                sub.frame = CGRectMake(0, s / 2 + s * 0.17 - 2, s, 12);
            }
        }
    }
    [self refreshFireMode];
    [CATransaction commit];
}

- (void)refreshFireMode {
    for (int i = 0; i < NCTL; i++) {
        if (ctls[i].kind != K_FIREMODE) continue;
        CALayer *b = _bases[i];
        b.backgroundColor = (fireMode == FIRE_AUTO   ? [autoLit() colorWithAlphaComponent:0.75]
                             : fireMode == FIRE_SEEK ? [lit() colorWithAlphaComponent:targetSeen ? 0.8 : 0.4]
                                                     : ink()).CGColor;
        for (CALayer *sub in b.sublayers)
            if ([sub.name isEqualToString:@"label"]) ((CATextLayer *)sub).string = @(fire_names[fireMode]);
    }
}

- (UITouch *)touchFor:(int)i {
    for (UITouch *t in _owner)
        if ([[_owner objectForKey:t] intValue] == i) return t;
    return nil;
}

- (int)controlAt:(CGPoint)p {
    int best = -1;
    CGFloat bestD = 1e9;
    for (int i = 0; i < NCTL; i++) {
        if (![self active:i]) continue;
        CGPoint c = [self centerOf:i];
        CGFloat d = hypot(p.x - c.x, p.y - c.y), r = ctls[i].size / 2 * 1.15;  // a touch just outside still counts
        if (d <= r && d < bestD) best = i, bestD = d;
    }
    return best;
}

- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    return shown && [self controlAt:p] >= 0 ? self : nil;  // everything else goes on to SDL (the game's mouse)
}

- (void)highlight:(int)i on:(BOOL)on {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bases[i].backgroundColor = (on ? lit() : ink()).CGColor;
    [CATransaction commit];
    if (ctls[i].kind == K_FIREMODE) [self refreshFireMode];
}

// Stick position (dx, dy in units of its radius, y down), from a finger or the test hook.
- (void)stick:(int)i dx:(CGFloat)dx dy:(CGFloat)dy {
    CGFloat m = hypot(dx, dy);
    if (m > 1) dx /= m, dy /= m, m = 1;
    CGFloat s = ctls[i].size;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _knobs[i].position = CGPointMake(s / 2 + dx * s * 0.36, s / 2 + dy * s * 0.36);
    [CATransaction commit];
    if (ctls[i].kind == K_MOVE) {
        set_axis(SDL_CONTROLLER_AXIS_LEFTX, fabs(dx) < MOVE_WALK ? 0 : (dx > 0 ? 1 : -1));  // the game walks past 0.5
        set_axis(SDL_CONTROLLER_AXIS_LEFTY, dy > 0 && dy < MOVE_DOWN ? 0 : dy);  // down also eats: only when meant
        stickFly = dy < -MOVE_FLY;
        update_fly();
        return;
    }
    aimHeld = m >= AIM_DEAD;
    if (m >= AIM_DEAD) {
        CGFloat v = AIM_LEAST + (1 - AIM_LEAST) * m;  // past the game's threshold however little it's pushed
        lastAimX = dx / m * v, lastAimY = dy / m * v;
        set_axis(SDL_CONTROLLER_AXIS_RIGHTX, lastAimX);
        set_axis(SDL_CONTROLLER_AXIS_RIGHTY, lastAimY);
        firing = fireMode == FIRE_AIM || fireMode == FIRE_AUTO ||
                 ((fireMode == FIRE_RING || fireMode == FIRE_SEEK) && m >= AIM_RING);
        log_aim("held", m);
    } else if (fireMode == FIRE_SEEK && targetSeen) {
        seek_aim();  // let go: aim back at the target
        firing = NO;
        log_aim("seek", m);
    } else if (fireMode == FIRE_AUTO && (lastAimX || lastAimY)) {
        set_axis(SDL_CONTROLLER_AXIS_RIGHTX, lastAimX);  // keep aiming where it last pointed
        set_axis(SDL_CONTROLLER_AXIS_RIGHTY, lastAimY);
        firing = NO;
    } else {
        set_axis(SDL_CONTROLLER_AXIS_RIGHTX, 0);
        set_axis(SDL_CONTROLLER_AXIS_RIGHTY, 0);
        firing = NO;
    }
    update_fire();
}

- (void)down:(int)i at:(CGPoint)p {
    Ctl *c = &ctls[i];
    if (c->kind == K_MOVE || c->kind == K_AIM) {
        wake();
        CGPoint ctr = [self centerOf:i];
        [self stick:i dx:(p.x - ctr.x) / (c->size / 2) dy:(p.y - ctr.y) / (c->size / 2)];
        return;
    }
    [_haptic impactOccurred];
    [self highlight:i on:YES];
    if (c->kind == K_FIREMODE) {
        fireMode = (fireMode + 1) % FIRE_MODES;
        [[NSUserDefaults standardUserDefaults] setInteger:fireMode forKey:@"noita-ios.firemode"];
        fprintf(stderr, "[ios] touch: fire mode %s\n", fire_names[fireMode]);
        if (!aimHeld) {  // don't keep aiming where SEEK (or AUTO) last pointed
            set_axis(SDL_CONTROLLER_AXIS_RIGHTX, 0);
            set_axis(SDL_CONTROLLER_AXIS_RIGHTY, 0);
            lastAimX = lastAimY = 0;
        }
        if (fireMode == FIRE_SEEK && targetSeen && !aimHeld) seek_aim();
        [self setNeedsLayout];
        firing = NO;
        update_fire();
        return;
    }
    if (c->button != SDL_CONTROLLER_BUTTON_START && c->button != SDL_CONTROLLER_BUTTON_BACK) wake();
    pressedAt[i] = now_s();
    pressCount[i]++;
    if (c->axis == SDL_CONTROLLER_AXIS_TRIGGERLEFT) {
        buttonFly = YES;
        update_fly();
    } else if (c->button >= 0) {
        set_button(c->button, YES);
    }
    fprintf(stderr, "[ios] touch: %s down\n", c->id);
}

- (void)up:(int)i {
    Ctl *c = &ctls[i];
    if (c->kind == K_MOVE || c->kind == K_AIM) {
        [self stick:i dx:0 dy:0];
        return;
    }
    [self highlight:i on:NO];
    if (c->kind == K_FIREMODE) return;
    int n = pressCount[i];
    void (^release)(void) = ^{
      if (pressCount[i] != n) return;  // pressed again meanwhile
      if (c->axis == SDL_CONTROLLER_AXIS_TRIGGERLEFT) {
          buttonFly = NO;
          update_fly();
      } else if (c->button >= 0) {
          set_button(c->button, NO);
      }
    };
    double wait = pressedAt[i] + MIN_PRESS - now_s();  // a tap must span a game frame
    if (wait <= 0) release();
    else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), release);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        int i = [self controlAt:p];
        if (i < 0 || [self touchFor:i]) continue;  // one finger per control
        [_owner setObject:@(i) forKey:t];
        [self down:i at:p];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    for (UITouch *t in touches) {
        NSNumber *n = [_owner objectForKey:t];
        if (!n) continue;
        int i = n.intValue;
        if (ctls[i].kind != K_MOVE && ctls[i].kind != K_AIM) continue;
        CGPoint p = [t locationInView:self], c = [self centerOf:i];
        [self stick:i dx:(p.x - c.x) / (ctls[i].size / 2) dy:(p.y - c.y) / (ctls[i].size / 2)];
    }
}

- (void)endTouches:(NSSet<UITouch *> *)touches {
    for (UITouch *t in touches) {
        NSNumber *n = [_owner objectForKey:t];
        if (!n) continue;
        [_owner removeObjectForKey:t];
        [self up:n.intValue];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self endTouches:t]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self endTouches:t]; }

- (void)releaseAll {
    for (UITouch *t in [[_owner keyEnumerator] allObjects]) [self up:[[_owner objectForKey:t] intValue]];
    [_owner removeAllObjects];
    for (int i = 0; i < NCTL; i++) {
        pressCount[i]++;
        if (ctls[i].button >= 0) set_button(ctls[i].button, NO);
        [self highlight:i on:NO];
    }
    set_axis(SDL_CONTROLLER_AXIS_LEFTX, 0), set_axis(SDL_CONTROLLER_AXIS_LEFTY, 0);
    set_axis(SDL_CONTROLLER_AXIS_RIGHTX, 0), set_axis(SDL_CONTROLLER_AXIS_RIGHTY, 0);
    stickFly = buttonFly = firing = aimHeld = NO;
    targetSeen = 0;
    update_fly();
    update_fire();
}
@end

// ---- test hook -------------------------------------------------------------------------------------------------
static const char *script;
static double scriptT0;
static void run_script(void) {
    if (!script || !*script || !overlay || !shown) return;
    if (scriptT0 == 0) scriptT0 = now_s();
    double t, x, y;
    char name[32], arg[32];
    int n = 0;
    while (*script && sscanf(script, "%lf:%31[a-z]=%31[^;]%n", &t, name, arg, &n) == 3 && now_s() - scriptT0 >= t) {
        int i = -1, raw;
        for (int k = 0; k < NCTL; k++)
            if (!strcmp(ctls[k].id, name)) i = k;
        if (!strcmp(name, "btn") && sscanf(arg, "%d", &raw) == 1) {  // raw SDL button pulse (diagnostics)
            set_button(raw, YES);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MIN_PRESS * NSEC_PER_SEC)), dispatch_get_main_queue(),
                           ^{ set_button(raw, NO); });
            fprintf(stderr, "[ios] touch script t=%.1f btn %d (js %p)\n", now_s() - scriptT0, raw, (void *)js);
        }
        if (i >= 0) {
            CGPoint c = [overlay centerOf:i];
            CGFloat r = ctls[i].size / 2;
            if (!strcmp(arg, "up")) [overlay up:i];
            else if (sscanf(arg, "%lf,%lf", &x, &y) == 2) {
                if (ctls[i].kind == K_MOVE || ctls[i].kind == K_AIM) {
                    static BOOL held[NCTL];
                    if (!held[i]) held[i] = YES, [overlay down:i at:CGPointMake(c.x + x * r, c.y + y * r)];
                    else [overlay stick:i dx:x dy:y];
                    if (x == 0 && y == 0) held[i] = NO;
                } else {
                    [overlay down:i at:c];
                }
            }
            fprintf(stderr, "[ios] touch script t=%.1f %s=%s\n", now_s() - scriptT0, name, arg);
        }
        script += n;
        if (*script == ';') script++;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ run_script(); });
}

// ---- interface for controls.m (main thread) ---------------------------------------------------------------------
SDL_Joystick *ios_touch_js(void) { return js; }  // for the pump check in ios_main.c

void touch_overlay_attach(BOOL on) {  // the virtual controller exists only while no physical one is connected
    if (on && !js) {
        SDL_InitSubSystem(SDL_INIT_GAMECONTROLLER);
        SDL_VirtualJoystickDesc d;
        SDL_zero(d);
        d.version = SDL_VIRTUAL_JOYSTICK_DESC_VERSION;
        d.type = SDL_JOYSTICK_TYPE_GAMECONTROLLER;
        d.naxes = SDL_CONTROLLER_AXIS_MAX;
        d.nbuttons = SDL_CONTROLLER_BUTTON_MAX;
        d.name = "noita-ios pad";  // not "touch": see below
        jsDevice = SDL_JoystickAttachVirtualEx(&d);
        js = jsDevice >= 0 ? SDL_JoystickOpen(jsDevice) : NULL;
        fprintf(stderr, "[ios] touch controls: virtual controller %d %s\n", jsDevice, js ? "attached" : SDL_GetError());
    } else if (!on && js) {
        [overlay releaseAll];
        SDL_JoystickID mine = SDL_JoystickInstanceID(js);
        SDL_JoystickClose(js);
        js = NULL;
        for (int i = 0; i < SDL_NumJoysticks(); i++)  // only ours (not NOITA_PAD_SCRIPT's test pad)
            if (SDL_JoystickGetDeviceInstanceID(i) == mine) {
                SDL_JoystickDetachVirtual(i);
                break;
            }
        jsDevice = -1;
        fprintf(stderr, "[ios] touch controls: virtual controller detached\n");
    }
}

void touch_overlay_set_visible(BOOL v) {
    if (!overlay || shown == v) return;
    shown = v;
    if (!v) [overlay releaseAll];
    else update_fire();  // AUTO resumes
    overlay.hidden = !v;
    [overlay setNeedsLayout];
    if (v && script) run_script();
}

// From the noita_ios mod (via ios_menu_watch, each world frame): is an enemy visible, and where.
void touch_overlay_set_target(int seen, CGFloat dx, CGFloat dy) {
    int was = targetSeen;
    targetSeen = seen && shown && !inInventory;
    targetX = dx, targetY = dy;
    if (fireMode != FIRE_SEEK) return;
    if (targetSeen && !aimHeld) seek_aim();
    else if (!targetSeen && was && !aimHeld) {
        set_axis(SDL_CONTROLLER_AXIS_RIGHTX, 0);
        set_axis(SDL_CONTROLLER_AXIS_RIGHTY, 0);
    }
    if (targetSeen != was) {
        update_fire();
        [overlay refreshFireMode];
        fprintf(stderr, "[ios] seek: target %s (%.0f, %.0f)\n", targetSeen ? "seen" : "lost", dx, dy);
    }
}

void touch_overlay_set_inventory(BOOL inv) {
    if (inInventory == inv) return;
    inInventory = inv;
    if (overlay) {
        for (int i = 0; i < NCTL; i++)
            if (!ctls[i].inventory) {
                UITouch *t = [overlay touchFor:i];
                if (t) [overlay.owner removeObjectForKey:t], [overlay up:i];
            }
        [overlay setNeedsLayout];
    }
    update_fire();
    fprintf(stderr, "[ios] touch controls: inventory %s\n", inv ? "open" : "closed");
}

void touch_overlay_create(UIWindow *win) {
    if (overlay) return;
    fireMode = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"noita-ios.firemode"] % FIRE_MODES;
    script = getenv("NOITA_TOUCH_SCRIPT");
    const char *fm = getenv("NOITA_FIRE_MODE");  // testing: start in a given mode
    for (int i = 0; fm && i < FIRE_MODES; i++)
        if (!strcasecmp(fm, fire_names[i])) fireMode = i;
    UIView *host = win.rootViewController.view ?: win;
    overlay = [[NIOverlay alloc] initWithFrame:host.bounds];
    overlay.hidden = YES;
    [host addSubview:overlay];
    fprintf(stderr, "[ios] touch controls created (%.0fx%.0f pt), fire mode %s\n", host.bounds.size.width,
            host.bounds.size.height, fire_names[fireMode]);
}
