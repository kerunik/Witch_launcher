// Natives/input/SDLKeyboardGate.m
//
// MC 26.x moved windowing and text input to the vendored SDL3 fork
// (AASDL_*). As soon as any game screen with a text field opens (chat,
// world name, sign editor, ...), the game calls SDL_StartTextInput() and
// -[SDL_uikitviewcontroller startTextInput] makes the hidden UITextField
// first responder - the iOS keyboard slides up over the game even though
// the user never asked to type. On the old GLFW path the launcher only
// showed the keyboard when the player pressed the "Open keyboard" control
// button / two-finger long press, so this restores that behavior for SDL
// games.
//
// v2 - the v1 gate only swizzled startTextInput, but SDL_video.c's
// SDL_StartTextInputWithProperties calls _this->SetTextInputProperties on
// EVERY request (before the text_input_active check), and UIKit's
// setTextFieldProperties re-focuses the field whenever SDL_TextInputActive
// is true - so every repeat StartTextInput raised the keyboard right past
// the gate. v2 closes every raise path:
//
//   * startTextInput (backend StartTextInput - only reached when text input
//     was inactive) is held: the request never focuses the field. It still
//     returns YES because SDL sets window->text_input_active only when the
//     backend reports success - returning NO would silently disable ALL
//     text delivery to the game (SDL_SendKeyboardText checks it).
//   * -[SDLUITextField becomeFirstResponder] is overridden (class-local
//     class_addMethod, other UITextFields untouched) and suppressed while
//     the gate holds the keyboard. This kills the SetTextInputProperties
//     re-focus, iOS first-responder restoration and any other stray path.
//   * stopTextInput clears a never-presented request without resigning.
//   * A tap may present the keyboard only when the game actually set an
//     SDL text input area (SDL_GetTextInputArea, 12 pt margin) and the
//     mouse is not grabbed - Minecraft sets no area, so its requests stay
//     tap-inert; type with the launcher's own keyboard (two-finger long
//     press, TrackedTextField -> nativeSendChar -> SDL text input) instead.
//   * control.sdl_keyboard_auto_open = YES restores the old always-open
//     behavior (every SDL_StartTextInput presents immediately).
//
// The gate self-installs: libSDL3.dylib is dlopened right before JLI_Launch
// (aasdl_setMainReady), so an __attribute__((constructor)) scheduler polls
// for the SDL_uikitviewcontroller class (registered by that dlopen) and
// swizzles once it exists. On GLFW sessions the class never appears and the
// gate stays a no-op. Everything is logged under [SDLKeyboardGate].

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <unistd.h>
#import "LauncherPreferences.h"
#include "../environ.h" // isGrabbing (shared -fcommon globals; jni.h included)

static IMP g_origStartTextInput = NULL;
static IMP g_origStopTextInput = NULL;
static IMP g_origOpenKeyboard = NULL;
static IMP g_origFieldBecomeFirstResponder = NULL;
static volatile BOOL g_gateInstalled = NO;
static BOOL g_pending = NO;      // gated game request, keyboard not shown yet
static BOOL g_presented = NO;    // keyboard currently shown (gate or manual)
static int g_manualOpenDepth = 0;
static __weak id g_controller = nil;

// SDL3 C API, dlsym'd lazily (the game dlopens libSDL3 into this process).
typedef struct { int x, y, w, h; } WitchSDLRect;
static unsigned char (*g_SDL_GetTextInputArea)(void *, WitchSDLRect *, int *);
static void *(*g_SDL_GetKeyboardFocus)(void);
static BOOL g_sdlSymbolsLoaded = NO;

static BOOL witchKeyboardAutoOpen(void) {
    return getPrefBool(@"control.sdl_keyboard_auto_open");
}

static void witchLoadSDLSymbols(void) {
    if (g_sdlSymbolsLoaded) return;
    g_sdlSymbolsLoaded = YES;
    g_SDL_GetTextInputArea = dlsym(RTLD_DEFAULT, "SDL_GetTextInputArea");
    g_SDL_GetKeyboardFocus = dlsym(RTLD_DEFAULT, "SDL_GetKeyboardFocus");
}

// Rate limiter: repeated hold/tap/suppress events would otherwise spam the
// game log once the game starts re-asserting text input every frame.
static void witchRateLog(double *last, const char *tag, NSString *msg) {
    double now = CACurrentMediaTime();
    if (*last > 0 && now - *last < 5.0) return;
    *last = now;
    NSLog(@"[SDLKeyboardGate] %s %@", tag, msg);
}

// TRUE while the gate must keep the SDLUITextField (and its keyboard) hidden:
// game-driven requests are held and nothing user-initiated is in progress.
// auto-open (legacy behavior) and an explicit open always pass through.
static BOOL witchGateHoldsKeyboard(void) {
    if (witchKeyboardAutoOpen()) return NO;
    if (g_manualOpenDepth > 0) return NO;
    if (g_presented) return NO;
    return YES;
}

// Passive tap observer on the game surface: it never swallows touches
// (does not cancel them, recognizes simultaneously with the game's own
// gestures) - it only answers "should the gated keyboard present now?".
// v2: presenting requires a game-set SDL text input area hit AND no mouse
// grab; without an area the keyboard stays hidden (Minecraft sets none).
@interface WitchSDLKeyboardTapObserver : NSObject <UIGestureRecognizerDelegate>
@end
@implementation WitchSDLKeyboardTapObserver
- (void)handleTap:(UITapGestureRecognizer *)gr {
    if (!g_pending) return;
    id controller = g_controller;
    if (!controller || !g_origStartTextInput) {
        g_pending = NO;
        return;
    }
    if (isGrabbing == JNI_TRUE) {
        static double lastLog;
        witchRateLog(&lastLog, "tap", @"tap during gameplay (mouse grab) ignored; "
                                      @"screens release the grab before wanting text");
        return;
    }
    BOOL present = NO;
    CGPoint p = [gr locationInView:gr.view];
    witchLoadSDLSymbols();
    WitchSDLRect rect = {0, 0, 0, 0};
    BOOL hasArea = NO;
    void *win = g_SDL_GetKeyboardFocus ? g_SDL_GetKeyboardFocus() : NULL;
    if (win && g_SDL_GetTextInputArea) {
        hasArea = g_SDL_GetTextInputArea(win, &rect, NULL) ? YES : NO;
    }
    if (hasArea) {
        const CGFloat margin = 12.0;
        present = (p.x >= rect.x - margin && p.x <= rect.x + rect.w + margin &&
                   p.y >= rect.y - margin && p.y <= rect.y + rect.h + margin);
        NSLog(@"[SDLKeyboardGate] tap(%.0f,%.0f) area(%d,%d,%d,%d) -> %@",
              p.x, p.y, rect.x, rect.y, rect.w, rect.h,
              present ? @"present" : @"outside");
    } else {
        static double lastLog;
        witchRateLog(&lastLog, "tap", @"tap seen, but the game set no SDL text input area; "
                                      @"keyboard stays hidden (launcher keyboard or "
                                      @"control.sdl_keyboard_auto_open=YES)");
    }
    if (!present) return;
    g_pending = NO;
    g_presented = YES;
    ((void (*)(id, SEL))g_origStartTextInput)(controller, @selector(startTextInput));
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}
@end

static WitchSDLKeyboardTapObserver *g_tapObserver = nil;
static __weak UIView *g_tapView = nil;

static void witchAttachTapObserver(UIView *view) {
    if (!view || g_tapObserver) return;
    g_tapObserver = [WitchSDLKeyboardTapObserver new];
    g_tapView = view;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:g_tapObserver action:@selector(handleTap:)];
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = g_tapObserver;
    [view addGestureRecognizer:tap];
}

// Swizzled -[SDL_uikitviewcontroller startTextInput] (orig returns bool).
// MUST return YES even while holding: SDL_video.c sets window->text_input_active
// only when the backend reports success, and SDL_SendKeyboardText drops all
// text while that flag is false.
static BOOL witch_gate_startTextInput(id self, SEL _cmd) {
    if (witchKeyboardAutoOpen() || g_manualOpenDepth > 0) {
        // Legacy always-open pref or user-initiated open: pass through.
        g_pending = NO;
        g_presented = YES;
        return ((BOOL (*)(id, SEL))g_origStartTextInput)(self, _cmd);
    }
    if (g_presented) {
        // Keyboard already up: let focus follow the game's field changes.
        return ((BOOL (*)(id, SEL))g_origStartTextInput)(self, _cmd);
    }
    g_controller = self;
    if (!g_pending) {
        static double lastLog;
        witchRateLog(&lastLog, "hold", @"game requested text input; the SDL keyboard stays hidden "
                                       @"(text_input_active stays on, typing via the launcher "
                                       @"keyboard still reaches the game; control.sdl_keyboard_"
                                       @"auto_open=YES restores always-open)");
    }
    g_pending = YES;
    if ([self respondsToSelector:@selector(view)]) {
        witchAttachTapObserver([(UIViewController *)self view]);
    }
    return YES;
}

// Swizzled -[SDL_uikitviewcontroller stopTextInput]
static BOOL witch_gate_stopTextInput(id self, SEL _cmd) {
    if (g_pending && !g_presented) {
        // The gated request was never presented: nothing to resign.
        g_pending = NO;
        g_controller = nil;
        return YES;
    }
    g_pending = NO;
    g_presented = NO;
    return ((BOOL (*)(id, SEL))g_origStopTextInput)(self, _cmd);
}

// Swizzled -[SDL_uikitviewcontroller openKeyboard] (user-initiated path,
// when an SDL build exposes the selector)
static void witch_gate_openKeyboard(id self, SEL _cmd) {
    g_manualOpenDepth++;
    ((void (*)(id, SEL))g_origOpenKeyboard)(self, _cmd);
    g_manualOpenDepth--;
}

// Override -[SDLUITextField becomeFirstResponder], class-local: the v1 gate
// only held startTextInput, but SDL_video.c calls SetTextInputProperties on
// EVERY StartTextInput request and UIKit's setTextFieldProperties re-focuses
// the field whenever SDL_TextInputActive is true - that re-focus raised the
// keyboard past the gate. iOS first-responder restoration hits the same path.
static BOOL witch_field_becomeFirstResponder(id self, SEL _cmd) {
    if (witchGateHoldsKeyboard() || !g_origFieldBecomeFirstResponder) {
        static double lastLog;
        witchRateLog(&lastLog, "hold", @"suppressed SDLUITextField becomeFirstResponder "
                                       @"(game-driven re-focus while the keyboard is held)");
        return NO;
    }
    return ((BOOL (*)(id, SEL))g_origFieldBecomeFirstResponder)(self, _cmd);
}

// Scheduler: runs once at process start, retries once a second until the
// vendored SDL3 image (dlopened by aasdl_setMainReady just before JLI_Launch)
// registers SDL_uikitviewcontroller, then installs the swizzles. Gives up
// after ~5 minutes: a GLFW session never loads libSDL3 and the gate stays a
// no-op there.
__attribute__((constructor))
static void witchSDLKeyboardGateScheduler(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int attempt = 0; attempt < 300 && !g_gateInstalled; attempt++) {
            Class cls = NSClassFromString(@"SDL_uikitviewcontroller");
            if (cls) {
                Method mStart = class_getInstanceMethod(cls, @selector(startTextInput));
                Method mStop = class_getInstanceMethod(cls, @selector(stopTextInput));
                if (mStart && mStop) {
                    g_origStartTextInput = method_getImplementation(mStart);
                    g_origStopTextInput = method_getImplementation(mStop);
                    method_setImplementation(mStart, (IMP)witch_gate_startTextInput);
                    method_setImplementation(mStop, (IMP)witch_gate_stopTextInput);
                    Method mOpen = class_getInstanceMethod(cls, @selector(openKeyboard));
                    if (mOpen) {
                        g_origOpenKeyboard = method_getImplementation(mOpen);
                        method_setImplementation(mOpen, (IMP)witch_gate_openKeyboard);
                    }
                    // Class-local becomeFirstResponder override on the hidden
                    // SDLUITextField only (class_addMethod keeps UITextField
                    // itself untouched; fall back to a plain replace when the
                    // class already defines the method).
                    Class fieldCls = NSClassFromString(@"SDLUITextField");
                    if (fieldCls) {
                        Method mBecome = class_getInstanceMethod(fieldCls, @selector(becomeFirstResponder));
                        if (mBecome) {
                            g_origFieldBecomeFirstResponder = method_getImplementation(mBecome);
                            if (!class_addMethod(fieldCls, @selector(becomeFirstResponder),
                                                 (IMP)witch_field_becomeFirstResponder,
                                                 method_getTypeEncoding(mBecome))) {
                                method_setImplementation(mBecome, (IMP)witch_field_becomeFirstResponder);
                            }
                        }
                    }
                    g_gateInstalled = YES;
                    NSLog(@"[SDLKeyboardGate] installed on SDL_uikitviewcontroller "
                          @"(auto_open=%d, field gate=%d)",
                          witchKeyboardAutoOpen() ? 1 : 0,
                          g_origFieldBecomeFirstResponder != NULL ? 1 : 0);
                } else if (attempt == 0) {
                    NSLog(@"[SDLKeyboardGate] SDL_uikitviewcontroller found but start/stopTextInput missing; gate not installed");
                }
                return;
            }
            usleep(1000 * 1000); // 1s: libSDL3 appears only at game launch
        }
    });
}
