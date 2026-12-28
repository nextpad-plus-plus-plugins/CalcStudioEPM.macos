// Port of Epm/Validation/* (Calc Script side) + the shared ValidationIssue and
// the validation configs (Config/CalcScriptCatalog.cs, Config/GroovyValidationConfig.cs).
#pragma once

#include "EpmCore.h"

#include <optional>
#include <string>
#include <vector>

namespace cse {

// ---------------------------------------------------------------- ValidationIssue (GroovyValidator.cs)
struct ValidationIssue {
    std::string ruleId;
    std::string severity;    // "error" / "warning" ("" until Finish assigns one)
    long pos = 0;
    int line = 0;            // 1-based
    int column = 0;          // 1-based
    std::string message;
    bool isError() const { return severity == "error"; }
};

// ---------------------------------------------------------------- CalcScriptCatalog.cs
struct CalcFunction {
    std::string name;        // with the @
    int minArgs = 0;
    int maxArgs = 0;         // -1 = any number
    std::string syntax;
    std::string source;
};
struct CalcBlock {
    std::string open, close;
    std::vector<std::string> middle;
    bool requiresMemberBlock = false;
};
struct CalcScriptCatalog {
    IMap rules;              // rule id → severity
    std::vector<CalcFunction> functions;
    std::vector<std::string> constants;
    std::vector<CalcBlock> blocks;
    std::vector<std::string> commands;
    std::vector<std::string> setOptions;

    std::string severityOf(const std::string& ruleId) const;
    static CalcScriptCatalog defaults();
    static std::string filePath();
    static CalcScriptCatalog load();
    static void save(const CalcScriptCatalog& cfg);
};

// The built-in Essbase + Calc Manager + Planning function tables (CalcScriptCatalogData.mm).
std::vector<CalcFunction> essbaseFunctions();
std::vector<CalcFunction> calcManagerFunctions();

// ---------------------------------------------------------------- GroovyValidationConfig.cs
struct RestrictedPattern {
    std::string pattern;
    std::string message;
    std::string severity = "warning";
};
struct GroovyValidationConfig {
    IMap rules;
    std::vector<std::string> knownGlobals;
    std::vector<std::string> knownFunctions;
    std::vector<RestrictedPattern> restricted;
    std::vector<std::string> knownApiMembers;
    int restrictedDefaultsVersion = 0;
    static const int CurrentRestrictedDefaultsVersion = 2;

    std::string severityOf(const std::string& ruleId) const;
    static GroovyValidationConfig defaults();
    static std::string filePath();
    static GroovyValidationConfig load();
    static void save(const GroovyValidationConfig& cfg);
};

// ---------------------------------------------------------------- ValidationContext.cs
struct ValidationContext {
    std::string localFolder;
    std::string cube;
    EpmMetadata metadata;
    static ValidationContext forFolder(const std::string& localFolder, const std::string& cube);
};

// ---------------------------------------------------------------- CalcScriptValidator.cs
namespace CalcScriptValidator {
std::vector<ValidationIssue> validate(const std::string& script, const CalcScriptCatalog& catalog,
                                      const VariableDictionary* dictionary = nullptr,
                                      bool isTemplate = false,
                                      const ValidationContext* context = nullptr);
}

// Member/statement word sets shared with the plugin's autocomplete (CalcScriptChecks.cs).
namespace CalcScriptChecks {
bool isMemberFunction(const std::string& nameNoAt);
bool isNonMemberStatement(const std::string& word);
// Null when fine, else what is wrong (SubVarProblem).
std::optional<std::string> subVarProblem(const EpmMetadata& md, const std::string& name, const std::string& cube);
}

// ---------------------------------------------------------------- GroovyValidator.cs (GroovySupport.mm)
namespace GroovyValidator {
std::vector<ValidationIssue> validate(const std::string& script, const GroovyValidationConfig& cfg,
                                      const VariableDictionary* dictionary = nullptr,
                                      const ValidationContext* context = nullptr);
}

} // namespace cse
