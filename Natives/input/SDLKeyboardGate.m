// Natives/input/SDLKeyboardGate.m
//
// MC 26.x moved windowing and text input to the vendored SDL3 fork
// (AASDL_*). As soon as any game screen with a text field opens (chat,
// world name, sign editor, ...), the game calls SDL_StartTextInput() and
// -[SDL_uikitviewcontroller startTextInput] makes the hidden UITextField
// first responder - the iOS keyboard slides up over the game even though
// the user never asked to type. On the old GLFW path the launcher only
// showed the keyboard when the player pressed the "Open keyboard" control
// button, so this restores that behavior for SDL games:
//
//   * the game's SDL_StartTextInput request is held ("pending") and is
//     presented only after the user taps the game surface - inside the
//     SDL text input area when the game set one (SDL_GetTextInputArea,
//     with a 12 pt margin), anywhere when it did not;
//   * closing the screen (SDL_StopTextInput) while the keyboard was never
//     presented just clears the pending request, nothing is resigned;
//   * the user-initiated path (-openKeyboard, the "Open keyboard" control
//     button) passes through untouched: the inner startTextInput call is
//     marked manual via g_manualOpenDepth;
//   * control.sdl_keyboard_auto_open = YES restores the old always-open
//     behavior (every SDL_StartTextInput presents immediately).
//
// The gate self-installs: libSDL3.dylib is dlopened right before JLI_Launch
// (aasdl_setMainReady), so an __attribute__((constructor)) scheduler polls
// for the SDL_uikitviewcontroller class (registered by that dlopen) and
// swizzles startTextInput/stopTextInput/openKeyboard once it exists. On
// GLFW sessions the class never appears and the gate stays a no-op.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <unistd.h>
#import "LauncherPreferences.h"

static IMP g_origStartTextInput = NULL;
static IMP g_origStopTextInput = NULL;
static IMP g_origOpenKeyboard = NULL;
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

// Passive tap observer on the game surface: it never swallows touches
// (does not cancel them, recognizes simultaneously with the game's own
// gestures) - it only answers "should the gated keyboard present now?".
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
    BOOL present = YES;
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
        NSLog(@"[SDLKeyboardGate] tap at (%.0f,%.0f), no text area set -> presenting keyboard", p.x, p.y);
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

// Swizzled -[SDL_uikitviewcontroller startTextInput]
static void witch_gate_startTextInput(id self, SEL _cmd) {
    if (g_manualOpenDepth > 0 || witchKeyboardAutoOpen()) {
        // User-initiated (Open keyboard button) or the always-open pref.
        g_pending = NO;
        g_presented = YES;
        ((void (*)(id, SEL))g_origStartTextInput)(self, _cmd);
        return;
    }
    if (g_presented) {
        // Keyboard already up: let focus follow the game's field changes.
        ((void (*)(id, SEL))g_origStartTextInput)(self, _cmd);
        return;
    }
    g_controller = self;
    if (!g_pending) {
        NSLog(@"[SDLKeyboardGate] game requested text input; keyboard waits for a tap on the field "
              @"(control.sdl_keyboard_auto_open=YES restores always-open)");
    }
    g_pending = YES;
    if ([self respondsToSelector:@selector(view)]) {
        witchAttachTapObserver([(UIViewController *)self view]);
    }
}

// Swizzled -[SDL_uikitviewcontroller stopTextInput]
static void witch_gate_stopTextInput(id self, SEL _cmd) {
    if (g_pending && !g_presented) {
        // The gated request was never presented: nothing to resign.
        g_pending = NO;
        g_controller = nil;
        return;
    }
    g_pending = NO;
    g_presented = NO;
    ((void (*)(id, SEL))g_origStopTextInput)(self, _cmd);
}

// Swizzled -[SDL_uikitviewcontroller openKeyboard] (user-initiated path)
static void witch_gate_openKeyboard(id self, SEL _cmd) {
    g_manualOpenDepth++;
    ((void (*)(id, SEL))g_origOpenKeyboard)(self, _cmd);
    g_manualOpenDepth--;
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
                    g_gateInstalled = YES;
                    NSLog(@"[SDLKeyboardGate] installed on SDL_uikitviewcontroller (auto_open=%d)",
                          witchKeyboardAutoOpen() ? 1 : 0);
                } else if (attempt == 0) {
                    NSLog(@"[SDLKeyboardGate] SDL_uikitviewcontroller found but start/stopTextInput missing; gate not installed");
                }
                return;
            }
            usleep(1000 * 1000); // 1s: libSDL3 appears only at game launch
        }
    });
}
