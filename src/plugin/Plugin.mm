// Plugin entry points — the port of NppPlugin/Plugin.cs + the lifecycle half of
// Main.cs. Menu layout keeps the Windows command indices 0–11 and appends the
// macOS replacements (CM+HP deploy, connection switch, comment commands).
#import <Cocoa/Cocoa.h>
#include "PluginShared.h"
#include "CalcScriptLanguage.h"
#include "GroovySupport.h"
#include "PathConstants.h"

#include <cstdio>

namespace csp {

NppData g_npp{};
bool g_nppReady = false;

using namespace cse;

intptr_t sendNpp(uint32_t msg, uintptr_t wParam, intptr_t lParam) {
    return g_npp._sendMessage ? g_npp._sendMessage(g_npp._nppHandle, msg, wParam, lParam) : 0;
}
intptr_t sendSci(NppHandle sci, uint32_t msg, uintptr_t wParam, intptr_t lParam) {
    return g_npp._sendMessage ? g_npp._sendMessage(sci, msg, wParam, lParam) : 0;
}
NppHandle currentScintilla() {
    int view = 0;
    sendNpp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
    return view == 0 ? g_npp._scintillaMainHandle : g_npp._scintillaSecondHandle;
}

std::string nppString(uint32_t msg, size_t cap) {
    std::vector<char> buf(cap, 0);
    if (!sendNpp(msg, cap, (intptr_t)buf.data())) return "";
    return std::string(buf.data());
}
std::string activeFilePath() { return nppString(NPPM_GETFULLCURRENTPATH); }
std::string pluginsConfigDir() { return nppString(NPPM_GETPLUGINSCONFIGDIR); }
std::string nppSettingsDir() { return nppString(NPPM_GETNPPSETTINGSDIRPATH); }
std::string pluginHomePath() { return nppString(NPPM_GETPLUGINHOMEPATH); }

std::string editorText(NppHandle sci) {
    intptr_t len = sendSci(sci, SCI_GETTEXTLENGTH);
    if (len <= 0) return "";
    std::string out((size_t)len + 1, '\0');
    sendSci(sci, SCI_GETTEXT, (uintptr_t)len + 1, (intptr_t)out.data());
    out.resize(strlen(out.c_str()));
    return out;
}

void logLine(const std::string& line) {
    static std::string path = pathJoin(std::string([NSTemporaryDirectory() UTF8String]),
                                       "CalcStudioEPM_startup.log");
    FILE* f = fopen(path.c_str(), "a");
    if (!f) return;
    fprintf(f, "[%s] %s\n", localNowFormat("%H:%M:%S").c_str(), line.c_str());
    fclose(f);
}

void openInNpp(const std::string& path) {
    sendNpp(NPPM_DOOPEN, 0, (intptr_t)path.c_str());
}

// ---------------------------------------------------------------- connections for the active tab

std::string displayName(const ConnectionConfig& c) {
    return trim(c.name).empty() ? c.localFolderPath : c.name;
}

std::optional<ConnectionConfig> connectionOfActiveTab() {
    std::string path = activeFilePath();
    if (path.empty()) return std::nullopt;
    std::optional<ConnectionConfig> best;
    size_t bestLen = 0;
    for (const ConnectionConfig& c : ConfigStore::getAll()) {
        if (trim(c.localFolderPath).empty()) continue;
        std::string folder = trimEnd(c.localFolderPath, "/") + "/";
        if (istartsWith(path, folder) && folder.size() > bestLen) {
            best = c;
            bestLen = folder.size();
        }
    }
    return best;
}

std::optional<ConnectionConfig> tryLoadConfig() {
    auto cfg = ConfigStore::getActive();
    if (cfg) return cfg;
    showInfo(PluginName, "No connection settings found.\nPlease use 'Configure EPM Connection' to add one.");
    return std::nullopt;
}

std::optional<ConnectionConfig> connectionForTab() {
    if (auto c = connectionOfActiveTab()) return c;
    return tryLoadConfig();
}

// ---------------------------------------------------------------- status bar

static std::string g_lastAutoDetectedFolder;

void updateStatusBar() {
    auto all = ConfigStore::getAll();
    if (all.empty()) return;

    std::string filePath = activeFilePath();
    if (!filePath.empty()) {
        std::optional<ConnectionConfig> best;
        size_t bestLen = 0;
        for (const ConnectionConfig& c : all) {
            if (trim(c.localFolderPath).empty()) continue;
            std::string folder = trimEnd(c.localFolderPath, "/") + "/";
            if (istartsWith(filePath, folder) && folder.size() > bestLen) {
                best = c;
                bestLen = folder.size();
            }
        }
        if (best && !ieq(g_lastAutoDetectedFolder, best->localFolderPath)) {
            ConfigStore::setActive(best->localFolderPath);
            g_lastAutoDetectedFolder = best->localFolderPath;
        }
    }

    auto shown = connectionOfActiveTab();
    if (!shown) shown = ConfigStore::getActive();
    if (!shown) return;
    std::string text = displayName(*shown) + (shown->readOnly ? " (read only)" : "");
    sendNpp(NPPM_SETSTATUSBAR, 0, (intptr_t)text.c_str());
}

// ---------------------------------------------------------------- alerts

void showInfo(const std::string& title, const std::string& message) {
    @autoreleasepool {
        NSAlert* alert = [NSAlert new];
        alert.messageText = [NSString stringWithUTF8String:title.c_str()] ?: @"";
        alert.informativeText = [NSString stringWithUTF8String:message.c_str()] ?: @"";
        alert.alertStyle = NSAlertStyleInformational;
        [alert runModal];
    }
}
void showError(const std::string& title, const std::string& message) {
    @autoreleasepool {
        NSAlert* alert = [NSAlert new];
        alert.messageText = [NSString stringWithUTF8String:(title + " — Error").c_str()] ?: @"Error";
        alert.informativeText = [NSString stringWithUTF8String:message.c_str()] ?: @"";
        alert.alertStyle = NSAlertStyleCritical;
        [alert runModal];
    }
}
bool askYesNo(const std::string& title, const std::string& message,
              const std::string& yes, const std::string& no, bool defaultIsNo) {
    @autoreleasepool {
        NSAlert* alert = [NSAlert new];
        alert.messageText = [NSString stringWithUTF8String:title.c_str()] ?: @"";
        alert.informativeText = [NSString stringWithUTF8String:message.c_str()] ?: @"";
        if (defaultIsNo) {
            [alert addButtonWithTitle:[NSString stringWithUTF8String:no.c_str()]];
            [alert addButtonWithTitle:[NSString stringWithUTF8String:yes.c_str()]];
            return [alert runModal] == NSAlertSecondButtonReturn;
        }
        [alert addButtonWithTitle:[NSString stringWithUTF8String:yes.c_str()]];
        [alert addButtonWithTitle:[NSString stringWithUTF8String:no.c_str()]];
        return [alert runModal] == NSAlertFirstButtonReturn;
    }
}
int askChoice(const std::string& title, const std::string& message,
              const std::vector<std::string>& buttons) {
    @autoreleasepool {
        NSAlert* alert = [NSAlert new];
        alert.messageText = [NSString stringWithUTF8String:title.c_str()] ?: @"";
        alert.informativeText = [NSString stringWithUTF8String:message.c_str()] ?: @"";
        for (const std::string& b : buttons)
            [alert addButtonWithTitle:[NSString stringWithUTF8String:b.c_str()]];
        NSModalResponse r = [alert runModal];
        long index = r - NSAlertFirstButtonReturn;
        return index >= 0 && index < (long)buttons.size() ? (int)index : -1;
    }
}

// ---------------------------------------------------------------- UDL install (Main.InstallCalcScriptLanguage)

static void installCalcScriptLanguage() {
    @try {
        if (!PluginSettings::current().installCalcScriptLanguage) return;
        std::string settingsDir = nppSettingsDir();
        CalcScriptLanguage::InstallResult r =
            CalcScriptLanguage::ensureInstalled(settingsDir, [](const std::string& l) { logLine(l); });
        if (!r.installed && r.updated) {
            showInfo(PluginName,
                     std::string("The '") + CalcScriptLanguage::Name + "' language was updated by this "
                     "version of CalcStudio.\n\nRestart Nextpad++ to see the new colours.");
            return;
        }
        if (!r.installed) return;
        std::string others;
        if (!r.otherLanguagesForCsc.empty()) {
            std::vector<std::string> quoted;
            for (const std::string& n : r.otherLanguagesForCsc) quoted.push_back("'" + n + "'");
            others = "\n\nThese user languages are also set for .csc files: " + join(quoted, ", ") +
                     ". Remove \"csc\" from their extension (Language › User Defined Language › "
                     "Define your language…) so Nextpad++ uses Calc Script - Essbase.";
        }
        showInfo(PluginName,
                 std::string("The '") + CalcScriptLanguage::Name + "' language (with a dark mode version) "
                 "was installed for .csc files: Essbase functions, commands, SET options, member names, "
                 "runtime prompts and FIX/IF/LOOP folding.\n\nRestart Nextpad++ to start using it." + others);
    } @catch (NSException* ex) {
        logLine(std::string("Installing the Calc Script language failed: ") +
                (ex.reason ? [ex.reason UTF8String] : "?"));
    }
}

// ---------------------------------------------------------------- menu + entry points

struct Command {
    const char* name;
    void (*fn)();
    ShortcutKey* shortcut;
};

static void safeRun(const char* commandName, void (*fn)()) {
    try {
        fn();
    } catch (const std::exception& ex) {
        logLine(std::string(commandName) + ": UNHANDLED EXCEPTION: " + ex.what());
        showError(commandName, std::string("An unexpected error occurred:\n\n") + ex.what());
    } catch (...) {
        showError(commandName, "An unexpected error occurred.");
    }
    Credentials::endAction();   // a password given "for this action only" ends with the command
}

#define CMD(fnName, label) \
    static void menu_##fnName() { safeRun(label, fnName); }
CMD(cmdConfigureConnection, "Configure EPM Connection")
CMD(cmdPullCalculations, "Pull Calculations")
CMD(cmdExecuteCalculation, "Execute Deployed Calculation")
CMD(cmdRevealScriptsFolder, "Reveal Scripts Folder")
CMD(cmdDeployActiveTab, "Deploy Active Tab")
CMD(cmdVariables, "Variables")
CMD(cmdValidateActiveScript, "Local Syntax Validation")
CMD(cmdDimensionNavigator, "Dimension Navigator")
CMD(cmdOpenSettings, "Configure")
CMD(cmdAbout, "About")
CMD(cmdDeployActiveTabCmHp, "Deploy Active Tab (CM + Planning)")
CMD(cmdSwitchConnection, "Switch Connection")
CMD(cmdCommentLines, "Comment Calc Script Lines")
CMD(cmdUncommentLines, "Uncomment Calc Script Lines")
CMD(cmdBlockComment, "Block Comment Calc Script")
#undef CMD

static const int kFuncCount = 18;
static FuncItem g_items[kFuncCount];

static void fillItem(int i, const char* name, PFUNCPLUGINCMD fn) {
    memset(&g_items[i], 0, sizeof(FuncItem));
    strncpy(g_items[i]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
    g_items[i]._pFunc = fn;
}

} // namespace csp

using namespace csp;

extern "C" {

NPP_EXPORT void setInfo(struct NppData nppData) {
    g_npp = nppData;
}

NPP_EXPORT const char* getName() { return PluginName; }

NPP_EXPORT struct FuncItem* getFuncsArray(int* nbF) {
    fillItem(0, "Configure EPM Connection", menu_cmdConfigureConnection);
    fillItem(1, "Pull Calculations", menu_cmdPullCalculations);
    fillItem(2, "Execute Deployed Calculation", menu_cmdExecuteCalculation);
    fillItem(3, "Reveal Scripts Folder in Finder", menu_cmdRevealScriptsFolder);
    fillItem(4, "Deploy Active Tab", menu_cmdDeployActiveTab);
    fillItem(5, "Variables", menu_cmdVariables);
    fillItem(6, "Local Syntax Validation", menu_cmdValidateActiveScript);
    fillItem(7, "Dimension Navigator", menu_cmdDimensionNavigator);
    fillItem(8, "-", nullptr);
    fillItem(9, "Configure…", menu_cmdOpenSettings);
    fillItem(10, "-", nullptr);
    fillItem(11, "About CalcStudio…", menu_cmdAbout);
    fillItem(12, "-", nullptr);
    fillItem(13, "Deploy Active Tab (CM + Planning)", menu_cmdDeployActiveTabCmHp);
    fillItem(14, "Switch Connection…", menu_cmdSwitchConnection);
    fillItem(15, "Comment Calc Script Lines", menu_cmdCommentLines);
    fillItem(16, "Uncomment Calc Script Lines", menu_cmdUncommentLines);
    fillItem(17, "Block Comment Calc Script", menu_cmdBlockComment);
    *nbF = kFuncCount;
    return g_items;
}

NPP_EXPORT void beNotified(struct SCNotification* notifyCode) {
    if (!notifyCode) return;
    unsigned int code = notifyCode->nmhdr.code;

    // Scintilla autocomplete plumbing (checks the settings itself).
    if (code == SCN_CHARADDED || code == SCN_AUTOCSELECTION || code == SCN_AUTOCCANCELLED)
        autoCompleteOnNotification(notifyCode);

    switch (code) {
        case NPPN_READY: {
            g_nppReady = true;
            // Settings live under <plugins Config dir>/CalcStudioEPM.
            std::string configDir = pluginsConfigDir();
            if (!configDir.empty())
                cse::ConfigStore::setSettingsDir(cse::pathJoin(configDir, ModuleName));
            std::string home = pluginHomePath();
            if (!home.empty())
                cse::GroovyApi::setResourcePath(
                    cse::pathJoin(home, ModuleName, "resources", "groovy_api.json"));
            installCalcScriptLanguage();
            updateStatusBar();
            break;
        }
        case NPPN_TBMODIFICATION: {
            // Toolbar buttons: the host resolves "<hint>.png" / "<hint>_dark.png"
            // from the plugin folder itself.
            static const std::pair<int, const char*> buttons[] = {
                {0, "gear.png"},      {1, "download.png"}, {3, "workspace.png"}, {5, "variables.png"},
                {7, "hierarchy.png"}, {6, "validate.png"}, {4, "deploy.png"},    {2, "cloudplay.png"},
            };
            for (const auto& b : buttons) {
                int cmdId = g_items[b.first]._cmdID;
                if (cmdId > 0)
                    sendNpp(NPPM_ADDTOOLBARICON_FORDARKMODE, (uintptr_t)cmdId, (intptr_t)b.second);
            }
            break;
        }
        case NPPN_BUFFERACTIVATED:
        case NPPN_LANGCHANGED:
            if (g_nppReady) {
                updateStatusBar();
                navigatorFollowsTab();
            }
            break;
        case NPPN_SHUTDOWN:
            break;
        default:
            break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t message, uintptr_t wParam, intptr_t lParam) {
    (void)message;
    (void)wParam;
    (void)lParam;
    return 1;
}

NPP_EXPORT int isUnicode() { return 1; }

} // extern "C"
