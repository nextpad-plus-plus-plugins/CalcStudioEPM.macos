// The shared step-progress window — the port of StepProgressForm.cs and the
// Pull/Deploy/Execute/Ipm progress forms collapsed into one: a modal window
// with a status line, a live log and Cancel, running the work on a background
// queue.
#import <Cocoa/Cocoa.h>
#include "PluginShared.h"

@interface CseProgressController : NSObject
@property(strong) NSWindow* window;
@property(strong) NSTextField* statusLabel;
@property(strong) NSTextView* logView;
@property(strong) NSButton* actionButton;       // Cancel while running, Close when done
@property(strong) NSProgressIndicator* spinner;
@property(assign) BOOL running;
@property(assign) BOOL cancelRequested;
@end

@implementation CseProgressController

- (instancetype)initWithTitle:(NSString*)title {
    if (!(self = [super init])) return nil;
    NSRect frame = NSMakeRect(0, 0, 640, 420);
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:NSWindowStyleMaskTitled
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = title;
    _window.releasedWhenClosed = NO;
    NSView* content = _window.contentView;

    _statusLabel = [NSTextField labelWithString:@"Starting…"];
    _statusLabel.frame = NSMakeRect(52, 380, 572, 20);
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _statusLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:_statusLabel];

    _spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(16, 374, 28, 28)];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.autoresizingMask = NSViewMinYMargin;
    [_spinner startAnimation:nil];
    [content addSubview:_spinner];

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 52, 608, 312)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _logView = [[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
    _logView.editable = NO;
    _logView.richText = NO;
    _logView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    _logView.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = _logView;
    [content addSubview:scroll];

    _actionButton = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(actionPressed:)];
    _actionButton.frame = NSMakeRect(524, 12, 100, 32);
    _actionButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [content addSubview:_actionButton];

    [_window center];
    _running = YES;
    return self;
}

- (void)actionPressed:(id)sender {
    if (self.running) {
        self.cancelRequested = YES;
        self.actionButton.enabled = NO;
        self.statusLabel.stringValue = @"Cancelling…";
    } else {
        [NSApp stopModal];
        [self.window orderOut:nil];
    }
}

- (void)appendLog:(NSString*)line {
    NSString* text = [line stringByAppendingString:@"\n"];
    [self.logView.textStorage
        appendAttributedString:[[NSAttributedString alloc]
                                   initWithString:text
                                       attributes:@{
                                           NSFontAttributeName: self.logView.font,
                                           NSForegroundColorAttributeName: NSColor.labelColor,
                                       }]];
    [self.logView scrollRangeToVisible:NSMakeRange(self.logView.string.length, 0)];
}

- (void)finishWithError:(NSString*)errorOrNil {
    self.running = NO;
    [self.spinner stopAnimation:nil];
    self.statusLabel.stringValue = errorOrNil ? @"Failed." : @"Done.";
    if (errorOrNil) [self appendLog:[@"\n[ERROR] " stringByAppendingString:errorOrNil]];
    self.actionButton.title = @"Close";
    self.actionButton.enabled = YES;
    self.actionButton.keyEquivalent = @"\r";
}

@end

namespace csp {

bool runWithProgress(const std::string& title, const WorkFn& work, std::string* errorOut) {
    @autoreleasepool {
        CseProgressController* ctl =
            [[CseProgressController alloc] initWithTitle:[NSString stringWithUTF8String:title.c_str()] ?: @""];

        __block std::string errorText;
        __block bool succeeded = false;
        CseProgressController* __weak weakCtl = ctl;

        cse::Progress log = [weakCtl](const std::string& line) {
            NSString* text = [NSString stringWithUTF8String:line.c_str()] ?: @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakCtl appendLog:text];
            });
        };
        cse::Progress status = [weakCtl](const std::string& line) {
            NSString* text = [NSString stringWithUTF8String:line.c_str()] ?: @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                weakCtl.statusLabel.stringValue = text;
            });
        };
        std::function<bool()> cancelled = [weakCtl]() {
            return weakCtl.cancelRequested == YES;
        };

        WorkFn workCopy = work;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            std::string failure;
            bool ok = false;
            try {
                workCopy(log, status, cancelled);
                ok = true;
            } catch (const std::exception& ex) {
                failure = ex.what();
            } catch (...) {
                failure = "Unknown error.";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                succeeded = ok;
                errorText = failure;
                [weakCtl finishWithError:ok ? nil
                                         : ([NSString stringWithUTF8String:failure.c_str()] ?: @"error")];
            });
        });

        [NSApp runModalForWindow:ctl.window];
        [ctl.window orderOut:nil];
        if (errorOut) *errorOut = errorText;
        return succeeded;
    }
}

} // namespace csp
