#import "IOSDebLexiconStore.h"
#import "IOSDebLog.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/file.h>
#import <fcntl.h>
#import <unistd.h>

#if defined(MCP_ROOTHIDE) && __has_include(<roothide.h>)
#include <roothide.h>
#endif

NSString *const IOSDebLexiconUpdatedNotification = @"com.witchan.ios-deb.lexicon/updated";

static NSString *const kDynamicFileName = @"dynamic_lexicon.json";
static NSString *const kLockFileName = @".dynamic_lexicon.lock";
static NSInteger const kLexiconStoreSchemaVersion = 1;

@implementation IOSDebLexiconStore {
    dispatch_queue_t _queue;
    NSString *_storeFilePath;
    NSString *_lockFilePath;
    NSString *_baseLexiconPath;
    NSDictionary<NSString *, NSDictionary *> *_baseWordsCache;
    NSInteger _revision;
    NSString *_archivedBaseVersion;
    NSMutableArray<NSMutableDictionary *> *_entries;
    NSMutableArray<NSMutableDictionary *> *_blocked;
    NSMutableArray<NSMutableDictionary *> *_baseMasks;
    NSTimeInterval _lastMtime;
    unsigned long long _lastFileSize;
    BOOL _loaded;
    BOOL _lastWriteFailed;
}

+ (nullable NSString *)defaultBaseLexiconPath {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
#if defined(MCP_ROOTHIDE) && __has_include(<roothide.h>)
    const char *jb = jbroot("/Library/Application Support/AgentOS/lexicon_en_zh_15k.json");
    if (jb) [candidates addObject:[NSString stringWithUTF8String:jb]];
#endif
    [candidates addObject:@"/Library/Application Support/AgentOS/lexicon_en_zh_15k.json"];
    [candidates addObject:@"/var/jb/Library/Application Support/AgentOS/lexicon_en_zh_15k.json"];
    [candidates addObject:@"/var/mobile/Media/ios-deb/lexicon_en_zh_15k.json"];

    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p]) return p;
    }
    return candidates.firstObject;
}

+ (NSString *)defaultStorageDirectory {
    NSArray<NSString *> *dirs = @[
        @"/var/mobile/Media/ios-deb/lexicon",
        @"/var/mobile/Library/Preferences/ios-deb/lexicon",
        @"/var/tmp/ios-deb/lexicon"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in dirs) {
        if ([fm fileExistsAtPath:dir]) {
            if ([fm isWritableFileAtPath:dir]) return dir;
            continue;
        }
        if ([fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
            return dir;
        }
    }
    return @"/var/tmp/ios-deb/lexicon";
}

+ (instancetype)shared {
    static IOSDebLexiconStore *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[IOSDebLexiconStore alloc] initWithDirectory:nil baseLexiconPath:nil];
    });
    return instance;
}

- (instancetype)initWithDirectory:(nullable NSString *)directoryPath
                  baseLexiconPath:(nullable NSString *)baseLexiconPath {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.witchan.agentos.lexiconStore", DISPATCH_QUEUE_SERIAL);
        _directoryPath = [directoryPath.length ? directoryPath : [self.class defaultStorageDirectory] copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:_directoryPath
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        _storeFilePath = [_directoryPath stringByAppendingPathComponent:kDynamicFileName];
        _lockFilePath = [_directoryPath stringByAppendingPathComponent:kLockFileName];
        _baseLexiconPath = [baseLexiconPath.length ? baseLexiconPath : [self.class defaultBaseLexiconPath] copy];
        _entries = [NSMutableArray array];
        _blocked = [NSMutableArray array];
        _baseMasks = [NSMutableArray array];
        _archivedBaseVersion = @"";
        dispatch_sync(_queue, ^{
            [self loadStateLockedFromDisk];
        });
    }
    return self;
}

#pragma mark - Global Normalization & Keys

+ (NSString *)normalizeEnglishWord:(nullable NSString *)word {
    if (![word isKindOfClass:NSString.class] || !word.length) return @"";
    NSString *trimmed = [word stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (!trimmed.length) return @"";

    // Strip phonetic bracket wrappers if accidentally included
    if (([trimmed hasPrefix:@"/"] && [trimmed hasSuffix:@"/"] && trimmed.length >= 3) ||
        ([trimmed hasPrefix:@"["] && [trimmed hasSuffix:@"]"] && trimmed.length >= 3)) {
        return @"";
    }

    NSMutableString *ms = [NSMutableString string];
    BOOL lastWasSpace = NO;
    for (NSUInteger i = 0; i < trimmed.length; i++) {
        unichar c = [trimmed characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '/') {
            [ms appendFormat:@"%C", c];
            lastWasSpace = NO;
        } else if ([[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:c]) {
            if (!lastWasSpace && ms.length > 0) {
                [ms appendString:@" "];
                lastWasSpace = YES;
            }
        }
    }
    NSString *out = [ms stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([out hasPrefix:@"-"] || [out hasPrefix:@"/"]) out = [out substringFromIndex:1];
    while ([out hasSuffix:@"-"] || [out hasSuffix:@"/"]) out = [out substringToIndex:out.length - 1];
    out = [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (out.length < 1 || out.length > 64) return @"";
    // Require at least one ASCII letter so bare numbers don't pollute English headwords
    if ([out rangeOfCharacterFromSet:[NSCharacterSet letterCharacterSet]].location == NSNotFound) return @"";
    return out;
}

+ (NSString *)normalizeMeaning:(nullable NSString *)meaning allowSingleChar:(BOOL)allowSingleChar {
    if (![meaning isKindOfClass:NSString.class] || !meaning.length) return @"";
    NSCharacterSet *trimSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *clean = [meaning stringByTrimmingCharactersInSet:trimSet];
    if (!clean.length) return @"";

    // Strip option prefixes like "A. ", "B、", "1. ", "2)"
    static NSRegularExpression *optPrefixRegex;
    static NSRegularExpression *promptLeadRegex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        optPrefixRegex = [NSRegularExpression regularExpressionWithPattern:@"^([A-Da-d]|[1-9])\\s*[\\.、\\)）:：\\-]\\s*" options:0 error:nil];
        promptLeadRegex = [NSRegularExpression regularExpressionWithPattern:@"^(请选择|请选出|选出|选择|语义对应词|最符合|最接近|含义为)[\\s:：]*" options:0 error:nil];
    });
    if (optPrefixRegex) {
        clean = [optPrefixRegex stringByReplacingMatchesInString:clean options:0 range:NSMakeRange(0, clean.length) withTemplate:@""];
    }
    if (promptLeadRegex) {
        clean = [promptLeadRegex stringByReplacingMatchesInString:clean options:0 range:NSMakeRange(0, clean.length) withTemplate:@""];
    }

    clean = [clean stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" \t\n\r\"'“”‘’。；;，,：:【】[]"]];
    clean = [clean stringByReplacingOccurrencesOfString:@"，" withString:@","];
    clean = [clean stringByReplacingOccurrencesOfString:@"；" withString:@";"];
    clean = [clean stringByReplacingOccurrencesOfString:@"（" withString:@"("];
    clean = [clean stringByReplacingOccurrencesOfString:@"）" withString:@")"];
    clean = [clean stringByTrimmingCharactersInSet:trimSet];

    if (!clean.length || clean.length > 60) return @"";
    if (!allowSingleChar && clean.length < 2) return @"";

    // Reject pure numbers or punctuation
    NSMutableCharacterSet *contentSet = [NSMutableCharacterSet letterCharacterSet];
    if ([clean rangeOfCharacterFromSet:contentSet].location == NSNotFound) return @"";
    return clean;
}

+ (BOOL)isSingleCJKMeaning:(nullable NSString *)meaning {
    NSString *single = [self normalizeMeaning:meaning allowSingleChar:YES];
    return (single.length == 1 &&
            [single rangeOfString:@"^[\\u4e00-\\u9fa5]$" options:NSRegularExpressionSearch].location != NSNotFound);
}

+ (NSString *)sanitizeDomainTag:(nullable NSString *)tag {
    if (![tag isKindOfClass:NSString.class]) return @"";
    NSString *trimmed = [tag stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return @"";
    if (trimmed.length > 20) trimmed = [trimmed substringToIndex:20];
    return [trimmed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

+ (NSString *)uniqueKeyForWord:(NSString *)word direction:(NSString *)direction meaning:(NSString *)meaning {
    NSString *dir = ([direction isEqualToString:@"zh2en"] || [direction isEqualToString:@"中译英"]) ? @"zh2en" : @"en2zh";
    return [NSString stringWithFormat:@"%@|%@|%@", word ?: @"", dir, meaning ?: @""];
}

+ (NSString *)canonicalDirection:(nullable NSString *)dir {
    if ([dir isEqualToString:@"zh2en"] || [dir isEqualToString:@"中译英"]) return @"zh2en";
    return @"en2zh";
}

#pragma mark - File Locking & Disk Persistence

- (void)loadStateLockedFromDisk {
    NSData *data = [NSData dataWithContentsOfFile:_storeFilePath];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:_storeFilePath error:nil];
    NSDate *mtime = attrs[NSFileModificationDate];
    _lastMtime = mtime ? mtime.timeIntervalSince1970 : 0;
    _lastFileSize = attrs[NSFileSize] ? [attrs[NSFileSize] unsignedLongLongValue] : 0;

    [_entries removeAllObjects];
    [_blocked removeAllObjects];
    [_baseMasks removeAllObjects];

    if (!data.length) {
        _revision = 0;
        _archivedBaseVersion = @"";
        _loaded = YES;
        return;
    }

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) {
        _loaded = YES;
        return;
    }

    _revision = [json[@"revision"] integerValue];
    _archivedBaseVersion = [json[@"archivedBaseVersion"] isKindOfClass:NSString.class] ? json[@"archivedBaseVersion"] : @"";

    for (NSDictionary *item in json[@"entries"]) {
        if ([item isKindOfClass:NSDictionary.class]) [_entries addObject:[item mutableCopy]];
    }
    for (NSDictionary *item in json[@"blocked"]) {
        if ([item isKindOfClass:NSDictionary.class]) [_blocked addObject:[item mutableCopy]];
    }
    for (NSDictionary *item in json[@"baseMasks"]) {
        if ([item isKindOfClass:NSDictionary.class]) [_baseMasks addObject:[item mutableCopy]];
    }
    _loaded = YES;
}

- (BOOL)reloadIfNeeded {
    __block BOOL didReload = NO;
    dispatch_sync(_queue, ^{
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:self->_storeFilePath error:nil];
        NSDate *mtime = attrs[NSFileModificationDate];
        NSTimeInterval diskTime = mtime ? mtime.timeIntervalSince1970 : 0;
        unsigned long long diskSize = attrs[NSFileSize] ? [attrs[NSFileSize] unsignedLongLongValue] : 0;
        if (!self->_loaded || fabs(diskTime - self->_lastMtime) > 0.0001 || diskSize != self->_lastFileSize) {
            [self withFileLockReadOnly:YES block:^{
                [self loadStateLockedFromDisk];
            }];
            didReload = YES;
        }
    });
    return didReload;
}

- (void)reloadForce {
    dispatch_sync(_queue, ^{
        [self withFileLockReadOnly:YES block:^{
            [self loadStateLockedFromDisk];
        }];
    });
}

- (void)withFileLockReadOnly:(BOOL)readOnly block:(void (^)(void))block {
    int fd = open(_lockFilePath.fileSystemRepresentation, O_CREAT | O_RDWR, 0644);
    if (fd >= 0) {
        flock(fd, readOnly ? LOCK_SH : LOCK_EX);
    }
    @try {
        if (block) block();
    } @finally {
        if (fd >= 0) {
            flock(fd, LOCK_UN);
            close(fd);
        }
    }
}

- (BOOL)mutateAtomically:(BOOL (^)(void))mutationBlock {
    __block BOOL mutated = NO;
    __block BOOL writeOK = YES;
    dispatch_sync(_queue, ^{
        [self withFileLockReadOnly:NO block:^{
            [self loadStateLockedFromDisk];
            if (!mutationBlock()) return;

            self->_revision++;
            NSDictionary *payload = @{
                @"schemaVersion": @(kLexiconStoreSchemaVersion),
                @"revision": @(self->_revision),
                @"archivedBaseVersion": self->_archivedBaseVersion ?: @"",
                @"entries": self->_entries,
                @"blocked": self->_blocked,
                @"baseMasks": self->_baseMasks,
            };
            NSError *serErr = nil;
            NSData *out = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&serErr];
            if (!out || serErr) {
                writeOK = NO;
                self->_lastWriteFailed = YES;
                return;
            }
            NSError *wrErr = nil;
            if (![out writeToFile:self->_storeFilePath options:NSDataWritingAtomic error:&wrErr]) {
                writeOK = NO;
                self->_lastWriteFailed = YES;
                IOSDebLog(@"[lexiconStore] write failed: %@", wrErr);
                return;
            }
            self->_lastWriteFailed = NO;
            mutated = YES;
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:self->_storeFilePath error:nil];
            NSDate *mtime = attrs[NSFileModificationDate];
            self->_lastMtime = mtime ? mtime.timeIntervalSince1970 : [[NSDate date] timeIntervalSince1970];
            self->_lastFileSize = attrs[NSFileSize] ? [attrs[NSFileSize] unsignedLongLongValue] : (unsigned long long)out.length;
        }];
    });
    if (mutated && writeOK) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)IOSDebLexiconUpdatedNotification, NULL, NULL, true);
    }
    return mutated && writeOK;
}

#pragma mark - Base Lexicon Integration

- (void)attachBaseWords:(NSDictionary<NSString *, NSDictionary *> *)baseWords {
    if (![baseWords isKindOfClass:NSDictionary.class] || !baseWords.count) return;
    dispatch_sync(_queue, ^{
        self->_baseWordsCache = [baseWords copy];
    });
}

- (NSDictionary<NSString *, NSDictionary *> *)resolvedBaseWordsLocked {
    if (_baseWordsCache.count > 0) return _baseWordsCache;
    if (!_baseLexiconPath.length) return @{};
    NSData *data = [NSData dataWithContentsOfFile:_baseLexiconPath];
    if (!data.length) return @{};
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([json isKindOfClass:NSDictionary.class] && [json[@"words"] isKindOfClass:NSDictionary.class]) {
        _baseWordsCache = json[@"words"];
    } else {
        _baseWordsCache = @{};
    }
    return _baseWordsCache;
}

- (NSUInteger)baseWordCount {
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{
        cnt = [self resolvedBaseWordsLocked].count;
    });
    return cnt;
}

- (BOOL)baseContainsExactMeaningLocked:(NSString *)word normalizedMeaning:(NSString *)meaning {
    NSDictionary *entry = [self resolvedBaseWordsLocked][word];
    NSArray *meanings = [entry[@"m"] isKindOfClass:NSArray.class] ? entry[@"m"] : nil;
    for (NSString *m in meanings) {
        NSString *normM = [self.class normalizeMeaning:m allowSingleChar:YES];
        if ([normM isEqualToString:meaning]) return YES;
    }
    return NO;
}

#pragma mark - Properties & Queries

- (NSInteger)revision {
    [self reloadIfNeeded];
    __block NSInteger rev = 0;
    dispatch_sync(_queue, ^{ rev = self->_revision; });
    return rev;
}

- (NSString *)archivedBaseVersion {
    [self reloadIfNeeded];
    __block NSString *v = @"";
    dispatch_sync(_queue, ^{ v = [self->_archivedBaseVersion copy]; });
    return v;
}

- (BOOL)lastWriteFailed {
    __block BOOL b = NO;
    dispatch_sync(_queue, ^{ b = self->_lastWriteFailed; });
    return b;
}

- (NSUInteger)activeCount {
    [self reloadIfNeeded];
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{
        for (NSDictionary *e in self->_entries) {
            if ([e[@"status"] isEqualToString:@"active"]) cnt++;
        }
    });
    return cnt;
}

- (NSUInteger)uniqueActiveWordCount {
    [self reloadIfNeeded];
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{
        NSMutableSet *words = [NSMutableSet set];
        for (NSDictionary *e in self->_entries) {
            if ([e[@"status"] isEqualToString:@"active"] && [e[@"word"] length]) {
                [words addObject:e[@"word"]];
            }
        }
        cnt = words.count;
    });
    return cnt;
}

- (NSUInteger)pendingCount {
    [self reloadIfNeeded];
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{
        for (NSDictionary *e in self->_entries) {
            if ([e[@"status"] isEqualToString:@"pending"]) cnt++;
        }
    });
    return cnt;
}

- (NSUInteger)blockedCount {
    [self reloadIfNeeded];
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{ cnt = self->_blocked.count; });
    return cnt;
}

- (NSUInteger)baseMaskCount {
    [self reloadIfNeeded];
    __block NSUInteger cnt = 0;
    dispatch_sync(_queue, ^{ cnt = self->_baseMasks.count; });
    return cnt;
}

- (NSArray<NSString *> *)distinctDomainTags {
    [self reloadIfNeeded];
    __block NSMutableOrderedSet *tags = [NSMutableOrderedSet orderedSet];
    dispatch_sync(_queue, ^{
        for (NSDictionary *e in self->_entries) {
            NSString *d = [e[@"domain"] isKindOfClass:NSString.class] ? e[@"domain"] : @"";
            if (d.length && ![d isEqualToString:@"未分类"] && ![d isEqualToString:@"即时指令"]) {
                [tags addObject:d];
            }
        }
    });
    return [tags array];
}

- (NSArray<NSDictionary *> *)allEntries {
    [self reloadIfNeeded];
    __block NSArray *copy = nil;
    dispatch_sync(_queue, ^{
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self->_entries.count];
        for (NSDictionary *d in self->_entries) [arr addObject:[d copy]];
        copy = [arr copy];
    });
    return copy;
}

- (NSArray<NSDictionary *> *)allBlocked {
    [self reloadIfNeeded];
    __block NSArray *copy = nil;
    dispatch_sync(_queue, ^{
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self->_blocked.count];
        for (NSDictionary *d in self->_blocked) [arr addObject:[d copy]];
        copy = [arr copy];
    });
    return copy;
}

- (NSArray<NSDictionary *> *)allBaseMasks {
    [self reloadIfNeeded];
    __block NSArray *copy = nil;
    dispatch_sync(_queue, ^{
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:self->_baseMasks.count];
        for (NSDictionary *d in self->_baseMasks) [arr addObject:[d copy]];
        copy = [arr copy];
    });
    return copy;
}

#pragma mark - Runtime Lookup Helpers

- (NSArray<NSString *> *)effectiveDynamicMeaningsForWord:(NSString *)word direction:(NSString *)direction {
    [self reloadIfNeeded];
    NSString *cleanWord = [self.class normalizeEnglishWord:word];
    if (!cleanWord.length) return @[];
    NSString *canonDir = [self.class canonicalDirection:direction];

    __block NSMutableArray<NSString *> *dirMatched = [NSMutableArray array];
    __block NSMutableArray<NSString *> *crossDir = [NSMutableArray array];
    dispatch_sync(_queue, ^{
        for (NSDictionary *e in self->_entries) {
            if (![e[@"status"] isEqualToString:@"active"]) continue;
            if (![e[@"word"] isEqualToString:cleanWord]) continue;
            NSString *m = e[@"meaning"];
            if (![m isKindOfClass:NSString.class] || !m.length) continue;
            if ([e[@"direction"] isEqualToString:canonDir]) {
                if (![dirMatched containsObject:m]) [dirMatched addObject:m];
            } else {
                if (![crossDir containsObject:m]) [crossDir addObject:m];
            }
        }
    });
    for (NSString *m in crossDir) {
        if (![dirMatched containsObject:m]) [dirMatched addObject:m];
    }
    return dirMatched;
}

- (BOOL)isBlockedLockedWord:(NSString *)cleanWord direction:(NSString *)canonDir normalizedMeaning:(NSString *)cleanMeaning {
    NSString *key = [self.class uniqueKeyForWord:cleanWord direction:canonDir meaning:cleanMeaning];
    for (NSDictionary *b in _blocked) {
        if ([b[@"key"] isEqualToString:key]) return YES;
        if ([b[@"word"] isEqualToString:cleanWord] && [b[@"meaning"] isEqualToString:cleanMeaning]) {
            // Also block matching direction or if zh2en/en2zh explicitly shares identical corrupted meaning
            if ([b[@"direction"] isEqualToString:canonDir]) return YES;
        }
    }
    for (NSDictionary *bm in _baseMasks) {
        if ([bm[@"word"] isEqualToString:cleanWord] && [bm[@"meaning"] isEqualToString:cleanMeaning]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)isBlockedWord:(NSString *)word direction:(NSString *)direction meaning:(NSString *)meaning {
    [self reloadIfNeeded];
    NSString *cleanWord = [self.class normalizeEnglishWord:word];
    NSString *cleanMeaning = [self.class normalizeMeaning:meaning allowSingleChar:YES];
    if (!cleanWord.length || !cleanMeaning.length) return NO;
    NSString *canonDir = [self.class canonicalDirection:direction];
    __block BOOL blocked = NO;
    dispatch_sync(_queue, ^{
        blocked = [self isBlockedLockedWord:cleanWord direction:canonDir normalizedMeaning:cleanMeaning];
    });
    return blocked;
}

#pragma mark - M2 Dual-Track Recording

- (IOSDebLexiconLearnOutcome)recordCloudAnswerWithWord:(NSString *)rawWord
                                               meaning:(NSString *)rawMeaning
                                             direction:(NSString *)direction
                                                domain:(nullable NSString *)domain
                                              examMode:(BOOL)examMode
                                      promoteThreshold:(NSInteger)promoteThreshold
                                               batchID:(nullable NSString *)batchID
                                       allowSingleChar:(BOOL)allowSingleChar
                                                source:(nullable NSString *)source
                                      outNormalizedKey:(NSString *_Nullable *_Nullable)outKey {
    NSString *cleanWord = [self.class normalizeEnglishWord:rawWord];
    NSString *cleanMeaning = [self.class normalizeMeaning:rawMeaning allowSingleChar:allowSingleChar];
    if (!cleanWord.length || !cleanMeaning.length) return IOSDebLexiconLearnSkippedInvalid;

    NSString *canonDir = [self.class canonicalDirection:direction];
    NSString *cleanDomain = [self.class sanitizeDomainTag:domain];
    if (!cleanDomain.length) cleanDomain = @"未分类";
    NSString *key = [self.class uniqueKeyForWord:cleanWord direction:canonDir meaning:cleanMeaning];
    if (outKey) *outKey = key;

    NSString *batch = batchID.length ? batchID : @"default";
    NSInteger effectiveThr = (promoteThreshold < 0) ? 2 : promoteThreshold;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    __block IOSDebLexiconLearnOutcome outcome = IOSDebLexiconLearnSkippedInvalid;
    BOOL saved = [self mutateAtomically:^BOOL {
        if ([self isBlockedLockedWord:cleanWord direction:canonDir normalizedMeaning:cleanMeaning]) {
            outcome = IOSDebLexiconLearnSkippedBlocked;
            return NO;
        }

        // If base lexicon already contains the exact meaning (and not masked), no need to write redundant entry
        if ([canonDir isEqualToString:@"en2zh"] &&
            [self baseContainsExactMeaningLocked:cleanWord normalizedMeaning:cleanMeaning]) {
            outcome = IOSDebLexiconLearnAlreadyInBase;
            return NO;
        }

        NSMutableDictionary *existing = nil;
        for (NSMutableDictionary *e in self->_entries) {
            if ([e[@"key"] isEqualToString:key]) {
                existing = e;
                break;
            }
        }

        if (existing) {
            // Update domain if previously unclassified
            if ((![existing[@"domain"] length] || [existing[@"domain"] isEqualToString:@"未分类"]) &&
                ![cleanDomain isEqualToString:@"未分类"]) {
                existing[@"domain"] = cleanDomain;
            }
            if ([existing[@"status"] isEqualToString:@"active"]) {
                outcome = IOSDebLexiconLearnAlreadyInBase;
                return NO;
            }
            // Pending item:
            if (!examMode) {
                existing[@"status"] = @"active";
                existing[@"source"] = source.length ? source : @"即时反馈转正";
                existing[@"updatedAt"] = @(now);
                outcome = IOSDebLexiconLearnPromotedActive;
                return YES;
            }
            // Track B cross-batch anti-spam increment
            NSMutableArray *batches = [existing[@"batches"] isKindOfClass:NSArray.class]
                ? [existing[@"batches"] mutableCopy] : [NSMutableArray array];
            if ([batches containsObject:batch]) {
                outcome = IOSDebLexiconLearnRecordedPending;
                return NO; // Same batch cannot double-count
            }
            [batches addObject:batch];
            if (batches.count > 20) [batches removeObjectAtIndex:0];
            existing[@"batches"] = batches;
            existing[@"lastBatch"] = batch;
            NSInteger cnt = [existing[@"consistencyCount"] integerValue] + 1;
            existing[@"consistencyCount"] = @(cnt);
            existing[@"updatedAt"] = @(now);
            if (effectiveThr > 0 && cnt >= effectiveThr) {
                existing[@"status"] = @"active";
                existing[@"source"] = @"测验跨批达标转正";
                outcome = IOSDebLexiconLearnPromotedActive;
            } else {
                outcome = IOSDebLexiconLearnRecordedPending;
            }
            return YES;
        }

        NSString *status = examMode ? @"pending" : @"active";
        NSString *srcText = source.length ? source : (examMode ? @"测验模式" : @"即时反馈");
        NSMutableDictionary *record = [@{
            @"key": key,
            @"word": cleanWord,
            @"meaning": cleanMeaning,
            @"direction": canonDir,
            @"domain": cleanDomain,
            @"status": status,
            @"consistencyCount": @(1),
            @"batches": @[batch],
            @"lastBatch": batch,
            @"source": srcText,
            @"isBasePatch": @NO,
            @"updatedAt": @(now),
        } mutableCopy];
        [self->_entries insertObject:record atIndex:0];
        outcome = examMode ? IOSDebLexiconLearnRecordedPending : IOSDebLexiconLearnSavedActive;
        return YES;
    }];

    if (!saved && _lastWriteFailed) {
        return IOSDebLexiconLearnWriteFailed;
    }
    return outcome;
}

#pragma mark - M4 Management Actions

- (NSInteger)promoteAllPending {
    __block NSInteger count = 0;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    [self mutateAtomically:^BOOL {
        for (NSMutableDictionary *e in self->_entries) {
            if ([e[@"status"] isEqualToString:@"pending"]) {
                e[@"status"] = @"active";
                e[@"source"] = @"一键批量转正";
                e[@"updatedAt"] = @(now);
                count++;
            }
        }
        return count > 0;
    }];
    return count;
}

- (BOOL)promotePendingKey:(NSString *)key {
    if (!key.length) return NO;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    return [self mutateAtomically:^BOOL {
        for (NSMutableDictionary *e in self->_entries) {
            if ([e[@"key"] isEqualToString:key] && [e[@"status"] isEqualToString:@"pending"]) {
                e[@"status"] = @"active";
                e[@"source"] = @"人工确认转正";
                e[@"updatedAt"] = @(now);
                return YES;
            }
        }
        return NO;
    }];
}

- (BOOL)discardEntryKey:(NSString *)key {
    if (!key.length) return NO;
    return [self mutateAtomically:^BOOL {
        for (NSUInteger i = 0; i < self->_entries.count; i++) {
            if ([self->_entries[i][@"key"] isEqualToString:key]) {
                [self->_entries removeObjectAtIndex:i];
                return YES;
            }
        }
        return NO;
    }];
}

- (NSInteger)rollbackPendingBatch:(NSString *)batchID {
    if (!batchID.length) return 0;
    __block NSInteger removed = 0;
    [self mutateAtomically:^BOOL {
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self->_entries.count; i++) {
            NSDictionary *e = self->_entries[i];
            if ([e[@"status"] isEqualToString:@"pending"] && [e[@"lastBatch"] isEqualToString:batchID]) {
                [toRemove addIndex:i];
            }
        }
        removed = (NSInteger)toRemove.count;
        if (removed > 0) [self->_entries removeObjectsAtIndexes:toRemove];
        return removed > 0;
    }];
    return removed;
}

- (BOOL)editActiveKey:(NSString *)key
           newMeaning:(NSString *)rawNewMeaning
             blockOld:(BOOL)blockOld
                error:(NSError *_Nullable *_Nullable)error {
    BOOL allowSingle = [self.class isSingleCJKMeaning:rawNewMeaning];
    NSString *cleanNew = [self.class normalizeMeaning:rawNewMeaning allowSingleChar:allowSingle];
    if (!cleanNew.length) {
        if (error) *error = [NSError errorWithDomain:@"IOSDebLexiconStore" code:1 userInfo:@{NSLocalizedDescriptionKey: @"译文须保持 2~60 个有效字符（禁止空串与无效单字碎片）"}];
        return NO;
    }

    __block NSError *innerErr = nil;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL ok = [self mutateAtomically:^BOOL {
        NSMutableDictionary *target = nil;
        for (NSMutableDictionary *e in self->_entries) {
            if ([e[@"key"] isEqualToString:key]) {
                target = e;
                break;
            }
        }
        if (!target) {
            innerErr = [NSError errorWithDomain:@"IOSDebLexiconStore" code:2 userInfo:@{NSLocalizedDescriptionKey: @"未找到该词条，可能已被其他进程删除"}];
            return NO;
        }
        NSString *oldMeaning = target[@"meaning"] ?: @"";
        NSString *word = target[@"word"] ?: @"";
        NSString *dir = target[@"direction"] ?: @"en2zh";
        NSString *newKey = [self.class uniqueKeyForWord:word direction:dir meaning:cleanNew];
        if ([newKey isEqualToString:key]) {
            return NO; // Unchanged
        }
        for (NSDictionary *other in self->_entries) {
            if ([other[@"key"] isEqualToString:newKey]) {
                innerErr = [NSError errorWithDomain:@"IOSDebLexiconStore" code:3 userInfo:@{NSLocalizedDescriptionKey: @"修改后的词义已存在于动态词库中，无需重复添加"}];
                return NO;
            }
        }

        if (blockOld && oldMeaning.length > 0) {
            BOOL alreadyBlocked = NO;
            for (NSDictionary *b in self->_blocked) {
                if ([b[@"key"] isEqualToString:key]) { alreadyBlocked = YES; break; }
            }
            if (!alreadyBlocked) {
                [self->_blocked insertObject:[@{
                    @"key": key,
                    @"word": word,
                    @"meaning": oldMeaning,
                    @"direction": dir,
                    @"domain": target[@"domain"] ?: @"未分类",
                    @"source": @"改义自动屏蔽旧误义",
                    @"updatedAt": @(now),
                } mutableCopy] atIndex:0];
            }
        }

        target[@"key"] = newKey;
        target[@"meaning"] = cleanNew;
        target[@"status"] = @"active";
        target[@"source"] = @"人工改义生效";
        target[@"updatedAt"] = @(now);
        return YES;
    }];
    if (error && innerErr) *error = innerErr;
    return ok;
}

- (BOOL)blockEntryKey:(NSString *)key source:(nullable NSString *)source {
    if (!key.length) return NO;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    return [self mutateAtomically:^BOOL {
        NSUInteger idx = NSNotFound;
        NSMutableDictionary *target = nil;
        for (NSUInteger i = 0; i < self->_entries.count; i++) {
            if ([self->_entries[i][@"key"] isEqualToString:key]) {
                idx = i;
                target = self->_entries[i];
                break;
            }
        }
        if (idx == NSNotFound || !target) return NO;
        [self->_entries removeObjectAtIndex:idx];
        for (NSDictionary *b in self->_blocked) {
            if ([b[@"key"] isEqualToString:key]) return YES;
        }
        [self->_blocked insertObject:[@{
            @"key": key,
            @"word": target[@"word"] ?: @"",
            @"meaning": target[@"meaning"] ?: @"",
            @"direction": target[@"direction"] ?: @"en2zh",
            @"domain": target[@"domain"] ?: @"未分类",
            @"source": source.length ? source : @"人工主动屏蔽",
            @"updatedAt": @(now),
        } mutableCopy] atIndex:0];
        return YES;
    }];
}

- (NSInteger)unblockKeys:(NSArray<NSString *> *)keys {
    if (!keys.count) return 0;
    NSSet *keySet = [NSSet setWithArray:keys];
    __block NSInteger count = 0;
    [self mutateAtomically:^BOOL {
        NSMutableIndexSet *remB = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self->_blocked.count; i++) {
            if ([keySet containsObject:self->_blocked[i][@"key"]]) [remB addIndex:i];
        }
        NSMutableIndexSet *remM = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self->_baseMasks.count; i++) {
            if ([keySet containsObject:self->_baseMasks[i][@"key"]]) [remM addIndex:i];
        }
        count = (NSInteger)(remB.count + remM.count);
        if (remB.count) [self->_blocked removeObjectsAtIndexes:remB];
        if (remM.count) [self->_baseMasks removeObjectsAtIndexes:remM];
        return count > 0;
    }];
    return count;
}

- (NSInteger)unblockAll {
    __block NSInteger count = 0;
    [self mutateAtomically:^BOOL {
        count = (NSInteger)(self->_blocked.count + self->_baseMasks.count);
        if (count == 0) return NO;
        [self->_blocked removeAllObjects];
        [self->_baseMasks removeAllObjects];
        return YES;
    }];
    return count;
}

#pragma mark - M4 Base Lexicon Inline Patching

- (NSArray<NSDictionary *> *)searchBaseWordsMatching:(nullable NSString *)keyword limit:(NSUInteger)limit {
    [self reloadIfNeeded];
    NSUInteger maxCount = limit > 0 ? limit : 30;
    NSString *q = [[keyword ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];

    __block NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    dispatch_sync(_queue, ^{
        NSDictionary *base = [self resolvedBaseWordsLocked];
        if (!base.count) return;

        // If query is empty, return ONLY base words that have dynamic patches or base masks
        if (!q.length) {
            NSMutableOrderedSet *modWords = [NSMutableOrderedSet orderedSet];
            for (NSDictionary *e in self->_entries) {
                if ([e[@"isBasePatch"] boolValue] && [e[@"word"] length]) [modWords addObject:e[@"word"]];
            }
            for (NSDictionary *m in self->_baseMasks) {
                if ([m[@"word"] length]) [modWords addObject:m[@"word"]];
            }
            for (NSString *w in modWords) {
                NSDictionary *rec = base[w];
                if (rec) {
                    [results addObject:@{@"word": w, @"meanings": rec[@"m"] ?: @[], @"modified": @YES}];
                    if (results.count >= maxCount) break;
                }
            }
            return;
        }

        // Exact headword match first
        NSDictionary *exact = base[q];
        if (exact) {
            [results addObject:@{@"word": q, @"meanings": exact[@"m"] ?: @[], @"modified": @NO}];
        }

        NSArray<NSString *> *sortedKeys = [[base allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *w in sortedKeys) {
            if ([w isEqualToString:q]) continue;
            NSDictionary *rec = base[w];
            BOOL hit = [w containsString:q];
            if (!hit) {
                for (NSString *m in rec[@"m"]) {
                    if ([m.lowercaseString containsString:q]) { hit = YES; break; }
                }
            }
            if (hit) {
                [results addObject:@{@"word": w, @"meanings": rec[@"m"] ?: @[], @"modified": @NO}];
                if (results.count >= maxCount) break;
            }
        }
    });
    return results;
}

- (nullable NSDictionary *)baseWordRecordForWord:(NSString *)word {
    NSString *clean = [self.class normalizeEnglishWord:word];
    if (!clean.length) return nil;
    __block NSDictionary *out = nil;
    dispatch_sync(_queue, ^{
        NSDictionary *rec = [self resolvedBaseWordsLocked][clean];
        if (rec) out = @{@"word": clean, @"meanings": rec[@"m"] ?: @[]};
    });
    return out;
}

- (BOOL)supplementBaseWord:(NSString *)rawWord
                 direction:(NSString *)direction
                   meaning:(NSString *)rawMeaning
                    domain:(nullable NSString *)domain
                     error:(NSError *_Nullable *_Nullable)error {
    NSString *cleanWord = [self.class normalizeEnglishWord:rawWord];
    BOOL allowSingle = [self.class isSingleCJKMeaning:rawMeaning];
    NSString *cleanMeaning = [self.class normalizeMeaning:rawMeaning allowSingleChar:allowSingle];
    if (!cleanWord.length || !cleanMeaning.length) {
        if (error) *error = [NSError errorWithDomain:@"IOSDebLexiconStore" code:1 userInfo:@{NSLocalizedDescriptionKey: @"补充词条与义项须满足全局规范（译文 2~60 字符）"}];
        return NO;
    }
    NSString *canonDir = [self.class canonicalDirection:direction];
    NSString *cleanDomain = [self.class sanitizeDomainTag:domain];
    if (!cleanDomain.length) cleanDomain = @"基础库补义";
    NSString *key = [self.class uniqueKeyForWord:cleanWord direction:canonDir meaning:cleanMeaning];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    __block NSError *innerErr = nil;
    BOOL ok = [self mutateAtomically:^BOOL {
        for (NSUInteger i = 0; i < self->_baseMasks.count; i++) {
            if ([self->_baseMasks[i][@"key"] isEqualToString:key]) {
                [self->_baseMasks removeObjectAtIndex:i];
                break;
            }
        }
        for (NSUInteger i = 0; i < self->_blocked.count; i++) {
            if ([self->_blocked[i][@"key"] isEqualToString:key]) {
                [self->_blocked removeObjectAtIndex:i];
                break;
            }
        }
        for (NSMutableDictionary *e in self->_entries) {
            if ([e[@"key"] isEqualToString:key]) {
                if ([e[@"status"] isEqualToString:@"active"]) {
                    innerErr = [NSError errorWithDomain:@"IOSDebLexiconStore" code:3 userInfo:@{NSLocalizedDescriptionKey: @"该补充义项已在正式生效区"}];
                    return NO;
                }
                e[@"status"] = @"active";
                e[@"isBasePatch"] = @YES;
                e[@"source"] = @"基础库直改补义";
                e[@"updatedAt"] = @(now);
                return YES;
            }
        }
        [self->_entries insertObject:[@{
            @"key": key,
            @"word": cleanWord,
            @"meaning": cleanMeaning,
            @"direction": canonDir,
            @"domain": cleanDomain,
            @"status": @"active",
            @"consistencyCount": @(1),
            @"batches": @[@"手动补充"],
            @"lastBatch": @"手动补充",
            @"source": @"基础库直改补义",
            @"isBasePatch": @YES,
            @"updatedAt": @(now),
        } mutableCopy] atIndex:0];
        return YES;
    }];
    if (error && innerErr) *error = innerErr;
    return ok;
}

- (BOOL)maskBaseWord:(NSString *)rawWord direction:(NSString *)direction oldMeaning:(NSString *)rawOldMeaning {
    NSString *cleanWord = [self.class normalizeEnglishWord:rawWord];
    NSString *cleanMeaning = [self.class normalizeMeaning:rawOldMeaning allowSingleChar:YES];
    if (!cleanWord.length || !cleanMeaning.length) return NO;
    NSString *canonDir = [self.class canonicalDirection:direction];
    NSString *key = [self.class uniqueKeyForWord:cleanWord direction:canonDir meaning:cleanMeaning];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    return [self mutateAtomically:^BOOL {
        for (NSDictionary *bm in self->_baseMasks) {
            if ([bm[@"key"] isEqualToString:key]) return NO;
        }
        [self->_baseMasks insertObject:[@{
            @"key": key,
            @"word": cleanWord,
            @"meaning": cleanMeaning,
            @"direction": canonDir,
            @"domain": @"基础库屏蔽",
            @"source": @"基础库旧义屏蔽",
            @"updatedAt": @(now),
        } mutableCopy] atIndex:0];
        return YES;
    }];
}

- (BOOL)unmaskBaseKey:(NSString *)key {
    return [self unblockKeys:key.length ? @[key] : @[]] > 0;
}

- (void)clearDynamicLexiconKeepingBlocked:(BOOL)keepBlocked {
    [self mutateAtomically:^BOOL {
        BOOL changed = self->_entries.count > 0 || (!keepBlocked && (self->_blocked.count > 0 || self->_baseMasks.count > 0));
        [self->_entries removeAllObjects];
        if (!keepBlocked) {
            [self->_blocked removeAllObjects];
            [self->_baseMasks removeAllObjects];
        }
        return changed;
    }];
}

- (NSString *)exportActiveLexiconTSV {
    [self reloadIfNeeded];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSDictionary *e in self.allEntries) {
        if (![e[@"status"] isEqualToString:@"active"]) continue;
        [lines addObject:[NSString stringWithFormat:@"%@\t%@\t%@\t%@",
                          e[@"word"] ?: @"", e[@"direction"] ?: @"en2zh",
                          e[@"meaning"] ?: @"", e[@"domain"] ?: @"未分类"]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)exportActiveLexiconJSONString {
    [self reloadIfNeeded];
    NSMutableArray *active = [NSMutableArray array];
    for (NSDictionary *e in self.allEntries) {
        if ([e[@"status"] isEqualToString:@"active"]) [active addObject:e];
    }
    NSDictionary *payload = @{@"exportedAt": @([[NSDate date] timeIntervalSince1970]), @"entries": active};
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    return data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}") : @"{}";
}

#pragma mark - M5 Post-Upgrade Auto Archive Dedup

- (NSInteger)reconcileArchiveWithBaseWords:(NSDictionary<NSString *, NSDictionary *> *)baseWords
                               baseVersion:(NSString *)baseVersion {
    if (!baseWords.count || !baseVersion.length) return 0;
    [self attachBaseWords:baseWords];

    __block NSInteger archivedCount = 0;
    [self mutateAtomically:^BOOL {
        if ([self->_archivedBaseVersion isEqualToString:baseVersion]) {
            return NO;
        }
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self->_entries.count; i++) {
            NSDictionary *e = self->_entries[i];
            if (![e[@"status"] isEqualToString:@"active"]) continue;
            NSString *word = e[@"word"] ?: @"";
            NSString *meaning = e[@"meaning"] ?: @"";
            NSString *dir = e[@"direction"] ?: @"en2zh";
            if ([self baseContainsExactMeaningLocked:word normalizedMeaning:meaning]) {
                // Keep if user explicitly masked or altered away from base; otherwise archive duplicate.
                BOOL masked = NO;
                for (NSDictionary *bm in self->_baseMasks) {
                    if ([bm[@"word"] isEqualToString:word] && [bm[@"meaning"] isEqualToString:meaning] &&
                        [bm[@"direction"] isEqualToString:dir]) {
                        masked = YES;
                        break;
                    }
                }
                if (!masked) {
                    [toRemove addIndex:i];
                }
            }
        }
        archivedCount = (NSInteger)toRemove.count;
        if (archivedCount > 0) {
            [self->_entries removeObjectsAtIndexes:toRemove];
        }
        self->_archivedBaseVersion = [baseVersion copy];
        return YES;
    }];
    if (archivedCount > 0) {
        IOSDebLog(@"[lexiconStore] post-upgrade archived %ld redundant dynamic entries for v%@",
                  (long)archivedCount, baseVersion);
    }
    return archivedCount;
}

@end
