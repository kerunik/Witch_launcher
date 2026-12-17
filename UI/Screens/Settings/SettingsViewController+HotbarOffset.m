#import "SettingsViewController.h"
#import "LauncherPreferences.h"
#import <objc/runtime.h>

// #8: the invisible hotbar tap-zone offset (control.hotbar_touch_offset,
// 0..40 GUI px - Raised's own unit, slider N tracks Raised N 1:1 - applied
// live by input_bridge_v3.m on every hotbar touch) had input plumbing but
// no visible setting: the rows of the settings screen are one huge literal
// inside SettingsViewController.m. Instead of splicing a row into that
// 137 KB literal, this category swizzles -buildSections and inserts the
// slider into the "Touch & Buttons" group of the Controls tab, right after
// the double-tap offhand switch. The row uses the stock slider machinery
// (min/max/suffix, getPrefFloat-backed) so it behaves exactly like the rows
// declared in the literal.

// Redeclared so the category can reach the private sections property; its
// storage, setter and reload paths all live in the main implementation.
@interface SettingsViewController (HotbarOffsetPrivate)
@property (nonatomic) NSArray *sections;
@end

@implementation SettingsViewController (HotbarOffset)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(self, @selector(buildSections));
        Method swizzled = class_getInstanceMethod(self, @selector(witch_buildSectionsWithHotbarOffset));
        if (original == nil || swizzled == nil) return;
        method_exchangeImplementations(original, swizzled);
    });
}

// Invoked as -buildSections. Calls through to the original literal build,
// then splices the hotbar tap-zone offset slider into the Controls section.
- (void)witch_buildSectionsWithHotbarOffset {
    [self witch_buildSectionsWithHotbarOffset];

    NSArray *sections = self.sections;
    if (sections == nil) return;

    for (NSUInteger sectionIndex = 0; sectionIndex < sections.count; sectionIndex++) {
        NSDictionary *section = sections[sectionIndex];
        if (![section isKindOfClass:[NSDictionary class]]) continue;
        NSArray *items = section[@"items"];
        if (![items isKindOfClass:[NSArray class]]) continue;

        NSUInteger anchor = NSNotFound;
        for (NSUInteger i = 0; i < items.count; i++) {
            NSDictionary *item = items[i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if ([item[@"key"] isEqualToString:@"control.doubletap_offhand"]) {
                anchor = i;
                break;
            }
        }
        if (anchor == NSNotFound) continue;

        // Skip when a rebuild already carried the row (buildSections is
        // re-run by the language change and settings reset paths).
        BOOL alreadyInserted = NO;
        for (NSDictionary *item in items) {
            if ([item isKindOfClass:[NSDictionary class]] &&
                [item[@"key"] isEqualToString:@"control.hotbar_touch_offset"]) {
                alreadyInserted = YES;
                break;
            }
        }
        if (alreadyInserted) return;

        // Temporary inline label: the localized keys for this row ship with
        // the next translation pass, so mirror localize()'s own fallback -
        // the forced launcher language, else the system language, else EN.
        NSString *lang = getPrefObject(@"launcher.language");
        if (![lang isKindOfClass:[NSString class]] || lang.length == 0 ||
            [lang isEqualToString:@"auto"]) {
            lang = NSLocale.preferredLanguages.firstObject ?: @"";
        }
        NSString *label = [lang hasPrefix:@"ru"]
            ? @"Смещение зоны нажатия хотбара"
            : @"Hotbar tap-zone offset";

        NSMutableArray *newItems = [items mutableCopy];
        [newItems insertObject:@{
            @"type": @"slider",
            @"label": label,
            @"key": @"control.hotbar_touch_offset",
            @"min": @0,
            @"max": @40,
            @"suffix": @"px",
        } atIndex:anchor + 1];

        NSMutableDictionary *newSection = [section mutableCopy];
        newSection[@"items"] = newItems;
        NSMutableArray *newSections = [sections mutableCopy];
        newSections[sectionIndex] = newSection;
        self.sections = newSections;
        return;
    }
}

@end
