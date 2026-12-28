// Port of Epm/PackageBuilder.cs (+ DeployPlan.cs) — the LCM migration ZIP for
// deploying one rule or RuleSet, and the deployed-version bookkeeping.
#pragma once

#include "EpmCore.h"

#include <optional>
#include <string>

namespace cse {

// ---------------------------------------------------------------- DeployPlan.cs
struct DeployPlan {
    std::string content;                      // editor content (CM script)
    std::string ruleXml;                      // graphical rule / RuleSet: the whole XML; else ""
    DeployMethod requested = DeployMethod::CmOnly;
    std::optional<std::string> planningScript; // templates inlined; nullopt = CM only
    std::vector<std::string> inlinedTemplates;
    std::vector<std::string> planningBlockers;
    bool isRuleSet = false;

    bool includesPlanning() const { return planningScript.has_value(); }
    bool actionNeeded() const { return requested == DeployMethod::CmAndHp && !includesPlanning(); }
    std::string targetsText() const {
        return includesPlanning() ? "Calculation Manager and Planning" : "Calculation Manager only";
    }

    static DeployPlan graphical(const std::string& ruleXml);
    static DeployPlan forRuleSet(const std::string& ruleSetXml);
    static DeployPlan create(const std::string& localFolder, const std::string& content, DeployMethod method);
};

namespace PackageBuilder {

// Builds the deployment ZIP; calcRuleXml receives the rebuilt CALC rule XML.
// Throws EpmException / std::invalid_argument like the C# original.
std::string build(const std::string& application,
                  const std::string& planType,
                  const std::string& cube,
                  const std::string& ruleName,
                  const std::string& calcContent,
                  const std::string& username,
                  const std::string& localFolder,
                  const std::optional<std::string>& planningScript,
                  std::string& calcRuleXml,
                  const Progress& progress = nullptr,
                  const std::optional<std::string>& prebuiltCalcRuleXml = std::nullopt);

// A Calculation Manager-only package holding one assembled RuleSet.
std::string buildRuleSet(const std::string& application, const std::string& ruleSetName,
                         const std::string& ruleSetXml, const std::string& username,
                         const std::string& localFolder);

// The local copy of the rule's CALC XML as EPM Cloud last had it.
std::string getDeployedRulePath(const std::string& localFolder, const std::string& planType,
                                const std::string& cube, const std::string& ruleName);
std::optional<std::string> readDeployedRuleXml(const std::string& localFolder, const std::string& planType,
                                               const std::string& cube, const std::string& ruleName);
void saveDeployedRuleXml(const std::string& localFolder, const std::string& planType,
                         const std::string& cube, const std::string& ruleName, const std::string& xmlText);

// The CALC rule XML a deploy of editedContent would upload.
std::string buildRuleXml(const std::string& localFolder, const std::string& planType,
                         const std::string& cube, const std::string& ruleName,
                         const std::string& editedContent, const Progress& progress = nullptr);

std::string scriptOf(const std::string& ruleXml);
bool hasScript(const std::string& ruleXml);
bool hasUndeployedChanges(const std::string& editorContent, const std::string& deployedRuleXml);

// Legacy raw-XML buffers are unwrapped to their <script> text; else as-is.
std::string resolveScriptText(const std::string& editedContent);

// {planType, cube, ruleName} from a …/.Scripts/Planning/… path; throws EpmException.
struct ScriptPath { std::string planType, cube, ruleName; };
ScriptPath parseScriptPath(const std::string& filePath);

} // namespace PackageBuilder

} // namespace cse
