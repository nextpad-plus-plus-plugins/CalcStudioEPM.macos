// Shared glue between the plugin translation units (the port of Main.cs's
// statics plus the host handles).
#pragma once

#import <Cocoa/Cocoa.h>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#include "ConfigStore.h"
#include "EpmCore.h"
#include "Validation.h"

#include <optional>
#include <string>

namespace csp {   // CalcStudio plugin layer

inline const char* PluginName = "CalcStudio for Oracle EPM";
inline const char* ModuleName = "CalcStudioEPM";

// Host handles (set in setInfo).
extern NppData g_npp;
extern bool g_nppReady;

intptr_t sendNpp(uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0);
intptr_t sendSci(NppHandle sci, uint32_t msg, uintptr_t wParam = 0, intptr_t lParam = 0);
NppHandle currentScintilla();

// Common host queries.
std::string nppString(uint32_t msg, size_t cap = 4096);              // NPPM_GET… (size_t, char*)
std::string activeFilePath();                                        // "" when none
std::string editorText(NppHandle sci);
std::string pluginsConfigDir();
std::string nppSettingsDir();
std::string pluginHomePath();

// Main.cs helpers.
std::optional<cse::ConnectionConfig> connectionOfActiveTab();
std::optional<cse::ConnectionConfig> connectionForTab();             // + message when none
std::optional<cse::ConnectionConfig> tryLoadConfig();                // active, + message when none
std::string displayName(const cse::ConnectionConfig& c);
void updateStatusBar();

// Alerts (run on the main thread).
void showInfo(const std::string& title, const std::string& message);
void showError(const std::string& title, const std::string& message);
bool askYesNo(const std::string& title, const std::string& message,
              const std::string& yes = "Yes", const std::string& no = "Cancel",
              bool defaultIsNo = false);
// Returns the index of the pressed button, or -1 for Cancel/escape.
int askChoice(const std::string& title, const std::string& message,
              const std::vector<std::string>& buttons);

// Forms.mm entry points (each runs modally on the main thread).
void showConnectionsDialog();                                        // ConfigForm
void showSettingsDialog();                                           // SettingsForm
void showAboutDialog();
struct PullOptions {
    bool accepted = false;
    bool updateCalculations = true;
    bool updateMetadata = true;
    bool updateIpm = false;
    bool clearLocalCopies = false;
};
PullOptions showPullOptionsDialog(const std::string& connectionLabel, bool withDimensions,
                                  std::optional<double> dimensionsPulledAt, int localCopies, bool withIpm);
struct LocalChangesDecision {
    bool accepted = false;
    std::vector<cse::LocalChanges::Change> keepBoth;
};
LocalChangesDecision showLocalChangesDialog(const std::string& connectionLabel,
                                            const std::vector<cse::LocalChanges::Change>& changes);
// Validation list. gate = the pre-deploy version with "Deploy anyway".
struct ValidationDecision {
    bool proceed = false;                        // gate: deploy anyway
    std::optional<cse::ValidationIssue> jumpTo;
    bool editRulesRequested = false;
};
ValidationDecision showValidationDialog(bool gate, const std::string& fileName,
                                        const std::vector<cse::ValidationIssue>& issues);
// Runtime prompts; returns nullopt on cancel.
std::optional<cse::IMap> showRtpDialog(const std::vector<cse::RuntimePrompt>& prompts,
                                       const std::string& ruleName, const cse::IMap& lastValues);
// Variables browser; returns the insert text ("" = cancelled).
std::string showVariablesDialog(const cse::ConnectionConfig& cfg, const cse::VariableDictionary& dict,
                                bool groovy, bool calc, const std::string& fileName,
                                std::string* variableNameOut);
// Auto Predict run options.
struct AutoPredictRun {
    bool accepted = false;
    bool forceRun = false;
    std::string paginatedDimension;
};
AutoPredictRun showAutoPredictRunDialog(const std::string& jobName,
                                        const std::vector<std::string>& dimensions,
                                        const std::string& lastForce, const std::string& lastDim);
// Password prompt: ensures a password is available for cfg (asks when needed).
// False = the user cancelled.
bool ensurePassword(const cse::ConnectionConfig& cfg);
// Dimension Navigator (modeless panel).
void openDimensionNavigator(const cse::ConnectionConfig& cfg);
void navigatorFollowsTab();

// ProgressWindow.mm: runs work on a background queue under a modal progress
// sheet with a live log; returns true when the work function finished without
// throwing. The work's progress callback may be called from any thread.
using WorkFn = std::function<void(const cse::Progress& log, const cse::Progress& status,
                                  const std::function<bool()>& cancelled)>;
bool runWithProgress(const std::string& title, const WorkFn& work, std::string* errorOut = nullptr);

// PluginCommands.mm — the FuncItem callbacks.
void cmdConfigureConnection();
void cmdPullCalculations();
void cmdExecuteCalculation();
void cmdRevealScriptsFolder();
void cmdDeployActiveTab();
void cmdDeployActiveTabCmHp();
void cmdVariables();
void cmdValidateActiveScript();
void cmdDimensionNavigator();
void cmdOpenSettings();
void cmdAbout();
void cmdSwitchConnection();
void cmdCommentLines();
void cmdUncommentLines();
void cmdBlockComment();

// AutoComplete.mm
void autoCompleteOnNotification(SCNotification* scn);

// Plugin.mm utilities shared with commands.
void openInNpp(const std::string& path);
void logLine(const std::string& line);   // plugin log file

} // namespace csp
