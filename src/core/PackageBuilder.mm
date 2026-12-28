// Port of Epm/PackageBuilder.cs + DeployPlan.cs. Section order follows the C# files.
#include "PackageBuilder.h"
#include "CseZip.h"
#include "GraphicalRule.h"
#include "PathConstants.h"
#include "RuleSet.h"

namespace cse {

using xml::Node;
using xml::NodePtr;
using xml::Document;

// ---------------------------------------------------------------- DeployPlan.cs

DeployPlan DeployPlan::graphical(const std::string& ruleXml) {
    DeployPlan p;
    p.content = "(graphical rule)";
    p.ruleXml = ruleXml;
    p.requested = DeployMethod::CmOnly;
    return p;
}
DeployPlan DeployPlan::forRuleSet(const std::string& ruleSetXml) {
    DeployPlan p;
    p.content = "(RuleSet)";
    p.ruleXml = ruleSetXml;
    p.requested = DeployMethod::CmOnly;
    p.isRuleSet = true;
    return p;
}
DeployPlan DeployPlan::create(const std::string& localFolder, const std::string& content, DeployMethod method) {
    DeployPlan plan;
    plan.content = content;
    plan.requested = method;
    if (method != DeployMethod::CmAndHp) return plan;

    TemplateExpansion exp = TemplateExpander::expand(localFolder, PackageBuilder::resolveScriptText(content));
    if (exp.canDeployToPlanning()) {
        plan.planningScript = exp.script;
        plan.inlinedTemplates = exp.inlined;
    } else {
        // One line per template and reason, with the lines it is called from.
        std::vector<std::pair<std::pair<std::string, std::string>, std::vector<int>>> groups;
        for (const TemplateIssue& i : exp.issues) {
            bool found = false;
            for (auto& g : groups)
                if (g.first.first == i.templateName && g.first.second == i.reason) {
                    if (i.line > 0) {
                        bool dup = false;
                        for (int l : g.second)
                            if (l == i.line) dup = true;
                        if (!dup) g.second.push_back(i.line);
                    }
                    found = true;
                    break;
                }
            if (!found) {
                std::vector<int> lines;
                if (i.line > 0) lines.push_back(i.line);
                groups.push_back({{i.templateName, i.reason}, lines});
            }
        }
        for (const auto& g : groups) {
            std::string where;
            if (!g.second.empty()) {
                std::vector<std::string> nums;
                for (int l : g.second) nums.push_back(std::to_string(l));
                where = (g.second.size() == 1 ? " (line " : " (lines ") + join(nums, ", ") + ")";
            }
            plan.planningBlockers.push_back("'" + g.first.first + "'" + where + " — " + g.first.second);
        }
    }
    return plan;
}

namespace PackageBuilder {

// ---------------------------------------------------------------- escaping

static std::string xmlAttr(const std::string& v) {
    return replaceAll(replaceAll(replaceAll(replaceAll(v, "&", "&amp;"), "<", "&lt;"), ">", "&gt;"), "\"", "&quot;");
}
static std::string xmlVal(const std::string& v) {
    return replaceAll(replaceAll(replaceAll(v, "&", "&amp;"), "<", "&lt;"), ">", "&gt;");
}

// ---------------------------------------------------------------- deployed version

std::string getDeployedRulePath(const std::string& localFolder, const std::string& planType,
                                const std::string& cube, const std::string& ruleName) {
    return pathJoin(pathJoin(localFolder, PathConstants::CalcManagerDirName, "CALC-Calculation Manager", "resource"),
                    pathJoin(PathConstants::PlanningDirName, planType, cube, "Rules"),
                    PathConstants::toFileName(ruleName));
}
std::optional<std::string> readDeployedRuleXml(const std::string& localFolder, const std::string& planType,
                                               const std::string& cube, const std::string& ruleName) {
    if (trim(localFolder).empty()) return std::nullopt;
    return readFile(getDeployedRulePath(localFolder, planType, cube, ruleName));
}
void saveDeployedRuleXml(const std::string& localFolder, const std::string& planType,
                         const std::string& cube, const std::string& ruleName, const std::string& xmlText) {
    writeFile(getDeployedRulePath(localFolder, planType, cube, ruleName), xmlText);
}

// ---------------------------------------------------------------- script helpers

static NodePtr findScriptElement(const Document& doc) {
    if (!doc.root) return nullptr;
    if (ieq(doc.root->name, "script")) return doc.root;
    return doc.root->firstDescendantNoCase("script");
}

std::string resolveScriptText(const std::string& editedContent) {
    std::string trimmed = trimStart(editedContent);
    if (!trimmed.empty() && trimmed[0] == '<') {
        Document doc = Document::parse(editedContent);
        if (doc.root)
            if (NodePtr scriptEl = findScriptElement(doc))
                return scriptEl->value();
    }
    return editedContent;
}

std::string scriptOf(const std::string& ruleXml) {
    Document doc = Document::parse(ruleXml);
    NodePtr s = findScriptElement(doc);
    return s ? s->value() : "";
}
bool hasScript(const std::string& ruleXml) {
    Document doc = Document::parse(ruleXml);
    return findScriptElement(doc) != nullptr;
}
bool hasUndeployedChanges(const std::string& editorContent, const std::string& deployedRuleXml) {
    return normEol(resolveScriptText(editorContent)) != normEol(scriptOf(deployedRuleXml));
}

// ---------------------------------------------------------------- path parsing

ScriptPath parseScriptPath(const std::string& filePath) {
    if (trim(filePath).empty())
        throw EpmException("No file is open. Please open a .csc or .js rule file first.");

    std::string norm = replaceAll(filePath, "\\", "/");
    static const std::string marker = ".Scripts/Planning/";
    size_t idx = std::string::npos;
    // Case-insensitive find.
    std::string lowered = lower(norm), lmarker = lower(marker);
    idx = lowered.find(lmarker);
    if (idx == std::string::npos)
        throw EpmException(
            "The active file does not appear to be inside a connection scripts folder.\n\n"
            "Expected a path like:\n"
            "  …/{Connection}.Scripts/Planning/{planType}/{cube}/Rules/{ruleName}.csc\n"
            "  …/{Connection}.Scripts/Planning/{planType}/{cube}/Rules/{ruleName}.js\n\n"
            "Actual path: " + filePath + "\n\n"
            "Run 'Pull Calculations' first to download the scripts, then open one of those files.");

    std::string relative = norm.substr(idx + marker.size());
    std::vector<std::string> parts = split(relative, '/');
    if (parts.size() < 4 || !ieq(parts[2], "Rules"))
        throw EpmException(
            "Unexpected path structure under scripts/Planning.\n"
            "Expected …/Planning/{planType}/{cube}/Rules/{ruleName}.csc\n\n"
            "Actual path: " + filePath);

    ScriptPath out;
    out.planType = parts[0];
    out.cube = parts[1];
    out.ruleName = parts.size() >= 5 && !GraphicalRule::ruleFolderOf(filePath).empty()
        ? PathConstants::fromFileName(parts[3])
        : PathConstants::fromFileName(fileStem(parts[3]));
    if (trim(out.ruleName).empty())
        throw EpmException("Could not determine rule name from file path: " + filePath);
    return out;
}

// ---------------------------------------------------------------- file readers

static std::string readExportedVersion(const std::string& localFolder) {
    static const char* defaultVersion = "26.05.66";
    if (trim(localFolder).empty()) return defaultVersion;
    std::string importXml = pathJoin(localFolder, PathConstants::CalcManagerDirName, "Import.xml");
    auto text = readFile(importXml);
    if (!text) return defaultVersion;
    Document doc = Document::parse(*text);
    if (!doc.root) return defaultVersion;
    NodePtr ver = doc.root->element("ExportedVersion");
    std::string v = ver ? trim(ver->value()) : "";
    return v.empty() ? defaultVersion : v;
}

static std::string readOrBuildHpSourceInfo(const std::string& localFolder, const std::string& application,
                                           const std::string& hpFolder) {
    if (!trim(localFolder).empty()) {
        std::string path = pathJoin(localFolder, PathConstants::CalcManagerDirName, hpFolder,
                                    pathJoin("info", "sourceInfo.xml"));
        if (auto text = readFile(path)) return *text;
    }
    return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<sourceInfo>\n"
        "   <Application>" + xmlAttr(application) + "</Application>\n"
        "   <Product>HP</Product>\n"
        "   <ProductVersion>11.1.2.3</ProductVersion>\n"
        "   <Project>Default Application Group</Project>\n"
        "   <usesFriendlyNames>false</usesFriendlyNames>\n"
        "   <metadataFileSupported>false</metadataFileSupported>\n"
        "   <groupingSupported>true</groupingSupported>\n"
        "   <LCMVersion>11.1.2</LCMVersion>\n"
        "</sourceInfo>";
}

static std::string readOrBuildCalcSourceInfo(const std::string& localFolder, const std::string& calcFolder) {
    if (!trim(localFolder).empty()) {
        std::string path = pathJoin(localFolder, PathConstants::CalcManagerDirName, calcFolder,
                                    pathJoin("info", "sourceInfo.xml"));
        if (auto text = readFile(path)) return *text;
    }
    return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<sourceInfo>\n"
        "   <Application>CalcApp</Application>\n"
        "   <Product>CALC</Product>\n"
        "   <ProductVersion>11.1.2.3</ProductVersion>\n"
        "   <Project>Foundation</Project>\n"
        "   <usesFriendlyNames>false</usesFriendlyNames>\n"
        "   <metadataFileSupported>false</metadataFileSupported>\n"
        "   <groupingSupported>true</groupingSupported>\n"
        "   <LCMVersion>11.1.2</LCMVersion>\n"
        "</sourceInfo>";
}

// ---------------------------------------------------------------- XML manipulation

static std::string updateHpScriptContent(const std::string& hpXml, const std::string& newScript) {
    Document doc = Document::parse(hpXml);
    if (!doc.root) throw EpmException("The pulled HP rule XML could not be read.");
    NodePtr scriptEl;
    {
        auto all = doc.root->descendants("script");
        if (ieq(doc.root->name, "script")) scriptEl = doc.root;
        else if (!all.empty()) scriptEl = all[0];
    }
    if (scriptEl) {
        scriptEl->removeNodes();
        scriptEl->add(Node::cdata(lfOnly(newScript)));
    }
    return xml::rulewriter::hp(doc);
}

static std::string updateCalcScriptContent(const Document& doc, const std::string& newScript) {
    NodePtr scriptEl = findScriptElement(doc);
    if (scriptEl) {
        bool wasCData = scriptEl->hasCData();
        std::string text = lfOnly(newScript);
        scriptEl->removeNodes();
        scriptEl->add(wasCData ? Node::cdata(text) : Node::textNode(text));
    }
    return xml::rulewriter::calc(doc);
}

static std::string readOrBuildCalcRuleXml(const std::string& localFolder, const std::string& calcFolder,
                                          const std::string& planType, const std::string& cube,
                                          const std::string& ruleName, const std::string& scriptText,
                                          const Progress& progress, bool& promptsChanged) {
    std::string calcPath = trim(localFolder).empty() ? "" :
        pathJoin(pathJoin(localFolder, PathConstants::CalcManagerDirName, calcFolder, "resource"),
                 pathJoin(PathConstants::PlanningDirName, planType, cube, "Rules"),
                 PathConstants::toFileName(ruleName));

    if (calcPath.empty() || !fileExists(calcPath))
        throw EpmException(
            "Could not find the original pulled artifact for this rule:\n" +
            (calcPath.empty() ? std::string("(no local folder configured for this connection)") : calcPath) +
            "\n\nRun 'Pull Calculations' again so the plugin has the original CALC "
            "metadata to merge your edited script back into.");

    std::string calcOriginal = readFileOr(calcPath, "");
    xml::ParseError perr;
    Document doc = Document::parse(calcOriginal, &perr);
    if (!doc.root) throw EpmException("The pulled rule XML could not be read: " + perr.message);

    NodePtr scriptEl = findScriptElement(doc);
    std::string originalScript = scriptEl ? scriptEl->value() : "";
    promptsChanged = RuleVariableSync::apply(
        doc, originalScript, scriptText, cube, ruleName,
        [&]() { return VariableDictionary::loadOrRebuild(localFolder); }, progress);

    return updateCalcScriptContent(doc, scriptText);
}

static std::string convertCalcToHpXml(const std::string& calcRuleContent, const std::string& scriptText) {
    xml::ParseError perr;
    Document doc = Document::parse(calcRuleContent, &perr);
    if (!doc.root)
        throw EpmException("Could not convert the rebuilt CALC XML to HP format.\n\n" + perr.message);

    for (const NodePtr& d : doc.root->descendants("deployobjects")) d->remove();
    if (ieq(doc.root->name, "deployobjects")) { /* cannot happen for rule files */ }
    doc.root->removeAttributes();

    // Renumber variable ids 1..n in document order.
    IMap newIds;
    int next = 1;
    if (NodePtr vars = doc.root->element("variables"))
        for (const NodePtr& v : vars->elements("variable")) {
            std::string oldId = v->attrOr("id");
            std::string newId = std::to_string(next++);
            if (!oldId.empty() && !newIds.count(oldId)) newIds[oldId] = newId;
            v->setAttr("id", newId);
        }
    for (const NodePtr& r : doc.root->descendants("variable_reference")) {
        std::string oldId = r->attrOr("id");
        auto it = newIds.find(oldId);
        if (!oldId.empty() && it != newIds.end()) r->setAttr("id", it->second);
    }

    NodePtr scriptEl;
    {
        auto all = doc.root->descendants("script");
        if (!all.empty()) scriptEl = all[0];
    }
    if (scriptEl) {
        scriptEl->removeNodes();
        scriptEl->add(Node::cdata(lfOnly(scriptText)));
    }
    return xml::rulewriter::hp(doc);
}

static std::string readOrBuildHpRuleXml(const std::string& localFolder, const std::string& hpFolder,
                                        const std::string& cube, const std::string& ruleName,
                                        const std::string& scriptText, const std::string& calcRuleContent,
                                        bool preferCalc) {
    if (!preferCalc && !trim(localFolder).empty()) {
        std::string hpPath = pathJoin(pathJoin(localFolder, PathConstants::CalcManagerDirName, hpFolder, "resource"),
                                      pathJoin("Cube", cube, "Calculation Manager Rules"),
                                      PathConstants::toFileName(ruleName) + ".xml");
        if (auto text = readFile(hpPath)) {
            try {
                return updateHpScriptContent(*text, scriptText);
            } catch (...) { /* fall through to convert from CALC */ }
        }
    }
    return convertCalcToHpXml(calcRuleContent, scriptText);
}

// ---------------------------------------------------------------- manifest builders

static std::string buildExportXml(const std::string& application, const std::string& planType,
                                  const std::string& cube, const std::string& ruleName,
                                  const std::optional<std::string>& hpFolder) {
    std::string hpTask = !hpFolder ? "" :
        "\n   <Task>\n"
        "      <Source type=\"Application\" product=\"HP\" project=\"Default Application Group\" application=\"" + xmlAttr(application) + "\"/>\n"
        "      <Target type=\"FileSystem\" filePath=\"/" + xmlAttr(*hpFolder) + "\"/>\n"
        "      <Artifact recursive=\"false\" parentPath=\"/Cube/" + xmlAttr(cube) + "/Calculation Manager Rules\" pattern=\"" + xmlAttr(ruleName) + "\"/>\n"
        "   </Task>";
    return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Package>\n"
        "   <LOCALE>en_GB</LOCALE>\n"
        "   <User name=\"\" password=\"\"/>" + hpTask + "\n"
        "   <Task>\n"
        "      <Source type=\"Application\" product=\"CALC\" project=\"Foundation\" application=\"Calculation Manager\"/>\n"
        "      <Target type=\"FileSystem\" filePath=\"/CALC-Calculation Manager\"/>\n"
        "      <Artifact recursive=\"false\" parentPath=\"/Planning/" + xmlAttr(planType) + "/" + xmlAttr(cube) + "/Rules\" pattern=\"" + xmlAttr(ruleName) + "\"/>\n"
        "   </Task>\n"
        "</Package>";
}

static std::string buildRootImportXml(const std::string& application, const std::string& planType,
                                      const std::string& cube, const std::string& ruleName,
                                      const std::optional<std::string>& hpFolder, const std::string& username,
                                      const std::string& exportedVersion, const std::string& exportedDate,
                                      const std::string& exportedTime) {
    std::string hpTask = !hpFolder ? "" :
        "\n   <Task>\n"
        "      <Source type=\"FileSystem\" filePath=\"/" + xmlAttr(*hpFolder) + "\"/>\n"
        "      <Target type=\"Application\" product=\"HP\" project=\"Default Application Group\" application=\"" + xmlAttr(application) + "\"/>\n"
        "      <Artifact recursive=\"false\" parentPath=\"/Cube/" + xmlAttr(cube) + "/Calculation Manager Rules\" pattern=\"" + xmlAttr(ruleName) + "\"/>\n"
        "   </Task>";
    return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Package>\n"
        "   <LOCALE>en_GB</LOCALE>\n"
        "   <User name=\"\" password=\"\"/>\n"
        "   <ExportedVersion>" + xmlVal(exportedVersion) + "</ExportedVersion>\n"
        "   <ExportedDateUTC>" + xmlVal(exportedDate) + "</ExportedDateUTC>\n"
        "   <ExportedTimeUTC>" + xmlVal(exportedTime) + "</ExportedTimeUTC>\n"
        "   <ExportedBy>" + xmlVal(username) + "</ExportedBy>\n"
        "   <IDMDomain></IDMDomain>\n"
        "   <ServiceInstance></ServiceInstance>" + hpTask + "\n"
        "   <Task>\n"
        "      <Source type=\"FileSystem\" filePath=\"/CALC-Calculation Manager\"/>\n"
        "      <Target type=\"Application\" product=\"CALC\" project=\"Foundation\" application=\"Calculation Manager\"/>\n"
        "      <Artifact recursive=\"false\" parentPath=\"/Planning/" + xmlAttr(planType) + "/" + xmlAttr(cube) + "/Rules\" pattern=\"" + xmlAttr(ruleName) + "\"/>\n"
        "   </Task>\n"
        "</Package>";
}

static std::string buildScopedImportXml(const std::string& product, const std::string& project,
                                        const std::string& targetApp, const std::string& parentPath,
                                        const std::string& ruleName, const std::string& username,
                                        const std::string& exportedVersion, const std::string& exportedDate,
                                        const std::string& exportedTime) {
    return
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Package>\n"
        "   <LOCALE>en_GB</LOCALE>\n"
        "   <User name=\"\" password=\"\"/>\n"
        "   <ExportedVersion>" + xmlVal(exportedVersion) + "</ExportedVersion>\n"
        "   <ExportedDateUTC>" + xmlVal(exportedDate) + "</ExportedDateUTC>\n"
        "   <ExportedTimeUTC>" + xmlVal(exportedTime) + "</ExportedTimeUTC>\n"
        "   <ExportedBy>" + xmlVal(username) + "</ExportedBy>\n"
        "   <IDMDomain></IDMDomain>\n"
        "   <ServiceInstance></ServiceInstance>\n"
        "   <Task>\n"
        "      <Source type=\"FileSystem\" filePath=\"/\"/>\n"
        "      <Target type=\"Application\" product=\"" + xmlAttr(product) + "\" project=\"" + xmlAttr(project) + "\" application=\"" + xmlAttr(targetApp) + "\"/>\n"
        "      <Artifact recursive=\"false\" parentPath=\"" + xmlAttr(parentPath) + "\" pattern=\"" + xmlAttr(ruleName) + "\"/>\n"
        "   </Task>\n"
        "</Package>";
}

static std::string buildHpListingXml(const std::string& cube, const std::string& ruleName, long long timestamp) {
    std::string ts = std::to_string(timestamp);
    std::string cubePath = "/Cube/" + xmlAttr(cube) + "/Calculation Manager Rules";
    return
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<artifactListing>"
        "<resource name=\"" + xmlAttr(ruleName) + "\" id=\"" + xmlAttr(ruleName) + "\" type=\"Rule\" cloneOnly=\"false\" size=\"\" "
        "path=\"" + cubePath + "\" "
        "pathAlias=\"" + cubePath + "\" "
        "modifiedBy=\"\" lastUpdated=\"" + ts + "\" description=\"\" />"
        "<folder name=\"Cube\" type=\"Folder\" size=\"\" id=\"\" path=\"/Cube\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "<folder name=\"" + xmlAttr(cube) + "\" type=\"Folder\" size=\"\" id=\"\" path=\"/Cube/" + xmlAttr(cube) + "\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "<folder name=\"Calculation Manager Rules\" type=\"Folder\" size=\"\" id=\"\" "
        "path=\"" + cubePath + "\" "
        "pathAlias=\"" + cubePath + "\" "
        "modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "</artifactListing>";
}

static std::string buildCalcListingXml(const std::string& planType, const std::string& cube,
                                       const std::string& ruleName, long long timestamp) {
    std::string ts = std::to_string(timestamp);
    std::string rulesPath = "/Planning/" + xmlAttr(planType) + "/" + xmlAttr(cube) + "/Rules";
    return
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        "<artifactListing>"
        "<resource name=\"" + xmlAttr(ruleName) + "\" id=\"" + xmlAttr(ruleName) + "\" type=\"Rule\" cloneOnly=\"false\" size=\"\" "
        "path=\"" + rulesPath + "\" "
        "pathAlias=\"" + rulesPath + "\" "
        "modifiedBy=\"\" lastUpdated=\"" + ts + "\" description=\"\" />"
        "<folder name=\"Planning\" type=\"Folder\" size=\"\" id=\"\" path=\"/Planning\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "<folder name=\"" + xmlAttr(planType) + "\" type=\"Folder\" size=\"\" id=\"\" path=\"/Planning/" + xmlAttr(planType) + "\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "<folder name=\"" + xmlAttr(cube) + "\" type=\"Folder\" size=\"\" id=\"\" "
        "path=\"/Planning/" + xmlAttr(planType) + "/" + xmlAttr(cube) + "\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "<folder name=\"Rules\" type=\"Folder\" size=\"\" id=\"\" "
        "path=\"" + rulesPath + "\" "
        "pathAlias=\"" + rulesPath + "\" "
        "modifiedBy=\"\" lastUpdated=\"\" description=\"\" />"
        "</artifactListing>";
}

// ---------------------------------------------------------------- public entry points

std::string build(const std::string& application, const std::string& planType, const std::string& cube,
                  const std::string& ruleName, const std::string& calcContent, const std::string& username,
                  const std::string& localFolder, const std::optional<std::string>& planningScript,
                  std::string& calcRuleXml, const Progress& progress,
                  const std::optional<std::string>& prebuiltCalcRuleXml) {
    if (trim(application).empty()) throw EpmException("application must not be empty");
    if (trim(planType).empty())    throw EpmException("planType must not be empty");
    if (trim(cube).empty())        throw EpmException("cube must not be empty");
    if (trim(ruleName).empty())    throw EpmException("ruleName must not be empty");
    if (trim(calcContent).empty() && !prebuiltCalcRuleXml) throw EpmException("calcContent must not be empty");

    std::string hpFolder = "HP-" + application;
    std::string calcFolder = "CALC-Calculation Manager";

    std::string now = utcNowFormat("%Y%m%d");
    std::string timeOfDay = utcNowFormat("%H:%M");
    std::string exportedVersion = readExportedVersion(localFolder);
    bool includeHp = planningScript.has_value();
    std::string hpSourceInfo = includeHp ? readOrBuildHpSourceInfo(localFolder, application, hpFolder) : "";
    std::string calcSourceInfo = readOrBuildCalcSourceInfo(localFolder, calcFolder);

    bool promptsChanged = false;
    std::string calcRuleContent = prebuiltCalcRuleXml
        ? *prebuiltCalcRuleXml
        : readOrBuildCalcRuleXml(localFolder, calcFolder, planType, cube, ruleName,
                                 resolveScriptText(calcContent), progress, promptsChanged);
    std::string hpRuleContent = includeHp
        ? readOrBuildHpRuleXml(localFolder, hpFolder, cube, ruleName, lfOnly(*planningScript),
                               calcRuleContent, promptsChanged)
        : "";
    long long timestamp = unixTimeMillis();
    std::string ruleFileName = PathConstants::toFileName(ruleName);
    calcRuleXml = calcRuleContent;

    zip::Writer zipW;
    zipW.add("Export.xml",
             buildExportXml(application, planType, cube, ruleName,
                            includeHp ? std::optional<std::string>(hpFolder) : std::nullopt));
    zipW.add("Import.xml",
             buildRootImportXml(application, planType, cube, ruleName,
                                includeHp ? std::optional<std::string>(hpFolder) : std::nullopt,
                                username, exportedVersion, now, timeOfDay));
    if (includeHp) {
        zipW.add(hpFolder + "/Import.xml",
                 buildScopedImportXml("HP", "Default Application Group", application,
                                      "/Cube/" + cube + "/Calculation Manager Rules", ruleName,
                                      username, exportedVersion, now, timeOfDay));
        zipW.add(hpFolder + "/info/listing.xml", buildHpListingXml(cube, ruleName, timestamp));
        zipW.add(hpFolder + "/info/sourceInfo.xml", hpSourceInfo);
        zipW.add(hpFolder + "/resource/Cube/" + cube + "/Calculation Manager Rules/" + ruleFileName + ".xml",
                 hpRuleContent);
    }
    zipW.add(calcFolder + "/Import.xml",
             buildScopedImportXml("CALC", "Foundation", "Calculation Manager",
                                  "/Planning/" + planType + "/" + cube + "/Rules", ruleName,
                                  username, exportedVersion, now, timeOfDay));
    zipW.add(calcFolder + "/info/listing.xml", buildCalcListingXml(planType, cube, ruleName, timestamp));
    zipW.add(calcFolder + "/info/sourceInfo.xml", calcSourceInfo);
    zipW.add(calcFolder + "/resource/Planning/" + planType + "/" + cube + "/Rules/" + ruleFileName,
             calcRuleContent);
    return zipW.finish();
}

std::string buildRuleSet(const std::string& application, const std::string& ruleSetName,
                         const std::string& ruleSetXml, const std::string& username,
                         const std::string& localFolder) {
    if (trim(application).empty()) throw EpmException("application must not be empty");
    if (trim(ruleSetName).empty()) throw EpmException("ruleSetName must not be empty");
    if (trim(ruleSetXml).empty())  throw EpmException("ruleSetXml must not be empty");

    static const char* calcFolder = "CALC-Calculation Manager";
    std::string parentPath = "/Planning/" + application + "/" + RuleSet::FolderName;
    std::string now = utcNowFormat("%Y%m%d");
    std::string timeOfDay = utcNowFormat("%H:%M");
    std::string exportedVersion = readExportedVersion(localFolder);
    std::string artifact = "<Artifact recursive=\"false\" parentPath=\"" + xmlAttr(parentPath) +
                           "\" pattern=\"" + xmlAttr(ruleSetName) + "\"/>";

    zip::Writer zipW;
    zipW.add("Export.xml",
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Package>\n"
        "   <LOCALE>en_GB</LOCALE>\n"
        "   <User name=\"\" password=\"\"/>\n"
        "   <Task>\n"
        "      <Source type=\"Application\" product=\"CALC\" project=\"Foundation\" application=\"Calculation Manager\"/>\n"
        "      <Target type=\"FileSystem\" filePath=\"/" + std::string(calcFolder) + "\"/>\n"
        "      " + artifact + "\n"
        "   </Task>\n"
        "</Package>");
    zipW.add("Import.xml",
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<Package>\n"
        "   <LOCALE>en_GB</LOCALE>\n"
        "   <User name=\"\" password=\"\"/>\n"
        "   <ExportedVersion>" + xmlVal(exportedVersion) + "</ExportedVersion>\n"
        "   <ExportedDateUTC>" + xmlVal(now) + "</ExportedDateUTC>\n"
        "   <ExportedTimeUTC>" + xmlVal(timeOfDay) + "</ExportedTimeUTC>\n"
        "   <ExportedBy>" + xmlVal(username) + "</ExportedBy>\n"
        "   <IDMDomain></IDMDomain>\n"
        "   <ServiceInstance></ServiceInstance>\n"
        "   <Task>\n"
        "      <Source type=\"FileSystem\" filePath=\"/" + std::string(calcFolder) + "\"/>\n"
        "      <Target type=\"Application\" product=\"CALC\" project=\"Foundation\" application=\"Calculation Manager\"/>\n"
        "      " + artifact + "\n"
        "   </Task>\n"
        "</Package>");
    zipW.add(std::string(calcFolder) + "/Import.xml",
             buildScopedImportXml("CALC", "Foundation", "Calculation Manager", parentPath, ruleSetName,
                                  username, exportedVersion, now, timeOfDay));

    std::string ts = std::to_string(unixTimeMillis());
    auto folderRow = [&](const std::string& name, const std::string& path) {
        return "<folder name=\"" + xmlAttr(name) + "\" type=\"Folder\" size=\"\" id=\"\" path=\"" + xmlAttr(path) +
               "\" pathAlias=\"\" modifiedBy=\"\" lastUpdated=\"\" description=\"\" />";
    };
    zipW.add(std::string(calcFolder) + "/info/listing.xml",
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><artifactListing>"
        "<resource name=\"" + xmlAttr(ruleSetName) + "\" id=\"" + xmlAttr(ruleSetName) + "\" type=\"RuleSet\" cloneOnly=\"false\" size=\"\" "
        "path=\"" + xmlAttr(parentPath) + "\" pathAlias=\"" + xmlAttr(parentPath) + "\" modifiedBy=\"\" lastUpdated=\"" + ts + "\" description=\"\" />" +
        folderRow("Planning", "/Planning") +
        folderRow(application, "/Planning/" + application) +
        folderRow(RuleSet::FolderName, parentPath) +
        "</artifactListing>");
    zipW.add(std::string(calcFolder) + "/info/sourceInfo.xml", readOrBuildCalcSourceInfo(localFolder, calcFolder));
    zipW.add(std::string(calcFolder) + "/resource/Planning/" + application + "/" + RuleSet::FolderName + "/" +
             PathConstants::toFileName(ruleSetName), ruleSetXml);
    return zipW.finish();
}

std::string buildRuleXml(const std::string& localFolder, const std::string& planType,
                         const std::string& cube, const std::string& ruleName,
                         const std::string& editedContent, const Progress& progress) {
    bool unused = false;
    return readOrBuildCalcRuleXml(localFolder, "CALC-Calculation Manager", planType, cube, ruleName,
                                  resolveScriptText(editedContent), progress, unused);
}

} // namespace PackageBuilder

} // namespace cse
