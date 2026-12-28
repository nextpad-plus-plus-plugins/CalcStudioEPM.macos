// Port of PathConstants.cs — folder/file-name constants and artifact-name mapping.
#pragma once

#include <string>

namespace cse {

namespace PathConstants {

inline const char* EpmDirName          = ".epm";
inline const char* CalcManagerDirName  = "CalcManager";
inline const char* ScriptsDirName      = "scripts";
inline const char* VariablesFileName   = "variables.json";
inline const char* PlanningDirName     = "Planning";
inline const char* IpmDirName          = "IPM";
inline const char* WorkspaceSentinelName = ".epm_workspace";

// "{name}.Scripts" (invalid characters replaced), or "scripts" for blank names.
std::string getScriptsDirName(const std::string& connectionName);
// {localFolder}/CalcManager/{name}.Scripts
std::string getScriptsRootPath(const std::string& localFolderPath, const std::string& connectionName);

// EPM artifact name ↔ file name: "/" → "%2F" etc. (the same escapes EPM's export uses).
std::string toFileName(const std::string& artifactName);
std::string fromFileName(const std::string& fileName);

// True when relative stays inside root (no rooted/UNC/"."/".." parts).
bool isSafeRelativePath(const std::string& root, const std::string& relative);

} // namespace PathConstants

} // namespace cse
