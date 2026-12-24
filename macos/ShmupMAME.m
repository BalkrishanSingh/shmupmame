// license:BSD-3-Clause
// Native macOS AppKit library browser and launcher for ShmupMAME 6.0.1.
// Keeps the .app bundle clean & read-only, stores user ROMs/saves/configs in
// ~/Library/Application Support/ShmupMAME (or next to the .app when portable.txt
// is present), and provides a crisp Retina dark-mode UI with one-click launching.

#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <libgen.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static NSString *SMAppDisplayName(void) {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if ([ver isKindOfClass:[NSString class]] && ver.length > 0) {
        return [NSString stringWithFormat:@"ShmupMAME %@", ver];
    }
    return @"ShmupMAME 6.0.1";
}

static NSString *const kAppSubtitle = @"MAME 0.289 · Apple Silicon";
static NSString *const kSettingsFileName = @"macos_settings.json";
static NSString *const kCatalogCacheName = @"catalog.json";
static NSString *const kFavoritesRelPath = @"ui/favorites.ini";
static const unsigned long long kMinRealRomBytes = 256ULL;
static const NSUInteger kMaxRecentGames = 25;
static const NSUInteger kMaxStderrBytes = 65536;

// ============================================================================
// Game model & metadata helpers
// ============================================================================

@interface SMGame : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *rawTitle;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *year;
@property (nonatomic, copy) NSString *manufacturer;
@property (nonatomic, copy) NSString *displayManufacturer;
@property (nonatomic, copy) NSString *cloneOf;
@property (nonatomic, copy) NSString *romOf;
@property (nonatomic, copy) NSString *sourceFile;
@property (nonatomic, assign) BOOL vertical;
@property (nonatomic, assign) BOOL loop2;
@property (nonatomic, assign) BOOL available;
@property (nonatomic, assign) BOOL favorite;
@property (nonatomic, copy) NSString *searchBlob;
@end

@implementation SMGame
@end

static NSString *SMCleanDisplayTitle(NSString *rawTitle, BOOL isLoop2) {
    if (rawTitle.length == 0) return @"";
    static NSArray<NSRegularExpression *> *loop2Regexes = nil;
    static NSArray<NSString *> *loop2Templates = nil;
    static NSRegularExpression *slashDateRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *patterns = @[
            @"\\s*\\(([^,()]+,\\s*)?omote\\s+loop\\s+start,\\s*shmupmame\\)$",
            @"\\s*\\(([^,()]+,\\s*)?ura\\s+loop\\s+start,\\s*shmupmame\\)$",
            @"\\s*\\(([^,()]+,\\s*)?loop\\s*2\\s+start,\\s*shmupmame\\)$",
            @"\\s*\\(([^,()]+,\\s*)?shmupmame\\)$",
        ];
        NSMutableArray<NSRegularExpression *> *compiled = [NSMutableArray array];
        for (NSString *pat in patterns) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat
                                                                                options:NSRegularExpressionCaseInsensitive
                                                                                  error:nil];
            if (re) [compiled addObject:re];
        }
        loop2Regexes = [compiled copy];
        loop2Templates = @[
            @" (Omote)",
            @" (Ura)",
            @"",
            @"",
        ];
        slashDateRegex = [NSRegularExpression regularExpressionWithPattern:@"(\\d)/\\s+(\\d)"
                                                                 options:0
                                                                   error:nil];
    });

    NSString *clean = rawTitle;
    if (isLoop2) {
        for (NSUInteger i = 0; i < loop2Regexes.count; i++) {
            NSRegularExpression *re = loop2Regexes[i];
            NSTextCheckingResult *match = [re firstMatchInString:clean options:0 range:NSMakeRange(0, clean.length)];
            if (match) {
                NSString *prefix = @"";
                if (match.numberOfRanges > 1) {
                    NSRange pr = [match rangeAtIndex:1];
                    if (pr.location != NSNotFound) {
                        NSString *region = [[clean substringWithRange:pr]
                                            stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@", "]];
                        if (region.length > 0) prefix = region;
                    }
                }
                NSString *replacement = @"";
                if ([loop2Templates[i] isEqualToString:@" (Omote)"]) {
                    replacement = prefix.length > 0 ? [NSString stringWithFormat:@" (%@, Omote)", prefix] : @" (Omote)";
                } else if ([loop2Templates[i] isEqualToString:@" (Ura)"]) {
                    replacement = prefix.length > 0 ? [NSString stringWithFormat:@" (%@, Ura)", prefix] : @" (Ura)";
                } else if (prefix.length > 0) {
                    replacement = [NSString stringWithFormat:@" (%@)", prefix];
                }
                clean = [clean stringByReplacingCharactersInRange:match.range withString:replacement];
                break;
            }
        }
    }
    if (slashDateRegex) {
        clean = [slashDateRegex stringByReplacingMatchesInString:clean
                                                         options:0
                                                           range:NSMakeRange(0, clean.length)
                                                    withTemplate:@"$1/$2"];
    }
    return [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static BOOL SMIsLoop2Hack(NSString *rawTitle, NSString *manufacturer) {
    NSString *lt = rawTitle.lowercaseString;
    NSString *lm = manufacturer.lowercaseString;
    BOOL hasShmupTag = [lt containsString:@"shmupmame"] || [lm containsString:@"shmupmame"] || [lm containsString:@"nimitz"];
    BOOL hasLoopTag = [lt containsString:@"loop 2"] || [lt containsString:@"loop2"] ||
                      [lt containsString:@"omote loop"] || [lt containsString:@"ura loop"];
    return hasShmupTag && hasLoopTag;
}

// ============================================================================
// XML parser for `shmupmame-bin -listxml`
// ============================================================================

@interface SMCatalogXMLParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *machines;
@property (nonatomic, strong) NSMutableArray<NSString *> *biosNames;
@property (nonatomic, strong) NSMutableDictionary *current;
@property (nonatomic, strong) NSMutableString *textBuf;
@property (nonatomic, assign) BOOL skipCurrent;
@end

@implementation SMCatalogXMLParser

- (instancetype)init {
    if ((self = [super init])) {
        _machines = [NSMutableArray arrayWithCapacity:900];
        _biosNames = [NSMutableArray arrayWithCapacity:64];
        _textBuf = [NSMutableString string];
    }
    return self;
}

- (void)parser:(NSXMLParser *)parser
didStartElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName
    attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    (void)parser; (void)namespaceURI; (void)qName;
    if ([elementName isEqualToString:@"machine"]) {
        NSString *name = attributeDict[@"name"] ?: @"";
        BOOL isBios = [attributeDict[@"isbios"] isEqualToString:@"yes"];
        BOOL isDevice = [attributeDict[@"isdevice"] isEqualToString:@"yes"];
        BOOL isMech = [attributeDict[@"ismechanical"] isEqualToString:@"yes"];
        NSString *runnable = attributeDict[@"runnable"];
        if (isBios && name.length > 0) {
            [self.biosNames addObject:name];
        }
        if (isBios || isDevice || isMech || [runnable isEqualToString:@"no"]) {
            self.skipCurrent = YES;
            self.current = nil;
            return;
        }
        self.skipCurrent = NO;
        self.current = [NSMutableDictionary dictionary];
        self.current[@"name"] = name;
        self.current[@"cloneof"] = attributeDict[@"cloneof"] ?: @"";
        self.current[@"romof"] = attributeDict[@"romof"] ?: @"";
        self.current[@"src"] = attributeDict[@"sourcefile"] ?: @"";
        self.current[@"vertical"] = @NO;
    } else if (!self.skipCurrent && self.current) {
        if ([elementName isEqualToString:@"display"]) {
            NSString *rot = attributeDict[@"rotate"] ?: @"0";
            if ([rot isEqualToString:@"90"] || [rot isEqualToString:@"270"]) {
                self.current[@"vertical"] = @YES;
            }
        } else if ([elementName isEqualToString:@"description"] ||
                   [elementName isEqualToString:@"year"] ||
                   [elementName isEqualToString:@"manufacturer"]) {
            [self.textBuf setString:@""];
        }
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    (void)parser;
    if (!self.skipCurrent && self.current) {
        [self.textBuf appendString:string];
    }
}

- (void)parser:(NSXMLParser *)parser
 didEndElement:(NSString *)elementName
  namespaceURI:(NSString *)namespaceURI
 qualifiedName:(NSString *)qName {
    (void)parser; (void)namespaceURI; (void)qName;
    if (self.skipCurrent || !self.current) {
        if ([elementName isEqualToString:@"machine"]) {
            self.skipCurrent = NO;
            self.current = nil;
        }
        return;
    }
    if ([elementName isEqualToString:@"description"]) {
        self.current[@"desc"] = [self.textBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    } else if ([elementName isEqualToString:@"year"]) {
        self.current[@"year"] = [self.textBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    } else if ([elementName isEqualToString:@"manufacturer"]) {
        self.current[@"mfg"] = [self.textBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    } else if ([elementName isEqualToString:@"machine"]) {
        if ([self.current[@"name"] length] > 0) {
            if (!self.current[@"desc"]) self.current[@"desc"] = self.current[@"name"];
            if (!self.current[@"year"]) self.current[@"year"] = @"";
            if (!self.current[@"mfg"]) self.current[@"mfg"] = @"";
            [self.machines addObject:self.current];
        }
        self.current = nil;
    }
}

@end

// ============================================================================
// Environment, seeding, paths, and lossless MAME favorites.ini I/O
// ============================================================================

typedef struct {
    NSString *bundlePath;
    NSString *resourcesPath;
    NSString *mameBinaryPath;
    NSString *dataPath;
    BOOL portableMode;
} SMEnvironment;

static SMEnvironment SMResolveEnvironment(void) {
    SMEnvironment env = {nil, nil, nil, nil, NO};
    NSString *execPath = [[NSBundle mainBundle] executablePath];
    if (!execPath) {
        char raw[PATH_MAX];
        uint32_t sz = sizeof(raw);
        if (_NSGetExecutablePath(raw, &sz) == 0) {
            char resolved[PATH_MAX];
            if (realpath(raw, resolved)) {
                execPath = [NSString stringWithUTF8String:resolved];
            }
        }
    }
    if (!execPath || execPath.length == 0) return env;

    NSString *macosDir = [execPath stringByDeletingLastPathComponent];
    NSString *contentsDir = [macosDir stringByDeletingLastPathComponent];
    env.bundlePath = [contentsDir stringByDeletingLastPathComponent];
    env.resourcesPath = [contentsDir stringByAppendingPathComponent:@"Resources"];
    env.mameBinaryPath = [macosDir stringByAppendingPathComponent:@"shmupmame-bin"];

    NSString *bundleParent = [env.bundlePath stringByDeletingLastPathComponent];
    NSString *portableMarker = [bundleParent stringByAppendingPathComponent:@"portable.txt"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:portableMarker]) {
        env.dataPath = bundleParent;
        env.portableMode = YES;
    } else {
        NSArray<NSString *> *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        NSString *base = appSupport.firstObject ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
        env.dataPath = [base stringByAppendingPathComponent:@"ShmupMAME"];
        env.portableMode = NO;
    }
    return env;
}

static void SMCopyIfMissing(NSString *src, NSString *dst) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:src] || [fm fileExistsAtPath:dst]) return;
    [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    [fm copyItemAtPath:src toPath:dst error:nil];
}

static void SMCopyContentsIfMissing(NSString *srcDir, NSString *dstDir, NSString *extensionFilter) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:srcDir]) return;
    [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:srcDir error:nil];
    for (NSString *item in items) {
        if ([item hasPrefix:@"."]) continue;
        if (extensionFilter && ![[item pathExtension].lowercaseString isEqualToString:extensionFilter]) continue;
        SMCopyIfMissing([srcDir stringByAppendingPathComponent:item],
                        [dstDir stringByAppendingPathComponent:item]);
    }
}

static void SMEnsureDataDirectory(SMEnvironment env) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *subdirs = @[
        @"roms", @"ini", @"cfg", @"nvram", @"sta", @"snap", @"inp",
        @"diff", @"comments", @"share", @"hiscore", @"autofire",
        @"ui", @"glsl", @"ctrlr", @"cache", @"cheat"
    ];
    for (NSString *sub in subdirs) {
        [fm createDirectoryAtPath:[env.dataPath stringByAppendingPathComponent:sub]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
    }

    NSString *res = env.resourcesPath;
    SMCopyContentsIfMissing([res stringByAppendingPathComponent:@"ini"],
                            [env.dataPath stringByAppendingPathComponent:@"ini"], @"ini");
    SMCopyContentsIfMissing([res stringByAppendingPathComponent:@"glsl"],
                            [env.dataPath stringByAppendingPathComponent:@"glsl"], nil);
    SMCopyContentsIfMissing([res stringByAppendingPathComponent:@"ctrlr"],
                            [env.dataPath stringByAppendingPathComponent:@"ctrlr"], nil);
    // Start with an empty favorites.ini (Loop 2 hacks already have their own dedicated tab).
    NSString *favDst = [env.dataPath stringByAppendingPathComponent:kFavoritesRelPath];
    if (![fm fileExistsAtPath:favDst]) {
        [@"[ROOT_FOLDER]\n[Favorite]\n\n" writeToFile:favDst atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

static NSString *SMResolveSearchPath(NSString *dataPath, NSString *bundleSubpath, NSString *dataSubpath) {
    return [NSString stringWithFormat:@"%@;%@", [dataPath stringByAppendingPathComponent:dataSubpath], bundleSubpath];
}

static BOOL SMHasArg(int argc, char *argv[], const char *flag) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], flag) == 0) return YES;
    }
    return NO;
}

static BOOL SMIsReadOnlyInfoInvocation(int argc, char *argv[]) {
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "-psn_", 5) == 0) continue;
        if (strcmp(argv[i], "-version") == 0 ||
            strcmp(argv[i], "-help") == 0 ||
            strcmp(argv[i], "-h") == 0 ||
            strcmp(argv[i], "-?") == 0 ||
            strcmp(argv[i], "-showconfig") == 0 ||
            strcmp(argv[i], "-showusage") == 0 ||
            strcmp(argv[i], "-validate") == 0 ||
            strncmp(argv[i], "-list", 5) == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL SMIsVerifyInvocation(int argc, char *argv[]) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-verifyroms") == 0 ||
            strcmp(argv[i], "-verifysoftware") == 0 ||
            strcmp(argv[i], "-verifysamples") == 0) {
            return YES;
        }
    }
    return NO;
}

static NSString *SMFindShaderBase(SMEnvironment env, NSString *shaderName) {
    NSString *userFsh = [[env.dataPath stringByAppendingPathComponent:@"glsl"]
                         stringByAppendingPathComponent:[shaderName stringByAppendingString:@"_rgb32_dir.fsh"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:userFsh]) {
        return [[env.dataPath stringByAppendingPathComponent:@"glsl"] stringByAppendingPathComponent:shaderName];
    }
    return [[env.resourcesPath stringByAppendingPathComponent:@"glsl"] stringByAppendingPathComponent:shaderName];
}

// Group by appearance. Keep saved IDs independent of the popup order.
static NSArray<NSDictionary<NSString *, NSString *> *> *SMVisualPresets(void) {
    return @[
        @{@"id": @"crt-aperture", @"title": @"CRT Aperture (OpenGL)", @"glsl": @"crt-aperture"},
        @{@"id": @"crt-easymode", @"title": @"CRT Easymode (OpenGL)", @"glsl": @"crt-easymode"},
        @{@"id": @"nimitz_crt", @"title": @"Nimitz CRT (OpenGL)", @"glsl": @"nimitz_crt"},
        @{@"id": @"metal_crt", @"title": @"CRT Geom (Metal)", @"chain": @"crt-geom"},
        @{@"id": @"metal_crt_deluxe", @"title": @"CRT Geom Deluxe (Metal)", @"chain": @"crt-geom-deluxe"},
        @{@"id": @"scanline", @"title": @"Scanlines (OpenGL)", @"glsl": @"scanline"},
        @{@"group": @"pixels", @"id": @"metal_lcd", @"title": @"LCD Grid (Metal)", @"chain": @"lcd-grid"},
        @{@"id": @"metal_sharp", @"title": @"Sharp Pixels (Metal)", @"chain": @"unfiltered"},
        @{@"id": @"gl_sharp", @"title": @"Sharp Pixels (OpenGL)"},
        @{@"group": @"custom", @"id": @"custom", @"title": @"Custom (mame.ini)"},
    ];
}

static BOOL SMPresetAvailable(SMEnvironment env, NSDictionary *preset) {
    NSFileManager *files = NSFileManager.defaultManager;
    if (preset[@"chain"]) {
        NSString *file = [NSString stringWithFormat:@"bgfx/chains/%@.json", preset[@"chain"]];
        return [files isReadableFileAtPath:[env.resourcesPath stringByAppendingPathComponent:file]];
    }
    if (preset[@"glsl"]) {
        NSString *base = SMFindShaderBase(env, preset[@"glsl"]);
        return [files isReadableFileAtPath:[base stringByAppendingString:@".vsh"]] &&
               [files isReadableFileAtPath:[base stringByAppendingString:@"_rgb32_dir.fsh"]];
    }
    return YES;
}

static NSArray<NSString *> *SMBaseMameArgs(SMEnvironment env, BOOL launchGame) {
    NSMutableArray<NSString *> *args = [NSMutableArray array];
    NSString *res = env.resourcesPath;
    [args addObjectsFromArray:@[@"-homepath", env.dataPath]];
    [args addObjectsFromArray:@[@"-inipath", [env.dataPath stringByAppendingPathComponent:@"ini"]]];
    [args addObjectsFromArray:@[@"-ctrlrpath", SMResolveSearchPath(env.dataPath, [res stringByAppendingPathComponent:@"ctrlr"], @"ctrlr")]];
    [args addObjectsFromArray:@[@"-artpath", SMResolveSearchPath(env.dataPath, [res stringByAppendingPathComponent:@"artwork"], @"artwork")]];
    NSString *plugins = SMResolveSearchPath(env.dataPath, [res stringByAppendingPathComponent:@"plugins"], @"plugins");
    // Discover the launcher helper only for GUI games. Passing -plugin would
    // replace any additional plugins selected in the user's mame.ini.
    if (launchGame) plugins = [plugins stringByAppendingFormat:@";%@/launcher-plugins", res];
    [args addObjectsFromArray:@[@"-pluginspath", plugins]];
    NSString *bgfxDir = [res stringByAppendingPathComponent:@"bgfx"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:bgfxDir]) {
        [args addObjectsFromArray:@[@"-bgfx_path", bgfxDir]];
    }
    return args;
}

static NSString *SMStripInlineComment(NSString *line) {
    BOOL inQuotes = NO;
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (c == '"') {
            inQuotes = !inQuotes;
        } else if (c == '#' && !inQuotes) {
            return [[line substringToIndex:i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        }
    }
    return line;
}

static NSArray<NSString *> *SMSplitSemicolonRespectingQuotes(NSString *value) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableString *current = [NSMutableString string];
    BOOL inQuotes = NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        if (c == '"') {
            inQuotes = !inQuotes;
            [current appendFormat:@"%C", c];
        } else if (c == ';' && !inQuotes) {
            [parts addObject:[current copy]];
            [current setString:@""];
        } else {
            [current appendFormat:@"%C", c];
        }
    }
    [parts addObject:[current copy]];
    return parts;
}

static NSArray<NSString *> *SMReadRomPaths(SMEnvironment env) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *defaultRoms = [env.dataPath stringByAppendingPathComponent:@"roms"];
    [paths addObject:defaultRoms];
    [seen addObject:defaultRoms.stringByStandardizingPath];

    NSString *iniPath = [env.dataPath stringByAppendingPathComponent:@"ini/mame.ini"];
    NSString *contents = [NSString stringWithContentsOfFile:iniPath encoding:NSUTF8StringEncoding error:nil];
    if (!contents) return paths;
    contents = [contents stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    contents = [contents stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];

    for (NSString *rawLine in [contents componentsSeparatedByString:@"\n"]) {
        NSString *line = SMStripInlineComment([rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]);
        if (![line hasPrefix:@"rompath"]) continue;
        NSRange ws = [line rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
        if (ws.location == NSNotFound) continue;
        if (![[line substringToIndex:ws.location] isEqualToString:@"rompath"]) continue;
        NSString *val = [[line substringFromIndex:ws.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        // Unwrap a single outer quote pair only when it encloses the entire value without inner quotes.
        if ([val hasPrefix:@"\""] && [val hasSuffix:@"\""] && val.length >= 2) {
            NSString *inner = [val substringWithRange:NSMakeRange(1, val.length - 2)];
            if (![inner containsString:@"\""]) {
                val = inner;
            }
        }
        for (NSString *part in SMSplitSemicolonRespectingQuotes(val)) {
            NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([trimmed hasPrefix:@"\""] && [trimmed hasSuffix:@"\""] && trimmed.length >= 2) {
                trimmed = [trimmed substringWithRange:NSMakeRange(1, trimmed.length - 2)];
            }
            if (trimmed.length == 0) continue;
            trimmed = [trimmed stringByReplacingOccurrencesOfString:@"$HOME" withString:NSHomeDirectory()];
            trimmed = [trimmed stringByExpandingTildeInPath];
            if (![trimmed hasPrefix:@"/"]) {
                trimmed = [env.dataPath stringByAppendingPathComponent:trimmed];
            }
            NSString *norm = trimmed.stringByStandardizingPath;
            if (![seen containsObject:norm]) {
                [seen addObject:norm];
                [paths addObject:norm];
            }
        }
        break;
    }
    return paths;
}

static NSUInteger SMInlineCommentLocation(NSString *line) {
    BOOL inQuotes = NO;
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (c == '"') {
            inQuotes = !inQuotes;
        } else if (c == '#' && !inQuotes) {
            return i;
        }
    }
    return NSNotFound;
}

static NSString *SMNormalizedRomPath(NSString *path, SMEnvironment env) {
    NSString *normalized = [path stringByReplacingOccurrencesOfString:@"$HOME" withString:NSHomeDirectory()];
    normalized = [normalized stringByExpandingTildeInPath];
    if (![normalized hasPrefix:@"/"]) {
        normalized = [env.dataPath stringByAppendingPathComponent:normalized];
    }
    return normalized.stringByStandardizingPath;
}

static NSString *SMFormatRomPath(NSString *path) {
    if ([path containsString:@" "] || [path containsString:@"\t"] || [path containsString:@";"] || [path containsString:@"#"]) {
        return [NSString stringWithFormat:@"\"%@\"", path];
    }
    return path;
}

static BOOL SMAddRomPathsToIni(SMEnvironment env, NSArray<NSString *> *paths, NSUInteger *addedCount, NSError **error) {
    NSString *iniPath = [env.dataPath stringByAppendingPathComponent:@"ini/mame.ini"];
    NSString *contents = [NSString stringWithContentsOfFile:iniPath encoding:NSUTF8StringEncoding error:error];
    if (!contents) return NO;

    NSString *newline = @"\n";
    NSMutableArray<NSString *> *lines = [[contents componentsSeparatedByString:@"\n"] mutableCopy];
    NSMutableArray<NSString *> *requestedPaths = [NSMutableArray array];
    NSMutableSet<NSString *> *requestedSet = [NSMutableSet set];
    NSMutableArray<NSString *> *orderedPaths = [NSMutableArray array];
    NSMutableSet<NSString *> *existingSet = [NSMutableSet set];
    NSString *defaultRoms = [env.dataPath stringByAppendingPathComponent:@"roms"].stringByStandardizingPath;
    [requestedSet addObject:defaultRoms];
    NSUInteger romLine = NSNotFound;
    NSUInteger added = 0;

    for (NSString *path in paths) {
        NSString *normalized = path.stringByStandardizingPath;
        if (normalized.length > 0 && ![requestedSet containsObject:normalized]) {
            [requestedSet addObject:normalized];
            [requestedPaths addObject:normalized];
        }
    }

    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *rawLine = lines[i];
        NSUInteger commentLocation = SMInlineCommentLocation(rawLine);
        NSString *activeLine = [rawLine substringToIndex:(commentLocation == NSNotFound ? rawLine.length : commentLocation)];
        NSString *trimmed = [activeLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange whitespace = [trimmed rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
        if (whitespace.location == NSNotFound ||
            ![[trimmed substringToIndex:whitespace.location] isEqualToString:@"rompath"]) {
            continue;
        }

        romLine = i;
        NSUInteger leading = [activeLine rangeOfCharacterFromSet:[[NSCharacterSet whitespaceAndNewlineCharacterSet] invertedSet]].location;
        NSUInteger valueStart = leading + whitespace.location + 1;
        while (valueStart < activeLine.length &&
               [[NSCharacterSet whitespaceCharacterSet] characterIsMember:[activeLine characterAtIndex:valueStart]]) {
            valueStart++;
        }
        NSString *rawValue = valueStart < activeLine.length ? [activeLine substringFromIndex:valueStart] : @"";
        NSString *value = [rawValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

        if ([value hasPrefix:@"\""] && [value hasSuffix:@"\""] && value.length >= 2) {
            NSString *inner = [value substringWithRange:NSMakeRange(1, value.length - 2)];
            if (![inner containsString:@"\""]) value = inner;
        }
        for (NSString *part in SMSplitSemicolonRespectingQuotes(value)) {
            NSString *entry = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([entry hasPrefix:@"\""] && [entry hasSuffix:@"\""] && entry.length >= 2) {
                entry = [entry substringWithRange:NSMakeRange(1, entry.length - 2)];
            }
            if (entry.length == 0) continue;
            NSString *normalized = SMNormalizedRomPath(entry, env);
            if (![existingSet containsObject:normalized]) {
                [existingSet addObject:normalized];
                [orderedPaths addObject:normalized];
            }
        }

        break;
    }

    if (romLine != NSNotFound) {
        NSMutableArray<NSString *> *formatted = [NSMutableArray array];
        for (NSString *path in orderedPaths) [formatted addObject:SMFormatRomPath(path)];
        for (NSString *requested in requestedPaths) {
            if (![existingSet containsObject:requested]) {
                [existingSet addObject:requested];
                [formatted addObject:SMFormatRomPath(requested)];
                if (requested.length > 0) added++;
            }
        }
        NSString *rawLine = lines[romLine];
        NSUInteger commentLocation = SMInlineCommentLocation(rawLine);
        NSString *activeLine = [rawLine substringToIndex:(commentLocation == NSNotFound ? rawLine.length : commentLocation)];
        NSString *trimmed = [activeLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange whitespace = [trimmed rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
        NSUInteger leading = [activeLine rangeOfCharacterFromSet:[[NSCharacterSet whitespaceAndNewlineCharacterSet] invertedSet]].location;
        NSUInteger valueStart = leading + whitespace.location + 1;
        while (valueStart < activeLine.length &&
               [[NSCharacterSet whitespaceCharacterSet] characterIsMember:[activeLine characterAtIndex:valueStart]]) {
            valueStart++;
        }
        NSString *rawValue = valueStart < activeLine.length ? [activeLine substringFromIndex:valueStart] : @"";
        NSUInteger trailingLength = rawValue.length - [rawValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length;
        NSString *trailingWhitespace = trailingLength > 0 ? [rawValue substringFromIndex:rawValue.length - trailingLength] : @"";
        NSString *prefix = [rawLine substringToIndex:valueStart];
        NSString *suffix = [NSString stringWithFormat:@"%@%@", trailingWhitespace,
                            commentLocation == NSNotFound ? @"" : [rawLine substringFromIndex:commentLocation]];
        lines[romLine] = [NSString stringWithFormat:@"%@%@%@", prefix, [formatted componentsJoinedByString:@";"], suffix];
    }

    if (romLine == NSNotFound) {
        NSMutableArray<NSString *> *formatted = [NSMutableArray arrayWithObject:SMFormatRomPath(defaultRoms)];
        for (NSString *path in orderedPaths) [formatted addObject:SMFormatRomPath(path)];
        for (NSString *requested in requestedPaths) {
            if (![existingSet containsObject:requested]) {
                [existingSet addObject:requested];
                [formatted addObject:SMFormatRomPath(requested)];
                if (requested.length > 0) added++;
            }
        }
        NSString *newLine = [NSString stringWithFormat:@"rompath             %@", [formatted componentsJoinedByString:@";"]];
        if (lines.count == 1 && lines[0].length == 0) {
            lines[0] = newLine;
        } else if (lines.lastObject.length == 0) {
            [lines insertObject:newLine atIndex:lines.count - 1];
        } else {
            [lines addObject:newLine];
        }
    }

    NSString *updated = [lines componentsJoinedByString:newline];
    if (![contents hasSuffix:@"\n"] && [updated hasSuffix:newline]) {
        updated = [updated substringToIndex:updated.length - newline.length];
    }
    BOOL success = [updated writeToFile:iniPath atomically:YES encoding:NSUTF8StringEncoding error:error];
    if (success && addedCount) *addedCount = added;
    return success;
}

static NSDictionary<NSString *, NSString *> *SMParseRomVerificationOutput(NSString *output) {
    NSMutableDictionary<NSString *, NSString *> *issues = [NSMutableDictionary dictionary];
    NSRegularExpression *setRegex = [NSRegularExpression regularExpressionWithPattern:@"^\\s*romset\\s+(\\S+).*\\bis\\s+(good|bad|best available)\\b"
                                                                               options:NSRegularExpressionCaseInsensitive
                                                                                 error:nil];
    NSRegularExpression *missingSetRegex = [NSRegularExpression regularExpressionWithPattern:@"^\\s*romset\\s+(\\S+).*NOT FOUND"
                                                                                       options:NSRegularExpressionCaseInsensitive
                                                                                         error:nil];
    NSRegularExpression *missingRomRegex = [NSRegularExpression regularExpressionWithPattern:@"^\\s*rom\\s+(\\S+).*NOT FOUND"
                                                                                       options:NSRegularExpressionCaseInsensitive
                                                                                         error:nil];
    NSString *currentSet = nil;
    NSString *missingDevice = nil;
    for (NSString *line in [output componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSTextCheckingResult *match = [setRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (match) {
            currentSet = [[line substringWithRange:[match rangeAtIndex:1]] lowercaseString];
            missingDevice = nil;
            NSString *state = [[line substringWithRange:[match rangeAtIndex:2]] lowercaseString];
            if ([state isEqualToString:@"bad"]) issues[currentSet] = @"ROM set verification failed";
            else issues[currentSet] = @"";
            continue;
        }
        if (currentSet.length == 0 || [line rangeOfString:@"NOT FOUND" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;

        NSTextCheckingResult *missingSet = [missingSetRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (missingSet) {
            missingDevice = [[line substringWithRange:[missingSet rangeAtIndex:1]] lowercaseString];
            issues[currentSet] = [NSString stringWithFormat:@"missing %@", missingDevice];
            continue;
        }
        NSTextCheckingResult *missingRom = [missingRomRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (missingRom) {
            NSString *filename = [line substringWithRange:[missingRom rangeAtIndex:1]];
            if (missingDevice.length > 0 && ![missingDevice isEqualToString:currentSet]) {
                issues[currentSet] = [NSString stringWithFormat:@"missing %@ (%@)", filename, missingDevice];
            } else {
                issues[currentSet] = [NSString stringWithFormat:@"missing %@", filename];
            }
        }
    }
    return issues;
}

// Lossless parser/writer for MAME's fixed 16-line ui/favorites.ini record format
// (see src/frontend/mame/ui/inifile.cpp:576-591). Preserves unknown & software-list records verbatim.
@interface SMFavoritesStore : NSObject
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *records;
@property (nonatomic, strong) NSMutableArray<NSString *> *extraSections;
@property (nonatomic, assign) BOOL loadFailed;
@end

@implementation SMFavoritesStore

+ (instancetype)loadFromEnv:(SMEnvironment)env {
    SMFavoritesStore *store = [[SMFavoritesStore alloc] init];
    store.records = [NSMutableArray array];
    store.extraSections = [NSMutableArray array];

    NSString *favPath = [env.dataPath stringByAppendingPathComponent:kFavoritesRelPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:favPath]) {
        return store;
    }
    NSError *readErr = nil;
    NSString *text = [NSString stringWithContentsOfFile:favPath encoding:NSUTF8StringEncoding error:&readErr];
    if (!text) {
        store.loadFailed = YES;
        return store;
    }
    if ([text hasPrefix:@"\uFEFF"]) text = [text substringFromIndex:1];
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    text = [text stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];

    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    BOOL inFavorite = NO;
    BOOL inExtra = NO;
    NSUInteger i = 0;
    while (i < lines.count) {
        NSString *line = lines[i];
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([trimmed isEqualToString:@"[Favorite]"]) {
            inFavorite = YES;
            inExtra = NO;
            i++;
            continue;
        }
        if ([trimmed isEqualToString:@"[ROOT_FOLDER]"]) {
            inFavorite = NO;
            inExtra = NO;
            i++;
            continue;
        }
        if ([trimmed hasPrefix:@"["] && [trimmed hasSuffix:@"]"]) {
            inFavorite = NO;
            inExtra = YES;
            [store.extraSections addObject:line];
            i++;
            continue;
        }
        if (inExtra) {
            [store.extraSections addObject:line];
            i++;
            continue;
        }
        if (inFavorite) {
            if (trimmed.length == 0) {
                i++;
                continue;
            }
            NSMutableArray<NSString *> *block = [NSMutableArray arrayWithCapacity:16];
            for (NSUInteger k = 0; k < 16; k++) {
                if (i + k < lines.count) {
                    [block addObject:lines[i + k]];
                } else {
                    [block addObject:@""];
                }
            }
            [store.records addObject:[block copy]];
            i += 16;
            continue;
        }
        i++;
    }
    return store;
}

- (NSSet<NSString *> *)systemShortNames {
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (NSArray<NSString *> *rec in self.records) {
        NSString *shortName = [rec[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *listName = rec.count > 8 ? [rec[8] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : @"";
        if (shortName.length > 0 && listName.length == 0) {
            [names addObject:shortName];
        }
    }
    return names;
}

static NSString *SMStripLineBreaks(NSString *s) {
    if (!s) return @"";
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return [out stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
}

- (void)setGame:(SMGame *)game favorite:(BOOL)fav {
    BOOL found = NO;
    for (NSInteger i = (NSInteger)self.records.count - 1; i >= 0; i--) {
        NSArray<NSString *> *rec = self.records[(NSUInteger)i];
        NSString *shortName = [rec[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *listName = rec.count > 8 ? [rec[8] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : @"";
        if ([shortName isEqualToString:game.name] && listName.length == 0) {
            if (!fav) {
                [self.records removeObjectAtIndex:(NSUInteger)i];
            } else {
                found = YES;
            }
        }
    }
    if (fav && !found) {
        NSString *cleanName = SMStripLineBreaks(game.name);
        NSArray<NSString *> *rec = @[
            cleanName,
            SMStripLineBreaks(game.rawTitle ?: game.title),
            SMStripLineBreaks(game.cloneOf),
            SMStripLineBreaks(game.year),
            SMStripLineBreaks(game.manufacturer),
            @"0",
            @"",
            cleanName,
            @"",
            @"",
            @"",
            @"1",
            @"",
            @"",
            @"",
            game.available ? @"1" : @"0"
        ];
        [self.records addObject:rec];
    }
}

- (BOOL)saveToEnv:(SMEnvironment)env {
    if (self.loadFailed) return NO;
    NSMutableString *out = [NSMutableString stringWithString:@"[ROOT_FOLDER]\n[Favorite]\n\n"];
    for (NSArray<NSString *> *rec in self.records) {
        for (NSString *line in rec) {
            [out appendString:SMStripLineBreaks(line)];
            [out appendString:@"\n"];
        }
    }
    if (self.extraSections.count > 0) {
        [out appendString:@"\n"];
        for (NSString *line in self.extraSections) {
            [out appendString:SMStripLineBreaks(line)];
            [out appendString:@"\n"];
        }
    }
    NSString *favPath = [env.dataPath stringByAppendingPathComponent:kFavoritesRelPath];
    NSError *dirErr = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:[favPath stringByDeletingLastPathComponent]
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&dirErr]) {
        return NO;
    }
    NSError *writeErr = nil;
    return [out writeToFile:favPath atomically:YES encoding:NSUTF8StringEncoding error:&writeErr];
}

@end

// ============================================================================
// Custom AppKit views & typed table cell
// ============================================================================

@interface SMFlippedView : NSView
@end
@implementation SMFlippedView
- (BOOL)isFlipped { return YES; }
@end

static BOOL SMURLsContainImportableItem(NSArray<NSURL *> *urls) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSURL *url in urls) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) continue;
        if (isDir) return YES;
        NSString *ext = url.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"zip"] || [ext isEqualToString:@"7z"]) return YES;
    }
    return NO;
}

@interface SMDropContainerView : NSView
@property (nonatomic, copy) BOOL (^onDropURLs)(NSArray<NSURL *> *urls);
@property (nonatomic, strong) NSView *dropOverlay;
@end

@implementation SMDropContainerView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        self.wantsLayer = YES;
        _dropOverlay = [[NSView alloc] init];
        _dropOverlay.wantsLayer = YES;
        _dropOverlay.layer.cornerRadius = 10.0;
        _dropOverlay.layer.borderWidth = 2.0;
        _dropOverlay.layer.borderColor = [NSColor controlAccentColor].CGColor;
        _dropOverlay.layer.backgroundColor = [[NSColor controlAccentColor] colorWithAlphaComponent:0.10].CGColor;
        _dropOverlay.hidden = YES;
        _dropOverlay.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_dropOverlay positioned:NSWindowAbove relativeTo:nil];
        [NSLayoutConstraint activateConstraints:@[
            [_dropOverlay.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
            [_dropOverlay.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
            [_dropOverlay.topAnchor constraintEqualToAnchor:self.topAnchor constant:10],
            [_dropOverlay.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10],
        ]];
    }
    return self;
}

- (void)hideDropOverlay {
    self.dropOverlay.hidden = YES;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSArray<NSURL *> *urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (SMURLsContainImportableItem(urls)) {
        if (self.subviews.lastObject != self.dropOverlay) {
            [self addSubview:self.dropOverlay positioned:NSWindowAbove relativeTo:nil];
        }
        self.dropOverlay.hidden = NO;
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    [self hideDropOverlay];
}

- (void)draggingEnded:(id<NSDraggingInfo>)sender {
    (void)sender;
    [self hideDropOverlay];
}

- (void)concludeDragOperation:(id<NSDraggingInfo>)sender {
    (void)sender;
    [self hideDropOverlay];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    [self hideDropOverlay];
    NSArray<NSURL *> *urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (SMURLsContainImportableItem(urls) && self.onDropURLs) {
        return self.onDropURLs(urls);
    }
    return NO;
}

@end

@interface SMGameRowView : NSTableRowView
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, copy) void (^onHoverChanged)(SMGameRowView *rowView, BOOL entered);
@end

@implementation SMGameRowView

- (void)prepareForReuse {
    [super prepareForReuse];
    self.hovered = NO;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) {
        [self removeTrackingArea:ta];
    }
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                                          owner:self
                                                       userInfo:nil];
    [self addTrackingArea:area];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    if (self.onHoverChanged) self.onHoverChanged(self, YES);
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    if (self.onHoverChanged) self.onHoverChanged(self, NO);
}

- (void)drawBackgroundInRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.selected || !self.hovered) return;
    NSRect inset = NSInsetRect(self.bounds, 16, 2);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:inset xRadius:7 yRadius:7];
    [[NSColor colorWithWhite:1.0 alpha:0.045] setFill];
    [path fill];
}

- (void)drawSelectionInRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleNone) return;
    NSRect inset = NSInsetRect(self.bounds, 16, 2);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:inset xRadius:7 yRadius:7];
    NSColor *fill = self.emphasized
        ? [[NSColor selectedContentBackgroundColor] colorWithAlphaComponent:0.45]
        : [NSColor colorWithWhite:1.0 alpha:0.09];
    [fill setFill];
    [path fill];
}

@end

@interface SMGameCellView : NSTableCellView
@property (nonatomic, strong) NSView *dotView;
@property (nonatomic, strong) NSImageView *snapshotView;
@property (nonatomic, strong) NSStackView *textStack;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subLabel;
@property (nonatomic, strong) NSView *loopBadge;
@property (nonatomic, strong) NSButton *favBtn;
@property (nonatomic, strong) NSButton *playBtn;
@property (nonatomic, strong) NSTextField *missingLabel;
@property (nonatomic, strong) NSLayoutConstraint *textLeadingToDot;
@property (nonatomic, strong) NSLayoutConstraint *dotLeadingToCell;
@property (nonatomic, strong) NSLayoutConstraint *dotLeadingToSnapshot;
@property (nonatomic, strong) NSLayoutConstraint *textTrailingToBadge;
@property (nonatomic, strong) NSLayoutConstraint *textTrailingToFav;
@end

@implementation SMGameCellView
@end

@interface SMTableView : NSTableView
@property (nonatomic, copy) void (^onReturnKey)(void);
@property (nonatomic, copy) void (^onToggleFavoriteKey)(void);
@end

@implementation SMTableView
- (void)keyDown:(NSEvent *)event {
    unichar ch = event.charactersIgnoringModifiers.length > 0 ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if (ch == NSCarriageReturnCharacter || ch == NSEnterCharacter) {
        if (self.onReturnKey) {
            self.onReturnKey();
            return;
        }
    }
    if ((event.modifierFlags & NSEventModifierFlagCommand) && (ch == 'd' || ch == 'D')) {
        if (self.onToggleFavoriteKey) {
            self.onToggleFavoriteKey();
            return;
        }
    }
    [super keyDown:event];
}
@end

@interface SMSidebarButtonCell : NSButtonCell
@end
@implementation SMSidebarButtonCell
- (NSRect)imageRectForBounds:(NSRect)rect {
    NSRect r = [super imageRectForBounds:rect];
    r.origin.x = 10.0;
    return r;
}
- (NSRect)titleRectForBounds:(NSRect)rect {
    NSRect r = [super titleRectForBounds:rect];
    r.origin.x = 34.0;
    r.size.width = MAX(0.0, rect.size.width - 42.0);
    return r;
}
@end

@interface SMSidebarFilterRow : NSControl
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *countLabel;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, assign) BOOL windowEmphasized;
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL pressed;
@end

@implementation SMSidebarFilterRow

- (instancetype)initWithTitle:(NSString *)title symbol:(NSString *)symbolName tag:(NSInteger)tag target:(id)target action:(SEL)action {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.tag = tag;
        self.target = target;
        self.action = action;
        self.enabled = YES;
        self.windowEmphasized = YES;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 7.0;
        self.translatesAutoresizingMaskIntoConstraints = NO;

        _iconView = [[NSImageView alloc] init];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12 weight:NSFontWeightMedium];
        _iconView.image = [[NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:title] imageWithSymbolConfiguration:cfg];
        [self addSubview:_iconView];

        _titleLabel = [NSTextField labelWithString:title];
        _titleLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_titleLabel];

        _countLabel = [NSTextField labelWithString:@"0"];
        _countLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        _countLabel.alignment = NSTextAlignmentRight;
        _countLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_countLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:16],
            [_iconView.heightAnchor constraintEqualToConstant:16],

            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:34],
            [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_countLabel.leadingAnchor constant:-6],

            [_countLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
            [_countLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
        [self updateAppearance];
    }
    return self;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) {
        [self removeTrackingArea:ta];
    }
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow)
                                                          owner:self
                                                       userInfo:nil];
    [self addTrackingArea:area];
}

- (void)updateAppearance {
    if (self.selected) {
        NSColor *bg = self.windowEmphasized
            ? [[NSColor controlAccentColor] colorWithAlphaComponent:0.42]
            : [NSColor colorWithWhite:1.0 alpha:0.12];
        self.layer.backgroundColor = bg.CGColor;
        self.iconView.contentTintColor = [NSColor whiteColor];
        self.titleLabel.textColor = [NSColor whiteColor];
        self.countLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.88];
    } else {
        NSColor *bg = self.pressed
            ? [NSColor colorWithWhite:1.0 alpha:0.10]
            : (self.hovered ? [NSColor colorWithWhite:1.0 alpha:0.06] : [NSColor clearColor]);
        self.layer.backgroundColor = bg.CGColor;
        self.iconView.contentTintColor = [NSColor secondaryLabelColor];
        self.titleLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.85];
        self.countLabel.textColor = [NSColor colorWithWhite:1.0 alpha:0.55];
    }
}

- (void)setSelected:(BOOL)selected {
    _selected = selected;
    [self updateAppearance];
}

- (void)setWindowEmphasized:(BOOL)windowEmphasized {
    _windowEmphasized = windowEmphasized;
    [self updateAppearance];
}

- (void)mouseEntered:(NSEvent *)event { (void)event; self.hovered = YES; [self updateAppearance]; }
- (void)mouseExited:(NSEvent *)event { (void)event; self.hovered = NO; self.pressed = NO; [self updateAppearance]; }

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (!self.enabled) return;
    self.pressed = YES;
    [self updateAppearance];
}

- (void)mouseUp:(NSEvent *)event {
    if (!self.enabled) return;
    BOOL inside = NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.bounds);
    self.pressed = NO;
    [self updateAppearance];
    if (inside) {
        [self sendAction:self.action to:self.target];
    }
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:7 yRadius:7] fill];
}

- (NSRect)focusRingMaskBounds {
    return self.bounds;
}

- (void)keyDown:(NSEvent *)event {
    unichar ch = event.charactersIgnoringModifiers.length > 0 ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if (ch == NSCarriageReturnCharacter || ch == NSEnterCharacter || ch == ' ') {
        if (self.enabled) [self sendAction:self.action to:self.target];
        return;
    }
    [super keyDown:event];
}

- (void)clearHoverAndPress {
    if (self.hovered || self.pressed) {
        self.hovered = NO;
        self.pressed = NO;
        [self updateAppearance];
    }
}

- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityButtonRole; }
- (NSString *)accessibilityLabel {
    NSInteger count = self.countLabel.stringValue.integerValue;
    return [NSString stringWithFormat:@"%@, %@ %@", self.titleLabel.stringValue, self.countLabel.stringValue, count == 1 ? @"game" : @"games"];
}
- (id)accessibilityValue { return self.selected ? @"selected" : @"not selected"; }
- (BOOL)accessibilityPerformPress {
    if (!self.enabled) return NO;
    [self sendAction:self.action to:self.target];
    return YES;
}

@end

@interface SMSidebarLinkButton : NSButton
@property (nonatomic, assign) BOOL hovered;
@end

@implementation SMSidebarLinkButton

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) {
        [self removeTrackingArea:ta];
    }
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow)
                                                          owner:self
                                                       userInfo:nil];
    [self addTrackingArea:area];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    self.hovered = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.06].CGColor;
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.hovered = NO;
    self.layer.backgroundColor = [NSColor clearColor].CGColor;
}

- (void)clearHover {
    if (self.hovered) {
        self.hovered = NO;
        self.layer.backgroundColor = [NSColor clearColor].CGColor;
    }
}

@end

static NSButton *SMMakeSidebarLinkButton(NSString *title, NSString *symbolName, NSColor *tint, id target, SEL action) {
    SMSidebarLinkButton *btn = [[SMSidebarLinkButton alloc] initWithFrame:NSZeroRect];
    btn.cell = [[SMSidebarButtonCell alloc] initTextCell:title];
    btn.title = title;
    btn.target = target;
    btn.action = action;
    btn.bordered = NO;
    btn.alignment = NSTextAlignmentLeft;
    btn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    btn.imagePosition = NSImageLeading;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:11.5 weight:NSFontWeightMedium];
    btn.image = [[NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:title] imageWithSymbolConfiguration:cfg];
    btn.contentTintColor = tint ?: [NSColor colorWithWhite:1.0 alpha:0.80];
    btn.wantsLayer = YES;
    btn.layer.cornerRadius = 6.0;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    return btn;
}

static NSButton *SMMakeActionButton(NSString *title, NSString *symbolName, id target, SEL action) {
    NSButton *btn = [NSButton buttonWithTitle:title target:target action:action];
    btn.bezelStyle = NSBezelStyleRounded;
    btn.controlSize = NSControlSizeSmall;
    btn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    btn.imagePosition = NSImageLeading;
    if (symbolName.length > 0) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightMedium];
        btn.image = [[NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:title] imageWithSymbolConfiguration:cfg];
    }
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    return btn;
}

static NSTextField *SMMakeLabel(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

// ============================================================================
// App delegate / main window controller
// ============================================================================

typedef NS_ENUM(NSInteger, SMFilterMode) {
    SMFilterAvailable = 0,
    SMFilterFavorites = 1,
    SMFilterLoop2 = 2,
    SMFilterAll = 3,
    SMFilterRecent = 4,
};

@interface SMAppDelegate : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate, NSMenuItemValidation, NSMenuDelegate>
@property (nonatomic, assign) SMEnvironment env;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) SMTableView *tableView;
@property (nonatomic, strong) NSScrollView *tableScrollView;
@property (nonatomic, strong) NSTextField *viewTitleLabel;
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSButton *showClonesCheck;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *shortcutHintLabel;
@property (nonatomic, strong) NSView *emptyBanner;
@property (nonatomic, strong) NSButton *browseAllBannerButton;
@property (nonatomic, strong) NSLayoutConstraint *emptyBannerHeight;
@property (nonatomic, strong) NSLayoutConstraint *emptyBannerTopGap;
@property (nonatomic, strong) NSView *emptyStateView;
@property (nonatomic, strong) NSTextField *emptyStateTitle;
@property (nonatomic, strong) NSTextField *emptyStateDetail;
@property (nonatomic, strong) NSButton *emptyStateAction;
@property (nonatomic, strong) NSProgressIndicator *loadingSpinner;
@property (nonatomic, strong) NSMutableArray<SMSidebarFilterRow *> *filterRows;
@property (nonatomic, strong) NSArray<SMSidebarLinkButton *> *sidebarLinkButtons;
@property (nonatomic, strong) NSLayoutConstraint *searchTrailingToClones;
@property (nonatomic, strong) NSLayoutConstraint *searchTrailingToRefresh;
@property (nonatomic, strong) NSPopUpButton *displayPopup;
@property (nonatomic, strong) NSPopUpButton *visualPopup;
@property (nonatomic, strong) NSPopUpButton *audioLatencyPopup;
@property (nonatomic, strong) NSButton *integerScaleCheck;
@property (nonatomic, strong) NSButton *lowLatencyCheck;
@property (nonatomic, strong) NSButton *skipInfoCheck;
@property (nonatomic, strong) NSButton *singleClickCheck;
@property (nonatomic, strong) NSMenuItem *ctxPlayItem;
@property (nonatomic, strong) NSMenuItem *ctxFavItem;
@property (nonatomic, strong) NSMenuItem *ctxCopyItem;
@property (nonatomic, strong) NSMenuItem *ctxRevealItem;

@property (nonatomic, strong) SMFavoritesStore *favoritesStore;
@property (nonatomic, strong) NSMutableArray<SMGame *> *allGames;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SMGame *> *gamesByName;
@property (nonatomic, strong) NSSet<NSString *> *biosNames;
@property (nonatomic, strong) NSSet<NSString *> *ownedRomArchives;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *romVerificationIssues;
@property (nonatomic, strong) NSMutableArray<SMGame *> *filteredGames;
@property (nonatomic, strong) NSMutableArray<NSString *> *recentNames;
@property (nonatomic, strong) NSMutableDictionary *settings;
@property (nonatomic, assign) SMFilterMode filterMode;
@property (nonatomic, assign) BOOL userSelectedFilter;
@property (nonatomic, assign) BOOL isLoadingCatalog;
@property (nonatomic, assign) NSUInteger rescanGeneration;
@property (nonatomic, strong) NSTask *activeGameTask;
@property (nonatomic, assign) BOOL userTerminatedGame;
@property (nonatomic, assign) NSInteger hoveredRow;
@property (nonatomic, assign) NSInteger snapshotSelectedRow;
- (void)beginRomVerificationForGeneration:(NSUInteger)generation;
- (void)linkRomURLs:(NSArray<NSURL *> *)urls previousPlayable:(NSUInteger)previousPlayable;
- (void)copyRomURLs:(NSArray<NSURL *> *)urls previousPlayable:(NSUInteger)previousPlayable;
@end

@implementation SMAppDelegate

- (instancetype)initWithEnvironment:(SMEnvironment)env {
    if ((self = [super init])) {
        _env = env;
        _allGames = [NSMutableArray array];
        _gamesByName = [NSMutableDictionary dictionary];
        _biosNames = [NSSet set];
        _ownedRomArchives = [NSSet set];
        _filteredGames = [NSMutableArray array];
        _recentNames = [NSMutableArray array];
        _filterRows = [NSMutableArray array];
        _settings = [NSMutableDictionary dictionary];
        _filterMode = SMFilterAvailable;
        _hoveredRow = -1;
        _snapshotSelectedRow = -1;
    }
    return self;
}

#pragma mark - Settings (strictly type-checked)

- (NSString *)settingsPath {
    return [self.env.dataPath stringByAppendingPathComponent:kSettingsFileName];
}

- (void)loadSettings {
    NSMutableDictionary *defaults = [@{
        @"display": @"windowed",
        @"visual": @"nimitz_crt",
        @"integerScale": @NO,
        @"lowLatency": @YES,
        @"skipWarnings": @NO,
        @"singleClickLaunch": @NO,
        @"audioLatency": @2,
        @"showClones": @NO,
        @"recent": @[],
    } mutableCopy];

    NSData *data = [NSData dataWithContentsOfFile:[self settingsPath]];
    if (data) {
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)parsed;
            for (NSString *key in @[@"display", @"visual"]) {
                if ([dict[key] isKindOfClass:[NSString class]]) defaults[key] = dict[key];
            }
            for (NSString *key in @[@"integerScale", @"lowLatency", @"skipWarnings", @"singleClickLaunch", @"showClones", @"audioLatency"]) {
                if ([dict[key] isKindOfClass:[NSNumber class]]) defaults[key] = dict[key];
            }
            if ([dict[@"recent"] isKindOfClass:[NSArray class]]) {
                NSMutableArray<NSString *> *cleanRecent = [NSMutableArray array];
                for (id item in (NSArray *)dict[@"recent"]) {
                    if ([item isKindOfClass:[NSString class]] && [item length] > 0) {
                        [cleanRecent addObject:item];
                    }
                }
                defaults[@"recent"] = cleanRecent;
            }
        }
    }
    self.settings = defaults;
    self.recentNames = [NSMutableArray arrayWithArray:(NSArray *)defaults[@"recent"]];
}

- (void)saveSettings {
    self.settings[@"recent"] = self.recentNames;
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.settings
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (data) {
        [data writeToFile:[self settingsPath] atomically:YES];
    }
}

- (NSArray<NSString *> *)launchArgsForGame:(NSString *)romName {
    NSMutableArray<NSString *> *args = [SMBaseMameArgs(self.env, YES) mutableCopy];

    NSString *display = self.settings[@"display"];
    if ([display isEqualToString:@"fullscreen"]) {
        [args addObject:@"-nowindow"];
    } else {
        [args addObjectsFromArray:@[@"-window", @"-maximize"]];
    }

    NSString *visual = self.settings[@"visual"];
    NSDictionary *selected = nil;
    for (NSDictionary *preset in SMVisualPresets()) {
        if ([visual isEqual:preset[@"id"]] && SMPresetAvailable(self.env, preset)) {
            selected = preset;
            break;
        }
    }
    if (selected[@"glsl"]) {
        [args addObjectsFromArray:@[
            @"-video", @"opengl", @"-gl_glsl", @"-gl_glsl_filter", @"0",
            @"-glsl_shader_mame0", SMFindShaderBase(self.env, selected[@"glsl"]), @"-nofilter"
        ]];
    } else if (selected[@"chain"]) {
        [args addObjectsFromArray:@[@"-video", @"bgfx", @"-bgfx_backend", @"metal",
                                    @"-bgfx_screen_chains", selected[@"chain"], @"-nofilter"]];
    } else if (![visual isEqualToString:@"custom"]) {
        [args addObjectsFromArray:@[@"-video", @"opengl", @"-nogl_glsl", @"-nofilter"]];
    }

    if ([self.settings[@"integerScale"] boolValue]) {
        [args addObjectsFromArray:@[@"-nounevenstretch", @"-noautostretchxy", @"-nounevenstretchx", @"-nounevenstretchy", @"-nointoverscan"]];
    }
    [args addObject:([self.settings[@"lowLatency"] boolValue] ? @"-lowlatency" : @"-nolowlatency")];

    NSInteger audioLat = [self.settings[@"audioLatency"] integerValue];
    if (audioLat >= 1 && audioLat <= 5) {
        [args addObjectsFromArray:@[@"-audio_latency", [NSString stringWithFormat:@"%ld", (long)audioLat]]];
    }
    [args addObject:([self.settings[@"skipWarnings"] boolValue] ? @"-skip_gameinfo" : @"-noskip_gameinfo")];
    [args addObject:romName];
    return args;
}

#pragma mark - Catalog & ROM scanning

- (NSString *)binaryStamp {
    NSError *err = nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:self.env.mameBinaryPath error:&err];
    if (!attrs) return nil;
    unsigned long long size = [attrs fileSize];
    double mtime = [[attrs fileModificationDate] timeIntervalSince1970];
    return [NSString stringWithFormat:@"v2-%llu-%.6f", size, mtime];
}

- (NSDictionary *)loadOrBuildCatalogPayload {
    NSString *cachePath = [[self.env.dataPath stringByAppendingPathComponent:@"cache"]
                           stringByAppendingPathComponent:kCatalogCacheName];
    NSString *stamp = [self binaryStamp];

    NSData *cached = [NSData dataWithContentsOfFile:cachePath];
    if (cached && stamp.length > 0) {
        id obj = [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]] &&
            [obj[@"stamp"] isEqualToString:stamp] &&
            [obj[@"machines"] isKindOfClass:[NSArray class]] &&
            [obj[@"bios"] isKindOfClass:[NSArray class]]) {
            return (NSDictionary *)obj;
        }
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:self.env.mameBinaryPath];
    task.currentDirectoryURL = [NSURL fileURLWithPath:self.env.dataPath];
    task.arguments = @[@"-listxml"];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    // Avoid deadlocking on an undrained stderr pipe.
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        return nil;
    }
    NSData *xmlData = [[outPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationReason != NSTaskTerminationReasonExit ||
        task.terminationStatus != 0 ||
        xmlData.length == 0) {
        return nil;
    }

    SMCatalogXMLParser *delegate = [[SMCatalogXMLParser alloc] init];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xmlData];
    parser.delegate = delegate;
    if (![parser parse] || delegate.machines.count == 0) {
        return nil;
    }

    if (stamp.length > 0) {
        NSDictionary *payloadWithStamp = @{
            @"stamp": stamp,
            @"machines": delegate.machines,
            @"bios": delegate.biosNames
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:payloadWithStamp options:0 error:nil];
        if (json) {
            [json writeToFile:cachePath atomically:YES];
        }
        return payloadWithStamp;
    }
    return @{
        @"machines": delegate.machines,
        @"bios": delegate.biosNames
    };
}

- (NSSet<NSString *> *)scanOwnedRomArchives {
    NSMutableSet<NSString *> *owned = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in SMReadRomPaths(self.env)) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) continue;
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *entry in entries) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *ext = entry.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"zip"] && ![ext isEqualToString:@"7z"]) continue;
            NSURL *url = [[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:entry]] URLByResolvingSymlinksInPath];
            NSNumber *isReg = nil;
            NSNumber *sizeNum = nil;
            if ([url getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] && isReg.boolValue &&
                [url getResourceValue:&sizeNum forKey:NSURLFileSizeKey error:nil] && sizeNum.unsignedLongLongValue > kMinRealRomBytes) {
                [owned addObject:entry.stringByDeletingPathExtension.lowercaseString];
            }
        }
    }
    return owned;
}

- (NSDictionary *)romArchiveInventoryForEnvironment:(SMEnvironment)env {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *archives = [NSMutableArray array];
    for (NSString *dir in SMReadRomPaths(env)) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) continue;
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *entry in entries) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *ext = entry.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"zip"] && ![ext isEqualToString:@"7z"]) continue;
            NSURL *url = [[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:entry]] URLByResolvingSymlinksInPath];
            NSNumber *isRegular = nil;
            if (![url getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil] || !isRegular.boolValue) continue;
            NSDictionary *attributes = [fm attributesOfItemAtPath:url.path error:nil];
            unsigned long long size = [attributes fileSize];
            NSString *name = entry.stringByDeletingPathExtension.lowercaseString;
            NSString *path = url.path.stringByStandardizingPath;
            [archives addObject:@{
                @"name": name,
                @"path": path,
                @"size": @(size),
                @"mtime": @([[attributes fileModificationDate] timeIntervalSince1970])
            }];
        }
    }
    [archives sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"path"] compare:b[@"path"]];
    }];
    return @{@"archives": archives};
}

- (NSString *)romVerificationIssueForGame:(SMGame *)game {
    if (!game.available || !self.romVerificationIssues) return nil;
    NSString *cursor = game.name;
    NSInteger guard = 0;
    while (cursor.length > 0 && guard < 8) {
        NSString *name = cursor.lowercaseString;
        NSString *issue = self.romVerificationIssues[name];
        if (issue.length > 0) return issue;
        if ([self.ownedRomArchives containsObject:name]) {
            return nil;
        }
        SMGame *parent = self.gamesByName[cursor];
        if (!parent) break;
        cursor = parent.cloneOf.length > 0 ? parent.cloneOf : parent.romOf;
        guard++;
    }
    return nil;
}

- (void)beginRomVerificationForGeneration:(NSUInteger)generation {
    SMEnvironment env = self.env;
    NSMutableArray<NSString *> *availableNames = [NSMutableArray array];
    for (SMGame *game in self.allGames) {
        if (game.available) [availableNames addObject:game.name.lowercaseString];
    }
    [availableNames sortUsingSelector:@selector(compare:)];
    NSArray<NSString *> *namesToVerify = [availableNames copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *inventory = [weakSelf romArchiveInventoryForEnvironment:env];
        NSArray<NSDictionary *> *archives = inventory[@"archives"] ?: @[];
        NSArray<NSString *> *romPaths = SMReadRomPaths(env);
        NSString *stamp = [weakSelf binaryStamp] ?: @"";
        NSMutableArray<NSString *> *normalizedRomPaths = [NSMutableArray arrayWithCapacity:romPaths.count];
        for (NSString *path in romPaths) [normalizedRomPaths addObject:path.stringByStandardizingPath];
        NSDictionary *fingerprint = @{
            @"binary": stamp,
            @"rompaths": normalizedRomPaths,
            @"archives": archives,
            @"available": namesToVerify
        };
        NSData *fingerprintData = [NSJSONSerialization dataWithJSONObject:fingerprint options:NSJSONWritingSortedKeys error:nil];
        NSString *cacheKey = [fingerprintData base64EncodedStringWithOptions:0] ?: @"";
        NSString *cachePath = [[env.dataPath stringByAppendingPathComponent:@"cache"] stringByAppendingPathComponent:@"rom-verify.json"];
        NSData *cacheData = [NSData dataWithContentsOfFile:cachePath];
        id cachedObject = cacheData ? [NSJSONSerialization JSONObjectWithData:cacheData options:0 error:nil] : nil;
        NSDictionary *issues = nil;
        BOOL cacheHit = NO;
        BOOL cacheable = stamp.length > 0;
        if ([cachedObject isKindOfClass:[NSDictionary class]] &&
            [cachedObject[@"key"] isEqualToString:cacheKey] &&
            [cachedObject[@"issues"] isKindOfClass:[NSDictionary class]]) {
            issues = cachedObject[@"issues"];
            cacheHit = YES;
        }

        NSArray<NSString *> *names = namesToVerify;
        if (!issues && names.count > 0) {
            NSTask *task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:env.mameBinaryPath];
            task.currentDirectoryURL = [NSURL fileURLWithPath:env.dataPath];
            NSMutableArray<NSString *> *args = [SMBaseMameArgs(env, NO) mutableCopy];
            [args addObjectsFromArray:@[@"-rompath", [romPaths componentsJoinedByString:@";"], @"-verifyroms"]];
            [args addObjectsFromArray:names];
            task.arguments = args;

            NSPipe *outputPipe = [NSPipe pipe];
            task.standardOutput = outputPipe;
            task.standardError = outputPipe;
            NSError *launchError = nil;
            if ([task launchAndReturnError:&launchError]) {
                NSData *outputData = [outputPipe.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
                NSString *output = [[NSString alloc] initWithData:outputData encoding:NSUTF8StringEncoding];
                if (!output) output = [[NSString alloc] initWithData:outputData encoding:NSISOLatin1StringEncoding];
                NSMutableDictionary *parsed = [SMParseRomVerificationOutput(output ?: @"") mutableCopy];
                if (!parsed) parsed = [NSMutableDictionary dictionary];
                if (task.terminationReason != NSTaskTerminationReasonExit) {
                    for (NSString *name in names) parsed[name] = @"ROM verification did not finish";
                    cacheable = NO;
                } else if (parsed.count == 0) {
                    for (NSString *name in names) parsed[name] = @"Could not parse ROM verification output";
                    cacheable = NO;
                }
                for (NSString *name in names) {
                    if ([parsed[name] isEqualToString:@""]) [parsed removeObjectForKey:name];
                }
                issues = parsed;
            } else {
                cacheable = NO;
                NSMutableDictionary *failed = [NSMutableDictionary dictionary];
                for (NSString *name in names) {
                    failed[name] = launchError.localizedDescription ?: @"ROM verification could not start";
                }
                issues = failed;
            }
        }
        if (!issues) issues = @{};

        if (!cacheHit && cacheable && fingerprintData.length > 0) {
            NSDictionary *cachePayload = @{@"key": cacheKey, @"issues": issues};
            NSData *json = [NSJSONSerialization dataWithJSONObject:cachePayload options:0 error:nil];
            if (json) {
                [[NSFileManager defaultManager] createDirectoryAtPath:[cachePath stringByDeletingLastPathComponent]
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
                [json writeToFile:cachePath atomically:YES];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.rescanGeneration) return;
            self.romVerificationIssues = issues;
            [self.tableView reloadData];
            NSUInteger incomplete = issues.count;
            if (incomplete > 0) {
                [self updateStatusLine:[NSString stringWithFormat:@"ROM verification found %lu incomplete set%@", (unsigned long)incomplete, incomplete == 1 ? @"" : @"s"]];
            }
        });
    });
}

- (BOOL)isRomAvailableForGame:(SMGame *)game ownedArchives:(NSSet<NSString *> *)owned {
    if ([owned containsObject:game.name.lowercaseString]) return YES;
    // Walk cloneof (and non-BIOS romof) ancestors so Loop 2 hacks and merged clones unlock when parent ROM exists.
    NSString *cursor = game.cloneOf.length > 0 ? game.cloneOf : game.romOf;
    NSInteger guard = 0;
    while (cursor.length > 0 && guard < 8) {
        if ([self.biosNames containsObject:cursor]) return NO;
        if ([owned containsObject:cursor.lowercaseString]) return YES;
        SMGame *parent = self.gamesByName[cursor];
        if (!parent) break;
        cursor = parent.cloneOf.length > 0 ? parent.cloneOf : parent.romOf;
        guard++;
    }
    return NO;
}

- (void)loadCatalogAsyncWithInitialSelection:(BOOL)pickInitial {
    self.isLoadingCatalog = YES;
    [self.loadingSpinner startAnimation:nil];
    self.loadingSpinner.hidden = NO;
    [self updateEmptyStateView];

    SMEnvironment env = self.env;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *payload = [weakSelf loadOrBuildCatalogPayload];
        SMFavoritesStore *favStore = [SMFavoritesStore loadFromEnv:env];
        NSSet<NSString *> *owned = [weakSelf scanOwnedRomArchives];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.isLoadingCatalog = NO;
            [self.loadingSpinner stopAnimation:nil];
            self.loadingSpinner.hidden = YES;
            self.favoritesStore = favStore;
            [self applyCatalogPayload:payload ownedArchives:owned pickInitial:pickInitial];
        });
    });
}

- (void)applyCatalogPayload:(NSDictionary *)payload ownedArchives:(NSSet<NSString *> *)owned pickInitial:(BOOL)pickInitial {
    NSArray<NSDictionary *> *raw = payload[@"machines"] ?: @[];
    self.biosNames = [NSSet setWithArray:(payload[@"bios"] ?: @[])];
    self.ownedRomArchives = owned;
    self.romVerificationIssues = nil;
    NSUInteger verificationGeneration = ++self.rescanGeneration;
    NSSet<NSString *> *favs = [self.favoritesStore systemShortNames] ?: [NSSet set];

    [self.allGames removeAllObjects];
    [self.gamesByName removeAllObjects];

    for (NSDictionary *d in raw) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        SMGame *g = [[SMGame alloc] init];
        g.name = d[@"name"] ?: @"";
        g.rawTitle = d[@"desc"] ?: g.name;
        g.year = d[@"year"] ?: @"";
        g.manufacturer = d[@"mfg"] ?: @"";
        g.cloneOf = d[@"cloneof"] ?: @"";
        g.romOf = d[@"romof"] ?: @"";
        g.sourceFile = d[@"src"] ?: @"";
        g.vertical = [d[@"vertical"] boolValue];
        g.loop2 = SMIsLoop2Hack(g.rawTitle, g.manufacturer);
        g.title = SMCleanDisplayTitle(g.rawTitle, g.loop2);
        g.displayManufacturer = g.manufacturer;
        g.favorite = [favs containsObject:g.name];
        [self.allGames addObject:g];
        self.gamesByName[g.name] = g;
    }

    NSUInteger availableCount = 0;
    for (SMGame *g in self.allGames) {
        // Inherit real developer/publisher from parent for any hack set (Loop 2, Arrange, etc.).
        if ([g.manufacturer.lowercaseString hasPrefix:@"hack"]) {
            NSString *cursor = g.cloneOf.length > 0 ? g.cloneOf : g.romOf;
            NSInteger guard = 0;
            while (cursor.length > 0 && guard < 8) {
                if ([self.biosNames containsObject:cursor]) break;
                SMGame *parent = self.gamesByName[cursor];
                if (!parent) break;
                if (parent.manufacturer.length > 0 && ![parent.manufacturer.lowercaseString hasPrefix:@"hack"]) {
                    g.displayManufacturer = parent.manufacturer;
                    break;
                }
                cursor = parent.cloneOf.length > 0 ? parent.cloneOf : parent.romOf;
                guard++;
            }
        }
        g.searchBlob = [[NSString stringWithFormat:@"%@ %@ %@ %@ %@ %@ %@",
                         g.title, g.rawTitle, g.name, g.year, g.manufacturer, g.displayManufacturer, g.sourceFile] lowercaseString];
        g.available = [self isRomAvailableForGame:g ownedArchives:owned];
        if (g.available) availableCount++;
    }

    // Sort alphabetically by clean title, putting parent sets ahead of clones/hacks on tie.
    [self.allGames sortUsingComparator:^NSComparisonResult(SMGame *a, SMGame *b) {
        NSComparisonResult cmp = [a.title localizedCaseInsensitiveCompare:b.title];
        if (cmp != NSOrderedSame) return cmp;
        BOOL aParent = (a.cloneOf.length == 0);
        BOOL bParent = (b.cloneOf.length == 0);
        if (aParent != bParent) return aParent ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];

    if (pickInitial && !self.userSelectedFilter) {
        self.filterMode = (availableCount > 0) ? SMFilterAvailable : SMFilterLoop2;
    }

    [self updateFilterCounts];
    [self updateEmptyBannerWithAvailableCount:availableCount];
    [self applyFiltersResettingSelection:YES];
    [self beginRomVerificationForGeneration:verificationGeneration];
}

- (void)rescanAvailabilityAndFavorites {
    [self rescanAvailabilityAndFavoritesWithCompletion:nil];
}

- (void)rescanAvailabilityAndFavoritesWithCompletion:(void (^)(NSUInteger availableCount))completion {
    SMEnvironment env = self.env;
    NSUInteger gen = ++self.rescanGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SMFavoritesStore *favStore = [SMFavoritesStore loadFromEnv:env];
        NSSet<NSString *> *favs = [favStore systemShortNames];
        NSSet<NSString *> *owned = [weakSelf scanOwnedRomArchives];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || gen != self.rescanGeneration) return;
            self.favoritesStore = favStore;
            self.ownedRomArchives = owned;
            self.romVerificationIssues = nil;
            NSUInteger availableCount = 0;
            for (SMGame *g in self.allGames) {
                g.favorite = [favs containsObject:g.name];
                g.available = [self isRomAvailableForGame:g ownedArchives:owned];
                if (g.available) availableCount++;
            }
            if (!self.userSelectedFilter && availableCount > 0 && self.filterMode == SMFilterLoop2) {
                self.filterMode = SMFilterAvailable;
            }
            [self updateFilterCounts];
            [self updateEmptyBannerWithAvailableCount:availableCount];
            [self applyFiltersResettingSelection:NO];
            [self beginRomVerificationForGeneration:gen];
            if (completion) completion(availableCount);
        });
    });
}

- (NSString *)currentViewTitle {
    switch (self.filterMode) {
        case SMFilterAvailable: return @"Available";
        case SMFilterFavorites: return @"Favorites";
        case SMFilterLoop2: return @"Loop 2";
        case SMFilterAll: return @"All Games";
        case SMFilterRecent: return @"Recent";
    }
    return @"Library";
}

+ (NSSet<NSString *> *)featuredCloneNames {
    static NSSet<NSString *> *sFeatured = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sFeatured = [NSSet setWithArray:@[
            @"batriderj", @"bbakraidj", @"batsugunsp", @"ddpdojblk",
            @"progearj", @"gradius", @"gradius2", @"vfive", @"gokuparo"
        ]];
    });
    return sFeatured;
}

- (BOOL)isCloneHidden:(SMGame *)game inMode:(SMFilterMode)mode {
    BOOL showClones = [self.settings[@"showClones"] boolValue];
    if (showClones || game.cloneOf.length == 0 || game.loop2) return NO;
    // Keep community arrange hacks and headline ShmupMAME 6.0 / Loop-2 parent sets visible.
    if ([game.manufacturer.lowercaseString hasPrefix:@"hack"]) return NO;
    if ([[SMAppDelegate featuredCloneNames] containsObject:game.name]) return NO;
    if (mode == SMFilterAll) return YES;
    if (mode == SMFilterAvailable) {
        // Hide regional/revision/bootleg clones in Available when their parent set is also available.
        SMGame *parent = self.gamesByName[game.cloneOf];
        return (parent != nil && parent.available);
    }
    return NO;
}

- (void)updateFilterCounts {
    NSUInteger avail = 0, fav = 0, loop2 = 0, allParents = 0, recent = 0;
    for (SMGame *g in self.allGames) {
        if (g.available && ![self isCloneHidden:g inMode:SMFilterAvailable]) avail++;
        if (g.favorite) fav++;
        if (g.loop2) loop2++;
        if (![self isCloneHidden:g inMode:SMFilterAll]) allParents++;
    }
    for (NSString *rn in self.recentNames) {
        if (self.gamesByName[rn]) recent++;
    }
    NSArray<NSNumber *> *counts = @[@(avail), @(fav), @(loop2), @(allParents), @(recent)];
    for (NSUInteger i = 0; i < self.filterRows.count && i < counts.count; i++) {
        SMSidebarFilterRow *row = self.filterRows[i];
        row.countLabel.stringValue = [NSString stringWithFormat:@"%lu", counts[i].unsignedLongValue];
        row.selected = ((NSInteger)i == (NSInteger)self.filterMode);
    }
    self.viewTitleLabel.stringValue = [self currentViewTitle];
    BOOL showClonesToggle = (self.filterMode == SMFilterAll || self.filterMode == SMFilterAvailable);
    self.showClonesCheck.hidden = !showClonesToggle;
    self.searchTrailingToClones.active = showClonesToggle;
    self.searchTrailingToRefresh.active = !showClonesToggle;
}

- (void)updateEmptyBannerWithAvailableCount:(NSUInteger)availableCount {
    BOOL show = (!self.isLoadingCatalog && self.allGames.count > 0 && availableCount == 0);
    self.emptyBanner.hidden = !show;
    self.emptyBannerHeight.constant = show ? 44.0 : 0.0;
    self.emptyBannerTopGap.constant = show ? 8.0 : 0.0;
}

- (void)updateEmptyStateView {
    if (self.isLoadingCatalog) {
        self.emptyStateView.hidden = NO;
        self.tableScrollView.hidden = YES;
        self.emptyStateTitle.stringValue = @"Loading game catalog…";
        self.emptyStateDetail.stringValue = [NSString stringWithFormat:@"Indexing supported %@ sets (cached after first launch).", SMAppDisplayName()];
        self.emptyStateAction.hidden = YES;
        return;
    }
    if (self.allGames.count == 0) {
        self.emptyStateView.hidden = NO;
        self.tableScrollView.hidden = YES;
        self.emptyStateTitle.stringValue = @"Could not read game catalog";
        self.emptyStateDetail.stringValue = @"shmupmame-bin -listxml failed. Try refreshing or check the app installation.";
        self.emptyStateAction.title = @"Retry";
        self.emptyStateAction.action = @selector(retryCatalogClicked:);
        self.emptyStateAction.hidden = NO;
        return;
    }
    if (self.filteredGames.count > 0) {
        self.emptyStateView.hidden = YES;
        self.tableScrollView.hidden = NO;
        return;
    }

    self.emptyStateView.hidden = NO;
    self.tableScrollView.hidden = YES;
    NSString *query = [(self.searchField.stringValue ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (query.length > 0) {
        self.emptyStateTitle.stringValue = [NSString stringWithFormat:@"No games match “%@”", query];
        self.emptyStateDetail.stringValue = @"Try a shorter title, MAME shortname (e.g. ket, ddonpach), or developer.";
        self.emptyStateAction.title = @"Clear Search";
        self.emptyStateAction.action = @selector(clearSearchClicked:);
        self.emptyStateAction.hidden = NO;
        return;
    }
    switch (self.filterMode) {
        case SMFilterAvailable:
            self.emptyStateTitle.stringValue = @"No playable ROMs yet";
            self.emptyStateDetail.stringValue = @"Drop MAME .zip/.7z archives here or add them to your ROMs folder.";
            self.emptyStateAction.title = @"Add ROMs…";
            self.emptyStateAction.action = @selector(addRomsClicked:);
            self.emptyStateAction.hidden = NO;
            break;
        case SMFilterFavorites:
            self.emptyStateTitle.stringValue = @"No favorites yet";
            self.emptyStateDetail.stringValue = @"Click the star on any game or press ⌘D to pin it here.";
            self.emptyStateAction.hidden = YES;
            break;
        case SMFilterRecent:
            self.emptyStateTitle.stringValue = @"No recent games";
            self.emptyStateDetail.stringValue = @"Games you launch will appear here for quick replay.";
            self.emptyStateAction.hidden = YES;
            break;
        default:
            self.emptyStateTitle.stringValue = @"Nothing to display";
            self.emptyStateDetail.stringValue = @"";
            self.emptyStateAction.hidden = YES;
            break;
    }
}

- (void)applyFiltersResettingSelection:(BOOL)resetSelection {
    NSString *prevSelectedName = nil;
    if (!resetSelection && self.tableView.selectedRow >= 0 && self.tableView.selectedRow < (NSInteger)self.filteredGames.count) {
        prevSelectedName = self.filteredGames[(NSUInteger)self.tableView.selectedRow].name;
    }

    NSString *query = [(self.searchField.stringValue ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    NSArray<NSString *> *tokens = query.length > 0 ? [query componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : @[];

    [self.filteredGames removeAllObjects];

    if (self.filterMode == SMFilterRecent) {
        for (NSString *rn in self.recentNames) {
            SMGame *g = self.gamesByName[rn];
            if (!g) continue;
            BOOL matchAll = YES;
            for (NSString *tok in tokens) {
                if (tok.length > 0 && ![g.searchBlob containsString:tok]) {
                    matchAll = NO;
                    break;
                }
            }
            if (matchAll) [self.filteredGames addObject:g];
        }
    } else {
        for (SMGame *g in self.allGames) {
            if (tokens.count == 0) {
                switch (self.filterMode) {
                    case SMFilterAvailable:
                        if (!g.available || [self isCloneHidden:g inMode:SMFilterAvailable]) continue;
                        break;
                    case SMFilterFavorites:
                        if (!g.favorite) continue;
                        break;
                    case SMFilterLoop2:
                        if (!g.loop2) continue;
                        break;
                    case SMFilterAll:
                        if ([self isCloneHidden:g inMode:SMFilterAll]) continue;
                        break;
                    case SMFilterRecent:
                        break;
                }
            } else {
                BOOL matchAll = YES;
                for (NSString *tok in tokens) {
                    if (tok.length == 0) continue;
                    if (![g.searchBlob containsString:tok]) {
                        matchAll = NO;
                        break;
                    }
                }
                if (!matchAll) continue;
                if (self.filterMode == SMFilterAvailable && !g.available) continue;
                if (self.filterMode == SMFilterFavorites && !g.favorite) continue;
                if (self.filterMode == SMFilterLoop2 && !g.loop2) continue;
            }
            [self.filteredGames addObject:g];
        }
    }

    [self clearHoveredRow];
    [self.tableView reloadData];
    if (self.filteredGames.count > 0) {
        NSInteger targetRow = 0;
        if (prevSelectedName) {
            for (NSUInteger i = 0; i < self.filteredGames.count; i++) {
                if ([self.filteredGames[i].name isEqualToString:prevSelectedName]) {
                    targetRow = (NSInteger)i;
                    break;
                }
            }
        }
        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)targetRow] byExtendingSelection:NO];
        if (resetSelection) {
            [self.tableView scrollRowToVisible:0];
        }
    }
    [self updateEmptyStateView];
    [self updateStatusLine:nil];
}

- (void)updateStatusLine:(NSString *)overrideText {
    if (overrideText.length > 0) {
        self.statusLabel.stringValue = overrideText;
        return;
    }
    NSUInteger rawPlayable = 0;
    NSUInteger visiblePlayable = 0;
    for (SMGame *g in self.allGames) {
        if (g.available) {
            rawPlayable++;
            if (![self isCloneHidden:g inMode:SMFilterAvailable]) visiblePlayable++;
        }
    }
    if (self.activeGameTask && self.activeGameTask.isRunning) {
        self.statusLabel.stringValue = @"Running game…";
        return;
    }
    NSString *query = [(self.searchField.stringValue ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL searchIncludesClones = (query.length > 0 &&
                                 ![self.settings[@"showClones"] boolValue] &&
                                 (self.filterMode == SMFilterAvailable || self.filterMode == SMFilterAll));
    NSString *playableText = (visiblePlayable != rawPlayable)
        ? [NSString stringWithFormat:@"%lu playable (%lu w/ clones)", (unsigned long)visiblePlayable, (unsigned long)rawPlayable]
        : [NSString stringWithFormat:@"%lu playable", (unsigned long)rawPlayable];
    self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu shown%@  ·  %@  ·  %lu total",
                                    (unsigned long)self.filteredGames.count,
                                    searchIncludesClones ? @" (incl. clones)" : @"",
                                    playableText,
                                    (unsigned long)self.allGames.count];
}

#pragma mark - UI Construction

- (void)buildMenuBar {
    NSMenu *menubar = [[NSMenu alloc] init];
    [NSApp setMainMenu:menubar];

    // App menu
    NSString *appName = SMAppDisplayName();
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appName];
    appItem.submenu = appMenu;
    [appMenu addItemWithTitle:[NSString stringWithFormat:@"About %@", appName]
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[NSString stringWithFormat:@"Hide %@", appName]
                       action:@selector(hide:)
                keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[NSString stringWithFormat:@"Quit %@", appName]
                       action:@selector(terminate:)
                keyEquivalent:@"q"];

    // File menu
    NSMenuItem *fileItem = [[NSMenuItem alloc] init];
    [menubar addItem:fileItem];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    fileItem.submenu = fileMenu;
    [fileMenu addItemWithTitle:@"Add ROMs…" action:@selector(addRomsClicked:) keyEquivalent:@"o"];
    [fileMenu addItemWithTitle:@"Refresh Library" action:@selector(refreshClicked:) keyEquivalent:@"r"];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Open ROMs Folder" action:@selector(openRomsFolder:) keyEquivalent:@""];
    [fileMenu addItemWithTitle:@"Open Data Folder" action:@selector(openDataFolder:) keyEquivalent:@""];

    // Edit menu
    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [menubar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    editItem.submenu = editMenu;
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Search Games…" action:@selector(focusSearch:) keyEquivalent:@"f"];

    // View menu (⌘1–⌘5 tab switching)
    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    [menubar addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    viewItem.submenu = viewMenu;
    NSArray<NSString *> *tabTitles = @[@"Available", @"Favorites", @"Loop 2", @"All Games", @"Recent"];
    for (NSUInteger i = 0; i < tabTitles.count; i++) {
        NSMenuItem *ti = [viewMenu addItemWithTitle:tabTitles[i]
                                             action:@selector(selectFilterFromMenu:)
                                      keyEquivalent:[NSString stringWithFormat:@"%lu", (unsigned long)(i + 1)]];
        ti.tag = (NSInteger)i;
    }

    // Game menu
    NSMenuItem *gameItem = [[NSMenuItem alloc] init];
    [menubar addItem:gameItem];
    NSMenu *gameMenu = [[NSMenu alloc] initWithTitle:@"Game"];
    gameItem.submenu = gameMenu;
    [gameMenu addItemWithTitle:@"Launch Selected" action:@selector(launchSelectedGame:) keyEquivalent:@""];
    [gameMenu addItemWithTitle:@"Toggle Favorite" action:@selector(toggleFavoriteSelected:) keyEquivalent:@"d"];
    [gameMenu addItem:[NSMenuItem separatorItem]];
    [gameMenu addItemWithTitle:@"Copy ROM Name" action:@selector(copySelectedRomName:) keyEquivalent:@""];
    [gameMenu addItemWithTitle:@"Reveal ROM in Finder" action:@selector(revealSelectedRom:) keyEquivalent:@""];
    [gameMenu addItem:[NSMenuItem separatorItem]];
    [gameMenu addItemWithTitle:@"Stop Running Game" action:@selector(stopRunningGame:) keyEquivalent:@"."];

    // Window menu
    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [menubar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    winItem.submenu = winMenu;
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [winMenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
    [winMenu addItem:[NSMenuItem separatorItem]];
    [winMenu addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
}

- (void)buildMainWindow {
    NSRect frame = NSMakeRect(0, 0, 1100, 680);
    NSWindowStyleMask style = NSWindowStyleMaskTitled |
                              NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable |
                              NSWindowStyleMaskFullSizeContentView;
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = SMAppDisplayName();
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.titlebarAppearsTransparent = YES;
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.minSize = NSMakeSize(920, 580);
    self.window.backgroundColor = [NSColor colorWithCalibratedRed:0.08 green:0.085 blue:0.10 alpha:1.0];
    self.window.delegate = self;
    [self.window setFrameAutosaveName:@"ShmupMAMEMainWindow"];
    [self.window center];

    NSView *root = [[NSView alloc] initWithFrame:frame];
    self.window.contentView = root;

    // Translucent dark Aqua sidebar
    NSVisualEffectView *sidebar = [[NSVisualEffectView alloc] init];
    sidebar.material = NSVisualEffectMaterialSidebar;
    sidebar.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    sidebar.state = NSVisualEffectStateFollowsWindowActiveState;
    sidebar.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:sidebar];

    // Divider line
    NSView *divider = [[NSView alloc] init];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:divider];

    // Main content drop target (highlights only main area, never sidebar/traffic lights)
    __weak typeof(self) weakSelf = self;
    SMDropContainerView *mainArea = [[SMDropContainerView alloc] initWithFrame:NSZeroRect];
    mainArea.translatesAutoresizingMaskIntoConstraints = NO;
    mainArea.onDropURLs = ^BOOL(NSArray<NSURL *> *urls) {
        return [weakSelf importRomURLs:urls];
    };
    [root addSubview:mainArea];

    [NSLayoutConstraint activateConstraints:@[
        [sidebar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [sidebar.topAnchor constraintEqualToAnchor:root.topAnchor],
        [sidebar.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [sidebar.widthAnchor constraintEqualToConstant:248],

        [divider.leadingAnchor constraintEqualToAnchor:sidebar.trailingAnchor],
        [divider.topAnchor constraintEqualToAnchor:root.topAnchor],
        [divider.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [divider.widthAnchor constraintEqualToConstant:1],

        [mainArea.leadingAnchor constraintEqualToAnchor:divider.trailingAnchor],
        [mainArea.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [mainArea.topAnchor constraintEqualToAnchor:root.topAnchor],
        [mainArea.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
    ]];

    [self populateSidebar:sidebar];
    [self populateMainArea:mainArea];
    self.window.initialFirstResponder = self.tableView;
}

- (void)populateSidebar:(NSView *)sidebar {
    // Layout tuned to fit cleanly inside minSize height (580 pt) without scrolling.
    NSStackView *stack = [[NSStackView alloc] init];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 2;
    stack.edgeInsets = NSEdgeInsetsMake(0, 12, 10, 12);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebar addSubview:stack];

    // Footer pinned to bottom so it never clips
    NSString *displayPath = self.env.portableMode
        ? [NSString stringWithFormat:@"Portable · %@", [self.env.dataPath lastPathComponent]]
        : [self.env.dataPath stringByAbbreviatingWithTildeInPath];
    NSTextField *footer = SMMakeLabel(displayPath, 10.0, NSFontWeightRegular, [NSColor colorWithWhite:1.0 alpha:0.58]);
    footer.lineBreakMode = NSLineBreakByTruncatingMiddle;
    footer.toolTip = self.env.dataPath;
    [sidebar addSubview:footer];

    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:sidebar.topAnchor constant:34],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:footer.topAnchor constant:-6],

        [footer.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor constant:16],
        [footer.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor constant:-12],
        [footer.bottomAnchor constraintEqualToAnchor:sidebar.bottomAnchor constant:-8],
    ]];

    // Brand header
    NSStackView *header = [[NSStackView alloc] init];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 9;
    header.translatesAutoresizingMaskIntoConstraints = NO;

    NSImageView *iconView = [[NSImageView alloc] init];
    iconView.image = [NSApp applicationIconImage];
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [iconView.widthAnchor constraintEqualToConstant:34],
        [iconView.heightAnchor constraintEqualToConstant:34],
    ]];
    [header addArrangedSubview:iconView];

    NSStackView *brandText = [[NSStackView alloc] init];
    brandText.orientation = NSUserInterfaceLayoutOrientationVertical;
    brandText.alignment = NSLayoutAttributeLeading;
    brandText.spacing = 1;
    [brandText addArrangedSubview:SMMakeLabel(SMAppDisplayName(), 14.0, NSFontWeightBold, [NSColor whiteColor])];
    [brandText addArrangedSubview:SMMakeLabel(kAppSubtitle, 10.0, NSFontWeightRegular, [NSColor colorWithWhite:1.0 alpha:0.60])];
    [header addArrangedSubview:brandText];
    [stack addArrangedSubview:header];
    [stack setCustomSpacing:12 afterView:header];

    // Library filters
    NSColor *sectionColor = [NSColor colorWithWhite:1.0 alpha:0.60];
    [stack addArrangedSubview:SMMakeLabel(@"LIBRARY", 10.0, NSFontWeightSemibold, sectionColor)];
    NSArray<NSArray<NSString *> *> *defs = @[
        @[@"Available", @"checkmark.circle.fill"],
        @[@"Favorites", @"star.fill"],
        @[@"Loop 2", @"repeat.circle.fill"],
        @[@"All Games", @"square.grid.2x2.fill"],
        @[@"Recent", @"clock.fill"],
    ];
    for (NSUInteger i = 0; i < defs.count; i++) {
        SMSidebarFilterRow *row = [[SMSidebarFilterRow alloc] initWithTitle:defs[i][0]
                                                                    symbol:defs[i][1]
                                                                       tag:(NSInteger)i
                                                                    target:self
                                                                    action:@selector(filterClicked:)];
        [stack addArrangedSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-24],
            [row.heightAnchor constraintEqualToConstant:25],
        ]];
        [self.filterRows addObject:row];
    }
    [stack setCustomSpacing:12 afterView:self.filterRows.lastObject];

    // Playback & Display controls
    [stack addArrangedSubview:SMMakeLabel(@"PLAYBACK & DISPLAY", 10.0, NSFontWeightSemibold, sectionColor)];

    NSTextField *displayLbl = SMMakeLabel(@"Display", 11.0, NSFontWeightMedium, [NSColor secondaryLabelColor]);
    [stack addArrangedSubview:displayLbl];
    self.displayPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.displayPopup.controlSize = NSControlSizeSmall;
    self.displayPopup.font = [NSFont systemFontOfSize:11.5];
    [self.displayPopup addItemsWithTitles:@[@"Windowed", @"Fullscreen"]];
    self.displayPopup.target = self;
    self.displayPopup.action = @selector(settingsChanged:);
    self.displayPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.displayPopup setAccessibilityTitleUIElement:displayLbl];
    [self.displayPopup selectItemAtIndex:([self.settings[@"display"] isEqualToString:@"fullscreen"] ? 1 : 0)];
    [stack addArrangedSubview:self.displayPopup];
    [self.displayPopup.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-24].active = YES;
    [stack setCustomSpacing:6 afterView:self.displayPopup];

    NSTextField *visualLbl = SMMakeLabel(@"Renderer & Shader", 11.0, NSFontWeightMedium, [NSColor secondaryLabelColor]);
    [stack addArrangedSubview:visualLbl];
    self.visualPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.visualPopup.controlSize = NSControlSizeSmall;
    self.visualPopup.font = [NSFont systemFontOfSize:11.5];
    self.visualPopup.autoenablesItems = NO;
    for (NSDictionary *preset in SMVisualPresets()) {
        if (preset[@"group"]) [self.visualPopup.menu addItem:NSMenuItem.separatorItem];
        [self.visualPopup addItemWithTitle:preset[@"title"]];
        NSMenuItem *item = self.visualPopup.lastItem;
        item.representedObject = preset[@"id"];
        item.enabled = SMPresetAvailable(self.env, preset);
        if (!item.enabled) item.toolTip = @"This shader is missing from the app bundle.";
    }
    self.visualPopup.target = self;
    self.visualPopup.action = @selector(settingsChanged:);
    self.visualPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.visualPopup setAccessibilityTitleUIElement:visualLbl];
    NSInteger index = [self.visualPopup indexOfItemWithRepresentedObject:self.settings[@"visual"]];
    if (index < 0 || ![self.visualPopup itemAtIndex:index].enabled) {
        index = [self.visualPopup indexOfItemWithRepresentedObject:@"gl_sharp"];
        self.settings[@"visual"] = @"gl_sharp";
    }
    [self.visualPopup selectItemAtIndex:index];
    [stack addArrangedSubview:self.visualPopup];
    [self.visualPopup.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-24].active = YES;
    [stack setCustomSpacing:6 afterView:self.visualPopup];

    NSTextField *audioLbl = SMMakeLabel(@"Audio Latency", 11.0, NSFontWeightMedium, [NSColor secondaryLabelColor]);
    [stack addArrangedSubview:audioLbl];
    self.audioLatencyPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.audioLatencyPopup.controlSize = NSControlSizeSmall;
    self.audioLatencyPopup.font = [NSFont systemFontOfSize:11.5];
    [self.audioLatencyPopup addItemsWithTitles:@[@"1 frame (Lowest)", @"2 frames (Default)", @"3 frames", @"4 frames", @"5 frames (Safe)"]];
    self.audioLatencyPopup.target = self;
    self.audioLatencyPopup.action = @selector(settingsChanged:);
    self.audioLatencyPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [self.audioLatencyPopup setAccessibilityTitleUIElement:audioLbl];
    NSInteger aLat = [self.settings[@"audioLatency"] integerValue];
    [self.audioLatencyPopup selectItemAtIndex:MAX(0, MIN(4, aLat - 1))];
    [stack addArrangedSubview:self.audioLatencyPopup];
    [self.audioLatencyPopup.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-24].active = YES;
    [stack setCustomSpacing:8 afterView:self.audioLatencyPopup];

    NSArray<NSArray *> *checks = @[
        @[@"Integer scaling", @"integerScale", @"Scale by whole integers (may add black borders on sides or top/bottom)."],
        @[@"Low latency mode", @"lowLatency", @"Synchronize after rendering (-lowlatency)."],
        @[@"Skip info screens", @"skipWarnings", @"Skip MAME startup info screens (-skip_gameinfo)."],
        @[@"Single-click to play", @"singleClickLaunch", @"Launch playable games with one click instead of double-click."],
    ];
    for (NSUInteger i = 0; i < checks.count; i++) {
        NSButton *cb = [NSButton checkboxWithTitle:checks[i][0] target:self action:@selector(settingsChanged:)];
        cb.controlSize = NSControlSizeSmall;
        cb.font = [NSFont systemFontOfSize:11.5];
        cb.state = [self.settings[checks[i][1]] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        cb.toolTip = checks[i][2];
        [stack addArrangedSubview:cb];
        [stack setCustomSpacing:(i == checks.count - 1 ? 12 : 4) afterView:cb];
        if (i == 0) self.integerScaleCheck = cb;
        else if (i == 1) self.lowLatencyCheck = cb;
        else if (i == 2) self.skipInfoCheck = cb;
        else if (i == 3) self.singleClickCheck = cb;
    }

    // Files & Actions (quiet left-aligned rows matching Library column)
    [stack addArrangedSubview:SMMakeLabel(@"FILES", 10.0, NSFontWeightSemibold, sectionColor)];
    NSColor *accessibleAccent = [NSColor colorWithCalibratedRed:0.42 green:0.68 blue:1.0 alpha:1.0];
    NSArray<NSButton *> *actions = @[
        SMMakeSidebarLinkButton(@"Add ROMs…", @"plus.circle.fill", accessibleAccent, self, @selector(addRomsClicked:)),
        SMMakeSidebarLinkButton(@"Open ROMs Folder", @"folder.fill", nil, self, @selector(openRomsFolder:)),
        SMMakeSidebarLinkButton(@"Open Data Folder", @"gearshape.fill", nil, self, @selector(openDataFolder:)),
    ];
    actions[0].toolTip = @"Link a ROM folder without copying, or copy archives into your library (⌘O).";
    NSMutableArray<SMSidebarLinkButton *> *linkBtns = [NSMutableArray array];
    for (NSButton *b in actions) {
        if ([b isKindOfClass:[SMSidebarLinkButton class]]) [linkBtns addObject:(SMSidebarLinkButton *)b];
        [stack addArrangedSubview:b];
        [NSLayoutConstraint activateConstraints:@[
            [b.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-24],
            [b.heightAnchor constraintEqualToConstant:23],
        ]];
    }
    self.sidebarLinkButtons = [linkBtns copy];
}

- (void)populateMainArea:(NSView *)mainArea {
    // Top header bar (aligned vertically with sidebar brand icon)
    NSView *topBar = [[NSView alloc] init];
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [mainArea addSubview:topBar];

    self.viewTitleLabel = SMMakeLabel(@"Library", 20.0, NSFontWeightBold, [NSColor whiteColor]);
    [topBar addSubview:self.viewTitleLabel];

    self.searchField = [[NSSearchField alloc] init];
    self.searchField.placeholderString = @"Search games (⌘F)";
    self.searchField.delegate = self;
    self.searchField.controlSize = NSControlSizeRegular;
    self.searchField.font = [NSFont systemFontOfSize:12.5];
    self.searchField.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:self.searchField];

    self.showClonesCheck = [NSButton checkboxWithTitle:@"Clones" target:self action:@selector(settingsChanged:)];
    self.showClonesCheck.controlSize = NSControlSizeSmall;
    self.showClonesCheck.state = [self.settings[@"showClones"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.showClonesCheck.font = [NSFont systemFontOfSize:12.0];
    self.showClonesCheck.toolTip = @"Show regional clones and alternate revisions in Available and All Games.";
    self.showClonesCheck.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:self.showClonesCheck];

    NSButton *refreshBtn = SMMakeActionButton(@"Refresh", @"arrow.clockwise", self, @selector(refreshClicked:));
    refreshBtn.toolTip = @"Rescan ROM folders and reload favorites (⌘R).";
    [topBar addSubview:refreshBtn];

    // Soft borderless empty-ROMs banner
    self.emptyBanner = [[NSView alloc] init];
    self.emptyBanner.wantsLayer = YES;
    self.emptyBanner.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.05].CGColor;
    self.emptyBanner.layer.cornerRadius = 9.0;
    self.emptyBanner.hidden = YES;
    self.emptyBanner.translatesAutoresizingMaskIntoConstraints = NO;
    [mainArea addSubview:self.emptyBanner];

    NSTextField *bannerText = SMMakeLabel(@"Drop .zip/.7z ROMs here — Loop 2 unlocks with parent ROMs.", 12.0, NSFontWeightMedium, [NSColor colorWithWhite:0.88 alpha:1.0]);
    bannerText.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.emptyBanner addSubview:bannerText];

    self.browseAllBannerButton = [NSButton buttonWithTitle:@"Browse Library" target:self action:@selector(browseAllClicked:)];
    self.browseAllBannerButton.bordered = NO;
    self.browseAllBannerButton.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    self.browseAllBannerButton.contentTintColor = [NSColor colorWithCalibratedRed:0.42 green:0.68 blue:1.0 alpha:1.0];
    self.browseAllBannerButton.toolTip = @"Switch to All Games.";
    self.browseAllBannerButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.emptyBanner addSubview:self.browseAllBannerButton];

    NSButton *bannerAdd = SMMakeActionButton(@"Add ROMs…", @"plus", self, @selector(addRomsClicked:));
    bannerAdd.bezelColor = [NSColor controlAccentColor];
    bannerAdd.toolTip = @"Choose .zip/.7z ROM archives or a folder to import (⌘O).";
    [self.emptyBanner addSubview:bannerAdd];

    [NSLayoutConstraint activateConstraints:@[
        [bannerText.leadingAnchor constraintEqualToAnchor:self.emptyBanner.leadingAnchor constant:14],
        [bannerText.centerYAnchor constraintEqualToAnchor:self.emptyBanner.centerYAnchor],
        [bannerText.trailingAnchor constraintLessThanOrEqualToAnchor:self.browseAllBannerButton.leadingAnchor constant:-12],
        [self.browseAllBannerButton.trailingAnchor constraintEqualToAnchor:bannerAdd.leadingAnchor constant:-12],
        [self.browseAllBannerButton.centerYAnchor constraintEqualToAnchor:self.emptyBanner.centerYAnchor],
        [bannerAdd.trailingAnchor constraintEqualToAnchor:self.emptyBanner.trailingAnchor constant:-12],
        [bannerAdd.centerYAnchor constraintEqualToAnchor:self.emptyBanner.centerYAnchor],
    ]];

    // Table view
    self.tableScrollView = [[NSScrollView alloc] init];
    self.tableScrollView.hasVerticalScroller = YES;
    self.tableScrollView.autohidesScrollers = YES;
    self.tableScrollView.drawsBackground = NO;
    self.tableScrollView.borderType = NSNoBorder;
    self.tableScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [mainArea addSubview:self.tableScrollView];

    self.tableView = [[SMTableView alloc] init];
    self.tableView.backgroundColor = [NSColor clearColor];
    self.tableView.headerView = nil;
    self.tableView.rowHeight = 52.0;
    self.tableView.intercellSpacing = NSMakeSize(0, 2);
    self.tableView.gridStyleMask = NSTableViewGridNone;
    self.tableView.usesAlternatingRowBackgroundColors = NO;
    self.tableView.allowsMultipleSelection = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.target = self;
    self.tableView.action = @selector(tableSingleClick:);
    self.tableView.doubleAction = @selector(tableDoubleClick:);
    self.tableView.style = NSTableViewStylePlain;

    NSMenu *ctxMenu = [[NSMenu alloc] init];
    ctxMenu.delegate = self;
    self.ctxPlayItem = [ctxMenu addItemWithTitle:@"Play" action:@selector(launchContextRow:) keyEquivalent:@""];
    self.ctxFavItem = [ctxMenu addItemWithTitle:@"Toggle Favorite" action:@selector(toggleFavoriteContextRow:) keyEquivalent:@""];
    [ctxMenu addItem:[NSMenuItem separatorItem]];
    self.ctxCopyItem = [ctxMenu addItemWithTitle:@"Copy ROM Name" action:@selector(copyContextRomName:) keyEquivalent:@""];
    self.ctxRevealItem = [ctxMenu addItemWithTitle:@"Reveal ROM in Finder" action:@selector(revealContextRom:) keyEquivalent:@""];
    self.tableView.menu = ctxMenu;

    __weak typeof(self) weakSelf = self;
    self.tableView.onReturnKey = ^{ [weakSelf launchSelectedGame:nil]; };
    self.tableView.onToggleFavoriteKey = ^{ [weakSelf toggleFavoriteSelected:nil]; };

    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"GameColumn"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [self.tableView addTableColumn:col];
    self.tableScrollView.contentView.postsBoundsChangedNotifications = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tableDidScroll:)
                                                 name:NSViewBoundsDidChangeNotification
                                               object:self.tableScrollView.contentView];
    self.tableScrollView.documentView = self.tableView;

    // Centered empty / loading state view
    self.emptyStateView = [[NSView alloc] init];
    self.emptyStateView.hidden = YES;
    self.emptyStateView.translatesAutoresizingMaskIntoConstraints = NO;
    [mainArea addSubview:self.emptyStateView];

    NSStackView *emptyStack = [[NSStackView alloc] init];
    emptyStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    emptyStack.alignment = NSLayoutAttributeCenterX;
    emptyStack.spacing = 8;
    emptyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.emptyStateView addSubview:emptyStack];

    self.loadingSpinner = [[NSProgressIndicator alloc] init];
    self.loadingSpinner.style = NSProgressIndicatorStyleSpinning;
    self.loadingSpinner.controlSize = NSControlSizeRegular;
    self.loadingSpinner.hidden = YES;
    [emptyStack addArrangedSubview:self.loadingSpinner];

    self.emptyStateTitle = SMMakeLabel(@"", 15.0, NSFontWeightSemibold, [NSColor colorWithWhite:0.90 alpha:1.0]);
    self.emptyStateTitle.alignment = NSTextAlignmentCenter;
    [emptyStack addArrangedSubview:self.emptyStateTitle];

    self.emptyStateDetail = SMMakeLabel(@"", 12.5, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    self.emptyStateDetail.alignment = NSTextAlignmentCenter;
    self.emptyStateDetail.lineBreakMode = NSLineBreakByWordWrapping;
    self.emptyStateDetail.maximumNumberOfLines = 2;
    [emptyStack addArrangedSubview:self.emptyStateDetail];
    [self.emptyStateDetail.widthAnchor constraintLessThanOrEqualToConstant:420].active = YES;

    self.emptyStateAction = SMMakeActionButton(@"Add ROMs…", nil, self, @selector(addRomsClicked:));
    self.emptyStateAction.bezelColor = [NSColor controlAccentColor];
    self.emptyStateAction.hidden = YES;
    [emptyStack addArrangedSubview:self.emptyStateAction];

    // Bottom status bar (clear separation of launcher shortcuts vs in-game hint)
    NSView *bottomBar = [[NSView alloc] init];
    bottomBar.wantsLayer = YES;
    bottomBar.layer.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.28].CGColor;
    bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [mainArea addSubview:bottomBar];

    self.statusLabel = SMMakeLabel(@"", 11.0, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    self.statusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    [bottomBar addSubview:self.statusLabel];

    self.shortcutHintLabel = SMMakeLabel(@"↩ Play  ·  ⌘D Fav  ·  ⌘F Search  ·  In-game: Esc, Tab, ~ Sliders", 11.0, NSFontWeightRegular, [NSColor colorWithWhite:1.0 alpha:0.55]);
    self.shortcutHintLabel.alignment = NSTextAlignmentRight;
    [bottomBar addSubview:self.shortcutHintLabel];

    self.emptyBannerHeight = [self.emptyBanner.heightAnchor constraintEqualToConstant:0];
    self.emptyBannerTopGap = [self.emptyBanner.topAnchor constraintEqualToAnchor:topBar.bottomAnchor constant:0];
    self.searchTrailingToClones = [self.searchField.trailingAnchor constraintEqualToAnchor:self.showClonesCheck.leadingAnchor constant:-12];
    self.searchTrailingToRefresh = [self.searchField.trailingAnchor constraintEqualToAnchor:refreshBtn.leadingAnchor constant:-10];

    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:mainArea.topAnchor constant:33],
        [topBar.leadingAnchor constraintEqualToAnchor:mainArea.leadingAnchor constant:16],
        [topBar.trailingAnchor constraintEqualToAnchor:mainArea.trailingAnchor constant:-16],
        [topBar.heightAnchor constraintEqualToConstant:36],

        [self.viewTitleLabel.leadingAnchor constraintEqualToAnchor:topBar.leadingAnchor],
        [self.viewTitleLabel.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],

        self.searchTrailingToClones,
        [self.searchField.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [self.searchField.widthAnchor constraintEqualToConstant:260],
        [self.searchField.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.viewTitleLabel.trailingAnchor constant:16],

        [self.showClonesCheck.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [self.showClonesCheck.trailingAnchor constraintEqualToAnchor:refreshBtn.leadingAnchor constant:-10],

        [refreshBtn.centerYAnchor constraintEqualToAnchor:topBar.centerYAnchor],
        [refreshBtn.trailingAnchor constraintEqualToAnchor:topBar.trailingAnchor],

        self.emptyBannerTopGap,
        [self.emptyBanner.leadingAnchor constraintEqualToAnchor:mainArea.leadingAnchor constant:16],
        [self.emptyBanner.trailingAnchor constraintEqualToAnchor:mainArea.trailingAnchor constant:-16],
        self.emptyBannerHeight,

        [self.tableScrollView.topAnchor constraintEqualToAnchor:self.emptyBanner.bottomAnchor constant:8],
        [self.tableScrollView.leadingAnchor constraintEqualToAnchor:mainArea.leadingAnchor],
        [self.tableScrollView.trailingAnchor constraintEqualToAnchor:mainArea.trailingAnchor],
        [self.tableScrollView.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor],

        [self.emptyStateView.topAnchor constraintEqualToAnchor:self.emptyBanner.bottomAnchor constant:8],
        [self.emptyStateView.leadingAnchor constraintEqualToAnchor:mainArea.leadingAnchor constant:16],
        [self.emptyStateView.trailingAnchor constraintEqualToAnchor:mainArea.trailingAnchor constant:-16],
        [self.emptyStateView.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor],

        [emptyStack.centerXAnchor constraintEqualToAnchor:self.emptyStateView.centerXAnchor],
        [emptyStack.centerYAnchor constraintEqualToAnchor:self.emptyStateView.centerYAnchor constant:-12],

        [bottomBar.leadingAnchor constraintEqualToAnchor:mainArea.leadingAnchor],
        [bottomBar.trailingAnchor constraintEqualToAnchor:mainArea.trailingAnchor],
        [bottomBar.bottomAnchor constraintEqualToAnchor:mainArea.bottomAnchor],
        [bottomBar.heightAnchor constraintEqualToConstant:28],

        [self.statusLabel.leadingAnchor constraintEqualToAnchor:bottomBar.leadingAnchor constant:16],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
        [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.shortcutHintLabel.leadingAnchor constant:-12],

        [self.shortcutHintLabel.trailingAnchor constraintEqualToAnchor:bottomBar.trailingAnchor constant:-16],
        [self.shortcutHintLabel.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
    ]];
}

#pragma mark - App & Window Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    SMEnsureDataDirectory(self.env);
    [self loadSettings];
    [self buildMenuBar];
    [self buildMainWindow];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self loadCatalogAsyncWithInitialSelection:YES];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    if (!self.isLoadingCatalog && self.allGames.count > 0) {
        [self rescanAvailabilityAndFavorites];
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    if (!flag && self.window && !(self.activeGameTask && self.activeGameTask.isRunning)) {
        [self.window makeKeyAndOrderFront:nil];
    }
    return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return !(self.activeGameTask && self.activeGameTask.isRunning);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    NSTask *task = self.activeGameTask;
    if (task && task.isRunning) {
        self.userTerminatedGame = YES;
        [task terminate];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
        while (task.isRunning && [deadline timeIntervalSinceNow] > 0) {
            usleep(25000);
        }
    }
    return NSTerminateNow;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    for (SMSidebarFilterRow *row in self.filterRows) row.windowEmphasized = YES;
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    [self clearHoveredRow];
    for (SMSidebarFilterRow *row in self.filterRows) {
        [row clearHoverAndPress];
        row.windowEmphasized = NO;
    }
    for (SMSidebarLinkButton *btn in self.sidebarLinkButtons) {
        [btn clearHover];
    }
}

#pragma mark - Menu validation

- (SMGame *)selectedGame {
    NSInteger row = self.tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return nil;
    return self.filteredGames[(NSUInteger)row];
}

- (SMGame *)contextGame {
    NSInteger row = self.tableView.clickedRow;
    if (row >= 0 && row < (NSInteger)self.filteredGames.count) {
        return self.filteredGames[(NSUInteger)row];
    }
    return [self selectedGame];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    SEL act = menuItem.action;
    if (act == @selector(launchSelectedGame:) || act == @selector(toggleFavoriteSelected:) ||
        act == @selector(copySelectedRomName:) || act == @selector(revealSelectedRom:)) {
        SMGame *g = [self selectedGame];
        if (!g) return NO;
        if (act == @selector(launchSelectedGame:)) {
            menuItem.title = g.available ? [NSString stringWithFormat:@"Play %@", g.title] : @"How to Add ROM…";
        } else if (act == @selector(toggleFavoriteSelected:)) {
            menuItem.title = g.favorite ? @"Remove from Favorites" : @"Add to Favorites";
        } else if (act == @selector(revealSelectedRom:)) {
            return ([self existingRomPathForGame:g] != nil);
        }
        return YES;
    }
    if (act == @selector(stopRunningGame:)) {
        return (self.activeGameTask != nil && self.activeGameTask.isRunning);
    }
    return YES;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu == self.tableView.menu) {
        SMGame *g = [self contextGame];
        if (!g) {
            self.ctxPlayItem.title = @"Play";
            self.ctxFavItem.title = @"Toggle Favorite";
            self.ctxPlayItem.enabled = NO;
            self.ctxFavItem.enabled = NO;
            self.ctxCopyItem.enabled = NO;
            self.ctxRevealItem.enabled = NO;
            return;
        }
        self.ctxPlayItem.enabled = YES;
        self.ctxFavItem.enabled = YES;
        self.ctxCopyItem.enabled = YES;
        self.ctxPlayItem.title = g.available ? [NSString stringWithFormat:@"Play %@", g.title] : @"How to Add ROM…";
        self.ctxFavItem.title = g.favorite ? @"Remove from Favorites" : @"Add to Favorites";
        self.ctxRevealItem.enabled = ([self existingRomPathForGame:g] != nil);
    }
}

#pragma mark - NSTableView DataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)self.filteredGames.count;
}

- (void)clearHoveredRow {
    if (self.hoveredRow >= 0 && self.hoveredRow < self.tableView.numberOfRows) {
        NSTableRowView *prev = [self.tableView rowViewAtRow:self.hoveredRow makeIfNecessary:NO];
        if ([prev isKindOfClass:[SMGameRowView class]] && ((SMGameRowView *)prev).hovered) {
            ((SMGameRowView *)prev).hovered = NO;
            prev.needsDisplay = YES;
        }
    }
    self.hoveredRow = -1;
    // Defensive sweep in case a row view was scrolled/reused before exiting.
    [self.tableView enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rv, NSInteger row) {
        (void)row;
        if ([rv isKindOfClass:[SMGameRowView class]] && ((SMGameRowView *)rv).hovered) {
            ((SMGameRowView *)rv).hovered = NO;
            rv.needsDisplay = YES;
        }
    }];
}

- (void)tableDidScroll:(NSNotification *)notification {
    (void)notification;
    [self clearHoveredRow];
}

- (NSString *)snapshotPathForGame:(SMGame *)game {
    NSString *snapDir = [self.env.dataPath stringByAppendingPathComponent:@"snap"];
    NSString *direct = [snapDir stringByAppendingPathComponent:[game.name stringByAppendingPathExtension:@"png"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:direct]) return direct;
    NSString *standard = [[snapDir stringByAppendingPathComponent:game.name] stringByAppendingPathComponent:@"0000.png"];
    return [[NSFileManager defaultManager] fileExistsAtPath:standard] ? standard : nil;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    if (self.snapshotSelectedRow >= 0 && self.snapshotSelectedRow < self.tableView.numberOfRows) {
        [rows addIndex:(NSUInteger)self.snapshotSelectedRow];
    }
    NSInteger selected = self.tableView.selectedRow;
    if (selected >= 0 && selected < self.tableView.numberOfRows) {
        [rows addIndex:(NSUInteger)selected];
    }
    self.snapshotSelectedRow = selected;
    if (rows.count > 0) {
        [self.tableView reloadDataForRowIndexes:rows columnIndexes:[NSIndexSet indexSetWithIndex:0]];
    }
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    (void)row;
    NSString *ident = @"GameRow";
    SMGameRowView *rv = [tableView makeViewWithIdentifier:ident owner:self];
    if (!rv) {
        rv = [[SMGameRowView alloc] init];
        rv.identifier = ident;
        __weak typeof(self) weakSelf = self;
        rv.onHoverChanged = ^(SMGameRowView *rowView, BOOL entered) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            NSInteger r = [self.tableView rowForView:rowView];
            if (entered) {
                if (self.hoveredRow != r) {
                    [self clearHoveredRow];
                }
                if (r >= 0) {
                    self.hoveredRow = r;
                    rowView.hovered = YES;
                    rowView.needsDisplay = YES;
                }
            } else if (self.hoveredRow == r || rowView.hovered) {
                rowView.hovered = NO;
                rowView.needsDisplay = YES;
                if (self.hoveredRow == r) self.hoveredRow = -1;
            }
        };
    }
    return rv;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    (void)tableColumn;
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return nil;
    SMGame *game = self.filteredGames[(NSUInteger)row];

    NSString *ident = @"GameCell";
    SMGameCellView *cell = [tableView makeViewWithIdentifier:ident owner:self];
    if (!cell) {
        cell = [[SMGameCellView alloc] initWithFrame:NSMakeRect(0, 0, 700, 52)];
        cell.identifier = ident;

        cell.dotView = [[NSView alloc] init];
        cell.dotView.wantsLayer = YES;
        cell.dotView.layer.cornerRadius = 4.0;
        cell.dotView.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.dotView setAccessibilityElement:YES];
        [cell.dotView setAccessibilityRole:NSAccessibilityStaticTextRole];
        [cell addSubview:cell.dotView];

        cell.snapshotView = [[NSImageView alloc] init];
        cell.snapshotView.imageScaling = NSImageScaleProportionallyUpOrDown;
        cell.snapshotView.wantsLayer = YES;
        cell.snapshotView.layer.cornerRadius = 4.0;
        cell.snapshotView.layer.masksToBounds = YES;
        cell.snapshotView.hidden = YES;
        cell.snapshotView.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.snapshotView setAccessibilityElement:YES];
        [cell.snapshotView setAccessibilityRole:NSAccessibilityImageRole];
        [cell addSubview:cell.snapshotView];

        cell.titleLabel = SMMakeLabel(@"", 13.5, NSFontWeightSemibold, [NSColor whiteColor]);
        cell.subLabel = SMMakeLabel(@"", 11.5, NSFontWeightRegular, [NSColor secondaryLabelColor]);

        cell.textStack = [[NSStackView alloc] init];
        cell.textStack.orientation = NSUserInterfaceLayoutOrientationVertical;
        cell.textStack.alignment = NSLayoutAttributeLeading;
        cell.textStack.spacing = 2.0;
        cell.textStack.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.textStack addArrangedSubview:cell.titleLabel];
        [cell.textStack addArrangedSubview:cell.subLabel];
        [cell addSubview:cell.textStack];

        cell.loopBadge = [[NSView alloc] init];
        cell.loopBadge.wantsLayer = YES;
        cell.loopBadge.layer.backgroundColor = [NSColor colorWithCalibratedRed:0.95 green:0.65 blue:0.15 alpha:0.16].CGColor;
        cell.loopBadge.layer.borderColor = [NSColor colorWithCalibratedRed:0.95 green:0.65 blue:0.15 alpha:0.42].CGColor;
        cell.loopBadge.layer.borderWidth = 0.5;
        cell.loopBadge.layer.cornerRadius = 5.0;
        cell.loopBadge.toolTip = @"ShmupMAME Loop 2 start hack.";
        [cell.loopBadge setAccessibilityElement:YES];
        [cell.loopBadge setAccessibilityRole:NSAccessibilityStaticTextRole];
        [cell.loopBadge setAccessibilityLabel:@"Loop 2 start hack"];
        cell.loopBadge.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.loopBadge setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        [cell.loopBadge setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSTextField *loopText = SMMakeLabel(@"LOOP 2", 9.5, NSFontWeightBold, [NSColor colorWithCalibratedRed:1.0 green:0.81 blue:0.38 alpha:1.0]);
        loopText.alignment = NSTextAlignmentCenter;
        [loopText setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        [loopText setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        [cell.loopBadge addSubview:loopText];
        [NSLayoutConstraint activateConstraints:@[
            [loopText.leadingAnchor constraintEqualToAnchor:cell.loopBadge.leadingAnchor constant:7],
            [loopText.trailingAnchor constraintEqualToAnchor:cell.loopBadge.trailingAnchor constant:-7],
            [loopText.centerYAnchor constraintEqualToAnchor:cell.loopBadge.centerYAnchor],
        ]];
        [cell addSubview:cell.loopBadge];

        cell.favBtn = [NSButton buttonWithTitle:@"" target:self action:@selector(rowFavoriteClicked:)];
        cell.favBtn.bordered = NO;
        cell.favBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:cell.favBtn];

        cell.playBtn = [NSButton buttonWithTitle:@"Play" target:self action:@selector(rowPlayClicked:)];
        cell.playBtn.bezelStyle = NSBezelStyleRounded;
        cell.playBtn.controlSize = NSControlSizeSmall;
        cell.playBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        cell.playBtn.bezelColor = [NSColor controlAccentColor];
        cell.playBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:cell.playBtn];

        cell.missingLabel = SMMakeLabel(@"Needs ROM", 11.0, NSFontWeightMedium, [NSColor colorWithWhite:1.0 alpha:0.48]);
        cell.missingLabel.alignment = NSTextAlignmentRight;
        [cell addSubview:cell.missingLabel];

        cell.dotLeadingToCell = [cell.dotView.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:26];
        cell.dotLeadingToSnapshot = [cell.dotView.leadingAnchor constraintEqualToAnchor:cell.snapshotView.trailingAnchor constant:6];
        cell.textLeadingToDot = [cell.textStack.leadingAnchor constraintEqualToAnchor:cell.dotView.trailingAnchor constant:12];
        cell.textTrailingToBadge = [cell.textStack.trailingAnchor constraintLessThanOrEqualToAnchor:cell.loopBadge.leadingAnchor constant:-10];
        cell.textTrailingToFav = [cell.textStack.trailingAnchor constraintLessThanOrEqualToAnchor:cell.favBtn.leadingAnchor constant:-10];

        [NSLayoutConstraint activateConstraints:@[
            cell.dotLeadingToCell,
            [cell.dotView.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.dotView.widthAnchor constraintEqualToConstant:8],
            [cell.dotView.heightAnchor constraintEqualToConstant:8],

            [cell.snapshotView.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:16],
            [cell.snapshotView.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.snapshotView.widthAnchor constraintEqualToConstant:40],
            [cell.snapshotView.heightAnchor constraintEqualToConstant:40],

            cell.textLeadingToDot,
            [cell.textStack.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],

            [cell.titleLabel.widthAnchor constraintLessThanOrEqualToAnchor:cell.textStack.widthAnchor],
            [cell.subLabel.widthAnchor constraintLessThanOrEqualToAnchor:cell.textStack.widthAnchor],

            [cell.loopBadge.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.loopBadge.trailingAnchor constraintEqualToAnchor:cell.favBtn.leadingAnchor constant:-10],
            [cell.loopBadge.heightAnchor constraintEqualToConstant:19],

            [cell.favBtn.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.favBtn.trailingAnchor constraintEqualToAnchor:cell.playBtn.leadingAnchor constant:-8],
            [cell.favBtn.widthAnchor constraintEqualToConstant:26],
            [cell.favBtn.heightAnchor constraintEqualToConstant:26],

            [cell.playBtn.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.playBtn.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-22],
            [cell.playBtn.widthAnchor constraintEqualToConstant:66],

            [cell.missingLabel.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [cell.missingLabel.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-22],
            [cell.missingLabel.widthAnchor constraintEqualToConstant:68],
        ]];
    }

    NSString *verificationIssue = [self romVerificationIssueForGame:game];
    if (game.available && verificationIssue.length > 0) {
        cell.dotView.layer.backgroundColor = [NSColor colorWithCalibratedRed:1.0 green:0.66 blue:0.20 alpha:1.0].CGColor;
        cell.dotView.layer.borderWidth = 0.0;
        cell.dotView.toolTip = [NSString stringWithFormat:@"Archive present, but verification failed: %@", verificationIssue];
        [cell.dotView setAccessibilityLabel:[NSString stringWithFormat:@"ROM archive present, verification failed: %@", verificationIssue]];
    } else if (game.available && self.romVerificationIssues) {
        cell.dotView.layer.backgroundColor = [NSColor colorWithCalibratedRed:0.25 green:0.85 blue:0.48 alpha:1.0].CGColor;
        cell.dotView.layer.borderWidth = 0.0;
        cell.dotView.toolTip = @"Verified OK / best available";
        [cell.dotView setAccessibilityLabel:@"Verified OK / best available"];
    } else if (game.available) {
        cell.dotView.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.45].CGColor;
        cell.dotView.layer.borderWidth = 0.0;
        cell.dotView.toolTip = @"ROM archive present; verification is in progress";
        [cell.dotView setAccessibilityLabel:@"ROM archive present; verification is in progress"];
    } else {
        cell.dotView.layer.backgroundColor = [NSColor clearColor].CGColor;
        cell.dotView.layer.borderWidth = 1.25;
        cell.dotView.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.35].CGColor;
        cell.dotView.toolTip = @"ROM set not found";
        [cell.dotView setAccessibilityLabel:@"ROM set not found"];
    }

    NSString *snapshotPath = (self.tableView.selectedRow == row) ? [self snapshotPathForGame:game] : nil;
    cell.snapshotView.image = snapshotPath ? [[NSImage alloc] initWithContentsOfFile:snapshotPath] : nil;
    cell.snapshotView.hidden = cell.snapshotView.image == nil;
    [cell.snapshotView setAccessibilityLabel:snapshotPath ? [NSString stringWithFormat:@"Snapshot for %@", game.title] : @""];
    cell.dotLeadingToCell.active = cell.snapshotView.image == nil;
    cell.dotLeadingToSnapshot.active = cell.snapshotView.image != nil;

    cell.titleLabel.stringValue = game.title;
    cell.titleLabel.textColor = game.available ? [NSColor whiteColor] : [NSColor colorWithWhite:1.0 alpha:0.82];

    NSMutableArray<NSString *> *meta = [NSMutableArray arrayWithObject:game.name];
    if (game.year.length > 0) [meta addObject:game.year];
    NSString *mfg = game.displayManufacturer.length > 0 ? game.displayManufacturer : game.manufacturer;
    if (mfg.length > 0) [meta addObject:mfg];
    [meta addObject:(game.vertical ? @"TATE" : @"HORI")];
    if (verificationIssue.length > 0) [meta addObject:verificationIssue];
    if (!game.available && game.cloneOf.length > 0 && game.loop2) {
        NSString *grandparent = [self grandparentRomNameForGame:game];
        if (grandparent.length > 0) {
            [meta addObject:[NSString stringWithFormat:@"needs %@.zip + %@.zip", game.cloneOf, grandparent]];
        } else {
            [meta addObject:[NSString stringWithFormat:@"needs %@.zip", game.cloneOf]];
        }
    }
    cell.subLabel.stringValue = [meta componentsJoinedByString:@"  ·  "];

    cell.loopBadge.hidden = !game.loop2;
    cell.textTrailingToBadge.active = game.loop2;
    cell.textTrailingToFav.active = !game.loop2;

    NSString *sym = game.favorite ? @"star.fill" : @"star";
    cell.favBtn.image = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:(game.favorite ? @"Remove favorite" : @"Add favorite")];
    cell.favBtn.contentTintColor = game.favorite
        ? [NSColor colorWithCalibratedRed:1.0 green:0.80 blue:0.25 alpha:1.0]
        : [NSColor colorWithWhite:1.0 alpha:0.35];
    [cell.favBtn setAccessibilityLabel:[NSString stringWithFormat:@"%@ %@", game.favorite ? @"Unfavorite" : @"Favorite", game.title]];
    cell.favBtn.toolTip = game.favorite ? @"Remove from Favorites (⌘D)" : @"Add to Favorites (⌘D)";

    cell.playBtn.hidden = !game.available;
    cell.missingLabel.hidden = game.available;
    [cell.playBtn setAccessibilityLabel:[NSString stringWithFormat:@"Play %@", game.title]];

    return cell;
}

#pragma mark - Actions

- (void)selectFilterMode:(SMFilterMode)mode {
    self.userSelectedFilter = YES;
    self.filterMode = mode;
    [self updateFilterCounts];
    [self applyFiltersResettingSelection:YES];
}

- (void)filterClicked:(NSControl *)sender {
    [self selectFilterMode:(SMFilterMode)sender.tag];
}

- (void)selectFilterFromMenu:(NSMenuItem *)sender {
    [self selectFilterMode:(SMFilterMode)sender.tag];
}

- (void)browseAllClicked:(id)sender {
    (void)sender;
    [self selectFilterMode:SMFilterAll];
}

- (void)clearSearchClicked:(id)sender {
    (void)sender;
    self.searchField.stringValue = @"";
    [self applyFiltersResettingSelection:YES];
    [self.window makeFirstResponder:self.tableView];
}

- (void)retryCatalogClicked:(id)sender {
    (void)sender;
    [self loadCatalogAsyncWithInitialSelection:YES];
}

- (void)settingsChanged:(id)sender {
    self.settings[@"display"] = (self.displayPopup.indexOfSelectedItem == 1) ? @"fullscreen" : @"windowed";
    self.settings[@"visual"] = self.visualPopup.selectedItem.representedObject;
    self.settings[@"audioLatency"] = @(self.audioLatencyPopup.indexOfSelectedItem + 1);
    self.settings[@"integerScale"] = @(self.integerScaleCheck.state == NSControlStateValueOn);
    self.settings[@"lowLatency"] = @(self.lowLatencyCheck.state == NSControlStateValueOn);
    self.settings[@"skipWarnings"] = @(self.skipInfoCheck.state == NSControlStateValueOn);
    self.settings[@"singleClickLaunch"] = @(self.singleClickCheck.state == NSControlStateValueOn);
    self.settings[@"showClones"] = @(self.showClonesCheck.state == NSControlStateValueOn);
    [self saveSettings];
    if (sender == self.showClonesCheck) {
        [self updateFilterCounts];
        [self applyFiltersResettingSelection:NO];
    }
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.searchField) {
        [self applyFiltersResettingSelection:YES];
    }
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    (void)textView;
    if (control == self.searchField) {
        if (commandSelector == @selector(insertNewline:)) {
            [self launchSelectedGame:nil];
            return YES;
        }
        if (commandSelector == @selector(moveDown:)) {
            if (self.filteredGames.count > 0) {
                NSInteger next = MIN((NSInteger)self.filteredGames.count - 1, MAX(0, self.tableView.selectedRow + 1));
                [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)next] byExtendingSelection:NO];
                [self.tableView scrollRowToVisible:next];
            }
            return YES;
        }
        if (commandSelector == @selector(moveUp:)) {
            if (self.filteredGames.count > 0) {
                NSInteger prev = MAX(0, self.tableView.selectedRow - 1);
                [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)prev] byExtendingSelection:NO];
                [self.tableView scrollRowToVisible:prev];
            }
            return YES;
        }
        if (commandSelector == @selector(cancelOperation:)) {
            if (self.searchField.stringValue.length > 0) {
                self.searchField.stringValue = @"";
                [self applyFiltersResettingSelection:YES];
            } else {
                [self.window makeFirstResponder:self.tableView];
            }
            return YES;
        }
    }
    return NO;
}

- (void)focusSearch:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:self.searchField];
}

- (void)refreshClicked:(id)sender {
    (void)sender;
    [self rescanAvailabilityAndFavorites];
    [self updateStatusLine:@"Library refreshed"];
}

- (void)toggleFavoriteForGame:(SMGame *)game row:(NSInteger)row {
    if (!game) return;
    if (!self.favoritesStore) self.favoritesStore = [SMFavoritesStore loadFromEnv:self.env];
    if (self.favoritesStore.loadFailed) {
        [self updateStatusLine:@"Could not read favorites.ini (file left untouched)"];
        return;
    }
    BOOL prevFav = game.favorite;
    BOOL nextFav = !prevFav;
    game.favorite = nextFav;
    [self.favoritesStore setGame:game favorite:nextFav];
    if (![self.favoritesStore saveToEnv:self.env]) {
        game.favorite = prevFav;
        [self.favoritesStore setGame:game favorite:prevFav];
        [self updateStatusLine:@"Could not save favorites.ini"];
        return;
    }
    [self updateFilterCounts];
    if (self.filterMode == SMFilterFavorites) {
        [self applyFiltersResettingSelection:NO];
    } else if (row >= 0 && row < (NSInteger)self.filteredGames.count) {
        [self.tableView reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                                  columnIndexes:[NSIndexSet indexSetWithIndex:0]];
    }
}

- (void)rowFavoriteClicked:(NSButton *)sender {
    NSInteger row = [self.tableView rowForView:sender];
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return;
    [self toggleFavoriteForGame:self.filteredGames[(NSUInteger)row] row:row];
}

- (void)toggleFavoriteSelected:(id)sender {
    (void)sender;
    NSInteger row = self.tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return;
    [self toggleFavoriteForGame:self.filteredGames[(NSUInteger)row] row:row];
}

- (void)toggleFavoriteContextRow:(id)sender {
    (void)sender;
    NSInteger row = self.tableView.clickedRow;
    SMGame *g = [self contextGame];
    [self toggleFavoriteForGame:g row:(row >= 0 ? row : self.tableView.selectedRow)];
}

- (NSString *)grandparentRomNameForGame:(SMGame *)game {
    if (!game || game.cloneOf.length == 0) return nil;
    SMGame *parent = self.gamesByName[game.cloneOf];
    if (!parent) return nil;
    NSString *gp = parent.cloneOf.length > 0 ? parent.cloneOf : parent.romOf;
    if (gp.length > 0 && ![self.biosNames containsObject:gp]) {
        return gp;
    }
    return nil;
}

- (NSString *)existingRomPathForGame:(SMGame *)game {
    if (!game) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    NSString *cursor = game.name;
    NSInteger guard = 0;
    while (cursor.length > 0 && guard < 8) {
        if ([self.biosNames containsObject:cursor]) break;
        NSString *lower = cursor.lowercaseString;
        if (![visited containsObject:lower]) {
            [visited addObject:lower];
            [candidates addObject:lower];
        }
        SMGame *node = self.gamesByName[cursor];
        if (!node) break;
        cursor = node.cloneOf.length > 0 ? node.cloneOf : node.romOf;
        guard++;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in SMReadRomPaths(self.env)) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) continue;
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
        if (entries.count == 0) continue;
        NSMutableDictionary<NSString *, NSString *> *validByStem = [NSMutableDictionary dictionary];
        for (NSString *entry in entries) {
            if ([entry hasPrefix:@"."]) continue;
            NSString *ext = entry.pathExtension.lowercaseString;
            if (![ext isEqualToString:@"zip"] && ![ext isEqualToString:@"7z"]) continue;
            NSString *stem = entry.stringByDeletingPathExtension.lowercaseString;
            if (![visited containsObject:stem] || validByStem[stem]) continue;
            NSString *full = [dir stringByAppendingPathComponent:entry];
            NSURL *resolved = [[NSURL fileURLWithPath:full] URLByResolvingSymlinksInPath];
            NSNumber *isReg = nil;
            NSNumber *sz = nil;
            if ([resolved getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil] && isReg.boolValue &&
                [resolved getResourceValue:&sz forKey:NSURLFileSizeKey error:nil] && sz.unsignedLongLongValue > kMinRealRomBytes) {
                validByStem[stem] = full;
            }
        }
        for (NSString *c in candidates) {
            if (validByStem[c]) return validByStem[c];
        }
    }
    return nil;
}

- (void)copySelectedRomName:(id)sender {
    (void)sender;
    SMGame *g = [self selectedGame];
    if (!g) return;
    [[NSPasteboard generalPasteboard] clearContents];
    [[NSPasteboard generalPasteboard] setString:g.name forType:NSPasteboardTypeString];
}

- (void)copyContextRomName:(id)sender {
    (void)sender;
    SMGame *g = [self contextGame];
    if (!g) return;
    [[NSPasteboard generalPasteboard] clearContents];
    [[NSPasteboard generalPasteboard] setString:g.name forType:NSPasteboardTypeString];
}

- (void)revealSelectedRom:(id)sender {
    (void)sender;
    NSString *p = [self existingRomPathForGame:[self selectedGame]];
    if (p) [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:p]]];
}

- (void)revealContextRom:(id)sender {
    (void)sender;
    NSString *p = [self existingRomPathForGame:[self contextGame]];
    if (p) [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:p]]];
}

- (void)rowPlayClicked:(NSButton *)sender {
    NSInteger row = [self.tableView rowForView:sender];
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return;
    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    [self launchGame:self.filteredGames[(NSUInteger)row]];
}

- (void)tableSingleClick:(id)sender {
    (void)sender;
    if (![self.settings[@"singleClickLaunch"] boolValue]) return;
    NSInteger row = self.tableView.clickedRow;
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return;
    SMGame *game = self.filteredGames[(NSUInteger)row];
    if (game.available) [self launchGame:game];
}

- (void)tableDoubleClick:(id)sender {
    (void)sender;
    NSInteger row = self.tableView.clickedRow;
    if (row < 0 || row >= (NSInteger)self.filteredGames.count) return;
    [self launchGame:self.filteredGames[(NSUInteger)row]];
}

- (void)launchSelectedGame:(id)sender {
    (void)sender;
    [self launchGame:[self selectedGame]];
}

- (void)launchContextRow:(id)sender {
    (void)sender;
    [self launchGame:[self contextGame]];
}

- (void)stopRunningGame:(id)sender {
    (void)sender;
    if (self.activeGameTask && self.activeGameTask.isRunning) {
        self.userTerminatedGame = YES;
        [self.activeGameTask terminate];
    }
}

- (void)showMissingRomAlertForGame:(SMGame *)game {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"ROM required for %@", game.title];
    if (game.loop2 && game.cloneOf.length > 0) {
        NSString *grandparent = [self grandparentRomNameForGame:game];
        if (grandparent.length > 0) {
            alert.informativeText = [NSString stringWithFormat:@"Place %@.zip (and %@.zip if using a split set) into your ROMs folder. %@ launches directly from its parent ROM.", game.cloneOf, grandparent, game.name];
        } else {
            alert.informativeText = [NSString stringWithFormat:@"Place %@.zip (its parent ROM set) into your ROMs folder. %@ launches directly from its parent ROM.", game.cloneOf, game.name];
        }
    } else if (game.cloneOf.length > 0) {
        alert.informativeText = [NSString stringWithFormat:@"Place %@.zip (and %@.zip if using a split set) into your ROMs folder.", game.name, game.cloneOf];
    } else {
        alert.informativeText = [NSString stringWithFormat:@"Place %@.zip into your ROMs folder.", game.name];
    }
    [alert addButtonWithTitle:@"Add ROMs…"];
    [alert addButtonWithTitle:@"Open ROMs Folder"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSAlertFirstButtonReturn) [self addRomsClicked:nil];
        else if (resp == NSAlertSecondButtonReturn) [self openRomsFolder:nil];
    }];
}

- (void)launchGame:(SMGame *)game {
    if (!game) return;
    if (self.activeGameTask && self.activeGameTask.isRunning) return;
    if (!game.available) {
        [self showMissingRomAlertForGame:game];
        return;
    }
    [self runMameWithArgs:[self launchArgsForGame:game.name] displayTitle:game.title romName:game.name];
}

- (void)runMameWithArgs:(NSArray<NSString *> *)args displayTitle:(NSString *)title romName:(NSString *)romName {
    if (self.activeGameTask && self.activeGameTask.isRunning) return;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:self.env.mameBinaryPath];
    task.currentDirectoryURL = [NSURL fileURLWithPath:self.env.dataPath];
    task.arguments = args;

    NSPipe *errPipe = [NSPipe pipe];
    NSFileHandle *errRead = errPipe.fileHandleForReading;
    task.standardError = errPipe;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];

    dispatch_queue_t errQueue = dispatch_queue_create("org.shmupmame.stderr", DISPATCH_QUEUE_SERIAL);
    dispatch_group_t errGroup = dispatch_group_create();
    NSMutableData *errData = [NSMutableData data];
    dispatch_group_enter(errGroup);
    __block BOOL eofLeft = NO;
    errRead.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *chunk = fh.availableData;
        dispatch_async(errQueue, ^{
            if (chunk.length == 0) {
                if (!eofLeft) {
                    eofLeft = YES;
                    fh.readabilityHandler = nil;
                    dispatch_group_leave(errGroup);
                }
                return;
            }
            [errData appendData:chunk];
            if (errData.length > kMaxStderrBytes) {
                NSUInteger drop = errData.length - kMaxStderrBytes;
                const uint8_t *bytes = errData.bytes;
                while (drop < errData.length && (bytes[drop] & 0xC0) == 0x80) {
                    drop++;
                }
                [errData replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
            }
        });
    };

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *finished) {
        // Give readabilityHandler a brief grace window to drain the pipe tail before forcing completion.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), errQueue, ^{
            if (!eofLeft) {
                eofLeft = YES;
                errRead.readabilityHandler = nil;
                dispatch_group_leave(errGroup);
            }
        });
        dispatch_group_notify(errGroup, errQueue, ^{
            NSData *errSnapshot = [errData copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                BOOL wasUserTerminated = self.userTerminatedGame;
                self.userTerminatedGame = NO;
                self.activeGameTask = nil;
                [self.window makeKeyAndOrderFront:nil];
                [NSApp activateIgnoringOtherApps:YES];
                if (self.filterMode == SMFilterRecent) [self applyFiltersResettingSelection:NO];
                [self updateStatusLine:nil];

                BOOL exitFailed = (finished.terminationReason == NSTaskTerminationReasonExit && finished.terminationStatus != 0);
                BOOL signalFailed = (finished.terminationReason == NSTaskTerminationReasonUncaughtSignal && !wasUserTerminated);
                if (exitFailed || signalFailed) {
                    NSString *errText = [[NSString alloc] initWithData:errSnapshot encoding:NSUTF8StringEncoding];
                    if (!errText && errSnapshot.length > 0) {
                        errText = [[NSString alloc] initWithData:errSnapshot encoding:NSISOLatin1StringEncoding];
                    }
                    NSAlert *alert = [[NSAlert alloc] init];
                    alert.alertStyle = NSAlertStyleWarning;
                    alert.messageText = [NSString stringWithFormat:@"Could not run %@", title];
                    NSString *detail = [errText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
                    if (detail.length > 900) {
                        NSUInteger start = detail.length - 900;
                        NSRange seq = [detail rangeOfComposedCharacterSequenceAtIndex:start];
                        detail = [@"…\n" stringByAppendingString:[detail substringFromIndex:seq.location]];
                    }
                    if (detail.length == 0) {
                        if (signalFailed) {
                            detail = [NSString stringWithFormat:@"ShmupMAME terminated unexpectedly (signal %d).", finished.terminationStatus];
                        } else {
                            detail = [NSString stringWithFormat:@"Make sure %@.zip (and its parent ROM set, if applicable) is complete and valid.", romName];
                        }
                    }
                    alert.informativeText = detail;
                    [alert addButtonWithTitle:@"OK"];
                    [alert addButtonWithTitle:@"Open ROMs Folder"];
                    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
                        if (resp == NSAlertSecondButtonReturn) [self openRomsFolder:nil];
                    }];
                }
            });
        });
    };

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        dispatch_async(errQueue, ^{
            if (!eofLeft) {
                eofLeft = YES;
                errRead.readabilityHandler = nil;
                dispatch_group_leave(errGroup);
            }
        });
        NSAlert *alert = [NSAlert alertWithError:err];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
        return;
    }

    self.userTerminatedGame = NO;
    self.activeGameTask = task;
    [self.recentNames removeObject:romName];
    [self.recentNames insertObject:romName atIndex:0];
    while (self.recentNames.count > kMaxRecentGames) [self.recentNames removeLastObject];
    [self saveSettings];
    [self updateFilterCounts];
    [self updateStatusLine:[NSString stringWithFormat:@"Playing %@…", title]];
    [self.window orderOut:nil];
}

- (void)openRomsFolder:(id)sender {
    (void)sender;
    NSString *roms = [self.env.dataPath stringByAppendingPathComponent:@"roms"];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:roms isDirectory:YES]];
}

- (void)openDataFolder:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.env.dataPath isDirectory:YES]];
}

- (void)addRomsClicked:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Add ROMs";
    panel.prompt = @"Add ROMs";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = YES;
    UTType *sevenZ = [UTType typeWithFilenameExtension:@"7z"];
    NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObject:UTTypeZIP];
    if (sevenZ) [types addObject:sevenZ];
    panel.allowedContentTypes = types;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URLs.count > 0) {
            [self importRomURLs:panel.URLs];
        }
    }];
}

- (BOOL)importRomURLs:(NSArray<NSURL *> *)urls {
    if (!SMURLsContainImportableItem(urls)) {
        [self updateStatusLine:@"No .zip or .7z ROM archives found in selection"];
        return NO;
    }

    NSString *romsDir = [[self.env.dataPath stringByAppendingPathComponent:@"roms"] stringByStandardizingPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL hasFolder = NO;
    BOOL hasExternalItem = NO;
    for (NSURL *url in urls) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) continue;
        hasFolder = hasFolder || isDir;
        NSString *itemPath = url.path.stringByStandardizingPath;
        if (!isDir) itemPath = [itemPath stringByDeletingLastPathComponent];
        BOOL insideRomLibrary = [itemPath isEqualToString:romsDir] ||
                                [itemPath hasPrefix:[romsDir stringByAppendingString:@"/"]];
        if (!insideRomLibrary) hasExternalItem = YES;
    }

    NSUInteger prevPlayable = 0;
    for (SMGame *g in self.allGames) {
        if (g.available) prevPlayable++;
    }

    if (hasExternalItem) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = @"Add ROMs without duplicating storage?";
        alert.informativeText = @"Linking adds the selected ROM folder(s) to MAME's rompath. Choose Copy Into Library only if you want another copy in ShmupMAME's data folder.";
        [alert addButtonWithTitle:@"Link Folder (No Copy)"];
        [alert addButtonWithTitle:@"Copy Into Library"];
        [alert addButtonWithTitle:@"Cancel"];
        [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
            if (response == NSAlertFirstButtonReturn) {
                [self linkRomURLs:urls previousPlayable:prevPlayable];
            } else if (response == NSAlertSecondButtonReturn) {
                [self copyRomURLs:urls previousPlayable:prevPlayable];
            } else {
                [self updateStatusLine:@"ROM import cancelled"];
            }
        }];
        return YES;
    }

    if (hasFolder) {
        [self linkRomURLs:urls previousPlayable:prevPlayable];
    } else {
        [self copyRomURLs:urls previousPlayable:prevPlayable];
    }
    return YES;
}

- (NSArray<NSString *> *)romFolderPathsForURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSURL *url in urls) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) continue;
        NSString *path = isDir ? url.path : url.path.stringByDeletingLastPathComponent;
        path = path.stringByStandardizingPath;
        if (![seen containsObject:path]) {
            [seen addObject:path];
            [paths addObject:path];
        }
    }
    return paths;
}

- (void)linkRomURLs:(NSArray<NSURL *> *)urls previousPlayable:(NSUInteger)previousPlayable {
    NSArray<NSString *> *paths = [self romFolderPathsForURLs:urls];
    [self updateStatusLine:@"Linking ROM folders…"];
    __weak typeof(self) weakSelf = self;
    SMEnvironment env = self.env;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSUInteger added = 0;
        NSError *writeError = nil;
        BOOL success = SMAddRomPathsToIni(env, paths, &added, &writeError);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (!success) {
                NSString *detail = writeError.localizedDescription ?: @"Unknown file error";
                [self updateStatusLine:[NSString stringWithFormat:@"Could not update ini/mame.ini: %@", detail]];
                return;
            }
            [self rescanAvailabilityAndFavoritesWithCompletion:^(NSUInteger playable) {
                NSInteger delta = (NSInteger)playable - (NSInteger)previousPlayable;
                NSString *folderText = [NSString stringWithFormat:@"Linked %lu ROM folder%@", (unsigned long)added, added == 1 ? @"" : @"s"];
                if (added == 0) folderText = @"ROM folders already linked";
                if (delta > 0) {
                    [self updateStatusLine:[NSString stringWithFormat:@"%@ · %ld game%@ unlocked", folderText, (long)delta, delta == 1 ? @"" : @"s"]];
                } else {
                    [self updateStatusLine:[NSString stringWithFormat:@"%@ · %lu playable game%@", folderText, (unsigned long)playable, playable == 1 ? @"" : @"s"]];
                }
            }];
        });
    });
}

- (void)copyRomURLs:(NSArray<NSURL *> *)urls previousPlayable:(NSUInteger)previousPlayable {
    [self updateStatusLine:@"Copying ROM archives into the library…"];
    __weak typeof(self) weakSelf = self;
    NSString *destDir = [self.env.dataPath stringByAppendingPathComponent:@"roms"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSMutableArray<NSURL *> *filesToCopy = [NSMutableArray array];
        for (NSURL *url in urls) {
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) continue;
            if (isDir) {
                NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:url
                                              includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                                 options:NSDirectoryEnumerationSkipsHiddenFiles
                                                            errorHandler:nil];
                for (NSURL *child in en) {
                    NSString *ext = child.pathExtension.lowercaseString;
                    if ([ext isEqualToString:@"zip"] || [ext isEqualToString:@"7z"]) {
                        [filesToCopy addObject:child];
                    }
                }
            } else {
                NSString *ext = url.pathExtension.lowercaseString;
                if ([ext isEqualToString:@"zip"] || [ext isEqualToString:@"7z"]) {
                    [filesToCopy addObject:url];
                }
            }
        }

        NSUInteger copied = 0;
        NSUInteger failed = 0;
        for (NSURL *fileURL in filesToCopy) {
            NSURL *srcResolved = [fileURL URLByResolvingSymlinksInPath];
            NSNumber *srcIsReg = nil;
            if (![srcResolved getResourceValue:&srcIsReg forKey:NSURLIsRegularFileKey error:nil] || !srcIsReg.boolValue) {
                continue;
            }
            NSURL *dstURL = [NSURL fileURLWithPath:[destDir stringByAppendingPathComponent:fileURL.lastPathComponent]];
            NSURL *dstResolved = [dstURL URLByResolvingSymlinksInPath];
            id srcId = nil, dstId = nil;
            [srcResolved getResourceValue:&srcId forKey:NSURLFileResourceIdentifierKey error:nil];
            [dstResolved getResourceValue:&dstId forKey:NSURLFileResourceIdentifierKey error:nil];
            if ((srcId && dstId && [srcId isEqual:dstId]) ||
                [srcResolved.path isEqualToString:dstResolved.path]) {
                continue;
            }
            // Copy to short temporary sibling and atomically replace so an existing ROM is never lost on failure.
            NSString *shortId = [[[NSUUID UUID] UUIDString] substringToIndex:8];
            NSString *tmpName = [NSString stringWithFormat:@".imp-%@-%@.tmp", shortId, [fileURL.pathExtension lowercaseString]];
            NSURL *tmpURL = [NSURL fileURLWithPath:[destDir stringByAppendingPathComponent:tmpName]];
            NSError *copyErr = nil;
            if (![fm copyItemAtURL:srcResolved toURL:tmpURL error:&copyErr]) {
                failed++;
                continue;
            }
            NSError *replaceErr = nil;
            // Use attributesOfItemAtPath: so dangling symlinks are detected instead of hitting EEXIST on move.
            NSDictionary *dstAttrs = [fm attributesOfItemAtPath:dstURL.path error:nil];
            if (dstAttrs != nil && ![fm fileExistsAtPath:dstURL.path]) {
                // replaceItemAtURL: fails on dangling symlinks; clear the dead link before moving.
                [fm removeItemAtURL:dstURL error:nil];
                dstAttrs = nil;
            }
            if (dstAttrs != nil) {
                if (![fm replaceItemAtURL:dstURL withItemAtURL:tmpURL backupItemName:nil options:0 resultingItemURL:nil error:&replaceErr]) {
                    [fm removeItemAtURL:tmpURL error:nil];
                    failed++;
                    continue;
                }
            } else if (![fm moveItemAtURL:tmpURL toURL:dstURL error:&replaceErr]) {
                [fm removeItemAtURL:tmpURL error:nil];
                failed++;
                continue;
            }
            copied++;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self rescanAvailabilityAndFavoritesWithCompletion:^(NSUInteger newPlayable) {
                NSInteger delta = (NSInteger)newPlayable - (NSInteger)previousPlayable;
                if (copied == 0 && failed == 0) {
                    [self updateStatusLine:@"No new .zip/.7z ROM archives were copied"];
                } else if (delta > 0) {
                    [self updateStatusLine:[NSString stringWithFormat:@"Copied %lu archive%@ (%ld game%@ unlocked)%@",
                                            (unsigned long)copied, copied == 1 ? @"" : @"s",
                                            (long)delta, delta == 1 ? @"" : @"s",
                                            failed > 0 ? [NSString stringWithFormat:@" · %lu failed", (unsigned long)failed] : @""]];
                } else {
                    [self updateStatusLine:[NSString stringWithFormat:@"Copied %lu archive%@ (no new games matched — check MAME shortnames)%@",
                                            (unsigned long)copied, copied == 1 ? @"" : @"s",
                                            failed > 0 ? [NSString stringWithFormat:@" · %lu failed", (unsigned long)failed] : @""]];
                }
            }];
        });
    });
}

@end

// ============================================================================
// Entry point
// ============================================================================

int main(int argc, char *argv[]) {
    @autoreleasepool {
        SMEnvironment env = SMResolveEnvironment();
        if (!env.mameBinaryPath) {
            fprintf(stderr, "ShmupMAME: could not resolve application bundle path\n");
            return 1;
        }

        BOOL hasUserArgs = NO;
        for (int i = 1; i < argc; i++) {
            if (strncmp(argv[i], "-psn_", 5) != 0) {
                hasUserArgs = YES;
                break;
            }
        }

        if (hasUserArgs) {
            BOOL readOnlyInfo = SMIsReadOnlyInfoInvocation(argc, argv);
            BOOL verifyOnly = SMIsVerifyInvocation(argc, argv);
            if (!readOnlyInfo) {
                if (!verifyOnly) {
                    SMEnsureDataDirectory(env);
                }
                if (!SMHasArg(argc, argv, "-rompath") && !SMHasArg(argc, argv, "-playback") && !SMHasArg(argc, argv, "-record")) {
                    if ([[NSFileManager defaultManager] fileExistsAtPath:env.dataPath] &&
                        chdir(env.dataPath.fileSystemRepresentation) != 0) {
                        perror("chdir");
                    }
                }
            }

            NSMutableArray<NSString *> *extra = [NSMutableArray array];
            if (!readOnlyInfo) {
                if (!SMHasArg(argc, argv, "-homepath")) {
                    [extra addObjectsFromArray:@[@"-homepath", env.dataPath]];
                }
                if (!SMHasArg(argc, argv, "-inipath")) {
                    [extra addObjectsFromArray:@[@"-inipath", [env.dataPath stringByAppendingPathComponent:@"ini"]]];
                }
                if (!SMHasArg(argc, argv, "-ctrlrpath")) {
                    [extra addObjectsFromArray:@[@"-ctrlrpath", SMResolveSearchPath(env.dataPath, [env.resourcesPath stringByAppendingPathComponent:@"ctrlr"], @"ctrlr")]];
                }
                if (!SMHasArg(argc, argv, "-artpath")) {
                    [extra addObjectsFromArray:@[@"-artpath", SMResolveSearchPath(env.dataPath, [env.resourcesPath stringByAppendingPathComponent:@"artwork"], @"artwork")]];
                }
                if (!SMHasArg(argc, argv, "-pluginspath")) {
                    [extra addObjectsFromArray:@[@"-pluginspath", SMResolveSearchPath(env.dataPath, [env.resourcesPath stringByAppendingPathComponent:@"plugins"], @"plugins")]];
                }
                NSString *bgfxDir = [env.resourcesPath stringByAppendingPathComponent:@"bgfx"];
                if (!SMHasArg(argc, argv, "-bgfx_path") && [[NSFileManager defaultManager] fileExistsAtPath:bgfxDir]) {
                    [extra addObjectsFromArray:@[@"-bgfx_path", bgfxDir]];
                }
            }

            NSUInteger total = 1 + extra.count + (NSUInteger)(argc - 1);
            char **newArgv = calloc(total + 1, sizeof(char *));
            if (!newArgv) return 1;
            NSUInteger k = 0;
            char *binDup = strdup(env.mameBinaryPath.fileSystemRepresentation);
            if (!binDup) { free(newArgv); return 1; }
            newArgv[k++] = binDup;
            for (NSString *a in extra) {
                char *dup = strdup(a.fileSystemRepresentation);
                if (!dup) { free(newArgv); return 1; }
                newArgv[k++] = dup;
            }
            for (int i = 1; i < argc; i++) {
                if (strncmp(argv[i], "-psn_", 5) != 0) {
                    newArgv[k++] = argv[i];
                }
            }
            newArgv[k] = NULL;
            execv(env.mameBinaryPath.fileSystemRepresentation, newArgv);
            perror("execv");
            return 1;
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        SMAppDelegate *delegate = [[SMAppDelegate alloc] initWithEnvironment:env];
        app.delegate = delegate;
        [app run];
        return 0;
    }
}
