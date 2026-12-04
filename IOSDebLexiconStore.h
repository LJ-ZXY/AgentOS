#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const IOSDebLexiconUpdatedNotification;

typedef NS_ENUM(NSInteger, IOSDebLexiconLearnOutcome) {
    IOSDebLexiconLearnSkippedDisabled = 0,
    IOSDebLexiconLearnSkippedInvalid,
    IOSDebLexiconLearnSkippedBlocked,
    IOSDebLexiconLearnAlreadyInBase,
    IOSDebLexiconLearnRecordedPending,
    IOSDebLexiconLearnPromotedActive,
    IOSDebLexiconLearnSavedActive,
    IOSDebLexiconLearnWriteFailed
};

@interface IOSDebLexiconStore : NSObject

+ (instancetype)shared;

/// Designated initializer for isolated unit tests. Passing nil resolves the default on-device paths.
- (instancetype)initWithDirectory:(nullable NSString *)directoryPath
                  baseLexiconPath:(nullable NSString *)baseLexiconPath;

+ (nullable NSString *)defaultBaseLexiconPath;

/// Global canonical normalization helpers shared across M2 / M3 / M4 / M5.
+ (NSString *)normalizeEnglishWord:(nullable NSString *)word;
+ (NSString *)normalizeMeaning:(nullable NSString *)meaning allowSingleChar:(BOOL)allowSingleChar;
+ (BOOL)isSingleCJKMeaning:(nullable NSString *)meaning;
+ (NSString *)sanitizeDomainTag:(nullable NSString *)tag;
+ (NSString *)uniqueKeyForWord:(NSString *)word
                     direction:(NSString *)direction
                       meaning:(NSString *)meaning;

@property (nonatomic, readonly) NSInteger revision;
@property (nonatomic, copy, readonly) NSString *directoryPath;
@property (nonatomic, copy, readonly) NSString *archivedBaseVersion;
@property (nonatomic, assign, readonly) NSUInteger baseWordCount;
@property (nonatomic, assign, readonly) BOOL lastWriteFailed;

- (BOOL)reloadIfNeeded;
- (void)reloadForce;

/// Inject already-parsed base lexicon words from IOSDebLexicon in SpringBoard to avoid double parsing.
- (void)attachBaseWords:(NSDictionary<NSString *, NSDictionary *> *)baseWords;

/// Metrics adhering strictly to unique-key statistical formula.
- (NSUInteger)activeCount;
- (NSUInteger)uniqueActiveWordCount;
- (NSUInteger)pendingCount;
- (NSUInteger)blockedCount;
- (NSUInteger)baseMaskCount;
- (NSArray<NSString *> *)distinctDomainTags;

/// Read-only snapshots of dictionaries.
- (NSArray<NSDictionary *> *)allEntries;
- (NSArray<NSDictionary *> *)allBlocked;
- (NSArray<NSDictionary *> *)allBaseMasks;

/// Runtime matching helpers (automatically check revision before returning).
- (NSArray<NSString *> *)effectiveDynamicMeaningsForWord:(NSString *)word
                                               direction:(NSString *)direction;
- (BOOL)isBlockedWord:(NSString *)word
            direction:(NSString *)direction
              meaning:(NSString *)meaning;

/// M2 Dual-track recording.
- (IOSDebLexiconLearnOutcome)recordCloudAnswerWithWord:(NSString *)rawWord
                                               meaning:(NSString *)rawMeaning
                                             direction:(NSString *)direction
                                                domain:(nullable NSString *)domain
                                              examMode:(BOOL)examMode
                                      promoteThreshold:(NSInteger)promoteThreshold
                                               batchID:(nullable NSString *)batchID
                                       allowSingleChar:(BOOL)allowSingleChar
                                                source:(nullable NSString *)source
                                      outNormalizedKey:(NSString *_Nullable *_Nullable)outKey;

/// M4 Settings UI / Management actions (all atomic with revision bump + Darwin notify).
- (NSInteger)promoteAllPending;
- (BOOL)promotePendingKey:(NSString *)key;
- (BOOL)discardEntryKey:(NSString *)key;
- (NSInteger)rollbackPendingBatch:(NSString *)batchID;
- (BOOL)editActiveKey:(NSString *)key
           newMeaning:(NSString *)rawNewMeaning
             blockOld:(BOOL)blockOld
                error:(NSError *_Nullable *_Nullable)error;
- (BOOL)blockEntryKey:(NSString *)key source:(nullable NSString *)source;
- (NSInteger)unblockKeys:(NSArray<NSString *> *)keys;
- (NSInteger)unblockAll;

/// Base-lexicon inline inspection and patching for M4.
- (NSArray<NSDictionary *> *)searchBaseWordsMatching:(nullable NSString *)keyword limit:(NSUInteger)limit;
- (nullable NSDictionary *)baseWordRecordForWord:(NSString *)word;
- (BOOL)supplementBaseWord:(NSString *)rawWord
                 direction:(NSString *)direction
                   meaning:(NSString *)rawMeaning
                    domain:(nullable NSString *)domain
                     error:(NSError *_Nullable *_Nullable)error;
- (BOOL)maskBaseWord:(NSString *)rawWord
           direction:(NSString *)direction
          oldMeaning:(NSString *)rawOldMeaning;
- (BOOL)unmaskBaseKey:(NSString *)key;

- (void)clearDynamicLexiconKeepingBlocked:(BOOL)keepBlocked;
- (NSString *)exportActiveLexiconTSV;
- (NSString *)exportActiveLexiconJSONString;

/// M5 Post-upgrade auto-archive dedup when bundled base lexicon advances version.
- (NSInteger)reconcileArchiveWithBaseWords:(NSDictionary<NSString *, NSDictionary *> *)baseWords
                               baseVersion:(NSString *)baseVersion;

@end

NS_ASSUME_NONNULL_END
