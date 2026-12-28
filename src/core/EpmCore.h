// Port of the Epm/ core that the pull/deploy round trips rest on:
// EpmException, ReadOnlyScripts, CalculationParser, LocalChanges,
// VariableDictionary(+Builder), EpmMetadata, RtpsHeader, RuleVariableSync,
// TemplateExpander, CubeDensity, RulePrompts. One header, one .mm — each
// section mirrors its C# file (named in the comments).
#pragma once

#include "CseUtil.h"
#include "CseXml.h"
#include "CseJson.h"

#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace cse {

// ---------------------------------------------------------------- EpmException.cs
class EpmException : public std::runtime_error {
public:
    explicit EpmException(const std::string& message, int httpStatus = 0)
        : std::runtime_error(message), httpStatusCode(httpStatus) {}
    int httpStatusCode;
};

// C#'s FormatException as thrown by the .ini parsing/applying helpers; always
// caught and folded into an EpmException problem list by the callers.
class FormatError : public std::runtime_error {
public:
    explicit FormatError(const std::string& message) : std::runtime_error(message) {}
};

// IProgress<string>
using Progress = std::function<void(const std::string&)>;
inline void report(const Progress& p, const std::string& line) { if (p) p(line); }

// ---------------------------------------------------------------- ConnectionConfig.cs (data part)
enum class DeployMethod { CmOnly, CmAndHp };

namespace DeployMethodNames {
std::string longName(DeployMethod m);
std::string shortName(DeployMethod m);
}

struct ConnectionConfig {
    std::string name;
    std::string serviceBaseUrl;
    std::string application;
    std::string username;
    bool savePassword = true;          // password kept in the login Keychain on macOS
    std::string localFolderPath;
    DeployMethod defaultDeployMethod = DeployMethod::CmOnly;
    bool pullDimensionMembers = false;
    bool readOnly = false;
    bool pullIpm = false;
};

// ---------------------------------------------------------------- ReadOnlyScripts.cs
namespace ReadOnlyScripts {
std::string pulledDir(const ConnectionConfig& cfg);
int  apply(const std::string& dir, bool readOnly);
void clearDirectory(const std::string& dir, const std::vector<std::string>& keep = {});
void clearFiles(const std::string& dir, const std::vector<std::string>& keep = {});
int  deleteEmptyFolders(const std::string& dir);
void deleteDirectory(const std::string& dir);
}

// ---------------------------------------------------------------- VariableDictionary.cs
struct VariableSample {
    std::string planType;
    std::string definitionXml;   // <variable …>
    std::string referenceXml;    // <variable_reference …>
};

struct VariableEntry {
    std::string name;
    std::string type;            // member, members, str, …
    std::string dimension;
    std::string promptText;
    int usedBy = 0;
    std::vector<std::string> usedIn;
    std::vector<std::string> planTypes;
    std::vector<VariableSample> samples;

    std::string typeLabel() const;
    static std::string labelFor(const std::string& type);
    const VariableSample* sampleFor(const std::string& planType) const;
};

struct VariableDictionary {
    std::string generatedUtc;    // ISO text, informational
    std::vector<VariableEntry> variables;

    const VariableEntry* find(const std::string& name) const;

    static std::string getPath(const std::string& localFolderPath);
    bool save(const std::string& localFolderPath) const;
    // Loads, or rebuilds from the extracted export; nullopt when there is nothing.
    static std::optional<VariableDictionary> loadOrRebuild(const std::string& localFolderPath);

    // Names of the runtime prompts a script refers to.
    static ISet referencedNames(const std::string& script, bool groovy);
};

class VariableDictionaryBuilder {
public:
    void add(const std::string& artifactFile, const std::string& artifactName);
    void add(const xml::NodePtr& root, const std::string& artifactName);
    int count() const { return (int)_vars.size(); }
    VariableDictionary build() const;
private:
    struct Acc {
        std::string name;
        IMap typeFirstInfoDim, typeFirstInfoPrompt;   // per type
        std::map<std::string, int, ILess> typeCounts;
        ISet usedIn, planTypes;
        std::map<std::string, VariableSample, ILess> samples;   // per plan type
        std::vector<std::string> typeOrder;                     // insertion order of types
    };
    std::map<std::string, Acc, ILess> _vars;
    Acc& accFor(const std::string& name);
};

// ---------------------------------------------------------------- EpmMetadata.cs
struct EpmMetadata {
    struct SubstitutionVariable { std::string name, value, planType; };
    struct UserVariable { std::string name, dimension, definition; };

    struct MemberNode {
        std::string name;
        std::string alias;                 // empty = none
        std::string parent;
        json::JPtr fields;                 // object of extra fields, or null
        std::string id() const;
    };

    struct DimensionInfo {
        std::string name, dimType, density;
        std::vector<std::string> members;
        std::vector<std::string> aliases;
        std::vector<MemberNode> nodes;
        json::JPtr fields;

        bool hasHierarchy() const { return !nodes.empty(); }
        std::vector<const MemberNode*> childrenOf(const std::string& parent) const;
        std::vector<const MemberNode*> positionsOf(const std::string& member) const;
        std::vector<std::string> pathOf(const MemberNode& node) const;
    private:
        mutable std::map<std::string, std::vector<const MemberNode*>, ILess> _children, _positions;
        mutable bool _builtChildren = false, _builtPositions = false;
    };

    struct Variables {
        std::string pulledAt;
        std::vector<SubstitutionVariable> substitutionVariables;
        std::vector<UserVariable> userVariables;
    };

    struct Dimensions {
        std::string pulledAt;
        std::map<std::string, std::vector<std::string>, ILess> cubes;      // cube → dims
        std::map<std::string, std::map<std::string, DimensionInfo, ILess>, ILess> byCube;
        std::map<std::string, DimensionInfo, ILess> byName;                // union, built on load
        const DimensionInfo* get(const std::string& cube, const std::string& dimension) const;
        void buildUnion();
    };

    std::shared_ptr<Variables> vars;
    std::shared_ptr<Dimensions> dims;

    bool hasVariables() const { return vars != nullptr; }
    bool hasDimensions() const { return dims && !dims->byName.empty(); }

    static std::string folder(const std::string& localFolder);
    static void saveVariables(const std::string& localFolder, const Variables& v);
    static void saveDimensions(const std::string& localFolder, const Dimensions& d);
    static std::optional<double> dimensionsPulledAt(const std::string& localFolder);   // unix time
    static EpmMetadata load(const std::string& localFolder);

    std::vector<std::string> dimensionsOfMember(const std::string& name, const std::string& cube = "") const;
    struct MemberHit { const DimensionInfo* dim; const MemberNode* node; };
    std::optional<MemberHit> memberById(const std::string& id) const;
    bool hasCube(const std::string& cube) const;
    bool dimensionExists(const std::string& name) const;
    std::vector<SubstitutionVariable> substitutionVariablesNamed(const std::string& name) const;
    const UserVariable* userVariableNamed(const std::string& name) const;

private:
    mutable std::map<std::string, std::map<std::string, std::vector<std::string>, ILess>, ILess> _memberIndex;
    mutable std::map<std::string, MemberHit, ILess> _byId;
    mutable bool _builtById = false;
};

// ---------------------------------------------------------------- RtpsHeader.cs
namespace RtpsHeader {
std::vector<std::string> names(const std::string& script);
struct PlanAddResult { long start; long end; std::string text; };
std::optional<PlanAddResult> planAdd(const std::string& script, const std::string& name, const std::string& eol);
}

// ---------------------------------------------------------------- RuleVariableSync.cs
namespace RuleVariableSync {
// True when the XML was changed. loadDictionary may be null.
bool apply(const xml::Document& doc,
           const std::string& originalScript,
           const std::string& editedScript,
           const std::string& cube,
           const std::string& ruleName,
           const std::function<std::optional<VariableDictionary>()>& loadDictionary,
           const Progress& log);
}

// ---------------------------------------------------------------- TemplateExpander.cs
struct TemplateIssue {
    std::string templateName;
    int line = 0;        // 1-based; 0 = inside a nested template
    std::string reason;
    std::string toString() const;
};

struct TemplateExpansion {
    std::string script;
    std::vector<std::string> inlined;
    std::vector<TemplateIssue> issues;
    bool canDeployToPlanning() const { return issues.empty(); }
};

namespace TemplateExpander {
TemplateExpansion expand(const std::string& localFolder, const std::string& script);
bool hasTemplateCalls(const std::string& script);
std::string inlineText(const std::string& key, const std::string& templateScript);
}

// ---------------------------------------------------------------- CalculationParser.cs
namespace CalculationParser {
struct ExtractResult { int copied = 0; int skipped = 0; std::string scriptsDir; int variables = 0; };
ExtractResult extractScripts(const std::string& basePath, const std::string& connectionName,
                             const Progress& progress = nullptr);
}

// ---------------------------------------------------------------- LocalChanges.cs
namespace LocalChanges {
struct Change {
    std::string file;       // full path
    std::string relative;   // below the scripts folder
    std::string reason;     // "changed" / "not in the last pull" / "local copy"
};
bool isLocalCopy(const std::string& path);
std::vector<Change> scan(const ConnectionConfig& cfg);
std::vector<Change> localCopies(const ConnectionConfig& cfg);
std::string backup(const ConnectionConfig& cfg, const std::vector<Change>& files);   // throws on failure
std::vector<std::string> restoreAfterPull(const ConnectionConfig& cfg, const std::string& backupDir,
                                          const std::vector<Change>& keepBoth,
                                          const std::vector<Change>& copies);
std::vector<std::string> restoreAfterFailedPull(const ConnectionConfig& cfg, const std::string& backupDir,
                                                const std::vector<Change>& files);
std::string nextLocalName(const std::string& path);
}

// ---------------------------------------------------------------- CubeDensity.cs
namespace CubeDensity {
bool defaultDense(const EpmMetadata::DimensionInfo* d);
bool isAttribute(const EpmMetadata::DimensionInfo* d);
bool isChosen(const std::string& localFolder, const std::string& cube);
bool fromEpm(const EpmMetadata& md, const std::string& cube, const std::string& dimension);
bool isDense(const std::string& localFolder, const EpmMetadata& md,
             const std::string& cube, const std::string& dimension);
void setDense(const std::string& localFolder, const EpmMetadata& md,
              const std::string& cube, const std::string& dimension, bool dense);
std::vector<std::pair<std::string, bool>> fixDimensions(const std::string& localFolder,
                                                        const EpmMetadata& md, const std::string& cube);
}

// ---------------------------------------------------------------- RulePrompts.cs
struct RuntimePrompt {
    std::string name, type, dimension, promptText;
    bool hidden = false;
    std::string defaultValue;
    std::string typeLabel() const { return VariableEntry::labelFor(type); }
};
namespace RulePrompts {
std::vector<RuntimePrompt> fromRuleXml(const std::string& ruleXml, const std::string& ruleName);
}

} // namespace cse
