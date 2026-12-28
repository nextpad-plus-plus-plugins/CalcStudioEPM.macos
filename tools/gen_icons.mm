// Dev-time tool: renders the toolbar icon pairs from SF Symbols to assets/.
// clang++ -fobjc-arc -framework Cocoa tools/gen_icons.mm -o /tmp/claude-502/gen_icons && /tmp/claude-502/gen_icons
#import <Cocoa/Cocoa.h>
static void render(NSString* symbol, NSString* path, NSColor* tint) {
    NSImage* img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    NSImageSymbolConfiguration* cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:22 weight:NSFontWeightMedium];
    img = [img imageWithSymbolConfiguration:cfg];
    NSSize size = NSMakeSize(32, 32);
    NSImage* out = [[NSImage alloc] initWithSize:size];
    [out lockFocus];
    [tint set];
    NSRect r = NSMakeRect(2, 2, 28, 28);
    [img drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    [[tint colorWithAlphaComponent:1.0] set];
    NSRectFillUsingOperation(NSMakeRect(0,0,32,32), NSCompositingOperationSourceAtop);
    [out unlockFocus];
    CGImageRef cg = [out CGImageForProposedRect:nil context:nil hints:nil];
    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
    rep.size = size;
    NSData* png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:path atomically:YES];
}
int main() {
    NSDictionary* icons = @{
        @"gear": @"gearshape", @"download": @"arrow.down.circle", @"workspace": @"folder",
        @"variables": @"curlybraces", @"hierarchy": @"list.bullet.indent",
        @"validate": @"checkmark.seal", @"deploy": @"arrow.up.circle", @"cloudplay": @"play.circle",
    };
    for (NSString* name in icons) {
        render(icons[name], [NSString stringWithFormat:@"assets/%@.png", name],
               [NSColor colorWithWhite:0.15 alpha:1]);
        render(icons[name], [NSString stringWithFormat:@"assets/%@_dark.png", name],
               [NSColor colorWithWhite:0.92 alpha:1]);
    }
    return 0;
}
