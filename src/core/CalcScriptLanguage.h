// Port of Config/CalcScriptLanguage.cs — the "Calc Script - Essbase" user
// defined language (light + dark) generated from the catalog.
#pragma once

#include "Validation.h"

#include <string>
#include <vector>

namespace cse {
namespace CalcScriptLanguage {

inline const char* Name = "Calc Script - Essbase";
inline const char* DarkName = "Calc Script - Essbase (dark mode)";
inline const char* Extension = "csc";
inline const int StyleVersion = 2;

struct InstallResult {
    bool installed = false;
    bool updated = false;
    std::vector<std::string> otherLanguagesForCsc;
};

// Writes the light and dark UDL files to {nppSettingsDir}/userDefineLangs when missing.
InstallResult ensureInstalled(const std::string& nppSettingsDir, const Progress& log = nullptr);
struct Files {
    std::string light, dark;
    bool lightExists = false, darkExists = false;
};
Files files(const std::string& nppSettingsDir);
std::vector<std::string> otherLanguagesForCsc(const std::string& nppSettingsDir);
void reinstall(const std::string& nppSettingsDir, const Progress& log = nullptr);
void removeFiles(const std::string& nppSettingsDir, const Progress& log = nullptr);

} // namespace CalcScriptLanguage
} // namespace cse
