// Port of Epm/RuleSet.cs. Section order follows the C# file.
#include "RuleSet.h"
#include "GraphicalRule.h"
#include "PackageBuilder.h"
#include "PathConstants.h"

#include <algorithm>

namespace cse {
namespace RuleSet {

using xml::Node;
using xml::NodePtr;
using xml::Document;

// ---------------------------------------------------------------- fields

namespace {

struct Field {
    const char* key;
    const char* prop;
    bool isBool;
    bool onlyWhenSet;
};

const Field RuleSetFields[] = {
    {"Description",     "description",   false, false},
    {"Merge variables", "mergeVars",     true,  false},
    {"Run in parallel", "parallel",      true,  false},
    {"Display label",   "display_label", false, true},
};
const char* RuleSetHidden[] = {"application", "seeded"};

const Field VariableFields[] = {
    {"Hidden",                "hidden",             true,  false},
    {"Value",                 "value",              false, false},
    {"Use as override value", "useAsOverrideValue", true,  false},
    {"Validation value",      "validation_value",   false, false},
};
const char* VariableHidden[] =
    {"application", "plantype", "rule_name", "rule", "seq", "seq_index", "type", "hasvalue"};

std::vector<NodePtr> props(const NodePtr& e) { return e->elements("property"); }
NodePtr propElement(const NodePtr& e, const std::string& name) {
    for (const NodePtr& p : props(e))
        if (p->attrOr("name") == name) return p;
    return nullptr;
}
std::string prop(const NodePtr& e, const std::string& name) {
    NodePtr p = propElement(e, name);
    return p ? p->value() : "";
}
std::string effective(const NodePtr& owner, const Field& f) {
    NodePtr p = propElement(owner, f.prop);
    if (p) return p->value();
    return f.isBool ? "false" : "";
}
void setProp(const NodePtr& owner, const std::string& name, const std::string& value, bool removeWhenEmpty) {
    NodePtr p = propElement(owner, name);
    if (removeWhenEmpty && value.empty()) {
        if (p) p->remove();
        return;
    }
    if (p) { p->setValue(value); return; }

    p = Node::makeElement("property");
    p->setAttr("name", name);
    p->setValue(value);
    NodePtr after;
    for (const NodePtr& x : props(owner))
        if (x->attrOr("name") < name) after = x;
    if (after) after->addAfterSelf(p);
    else if (!props(owner).empty()) props(owner)[0]->addBeforeSelf(p);
    else owner->addFirst(p);
}

std::vector<NodePtr> steps(const NodePtr& rs) {
    std::vector<NodePtr> out = rs->elements("step");
    std::stable_sort(out.begin(), out.end(), [](const NodePtr& a, const NodePtr& b) {
        auto seqOf = [](const NodePtr& s) {
            int n;
            return tryParseInt(s->attrOr("seq"), n) ? n : INT32_MAX;
        };
        return seqOf(a) < seqOf(b);
    });
    return out;
}

std::vector<NodePtr> rulesOf(const Document& doc) {
    if (!doc.root) return {};
    NodePtr rules = doc.root->element("rules");
    return rules ? rules->elements("rule") : std::vector<NodePtr>{};
}

std::string stepDisplayName(const Document& doc, const NodePtr& step) {
    std::string name = step->attrOr("name");
    std::string section = step->attrOr("type") == "ruleset" ? "rulesets" : "rules";
    if (doc.root)
        if (NodePtr sec = doc.root->element(section))
            for (const NodePtr& e : sec->elements())
                if (ieq(e->attrOr("name"), name)) return e->attrOr("name");
    return name;
}

std::function<std::string(const std::string&)> ruleNamer(const Document& doc) {
    auto names = std::make_shared<std::map<std::string, std::string>>();
    for (const NodePtr& r : rulesOf(doc)) {
        std::string id = r->attrOr("id");
        if (!names->count(id)) (*names)[id] = r->attrOr("name");
    }
    return [names](const std::string& id) {
        auto it = names->find(id);
        return it != names->end() ? it->second : "#" + id;
    };
}

std::string variableKey(const NodePtr& v, const std::function<std::string(const std::string&)>& ruleName) {
    NodePtr rule = propElement(v, "rule");
    return v->attrOr("name") + "|" + prop(v, "application") + "|" + prop(v, "plantype") + "|" +
           prop(v, "scope") + "|" + (rule ? ruleName(rule->value()) : "");
}

std::string showValue(const std::string& v) { return v.empty() ? "(none)" : v; }

std::string problemsText(const std::vector<std::string>& problems) {
    return "The RuleSet can't be deployed:\n\n• " + join(problems, "\n• ");
}

// "Key = value" rows: the fields (padded), then other shown properties.
std::vector<std::string> rows(const NodePtr& owner, const Field* fields, size_t fieldCount,
                              const char* const* hidden, size_t hiddenCount) {
    std::vector<std::pair<std::string, std::string>> rowsOut;
    for (size_t k = 0; k < fieldCount; k++) {
        const Field& f = fields[k];
        if (f.onlyWhenSet && !propElement(owner, f.prop)) continue;
        rowsOut.emplace_back(f.key, effective(owner, f));
    }
    for (const NodePtr& p : props(owner)) {
        std::string n = p->attrOr("name");
        bool skip = false;
        for (size_t k = 0; k < hiddenCount; k++)
            if (n == hidden[k]) { skip = true; break; }
        for (size_t k = 0; !skip && k < fieldCount; k++)
            if (n == fields[k].prop) skip = true;
        if (skip) continue;
        rowsOut.emplace_back(n, p->value());
    }
    size_t width = 0;
    for (const auto& r : rowsOut) width = std::max(width, r.first.size());
    std::vector<std::string> out;
    for (const auto& r : rowsOut) {
        std::string key = r.first;
        key.resize(width, ' ');
        out.push_back(trimEnd(key + " = " + r.second));
    }
    return out;
}

// One [section] per variable: its name, or "name · rule" when the name repeats.
std::vector<std::pair<std::string, NodePtr>> variableSections(const NodePtr& rs) {
    std::vector<NodePtr> refs;
    if (NodePtr vr = rs->element("variable_references"))
        refs = vr->elements("variable_reference");
    ISet used{"RuleSet"};
    std::vector<std::pair<std::string, NodePtr>> result;
    for (const NodePtr& r : refs) {
        std::string name = r->attrOr("name");
        int sameName = 0;
        for (const NodePtr& x : refs)
            if (ieq(x->attrOr("name"), name)) sameName++;
        std::string section = sameName > 1 ? name + " · " + prop(r, "rule_name") : name;
        std::string unique = section;
        for (int i = 2; !used.insert(unique).second; i++)
            unique = section + " #" + std::to_string(i);
        result.emplace_back(unique, r);
    }
    return result;
}

void applyRows(const NodePtr& owner, const std::vector<std::pair<std::string, std::string>>& iniRows,
               const Field* fields, size_t fieldCount, const char* const* hidden, size_t hiddenCount,
               const std::string& section, std::vector<std::string>& changes,
               std::vector<std::string>& problems, const std::string& fileName) {
    // Allowed: the fields, and the other properties the element already has.
    std::vector<std::string> raw;
    for (const NodePtr& p : props(owner)) {
        std::string n = p->attrOr("name");
        bool skip = false;
        for (size_t k = 0; k < hiddenCount; k++)
            if (n == hidden[k]) { skip = true; break; }
        for (size_t k = 0; !skip && k < fieldCount; k++)
            if (n == fields[k].prop) skip = true;
        if (!skip) raw.push_back(n);
    }
    std::vector<std::string> expectedList;
    for (size_t k = 0; k < fieldCount; k++) {
        const Field& f = fields[k];
        if (f.onlyWhenSet && !propElement(owner, f.prop)) continue;
        expectedList.push_back(f.key);
    }
    for (const std::string& n : raw) expectedList.push_back(n);
    std::string expected = join(expectedList, ", ");

    {
        std::map<std::string, int, ILess> counts;
        for (const auto& r : iniRows)
            if (++counts[r.first] == 2)
                problems.push_back(fileName + " [" + section + "]: '" + r.first + "' appears more than once.");
    }

    for (const auto& row : iniRows) {
        const Field* f = nullptr;
        for (size_t k = 0; k < fieldCount; k++)
            if (ieq(fields[k].key, row.first)) { f = &fields[k]; break; }
        if (f && f->onlyWhenSet && !propElement(owner, f->prop)) f = nullptr;
        std::string propName;
        if (f) propName = f->prop;
        else
            for (const std::string& n : raw)
                if (ieq(n, row.first)) { propName = n; break; }
        if (propName.empty()) {
            problems.push_back(fileName + " [" + section + "]: unknown key '" + row.first +
                               "' (expected " + expected + ").");
            continue;
        }

        std::string value = trim(row.second);
        if (f && f->isBool) {
            if (!ieq(value, "true") && !ieq(value, "false")) {
                problems.push_back(fileName + " [" + section + "]: " + row.first +
                                   " must be true or false, not '" + row.second + "'.");
                continue;
            }
            value = lower(value);
        }

        std::string before = f ? effective(owner, *f)
                               : (propElement(owner, propName) ? propElement(owner, propName)->value() : "");
        if (value == before) continue;
        setProp(owner, propName, value, f != nullptr && !f->isBool);
        changes.push_back("[" + section + "] " + (f ? f->key : propName.c_str()) + ": " +
                          showValue(before) + " → " + showValue(value));
    }
}

} // namespace

// ---------------------------------------------------------------- paths

bool isRuleSetIni(const std::string& path) {
    return !path.empty() && iendsWith(path, IniSuffix);
}

std::string pulledPath(const std::string& localFolder, const std::string& app, const std::string& name) {
    return pathJoin(pathJoin(localFolder, PathConstants::CalcManagerDirName, "CALC-Calculation Manager", "resource"),
                    pathJoin(PathConstants::PlanningDirName, app, FolderName),
                    PathConstants::toFileName(name));
}

std::pair<std::string, std::string> parseIniPath(const std::string& path) {
    std::string dir = dirName(path);
    std::string file = fileName(path);
    if (!isRuleSetIni(file) || !ieq(fileName(dir), FolderName))
        throw EpmException("'" + file + "' is not a RuleSet file (…/Planning/{application}/RuleSets/{name}" +
                           IniSuffix + ").");
    std::string app = fileName(dirName(dir));
    std::string name = PathConstants::fromFileName(file.substr(0, file.size() - strlen(IniSuffix)));
    return {app, name};
}

NodePtr definition(const Document& doc, const std::string& name) {
    if (!doc.root) return nullptr;
    NodePtr rulesets = doc.root->element("rulesets");
    if (!rulesets) return nullptr;
    for (const NodePtr& r : rulesets->elements("ruleset"))
        if (ieq(r->attrOr("name"), name)) return r;
    return nullptr;
}

// ---------------------------------------------------------------- pull: definition → .ini

std::string toIni(const Document& doc, const std::string& name) {
    NodePtr rs = definition(doc, name);
    if (!rs) throw EpmException("the file has no RuleSet '" + name + "'.");
    std::string realName = rs->attrOr("name");
    std::vector<std::string> lines{
        "; " + realName + " — RuleSet · " + prop(rs, "application"),
        "; A RuleSet runs existing rules: edit them in their own files. Here you change the RuleSet's",
        "; settings and its runtime prompts. Which rules it runs, and their order, change in",
        "; Calculation Manager.",
        "; Deploy (from this file) puts the RuleSet together from the deployed version of each rule it",
        "; runs and sends it to Calculation Manager only: deploy it to Planning from Calculation Manager.",
        ";",
        std::string("; Runs, in this order") + (prop(rs, "parallel") == "true" ? " (in parallel)" : "") + ":",
    };
    for (const NodePtr& step : steps(rs)) {
        bool isSet = step->attrOr("type") == "ruleset";
        std::string pt = prop(step, "plantype");
        std::string seq = step->attrOr("seq");
        std::string seqPadded = seq;
        while (seqPadded.size() < 3) seqPadded = " " + seqPadded;
        std::string kind = isSet ? "RuleSet" : "Rule   ";
        lines.push_back(";  " + seqPadded + "  " + kind + "  " + stepDisplayName(doc, step) +
                        (pt.empty() ? "" : "  · " + pt));
    }
    lines.push_back("");
    lines.push_back("[RuleSet]");
    for (const std::string& r : rows(rs, RuleSetFields, 4, RuleSetHidden, 2)) lines.push_back(r);
    lines.push_back("");

    auto sections = variableSections(rs);
    if (!sections.empty()) {
        lines.push_back("; Runtime prompts. Hidden, Use as override value: true or false. Value, Validation value: as");
        lines.push_back("; Calculation Manager shows them (member names in \"quotes\"); empty = none.");
        lines.push_back("");
    }
    for (const auto& sec : sections) {
        lines.push_back("[" + sec.first + "]");
        std::string pt = prop(sec.second, "plantype");
        lines.push_back("; Scope: " + (pt.empty() ? std::string("Application") : "Cube " + pt) +
                        " · from rule " + prop(sec.second, "rule_name"));
        for (const std::string& r : rows(sec.second, VariableFields, 4, VariableHidden, 8)) lines.push_back(r);
        lines.push_back("");
    }
    return join(lines, "\n");
}

// ---------------------------------------------------------------- deploy: .ini → definition

std::vector<std::string> applyIni(const NodePtr& rs, const std::string& iniText, const std::string& fileName) {
    GraphicalRule::IniSections ini;
    try {
        ini = GraphicalRule::parseIni(iniText);
    } catch (const FormatError& ex) {
        throw EpmException(fileName + ": " + ex.what());
    }

    std::vector<std::string> problems, changes;
    auto sections = variableSections(rs);
    ISet known{"RuleSet"};
    for (const auto& s : sections) known.insert(s.first);
    for (const auto& sec : ini)
        if (!known.count(sec.first))
            problems.push_back(fileName + ": [" + sec.first +
                               "] is not a runtime prompt of this RuleSet (they come from its rules; "
                               "change them in Calculation Manager).");

    if (const auto* setRows = GraphicalRule::iniSection(ini, "RuleSet"))
        applyRows(rs, *setRows, RuleSetFields, 4, RuleSetHidden, 2, "RuleSet", changes, problems, fileName);
    else
        problems.push_back(fileName + ": section [RuleSet] is missing.");

    for (const auto& sec : sections) {
        if (const auto* secRows = GraphicalRule::iniSection(ini, sec.first))
            applyRows(sec.second, *secRows, VariableFields, 4, VariableHidden, 8,
                      sec.first, changes, problems, fileName);
        else
            problems.push_back(fileName + ": section [" + sec.first + "] is missing (restore it, or pull again).");
    }

    if (!problems.empty()) throw EpmException(problemsText(problems));
    std::vector<std::string> out;
    for (const std::string& c : changes) out.push_back(fileName + " " + c);
    return out;
}

// ---------------------------------------------------------------- deploy: putting it together

namespace {

struct Member {
    std::string name, planType, newId;
    NodePtr rule;
    std::shared_ptr<Document> source;
};
struct SetDef {
    std::string name, newId;
    NodePtr def;
    std::shared_ptr<Document> source;
};

std::string planTypeOf(const NodePtr& rule, const std::string& fallback) {
    std::string pt = prop(rule, "plantype");
    return pt.empty() ? fallback : pt;
}

NodePtr deployObject(const Document& src, const std::string& objType, const std::string& name) {
    if (!src.root) return nullptr;
    NodePtr list = src.root->element("deployobjects");
    if (!list) return nullptr;
    for (const NodePtr& d : list->elements("deployobject"))
        if (d->attrOr("obj_type") == objType && ieq(d->attrOr("name"), name)) return d;
    return nullptr;
}

// A rule with saved changes that aren't deployed: the RuleSet gets its deployed version.
void noteUndeployed(const std::string& appDir, const Member& m, const std::string& deployedPath,
                    std::vector<std::string>& notes) {
    try {
        if (appDir.empty() || !fileExists(deployedPath)) return;
        std::string rulesDir = pathJoin(appDir, m.planType, "Rules");
        std::string file;
        for (const char* ext : {".csc", ".js"}) {
            std::string candidate = pathJoin(rulesDir, PathConstants::toFileName(m.name) + ext);
            if (fileExists(candidate)) { file = candidate; break; }
        }
        if (file.empty()) return;
        if (PackageBuilder::hasUndeployedChanges(readFileOr(file, ""), readFileOr(deployedPath, "")))
            notes.push_back("'" + m.name + "' has saved changes that aren't deployed: the RuleSet runs its deployed version.");
    } catch (...) { /* only a note */ }
}

} // namespace

Assembled assemble(const std::string& localFolder, const std::string& app,
                   const std::string& name, const std::string& iniFolder) {
    Assembled result;
    std::vector<std::string> problems;
    std::vector<SetDef> sets;
    std::vector<Member> members;
    std::string appDir = dirName(iniFolder);

    auto findMember = [&](const std::string& ruleName, const std::string* pt) -> Member* {
        for (Member& m : members)
            if (ieq(m.name, ruleName) && (!pt || ieq(m.planType, *pt))) return &m;
        return nullptr;
    };

    std::function<void(const std::string&, const std::string&, std::shared_ptr<Document>, NodePtr, const std::string*)> addRule =
        [&](const std::string& ruleName, const std::string& pt, std::shared_ptr<Document> embeddedIn,
            NodePtr embedded, const std::string* calledBy) {
            if (findMember(ruleName, &pt)) return;
            std::string path = PackageBuilder::getDeployedRulePath(localFolder, app, pt, ruleName);
            std::shared_ptr<Document> src;
            NodePtr rule;
            if (fileExists(path)) {
                auto text = readFile(path);
                if (text) {
                    src = std::make_shared<Document>(Document::parse(*text));
                    if (src->root)
                        for (const NodePtr& r : rulesOf(*src))
                            if (ieq(r->attrOr("name"), ruleName)) { rule = r; break; }
                }
            }
            if (!rule) {
                src = embeddedIn;
                rule = embedded;
            }
            if (!rule) {
                problems.push_back("Rule '" + ruleName + "' (" + pt + ") isn't in the last pull — pull again.");
                return;
            }

            Member m;
            m.name = rule->attrOr("name");
            m.planType = pt;
            m.rule = rule;
            m.source = src;
            members.push_back(m);
            result.rules.push_back(m.name + " (" + pt + ")" + (calledBy ? " — called by " + *calledBy : ""));
            if (src != embeddedIn || embeddedIn == nullptr)
                noteUndeployed(appDir, m, path, result.notes);

            std::string myName = m.name;
            for (const NodePtr& other : rulesOf(*src)) {
                if (other == rule) continue;
                addRule(other->attrOr("name"), planTypeOf(other, pt), src, other, &myName);
            }
        };

    std::function<void(const std::string&)> addSet = [&](const std::string& setName) {
        for (const SetDef& s : sets)
            if (ieq(s.name, setName)) return;
        std::string pulled = pulledPath(localFolder, app, setName);
        if (!fileExists(pulled)) {
            problems.push_back("RuleSet '" + setName + "' isn't in the last pull — pull again.");
            return;
        }
        auto text = readFile(pulled);
        auto src = std::make_shared<Document>(text ? Document::parse(*text) : Document{});
        NodePtr def = src->root ? definition(*src, setName) : nullptr;
        if (!def) {
            problems.push_back("RuleSet '" + setName + "': its pulled file has no definition — pull again.");
            return;
        }
        SetDef set;
        set.name = def->attrOr("name");
        set.def = def->clone();
        set.source = src;
        sets.push_back(set);
        result.ruleSets.push_back(set.name);

        std::string ini = pathJoin(iniFolder, PathConstants::toFileName(set.name) + IniSuffix);
        if (fileExists(ini)) {
            try {
                std::vector<std::string> changes = applyIni(sets.back().def, readFileOr(ini, ""), fileName(ini));
                result.changes.insert(result.changes.end(), changes.begin(), changes.end());
            } catch (const EpmException& ex) {
                std::string msg = ex.what();
                msg = replaceAll(msg, problemsText({}), "");
                msg = replaceAll(msg, "\n• ", "\n  ");
                problems.push_back(msg);
            }
        } else {
            result.notes.push_back(fileName(ini) + " wasn't found: '" + set.name +
                                   "' keeps the settings of the last pull.");
        }

        for (const NodePtr& step : steps(sets.back().def)) {
            std::string stepName = step->attrOr("name");
            if (step->attrOr("type") == "ruleset") {
                addSet(stepName);
                continue;
            }
            std::string stepApp = prop(step, "application");
            if (!stepApp.empty() && !ieq(stepApp, app)) {
                problems.push_back("'" + set.name + "' runs '" + stepName + "' of application " + stepApp +
                                   "; only rules of " + app + " can be put together here.");
                continue;
            }
            addRule(stepName, prop(step, "plantype"), nullptr, nullptr, nullptr);
        }
    };

    addSet(name);
    if (!problems.empty()) throw EpmException(problemsText(problems));

    // ---- New ids ----
    for (size_t i = 0; i < members.size(); i++) members[i].newId = std::to_string(i + 1);
    for (size_t i = 0; i < sets.size(); i++) sets[i].newId = std::to_string(i + 1);

    auto newRuleId = [&](const std::shared_ptr<Document>& src, const std::string& oldId) -> std::string {
        NodePtr r;
        for (const NodePtr& x : rulesOf(*src))
            if (x->attrOr("id") == oldId) { r = x; break; }
        if (!r) return oldId;
        std::string rName = r->attrOr("name");
        std::string rPt = planTypeOf(r, "");
        Member* m = findMember(rName, rPt.empty() ? nullptr : &rPt);
        if (!m) m = findMember(rName, nullptr);
        return m ? m->newId : oldId;
    };

    // ---- Variables ----
    std::vector<NodePtr> variables;
    std::map<std::string, std::string, ILess> idByKey;
    std::map<const Document*, IMap> maps;

    std::function<std::string(const std::shared_ptr<Document>&, const std::string&)> newVarId;
    auto remapRuleProperty = [&](const NodePtr& e, const std::shared_ptr<Document>& src) {
        NodePtr p = propElement(e, "rule");
        if (p) p->setValue(newRuleId(src, p->value()));
    };
    newVarId = [&](const std::shared_ptr<Document>& src, const std::string& oldId) -> std::string {
        IMap& map = maps[src.get()];
        auto hit = map.find(oldId);
        if (hit != map.end()) return hit->second;
        NodePtr v;
        if (src->root)
            if (NodePtr vars = src->root->element("variables"))
                for (const NodePtr& x : vars->elements())
                    if (x->attrOr("id") == oldId) { v = x; break; }
        if (!v) return oldId;   // dangling in EPM's own file too
        std::string key = variableKey(v, ruleNamer(*src));
        std::string id;
        auto kit = idByKey.find(key);
        if (kit != idByKey.end()) id = kit->second;
        else {
            id = std::to_string(variables.size() + 1);
            NodePtr copy = v->clone();
            copy->setAttr("id", id);
            remapRuleProperty(copy, src);
            variables.push_back(copy);
            idByKey[key] = id;
        }
        map[oldId] = id;
        return id;
    };
    auto remapVariables = [&](const NodePtr& el, const std::shared_ptr<Document>& src) {
        for (const NodePtr& vr : el->descendantsAndSelf()) {
            if (vr->name != "variable_reference") continue;
            vr->setAttr("id", newVarId(src, vr->attrOr("id")));
            remapRuleProperty(vr, src);
        }
    };

    for (const Member& m : members)
        if (m.source->root)
            if (NodePtr vars = m.source->root->element("variables"))
                for (const NodePtr& v : vars->elements())
                    newVarId(m.source, v->attrOr("id"));

    // ---- Templates, rules, deploy objects ----
    std::vector<NodePtr> rules, templates, deployObjects;
    std::map<std::string, std::string, ILess> templateId;
    ISet deployKeys;

    auto addDeployObject = [&](const NodePtr& d, const std::string& objId) {
        if (!d) return;
        std::string key = d->attrOr("obj_type") + "|" + d->attrOr("name") + "|" + d->attrOr("plantype");
        if (!deployKeys.insert(key).second) return;
        NodePtr copy = d->clone();
        copy->setAttr("obj_id", objId);
        deployObjects.push_back(copy);
    };

    for (const Member& m : members) {
        if (!m.source->root) continue;
        NodePtr tmpls = m.source->root->element("templates");
        if (!tmpls) continue;
        for (const NodePtr& t : tmpls->elements("template")) {
            std::string tName = t->attrOr("name");
            if (templateId.count(tName)) continue;
            std::string tid = std::to_string(templates.size() + 1);
            templateId[tName] = tid;
            NodePtr copy = t->clone();
            copy->setAttr("id", tid);
            templates.push_back(copy);
            remapVariables(copy, m.source);
        }
    }
    auto remapTemplates = [&](const NodePtr& el) {
        for (const NodePtr& tr : el->descendantsAndSelf()) {
            if (tr->name != "template_ref") continue;
            auto it = templateId.find(tr->attrOr("name"));
            if (it != templateId.end()) tr->setAttr("id", it->second);
        }
    };
    for (const NodePtr& t : templates) remapTemplates(t);

    for (const Member& m : members) {
        if (m.source->root)
            if (NodePtr tmpls = m.source->root->element("templates"))
                for (const NodePtr& t : tmpls->elements("template"))
                    addDeployObject(deployObject(*m.source, "19", t->attrOr("name")),
                                    templateId[t->attrOr("name")]);
        NodePtr rule = m.rule->clone();
        rule->setAttr("id", m.newId);
        remapVariables(rule, m.source);
        remapTemplates(rule);
        rules.push_back(rule);
        addDeployObject(deployObject(*m.source, "1", m.name), m.newId);
    }

    // ---- RuleSet definitions ----
    std::vector<NodePtr> definitions;
    for (const SetDef& s : sets) {
        NodePtr def = s.def->clone();
        def->setAttr("id", s.newId);
        remapVariables(def, s.source);
        for (const NodePtr& step : def->elements("step")) {
            std::string stepName = step->attrOr("name");
            std::string id;
            if (step->attrOr("type") == "ruleset") {
                for (const SetDef& x : sets)
                    if (ieq(x.name, stepName)) { id = x.newId; break; }
            } else {
                std::string pt = prop(step, "plantype");
                Member* m = findMember(stepName, &pt);
                if (m) id = m->newId;
            }
            step->setAttr("id", id);
        }
        definitions.push_back(def);
        addDeployObject(deployObject(*s.source, "2", s.name), s.newId);
    }

    // ---- Document, sorted like EPM's exports ----
    auto sorted = [](const char* section, std::vector<NodePtr> items) {
        std::stable_sort(items.begin(), items.end(), [](const NodePtr& a, const NodePtr& b) {
            return icompare(a->attrOr("name"), b->attrOr("name")) < 0;
        });
        NodePtr el = Node::makeElement(section);
        for (const NodePtr& i : items) el->add(i);
        return el;
    };
    NodePtr root = Node::makeElement("HBRRepo");
    NodePtr varsEl = Node::makeElement("variables");
    for (const NodePtr& v : variables) varsEl->add(v);
    root->add(varsEl);
    root->add(sorted("rulesets", definitions));
    root->add(sorted("rules", rules));
    root->add(Node::makeElement("components"));
    NodePtr dobjs = Node::makeElement("deployobjects");
    for (const NodePtr& d : deployObjects) dobjs->add(d);
    root->add(dobjs);
    root->add(sorted("templates", templates));

    result.doc.root = root;
    result.xmlText = xml::rulewriter::calc(root);
    return result;
}

// ---------------------------------------------------------------- differences

namespace {

std::map<std::string, std::string> canonical(const Document& doc) {
    std::map<std::string, std::string> result;
    NodePtr root = doc.root;
    if (!root) return result;

    auto ruleName = ruleNamer(doc);
    IMap varKey;
    if (NodePtr vars = root->element("variables"))
        for (const NodePtr& v : vars->elements()) {
            std::string id = v->attrOr("id");
            if (!varKey.count(id)) varKey[id] = variableKey(v, ruleName);
        }

    auto clean = [&](const NodePtr& e, bool withSteps) {
        NodePtr c = e->clone();
        c->removeAttr("id");
        for (const NodePtr& vr : c->descendantsAndSelf()) {
            if (vr->name == "variable_reference" || vr->name == "variable") {
                if (vr->name == "variable_reference") {
                    std::string id = vr->attrOr("id");
                    auto it = varKey.find(id);
                    vr->setAttr("id", it != varKey.end() ? it->second : "?" + id);
                }
                NodePtr rp = propElement(vr, "rule");
                if (rp) rp->setValue(ruleName(rp->value()));
            }
        }
        for (const NodePtr& tr : c->descendants("template_ref")) tr->removeAttr("id");
        if (withSteps)
            for (const NodePtr& s : c->elements("step")) {
                s->removeAttr("id");
                s->setAttr("name", upper(s->attrOr("name")));
            }
        return c->toCompactString();
    };

    if (NodePtr vars = root->element("variables"))
        for (const NodePtr& v : vars->elements())
            result["variable '" + variableKey(v, ruleName) + "'"] = clean(v, false);
    if (NodePtr rules = root->element("rules"))
        for (const NodePtr& r : rules->elements("rule"))
            result["rule '" + r->attrOr("name") + "'"] = clean(r, false);
    if (NodePtr templates = root->element("templates"))
        for (const NodePtr& t : templates->elements("template"))
            result["template '" + t->attrOr("name") + "'"] = clean(t, false);
    if (NodePtr rulesets = root->element("rulesets"))
        for (const NodePtr& s : rulesets->elements("ruleset"))
            result["RuleSet '" + s->attrOr("name") + "'"] = clean(s, true);
    if (NodePtr dobjs = root->element("deployobjects"))
        for (const NodePtr& d : dobjs->elements("deployobject")) {
            NodePtr c = d->clone();
            c->removeAttr("obj_id");
            result["deploy object " + d->attrOr("obj_type") + " '" + d->attrOr("name") + "' " +
                   d->attrOr("plantype")] = c->toCompactString();
        }
    return result;
}

} // namespace

std::vector<std::string> differences(const Document& a, const Document& b) {
    auto ca = canonical(a);
    auto cb = canonical(b);
    std::set<std::string> keys;
    for (const auto& kv : ca) keys.insert(kv.first);
    for (const auto& kv : cb) keys.insert(kv.first);
    std::vector<std::string> diffs;
    for (const std::string& key : keys) {
        auto inA = ca.find(key), inB = cb.find(key);
        if (inA == ca.end()) diffs.push_back(key + ": only in the second");
        else if (inB == cb.end()) diffs.push_back(key + ": only in the first");
        else if (inA->second != inB->second) diffs.push_back(key + ": changed");
    }
    return diffs;
}

} // namespace RuleSet
} // namespace cse
