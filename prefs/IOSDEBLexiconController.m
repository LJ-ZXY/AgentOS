#import "IOSDEBLexiconController.h"
#import "IOSDebLexiconStore.h"
#import "IOSDebStore.h"

typedef NS_ENUM(NSInteger, IOSDEBLexiconSegment) {
    IOSDEBLexiconSegmentAll = 0,
    IOSDEBLexiconSegmentPending = 1,
    IOSDEBLexiconSegmentActive = 2,
    IOSDEBLexiconSegmentBlocked = 3,
    IOSDEBLexiconSegmentBasePatch = 4
};

@interface IOSDEBLexiconController () <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating>
@end

@implementation IOSDEBLexiconController {
    UITableView *_tableView;
    UISearchController *_searchController;

    // Header UI
    UIView *_headerWrapper;
    UILabel *_baseStatValueLabel;
    UILabel *_activeStatValueLabel;
    UILabel *_pendingStatValueLabel;
    UILabel *_revisionBadgeLabel;
    UILabel *_writeWarnLabel;
    UISegmentedControl *_segmentControl;
    UIButton *_directionFilterBtn;
    UIButton *_domainFilterBtn;
    UIButton *_quickAddBtn;

    // Filter state
    IOSDEBLexiconSegment _selectedSegment;
    NSString *_selectedDirection; // @"", @"en2zh", @"zh2en"
    NSString *_selectedDomain;    // @"", or domain name
    NSString *_searchQuery;

    // Data sections rendered as @[ @{@"title": NSString, @"kind": NSString, @"rows": NSArray<NSDictionary *>} ]
    NSArray<NSDictionary *> *_sections;
    BOOL _batchEditing;
    UIBarButtonItem *_batchDoneItem;
    UIBarButtonItem *_batchSelectItem;
    UIBarButtonItem *_moreMenuItem;
    UIToolbar *_batchToolbar;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"词库管理";
    self.definesPresentationContext = YES;
    if (@available(iOS 13.0, *)) {
        self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    }

    _selectedSegment = IOSDEBLexiconSegmentAll;
    _selectedDirection = @"";
    _selectedDomain = @"";
    _searchQuery = @"";

    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    _searchController.hidesNavigationBarDuringPresentation = NO;
    _searchController.searchBar.placeholder = @"搜索英文单词、中文释义或批次ID";
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;

    _moreMenuItem = [[UIBarButtonItem alloc] initWithTitle:@"操作 ▾"
                                                     style:UIBarButtonItemStylePlain
                                                    target:self
                                                    action:@selector(onMoreActions:)];
    _batchSelectItem = [[UIBarButtonItem alloc] initWithTitle:@"多选"
                                                        style:UIBarButtonItemStylePlain
                                                       target:self
                                                       action:@selector(onToggleBatchEdit)];
    _batchDoneItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                      style:UIBarButtonItemStyleDone
                                                     target:self
                                                     action:@selector(onToggleBatchEdit)];
    [self refreshNavItems];

    _tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    _tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.allowsMultipleSelectionDuringEditing = YES;
    _tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:_tableView];

    [self buildHeaderView];
    [self buildBatchToolbar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onWillEnterForeground)
                                                 name:UIApplicationWillEnterForegroundNotification
                                               object:nil];

    [self reloadDataFromStoreForce:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadDataFromStoreForce:YES];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutHeaderHeightIfNeeded];
    [self layoutBatchToolbar];
}

- (void)onWillEnterForeground {
    [self reloadDataFromStoreForce:YES];
}

- (void)refreshNavItems {
    if (_batchEditing) {
        self.navigationItem.rightBarButtonItems = @[_batchDoneItem];
    } else {
        self.navigationItem.rightBarButtonItems = @[_moreMenuItem, _batchSelectItem];
    }
}

#pragma mark - Header & Batch Toolbar Construction

- (void)buildHeaderView {
    CGFloat width = self.view.bounds.size.width > 0 ? self.view.bounds.size.width : 375.0;
    _headerWrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 198)];
    _headerWrapper.backgroundColor = [UIColor clearColor];

    // Summary Card
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 13.0, *)) {
        card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    } else {
        card.backgroundColor = [UIColor whiteColor];
    }
    card.layer.cornerRadius = 14;
    card.layer.masksToBounds = YES;
    [_headerWrapper addSubview:card];

    _revisionBadgeLabel = [[UILabel alloc] init];
    _revisionBadgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _revisionBadgeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    _revisionBadgeLabel.textColor = [UIColor secondaryLabelColor];
    _revisionBadgeLabel.textAlignment = NSTextAlignmentRight;
    [card addSubview:_revisionBadgeLabel];

    UILabel *cardTitle = [[UILabel alloc] init];
    cardTitle.translatesAutoresizingMaskIntoConstraints = NO;
    cardTitle.text = @"三区合一动态自学习词库";
    cardTitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    cardTitle.textColor = [UIColor secondaryLabelColor];
    [card addSubview:cardTitle];

    _baseStatValueLabel = [self makeStatValueLabelWithColor:[UIColor labelColor]];
    _activeStatValueLabel = [self makeStatValueLabelWithColor:[UIColor systemGreenColor]];
    _pendingStatValueLabel = [self makeStatValueLabelWithColor:[UIColor systemOrangeColor]];

    UIView *col1 = [self makeStatColumn:_baseStatValueLabel caption:@"内置基础"];
    UIView *col2 = [self makeStatColumn:_activeStatValueLabel caption:@"正式生效"];
    UIView *col3 = [self makeStatColumn:_pendingStatValueLabel caption:@"待确认观察"];

    UIStackView *statsStack = [[UIStackView alloc] initWithArrangedSubviews:@[col1, col2, col3]];
    statsStack.translatesAutoresizingMaskIntoConstraints = NO;
    statsStack.axis = UILayoutConstraintAxisHorizontal;
    statsStack.distribution = UIStackViewDistributionFillEqually;
    statsStack.spacing = 6;
    [card addSubview:statsStack];

    _writeWarnLabel = [[UILabel alloc] init];
    _writeWarnLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _writeWarnLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    _writeWarnLabel.textColor = [UIColor systemOrangeColor];
    _writeWarnLabel.text = @"⚠ 上次落盘写入受阻，部分新词暂存内存";
    _writeWarnLabel.hidden = YES;
    [card addSubview:_writeWarnLabel];

    // 5-Segment filter
    _segmentControl = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"待确认", @"正式", @"已屏蔽", @"基础直改"]];
    _segmentControl.translatesAutoresizingMaskIntoConstraints = NO;
    _segmentControl.selectedSegmentIndex = 0;
    [_segmentControl addTarget:self action:@selector(onSegmentChanged) forControlEvents:UIControlEventValueChanged];
    [_headerWrapper addSubview:_segmentControl];

    // Sub-filter row: direction, domain, quick add
    _directionFilterBtn = [self makeFilterPillWithTitle:@"方向: 全部 ▾" tint:[UIColor labelColor] action:@selector(onPickDirection)];
    _domainFilterBtn = [self makeFilterPillWithTitle:@"领域: 全部 ▾" tint:[UIColor labelColor] action:@selector(onPickDomain)];
    _quickAddBtn = [self makeFilterPillWithTitle:@"+ 补充词条" tint:[UIColor systemBlueColor] action:@selector(promptAddWord)];

    UIStackView *filterStack = [[UIStackView alloc] initWithArrangedSubviews:@[_directionFilterBtn, _domainFilterBtn, _quickAddBtn]];
    filterStack.translatesAutoresizingMaskIntoConstraints = NO;
    filterStack.axis = UILayoutConstraintAxisHorizontal;
    filterStack.spacing = 8;
    filterStack.distribution = UIStackViewDistributionFillProportionally;
    [_headerWrapper addSubview:filterStack];

    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:_headerWrapper.topAnchor constant:10],
        [card.leadingAnchor constraintEqualToAnchor:_headerWrapper.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:_headerWrapper.trailingAnchor constant:-16],

        [cardTitle.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [cardTitle.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [_revisionBadgeLabel.centerYAnchor constraintEqualToAnchor:cardTitle.centerYAnchor],
        [_revisionBadgeLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],

        [statsStack.topAnchor constraintEqualToAnchor:cardTitle.bottomAnchor constant:8],
        [statsStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:8],
        [statsStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],

        [_writeWarnLabel.topAnchor constraintEqualToAnchor:statsStack.bottomAnchor constant:4],
        [_writeWarnLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [_writeWarnLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [_writeWarnLabel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-8],

        [_segmentControl.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:10],
        [_segmentControl.leadingAnchor constraintEqualToAnchor:_headerWrapper.leadingAnchor constant:16],
        [_segmentControl.trailingAnchor constraintEqualToAnchor:_headerWrapper.trailingAnchor constant:-16],

        [filterStack.topAnchor constraintEqualToAnchor:_segmentControl.bottomAnchor constant:8],
        [filterStack.leadingAnchor constraintEqualToAnchor:_headerWrapper.leadingAnchor constant:16],
        [filterStack.trailingAnchor constraintEqualToAnchor:_headerWrapper.trailingAnchor constant:-16],
        [filterStack.heightAnchor constraintEqualToConstant:30],
        [filterStack.bottomAnchor constraintEqualToAnchor:_headerWrapper.bottomAnchor constant:-6],
    ]];

    _tableView.tableHeaderView = _headerWrapper;
}

- (UILabel *)makeStatValueLabelWithColor:(UIColor *)color {
    UILabel *lbl = [[UILabel alloc] init];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:20 weight:UIFontWeightBold];
    lbl.textColor = color;
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.7;
    return lbl;
}

- (UIView *)makeStatColumn:(UILabel *)valueLabel caption:(NSString *)caption {
    UILabel *cap = [[UILabel alloc] init];
    cap.text = caption;
    cap.font = [UIFont systemFontOfSize:11];
    cap.textColor = [UIColor secondaryLabelColor];
    cap.textAlignment = NSTextAlignmentCenter;

    UIStackView *sv = [[UIStackView alloc] initWithArrangedSubviews:@[valueLabel, cap]];
    sv.axis = UILayoutConstraintAxisVertical;
    sv.spacing = 2;
    return sv;
}

- (UIButton *)makeFilterPillWithTitle:(NSString *)title tint:(UIColor *)tint action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.layer.cornerRadius = 8;
    btn.layer.masksToBounds = YES;
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
        cfg.baseBackgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        cfg.baseForegroundColor = tint ?: [UIColor labelColor];
        cfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 10, 4, 10);
        cfg.titleLineBreakMode = NSLineBreakByTruncatingTail;
        cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
            NSMutableDictionary *m = [incoming mutableCopy];
            m[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
            return m;
        };
        cfg.title = title;
        btn.configuration = cfg;
    } else {
        [btn setTitle:title forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        btn.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        btn.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        [btn setTitleColor:(tint ?: [UIColor labelColor]) forState:UIControlStateNormal];
    }
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)applyTitle:(NSString *)title toFilterButton:(UIButton *)btn {
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *cfg = [btn.configuration copy];
        if (cfg) {
            cfg.title = title;
            btn.configuration = cfg;
            return;
        }
    }
    [btn setTitle:title forState:UIControlStateNormal];
}

- (void)layoutHeaderHeightIfNeeded {
    if (!_headerWrapper || _tableView.bounds.size.width <= 0) return;
    CGFloat targetW = _tableView.bounds.size.width;
    CGSize fitting = [_headerWrapper systemLayoutSizeFittingSize:CGSizeMake(targetW, UILayoutFittingCompressedSize.height)
                                   withHorizontalFittingPriority:UILayoutPriorityRequired
                                         verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGRect frame = _headerWrapper.frame;
    if (fabs(frame.size.width - targetW) > 0.5 || fabs(frame.size.height - fitting.height) > 0.5) {
        _headerWrapper.frame = CGRectMake(0, 0, targetW, fitting.height);
        _tableView.tableHeaderView = _headerWrapper;
    }
}

- (void)buildBatchToolbar {
    _batchToolbar = [[UIToolbar alloc] initWithFrame:CGRectZero];
    _batchToolbar.hidden = YES;
    [self.view addSubview:_batchToolbar];
    [self refreshBatchToolbarItems];
}

- (void)layoutBatchToolbar {
    if (!_batchToolbar) return;
    CGFloat bottomInset = 0;
    if (@available(iOS 11.0, *)) {
        bottomInset = self.view.safeAreaInsets.bottom;
    }
    CGFloat h = 48.0 + bottomInset;
    _batchToolbar.frame = CGRectMake(0, self.view.bounds.size.height - h, self.view.bounds.size.width, h);
    UIEdgeInsets insets = _tableView.contentInset;
    insets.bottom = _batchEditing ? h : 0;
    _tableView.contentInset = insets;
    _tableView.scrollIndicatorInsets = insets;
}

- (void)refreshBatchToolbarItems {
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    NSUInteger selCount = _tableView.indexPathsForSelectedRows.count;
    NSString *countStr = selCount > 0 ? [NSString stringWithFormat:@"(%lu)", (unsigned long)selCount] : @"";

    if (_selectedSegment == IOSDEBLexiconSegmentBlocked || _selectedSegment == IOSDEBLexiconSegmentBasePatch) {
        UIBarButtonItem *unblockBtn = [[UIBarButtonItem alloc] initWithTitle:[NSString stringWithFormat:@"批量恢复 %@", countStr]
                                                                       style:UIBarButtonItemStyleDone
                                                                      target:self
                                                                      action:@selector(onBatchUnblockSelected)];
        unblockBtn.enabled = (selCount > 0);
        _batchToolbar.items = @[flex, unblockBtn, flex];
        return;
    }

    UIBarButtonItem *promoteBtn = [[UIBarButtonItem alloc] initWithTitle:[NSString stringWithFormat:@"转正 %@", countStr]
                                                                   style:UIBarButtonItemStyleDone
                                                                  target:self
                                                                  action:@selector(onBatchPromoteSelected)];
    promoteBtn.enabled = (selCount > 0);

    UIBarButtonItem *blockBtn = [[UIBarButtonItem alloc] initWithTitle:[NSString stringWithFormat:@"屏蔽 %@", countStr]
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(onBatchBlockSelected)];
    blockBtn.tintColor = [UIColor systemOrangeColor];
    blockBtn.enabled = (selCount > 0);

    UIBarButtonItem *deleteBtn = [[UIBarButtonItem alloc] initWithTitle:[NSString stringWithFormat:@"删除 %@", countStr]
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:self
                                                                 action:@selector(onBatchDeleteSelected)];
    deleteBtn.tintColor = [UIColor systemRedColor];
    deleteBtn.enabled = (selCount > 0);

    _batchToolbar.items = @[promoteBtn, flex, blockBtn, flex, deleteBtn];
}

#pragma mark - Data Loading & Filtering

- (void)reloadDataFromStoreForce:(BOOL)force {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    if (force) {
        [store reloadForce];
    } else {
        [store reloadIfNeeded];
    }

    NSNumberFormatter *nf = [[NSNumberFormatter alloc] init];
    nf.numberStyle = NSNumberFormatterDecimalStyle;

    _baseStatValueLabel.text = [nf stringFromNumber:@(store.baseWordCount)];
    _activeStatValueLabel.text = [NSString stringWithFormat:@"%@词", [nf stringFromNumber:@([store uniqueActiveWordCount])]];
    _pendingStatValueLabel.text = [nf stringFromNumber:@([store pendingCount])];
    _revisionBadgeLabel.text = [NSString stringWithFormat:@"r%ld", (long)store.revision];
    _writeWarnLabel.hidden = !store.lastWriteFailed;

    NSString *dirTitle = @"方向: 全部 ▾";
    if ([_selectedDirection isEqualToString:@"en2zh"]) dirTitle = @"方向: 英→中 ▾";
    else if ([_selectedDirection isEqualToString:@"zh2en"]) dirTitle = @"方向: 中→英 ▾";
    [self applyTitle:dirTitle toFilterButton:_directionFilterBtn];

    NSString *domTitle = _selectedDomain.length
        ? [NSString stringWithFormat:@"领域: %@ ▾", _selectedDomain]
        : @"领域: 全部 ▾";
    [self applyTitle:domTitle toFilterButton:_domainFilterBtn];

    BOOL showEntryFilters = (_selectedSegment != IOSDEBLexiconSegmentBasePatch);
    _directionFilterBtn.enabled = showEntryFilters;
    _domainFilterBtn.enabled = showEntryFilters;
    _directionFilterBtn.alpha = showEntryFilters ? 1.0 : 0.45;
    _domainFilterBtn.alpha = showEntryFilters ? 1.0 : 0.45;

    [self rebuildFilteredSections];
    [self layoutHeaderHeightIfNeeded];
    [_tableView reloadData];
    [self refreshBatchToolbarItems];
}

- (BOOL)matchesFiltersForRecord:(NSDictionary *)rec {
    if (_selectedDirection.length > 0) {
        if (![rec[@"direction"] isEqualToString:_selectedDirection]) return NO;
    }
    if (_selectedDomain.length > 0 && _selectedSegment != IOSDEBLexiconSegmentBlocked) {
        NSString *dom = [rec[@"domain"] isKindOfClass:NSString.class] && [rec[@"domain"] length]
            ? rec[@"domain"] : @"未分类";
        if (![dom isEqualToString:_selectedDomain]) return NO;
    }
    NSString *q = [_searchQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (q.length > 0) {
        NSString *w = [rec[@"word"] ?: @"" lowercaseString];
        NSString *m = [rec[@"meaning"] ?: @"" lowercaseString];
        NSString *d = [rec[@"domain"] ?: @"" lowercaseString];
        NSString *b = [rec[@"lastBatch"] ?: @"" lowercaseString];
        if (![w containsString:q] && ![m containsString:q] && ![d containsString:q] && ![b containsString:q]) {
            return NO;
        }
    }
    return YES;
}

- (void)rebuildFilteredSections {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    NSArray<NSDictionary *> *entries = [store allEntries];
    NSMutableArray<NSDictionary *> *pendingRows = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *activeRows = [NSMutableArray array];

    for (NSDictionary *e in entries) {
        if (![self matchesFiltersForRecord:e]) continue;
        if ([e[@"status"] isEqualToString:@"pending"]) {
            [pendingRows addObject:e];
        } else {
            [activeRows addObject:e];
        }
    }

    NSComparisonResult (^byNewest)(NSDictionary *, NSDictionary *) = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = [a[@"updatedAt"] doubleValue];
        double tb = [b[@"updatedAt"] doubleValue];
        if (ta > tb) return NSOrderedAscending;
        if (ta < tb) return NSOrderedDescending;
        return [a[@"word"] compare:b[@"word"]];
    };
    [pendingRows sortUsingComparator:byNewest];
    [activeRows sortUsingComparator:byNewest];

    NSMutableArray<NSDictionary *> *sections = [NSMutableArray array];
    if (_selectedSegment == IOSDEBLexiconSegmentAll) {
        if (pendingRows.count > 0) {
            [sections addObject:@{
                @"title": [NSString stringWithFormat:@"待确认观察区 (%lu)", (unsigned long)pendingRows.count],
                @"kind": @"pending",
                @"rows": pendingRows
            }];
        }
        [sections addObject:@{
            @"title": [NSString stringWithFormat:@"正式生效区 (%lu 条)", (unsigned long)activeRows.count],
            @"kind": @"active",
            @"rows": activeRows
        }];
        NSString *q = [_searchQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (q.length > 0) {
            NSArray<NSDictionary *> *baseHits = [store searchBaseWordsMatching:q limit:10];
            if (baseHits.count > 0) {
                [sections addObject:@{
                    @"title": [NSString stringWithFormat:@"内置基础词库匹配 (%lu · 点击补义或屏蔽)", (unsigned long)baseHits.count],
                    @"kind": @"base_word",
                    @"rows": baseHits
                }];
            }
        }
    } else if (_selectedSegment == IOSDEBLexiconSegmentPending) {
        [sections addObject:@{
            @"title": [NSString stringWithFormat:@"待确认观察区 (%lu)", (unsigned long)pendingRows.count],
            @"kind": @"pending",
            @"rows": pendingRows
        }];
    } else if (_selectedSegment == IOSDEBLexiconSegmentActive) {
        [sections addObject:@{
            @"title": [NSString stringWithFormat:@"正式生效区 (%lu 条)", (unsigned long)activeRows.count],
            @"kind": @"active",
            @"rows": activeRows
        }];
    } else if (_selectedSegment == IOSDEBLexiconSegmentBlocked) {
        NSMutableArray<NSDictionary *> *blockedRows = [NSMutableArray array];
        for (NSDictionary *b in [store allBlocked]) {
            if ([self matchesFiltersForRecord:b]) [blockedRows addObject:b];
        }
        [sections addObject:@{
            @"title": [NSString stringWithFormat:@"已屏蔽黑名单 (%lu · 左滑恢复)", (unsigned long)blockedRows.count],
            @"kind": @"blocked",
            @"rows": blockedRows
        }];
    } else if (_selectedSegment == IOSDEBLexiconSegmentBasePatch) {
        NSArray<NSDictionary *> *baseHits = [store searchBaseWordsMatching:_searchQuery limit:40];
        NSString *q = [_searchQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *baseTitle = q.length > 0
            ? [NSString stringWithFormat:@"内置词库搜索结果 (%lu · 点击补充义项或屏蔽旧义)", (unsigned long)baseHits.count]
            : [NSString stringWithFormat:@"已改写/补义的基础词 (%lu · 在搜索框查任意内置词)", (unsigned long)baseHits.count];
        [sections addObject:@{@"title": baseTitle, @"kind": @"base_word", @"rows": baseHits}];

        NSArray<NSDictionary *> *masks = [store allBaseMasks];
        if (masks.count > 0) {
            [sections addObject:@{
                @"title": [NSString stringWithFormat:@"已屏蔽的内置旧义项 (%lu · 左滑恢复)", (unsigned long)masks.count],
                @"kind": @"base_mask",
                @"rows": masks
            }];
        }
    }

    _sections = sections;
}

#pragma mark - Format Helpers

- (NSString *)directionBadge:(NSString *)dir {
    return [dir isEqualToString:@"zh2en"] ? @"中→英" : @"英→中";
}

- (NSString *)formattedDate:(NSTimeInterval)ts {
    if (ts <= 0) return @"";
    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd HH:mm";
    });
    return [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}

#pragma mark - UI Actions

- (void)onSegmentChanged {
    _selectedSegment = (IOSDEBLexiconSegment)_segmentControl.selectedSegmentIndex;
    if (_batchEditing) {
        [_tableView reloadData];
    }
    [self reloadDataFromStoreForce:NO];
}

- (void)onToggleBatchEdit {
    _batchEditing = !_batchEditing;
    [_tableView setEditing:_batchEditing animated:YES];
    _batchToolbar.hidden = !_batchEditing;
    [self refreshNavItems];
    [self layoutBatchToolbar];
    [self refreshBatchToolbarItems];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    _searchQuery = searchController.searchBar.text ?: @"";
    [self rebuildFilteredSections];
    [_tableView reloadData];
    [self refreshBatchToolbarItems];
}

- (void)onPickDirection {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"筛选方向"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^pick)(NSString *) = ^(NSString *dir) {
        weakSelf.selectedDirectionValue = dir;
    };
    [sheet addAction:[UIAlertAction actionWithTitle:@"全部方向" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { pick(@""); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"英→中 (en2zh)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { pick(@"en2zh"); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"中→英 (zh2en)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { pick(@"zh2en"); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:_directionFilterBtn];
}

- (void)setSelectedDirectionValue:(NSString *)dir {
    _selectedDirection = dir ?: @"";
    [self reloadDataFromStoreForce:NO];
}

- (void)onPickDomain {
    NSMutableOrderedSet<NSString *> *domains = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *e in [[IOSDebLexiconStore shared] allEntries]) {
        NSString *d = [e[@"domain"] isKindOfClass:NSString.class] && [e[@"domain"] length]
            ? e[@"domain"] : @"未分类";
        [domains addObject:d];
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"筛选领域标签"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"全部领域" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf applyDomainFilter:@""];
    }]];
    for (NSString *dom in domains) {
        [sheet addAction:[UIAlertAction actionWithTitle:dom style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [weakSelf applyDomainFilter:dom];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:_domainFilterBtn];
}

- (void)applyDomainFilter:(NSString *)dom {
    _selectedDomain = dom ?: @"";
    [self reloadDataFromStoreForce:NO];
}

- (void)presentActionSheet:(UIAlertController *)sheet fromView:(UIView *)view {
    if (sheet.popoverPresentationController) {
        if (view) {
            sheet.popoverPresentationController.sourceView = view;
            sheet.popoverPresentationController.sourceRect = view.bounds;
        } else {
            sheet.popoverPresentationController.barButtonItem = _moreMenuItem;
        }
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showAlertTitle:(NSString *)title message:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - Nav More Menu

- (void)onMoreActions:(UIBarButtonItem *)sender {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    NSUInteger pendingCount = [store pendingCount];
    NSUInteger activeCount = [store activeCount];
    NSUInteger blockedTotal = [store blockedCount] + [store baseMaskCount];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"词库批量操作"
                                                                   message:[NSString stringWithFormat:@"当前版本 r%ld", (long)store.revision]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;

    [sheet addAction:[UIAlertAction actionWithTitle:@"+ 新增补充词条" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf promptAddWord];
    }]];

    if (pendingCount > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"全部待确认转正 (%lu)", (unsigned long)pendingCount]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            [weakSelf confirmPromoteAll:pendingCount];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"按批次撤回待确认..."
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            [weakSelf promptRollbackByBatch];
        }]];
    }

    if (activeCount > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"导出正式词条 TSV / JSON (%lu)", (unsigned long)activeCount]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            [weakSelf presentExportSheet];
        }]];
    }

    if (blockedTotal > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"全部解除屏蔽 (%lu)", (unsigned long)blockedTotal]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *a) {
            NSInteger cnt = [[IOSDebLexiconStore shared] unblockAll];
            [weakSelf reloadDataFromStoreForce:YES];
            [weakSelf showAlertTitle:@"已全部解除屏蔽" message:[NSString stringWithFormat:@"已恢复 %ld 条屏蔽/遮罩记录。", (long)cnt]];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"清空动态词库..."
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *a) {
        [weakSelf promptClearDynamicLexicon];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:nil];
}

- (void)confirmPromoteAll:(NSUInteger)count {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"确认全部转正？"
                                                                   message:[NSString stringWithFormat:@"将把 %lu 条待确认观察词条全部转为正式生效，后续刷题可直接本地命中。", (unsigned long)count]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"全部转正" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSInteger promoted = [[IOSDebLexiconStore shared] promoteAllPending];
        [weakSelf reloadDataFromStoreForce:YES];
        [weakSelf showAlertTitle:@"转正完成" message:[NSString stringWithFormat:@"已转正 %ld 条词条。", (long)promoted]];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptRollbackByBatch {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (NSDictionary *e in [store allEntries]) {
        if (![e[@"status"] isEqualToString:@"pending"]) continue;
        NSString *b = [e[@"lastBatch"] isKindOfClass:NSString.class] && [e[@"lastBatch"] length]
            ? e[@"lastBatch"] : @"default";
        counts[b] = @([counts[b] integerValue] + 1);
    }
    if (!counts.count) {
        [self showAlertTitle:@"无待确认批次" message:@"当前没有待确认观察记录。"];
        return;
    }

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择要撤回的任务批次"
                                                                   message:@"仅清除待确认记录，不影响已正式生效的词条。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSString *bid in [counts allKeys]) {
        NSInteger n = [counts[bid] integerValue];
        NSString *title = [NSString stringWithFormat:@"批次 %@ (%ld 条)", bid, (long)n];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            NSInteger removed = [[IOSDebLexiconStore shared] rollbackPendingBatch:bid];
            [weakSelf reloadDataFromStoreForce:YES];
            [weakSelf showAlertTitle:@"批次已撤回" message:[NSString stringWithFormat:@"已撤回 %ld 条待确认词条。", (long)removed]];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:nil];
}

- (void)presentExportSheet {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    NSString *tsv = [store exportActiveLexiconTSV];
    NSString *json = [store exportActiveLexiconJSONString];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"导出正式生效词条"
                                                                   message:@"可用于备份或打包合流脚本 --import-file"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制 TSV 表格到剪贴板" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = tsv;
        [weakSelf showAlertTitle:@"已复制 TSV" message:@"正式词条 TSV 已复制到剪贴板。"];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"系统分享 JSON (供 Mac 合流)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        IOSDEBLexiconController *strongSelf = weakSelf;
        if (!strongSelf) return;
        UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[json ?: @""] applicationActivities:nil];
        if (av.popoverPresentationController) av.popoverPresentationController.barButtonItem = strongSelf->_moreMenuItem;
        [strongSelf presentViewController:av animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:nil];
}

- (void)promptClearDynamicLexicon {
    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空动态自学习词库"
                                                                   message:@"内置基础词库不受影响。是否保留已屏蔽列表（防止同一错词再度被自动学入）？"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [ac addAction:[UIAlertAction actionWithTitle:@"仅清空词条（保留已屏蔽记录）"
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] clearDynamicLexiconKeepingBlocked:YES];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"彻底清空全部动态数据"
                                           style:UIAlertActionStyleDestructive
                                         handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] clearDynamicLexiconKeepingBlocked:NO];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:ac fromView:nil];
}

#pragma mark - Single & Base Word Mutations

- (void)promptAddWord {
    [self promptAddOrSupplementWord:@"" defaultDirection:@"en2zh" isBaseSupplement:NO];
}

- (void)promptAddOrSupplementWord:(NSString *)prefillWord
                 defaultDirection:(NSString *)defaultDir
                 isBaseSupplement:(BOOL)isBaseSupplement {
    __weak typeof(self) weakSelf = self;
    NSString *title = isBaseSupplement ? [NSString stringWithFormat:@"为「%@」补充义项", prefillWord] : @"新增补充词条";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"英汉互查均适用，中文释义需 2~60 个字符"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"英文单词（如 ephemeral）";
        tf.text = prefillWord ?: @"";
        tf.enabled = !isBaseSupplement || prefillWord.length == 0;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"中文释义（如 短暂的；朝生暮死的）";
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"领域标签（可留空，如 四六级）";
        tf.text = isBaseSupplement ? @"基础补全" : @"";
    }];

    void (^commitWithDir)(NSString *) = ^(NSString *dir) {
        NSString *w = ac.textFields[0].text ?: @"";
        NSString *m = ac.textFields[1].text ?: @"";
        NSString *dom = ac.textFields[2].text ?: @"";
        NSError *err = nil;
        if (isBaseSupplement) {
            BOOL ok = [[IOSDebLexiconStore shared] supplementBaseWord:w direction:dir meaning:m domain:dom error:&err];
            if (!ok) {
                [weakSelf showAlertTitle:@"补充失败" message:err.localizedDescription ?: @"输入格式不符合规范。"];
                return;
            }
        } else {
            NSString *key = nil;
            IOSDebLexiconLearnOutcome out = [[IOSDebLexiconStore shared] recordCloudAnswerWithWord:w
                                                                                          meaning:m
                                                                                        direction:dir
                                                                                           domain:(dom.length ? dom : @"人工补充")
                                                                                         examMode:NO
                                                                                 promoteThreshold:0
                                                                                          batchID:@"manual_prefs"
                                                                                  allowSingleChar:NO
                                                                                           source:@"设置页人工补充"
                                                                                 outNormalizedKey:&key];
            if (out == IOSDebLexiconLearnSkippedInvalid) {
                [weakSelf showAlertTitle:@"无法添加" message:@"请检查英文单词是否有效、中文释义是否为 2~60 个字符。"];
                return;
            }
            if (out == IOSDebLexiconLearnSkippedBlocked) {
                [weakSelf showAlertTitle:@"处于屏蔽列表" message:@"该词义组合已被屏蔽，请先在「已屏蔽」中取消屏蔽。"];
                return;
            }
            if (out == IOSDebLexiconLearnAlreadyInBase) {
                [weakSelf showAlertTitle:@"已存在" message:@"内置词库或正式词库中已存在该完全相同的释义。"];
                return;
            }
        }
        [weakSelf reloadDataFromStoreForce:YES];
    };

    [ac addAction:[UIAlertAction actionWithTitle:@"保存（英→中）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        commitWithDir(@"en2zh");
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存（中→英）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        commitWithDir(@"zh2en");
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)promptEditEntry:(NSDictionary *)entry {
    NSString *key = entry[@"key"] ?: @"";
    NSString *word = entry[@"word"] ?: @"";
    NSString *oldMeaning = entry[@"meaning"] ?: @"";

    __weak typeof(self) weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"编辑释义：%@", word]
                                                                   message:[NSString stringWithFormat:@"原释义：%@\n修改后将自动转为正式词条。", oldMeaning]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = oldMeaning;
        tf.placeholder = @"输入新的中文释义 (2~60 字符)";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    [ac addAction:[UIAlertAction actionWithTitle:@"保存并自动屏蔽旧义项" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *newM = ac.textFields.firstObject.text ?: @"";
        NSError *err = nil;
        if (![[IOSDebLexiconStore shared] editActiveKey:key newMeaning:newM blockOld:YES error:&err]) {
            [weakSelf showAlertTitle:@"修改失败" message:err.localizedDescription ?: @"输入无效。"];
            return;
        }
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"仅替换释义（不屏蔽旧项）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *newM = ac.textFields.firstObject.text ?: @"";
        NSError *err = nil;
        if (![[IOSDebLexiconStore shared] editActiveKey:key newMeaning:newM blockOld:NO error:&err]) {
            [weakSelf showAlertTitle:@"修改失败" message:err.localizedDescription ?: @"输入无效。"];
            return;
        }
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - Batch Selection Handlers

- (NSArray<NSDictionary *> *)selectedRowRecords {
    NSMutableArray *items = [NSMutableArray array];
    for (NSIndexPath *ip in _tableView.indexPathsForSelectedRows) {
        if (ip.section < (NSInteger)_sections.count) {
            NSDictionary *sec = _sections[ip.section];
            NSArray *rows = sec[@"rows"];
            if (ip.row < (NSInteger)rows.count) {
                [items addObject:@{@"kind": sec[@"kind"], @"record": rows[ip.row]}];
            }
        }
    }
    return items;
}

- (void)onBatchPromoteSelected {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    for (NSDictionary *item in [self selectedRowRecords]) {
        if ([item[@"kind"] isEqualToString:@"pending"]) {
            [store promotePendingKey:item[@"record"][@"key"] ?: @""];
        }
    }
    [self onToggleBatchEdit];
    [self reloadDataFromStoreForce:YES];
}

- (void)onBatchBlockSelected {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    for (NSDictionary *item in [self selectedRowRecords]) {
        NSString *k = item[@"kind"];
        if ([k isEqualToString:@"pending"] || [k isEqualToString:@"active"]) {
            [store blockEntryKey:item[@"record"][@"key"] ?: @"" source:@"批量屏蔽"];
        }
    }
    [self onToggleBatchEdit];
    [self reloadDataFromStoreForce:YES];
}

- (void)onBatchDeleteSelected {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    for (NSDictionary *item in [self selectedRowRecords]) {
        NSString *k = item[@"kind"];
        if ([k isEqualToString:@"pending"] || [k isEqualToString:@"active"]) {
            [store discardEntryKey:item[@"record"][@"key"] ?: @""];
        }
    }
    [self onToggleBatchEdit];
    [self reloadDataFromStoreForce:YES];
}

- (void)onBatchUnblockSelected {
    IOSDebLexiconStore *store = [IOSDebLexiconStore shared];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSDictionary *item in [self selectedRowRecords]) {
        NSString *k = item[@"kind"];
        if ([k isEqualToString:@"blocked"] || [k isEqualToString:@"base_mask"]) {
            NSString *key = item[@"record"][@"key"];
            if (key.length) [keys addObject:key];
        }
    }
    [store unblockKeys:keys];
    [self onToggleBatchEdit];
    [self reloadDataFromStoreForce:YES];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)_sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSArray *rows = _sections[section][@"rows"];
    return rows.count > 0 ? (NSInteger)rows.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return _sections[section][@"title"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *sec = _sections[indexPath.section];
    NSArray *rows = sec[@"rows"];
    NSString *kind = sec[@"kind"];

    if (rows.count == 0) {
        static NSString *const kEmptyID = @"EmptyCell";
        UITableViewCell *empty = [tableView dequeueReusableCellWithIdentifier:kEmptyID];
        if (!empty) empty = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kEmptyID];
        empty.selectionStyle = UITableViewCellSelectionStyleNone;
        empty.textLabel.textAlignment = NSTextAlignmentCenter;
        empty.textLabel.font = [UIFont systemFontOfSize:13];
        empty.textLabel.textColor = [UIColor secondaryLabelColor];
        if ([kind isEqualToString:@"base_word"]) {
            empty.textLabel.text = _searchQuery.length ? @"内置基础词库无匹配单词" : @"在顶部搜索框输入英文或中文，查询内置 18,000+ 词库";
        } else if ([kind isEqualToString:@"blocked"]) {
            empty.textLabel.text = @"暂无屏蔽词条";
        } else {
            empty.textLabel.text = @"当前筛选条件下暂无词条";
        }
        return empty;
    }

    static NSString *const kCellID = @"LexiconEntryCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kCellID];
        cell.textLabel.numberOfLines = 2;
        cell.detailTextLabel.numberOfLines = 2;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSDictionary *rec = rows[indexPath.row];

    if ([kind isEqualToString:@"base_word"]) {
        NSString *word = rec[@"word"] ?: @"";
        NSArray *ms = rec[@"meanings"] ?: @[];
        BOOL mod = [rec[@"modified"] boolValue];
        cell.textLabel.text = mod ? [NSString stringWithFormat:@"%@  [已补义/屏蔽]", word] : word;
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        cell.detailTextLabel.text = ms.count ? [ms componentsJoinedByString:@"；"] : @"(无基础中文释义)";
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    NSString *word = rec[@"word"] ?: @"";
    NSString *meaning = rec[@"meaning"] ?: @"";
    NSString *dirBadge = [self directionBadge:rec[@"direction"] ?: @"en2zh"];
    NSString *dom = [rec[@"domain"] isKindOfClass:NSString.class] && [rec[@"domain"] length] ? rec[@"domain"] : @"未分类";
    NSString *src = rec[@"source"] ?: @"";
    NSString *timeStr = [self formattedDate:[rec[@"updatedAt"] doubleValue]];

    if ([kind isEqualToString:@"pending"]) {
        NSInteger cnt = [rec[@"consistencyCount"] integerValue];
        NSInteger thr = [IOSDebStore shared].quizPromoteThreshold;
        NSString *prog = (thr > 0)
            ? [NSString stringWithFormat:@"观察 %ld/%ld", (long)cnt, (long)thr]
            : [NSString stringWithFormat:@"观察 %ld 次", (long)cnt];
        cell.textLabel.text = [NSString stringWithFormat:@"%@  →  %@", word, meaning];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"待确认 (%@) · %@ · %@ · 批次:%@ · %@",
                                     prog, dirBadge, dom, rec[@"lastBatch"] ?: @"default", timeStr];
        cell.detailTextLabel.textColor = [UIColor systemOrangeColor];
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
    } else if ([kind isEqualToString:@"active"]) {
        cell.textLabel.text = [NSString stringWithFormat:@"%@  →  %@", word, meaning];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"正式生效 · %@ · %@ · %@ · %@",
                                     dirBadge, dom, src, timeStr];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if ([kind isEqualToString:@"blocked"] || [kind isEqualToString:@"base_mask"]) {
        cell.textLabel.text = [NSString stringWithFormat:@"🚫 %@  ×  %@", word, meaning];
        cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        NSString *tag = [kind isEqualToString:@"base_mask"] ? @"内置旧义屏蔽" : @"黑名单屏蔽";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ · %@",
                                     tag, dirBadge, src, timeStr];
        cell.detailTextLabel.textColor = [UIColor systemRedColor];
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
}

#pragma mark - Selection & Swipe Actions

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = _sections[indexPath.section][@"rows"];
    if (rows.count == 0) return NO;
    NSString *kind = _sections[indexPath.section][@"kind"];
    if (_batchEditing && [kind isEqualToString:@"base_word"]) return NO;
    return YES;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_batchEditing) {
        [self refreshBatchToolbarItems];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *sec = _sections[indexPath.section];
    NSArray *rows = sec[@"rows"];
    if (indexPath.row >= (NSInteger)rows.count) return;
    NSDictionary *rec = rows[indexPath.row];
    NSString *kind = sec[@"kind"];

    if ([kind isEqualToString:@"base_word"]) {
        [self presentBaseWordActions:rec fromCell:[tableView cellForRowAtIndexPath:indexPath]];
        return;
    }
    if ([kind isEqualToString:@"pending"]) {
        [self presentPendingActions:rec fromCell:[tableView cellForRowAtIndexPath:indexPath]];
        return;
    }
    if ([kind isEqualToString:@"active"]) {
        [self presentActiveActions:rec fromCell:[tableView cellForRowAtIndexPath:indexPath]];
        return;
    }
    if ([kind isEqualToString:@"blocked"] || [kind isEqualToString:@"base_mask"]) {
        __weak typeof(self) weakSelf = self;
        NSString *key = rec[@"key"] ?: @"";
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"解除屏蔽「%@ → %@」？", rec[@"word"], rec[@"meaning"]]
                                                                       message:@"解除后，该词义在后续答题中将恢复参与匹配或重新进入学习。"
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"恢复（取消屏蔽）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [[IOSDebLexiconStore shared] unblockKeys:@[key]];
            [weakSelf reloadDataFromStoreForce:YES];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentActionSheet:sheet fromView:[tableView cellForRowAtIndexPath:indexPath]];
    }
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_batchEditing) [self refreshBatchToolbarItems];
}

- (void)presentPendingActions:(NSDictionary *)rec fromCell:(UIView *)cell {
    NSString *key = rec[@"key"] ?: @"";
    NSString *batchID = rec[@"lastBatch"] ?: @"";
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"%@ → %@", rec[@"word"], rec[@"meaning"]]
                                                                   message:[NSString stringWithFormat:@"待确认记录 · 累计一致 %@ 次 · 批次 %@", rec[@"consistencyCount"] ?: @1, batchID]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"立即转正为正式词条" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] promotePendingKey:key];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"修改释义并转正" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf promptEditEntry:rec];
    }]];
    if (batchID.length > 0 && ![batchID isEqualToString:@"default"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"撤回同批次待确认 (%@)", batchID]
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *a) {
            [[IOSDebLexiconStore shared] rollbackPendingBatch:batchID];
            [weakSelf reloadDataFromStoreForce:YES];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"拉黑屏蔽（防止误学）" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] blockEntryKey:key source:@"人工屏蔽待确认"];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此记录" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] discardEntryKey:key];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:cell];
}

- (void)presentActiveActions:(NSDictionary *)rec fromCell:(UIView *)cell {
    NSString *key = rec[@"key"] ?: @"";
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"%@ → %@", rec[@"word"], rec[@"meaning"]]
                                                                   message:[NSString stringWithFormat:@"正式生效 · %@ · %@", [self directionBadge:rec[@"direction"]], rec[@"domain"] ?: @"未分类"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"编辑中文释义" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf promptEditEntry:rec];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"拉黑屏蔽此词义" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] blockEntryKey:key source:@"人工屏蔽正式词"];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此词条" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        [[IOSDebLexiconStore shared] discardEntryKey:key];
        [weakSelf reloadDataFromStoreForce:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:cell];
}

- (void)presentBaseWordActions:(NSDictionary *)rec fromCell:(UIView *)cell {
    NSString *word = rec[@"word"] ?: @"";
    NSArray<NSString *> *meanings = [rec[@"meanings"] isKindOfClass:NSArray.class] ? rec[@"meanings"] : @[];
    __weak typeof(self) weakSelf = self;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"内置词条：%@", word]
                                                                   message:[meanings componentsJoinedByString:@"；"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"+ 补充新义项（立即生效）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        [weakSelf promptAddOrSupplementWord:word defaultDirection:@"en2zh" isBaseSupplement:YES];
    }]];

    NSUInteger limit = MIN(meanings.count, (NSUInteger)6);
    for (NSUInteger i = 0; i < limit; i++) {
        NSString *m = meanings[i];
        BOOL blocked = [[IOSDebLexiconStore shared] isBlockedWord:word direction:@"en2zh" meaning:m];
        if (blocked) continue;
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"屏蔽旧义项：「%@」", m]
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *a) {
            [[IOSDebLexiconStore shared] maskBaseWord:word direction:@"en2zh" oldMeaning:m];
            [weakSelf reloadDataFromStoreForce:YES];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentActionSheet:sheet fromView:cell];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = _sections[indexPath.section][@"rows"];
    if (!rows.count) return nil;
    NSString *kind = _sections[indexPath.section][@"kind"];
    NSDictionary *rec = rows[indexPath.row];
    __weak typeof(self) weakSelf = self;

    if ([kind isEqualToString:@"pending"]) {
        NSString *key = rec[@"key"] ?: @"";
        UIContextualAction *promote = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"转正" handler:^(__unused UIContextualAction *a, __unused UIView *v, void (^done)(BOOL)) {
            [[IOSDebLexiconStore shared] promotePendingKey:key];
            [weakSelf reloadDataFromStoreForce:YES];
            done(YES);
        }];
        promote.backgroundColor = [UIColor systemGreenColor];
        return [UISwipeActionsConfiguration configurationWithActions:@[promote]];
    }
    if ([kind isEqualToString:@"active"]) {
        UIContextualAction *edit = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"编辑" handler:^(__unused UIContextualAction *a, __unused UIView *v, void (^done)(BOOL)) {
            [weakSelf promptEditEntry:rec];
            done(YES);
        }];
        edit.backgroundColor = [UIColor systemBlueColor];
        return [UISwipeActionsConfiguration configurationWithActions:@[edit]];
    }
    return nil;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *rows = _sections[indexPath.section][@"rows"];
    if (!rows.count) return nil;
    NSString *kind = _sections[indexPath.section][@"kind"];
    NSDictionary *rec = rows[indexPath.row];
    NSString *key = rec[@"key"] ?: @"";
    __weak typeof(self) weakSelf = self;

    if ([kind isEqualToString:@"pending"] || [kind isEqualToString:@"active"]) {
        UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"删除" handler:^(__unused UIContextualAction *a, __unused UIView *v, void (^done)(BOOL)) {
            [[IOSDebLexiconStore shared] discardEntryKey:key];
            [weakSelf reloadDataFromStoreForce:YES];
            done(YES);
        }];
        UIContextualAction *blk = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"屏蔽" handler:^(__unused UIContextualAction *a, __unused UIView *v, void (^done)(BOOL)) {
            [[IOSDebLexiconStore shared] blockEntryKey:key source:@"滑动屏蔽"];
            [weakSelf reloadDataFromStoreForce:YES];
            done(YES);
        }];
        blk.backgroundColor = [UIColor systemOrangeColor];
        return [UISwipeActionsConfiguration configurationWithActions:@[del, blk]];
    }
    if ([kind isEqualToString:@"blocked"] || [kind isEqualToString:@"base_mask"]) {
        UIContextualAction *unblk = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"恢复" handler:^(__unused UIContextualAction *a, __unused UIView *v, void (^done)(BOOL)) {
            [[IOSDebLexiconStore shared] unblockKeys:@[key]];
            [weakSelf reloadDataFromStoreForce:YES];
            done(YES);
        }];
        unblk.backgroundColor = [UIColor systemGreenColor];
        return [UISwipeActionsConfiguration configurationWithActions:@[unblk]];
    }
    return nil;
}

@end
