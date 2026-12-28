// Port of Config/ConfigManager.cs, Credentials.cs, ConnectionTransfer.cs,
// PluginSettings.cs, UiState.cs, PromptValues.cs, PlanningPending.cs and
// SyntaxHelpers.cs. The settings folder is <plugins Config dir>/CalcStudioEPM
// (the plugin sets it at startup from NPPM_GETPLUGINSCONFIGDIR; tests point it
// at a scratch folder).
#pragma once

#include "EpmCore.h"

#include <optional>
#include <string>
#include <vector>

namespace cse {

namespace ConfigStore {

// Must be called before anything below reads or writes a file.
void setSettingsDir(const std::string& dir);
std::string settingsDir();

// ---- connections.json ----
std::vector<ConnectionConfig> getAll();
std::optional<ConnectionConfig> getActive();
void upsertConfig(const ConnectionConfig& cfg, const std::string& replacingFolder = "");
void deleteConfig(const std::string& localFolderPath);
void setActive(const std::string& localFolderPath);
// Why folder can't be a connection folder; "" when it is fine.
std::string folderConflict(const std::string& folder, const std::string& ignoreFolder = "",
                           const std::vector<ConnectionConfig>* connections = nullptr);
bool sameFolder(const std::string& a, const std::string& b);

} // namespace ConfigStore

// ---------------------------------------------------------------- Credentials.cs (Keychain on macOS)
namespace Credentials {
// True when the connection keeps its password in the login Keychain.
bool isSaved(const ConnectionConfig& cfg);
bool isAvailable(const ConnectionConfig& cfg);
// The saved or session password; nullopt when the user must be asked.
std::optional<std::string> getPassword(const ConnectionConfig& cfg);
void savePassword(const ConnectionConfig& cfg, const std::string& password);   // Keychain
void deleteSavedPassword(const ConnectionConfig& cfg);
void useForThisAction(const ConnectionConfig& cfg, const std::string& password);
void endAction();
void rememberForSession(const ConnectionConfig& cfg, const std::string& password);
void forgetSession(const ConnectionConfig& cfg);
}

// ---------------------------------------------------------------- ConnectionTransfer.cs
namespace ConnectionTransfer {
inline const char* FormatName = "CalcStudio.Connections";
inline const int FormatVersion = 1;

struct ExportedConnection {
    ConnectionConfig config;
    std::optional<std::string> encryptedPassword;   // with the export key
};
struct ExportFile {
    int version = FormatVersion;
    std::string exportedAt;
    bool hasProtection = false;
    int iterations = 0;
    std::string saltB64, keyCheckB64;
    std::vector<ExportedConnection> connections;
    bool hasPasswords() const;
};
// Returns how many passwords were exported. key empty = none.
int exportTo(const std::string& path, const std::vector<ConnectionConfig>& connections, const std::string& key);
// Throws EpmException when the file isn't an export.
ExportFile read(const std::string& path);
bool isKeyCorrect(const ExportFile& file, const std::string& key);
// The file's connection for this Mac; the password (when decryptable) goes to the Keychain.
ConnectionConfig toConfig(const ExportFile& file, const ExportedConnection& c, const std::string& key);
}

// ---------------------------------------------------------------- PluginSettings.cs
struct PluginSettings {
    bool installCalcScriptLanguage = true;
    bool handleCalcScriptComments = true;      // own menu items on macOS
    bool autoCompleteCalcScript = true;
    bool autoCompleteGroovy = true;
    bool checkForUpdates = false;              // dropped on macOS (Plugins Admin updates)

    static PluginSettings& current();
    static PluginSettings load();
    static void save(const PluginSettings& settings);
};

// ---------------------------------------------------------------- UiState.cs
struct UiState {
    int localValidationNoticeCount = 0;
    bool localValidationNoticeDismissed = false;
    struct GeneratedFile { std::string hash; int version = 0; };
    std::map<std::string, GeneratedFile> languageFiles;   // lower-case path → record
    std::map<std::string, std::vector<int>> windowSizes;
    IMap passwordKeep;

    static UiState load();
    void save() const;
};

// ---------------------------------------------------------------- PromptValues.cs
namespace PromptValues {
IMap load(const std::string& connectionKey);
void save(const std::string& connectionKey, const IMap& values);
int count();
void clearAll();
}

// ---------------------------------------------------------------- PlanningPending.cs
namespace PlanningPending {
bool isPending(const std::string& connectionKey, const std::string& planType,
               const std::string& cube, const std::string& ruleName);
void set(const std::string& connectionKey, const std::string& planType,
         const std::string& cube, const std::string& ruleName, bool pending);
int count();
void clearAll();
}

} // namespace cse
