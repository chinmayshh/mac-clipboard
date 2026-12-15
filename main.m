#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

// MARK: - Pure history logic (self-tested below)

// Items are @{text, starred}. Starred items are exempt from the 15-copy cap.
static NSDictionary *MakeItem(NSString *text, BOOL starred) {
    return @{@"text": text, @"starred": @(starred)};
}
static NSString *ItemText(NSDictionary *d) { return d[@"text"]; }
static BOOL ItemStarred(NSDictionary *d) { return [d[@"starred"] boolValue]; }

static NSArray<NSDictionary *> *Trimmed(NSArray<NSDictionary *> *items) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSInteger kept = 0;
    for (NSDictionary *d in items) {
        if (ItemStarred(d)) [out addObject:d];
        else if (kept < 15) { [out addObject:d]; kept++; }
    }
    return out;
}

static NSArray<NSDictionary *> *Normalize(id decoded) {
    if (![decoded isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (id x in decoded) {
        if ([x isKindOfClass:[NSString class]]) [out addObject:MakeItem(x, NO)]; // legacy format
        else if ([x isKindOfClass:[NSDictionary class]] && [x[@"text"] isKindOfClass:[NSString class]])
            [out addObject:MakeItem(x[@"text"], [x[@"starred"] boolValue])];
    }
    return Trimmed(out);
}

static NSArray<NSDictionary *> *Merged(NSArray<NSDictionary *> *items, NSString *raw) {
    if (!raw || [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length == 0)
        return items;
    BOOL starred = NO;
    NSDictionary *head = MakeItem(raw, NO);
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithObject:head];
    for (NSDictionary *d in items) {
        if ([ItemText(d) isEqualToString:raw]) starred = ItemStarred(d); // re-copy keeps star
        else [out addObject:d];
    }
    if (starred) out[0] = MakeItem(raw, YES);
    return Trimmed(out);
}

static void RunSelfTest(void) {
    void (^check)(BOOL, NSString *) = ^(BOOL cond, NSString *msg) {
        if (!cond) { NSLog(@"selftest failed: %@", msg); exit(1); }
    };
    BOOL (^has)(NSArray *, NSString *) = ^BOOL(NSArray *items, NSString *text) {
        for (NSDictionary *d in items) if ([ItemText(d) isEqualToString:text]) return YES;
        return NO;
    };
    check([ItemText(Merged(@[], @"a")[0]) isEqual:@"a"], @"insert");
    check([ItemText(Merged(@[MakeItem(@"a", NO), MakeItem(@"b", NO)], @"a")[0]) isEqual:@"a"], @"dedupe to front");
    check(Merged(@[MakeItem(@"a", NO)], @"  ").count == 1, @"whitespace ignored");

    NSArray<NSDictionary *> *many = @[];
    for (int i = 0; i < 20; i++) many = Merged(many, [NSString stringWithFormat:@"%d", i]);
    check(many.count == 15, @"cap 15 unstarred");
    check(has(many, @"19") && !has(many, @"0"), @"oldest unstarred dropped");

    NSArray<NSDictionary *> *withStar = @[MakeItem(@"keep", YES)];
    for (int i = 0; i < 20; i++) withStar = Merged(withStar, [NSString stringWithFormat:@"n%d", i]);
    check(has(withStar, @"keep"), @"starred survives 20 copies");
    check(withStar.count == 16, @"15 unstarred + starred");
    check(ItemStarred(Merged(withStar, @"keep")[0]), @"re-copy keeps star");

    NSArray *legacy = Normalize(@[@"x", @{@"text": @"y", @"starred": @YES}]);
    check(legacy.count == 2 && !ItemStarred(legacy[0]) && ItemStarred(legacy[1]), @"legacy migration");

    printf("selftest ok\n");
}

// MARK: - Table that forwards Enter/Esc

@interface KeyTable : NSTableView
@property (nonatomic, copy) void (^onEnter)(void);
@property (nonatomic, copy) void (^onEscape)(void);
@end

@implementation KeyTable
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 36 || event.keyCode == 76) { if (self.onEnter) self.onEnter(); }
    else if (event.keyCode == 53) { if (self.onEscape) self.onEscape(); }
    else [super keyDown:event];
}
@end

// MARK: - Carbon hotkey

@class Controller;

static OSStatus HotkeyPressed(EventHandlerCallRef next, EventRef event, void *refcon) {
    (void)next; (void)event;
    id target = (__bridge id)refcon;
    dispatch_async(dispatch_get_main_queue(), ^{ [target performSelector:@selector(toggle:)]; });
    return noErr;
}

// MARK: - Controller

@interface Controller : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *items;
@property (nonatomic, strong) NSPasteboard *pb;
@property (nonatomic, assign) NSInteger lastChange;
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) KeyTable *table;
@property (nonatomic, strong) NSURL *file;
@property (nonatomic, strong) NSRunningApplication *prevApp;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSTextField *subtitle;
@property (nonatomic, strong) NSTextField *emptyLabel;
@end

@implementation Controller

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _pb = [NSPasteboard generalPasteboard];
    _lastChange = _pb.changeCount;
    _items = [NSMutableArray array];

    NSURL *base = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *dir = [base URLByAppendingPathComponent:@"MacClipboard" isDirectory:YES];
    _file = [dir URLByAppendingPathComponent:@"history.json"];
    [self load];

    NSString *current = [self currentText];
    if (current) [self addToHistory:current];

    [self setupStatusItem];
    [self setupPanel];
    [self setupHotkey];

    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(poll) userInfo:nil repeats:YES];
    return self;
}

// Password managers mark secrets Transient/Concealed — never store those.
- (BOOL)isSensitive {
    NSArray<NSPasteboardType> *bad = @[@"org.nspasteboard.TransientType",
                                       @"org.nspasteboard.AutoGeneratedType",
                                       @"com.apple.nspasteboard.ConcealedType"];
    for (NSPasteboardType t in _pb.types) if ([bad containsObject:t]) return YES;
    return NO;
}

- (NSString *)currentText {
    return [self isSensitive] ? nil : [_pb stringForType:NSPasteboardTypeString];
}

- (void)poll {
    if (_pb.changeCount == _lastChange) return;
    _lastChange = _pb.changeCount;
    NSString *s = [self currentText];
    if (s) [self addToHistory:s];
}

- (void)refreshUI {
    [_table reloadData];
    NSInteger starred = 0;
    for (NSDictionary *d in _items) if (ItemStarred(d)) starred++;
    _subtitle.stringValue = [NSString stringWithFormat:@"%lu items · %lu starred",
                             (unsigned long)_items.count, (unsigned long)starred];
    _emptyLabel.hidden = _items.count > 0;
    _emptyLabel.stringValue = @"Nothing copied yet.\nCopy text anywhere — it lands here.";
}

- (void)addToHistory:(NSString *)raw {
    NSArray *next = Merged(_items, raw);
    if ([next isEqualToArray:_items]) return;
    _items = [next mutableCopy];
    [self save];
    [self refreshUI];
}

- (void)load {
    NSData *data = [NSData dataWithContentsOfURL:_file];
    if (!data) return;
    id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    _items = [Normalize(decoded) mutableCopy];
}

- (void)save {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtURL:_file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data = [NSJSONSerialization dataWithJSONObject:_items options:0 error:nil];
    [data writeToURL:_file options:NSDataWritingAtomic error:nil];
}

- (void)toggle:(id)sender {
    (void)sender;
    if (_panel.visible) { [_panel orderOut:nil]; return; }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    _prevApp = ([front.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) ? nil : front;
    NSScreen *screen = [NSScreen mainScreen];
    if (screen) {
        NSSize size = _panel.frame.size;
        [_panel setFrameOrigin:NSMakePoint(screen.frame.origin.x + (screen.frame.size.width - size.width) / 2,
                                           screen.frame.origin.y + (screen.frame.size.height - size.height) / 2)];
    }
    [self refreshUI];
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyAndOrderFront:nil];
    if (_items.count) [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [_panel makeFirstResponder:_table];
}

- (void)pick:(NSString *)s {
    [self addToHistory:s];
    [_pb clearContents];
    [_pb setString:s forType:NSPasteboardTypeString];
    _lastChange = _pb.changeCount;
    [_panel orderOut:nil];
    [self pasteIntoPreviousApp];
}

// Needs Accessibility permission; without it the text is simply copied.
- (void)pasteIntoPreviousApp {
    NSRunningApplication *app = _prevApp;
    if (!app || [app.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) return;
    [app activateWithOptions:NSApplicationActivateAllWindows];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, 9, true);   // V
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, 9, false);
        CGEventSetFlags(down, kCGEventFlagMaskCommand);
        CGEventSetFlags(up, kCGEventFlagMaskCommand);
        CGEventPost(kCGSessionEventTap, down);
        CGEventPost(kCGSessionEventTap, up);
        CFRelease(down); CFRelease(up);
    });
}

- (void)tableDoubleClicked:(id)sender {
    (void)sender;
    [self pickSelected];
}

- (void)pickSelected {
    NSInteger row = _table.selectedRow;
    if (row >= 0 && row < (NSInteger)_items.count) [self pick:ItemText(_items[row])];
}

- (void)starToggled:(NSButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)_items.count) return;
    NSDictionary *d = _items[row];
    _items[row] = MakeItem(ItemText(d), !ItemStarred(d));
    _items = [Trimmed(_items) mutableCopy];
    [self save];
    [self refreshUI];
    if (_items.count) [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:MIN(row, _items.count - 1)] byExtendingSelection:NO];
}

- (void)clearHistory:(id)sender { (void)sender; [_items removeAllObjects]; [self save]; [self refreshUI]; }
- (void)quitApp:(id)sender { (void)sender; [NSApp terminate:nil]; }

- (void)setupStatusItem {
    NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:-2]; // square length
    _statusItem = item;
    item.button.title = @"📋";
    NSMenu *menu = [[NSMenu alloc] init];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Open Clipboard  ⌘⇧V" action:@selector(toggle:) keyEquivalent:@""]];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Clear History" action:@selector(clearHistory:) keyEquivalent:@""]];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Quit MacClipboard" action:@selector(quitApp:) keyEquivalent:@"q"]];
    menu.autoenablesItems = NO;
    item.menu = menu;
    // Status item retains via its menu observers; keep menu items targeted at self.
    for (NSMenuItem *mi in menu.itemArray) mi.target = self;
}

- (void)setupPanel {
    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 600, 440)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    _panel.title = @"Clipboard History";
    _panel.floatingPanel = YES;
    _panel.level = NSFloatingWindowLevel;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary;
    _panel.releasedWhenClosed = NO;
    _panel.movableByWindowBackground = YES;

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] init];
    bg.material = NSVisualEffectMaterialPopover;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 14;
    bg.layer.masksToBounds = YES;
    bg.layer.borderWidth = 1;
    bg.layer.borderColor = [NSColor colorWithSRGBRed:0.45 green:0.30 blue:0.85 alpha:1].CGColor; // purple accent, light enough for dark mode
    _panel.contentView = bg;
    NSView *content = bg;

    NSTextField *title = [NSTextField labelWithString:@"Clipboard History"];
    title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:title];

    _subtitle = [NSTextField labelWithString:@""];
    _subtitle.font = [NSFont systemFontOfSize:11];
    _subtitle.textColor = [NSColor secondaryLabelColor];
    _subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_subtitle];

    _table = [[KeyTable alloc] init];
    _table.headerView = nil;
    _table.rowHeight = 56;
    _table.intercellSpacing = NSMakeSize(0, 0);
    _table.target = self;
    _table.doubleAction = @selector(tableDoubleClicked:);
    _table.dataSource = self;
    _table.delegate = self;
    __weak Controller *weakSelf = self;
    _table.onEnter = ^{ [weakSelf pickSelected]; };
    _table.onEscape = ^{ [weakSelf.panel orderOut:nil]; };
    NSTableColumn *starCol = [[NSTableColumn alloc] initWithIdentifier:@"star"];
    starCol.width = 36;
    [_table addTableColumn:starCol];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"cell"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    col.width = 564;
    [_table addTableColumn:col];

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.documentView = _table;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.scrollerStyle = NSScrollerStyleLegacy;
    scroll.autohidesScrollers = NO;
    scroll.borderType = NSNoBorder;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:scroll];

    _emptyLabel = [NSTextField labelWithString:@""];
    _emptyLabel.font = [NSFont systemFontOfSize:13];
    _emptyLabel.textColor = [NSColor secondaryLabelColor];
    _emptyLabel.alignment = NSTextAlignmentCenter;
    _emptyLabel.maximumNumberOfLines = 0;
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:_emptyLabel];

    NSTextField *hint = [NSTextField labelWithString:@"↑↓ select · ⏎ paste · ★ keep forever · esc close"];
    hint.font = [NSFont systemFontOfSize:11];
    hint.textColor = [NSColor secondaryLabelColor];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:hint];

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:14],
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [_subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],
        [_subtitle.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [_subtitle.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [scroll.topAnchor constraintEqualToAnchor:_subtitle.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:hint.topAnchor constant:-6],
        [_emptyLabel.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor],
        [_emptyLabel.widthAnchor constraintEqualToConstant:420],
        [hint.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:18],
        [hint.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-18],
        [hint.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8],
        [hint.heightAnchor constraintEqualToConstant:16],
    ]];
    [self refreshUI];
}

- (void)setupHotkey {
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallEventHandler(GetApplicationEventTarget(), HotkeyPressed, 1, &spec, (__bridge void *)self, NULL);
    EventHotKeyID hid;
    hid.signature = 'MCLP';
    hid.id = 1;
    EventHotKeyRef hotKey = NULL;
    RegisterEventHotKey(kVK_ANSI_V, cmdKey | shiftKey, hid, GetApplicationEventTarget(), 0, &hotKey);
}

// MARK: - Table data source / delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { (void)tv; return (NSInteger)_items.count; }

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    NSDictionary *d = _items[row];
    if ([col.identifier isEqualToString:@"star"]) {
        NSButton *btn = [tv makeViewWithIdentifier:@"star" owner:self];
        if (!btn) {
            btn = [NSButton buttonWithTitle:@"" target:self action:@selector(starToggled:)];
            btn.identifier = @"star";
            btn.bordered = NO;
            btn.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
        }
        btn.tag = row;
        btn.title = ItemStarred(d) ? @"★" : @"☆";
        btn.contentTintColor = ItemStarred(d) ? [NSColor systemYellowColor] : [NSColor secondaryLabelColor];
        btn.toolTip = ItemStarred(d) ? @"Starred — kept forever. Click to unstar." : @"Star — keep forever.";
        btn.accessibilityLabel = ItemStarred(d) ? @"Unstar item" : @"Star item, keep forever";
        return btn;
    }
    NSView *cell = [tv makeViewWithIdentifier:@"cell" owner:self];
    if (!cell) {
        cell = [[NSView alloc] init];
        cell.identifier = @"cell";
        NSTextField *label = [NSTextField labelWithString:@""];
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.maximumNumberOfLines = 3;
        label.usesSingleLineMode = NO;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:label];
        [NSLayoutConstraint activateConstraints:@[
            [label.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:10],
            [label.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-10],
            [label.topAnchor constraintEqualToAnchor:cell.topAnchor constant:6],
            [label.bottomAnchor constraintEqualToAnchor:cell.bottomAnchor constant:-6],
        ]];
    }
    NSTextField *label = cell.subviews.firstObject;
    label.stringValue = ItemText(d);
    return cell;
}

@end

// MARK: - Entry point

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++)
            if (strcmp(argv[i], "--selftest") == 0) { RunSelfTest(); return 0; }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory]; // menu-bar only, no Dock icon
        Controller *controller = [[Controller alloc] init];
        (void)controller;
        [app run];
    }
    return 0;
}
