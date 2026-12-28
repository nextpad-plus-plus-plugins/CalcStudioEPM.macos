// The dialogs — functional AppKit ports of the WinForms in Forms/ (ConfigForm,
// SettingsForm, PullOptionsForm, LocalChangesForm, ValidationForm, RtpForm,
// VariablesForm, AutoPredictRunForm, PasswordForm, AboutForm) and the modeless
// DimensionNavigatorForm. Modal windows run through NSApp runModalForWindow.
#import <Cocoa/Cocoa.h>
#include "PluginShared.h"
#include "CalcScriptLanguage.h"

#include <algorithm>

using namespace cse;
using namespace csp;

// ---------------------------------------------------------------- tiny builders

static NSString* ns(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()] ?: @""; }
static std::string su(NSString* s) { return s.UTF8String ? s.UTF8String : ""; }

static NSWindow* makeModalWindow(const std::string& title, CGFloat w, CGFloat h) {
    NSWindow* win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                                                styleMask:NSWindowStyleMaskTitled
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    win.title = ns(title);
    win.releasedWhenClosed = NO;
    [win center];
    return win;
}

static NSTextField* label(NSView* parent, const std::string& text, NSRect frame) {
    NSTextField* l = [NSTextField labelWithString:ns(text)];
    l.frame = frame;
    l.lineBreakMode = NSLineBreakByWordWrapping;
    [parent addSubview:l];
    return l;
}

static NSTextField* field(NSView* parent, NSRect frame, const std::string& value = "") {
    NSTextField* f = [[NSTextField alloc] initWithFrame:frame];
    f.stringValue = ns(value);
    [parent addSubview:f];
    return f;
}

static NSButton* checkbox(NSView* parent, const std::string& title, NSRect frame, bool on) {
    NSButton* b = [NSButton checkboxWithTitle:ns(title) target:nil action:nil];
    b.frame = frame;
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    [parent addSubview:b];
    return b;
}

// A modal OK/Cancel runner: OK = stopModalWithCode 1.
@interface CseModalTarget : NSObject
@property(assign) NSInteger code;
@end
@implementation CseModalTarget
- (void)ok:(id)s { [NSApp stopModalWithCode:1]; }
- (void)cancel:(id)s { [NSApp stopModalWithCode:0]; }
- (void)button2:(id)s { [NSApp stopModalWithCode:2]; }
@end

static NSButton* pushButton(NSView* parent, const std::string& title, NSRect frame, id target, SEL action,
                            bool isDefault = false) {
    NSButton* b = [NSButton buttonWithTitle:ns(title) target:target action:action];
    b.frame = frame;
    if (isDefault) b.keyEquivalent = @"\r";
    [parent addSubview:b];
    return b;
}

static NSInteger runModal(NSWindow* win) {
    NSInteger code = [NSApp runModalForWindow:win];
    [win orderOut:nil];
    return code;
}

// Simple string-rows table (view-based) used by several dialogs.
@interface CseTableSource : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(strong) NSArray<NSArray<NSString*>*>* rows;    // row → column values
@property(strong) NSMutableIndexSet* checked;            // when a checkbox column exists
@property(assign) BOOL hasCheckColumn;                   // column id "check"
@property(copy) void (^onDoubleClick)(NSInteger row);
@end
@implementation CseTableSource
- (NSInteger)numberOfRowsInTableView:(NSTableView*)t { return (NSInteger)self.rows.count; }
- (NSView*)tableView:(NSTableView*)t viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (self.hasCheckColumn && [col.identifier isEqualToString:@"check"]) {
        NSButton* b = [NSButton checkboxWithTitle:@"" target:self action:@selector(toggled:)];
        b.tag = row;
        b.state = [self.checked containsIndex:(NSUInteger)row] ? NSControlStateValueOn : NSControlStateValueOff;
        return b;
    }
    NSTableCellView* cell = [t makeViewWithIdentifier:col.identifier owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = col.identifier;
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSInteger colIndex = [t.tableColumns indexOfObject:col];
    if (self.hasCheckColumn) colIndex -= 1;
    NSArray<NSString*>* r = self.rows[(NSUInteger)row];
    cell.textField.stringValue = colIndex >= 0 && colIndex < (NSInteger)r.count ? r[(NSUInteger)colIndex] : @"";
    return cell;
}
- (void)toggled:(NSButton*)b {
    if (b.state == NSControlStateValueOn) [self.checked addIndex:(NSUInteger)b.tag];
    else [self.checked removeIndex:(NSUInteger)b.tag];
}
- (void)doubleClicked:(NSTableView*)t {
    if (self.onDoubleClick && t.clickedRow >= 0) self.onDoubleClick(t.clickedRow);
}
@end

static NSScrollView* makeTable(NSView* parent, NSRect frame,
                               const std::vector<std::pair<std::string, CGFloat>>& columns,
                               CseTableSource* source, NSTableView** tableOut) {
    NSTableView* table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    if (source.hasCheckColumn) {
        NSTableColumn* c = [[NSTableColumn alloc] initWithIdentifier:@"check"];
        c.title = @"";
        c.width = 24;
        [table addTableColumn:c];
    }
    int i = 0;
    for (const auto& [title, width] : columns) {
        NSTableColumn* c =
            [[NSTableColumn alloc] initWithIdentifier:[NSString stringWithFormat:@"c%d", i++]];
        c.title = ns(title);
        c.width = width;
        [table addTableColumn:c];
    }
    table.dataSource = source;
    table.delegate = source;
    table.usesAlternatingRowBackgroundColors = YES;
    table.allowsMultipleSelection = NO;
    table.target = source;
    table.doubleAction = @selector(doubleClicked:);
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:frame];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    [parent addSubview:scroll];
    if (tableOut) *tableOut = table;
    return scroll;
}

// ---------------------------------------------------------------- About

void csp::showAboutDialog() {
    NSAlert* alert = [NSAlert new];
    alert.messageText = @"CalcStudio for Oracle EPM";
    alert.informativeText =
        @"Version 1.0.0 (macOS)\n\n"
        @"Pull, edit, validate, deploy and run Oracle EPM Cloud Planning calculations "
        @"from Nextpad++.\n\n"
        @"Original Windows plugin by Renato Lorenzoni (GPL-3)\n"
        @"github.com/rlorenzoni/CalcStudioEPM\n\n"
        @"macOS port for Nextpad++.";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Open project page"];
    if ([alert runModal] == NSAlertSecondButtonReturn)
        [[NSWorkspace sharedWorkspace]
            openURL:[NSURL URLWithString:@"https://github.com/rlorenzoni/CalcStudioEPM"]];
}

// ---------------------------------------------------------------- password (PasswordForm.Ensure)

bool csp::ensurePassword(const ConnectionConfig& cfg) {
    if (Credentials::getPassword(cfg)) return true;

    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow("EPM Password", 420, 190);
    NSView* v = win.contentView;
    label(v, "Password for " + cfg.username + " at\n" + cfg.serviceBaseUrl, NSMakeRect(16, 130, 388, 44));
    NSSecureTextField* pw = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(16, 100, 388, 24)];
    [v addSubview:pw];
    NSButton* keep = checkbox(v, "Save in the login Keychain", NSMakeRect(16, 70, 250, 20),
                              cfg.savePassword);
    NSButton* session = checkbox(v, "Remember for this Nextpad++ session", NSMakeRect(16, 48, 300, 20), false);
    pushButton(v, "OK", NSMakeRect(320, 10, 84, 30), target, @selector(ok:), true);
    pushButton(v, "Cancel", NSMakeRect(230, 10, 84, 30), target, @selector(cancel:));
    [win makeFirstResponder:pw];
    if (runModal(win) != 1) return false;
    std::string password = su(pw.stringValue);
    if (password.empty()) return false;
    if (keep.state == NSControlStateValueOn) Credentials::savePassword(cfg, password);
    else if (session.state == NSControlStateValueOn) Credentials::rememberForSession(cfg, password);
    else Credentials::useForThisAction(cfg, password);
    return true;
}

// ---------------------------------------------------------------- pull options (PullOptionsForm)

csp::PullOptions csp::showPullOptionsDialog(const std::string& connectionLabel, bool withDimensions,
                                  std::optional<double> dimensionsPulledAt, int localCopies, bool withIpm) {
    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow("Pull Calculations — " + connectionLabel, 460, 240);
    NSView* v = win.contentView;
    NSButton* calcs = checkbox(v, "Update the calculations (scripts folder)", NSMakeRect(16, 190, 420, 20), true);
    std::string metaTitle = withDimensions ? "Update dimensions, members and variables"
                                           : "Update substitution and user variables";
    if (dimensionsPulledAt && withDimensions) {
        NSDate* date = [NSDate dateWithTimeIntervalSince1970:*dimensionsPulledAt];
        NSDateFormatter* fmt = [NSDateFormatter new];
        fmt.dateStyle = NSDateFormatterShortStyle;
        fmt.timeStyle = NSDateFormatterShortStyle;
        metaTitle += "  (last: " + su([fmt stringFromDate:date]) + ")";
    }
    NSButton* meta = checkbox(v, metaTitle, NSMakeRect(16, 164, 420, 20), true);
    NSButton* ipm = checkbox(v, "Update IPM (Auto Predict, calendars, events)", NSMakeRect(16, 138, 420, 20),
                             withIpm);
    ipm.enabled = withIpm;
    if (!withIpm) ipm.state = NSControlStateValueOff;
    NSButton* clear = checkbox(
        v, "Clear the " + std::to_string(localCopies) + " .local copies from earlier pulls",
        NSMakeRect(16, 112, 420, 20), false);
    clear.enabled = localCopies > 0;
    label(v, "Your undeployed edits are detected before anything is replaced.",
          NSMakeRect(16, 60, 420, 36));
    pushButton(v, "Pull", NSMakeRect(360, 10, 84, 30), target, @selector(ok:), true);
    pushButton(v, "Cancel", NSMakeRect(270, 10, 84, 30), target, @selector(cancel:));

    PullOptions o;
    if (runModal(win) != 1) return o;
    o.accepted = true;
    o.updateCalculations = calcs.state == NSControlStateValueOn;
    o.updateMetadata = meta.state == NSControlStateValueOn;
    o.updateIpm = ipm.state == NSControlStateValueOn;
    o.clearLocalCopies = clear.state == NSControlStateValueOn;
    return o;
}

// ---------------------------------------------------------------- local changes (LocalChangesForm)

csp::LocalChangesDecision csp::showLocalChangesDialog(const std::string& connectionLabel,
                                            const std::vector<LocalChanges::Change>& changes) {
    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow("Undeployed changes — " + connectionLabel, 620, 420);
    NSView* v = win.contentView;
    label(v,
          "These saved files differ from the last pull and were not deployed. The pull replaces them "
          "with EPM's version.\n\nTick \"Keep both\" to get your file back beside EPM's as "
          "{name}.local.NNN; everything ticked or not is backed up first.",
          NSMakeRect(16, 340, 588, 70));

    CseTableSource* source = [CseTableSource new];
    source.hasCheckColumn = YES;
    source.checked = [NSMutableIndexSet indexSet];
    NSMutableArray* rows = [NSMutableArray array];
    for (const auto& c : changes) [rows addObject:@[ns(c.relative), ns(c.reason)]];
    source.rows = rows;
    NSTableView* table = nil;
    makeTable(v, NSMakeRect(16, 52, 588, 280), {{"File", 420}, {"Why", 130}}, source, &table);
    label(v, "Keep both ⟶ tick the first column.", NSMakeRect(16, 14, 300, 20));
    pushButton(v, "Continue", NSMakeRect(520, 10, 84, 30), target, @selector(ok:), true);
    pushButton(v, "Cancel", NSMakeRect(430, 10, 84, 30), target, @selector(cancel:));

    LocalChangesDecision d;
    if (runModal(win) != 1) return d;
    d.accepted = true;
    NSUInteger idx = source.checked.firstIndex;
    while (idx != NSNotFound) {
        if (idx < changes.size()) d.keepBoth.push_back(changes[idx]);
        idx = [source.checked indexGreaterThanIndex:idx];
    }
    return d;
}

// ---------------------------------------------------------------- validation (ValidationForm)

csp::ValidationDecision csp::showValidationDialog(bool gate, const std::string& fileNameShown,
                                        const std::vector<ValidationIssue>& issues) {
    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow((gate ? "Deploy — validation of " : "Validation of ") + fileNameShown,
                                    640, 420);
    NSView* v = win.contentView;
    long errors = (long)std::count_if(issues.begin(), issues.end(),
                                      [](const ValidationIssue& i) { return i.isError(); });
    label(v,
          std::to_string(issues.size()) + " issue(s), " + std::to_string(errors) +
              " error(s). Double-click an issue to jump to it" +
              (gate ? "; \"Deploy anyway\" continues despite them." : "."),
          NSMakeRect(16, 360, 588, 40));

    CseTableSource* source = [CseTableSource new];
    NSMutableArray* rows = [NSMutableArray array];
    for (const auto& i : issues)
        [rows addObject:@[
            ns(i.severity), ns(std::to_string(i.line)), ns(std::to_string(i.column)), ns(i.message),
            ns(i.ruleId)
        ]];
    source.rows = rows;
    __block ValidationDecision d;
    const std::vector<ValidationIssue>* issuesPtr = &issues;
    source.onDoubleClick = ^(NSInteger row) {
        if (row >= 0 && row < (NSInteger)issuesPtr->size()) {
            d.jumpTo = (*issuesPtr)[(size_t)row];
            [NSApp stopModalWithCode:0];
        }
    };
    NSTableView* table = nil;
    makeTable(v, NSMakeRect(16, 52, 608, 300),
              {{"Severity", 70}, {"Line", 46}, {"Col", 40}, {"Message", 330}, {"Rule", 90}}, source, &table);

    pushButton(v, "Edit validation rules…", NSMakeRect(16, 10, 170, 30), target, @selector(button2:));
    if (gate) {
        pushButton(v, "Deploy anyway", NSMakeRect(500, 10, 124, 30), target, @selector(ok:));
        pushButton(v, "Cancel", NSMakeRect(410, 10, 84, 30), target, @selector(cancel:), true);
    } else {
        pushButton(v, "Close", NSMakeRect(540, 10, 84, 30), target, @selector(cancel:), true);
    }

    NSInteger code = runModal(win);
    if (code == 1) d.proceed = true;
    if (code == 2) d.editRulesRequested = true;
    return d;
}

// ---------------------------------------------------------------- runtime prompts (RtpForm)

std::optional<cse::IMap> csp::showRtpDialog(const std::vector<RuntimePrompt>& prompts, const std::string& ruleName,
                                  const IMap& lastValues) {
    CseModalTarget* target = [CseModalTarget new];
    CGFloat rowH = 52;
    CGFloat h = std::min<CGFloat>(560, 110 + rowH * (CGFloat)prompts.size());
    NSWindow* win = makeModalWindow("Runtime prompts — " + ruleName, 520, h);
    NSView* v = win.contentView;

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 52, 488, h - 70)];
    scroll.hasVerticalScroller = YES;
    NSView* doc = [[NSView alloc]
        initWithFrame:NSMakeRect(0, 0, 470, std::max<CGFloat>(rowH * (CGFloat)prompts.size(), h - 70))];
    scroll.documentView = doc;
    [v addSubview:scroll];

    NSMutableArray<NSTextField*>* fields = [NSMutableArray array];
    CGFloat y = doc.frame.size.height - rowH;
    for (const auto& p : prompts) {
        std::string title = p.name + "  (" + p.typeLabel() +
                            (p.dimension.empty() ? "" : ", " + p.dimension) + ")";
        label(doc, title + (trim(p.promptText).empty() ? "" : " — " + p.promptText),
              NSMakeRect(4, y + 26, 462, 20));
        auto it = lastValues.find(p.name);
        NSTextField* f = field(doc, NSMakeRect(4, y + 2, 462, 24),
                               it != lastValues.end() ? it->second : p.defaultValue);
        [fields addObject:f];
        y -= rowH;
    }
    pushButton(v, "Run", NSMakeRect(420, 10, 84, 30), target, @selector(ok:), true);
    pushButton(v, "Cancel", NSMakeRect(330, 10, 84, 30), target, @selector(cancel:));

    if (runModal(win) != 1) return std::nullopt;
    IMap values = lastValues;
    for (size_t i = 0; i < prompts.size(); i++) values[prompts[i].name] = su(fields[i].stringValue);
    return values;
}

// ---------------------------------------------------------------- variables (VariablesForm)

std::string csp::showVariablesDialog(const ConnectionConfig& cfg, const VariableDictionary& dict, bool groovy,
                                bool calc, const std::string& fileNameShown, std::string* variableNameOut) {
    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow("Variables — " + displayName(cfg), 640, 440);
    NSView* v = win.contentView;
    label(v,
          dict.generatedUtc.empty() ? "Runtime prompts and variables of the last pull."
                                    : "Runtime prompts and variables of the last pull (" + dict.generatedUtc + ").",
          NSMakeRect(16, 394, 588, 20));

    CseTableSource* source = [CseTableSource new];
    NSMutableArray* rows = [NSMutableArray array];
    for (const auto& e : dict.variables)
        [rows addObject:@[
            ns(e.name), ns(e.typeLabel()), ns(e.dimension), ns(std::to_string(e.usedBy)),
            ns(join(e.planTypes, ", "))
        ]];
    source.rows = rows;
    NSTableView* table = nil;
    makeTable(v, NSMakeRect(16, 92, 608, 292),
              {{"Name", 180}, {"Type", 90}, {"Dimension", 110}, {"Used by", 60}, {"Plan types", 140}},
              source, &table);
    source.onDoubleClick = ^(NSInteger) { [NSApp stopModalWithCode:1]; };

    // Insert syntax: Calc → {Name}; Groovy → the default SyntaxHelpers templates.
    NSPopUpButton* syntax = nil;
    if (groovy) {
        syntax = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(16, 56, 240, 26) pullsDown:NO];
        [syntax addItemWithTitle:@"Standard — rtps.{name}"];
        [syntax addItemWithTitle:@"To String — rtps.{name}.toString()"];
        [v addSubview:syntax];
    } else {
        label(v, calc ? "Inserts {Name} at the caret." : "Open a .csc or .js tab to insert.",
              NSMakeRect(16, 58, 400, 20));
    }
    pushButton(v, groovy || calc ? "Insert" : "Close", NSMakeRect(540, 10, 84, 30), target,
               @selector(ok:), true);
    if (groovy || calc) pushButton(v, "Cancel", NSMakeRect(450, 10, 84, 30), target, @selector(cancel:));

    if (runModal(win) != 1) return "";
    NSInteger row = table.selectedRow;
    if (row < 0 || row >= (NSInteger)dict.variables.size()) return "";
    const VariableEntry& e = dict.variables[(size_t)row];
    if (variableNameOut) *variableNameOut = e.name;
    if (calc) return "{" + e.name + "}";
    if (groovy) {
        bool toString = syntax && syntax.indexOfSelectedItem == 1;
        if (!toString) return "rtps." + e.name;
        return ieq(e.type, "member") ? "rtps." + e.name + ".member.toString()"
                                     : "rtps." + e.name + ".toString()";
    }
    return "";
}

// ---------------------------------------------------------------- Auto Predict run (AutoPredictRunForm)

csp::AutoPredictRun csp::showAutoPredictRunDialog(const std::string& jobName,
                                        const std::vector<std::string>& dimensions,
                                        const std::string& lastForce, const std::string& lastDim) {
    CseModalTarget* target = [CseModalTarget new];
    NSWindow* win = makeModalWindow("Run Auto Predict — " + jobName, 440, 200);
    NSView* v = win.contentView;
    NSButton* force = checkbox(v, "Force run (ignore the job's schedule guard)",
                               NSMakeRect(16, 150, 400, 20), ieq(lastForce, "true"));
    label(v, "Paginated dimension (optional):", NSMakeRect(16, 118, 240, 20));
    NSPopUpButton* dim = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(16, 88, 300, 26) pullsDown:NO];
    [dim addItemWithTitle:@"(none)"];
    for (const std::string& d : dimensions) [dim addItemWithTitle:ns(d)];
    if (!lastDim.empty()) [dim selectItemWithTitle:ns(lastDim)];
    [v addSubview:dim];
    pushButton(v, "Run", NSMakeRect(340, 10, 84, 30), target, @selector(ok:), true);
    pushButton(v, "Cancel", NSMakeRect(250, 10, 84, 30), target, @selector(cancel:));

    AutoPredictRun r;
    if (runModal(win) != 1) return r;
    r.accepted = true;
    r.forceRun = force.state == NSControlStateValueOn;
    r.paginatedDimension = dim.indexOfSelectedItem <= 0 ? "" : su(dim.titleOfSelectedItem);
    return r;
}

// ---------------------------------------------------------------- connections (ConfigForm)

@interface CseConnectionsController : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(assign) std::vector<ConnectionConfig>* connections;
@property(strong) NSTableView* table;
@property(strong) NSTextField *name, *url, *application, *username, *folder;
@property(strong) NSSecureTextField* password;
@property(strong) NSButton *savePassword, *pullDims, *readOnly, *pullIpm;
@property(strong) NSPopUpButton* method;
@property(assign) NSInteger editing;      // row loaded into the fields, -1 = new
@end
@implementation CseConnectionsController
- (NSInteger)numberOfRowsInTableView:(NSTableView*)t { return (NSInteger)self.connections->size(); }
- (NSView*)tableView:(NSTableView*)t viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    NSTableCellView* cell = [t makeViewWithIdentifier:@"conn" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"conn";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    const ConnectionConfig& c = (*self.connections)[(size_t)row];
    auto active = ConfigStore::getActive();
    std::string shown = displayName(c);
    if (active && ConfigStore::sameFolder(active->localFolderPath, c.localFolderPath)) shown += "  ✓";
    cell.textField.stringValue = ns(shown);
    return cell;
}
- (void)tableViewSelectionDidChange:(NSNotification*)n {
    NSInteger row = self.table.selectedRow;
    if (row < 0 || row >= (NSInteger)self.connections->size()) return;
    [self loadRow:row];
}
- (void)loadRow:(NSInteger)row {
    self.editing = row;
    const ConnectionConfig& c = (*self.connections)[(size_t)row];
    self.name.stringValue = ns(c.name);
    self.url.stringValue = ns(c.serviceBaseUrl);
    self.application.stringValue = ns(c.application);
    self.username.stringValue = ns(c.username);
    self.folder.stringValue = ns(c.localFolderPath);
    self.password.stringValue = @"";
    self.savePassword.state = c.savePassword ? NSControlStateValueOn : NSControlStateValueOff;
    self.pullDims.state = c.pullDimensionMembers ? NSControlStateValueOn : NSControlStateValueOff;
    self.readOnly.state = c.readOnly ? NSControlStateValueOn : NSControlStateValueOff;
    self.pullIpm.state = c.pullIpm ? NSControlStateValueOn : NSControlStateValueOff;
    [self.method selectItemAtIndex:c.defaultDeployMethod == DeployMethod::CmAndHp ? 1 : 0];
}
- (ConnectionConfig)readFields {
    ConnectionConfig c;
    c.name = su(self.name.stringValue);
    c.serviceBaseUrl = su(self.url.stringValue);
    c.application = su(self.application.stringValue);
    c.username = su(self.username.stringValue);
    c.localFolderPath = su(self.folder.stringValue);
    c.savePassword = self.savePassword.state == NSControlStateValueOn;
    c.pullDimensionMembers = self.pullDims.state == NSControlStateValueOn;
    c.readOnly = self.readOnly.state == NSControlStateValueOn;
    c.pullIpm = self.pullIpm.state == NSControlStateValueOn;
    c.defaultDeployMethod =
        self.method.indexOfSelectedItem == 1 ? DeployMethod::CmAndHp : DeployMethod::CmOnly;
    return c;
}
- (void)newConnection:(id)s {
    self.editing = -1;
    [self.table deselectAll:nil];
    self.name.stringValue = self.url.stringValue = self.application.stringValue = @"";
    self.username.stringValue = self.folder.stringValue = @"";
    self.password.stringValue = @"";
    self.savePassword.state = NSControlStateValueOn;
    self.pullDims.state = self.readOnly.state = self.pullIpm.state = NSControlStateValueOff;
    [self.method selectItemAtIndex:0];
}
- (void)browse:(id)s {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.prompt = @"Choose scripts folder";
    if ([panel runModal] == NSModalResponseOK && panel.URL)
        self.folder.stringValue = panel.URL.path;
}
- (void)saveConnection:(id)s {
    ConnectionConfig c = [self readFields];
    if (trim(c.serviceBaseUrl).empty() || trim(c.localFolderPath).empty() ||
        trim(c.application).empty() || trim(c.username).empty()) {
        showError("Configure EPM Connection",
                  "Service URL, application, user name and local folder are required.");
        return;
    }
    if (!istartsWith(c.serviceBaseUrl, "https://")) {
        showError("Configure EPM Connection", "The service URL must start with https://");
        return;
    }
    std::string replacing =
        self.editing >= 0 && self.editing < (NSInteger)self.connections->size()
            ? (*self.connections)[(size_t)self.editing].localFolderPath
            : "";
    std::string conflict = ConfigStore::folderConflict(c.localFolderPath, replacing);
    if (!conflict.empty()) {
        showError("Configure EPM Connection", conflict);
        return;
    }
    ConfigStore::upsertConfig(c, replacing);
    std::string pw = su(self.password.stringValue);
    if (!pw.empty()) {
        if (c.savePassword) Credentials::savePassword(c, pw);
        else Credentials::rememberForSession(c, pw);
    } else if (!c.savePassword) {
        Credentials::deleteSavedPassword(c);
    }
    *self.connections = ConfigStore::getAll();
    [self.table reloadData];
}
- (void)deleteConnection:(id)s {
    NSInteger row = self.table.selectedRow;
    if (row < 0 || row >= (NSInteger)self.connections->size()) return;
    const ConnectionConfig& c = (*self.connections)[(size_t)row];
    if (!askYesNo("Configure EPM Connection",
                  "Delete the connection '" + displayName(c) + "'?\n\nIts pulled files stay on disk.",
                  "Delete", "Cancel", true))
        return;
    ConfigStore::deleteConfig(c.localFolderPath);
    *self.connections = ConfigStore::getAll();
    [self.table reloadData];
    [self newConnection:nil];
}
- (void)setActiveConnection:(id)s {
    NSInteger row = self.table.selectedRow;
    if (row < 0 || row >= (NSInteger)self.connections->size()) return;
    ConfigStore::setActive((*self.connections)[(size_t)row].localFolderPath);
    [self.table reloadData];
}
- (void)close:(id)s { [NSApp stopModalWithCode:0]; }
@end

void csp::showConnectionsDialog() {
    auto connections = ConfigStore::getAll();
    CseConnectionsController* c = [CseConnectionsController new];
    c.connections = &connections;
    c.editing = -1;

    NSWindow* win = makeModalWindow("Configure EPM Connection", 720, 460);
    NSView* v = win.contentView;

    NSTableView* table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    col.title = @"Connections";
    col.width = 200;
    [table addTableColumn:col];
    table.dataSource = c;
    table.delegate = c;
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 90, 210, 350)];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    [v addSubview:scroll];
    c.table = table;

    CGFloat x = 244, w = 456;
    label(v, "Name (optional):", NSMakeRect(x, 414, 180, 18));
    c.name = field(v, NSMakeRect(x, 390, w, 24));
    label(v, "Service URL (https://…oraclecloud.com):", NSMakeRect(x, 364, 300, 18));
    c.url = field(v, NSMakeRect(x, 340, w, 24));
    label(v, "Application:", NSMakeRect(x, 314, 140, 18));
    c.application = field(v, NSMakeRect(x, 290, 200, 24));
    label(v, "User name:", NSMakeRect(x + 220, 314, 140, 18));
    c.username = field(v, NSMakeRect(x + 220, 290, 236, 24));
    label(v, "Password (stored in the login Keychain):", NSMakeRect(x, 264, 300, 18));
    c.password = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(x, 240, 200, 24)];
    [v addSubview:c.password];
    c.savePassword = checkbox(v, "Save password", NSMakeRect(x + 220, 242, 140, 20), true);
    label(v, "Local scripts folder:", NSMakeRect(x, 214, 200, 18));
    c.folder = field(v, NSMakeRect(x, 190, w - 90, 24));
    pushButton(v, "Browse…", NSMakeRect(x + w - 82, 187, 82, 28), c, @selector(browse:));
    label(v, "Default deploy:", NSMakeRect(x, 160, 110, 18));
    c.method = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(x + 110, 155, 250, 26) pullsDown:NO];
    [c.method addItemWithTitle:@"Calculation Manager only"];
    [c.method addItemWithTitle:@"Calculation Manager and Planning"];
    [v addSubview:c.method];
    c.pullDims = checkbox(v, "Pull dimension members (for member autocomplete and the Navigator)",
                          NSMakeRect(x, 128, w, 20), false);
    c.pullIpm = checkbox(v, "Pull IPM (Auto Predict, calendars, events)", NSMakeRect(x, 106, w, 20), false);
    c.readOnly = checkbox(v, "Read only (no deploys from this Mac)", NSMakeRect(x, 84, w, 20), false);

    pushButton(v, "New", NSMakeRect(16, 52, 66, 28), c, @selector(newConnection:));
    pushButton(v, "Delete", NSMakeRect(86, 52, 66, 28), c, @selector(deleteConnection:));
    pushButton(v, "Set Active", NSMakeRect(156, 52, 80, 28), c, @selector(setActiveConnection:));
    pushButton(v, "Save Connection", NSMakeRect(x, 46, 140, 30), c, @selector(saveConnection:), true);
    pushButton(v, "Close", NSMakeRect(620, 10, 84, 30), c, @selector(close:));
    label(v, "Passwords never leave the login Keychain. Windows exports (.calcstudio-connections) "
             "import with their export key.",
          NSMakeRect(16, 10, 560, 32));

    if (!connections.empty()) {
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        [c loadRow:0];
    }
    runModal(win);
}

// ---------------------------------------------------------------- settings (SettingsForm)

@interface CseSettingsTarget : NSObject
@property(strong) NSButton *installUdl, *comments, *acCalc, *acGroovy;
@end
@implementation CseSettingsTarget
- (void)close:(id)s { [NSApp stopModalWithCode:1]; }
- (void)cancel:(id)s { [NSApp stopModalWithCode:0]; }
- (void)reinstall:(id)s {
    CalcScriptLanguage::reinstall(nppSettingsDir(), nullptr);
    showInfo(PluginName, "The Calc Script language files were rewritten.\n\nRestart Nextpad++ to load them.");
}
- (void)removeUdl:(id)s {
    CalcScriptLanguage::removeFiles(nppSettingsDir(), nullptr);
    showInfo(PluginName, "The Calc Script language files were removed.\n\nRestart Nextpad++ to unload them.");
}
- (void)editCatalog:(id)s {
    if (!fileExists(CalcScriptCatalog::filePath()))
        CalcScriptCatalog::save(CalcScriptCatalog::defaults());
    openInNpp(CalcScriptCatalog::filePath());
}
- (void)editGroovy:(id)s {
    if (!fileExists(GroovyValidationConfig::filePath()))
        GroovyValidationConfig::save(GroovyValidationConfig::defaults());
    openInNpp(GroovyValidationConfig::filePath());
}
- (void)clearRemembered:(id)s {
    PromptValues::clearAll();
    PlanningPending::clearAll();
    showInfo(PluginName, "Remembered prompt values and Planning reminders were cleared.");
}
@end

void csp::showSettingsDialog() {
    PluginSettings s = PluginSettings::current();
    CseSettingsTarget* t = [CseSettingsTarget new];
    NSWindow* win = makeModalWindow("CalcStudio — Configure", 520, 330);
    NSView* v = win.contentView;

    t.installUdl = checkbox(v, "Install the 'Calc Script - Essbase' language for .csc files",
                            NSMakeRect(16, 280, 480, 20), s.installCalcScriptLanguage);
    t.comments = checkbox(v, "Enable the Calc Script comment commands", NSMakeRect(16, 254, 480, 20),
                          s.handleCalcScriptComments);
    t.acCalc = checkbox(v, "Autocomplete Calc Script (@functions, SET, members, {prompts})",
                        NSMakeRect(16, 228, 480, 20), s.autoCompleteCalcScript);
    t.acGroovy = checkbox(v, "Autocomplete Groovy (EPM API members, rtps.)", NSMakeRect(16, 202, 480, 20),
                          s.autoCompleteGroovy);

    pushButton(v, "Rewrite language files", NSMakeRect(16, 160, 180, 28), t, @selector(reinstall:));
    pushButton(v, "Remove language files", NSMakeRect(204, 160, 180, 28), t, @selector(removeUdl:));
    pushButton(v, "Edit Calc Script catalog…", NSMakeRect(16, 126, 180, 28), t, @selector(editCatalog:));
    pushButton(v, "Edit Groovy validation…", NSMakeRect(204, 126, 180, 28), t, @selector(editGroovy:));
    std::string counts = "Remembered prompt values: " + std::to_string(PromptValues::count()) +
                         " · Planning reminders: " + std::to_string(PlanningPending::count());
    label(v, counts, NSMakeRect(16, 94, 400, 20));
    pushButton(v, "Clear", NSMakeRect(420, 90, 84, 28), t, @selector(clearRemembered:));

    pushButton(v, "Save", NSMakeRect(420, 10, 84, 30), t, @selector(close:), true);
    pushButton(v, "Cancel", NSMakeRect(330, 10, 84, 30), t, @selector(cancel:));

    if (runModal(win) != 1) return;
    s.installCalcScriptLanguage = t.installUdl.state == NSControlStateValueOn;
    s.handleCalcScriptComments = t.comments.state == NSControlStateValueOn;
    s.autoCompleteCalcScript = t.acCalc.state == NSControlStateValueOn;
    s.autoCompleteGroovy = t.acGroovy.state == NSControlStateValueOn;
    PluginSettings::save(s);
    PluginSettings::current() = s;
}

// ---------------------------------------------------------------- Dimension Navigator (modeless)

@interface CseNavigatorController : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate,
                                              NSTableViewDataSource, NSTableViewDelegate,
                                              NSWindowDelegate, NSSearchFieldDelegate>
@property(strong) NSPanel* panel;
@property(strong) NSPopUpButton *cube, *dimension;
@property(strong) NSSearchField* search;
@property(strong) NSOutlineView* tree;
@property(strong) NSTableView* results;
@property(strong) NSTextField* details;
@property(strong) NSButton *quotes, *insertButton;
@property(assign) cse::EpmMetadata md;
@property(assign) std::string connectionFolder;
@property(strong) NSMutableArray* searchRows;   // of @[name, alias, dim, parent]
@end

static CseNavigatorController* g_navigator = nil;

// Node wrapper for the outline (owns name + dimension lookup context).
@interface CseNavNode : NSObject
@property(assign) const cse::EpmMetadata::DimensionInfo* dim;
@property(copy) NSString* name;       // member (or the dimension itself when parentless root)
@end
@implementation CseNavNode
@end

@implementation CseNavigatorController

- (std::vector<const EpmMetadata::DimensionInfo*>)dimensionsInScope {
    std::vector<const EpmMetadata::DimensionInfo*> out;
    std::string cube = su(self.cube.titleOfSelectedItem);
    std::string dim = su(self.dimension.titleOfSelectedItem);
    if (!self.md.dims) return out;
    if (!cube.empty() && cube != "(all cubes)") {
        auto it = self.md.dims->byCube.find(cube);
        if (it != self.md.dims->byCube.end())
            for (const auto& [n, d] : it->second)
                if (dim.empty() || dim == "(all)" || ieq(n, dim)) out.push_back(&d);
    } else {
        for (const auto& [n, d] : self.md.dims->byName)
            if (dim.empty() || dim == "(all)" || ieq(n, dim)) out.push_back(&d);
    }
    return out;
}

- (void)reloadScope {
    [self.tree reloadData];
    [self runSearch];
}

- (void)showConnection:(const ConnectionConfig&)cfg {
    self.connectionFolder = cfg.localFolderPath;
    self.md = EpmMetadata::load(cfg.localFolderPath);
    [self.cube removeAllItems];
    [self.cube addItemWithTitle:@"(all cubes)"];
    if (self.md.dims)
        for (const auto& [cube, dims] : self.md.dims->cubes) [self.cube addItemWithTitle:ns(cube)];
    [self scopeChanged:nil];
    self.panel.title = ns("Dimension Navigator — " + displayName(cfg));
}

- (void)scopeChanged:(id)sender {
    [self.dimension removeAllItems];
    [self.dimension addItemWithTitle:@"(all)"];
    std::string cube = su(self.cube.titleOfSelectedItem);
    if (self.md.dims) {
        if (cube != "(all cubes)") {
            auto it = self.md.dims->byCube.find(cube);
            if (it != self.md.dims->byCube.end())
                for (const auto& [n, d] : it->second) [self.dimension addItemWithTitle:ns(n)];
        } else {
            for (const auto& [n, d] : self.md.dims->byName) [self.dimension addItemWithTitle:ns(n)];
        }
    }
    [self reloadScope];
}

// ---- outline (lazy hierarchy) ----

- (NSInteger)outlineView:(NSOutlineView*)o numberOfChildrenOfItem:(id)item {
    if (!item) return (NSInteger)[self dimensionsInScope].size();
    CseNavNode* n = item;
    if (!n.dim->hasHierarchy())
        return [n.name isEqualToString:ns(n.dim->name)] ? (NSInteger)n.dim->members.size() : 0;
    return (NSInteger)n.dim->childrenOf(su(n.name)).size();
}
- (id)outlineView:(NSOutlineView*)o child:(NSInteger)index ofItem:(id)item {
    CseNavNode* node = [CseNavNode new];
    if (!item) {
        auto dims = [self dimensionsInScope];
        node.dim = dims[(size_t)index];
        node.name = ns(node.dim->name);
        return node;
    }
    CseNavNode* n = item;
    node.dim = n.dim;
    if (!n.dim->hasHierarchy()) {
        node.name = ns(n.dim->members[(size_t)index]);
    } else {
        auto kids = n.dim->childrenOf(su(n.name));
        node.name = ns(kids[(size_t)index]->name);
    }
    return node;
}
- (BOOL)outlineView:(NSOutlineView*)o isItemExpandable:(id)item {
    return [self outlineView:o numberOfChildrenOfItem:item] > 0;
}
- (NSView*)outlineView:(NSOutlineView*)o viewForTableColumn:(NSTableColumn*)c item:(id)item {
    NSTableCellView* cell = [o makeViewWithIdentifier:@"node" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"node";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    CseNavNode* n = item;
    cell.textField.stringValue = n.name;
    return cell;
}
- (void)outlineViewSelectionDidChange:(NSNotification*)note {
    CseNavNode* n = [self.tree itemAtRow:self.tree.selectedRow];
    if (!n) return;
    self.insertButton.enabled = YES;
    std::string alias;
    for (const auto& node : n.dim->nodes)
        if (ieq(node.name, su(n.name)) && !node.alias.empty()) { alias = node.alias; break; }
    self.details.stringValue =
        ns(su(n.name) + (alias.empty() ? "" : "  —  " + alias) + "   (" + n.dim->name + ")");
}

// ---- search ----

- (void)controlTextDidChange:(NSNotification*)n { [self runSearch]; }

- (void)runSearch {
    [self.searchRows removeAllObjects];
    std::string q = trim(su(self.search.stringValue));
    if (!q.empty()) {
        int found = 0;
        for (const auto* d : [self dimensionsInScope]) {
            if (d->hasHierarchy()) {
                for (const auto& node : d->nodes) {
                    bool hit = icontains(node.name, q) || (!node.alias.empty() && icontains(node.alias, q));
                    if (!hit) continue;
                    if (++found > 300) break;
                    [self.searchRows
                        addObject:@[ns(node.name), ns(node.alias), ns(d->name), ns(node.parent)]];
                }
            } else {
                for (const auto& m : d->members) {
                    if (!icontains(m, q)) continue;
                    if (++found > 300) break;
                    [self.searchRows addObject:@[ns(m), @"", ns(d->name), ns(d->name)]];
                }
            }
            if (found > 300) break;
        }
    }
    [self.results reloadData];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)t { return (NSInteger)self.searchRows.count; }
- (NSView*)tableView:(NSTableView*)t viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    NSTableCellView* cell = [t makeViewWithIdentifier:col.identifier owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = col.identifier;
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSInteger colIndex = (NSInteger)[t.tableColumns indexOfObject:col];
    NSArray* r = self.searchRows[(NSUInteger)row];
    cell.textField.stringValue = colIndex < (NSInteger)r.count ? r[(NSUInteger)colIndex] : @"";
    return cell;
}
- (void)tableViewSelectionDidChange:(NSNotification*)n {
    NSInteger row = self.results.selectedRow;
    if (row < 0) return;
    self.insertButton.enabled = YES;
    NSArray* r = self.searchRows[(NSUInteger)row];
    self.details.stringValue = [NSString
        stringWithFormat:@"%@%@   (%@, parent: %@)", r[0],
                         [r[1] length] ? [@"  —  " stringByAppendingString:r[1]] : @"", r[2], r[3]];
}

// ---- insert ----

- (NSString*)selectedMember {
    if (self.results.selectedRow >= 0)
        return self.searchRows[(NSUInteger)self.results.selectedRow][0];
    CseNavNode* n = [self.tree itemAtRow:self.tree.selectedRow];
    return n ? n.name : nil;
}
- (void)insert:(id)s {
    NSString* member = [self selectedMember];
    if (!member) return;
    std::string text = su(member);
    if (self.quotes.state == NSControlStateValueOn) text = "\"" + text + "\"";
    NppHandle sci = currentScintilla();
    sendSci(sci, SCI_REPLACESEL, 0, (intptr_t)text.c_str());
    sendSci(sci, SCI_GRABFOCUS);
}
- (void)copyMember:(id)s {
    NSString* member = [self selectedMember];
    if (!member) return;
    [[NSPasteboard generalPasteboard] clearContents];
    [[NSPasteboard generalPasteboard] setString:member forType:NSPasteboardTypeString];
}
- (void)windowWillClose:(NSNotification*)n { g_navigator = nil; }
@end

void csp::openDimensionNavigator(const ConnectionConfig& cfg) {
    if (g_navigator) {
        [g_navigator showConnection:cfg];
        [g_navigator.panel makeKeyAndOrderFront:nil];
        return;
    }
    EpmMetadata md = EpmMetadata::load(cfg.localFolderPath);
    if (!md.hasDimensions()) {
        showInfo("Dimension Navigator",
                 "No dimension members have been pulled for this connection.\n\nTick 'Pull dimension "
                 "members' in Configure EPM Connection, then run Pull Calculations.");
        return;
    }

    CseNavigatorController* c = [CseNavigatorController new];
    c.searchRows = [NSMutableArray array];

    NSPanel* panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 720, 520)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.releasedWhenClosed = NO;
    panel.delegate = c;
    [panel center];
    NSView* v = panel.contentView;
    c.panel = panel;

    label(v, "Cube:", NSMakeRect(16, 484, 44, 20));
    c.cube = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(60, 480, 160, 26) pullsDown:NO];
    c.cube.target = c;
    c.cube.action = @selector(scopeChanged:);
    [v addSubview:c.cube];
    label(v, "Dimension:", NSMakeRect(232, 484, 80, 20));
    c.dimension = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(310, 480, 160, 26) pullsDown:NO];
    c.dimension.target = c;
    c.dimension.action = @selector(reloadScope);
    [v addSubview:c.dimension];
    c.search = [[NSSearchField alloc] initWithFrame:NSMakeRect(484, 480, 220, 26)];
    c.search.delegate = c;
    c.search.placeholderString = @"Search members and aliases";
    [v addSubview:c.search];

    // Left: tree. Right: search results.
    NSOutlineView* tree = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    NSTableColumn* tc = [[NSTableColumn alloc] initWithIdentifier:@"m"];
    tc.title = @"Hierarchy";
    tc.width = 300;
    [tree addTableColumn:tc];
    tree.outlineTableColumn = tc;
    tree.dataSource = c;
    tree.delegate = c;
    NSScrollView* treeScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 84, 336, 384)];
    treeScroll.documentView = tree;
    treeScroll.hasVerticalScroller = YES;
    treeScroll.borderType = NSBezelBorder;
    treeScroll.autoresizingMask = NSViewHeightSizable;
    [v addSubview:treeScroll];
    c.tree = tree;

    NSTableView* results = [[NSTableView alloc] initWithFrame:NSZeroRect];
    struct Col { NSString* t; CGFloat w; };
    Col cols[] = {{@"Member", 120}, {@"Alias", 90}, {@"Dimension", 70}, {@"Parent", 60}};
    for (const auto& cc : cols) {
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:cc.t];
        col.title = cc.t;
        col.width = cc.w;
        [results addTableColumn:col];
    }
    results.dataSource = c;
    results.delegate = c;
    results.usesAlternatingRowBackgroundColors = YES;
    NSScrollView* resScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(360, 84, 344, 384)];
    resScroll.documentView = results;
    resScroll.hasVerticalScroller = YES;
    resScroll.borderType = NSBezelBorder;
    resScroll.autoresizingMask = NSViewHeightSizable | NSViewWidthSizable;
    [v addSubview:resScroll];
    c.results = results;

    c.details = label(v, "", NSMakeRect(16, 52, 688, 22));
    c.quotes = checkbox(v, "Insert with \"quotes\"", NSMakeRect(16, 14, 170, 22), true);
    c.insertButton = pushButton(v, "Insert at caret", NSMakeRect(560, 10, 144, 30), c, @selector(insert:), true);
    c.insertButton.enabled = NO;
    pushButton(v, "Copy", NSMakeRect(470, 10, 84, 30), c, @selector(copyMember:));

    g_navigator = c;
    [c showConnection:cfg];
    [panel makeKeyAndOrderFront:nil];
}

void csp::navigatorFollowsTab() {
    @try {
        if (!g_navigator) return;
        auto cfg = connectionOfActiveTab();
        if (cfg && !ConfigStore::sameFolder(cfg->localFolderPath, g_navigator.connectionFolder))
            [g_navigator showConnection:*cfg];
    } @catch (NSException*) {}
}

