// Port of Epm/RuleSet.cs — RuleSets as .ini files (pull) and the assembled
// RuleSet file for a Calculation Manager-only deploy.
#pragma once

#include "EpmCore.h"

#include <string>
#include <vector>

namespace cse {
namespace RuleSet {

inline const char* IniSuffix  = ".ruleset.ini";
inline const char* FolderName = "RuleSets";

bool isRuleSetIni(const std::string& path);
// …/resource/Planning/{app}/RuleSets/{name}
std::string pulledPath(const std::string& localFolder, const std::string& app, const std::string& name);
// (application, RuleSet name) of …/{Connection}.Scripts/Planning/{app}/RuleSets/{name}.ruleset.ini.
// Throws EpmException when the path doesn't look like one.
std::pair<std::string, std::string> parseIniPath(const std::string& path);

// The <ruleset> element named name in a RuleSet file.
xml::NodePtr definition(const xml::Document& doc, const std::string& name);

// ---- pull: definition → .ini ----
std::string toIni(const xml::Document& doc, const std::string& name);   // throws EpmException

// ---- deploy: .ini → definition ----
// Returns what changed; throws EpmException listing every problem.
std::vector<std::string> applyIni(const xml::NodePtr& rs, const std::string& iniText,
                                  const std::string& fileName);

// ---- deploy: putting the RuleSet together ----
struct Assembled {
    xml::Document doc;
    std::string xmlText;
    std::vector<std::string> changes;
    std::vector<std::string> notes;
    std::vector<std::string> rules;      // "name (plan type)"
    std::vector<std::string> ruleSets;   // itself first
};
Assembled assemble(const std::string& localFolder, const std::string& app,
                   const std::string& name, const std::string& iniFolder);

// What differs between two RuleSet files once ids are replaced by names.
std::vector<std::string> differences(const xml::Document& a, const xml::Document& b);

} // namespace RuleSet
} // namespace cse
