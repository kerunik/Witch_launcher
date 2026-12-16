#import "SettingsViewController.h"
#import "LauncherPreferences.h"
#import <objc/runtime.h>

// debug.show_hotbar_zone: draws the invisible hotbar tap zone (inventory
// collision) on top of the game surface so the user can verify where it sits
// (see SurfaceViewController+HotbarDebug.m). Like the #8 slider, this category
// swizzles -buildSections and splices the switch into the Developer tab right
// after the auto-correction row, instead of editing the 137 KB row literal in
// SettingsViewController.m. The stock switch machinery reads and writes the
// preference directly (getPrefBool / setPrefBool), so no extra plumbing is
// needed; PLPreferences.m registers the default (@NO).

// Redeclared so the category can reach the private sections property; its
// storage, setter and reload paths all live in the main implementation.
@interface SettingsViewController (HotbarZoneDebugPrivate)
@property (nonatomic) NSArray *sections;
@end

@implementation SettingsViewController (HotbarZoneDebug)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(self, @selector(buildSections));
        Method swizzled = class_getInstanceMethod(self, @selector(witch_buildSectionsWithHotbarZoneDebug));
        if (original == nil || swizzled == nil) return;
        method_exchangeImplementations(original, swizzled);
    });
}

// Invoked as -buildSections. Calls through to the original literal build,
// then splices the hotbar zone debug switch into the Developer section.
- (void)witch_buildSectionsWithHotbarZoneDebug {
    [self witch_buildSectionsWithHotbarZoneDebug];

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
            if ([item[@"key"] isEqualToString:@"debug.debug_auto_correction"]) {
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
                [item[@"key"] isEqualToString:@"debug.show_hotbar_zone"]) {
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
            ? @"Показывать зону хотбара (коллизия инвентаря)"
            : @"Show hotbar tap-zone (inventory collision)";

        NSMutableArray *newItems = [items mutableCopy];
        [newItems insertObject:@{
            @"type": @"switch",
            @"label": label,
            @"key": @"debug.show_hotbar_zone",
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
