// Port of Epm/GraphicalRule.cs — a graphical Calculation Manager rule as a
// folder of step files (pull), and that folder applied back onto the rule XML
// (deploy). Includes FormulaModel and the shared .ini parser.
#pragma once

#include "EpmCore.h"

#include <functional>
#include <map>
#include <optional>
#include <string>
#include <vector>

namespace cse {
namespace GraphicalRule {

inline const char* ManifestName   = ".flow.json";
inline const char* RuleIniName    = "00 - Rule.ini";
inline const char* TemplateIniName = "00 - Template.ini";

// ---- detection ----
xml::NodePtr ruleElement(const xml::Document& doc);
bool isGraphical(const xml::Document& doc);
xml::NodePtr templateElement(const xml::Document& doc, const std::string& name);
bool isGraphicalTemplate(const xml::Document& doc, const std::string& name);
// The graphical rule folder holding path, or "" when the file isn't in one.
std::string ruleFolderOf(const std::string& path);
bool isTemplateFolder(const std::string& folder);
// Files that stay read only even when the connection isn't (templates, locked formula steps).
std::function<bool(const std::string&)> alwaysReadOnly();

// ---- pull: XML → folder ----
int extract(const xml::Document& doc, const std::string& ruleName, const std::string& folder,
            const Progress& log, const std::vector<std::string>* cubeDimensions = nullptr);
int extractTemplate(const xml::Document& doc, const std::string& name, const std::string& folder,
                    const Progress& log, const std::vector<std::string>* cubeDimensions = nullptr);

// ---- deploy: folder → XML ----
struct Applied {
    xml::Document doc;
    std::vector<std::string> changes;
    std::vector<std::string> ignored;
    std::string textBefore, textAfter;
};
// Throws EpmException listing every problem found.
Applied apply(const std::string& ruleXml, const std::string& folder);

// The step files to validate (script and formula steps), in name order.
std::vector<std::string> stepFiles(const std::string& folder);

// ---- shared .ini parser ([Section] → ordered "Key = value" rows) ----
// Throws EpmException("line N: …") on malformed input (the C# FormatException).
using IniSections = std::vector<std::pair<std::string, std::vector<std::pair<std::string, std::string>>>>;
IniSections parseIni(const std::string& text);
// Lookup helper (sections are unique — parseIni rejects duplicates).
const std::vector<std::pair<std::string, std::string>>* iniSection(const IniSections& ini, const std::string& name);

} // namespace GraphicalRule
} // namespace cse
