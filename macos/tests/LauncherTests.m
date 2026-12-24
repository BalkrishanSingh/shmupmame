// license:BSD-3-Clause
#define main launcher_main
#import "../ShmupMAME.m"
#undef main
#include <assert.h>

static void checkSidebar(SMAppDelegate *launcher) {
    [NSApplication sharedApplication];
    [launcher buildMainWindow];
    [launcher.window setContentSize:launcher.window.minSize];
    [launcher.window.contentView layoutSubtreeIfNeeded];
    assert(launcher.singleClickCheck && launcher.lowLatencyCheck && launcher.skipInfoCheck);
    for (NSDictionary *preset in SMVisualPresets()) {
        NSInteger index = [launcher.visualPopup indexOfItemWithRepresentedObject:preset[@"id"]];
        assert(index >= 0 && [launcher.visualPopup itemAtIndex:index].enabled);
        [launcher.visualPopup selectItemAtIndex:index];
        [launcher settingsChanged:launcher.visualPopup];
        assert([launcher.settings[@"visual"] isEqual:preset[@"id"]]);
    }
    puts("Sidebar controls and preset selection passed");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 3);
        SMEnvironment env = {nil, @(argv[1]), nil, @(argv[2]), YES};
        SMAppDelegate *launcher = [[SMAppDelegate alloc] initWithEnvironment:env];
        [launcher loadSettings];
        SMEnsureDataDirectory(env);
        NSString *ini = [env.dataPath stringByAppendingPathComponent:@"ini/macos.ini"];
        NSString *defaults = [NSString stringWithContentsOfFile:ini encoding:NSUTF8StringEncoding error:nil];
        assert([defaults containsString:@"rotate_menus 1"]);
        for (NSString *line in [defaults componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            assert(![line hasPrefix:@"autofire_"]);
        }
        assert([@"rotate_menus 0" writeToFile:ini atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        SMEnsureDataDirectory(env);
        assert([[NSString stringWithContentsOfFile:ini encoding:NSUTF8StringEncoding error:nil] isEqual:@"rotate_menus 0"]);
        for (NSDictionary *preset in SMVisualPresets()) {
            launcher.settings[@"visual"] = preset[@"id"];
            NSArray *args = [launcher launchArgsForGame:@"test"];
            assert(![args containsObject:@"-plugin"]);
            NSUInteger paths = [args indexOfObject:@"-pluginspath"];
            assert(paths != NSNotFound && [args[paths + 1] hasSuffix:@"/launcher-plugins"]);
            assert(SMPresetAvailable(env, preset));
            if (preset[@"chain"]) {
                NSUInteger index = [args indexOfObject:@"-bgfx_screen_chains"];
                assert(index != NSNotFound && [args[index + 1] isEqual:preset[@"chain"]]);
            } else if (preset[@"glsl"]) {
                NSUInteger index = [args indexOfObject:@"-glsl_shader_mame0"];
                assert(index != NSNotFound && [[args[index + 1] lastPathComponent] isEqual:preset[@"glsl"]]);
            }
            assert([args.lastObject isEqual:@"test"]);
        }
        launcher.settings[@"visual"] = @"custom";
        assert(![[launcher launchArgsForGame:@"test"] containsObject:@"-video"]);
        assert(!SMPresetAvailable(env, @{@"chain": @"missing"}));
        if (getenv("SHMUP_TEST_UI")) checkSidebar(launcher);
        puts("Launcher settings and shader selections passed");
    }
    return 0;
}
