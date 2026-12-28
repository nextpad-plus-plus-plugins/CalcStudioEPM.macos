// CseProbe — in-app probe for CalcStudioEPM.macos. NOT part of the plugin.
// Drives the menu, verifies the UDL install, and exercises the autocomplete
// path (the c3e.20 deferred-show workaround) by synthesizing SCN_CHARADDED
// notifications straight into the plugin's beNotified export after putting
// real characters into a .csc buffer.
// Writes /tmp/claude-502/g09b-probe/cse-probe.log + cse-probe-done.
//
// Compile:
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src -I ../../notepad-plus-plus-macos/scintilla/include \
//     -framework Cocoa probe/CseProbe.mm -o probe/CseProbe.dylib

#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <cstdio>
#include <cstring>
#include <string>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#define IDM_FILE_CLOSE 41003
static const char *kDir = "/tmp/claude-502/g09b-probe";

static NppData g_npp;
static FuncItem g_item[1];
static FILE *g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer *g_pump = nil;
static int g_pending = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;
static void (*g_targetBeNotified)(SCNotification*) = nullptr;

static intptr_t npp(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, m, w, l);
}
static intptr_t sci(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._scintillaMainHandle, m, w, l);
}
static void logf(const char *fmt, ...) {
    if (!g_log) return;
    va_list a; va_start(a, fmt); vfprintf(g_log, fmt, a); va_end(a);
    fputc('\n', g_log); fflush(g_log);
}
static void check(bool ok, const char *what) {
    (ok ? g_pass : g_fail)++;
    logf("[%s] %s", ok ? "PASS" : "FAIL", what);
}
static void next(int s, double d) { g_pending = s; g_due = CFAbsoluteTimeGetCurrent() + d; }
static void finish() {
    logf("RESULT: %s (%d pass, %d fail)", g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    if (g_log) fclose(g_log); g_log = nullptr;
    char p[256]; snprintf(p, sizeof(p), "%s/cse-probe-done", kDir);
    FILE *f = fopen(p, "w"); if (f) fclose(f);
    [g_pump invalidate]; g_pump = nil;
}

static bool menuItemExists(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            for (NSMenuItem *c in p.submenu.itemArray)
                if ([c.title isEqualToString:@(item)]) return true;
        }
    }
    return false;
}

static bool anyModalUp() {
    for (NSWindow *w in NSApp.windows)
        if (w.visible && ([w isKindOfClass:NSClassFromString(@"NSAlertPanel")] ||
                          [NSStringFromClass(w.class) containsString:@"Alert"]))
            return true;
    return NSApp.modalWindow != nil;
}

// Puts ch into the buffer at the caret and hands the plugin the matching
// SCN_CHARADDED (SCI_ADDTEXT alone never raises one — that path is user input).
static void probeTypeChar(char ch) {
    char buf[2] = {ch, 0};
    sci(SCI_ADDTEXT, 1, (intptr_t)buf);
    if (!g_targetBeNotified) return;
    SCNotification scn;
    memset(&scn, 0, sizeof(scn));
    scn.nmhdr.hwndFrom = (void*)g_npp._scintillaMainHandle;
    scn.nmhdr.code = SCN_CHARADDED;
    scn.ch = ch;
    g_targetBeNotified(&scn);
}

static const char *kPluginDylib =
    "/Users/leto/Library/Application Support/Nextpad++/plugins/CalcStudioEPM/CalcStudioEPM.dylib";

static void step(int s) {
    switch (s) {
    case 0: {
        const char *menu = "CalcStudio for Oracle EPM";
        check(menuItemExists(menu, "Configure EPM Connection"), "menu 'Configure EPM Connection' present");
        check(menuItemExists(menu, "Pull Calculations"), "menu 'Pull Calculations' present");
        check(menuItemExists(menu, "Deploy Active Tab"), "menu 'Deploy Active Tab' present");
        check(menuItemExists(menu, "Dimension Navigator"), "menu 'Dimension Navigator' present");
        check(menuItemExists(menu, "About CalcStudio…"), "menu 'About CalcStudio…' present");
        check(!anyModalUp(), "no modal window after startup");

        // UDL files written (pre-seeded by gen_udl; the plugin re-verifies them).
        char settings[2048] = {0};
        npp(NPPM_GETNPPSETTINGSDIRPATH, sizeof(settings), (intptr_t)settings);
        NSString *dir = [[NSString stringWithUTF8String:settings]
            stringByAppendingPathComponent:@"userDefineLangs"];
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        int calcUdls = 0;
        for (NSString *f in files)
            if ([f containsString:@"Calc Script - Essbase"]) calcUdls++;
        char line[128];
        snprintf(line, sizeof(line), "Calc Script UDL files present (found %d, want 2)", calcUdls);
        check(calcUdls >= 2, line);

        // The plugin's beNotified, to synthesize SCN_CHARADDED into.
        void *handle = dlopen(kPluginDylib, RTLD_NOLOAD | RTLD_LAZY);
        if (!handle) handle = dlopen(kPluginDylib, RTLD_LAZY);
        if (handle) g_targetBeNotified = (void (*)(SCNotification*))dlsym(handle, "beNotified");
        check(g_targetBeNotified != nullptr, "plugin beNotified export reachable");

        // Fixture .csc tab.
        char fx[512];
        snprintf(fx, sizeof(fx), "%s/cse-fixture.csc", kDir);
        FILE *f = fopen(fx, "w");
        if (f) { fputs("/* probe fixture */\n", f); fclose(f); }
        check(npp(NPPM_DOOPEN, 0, (intptr_t)fx) != 0, "DOOPEN cse-fixture.csc");
        next(1, 1.5);
        break;
    }
    case 1: {
        // Autocomplete on '@' — the deferred show must survive the host's
        // own CHARADDED handling.
        sci(SCI_GOTOPOS, (uintptr_t)sci(SCI_GETLENGTH));
        probeTypeChar('@');
        next(2, 1.0);
        break;
    }
    case 2: {
        check(sci(SCI_AUTOCACTIVE) != 0, "function list open after '@' (deferred show)");
        // A word character: the host's word completion fires too — our re-show
        // must keep the plugin's list alive.
        probeTypeChar('C');
        next(3, 1.0);
        break;
    }
    case 3: {
        check(sci(SCI_AUTOCACTIVE) != 0, "list still open after a word char (re-show over host)");
        sci(SCI_AUTOCCANCEL);
        // SET options list after "SET ".
        sci(SCI_ADDTEXT, 1, (intptr_t)"\n");
        for (const char *p = "SET"; *p; p++) probeTypeChar(*p);
        probeTypeChar(' ');
        next(4, 1.0);
        break;
    }
    case 4: {
        check(sci(SCI_AUTOCACTIVE) != 0, "SET options list open after 'SET '");
        sci(SCI_AUTOCCANCEL);
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
        next(5, 1.0);
        break;
    }
    case 5: {
        check(!anyModalUp(), "no modal window at the end");
        finish();
        break;
    }
    }
}

static void pump() {
    if (g_inPump) return;
    g_inPump = true;
    if (g_pending >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
        int s = g_pending; g_pending = -1; step(s);
    }
    g_inPump = false;
}

extern "C" {
NPP_EXPORT void setInfo(struct NppData d) { g_npp = d; }
NPP_EXPORT const char *getName() { return "CseProbe"; }
static void noop() {}
NPP_EXPORT FuncItem *getFuncsArray(int *n) {
    strncpy(g_item[0]._itemName, "CseProbe (no-op)", sizeof(g_item[0]._itemName) - 1);
    g_item[0]._pFunc = &noop;
    *n = 1;
    return g_item;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n || n->nmhdr.code != NPPN_READY) return;
    mkdir("/tmp/claude-502", 0755); mkdir(kDir, 0755);
    char p[256]; snprintf(p, sizeof(p), "%s/cse-probe.log", kDir);
    g_log = fopen(p, "w");
    logf("CseProbe start");
    g_pump = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) { pump(); }];
    [NSRunLoop.mainRunLoop addTimer:g_pump forMode:NSRunLoopCommonModes];
    next(0, 3.0);
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
NPP_EXPORT int isUnicode() { return 1; }
}
