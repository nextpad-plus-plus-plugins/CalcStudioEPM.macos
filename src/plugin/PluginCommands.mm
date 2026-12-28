// The FuncItem command implementations — the port of Main.cs's command half
// (Pull / Deploy / Execute / Variables / Validate / Navigator / comments).
// Dialogs live in Forms.mm; long work runs under runWithProgress.
#import <Cocoa/Cocoa.h>
#include "PluginShared.h"
#include "EpmServices.h"
#include "GraphicalRule.h"
#include "Ipm.h"
#include "PackageBuilder.h"
#include "RuleSet.h"
#include "CalcScriptLanguage.h"

#include <regex>

namespace csp {

using namespace cse;

// ---------------------------------------------------------------- active file / editor helpers

static std::string getActiveFilePath(bool silent) {
    std::string path = activeFilePath();
    if (!path.empty()) return path;
    std::string dir = nppString(NPPM_GETCURRENTDIRECTORY);
    std::string name = nppString(NPPM_GETFILENAME);
    if (!dir.empty() && !name.empty()) return pathJoin(dir, name);
    if (!silent)
        showInfo(PluginName,
                 "Could not determine the active file path.\n\n"
                 "Make sure the active tab is a saved .csc or .js file, then try again.");
    return "";
}

static std::string getScintillaText() { return editorText(currentScintilla()); }

enum class ScriptKind { None, CalcScript, Groovy };

struct ActiveScript {
    ScriptKind kind = ScriptKind::None;
    std::string fileName;
    bool isTemplate = false;
};

static ActiveScript getActiveScript() {
    std::string path = getActiveFilePath(true);
    std::string ext = lower(fileExt(path));
    ActiveScript s;
    s.kind = ext == ".js" ? ScriptKind::Groovy : ext == ".csc" ? ScriptKind::CalcScript : ScriptKind::None;
    s.fileName = path.empty() ? "this script" : fileName(path);
    s.isTemplate = icontains(path, "/Templates/") || !GraphicalRule::ruleFolderOf(path).empty();
    return s;
}

struct ActiveRule {
    std::string planType, cube, ruleName;
};

static std::optional<ActiveRule> resolveActiveRule(const ConnectionConfig& cfg, const std::string& title,
                                                   const std::string& /*content*/) {
    std::string currentPath = getActiveFilePath(false);
    if (currentPath.empty()) return std::nullopt;
    std::string folder = trimEnd(cfg.localFolderPath, "/") + "/";
    if (!istartsWith(currentPath, folder)) {
        showError(title, "The active tab is not inside the connection's scripts folder:\n" +
                             cfg.localFolderPath);
        return std::nullopt;
    }
    try {
        auto parsed = PackageBuilder::parseScriptPath(currentPath);
        return ActiveRule{parsed.planType, parsed.cube, parsed.ruleName};
    } catch (const EpmException& ex) {
        showError(title, ex.what());
        return std::nullopt;
    }
}

static bool diskMatchesEditor(NppHandle sci, const std::string& path) {
    @try {
        std::string editor = editorText(sci);
        auto disk = readFile(path);
        if (!disk) return false;
        std::string d = *disk;
        if (d.size() >= 3 && (unsigned char)d[0] == 0xEF && (unsigned char)d[1] == 0xBB &&
            (unsigned char)d[2] == 0xBF)
            d = d.substr(3);
        auto normalize = [](std::string s) {
            std::string out;
            out.reserve(s.size());
            for (size_t i = 0; i < s.size(); i++) {
                if (s[i] == '\r') {
                    out.push_back('\n');
                    if (i + 1 < s.size() && s[i + 1] == '\n') i++;
                } else out.push_back(s[i]);
            }
            return out;
        };
        return normalize(editor) == normalize(d);
    } @catch (NSException*) { return false; }
}

// Main.EnsureActiveTabSaved: Save-and-continue or cancel. NPPM_SAVEFILE isn't
// dispatched by this host; the active tab is what we save, so SAVECURRENTFILE
// is exact — verified afterwards against SCI_GETMODIFY and the disk bytes.
static bool ensureActiveTabSaved(const std::string& title) {
    NppHandle sci = currentScintilla();
    std::string path = getActiveFilePath(true);
    if (sendSci(sci, SCI_GETMODIFY) == 0) return true;

    std::string name = path.empty() ? "This document" : fileName(path);
    if (!askYesNo(title, name + " has unsaved changes.\n\nOnly saved files are deployed.",
                  "Save and continue", "Cancel"))
        return false;

    sendNpp(NPPM_SAVECURRENTFILE);
    bool stillModified = sendSci(sci, SCI_GETMODIFY) != 0;
    bool rooted = !path.empty() && path[0] == '/' && fileExists(path);
    bool diskOk = !rooted || diskMatchesEditor(sci, path);
    if (stillModified || !diskOk) {
        showError(title, "The file could not be saved, so nothing was deployed.\n\nFile: " + path +
                             "\n\nSave it manually (Cmd+S), check it isn't read-only, and try again.");
        return false;
    }
    return true;
}

static std::vector<ValidationIssue> validateScript(const std::optional<ConnectionConfig>& cfg,
                                                   const std::string& content, const ActiveScript& script) {
    std::string text = PackageBuilder::resolveScriptText(content);
    std::optional<VariableDictionary> dict;
    if (cfg) dict = VariableDictionary::loadOrRebuild(cfg->localFolderPath);

    std::string cube;
    try { cube = PackageBuilder::parseScriptPath(getActiveFilePath(true)).cube; } catch (...) {}
    ValidationContext context = ValidationContext::forFolder(cfg ? cfg->localFolderPath : "", cube);

    return script.kind == ScriptKind::Groovy
               ? GroovyValidator::validate(text, GroovyValidationConfig::load(),
                                           dict ? &*dict : nullptr, &context)
               : CalcScriptValidator::validate(text, CalcScriptCatalog::load(),
                                               dict ? &*dict : nullptr, script.isTemplate, &context);
}

static std::string rulesFileFor(ScriptKind kind) {
    if (kind == ScriptKind::Groovy) {
        if (!fileExists(GroovyValidationConfig::filePath()))
            GroovyValidationConfig::save(GroovyValidationConfig::defaults());
        return GroovyValidationConfig::filePath();
    }
    if (!fileExists(CalcScriptCatalog::filePath()))
        CalcScriptCatalog::save(CalcScriptCatalog::defaults());
    return CalcScriptCatalog::filePath();
}

static void goToIssue(const ValidationIssue& issue) {
    NppHandle sci = currentScintilla();
    long line = std::max(issue.line - 1, 0);
    intptr_t linePos = sendSci(sci, SCI_POSITIONFROMLINE, (uintptr_t)line);
    intptr_t lineEnd = sendSci(sci, SCI_GETLINEENDPOSITION, (uintptr_t)line);
    intptr_t pos = std::min<intptr_t>(linePos + std::max(issue.column - 1, 0), lineEnd);
    sendSci(sci, SCI_GOTOPOS, (uintptr_t)pos);
    sendSci(sci, SCI_GRABFOCUS);
}

static void handleValidationDecision(const ValidationDecision& d, ScriptKind kind) {
    if (d.jumpTo) goToIssue(*d.jumpTo);
    if (d.editRulesRequested) openInNpp(rulesFileFor(kind));
}

static std::string getContentToDeploy(const ConnectionConfig& cfg, const std::string& title) {
    if (!ensureActiveTabSaved(title)) return "";
    std::string content = getScintillaText();
    if (trim(content).empty()) {
        showError(title, "The active document appears to be empty.");
        return "";
    }
    ActiveScript script = getActiveScript();
    if (script.kind != ScriptKind::None) {
        auto issues = validateScript(cfg, content, script);
        if (!issues.empty()) {
            ValidationDecision d = showValidationDialog(true, script.fileName, issues);
            handleValidationDecision(d, script.kind);
            if (!d.proceed) return "";
            logLine(title + ": deployed despite " + std::to_string(issues.size()) +
                    " local validation issue(s) — user chose 'deploy anyway'");
        }
    }
    return content;
}

// ---------------------------------------------------------------- change checks (blocking, 30 s cap)

template <typename T>
static std::optional<T> runWithTimeout(const std::function<T()>& work, int seconds, std::string* errorOut) {
    __block std::optional<T> result;
    __block std::string error;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    std::function<T()> workCopy = work;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        try {
            result = workCopy();
        } catch (const std::exception& ex) {
            error = ex.what();
        } catch (...) {
            error = "unknown error";
        }
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC)) != 0) {
        if (errorOut) *errorOut = "EPM took too long to answer";
        return std::nullopt;   // the worker keeps running; its result is dropped
    }
    if (errorOut) *errorOut = error;
    return result;
}

enum class PullDecision { Pull, Cancel, MetadataOnly };

static PullDecision confirmPullNeeded(const ConnectionConfig& cfg) {
    std::string error;
    auto check = runWithTimeout<std::optional<RuleChangeCheck::PullCheck>>(
        [cfg]() { return RuleChangeCheck::changesSincePull(cfg); }, 30, &error);
    if (!check || !*check) {
        logLine("Pull: change check not possible" + (error.empty() ? "" : ": " + error));
        return PullDecision::Pull;
    }
    if (!(*check)->changed.empty()) {
        logLine("Pull: " + std::to_string((*check)->changed.size()) +
                " Calculation Manager change(s) since the last pull");
        return PullDecision::Pull;
    }
    std::string metadataOnly =
        cfg.pullDimensionMembers ? "Update only dimensions and variables" : "Update only variables";
    int choice = askChoice("Pull Calculations",
                           "No calculations have changed in EPM since your last pull (" +
                               RuleChangeCheck::showDate((*check)->pulledAtUtc) +
                               "), apart from your own deploys.",
                           {metadataOnly, "Pull anyway", "Cancel"});
    return choice == 0 ? PullDecision::MetadataOnly : choice == 1 ? PullDecision::Pull : PullDecision::Cancel;
}

static bool confirmNotChangedInEpm(const ConnectionConfig& cfg, const std::string& title,
                                   const ActiveRule& rule) {
    std::string error;
    auto r = runWithTimeout<RuleChangeCheck::Result>(
        [cfg, rule]() { return RuleChangeCheck::check(cfg, rule.planType, rule.cube, rule.ruleName); },
        30, &error);
    if (!r) r = RuleChangeCheck::Result{std::nullopt, "", "not checked: " + error};
    if (!r->conflict) {
        logLine(title + ": change check for '" + rule.ruleName + "': " + r->note);
        return true;
    }
    logLine(title + ": '" + rule.ruleName + "' changed in EPM by " + r->conflict->modifiedBy);
    return askYesNo(title,
                    "'" + rule.ruleName + "' was changed in EPM by " + r->conflict->modifiedBy + " on " +
                        RuleChangeCheck::showDate(r->conflict->modifiedDate) + ", after your last pull (" +
                        r->pulledAtUtc + ").\n\nDeploying now overwrites that change. To keep it, cancel "
                        "and Pull Calculations first.\n\nDeploy anyway?",
                    "Deploy anyway", "Cancel", /*defaultIsNo*/ true);
}

static DeployPlan planDeployOrCancel(const ConnectionConfig& cfg, const ActiveRule& rule,
                                     const std::string& content, DeployMethod method, bool forExecute,
                                     bool& cancelled) {
    cancelled = false;
    DeployPlan plan = DeployPlan::create(cfg.localFolderPath, content, method);
    logLine("Deploy plan for '" + rule.ruleName + "': " + DeployMethodNames::shortName(method) + " → " +
            plan.targetsText() +
            (plan.inlinedTemplates.empty() ? "" : "; inlined " + join(plan.inlinedTemplates, ", ")) +
            (plan.planningBlockers.empty() ? "" : "; blocked by " + join(plan.planningBlockers, " | ")));
    if (!plan.actionNeeded()) return plan;

    std::string blockers = "  • " + join(plan.planningBlockers, "\n  • ");
    std::string tail = forExecute
        ? "\n\nDeploy to Calculation Manager only and run the Planning copy EPM already has?"
        : "\n\nDeploy to Calculation Manager only? (Deploy it to Planning from Calculation Manager afterwards.)";
    if (!askYesNo("ACTION NEEDED — " + rule.ruleName,
                  "The script can't be prepared for Planning:\n" + blockers + tail,
                  "Deploy CM only", "Cancel"))
        cancelled = true;
    return plan;
}

// ---------------------------------------------------------------- commands

void cmdConfigureConnection() {
    showConnectionsDialog();
    updateStatusBar();
}

void cmdPullCalculations() {
    auto cfgOpt = tryLoadConfig();
    if (!cfgOpt) return;
    ConnectionConfig cfg = *cfgOpt;

    std::vector<LocalChanges::Change> localCopies, ipmCopies;
    try { localCopies = LocalChanges::localCopies(cfg); }
    catch (const std::exception& ex) { logLine(std::string("Pull: could not list local copies: ") + ex.what()); }
    if (cfg.pullIpm) {
        try { ipmCopies = IpmService::localCopies(cfg); }
        catch (const std::exception& ex) { logLine(std::string("Pull: could not list IPM local copies: ") + ex.what()); }
    }

    PullOptions options = showPullOptionsDialog(
        trim(cfg.name).empty() ? cfg.serviceBaseUrl : cfg.name, cfg.pullDimensionMembers,
        EpmMetadata::dimensionsPulledAt(cfg.localFolderPath),
        (int)(localCopies.size() + ipmCopies.size()), cfg.pullIpm);
    if (!options.accepted) return;
    bool includeCalculations = options.updateCalculations;
    bool includeMetadata = options.updateMetadata;
    bool includeIpm = options.updateIpm;
    bool clearLocalCopies = options.clearLocalCopies;

    if (!ensurePassword(cfg)) return;
    if (includeCalculations) {
        switch (confirmPullNeeded(cfg)) {
            case PullDecision::Cancel: return;
            case PullDecision::MetadataOnly:
                includeCalculations = false;
                includeMetadata = true;
                break;
            default: break;
        }
    }
    bool includeDimensions = includeMetadata && cfg.pullDimensionMembers;

    std::vector<LocalChanges::Change> keepBoth, changes;
    if (!includeCalculations) localCopies.clear();
    else {
        try { changes = LocalChanges::scan(cfg); }
        catch (const std::exception& ex) { logLine(std::string("Pull: could not check for undeployed changes: ") + ex.what()); }
    }
    if (includeIpm) {
        localCopies.insert(localCopies.end(), ipmCopies.begin(), ipmCopies.end());
        try {
            auto ipmChanges = IpmService::scan(cfg);
            changes.insert(changes.end(), ipmChanges.begin(), ipmChanges.end());
        } catch (const std::exception& ex) { logLine(std::string("Pull: could not check IPM for undeployed changes: ") + ex.what()); }
    }
    std::vector<LocalChanges::Change> copiesBack = clearLocalCopies ? std::vector<LocalChanges::Change>{} : localCopies;
    if (!changes.empty()) {
        LocalChangesDecision d =
            showLocalChangesDialog(trim(cfg.name).empty() ? cfg.serviceBaseUrl : cfg.name, changes);
        if (!d.accepted) return;
        keepBoth = d.keepBoth;
    }
    std::string backupDir;
    if (!keepBoth.empty() || !localCopies.empty()) {
        std::vector<LocalChanges::Change> all = keepBoth;
        all.insert(all.end(), localCopies.begin(), localCopies.end());
        try { backupDir = LocalChanges::backup(cfg, all); }
        catch (const std::exception& ex) {
            showError("Pull Calculations",
                      std::string("Could not back up your files, so the pull was not started:\n") + ex.what());
            return;
        }
    }

    bool succeeded = runWithProgress(
        "Pull Calculations — " + displayName(cfg),
        [cfg, includeCalculations, includeMetadata, includeDimensions, includeIpm](
            const Progress& log, const Progress& status, const std::function<bool()>& cancelled) {
            SnapshotService::pullCalculations(
                cfg, log,
                [&status](PullStep step) {
                    static const char* names[] = {"Requesting the export…", "Waiting for EPM…",
                                                  "Downloading…", "Cleaning up…", "Extracting scripts…",
                                                  "Pulling metadata…", "Pulling IPM…"};
                    status(names[(int)step]);
                },
                includeDimensions, status, includeCalculations, includeMetadata, includeIpm, nullptr);
            if (cancelled()) throw EpmException("Cancelled.");
        });

    if (!backupDir.empty()) {
        try {
            if (succeeded) {
                auto written = LocalChanges::restoreAfterPull(cfg, backupDir, keepBoth, copiesBack);
                logLine("Pull: " + std::to_string(written.size()) + " file(s) copied back from " + backupDir);
                if (!keepBoth.empty()) {
                    std::vector<std::string> names;
                    for (size_t i = copiesBack.size(); i < written.size() && names.size() < 15; i++)
                        names.push_back(fileName(written[i]));
                    showInfo("Pull Calculations",
                             "Your version of " + std::to_string(keepBoth.size()) +
                                 " file(s) is beside EPM's, ready to compare:\n  • " + join(names, "\n  • ") +
                                 (keepBoth.size() > 15 ? "\n  • …" : "") + "\n\nBackup: " + backupDir);
                }
            } else {
                std::vector<LocalChanges::Change> all = keepBoth;
                all.insert(all.end(), localCopies.begin(), localCopies.end());
                auto back = LocalChanges::restoreAfterFailedPull(cfg, backupDir, all);
                if (!back.empty())
                    logLine("Pull failed; " + std::to_string(back.size()) + " kept file(s) put back");
            }
        } catch (const std::exception& ex) {
            showError("Pull Calculations", "Your files are safe in\n" + backupDir +
                                               "\nbut could not be copied back: " + ex.what());
        }
    }
    updateStatusBar();
}

// ---- deploy ----------------------------------------------------------------

static void runDeploy(const ConnectionConfig& cfg, const ActiveRule& rule, const DeployPlan& plan) {
    runWithProgress(
        "Deploy — " + rule.ruleName,
        [cfg, rule, plan](const Progress& log, const Progress& status, const std::function<bool()>&) {
            DeployService::deployRule(cfg, rule.planType, rule.cube, rule.ruleName, plan, log,
                                      [&status](DeployStep step) {
                                          static const char* names[] = {"Building the package…", "Uploading…",
                                                                        "Importing…", "Cleaning up…"};
                                          status(names[(int)step]);
                                      });
            log("Deployed " + rule.ruleName + " (" + plan.targetsText() + ").");
        });
}

static void deployGraphicalRule(const ConnectionConfig& cfg, const std::string& title,
                                const std::string& ruleDir) {
    if (!ensureActiveTabSaved(title)) return;
    auto rule = resolveActiveRule(cfg, title, "");
    if (!rule) return;

    for (const std::string& file : GraphicalRule::stepFiles(ruleDir)) {
        if (!fileExists(file)) continue;
        ActiveScript step;
        step.kind = ScriptKind::CalcScript;
        step.fileName = fileName(file);
        step.isTemplate = true;
        auto issues = validateScript(cfg, readFileOr(file, ""), step);
        if (issues.empty()) continue;
        ValidationDecision d = showValidationDialog(true, step.fileName, issues);
        if (d.jumpTo) { openInNpp(file); goToIssue(*d.jumpTo); }
        if (d.editRulesRequested) openInNpp(rulesFileFor(ScriptKind::CalcScript));
        if (!d.proceed) return;
        logLine(title + ": '" + rule->ruleName + "' step " + step.fileName + " deployed despite " +
                std::to_string(issues.size()) + " issue(s)");
    }

    auto deployedXml = PackageBuilder::readDeployedRuleXml(cfg.localFolderPath, rule->planType,
                                                           rule->cube, rule->ruleName);
    if (!deployedXml) {
        showError(title, "The pulled XML of '" + rule->ruleName + "' was not found. Pull Calculations again.");
        return;
    }
    GraphicalRule::Applied applied;
    try { applied = GraphicalRule::apply(*deployedXml, ruleDir); }
    catch (const EpmException& ex) { showError(title, ex.what()); return; }
    RuleVariableSync::apply(applied.doc, applied.textBefore, applied.textAfter, rule->cube, rule->ruleName,
                            [&cfg]() { return VariableDictionary::loadOrRebuild(cfg.localFolderPath); },
                            nullptr);
    std::string ruleXml = xml::rulewriter::calc(applied.doc);

    std::string changes = applied.changes.empty()
                              ? "Nothing changed since the last pull or deploy."
                              : "Changed:\n  • " + join(applied.changes, "\n  • ");
    std::string ignored = applied.ignored.empty()
                              ? ""
                              : "\n\nNot part of the rule (ignored):\n  • " + join(applied.ignored, "\n  • ");
    if (!askYesNo(title,
                  "Deploy the graphical rule '" + rule->ruleName + "' to Calculation Manager?\n\n" + changes +
                      ignored +
                      "\n\nGraphical rules are deployed to Calculation Manager only: deploy the rule to "
                      "Planning from Calculation Manager afterwards. Only saved files are deployed.",
                  "Deploy", "Cancel"))
        return;

    DeployPlan plan = DeployPlan::graphical(ruleXml);
    if (!ensurePassword(cfg)) return;
    if (!confirmNotChangedInEpm(cfg, title, *rule)) return;
    runDeploy(cfg, *rule, plan);
}

static void deployRuleSet(const ConnectionConfig& cfg, const std::string& title, const std::string& iniPath) {
    if (!ensureActiveTabSaved(title)) return;
    std::string app, name;
    try { std::tie(app, name) = RuleSet::parseIniPath(iniPath); }
    catch (const EpmException& ex) { showError(title, ex.what()); return; }
    if (!ieq(app, cfg.application)) {
        showError(title, "'" + name + "' belongs to application " + app + ", but the connection '" +
                             displayName(cfg) + "' is for " + cfg.application + ".");
        return;
    }
    RuleSet::Assembled assembled;
    try { assembled = RuleSet::assemble(cfg.localFolderPath, app, name, dirName(iniPath)); }
    catch (const EpmException& ex) { showError(title, ex.what()); return; }

    auto list = [](const std::vector<std::string>& items, size_t max) {
        std::vector<std::string> take(items.begin(), items.begin() + std::min(items.size(), max));
        std::string s = "  • " + join(take, "\n  • ");
        if (items.size() > max) s += "\n  … and " + std::to_string(items.size() - max) + " more";
        return s;
    };
    std::string changes = assembled.changes.empty()
                              ? "No settings or runtime prompts changed since the last pull or deploy."
                              : "Changed:\n" + list(assembled.changes, 12);
    std::string notes = assembled.notes.empty() ? "" : "\n\nNote:\n" + list(assembled.notes, 12);
    std::string sets = assembled.ruleSets.size() > 1
                           ? " and " + std::to_string(assembled.ruleSets.size() - 1) + " RuleSet(s) it runs"
                           : "";
    if (!askYesNo(title,
                  "Deploy the RuleSet '" + name + "' to Calculation Manager?\n\n" + changes + notes +
                      "\n\nIt is put together from the deployed version of its " +
                      std::to_string(assembled.rules.size()) + " rule(s)" + sets +
                      ". RuleSets are deployed to Calculation Manager only: deploy it to Planning from "
                      "Calculation Manager afterwards. Only saved files are deployed.",
                  "Deploy", "Cancel"))
        return;
    if (!ensurePassword(cfg)) return;
    if (!confirmNotChangedInEpm(cfg, title, ActiveRule{app, RuleSet::FolderName, name})) return;
    DeployPlan plan = DeployPlan::forRuleSet(assembled.xmlText);
    runWithProgress("Deploy — " + name,
                    [cfg, app, name, plan](const Progress& log, const Progress& status,
                                           const std::function<bool()>&) {
                        DeployService::deployRuleSet(cfg, app, name, plan, log, [&status](DeployStep step) {
                            static const char* names[] = {"Building the package…", "Uploading…",
                                                          "Importing…", "Cleaning up…"};
                            status(names[(int)step]);
                        });
                        log("Deployed RuleSet " + name + ".");
                    });
}

static bool confirmIpmDeploy(const std::string& title, const IpmDeployPlan& plan) {
    auto list = [](const std::vector<std::string>& items, size_t max) {
        std::vector<std::string> take(items.begin(), items.begin() + std::min(items.size(), max));
        std::string s = "  • " + join(take, "\n  • ");
        if (items.size() > max) s += "\n  … and " + std::to_string(items.size() - max) + " more";
        return s;
    };
    std::string changes =
        plan.changes.empty() ? "Nothing changed since the last pull or deploy." : "Changed:\n" + list(plan.changes, 15);
    std::string notes = plan.notes.empty() ? "" : "\n\nNote:\n" + list(plan.notes, 15);
    return askYesNo(title,
                    "Deploy " + plan.label() + " to Planning?\n\n" + changes + notes +
                        "\n\nIPM is not part of Calculation Manager: it is imported into Planning only. "
                        "Only saved files are deployed.",
                    "Deploy", "Cancel");
}

static void runIpmDeploy(const ConnectionConfig& cfg, const IpmDeployPlan& plan) {
    runWithProgress("Deploy — " + plan.label(),
                    [cfg, plan](const Progress& log, const Progress& status, const std::function<bool()>&) {
                        IpmService::deploy(cfg, plan, log, [&status](DeployStep step) {
                            static const char* names[] = {"Building the package…", "Uploading…",
                                                          "Importing…", "Cleaning up…"};
                            status(names[(int)step]);
                        });
                        log("Deployed " + plan.label() + ".");
                    });
}

static void deployIpm(const ConnectionConfig& cfg, const std::string& title, const std::string& path) {
    if (!ensureActiveTabSaved(title)) return;
    std::optional<IpmDeployPlan> plan;
    try { plan = IpmService::plan(cfg, path); }
    catch (const EpmException& ex) { showError(title, ex.what()); return; }
    if (!plan) { showError(title, "This file is not an IPM artifact."); return; }
    if (!confirmIpmDeploy(title, *plan)) return;
    if (!ensurePassword(cfg)) return;
    runIpmDeploy(cfg, *plan);
}

static void deployActiveTabWith(std::optional<DeployMethod> method) {
    const std::string title = "Deploy Active Tab";
    auto cfgOpt = connectionForTab();
    if (!cfgOpt) return;
    ConnectionConfig cfg = *cfgOpt;
    if (cfg.readOnly) {
        showInfo(title, "'" + displayName(cfg) +
                            "' is a read-only connection, so deploying is disabled.\n\n"
                            "To deploy, untick Read only in Configure EPM Connection.");
        return;
    }

    std::string activePath = getActiveFilePath(true);
    if (IpmFiles::kindOf(activePath) != IpmFiles::Kind::None) { deployIpm(cfg, title, activePath); return; }
    if (RuleSet::isRuleSetIni(activePath)) { deployRuleSet(cfg, title, activePath); return; }

    std::string graphicalDir = GraphicalRule::ruleFolderOf(activePath);
    if (!graphicalDir.empty() && GraphicalRule::isTemplateFolder(graphicalDir)) {
        showInfo(title,
                 "This is a graphical template, pulled read only: templates are changed in Calculation "
                 "Manager.\n\nThe values a rule passes to the template's prompts are set in that rule's "
                 "00 - Rule.ini.");
        return;
    }
    if (!graphicalDir.empty()) { deployGraphicalRule(cfg, title, graphicalDir); return; }

    std::string calcContent = getContentToDeploy(cfg, title);
    if (calcContent.empty()) return;
    auto rule = resolveActiveRule(cfg, title, calcContent);
    if (!rule) return;

    bool cancelled = false;
    DeployPlan plan = planDeployOrCancel(cfg, *rule, calcContent,
                                         method ? *method : cfg.defaultDeployMethod, false, cancelled);
    if (cancelled) return;
    if (!ensurePassword(cfg)) return;
    if (!confirmNotChangedInEpm(cfg, title, *rule)) return;
    runDeploy(cfg, *rule, plan);
}

void cmdDeployActiveTab() { deployActiveTabWith(std::nullopt); }
void cmdDeployActiveTabCmHp() { deployActiveTabWith(DeployMethod::CmAndHp); }

// ---- execute ---------------------------------------------------------------

static void executeIpm(const ConnectionConfig& cfg, const std::string& title, const std::string& path) {
    std::string job;
    if (IpmFiles::kindOf(path, &job) != IpmFiles::Kind::AutoPredict) {
        showInfo(title, "Calendars and events are deployed (Deploy Active Tab), not executed.\n\n"
                        "To run an Auto Predict job, open its file: …/IPM/Auto Predict/{job}" +
                            std::string(IpmFiles::AutoPredictSuffix));
        return;
    }
    if (IpmFiles::pulledAutoPredict(cfg.localFolderPath, job).empty()) {
        showError(title, "'" + job + "' isn't in the last IPM pull, so it isn't known to be in EPM. "
                         "Pull IPM first.");
        return;
    }
    if (!ensureActiveTabSaved(title)) return;

    std::optional<IpmDeployPlan> deployFirst, plan;
    try { plan = IpmService::plan(cfg, path); }
    catch (const EpmException& ex) {
        if (!askYesNo(title, std::string(ex.what()) + "\n\nRun the deployed version of '" + job + "'?",
                      "Run deployed", "Cancel"))
            return;
    }
    if (plan && !plan->changes.empty()) {
        std::vector<std::string> take(plan->changes.begin(),
                                      plan->changes.begin() + std::min<size_t>(plan->changes.size(), 12));
        std::string pending = "  • " + join(take, "\n  • ") + (plan->changes.size() > 12 ? "\n  • …" : "");
        if (cfg.readOnly) {
            if (!askYesNo(title, "'" + job + "' has changes that aren't deployed, but '" + displayName(cfg) +
                                     "' is a read-only connection, so they can't be deployed:\n" + pending +
                                     "\n\nRun the deployed version?",
                          "Run deployed", "Cancel"))
                return;
        } else {
            int choice = askChoice(title,
                                   "'" + job + "' has changes that aren't deployed:\n" + pending +
                                       "\n\nDeploy them to Planning first, or run the version EPM has?",
                                   {"Deploy and run", "Run deployed", "Cancel"});
            if (choice == 2 || choice < 0) return;
            if (choice == 0) deployFirst = plan;
        }
    }

    std::string forceKey = std::string(IpmService::AutoPredictJobType) + "|" + job + "|forceRun";
    std::string dimKey = std::string(IpmService::AutoPredictJobType) + "|" + job + "|paginatedDim";
    IMap last = PromptValues::load(cfg.localFolderPath);
    AutoPredictRun run = showAutoPredictRunDialog(job, IpmService::paginationDimensions(cfg, job),
                                                  last.count(forceKey) ? last[forceKey] : "",
                                                  last.count(dimKey) ? last[dimKey] : "");
    if (!run.accepted) return;
    IMap save;
    save[forceKey] = run.forceRun ? "true" : "false";
    save[dimKey] = run.paginatedDimension;
    PromptValues::save(cfg.localFolderPath, save);

    if (!ensurePassword(cfg)) return;
    auto deployCopy = deployFirst;
    runWithProgress("Execute — " + job,
                    [cfg, deployCopy, job, run](const Progress& log, const Progress& status,
                                                const std::function<bool()>&) {
                        if (deployCopy) {
                            status("Deploying first…");
                            IpmService::deploy(cfg, *deployCopy, log, nullptr);
                        }
                        status("Running " + job + "…");
                        auto result = IpmService::runAutoPredict(cfg, job, run.forceRun,
                                                                 run.paginatedDimension, log, nullptr);
                        if (!result.succeeded)
                            throw EpmException(result.failureMessage.empty() ? "The job failed."
                                                                             : result.failureMessage);
                        log("Done: " + result.statusText);
                    });
}

void cmdExecuteCalculation() {
    const std::string title = "Execute Deployed Calculation";
    auto cfgOpt = connectionForTab();
    if (!cfgOpt) return;
    ConnectionConfig cfg = *cfgOpt;

    std::string ipmPath = getActiveFilePath(true);
    if (IpmFiles::kindOf(ipmPath) != IpmFiles::Kind::None) { executeIpm(cfg, title, ipmPath); return; }

    std::string editorContent = getScintillaText();
    auto rule = resolveActiveRule(cfg, title, editorContent);
    if (!rule) return;

    auto deployedXml = PackageBuilder::readDeployedRuleXml(cfg.localFolderPath, rule->planType, rule->cube,
                                                           rule->ruleName);
    if (!deployedXml) {
        showError(title, "No deployed copy of '" + rule->ruleName +
                             "' was found locally.\n\nRun 'Pull Calculations' (or deploy the rule) first.");
        return;
    }

    std::optional<DeployPlan> deployPlan;
    std::string graphicalDir = GraphicalRule::ruleFolderOf(getActiveFilePath(true));
    if (!graphicalDir.empty()) {
        std::vector<std::string> pending;
        try { pending = GraphicalRule::apply(*deployedXml, graphicalDir).changes; }
        catch (const EpmException&) { pending = {"(the rule's files have problems — see Deploy)"}; }
        if (!pending.empty() &&
            !askYesNo(title,
                      "'" + rule->ruleName + "' is a graphical rule with changes that aren't deployed:\n  • " +
                          join(pending, "\n  • ") +
                          "\n\nDeploy them (to Calculation Manager), then deploy the rule to Planning from "
                          "Calculation Manager. Run the deployed version now?",
                      "Run deployed", "Cancel"))
            return;
    } else if (PackageBuilder::hasUndeployedChanges(editorContent, *deployedXml) && cfg.readOnly) {
        if (!askYesNo(title,
                      "This tab differs from the deployed version of '" + rule->ruleName + "', but '" +
                          displayName(cfg) +
                          "' is a read-only connection, so the changes can't be deployed.\n\nRun the "
                          "deployed version?",
                      "Run deployed", "Cancel"))
            return;
    } else if (PackageBuilder::hasUndeployedChanges(editorContent, *deployedXml)) {
        int choice = askChoice(title,
                               "This tab differs from the deployed version of '" + rule->ruleName +
                                   "'.\n\nDeploy your changes first, or run the version EPM has?",
                               {"Deploy my changes, then run", "Run the deployed version", "Cancel"});
        if (choice == 2 || choice < 0) return;
        if (choice == 0) {
            std::string deployContent = getContentToDeploy(cfg, title);
            if (deployContent.empty()) return;
            bool cancelled = false;
            DeployPlan p = planDeployOrCancel(cfg, *rule, deployContent, DeployMethod::CmAndHp, true, cancelled);
            if (cancelled) return;
            deployPlan = p;
        }
    }

    if (!deployPlan &&
        PlanningPending::isPending(cfg.localFolderPath, rule->planType, rule->cube, rule->ruleName)) {
        int answer = askChoice(title,
                               "The last deploy of '" + rule->ruleName +
                                   "' from Nextpad++ reached Calculation Manager only.\n\nUnless it was "
                                   "deployed to Planning from Calculation Manager since, Planning will run "
                                   "the previous version.",
                               {"It is in Planning now — run, stop reminding me",
                                "Run anyway (keep reminding me)", "Cancel"});
        if (answer == 2 || answer < 0) return;
        if (answer == 0)
            PlanningPending::set(cfg.localFolderPath, rule->planType, rule->cube, rule->ruleName, false);
    }

    std::string ruleXml = deployPlan
                              ? PackageBuilder::buildRuleXml(cfg.localFolderPath, rule->planType, rule->cube,
                                                             rule->ruleName, deployPlan->content)
                              : *deployedXml;
    std::vector<RuntimePrompt> prompts;
    for (const RuntimePrompt& p : RulePrompts::fromRuleXml(ruleXml, rule->ruleName))
        if (!p.hidden) prompts.push_back(p);

    IMap values;
    if (!prompts.empty()) {
        auto result = showRtpDialog(prompts, rule->ruleName, PromptValues::load(cfg.localFolderPath));
        if (!result) return;
        values = *result;
        PromptValues::save(cfg.localFolderPath, values);
    }

    if (!ensurePassword(cfg)) return;
    if (deployPlan && !confirmNotChangedInEpm(cfg, title, *rule)) return;

    ActiveRule ruleCopy = *rule;
    auto planCopy = deployPlan;
    runWithProgress(
        "Execute — " + rule->ruleName,
        [cfg, ruleCopy, planCopy, values](const Progress& log, const Progress& status,
                                          const std::function<bool()>&) {
            if (planCopy) {
                status("Deploying first…");
                DeployService::deployRule(cfg, ruleCopy.planType, ruleCopy.cube, ruleCopy.ruleName,
                                          *planCopy, log, nullptr);
            }
            status("Running " + ruleCopy.ruleName + "…");
            auto result = RuleExecutor::executeRule(cfg, ruleCopy.ruleName, values, log,
                                                    [&status](ExecuteStep step) {
                                                        static const char* names[] = {"Deploying…",
                                                                                      "Submitting the job…",
                                                                                      "Running…"};
                                                        status(names[(int)step]);
                                                    });
            if (!result.succeeded)
                throw EpmException(result.failureMessage.empty() ? "The rule failed." : result.failureMessage);
            log("Done: " + result.statusText);
            if (!result.response.empty()) log(result.response);
        });
}

// ---- the rest --------------------------------------------------------------

void cmdRevealScriptsFolder() {
    // macOS replacement for Windows' Toggle Folder as Workspace (which drove
    // the host's panel via Win32 message hacks — impossible and not wanted here).
    auto cfg = connectionForTab();
    if (!cfg) return;
    NSString* dir = [NSString stringWithUTF8String:cfg->localFolderPath.c_str()];
    if (dir.length == 0) return;
    [[NSWorkspace sharedWorkspace] selectFile:nil
                     inFileViewerRootedAtPath:dir];
}

void cmdVariables() {
    auto cfg = connectionForTab();
    if (!cfg) return;
    auto dict = VariableDictionary::loadOrRebuild(cfg->localFolderPath);
    if (!dict || dict->variables.empty()) {
        showInfo("Variables", "No variables found for this connection yet.\n\n"
                              "Run 'Pull Calculations' to build the variable dictionary.");
        return;
    }
    std::string path = getActiveFilePath(true);
    std::string ext = lower(fileExt(path));
    bool groovy = ext == ".js";
    bool calc = ext == ".csc";

    std::string variableName;
    std::string insertText =
        showVariablesDialog(*cfg, *dict, groovy, calc, fileName(path), &variableName);
    if (insertText.empty()) return;

    // InsertVariableReference: one undo step; Groovy also updates /*RTPS:…*/.
    NppHandle sci = currentScintilla();
    sendSci(sci, SCI_BEGINUNDOACTION);
    sendSci(sci, SCI_REPLACESEL, 0, (intptr_t)insertText.c_str());
    if (groovy) {
        std::string text = editorText(sci);
        intptr_t eolMode = sendSci(sci, SCI_GETEOLMODE);
        std::string eol = eolMode == 1 ? "\r" : eolMode == 2 ? "\n" : "\r\n";
        auto edit = RtpsHeader::planAdd(text, variableName, eol);
        if (edit) {
            sendSci(sci, SCI_SETTARGETRANGE, (uintptr_t)edit->start, edit->end);
            sendSci(sci, SCI_REPLACETARGET, edit->text.size(), (intptr_t)edit->text.c_str());
        }
    }
    sendSci(sci, SCI_ENDUNDOACTION);
    sendSci(sci, SCI_GRABFOCUS);
}

void cmdValidateActiveScript() {
    const std::string title = "Local Syntax Validation";

    // The "simple syntax check" notice, until dismissed (unlocks after 3 views).
    UiState state = UiState::load();
    if (!state.localValidationNoticeDismissed) {
        state.localValidationNoticeCount++;
        bool canDismiss = state.localValidationNoticeCount >= 3;
        std::string msg =
            "This checks the script's syntax locally — functions, blocks, SET options, prompts.\n\n"
            "It is NOT EPM's own validation: deploy still runs EPM's checks.";
        if (canDismiss) {
            if (askYesNo(title, msg, "OK, don't show again", "OK"))
                state.localValidationNoticeDismissed = true;
        } else {
            showInfo(title, msg);
        }
        state.save();
    }

    ActiveScript script = getActiveScript();
    if (script.kind == ScriptKind::None) {
        showInfo(title, "Local validation is available for Groovy (.js) and Calc script (.csc) rules.");
        return;
    }
    auto cfg = connectionOfActiveTab();
    if (!cfg) cfg = ConfigStore::getActive();
    auto issues = validateScript(cfg, getScintillaText(), script);
    if (issues.empty()) {
        showInfo(title, "No problems found in " + script.fileName + "." +
                            (script.isTemplate ? "\n\n(Template: functions and prompts were checked; block "
                                                 "structure is not, as templates are fragments.)"
                                               : ""));
        return;
    }
    ValidationDecision d = showValidationDialog(false, script.fileName, issues);
    handleValidationDecision(d, script.kind);
}

void cmdDimensionNavigator() {
    auto cfg = connectionForTab();
    if (!cfg) return;
    openDimensionNavigator(*cfg);
}

void cmdOpenSettings() { showSettingsDialog(); }
void cmdAbout() { showAboutDialog(); }

void cmdSwitchConnection() {
    auto all = ConfigStore::getAll();
    if (all.empty()) {
        showInfo(PluginName, "No connection settings found.\nPlease use 'Configure EPM Connection' to add one.");
        return;
    }
    auto active = ConfigStore::getActive();
    std::vector<std::string> buttons;
    for (const ConnectionConfig& c : all) {
        std::string label = displayName(c);
        if (active && ConfigStore::sameFolder(active->localFolderPath, c.localFolderPath)) label += "  ✓";
        buttons.push_back(label);
        if (buttons.size() == 8) break;   // NSAlert practical limit
    }
    buttons.push_back("Cancel");
    int choice = askChoice("Switch Connection", "Make this the active connection:", buttons);
    if (choice < 0 || choice >= (int)all.size()) return;
    ConfigStore::setActive(all[(size_t)choice].localFolderPath);
    updateStatusBar();
}

// ---- comment commands (CommentCommands.cs; own menu items on macOS) --------

static bool isCalcScriptBuffer() {
    if (!PluginSettings::current().handleCalcScriptComments) return false;
    intptr_t lang = 0;
    sendNpp(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&lang);
    if (lang != 15 /* L_USER */) return false;
    return ieq(nppString(NPPM_GETEXTPART, 260), ".csc");
}

static const char* kOpen = "/*";
static const char* kClose = "*/";

static bool isWrapped(const std::string& s) {
    std::string t = trimEnd(s);
    return t.size() >= 4 && startsWith(t, kOpen) && endsWith(t, kClose);
}

static std::string unwrap(const std::string& s) {
    std::string t = trimEnd(s);
    t = t.substr(2, t.size() - 4);
    if (startsWith(t, " ")) t = t.substr(1);
    if (endsWith(t, " ")) t = t.substr(0, t.size() - 1);
    return t;
}

static std::string sciGetRange(NppHandle sci, intptr_t start, intptr_t end) {
    if (end <= start) return "";
    std::string out((size_t)(end - start) + 1, '\0');
    Sci_TextRangeFull tr;
    tr.chrg.cpMin = (Sci_Position)start;
    tr.chrg.cpMax = (Sci_Position)end;
    tr.lpstrText = out.data();
    sendSci(sci, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);
    out.resize(strlen(out.c_str()));
    return out;
}

static void sciRangeReplace(NppHandle sci, intptr_t start, intptr_t end, const std::string& text) {
    sendSci(sci, SCI_SETTARGETRANGE, (uintptr_t)start, end);
    sendSci(sci, SCI_REPLACETARGET, text.size(), (intptr_t)text.c_str());
}

enum class LineMode { Toggle, Comment, Uncomment };

static void lineComments(NppHandle sci, LineMode mode) {
    intptr_t selStart = sendSci(sci, SCI_GETSELECTIONSTART);
    intptr_t selEnd = sendSci(sci, SCI_GETSELECTIONEND);
    intptr_t first = sendSci(sci, SCI_LINEFROMPOSITION, (uintptr_t)selStart);
    intptr_t last = sendSci(sci, SCI_LINEFROMPOSITION, (uintptr_t)selEnd);
    if (last > first && sendSci(sci, SCI_POSITIONFROMLINE, (uintptr_t)last) == selEnd) last--;

    sendSci(sci, SCI_BEGINUNDOACTION);
    for (intptr_t line = last; line >= first; line--) {
        intptr_t start = sendSci(sci, SCI_POSITIONFROMLINE, (uintptr_t)line);
        intptr_t end = sendSci(sci, SCI_GETLINEENDPOSITION, (uintptr_t)line);
        std::string text = sciGetRange(sci, start, end);
        std::string body = trimStart(text, " \t");
        if (trim(body).empty()) continue;
        std::string indent = text.substr(0, text.size() - body.size());
        bool commented = isWrapped(body);
        if (mode == LineMode::Comment || (mode == LineMode::Toggle && !commented))
            sciRangeReplace(sci, start, end, indent + kOpen + " " + trimEnd(body) + " " + kClose);
        else if (commented)
            sciRangeReplace(sci, start, end, indent + unwrap(body));
    }
    sendSci(sci, SCI_ENDUNDOACTION);

    if (first != last)
        sendSci(sci, SCI_SETSEL, (uintptr_t)sendSci(sci, SCI_POSITIONFROMLINE, (uintptr_t)first),
                sendSci(sci, SCI_GETLINEENDPOSITION, (uintptr_t)last));
}

static void streamComment(NppHandle sci) {
    intptr_t start = sendSci(sci, SCI_GETSELECTIONSTART), end = sendSci(sci, SCI_GETSELECTIONEND);
    if (start == end) { lineComments(sci, LineMode::Comment); return; }
    sendSci(sci, SCI_BEGINUNDOACTION);
    sciRangeReplace(sci, end, end, std::string(" ") + kClose);
    sciRangeReplace(sci, start, start, std::string(kOpen) + " ");
    sendSci(sci, SCI_ENDUNDOACTION);
}

void cmdCommentLines() {
    if (!isCalcScriptBuffer()) {
        showInfo(PluginName, "Comment Calc Script Lines works on .csc files using the Calc Script language.");
        return;
    }
    lineComments(currentScintilla(), LineMode::Toggle);
}

void cmdUncommentLines() {
    if (!isCalcScriptBuffer()) {
        showInfo(PluginName, "Uncomment Calc Script Lines works on .csc files using the Calc Script language.");
        return;
    }
    NppHandle sci = currentScintilla();
    intptr_t start = sendSci(sci, SCI_GETSELECTIONSTART), end = sendSci(sci, SCI_GETSELECTIONEND);
    if (start == end) { lineComments(sci, LineMode::Uncomment); return; }
    std::string text = sciGetRange(sci, start, end);
    std::string trimmed = trim(text);
    if (!isWrapped(trimmed)) { lineComments(sci, LineMode::Uncomment); return; }
    size_t lead = text.size() - trimStart(text).size();
    size_t trail = text.size() - trimEnd(text).size();
    std::string result = text.substr(0, lead) + unwrap(trimmed) + text.substr(text.size() - trail);
    sendSci(sci, SCI_BEGINUNDOACTION);
    sciRangeReplace(sci, start, end, result);
    sendSci(sci, SCI_ENDUNDOACTION);
}

void cmdBlockComment() {
    if (!isCalcScriptBuffer()) {
        showInfo(PluginName, "Block Comment Calc Script works on .csc files using the Calc Script language.");
        return;
    }
    streamComment(currentScintilla());
}

} // namespace csp
