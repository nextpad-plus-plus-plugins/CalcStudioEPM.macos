// Port of the Epm/ core. Section order follows EpmCore.h; each section names
// its C# source file.
#include "EpmCore.h"
#include "PathConstants.h"
#include "GraphicalRule.h"
#include "RuleSet.h"
#include "PackageBuilder.h"
#include "Ipm.h"

#include <algorithm>
#include <sys/stat.h>

namespace cse {

using xml::Node;
using xml::NodePtr;
using xml::Document;
using json::JValue;
using json::JPtr;

// ---------------------------------------------------------------- DeployMethodNames
namespace DeployMethodNames {
std::string longName(DeployMethod m) {
    return m == DeployMethod::CmAndHp
        ? "Try to Deploy also Planning Final Calculation (Limited for complex templates)"
        : "Deploy Calculation Manager Only";
}
std::string shortName(DeployMethod m) { return m == DeployMethod::CmAndHp ? "Deploy CM+HP" : "Deploy CM"; }
}

// ---------------------------------------------------------------- ReadOnlyScripts.cs
namespace ReadOnlyScripts {

std::string pulledDir(const ConnectionConfig& cfg) {
    if (trim(cfg.localFolderPath).empty()) return "";
    return pathJoin(cfg.localFolderPath, PathConstants::CalcManagerDirName);
}

int apply(const std::string& dir, bool readOnly) {
    if (dir.empty() || !dirExists(dir)) return 0;
    int changed = 0;
    auto alwaysRo = GraphicalRule::alwaysReadOnly();
    for (const std::string& file : listFilesRecursive(dir)) {
        if (!readOnly && alwaysRo(file)) continue;
        if (isReadOnly(file) == readOnly) continue;
        if (setReadOnly(file, readOnly)) changed++;
    }
    return changed;
}

static bool kept(const std::vector<std::string>& keep, const std::string& path) {
    std::string full = trimEnd(fullPath(path), "/");
    for (const std::string& k : keep)
        if (ieq(trimEnd(fullPath(k), "/"), full)) return true;
    return false;
}

void clearDirectory(const std::string& dir, const std::vector<std::string>& keep) {
    if (!dirExists(dir)) return;
    for (const std::string& sub : listDirs(dir))
        if (!kept(keep, sub)) deleteDirectory(sub);
    for (const std::string& file : listFiles(dir)) {
        if (kept(keep, file)) continue;
        deleteFile(file);
    }
}

void clearFiles(const std::string& dir, const std::vector<std::string>& keep) {
    if (!dirExists(dir)) return;
    ISet keptSet;
    for (const std::string& k : keep) keptSet.insert(fullPath(k));
    for (const std::string& file : listFilesRecursive(dir)) {
        if (keptSet.count(fullPath(file))) continue;
        deleteFile(file);
    }
}

int deleteEmptyFolders(const std::string& dir) {
    if (!dirExists(dir)) return 0;
    int deleted = 0;
    for (const std::string& sub : listDirs(dir)) {
        deleted += deleteEmptyFolders(sub);
        if (listFiles(sub).empty() && listDirs(sub).empty()) {
            if (deleteTree(sub)) deleted++;
        }
    }
    return deleted;
}

void deleteDirectory(const std::string& dir) {
    if (!dirExists(dir)) return;
    apply(dir, false);
    deleteTree(dir);
}

} // namespace ReadOnlyScripts

// ---------------------------------------------------------------- VariableDictionary.cs

std::string VariableEntry::labelFor(const std::string& type) {
    static const std::pair<const char*, const char*> labels[] = {
        {"member", "Member"}, {"members", "Members"}, {"str", "String"},
        {"str_as_num", "Numeric string"}, {"integer", "Integer"},
        {"percent", "Percent"}, {"date_as_num", "Date"},
    };
    for (const auto& kv : labels)
        if (ieq(type, kv.first)) return kv.second;
    return type;
}
std::string VariableEntry::typeLabel() const { return labelFor(type); }
const VariableSample* VariableEntry::sampleFor(const std::string& planType) const {
    for (const VariableSample& s : samples)
        if (ieq(s.planType, planType)) return &s;
    return samples.empty() ? nullptr : &samples[0];
}

const VariableEntry* VariableDictionary::find(const std::string& name) const {
    for (const VariableEntry& v : variables)
        if (ieq(v.name, name)) return &v;
    return nullptr;
}

std::string VariableDictionary::getPath(const std::string& localFolderPath) {
    return pathJoin(localFolderPath, PathConstants::CalcManagerDirName, PathConstants::VariablesFileName);
}

bool VariableDictionary::save(const std::string& localFolderPath) const {
    JPtr root = JValue::makeObject();
    root->set("GeneratedUtc", JValue::makeString(generatedUtc));
    JPtr arr = JValue::makeArray();
    for (const VariableEntry& v : variables) {
        JPtr o = JValue::makeObject();
        o->set("Name", JValue::makeString(v.name));
        o->set("Type", JValue::makeString(v.type));
        o->set("Dimension", JValue::makeString(v.dimension));
        o->set("PromptText", JValue::makeString(v.promptText));
        o->set("UsedBy", JValue::makeInt(v.usedBy));
        JPtr usedIn = JValue::makeArray();
        for (const std::string& u : v.usedIn) usedIn->push(JValue::makeString(u));
        o->set("UsedIn", usedIn);
        JPtr pts = JValue::makeArray();
        for (const std::string& p : v.planTypes) pts->push(JValue::makeString(p));
        o->set("PlanTypes", pts);
        JPtr samples = JValue::makeArray();
        for (const VariableSample& s : v.samples) {
            JPtr so = JValue::makeObject();
            so->set("PlanType", JValue::makeString(s.planType));
            so->set("DefinitionXml", JValue::makeString(s.definitionXml));
            so->set("ReferenceXml", JValue::makeString(s.referenceXml));
            samples->push(so);
        }
        o->set("Samples", samples);
        arr->push(o);
    }
    root->set("Variables", arr);
    return writeFile(getPath(localFolderPath), root->dump(true));
}

static std::string jstr(const JPtr& o, const char* key) {
    if (!o) return "";
    JPtr v = o->get(key);
    return v && v->isString() ? v->s : "";
}

std::optional<VariableDictionary> VariableDictionary::loadOrRebuild(const std::string& localFolderPath) {
    if (trim(localFolderPath).empty()) return std::nullopt;

    std::string path = getPath(localFolderPath);
    if (auto text = readFile(path)) {
        bool ok = false;
        JPtr root = JValue::parse(*text, &ok);
        if (ok && root && root->isObject()) {
            JPtr vars = root->get("Variables");
            if (vars && vars->isArray()) {
                VariableDictionary d;
                d.generatedUtc = jstr(root, "GeneratedUtc");
                for (const JPtr& o : vars->arr) {
                    if (!o || !o->isObject()) continue;
                    VariableEntry e;
                    e.name = jstr(o, "Name");
                    e.type = jstr(o, "Type");
                    e.dimension = jstr(o, "Dimension");
                    e.promptText = jstr(o, "PromptText");
                    JPtr usedBy = o->get("UsedBy");
                    e.usedBy = usedBy && usedBy->type == json::JType::Int ? (int)usedBy->i : 0;
                    if (JPtr u = o->get("UsedIn"); u && u->isArray())
                        for (const JPtr& x : u->arr) if (x && x->isString()) e.usedIn.push_back(x->s);
                    if (JPtr p = o->get("PlanTypes"); p && p->isArray())
                        for (const JPtr& x : p->arr) if (x && x->isString()) e.planTypes.push_back(x->s);
                    if (JPtr s = o->get("Samples"); s && s->isArray())
                        for (const JPtr& x : s->arr)
                            if (x && x->isObject())
                                e.samples.push_back({jstr(x, "PlanType"), jstr(x, "DefinitionXml"), jstr(x, "ReferenceXml")});
                    d.variables.push_back(std::move(e));
                }
                return d;
            }
        }
        // corrupt — rebuild below
    }

    std::string resourceDir = pathJoin(localFolderPath, PathConstants::CalcManagerDirName,
                                       "CALC-Calculation Manager", "resource");
    if (!dirExists(resourceDir)) return std::nullopt;

    VariableDictionaryBuilder builder;
    for (const std::string& file : listFilesRecursive(resourceDir))
        builder.add(file, PathConstants::fromFileName(fileName(file)));
    VariableDictionary built = builder.build();
    built.save(localFolderPath);   // read-only folder: still usable
    return built;
}

ISet VariableDictionary::referencedNames(const std::string& script, bool groovy) {
    ISet names;
    if (script.empty()) return names;
    if (!groovy) {
        for (const RxMatch& m : rxMatches(script, "\\{(\\w+)\\}"))
            names.insert(m.str(1));
        return names;
    }
    for (const RxMatch& h : rxMatches(script, "/\\*\\s*RTPS:(.*?)\\*/", rxSingleline))
        for (const RxMatch& m : rxMatches(h.str(1), "\\{(\\w+)\\}"))
            names.insert(m.str(1));
    for (const RxMatch& m : rxMatches(script, "\\brtps\\s*\\.\\s*(\\w+)"))
        names.insert(m.str(1));
    return names;
}

// ---------------------------------------------------------------- VariableDictionaryBuilder

VariableDictionaryBuilder::Acc& VariableDictionaryBuilder::accFor(const std::string& name) {
    auto it = _vars.find(name);
    if (it == _vars.end()) {
        Acc acc;
        acc.name = name;
        it = _vars.emplace(name, std::move(acc)).first;
    }
    return it->second;
}

static std::string propOfNoCase(const NodePtr& el, const std::string& propName) {
    if (!el) return "";
    for (const NodePtr& p : el->elements("property"))
        if (ieq(p->attrOr("name"), propName)) return p->value();
    return "";
}

void VariableDictionaryBuilder::add(const std::string& artifactFile, const std::string& artifactName) {
    auto text = readFile(artifactFile);
    if (!text) return;
    xml::ParseError err;
    Document doc = Document::parse(*text, &err);
    if (!doc.root) return;
    add(doc.root, artifactName);
}

void VariableDictionaryBuilder::add(const xml::NodePtr& root, const std::string& artifactName) {
    if (!root) return;

    std::vector<NodePtr> definitions;
    if (NodePtr vars = root->element("variables"))
        definitions = vars->elements("variable");
    std::vector<NodePtr> references = root->descendants("variable_reference");

    for (const NodePtr& def : definitions) {
        std::string name = def->attrOr("name");
        if (trim(name).empty()) continue;

        Acc& acc = accFor(name);
        std::string type = def->attrOr("type");
        if (!acc.typeCounts.count(type)) acc.typeOrder.push_back(type);
        acc.typeCounts[type]++;
        if (!acc.typeFirstInfoDim.count(type)) {
            acc.typeFirstInfoDim[type] = propOfNoCase(def, "dimension");
            acc.typeFirstInfoPrompt[type] = propOfNoCase(def, "prompt_text");
        }

        std::string planType = propOfNoCase(def, "plantype");
        if (!planType.empty()) acc.planTypes.insert(planType);

        if (!acc.samples.count(planType)) {
            NodePtr reference;
            for (const NodePtr& r : references)
                if (ieq(r->attrOr("name"), name)) { reference = r; break; }
            if (reference)
                acc.samples[planType] = {planType, def->toCompactString(), reference->toCompactString()};
        }
    }

    for (const NodePtr& reference : references) {
        std::string name = reference->attrOr("name");
        if (!trim(name).empty()) accFor(name).usedIn.insert(artifactName);
    }
}

VariableDictionary VariableDictionaryBuilder::build() const {
    VariableDictionary dict;
    dict.generatedUtc = utcNowFormat("%Y-%m-%dT%H:%M:%SZ");
    for (const auto& kv : _vars) {
        const Acc& a = kv.second;
        // Most common type; first-seen wins ties (Json.NET's OrderByDescending is stable).
        std::string type;
        int best = -1;
        for (const std::string& t : a.typeOrder) {
            int n = a.typeCounts.at(t);
            if (n > best) { best = n; type = t; }
        }
        VariableEntry e;
        e.name = a.name;
        e.type = type;
        auto dimIt = a.typeFirstInfoDim.find(type);
        if (dimIt != a.typeFirstInfoDim.end()) e.dimension = dimIt->second;
        auto prIt = a.typeFirstInfoPrompt.find(type);
        if (prIt != a.typeFirstInfoPrompt.end()) e.promptText = prIt->second;
        e.usedBy = (int)a.usedIn.size();
        e.usedIn.assign(a.usedIn.begin(), a.usedIn.end());
        e.planTypes.assign(a.planTypes.begin(), a.planTypes.end());
        for (const auto& s : a.samples) e.samples.push_back(s.second);
        dict.variables.push_back(std::move(e));
    }
    std::stable_sort(dict.variables.begin(), dict.variables.end(),
                     [](const VariableEntry& x, const VariableEntry& y) { return icompare(x.name, y.name) < 0; });
    return dict;
}

// ---------------------------------------------------------------- EpmMetadata.cs

std::string EpmMetadata::MemberNode::id() const {
    if (!fields || !fields->isObject()) return "";
    if (const std::string* v = fields->getString("id")) return *v;
    if (const std::string* v = fields->getString("memberId")) return *v;
    return "";
}

std::vector<const EpmMetadata::MemberNode*> EpmMetadata::DimensionInfo::childrenOf(const std::string& parent) const {
    if (!_builtChildren) {
        for (const MemberNode& n : nodes) {
            std::string key = n.parent.empty() ? name : n.parent;
            _children[key].push_back(&n);
        }
        _builtChildren = true;
    }
    auto it = _children.find(parent.empty() ? name : parent);
    return it != _children.end() ? it->second : std::vector<const MemberNode*>{};
}

std::vector<const EpmMetadata::MemberNode*> EpmMetadata::DimensionInfo::positionsOf(const std::string& member) const {
    if (!_builtPositions) {
        for (const MemberNode& n : nodes) {
            if (n.name.empty()) continue;
            _positions[n.name].push_back(&n);
        }
        _builtPositions = true;
    }
    auto it = _positions.find(member);
    return it != _positions.end() ? it->second : std::vector<const MemberNode*>{};
}

std::vector<std::string> EpmMetadata::DimensionInfo::pathOf(const MemberNode& node) const {
    std::vector<std::string> path{node.name};
    ISet seen{node.name};
    std::string p = node.parent;
    while (!p.empty() && !ieq(p, name) && !seen.count(p)) {
        seen.insert(p);
        path.insert(path.begin(), p);
        auto positions = positionsOf(p);
        p = positions.empty() ? "" : positions[0]->parent;
    }
    path.insert(path.begin(), name);
    return path;
}

const EpmMetadata::DimensionInfo* EpmMetadata::Dimensions::get(const std::string& cube, const std::string& dimension) const {
    if (!cube.empty()) {
        auto c = byCube.find(cube);
        if (c != byCube.end()) {
            auto d = c->second.find(dimension);
            if (d != c->second.end()) return &d->second;
        }
    }
    auto any = byName.find(dimension);
    return any != byName.end() ? &any->second : nullptr;
}

void EpmMetadata::Dimensions::buildUnion() {
    if (byCube.empty()) return;
    std::map<std::string, DimensionInfo, ILess> unionDims;
    std::map<std::string, ISet, ILess> seenNode;
    for (const auto& cubeKv : byCube) {
        for (const auto& dimKv : cubeKv.second) {
            const DimensionInfo& d = dimKv.second;
            DimensionInfo& u = unionDims[d.name];
            if (u.name.empty()) {
                u.name = d.name;
                u.dimType = d.dimType;
                u.fields = d.fields;
            }
            ISet& seen = seenNode[d.name];
            for (const MemberNode& n : d.nodes)
                if (seen.insert(n.name + "\x01" + n.parent).second) u.nodes.push_back(n);
            u.members.insert(u.members.end(), d.members.begin(), d.members.end());
            u.aliases.insert(u.aliases.end(), d.aliases.begin(), d.aliases.end());
        }
    }
    for (auto& kv : unionDims) {
        auto dedupe = [](std::vector<std::string>& v) {
            ISet seen;
            std::vector<std::string> out;
            for (const std::string& s : v)
                if (seen.insert(s).second) out.push_back(s);
            v = out;
        };
        dedupe(kv.second.members);
        dedupe(kv.second.aliases);
    }
    byName = std::move(unionDims);
}

std::string EpmMetadata::folder(const std::string& localFolder) {
    return pathJoin(localFolder, PathConstants::EpmDirName);
}
static std::string variablesFile(const std::string& localFolder) {
    return pathJoin(EpmMetadata::folder(localFolder), "variables_epm.json");
}
static std::string dimensionsFile(const std::string& localFolder) {
    return pathJoin(EpmMetadata::folder(localFolder), "dimensions.json");
}

void EpmMetadata::saveVariables(const std::string& localFolder, const Variables& v) {
    JPtr root = JValue::makeObject();
    root->set("PulledAt", JValue::makeString(v.pulledAt));
    JPtr sv = JValue::makeArray();
    for (const SubstitutionVariable& x : v.substitutionVariables) {
        JPtr o = JValue::makeObject();
        o->set("Name", JValue::makeString(x.name));
        o->set("Value", JValue::makeString(x.value));
        o->set("PlanType", JValue::makeString(x.planType));
        sv->push(o);
    }
    root->set("SubstitutionVariables", sv);
    JPtr uv = JValue::makeArray();
    for (const UserVariable& x : v.userVariables) {
        JPtr o = JValue::makeObject();
        o->set("Name", JValue::makeString(x.name));
        o->set("Dimension", JValue::makeString(x.dimension));
        o->set("Definition", JValue::makeString(x.definition));
        uv->push(o);
    }
    root->set("UserVariables", uv);
    writeFile(variablesFile(localFolder), root->dump(false));
}

static JPtr dimInfoToJson(const EpmMetadata::DimensionInfo& d) {
    JPtr o = JValue::makeObject();
    o->set("Name", JValue::makeString(d.name));
    o->set("DimType", JValue::makeString(d.dimType));
    if (!d.density.empty()) o->set("Density", JValue::makeString(d.density));
    JPtr members = JValue::makeArray();
    for (const std::string& m : d.members) members->push(JValue::makeString(m));
    o->set("Members", members);
    JPtr aliases = JValue::makeArray();
    for (const std::string& a : d.aliases) aliases->push(JValue::makeString(a));
    o->set("Aliases", aliases);
    JPtr nodes = JValue::makeArray();
    for (const EpmMetadata::MemberNode& n : d.nodes) {
        JPtr no = JValue::makeObject();
        no->set("n", JValue::makeString(n.name));
        if (!n.alias.empty()) no->set("a", JValue::makeString(n.alias));
        no->set("p", JValue::makeString(n.parent));
        if (n.fields && n.fields->isObject() && !n.fields->obj.empty()) no->set("f", n.fields->clone());
        nodes->push(no);
    }
    o->set("Nodes", nodes);
    if (d.fields && d.fields->isObject() && !d.fields->obj.empty()) o->set("Fields", d.fields->clone());
    return o;
}

static EpmMetadata::DimensionInfo dimInfoFromJson(const JPtr& o) {
    EpmMetadata::DimensionInfo d;
    if (!o || !o->isObject()) return d;
    d.name = jstr(o, "Name");
    d.dimType = jstr(o, "DimType");
    d.density = jstr(o, "Density");
    if (JPtr m = o->get("Members"); m && m->isArray())
        for (const JPtr& x : m->arr) if (x && x->isString()) d.members.push_back(x->s);
    if (JPtr a = o->get("Aliases"); a && a->isArray())
        for (const JPtr& x : a->arr) if (x && x->isString()) d.aliases.push_back(x->s);
    if (JPtr nodes = o->get("Nodes"); nodes && nodes->isArray())
        for (const JPtr& x : nodes->arr) {
            if (!x || !x->isObject()) continue;
            EpmMetadata::MemberNode n;
            n.name = jstr(x, "n");
            n.alias = jstr(x, "a");
            n.parent = jstr(x, "p");
            if (JPtr f = x->get("f"); f && f->isObject()) n.fields = f->clone();
            d.nodes.push_back(std::move(n));
        }
    if (JPtr f = o->get("Fields"); f && f->isObject()) d.fields = f->clone();
    return d;
}

void EpmMetadata::saveDimensions(const std::string& localFolder, const Dimensions& dIn) {
    JPtr root = JValue::makeObject();
    root->set("PulledAt", JValue::makeString(dIn.pulledAt));
    JPtr cubes = JValue::makeObject();
    for (const auto& kv : dIn.cubes) {
        JPtr arr = JValue::makeArray();
        for (const std::string& dim : kv.second) arr->push(JValue::makeString(dim));
        cubes->set(kv.first, arr);
    }
    root->set("Cubes", cubes);
    JPtr byCube = JValue::makeObject();
    for (const auto& cubeKv : dIn.byCube) {
        JPtr dims = JValue::makeObject();
        for (const auto& dimKv : cubeKv.second)
            dims->set(dimKv.first, dimInfoToJson(dimKv.second));
        byCube->set(cubeKv.first, dims);
    }
    root->set("ByCube", byCube);
    writeFile(dimensionsFile(localFolder), root->dump(false));
}

std::optional<double> EpmMetadata::dimensionsPulledAt(const std::string& localFolder) {
    struct stat st;
    if (::stat(dimensionsFile(localFolder).c_str(), &st) != 0) return std::nullopt;
    return (double)st.st_mtime;
}

EpmMetadata EpmMetadata::load(const std::string& localFolder) {
    EpmMetadata m;
    if (trim(localFolder).empty()) return m;

    if (auto text = readFile(variablesFile(localFolder))) {
        bool ok = false;
        JPtr root = JValue::parse(*text, &ok);
        if (ok && root && root->isObject()) {
            auto v = std::make_shared<Variables>();
            v->pulledAt = jstr(root, "PulledAt");
            if (JPtr sv = root->get("SubstitutionVariables"); sv && sv->isArray())
                for (const JPtr& x : sv->arr)
                    if (x && x->isObject())
                        v->substitutionVariables.push_back({jstr(x, "Name"), jstr(x, "Value"), jstr(x, "PlanType")});
            if (JPtr uv = root->get("UserVariables"); uv && uv->isArray())
                for (const JPtr& x : uv->arr)
                    if (x && x->isObject())
                        v->userVariables.push_back({jstr(x, "Name"), jstr(x, "Dimension"), jstr(x, "Definition")});
            m.vars = v;
        }
    }
    if (auto text = readFile(dimensionsFile(localFolder))) {
        bool ok = false;
        JPtr root = JValue::parse(*text, &ok);
        if (ok && root && root->isObject()) {
            auto d = std::make_shared<Dimensions>();
            d->pulledAt = jstr(root, "PulledAt");
            if (JPtr cubes = root->get("Cubes"); cubes && cubes->isObject())
                for (const auto& kv : cubes->obj) {
                    std::vector<std::string> dims;
                    if (kv.second && kv.second->isArray())
                        for (const JPtr& x : kv.second->arr)
                            if (x && x->isString()) dims.push_back(x->s);
                    d->cubes[kv.first] = dims;
                }
            if (JPtr byCube = root->get("ByCube"); byCube && byCube->isObject())
                for (const auto& cubeKv : byCube->obj) {
                    if (!cubeKv.second || !cubeKv.second->isObject()) continue;
                    for (const auto& dimKv : cubeKv.second->obj)
                        d->byCube[cubeKv.first][dimKv.first] = dimInfoFromJson(dimKv.second);
                }
            // Older files kept one copy per dimension in ByName.
            if (JPtr byName = root->get("ByName"); byName && byName->isObject())
                for (const auto& kv : byName->obj)
                    d->byName[kv.first] = dimInfoFromJson(kv.second);
            d->buildUnion();
            m.dims = d;
        }
    }
    return m;
}

std::vector<std::string> EpmMetadata::dimensionsOfMember(const std::string& name, const std::string& cube) const {
    if (!hasDimensions() || name.empty()) return {};
    std::string key = !cube.empty() && dims->byCube.count(cube) ? cube : "";
    auto it = _memberIndex.find(key);
    if (it == _memberIndex.end()) {
        std::map<std::string, std::vector<std::string>, ILess> index;
        auto addName = [&](const std::string& n, const std::string& dim) {
            if (n.empty()) return;
            auto& list = index[n];
            for (const std::string& d : list)
                if (d == dim) return;
            list.push_back(dim);
        };
        if (key.empty()) {
            for (const auto& kv : dims->byName) {
                const DimensionInfo& d = kv.second;
                addName(d.name, d.name);
                for (const std::string& mem : d.members) addName(mem, d.name);
                for (const std::string& al : d.aliases) addName(al, d.name);
            }
        } else {
            for (const auto& kv : dims->byCube.at(key)) {
                const DimensionInfo& d = kv.second;
                addName(d.name, d.name);
                for (const std::string& mem : d.members) addName(mem, d.name);
                for (const std::string& al : d.aliases) addName(al, d.name);
            }
        }
        it = _memberIndex.emplace(key, std::move(index)).first;
    }
    auto hit = it->second.find(name);
    return hit != it->second.end() ? hit->second : std::vector<std::string>{};
}

std::optional<EpmMetadata::MemberHit> EpmMetadata::memberById(const std::string& id) const {
    if (!hasDimensions() || id.empty()) return std::nullopt;
    if (!_builtById) {
        for (const auto& kv : dims->byName) {
            const DimensionInfo& d = kv.second;
            for (const MemberNode& n : d.nodes) {
                std::string nid = n.id();
                if (!nid.empty() && !_byId.count(nid)) _byId[nid] = {&d, &n};
            }
        }
        _builtById = true;
    }
    auto it = _byId.find(trim(id));
    if (it == _byId.end()) return std::nullopt;
    return it->second;
}

bool EpmMetadata::hasCube(const std::string& cube) const {
    return hasDimensions() && !cube.empty() && dims->byCube.count(cube) > 0;
}
bool EpmMetadata::dimensionExists(const std::string& name) const {
    return hasDimensions() && dims->byName.count(name) > 0;
}
std::vector<EpmMetadata::SubstitutionVariable> EpmMetadata::substitutionVariablesNamed(const std::string& name) const {
    std::vector<SubstitutionVariable> out;
    if (!vars) return out;
    for (const SubstitutionVariable& v : vars->substitutionVariables)
        if (ieq(v.name, name)) out.push_back(v);
    return out;
}
const EpmMetadata::UserVariable* EpmMetadata::userVariableNamed(const std::string& name) const {
    if (!vars) return nullptr;
    for (const UserVariable& v : vars->userVariables)
        if (ieq(v.name, name)) return &v;
    return nullptr;
}

// ---------------------------------------------------------------- RtpsHeader.cs
namespace RtpsHeader {

std::vector<std::string> names(const std::string& script) {
    std::vector<std::string> out;
    RxMatch m = rxMatch(script, "/\\*\\s*RTPS:(.*?)\\*/", rxSingleline);
    if (!m.ok) return out;
    for (const RxMatch& t : rxMatches(m.str(1), "\\{(\\w+)\\}"))
        out.push_back(t.str(1));
    return out;
}

std::optional<PlanAddResult> planAdd(const std::string& script, const std::string& name, const std::string& eol) {
    RxMatch m = rxMatch(script, "/\\*\\s*RTPS:(.*?)\\*/", rxSingleline);
    if (!m.ok)
        return PlanAddResult{0, 0, "/*RTPS: {" + name + "} */" + eol};

    std::vector<std::string> tokens;
    for (const RxMatch& t : rxMatches(m.str(1), "\\{(\\w+)\\}"))
        tokens.push_back(t.str(1));
    for (const std::string& t : tokens)
        if (ieq(t, name)) return std::nullopt;

    tokens.push_back(name);
    std::string rebuilt = "/*RTPS:";
    for (const std::string& t : tokens) rebuilt += " {" + t + "}";
    rebuilt += " */";
    return PlanAddResult{m.pos(), m.end(), rebuilt};
}

} // namespace RtpsHeader

// ---------------------------------------------------------------- RuleVariableSync.cs
namespace RuleVariableSync {

static bool isNamed(const NodePtr& el, const std::string& name) {
    return ieq(el->attrOr("name"), name);
}

static std::string nextId(const NodePtr& root) {
    long long maxId = 0;
    for (const NodePtr& e : root->descendants()) {
        if (e->name != "variable" && e->name != "variable_reference") continue;
        long long n;
        if (tryParseLong(e->attrOr("id"), n) && n > maxId) maxId = n;
    }
    return std::to_string(maxId + 1);
}

static void setPropIfPresent(const NodePtr& el, const std::string& prop, const std::string& value) {
    for (const NodePtr& p : el->elements("property"))
        if (ieq(p->attrOr("name"), prop)) { p->setValue(value); return; }
}

bool apply(const Document& doc,
           const std::string& originalScript,
           const std::string& editedScript,
           const std::string& cube,
           const std::string& ruleName,
           const std::function<std::optional<VariableDictionary>()>& loadDictionary,
           const Progress& log) {
    NodePtr root = doc.root;
    if (!root) return false;
    NodePtr rules = root->element("rules");
    NodePtr rule;
    if (rules) {
        for (const NodePtr& r : rules->elements("rule"))
            if (isNamed(r, ruleName)) { rule = r; break; }
        if (!rule) {
            auto all = rules->elements("rule");
            if (!all.empty()) rule = all[0];
        }
    }
    if (!rule) return false;

    NodePtr scriptEl = rule->element("script");
    bool groovy = scriptEl && icontains(scriptEl->attrOr("type"), "groovy");

    ISet before = VariableDictionary::referencedNames(originalScript, groovy);
    ISet after  = VariableDictionary::referencedNames(editedScript, groovy);
    std::vector<std::string> added, removed;
    for (const std::string& n : after)
        if (!before.count(n)) added.push_back(n);
    for (const std::string& n : before)
        if (!after.count(n)) removed.push_back(n);
    if (added.empty() && removed.empty()) return false;

    std::string ruleId = rule->attrOr("id");
    NodePtr refsEl = rule->element("variable_references");
    bool changed = false;

    // ---- Removed ----
    for (const std::string& name : removed) {
        NodePtr reference;
        if (refsEl)
            for (const NodePtr& r : refsEl->elements("variable_reference"))
                if (isNamed(r, name)) { reference = r; break; }
        if (!reference) continue;

        reference->remove();
        bool stillReferenced = false;
        for (const NodePtr& r : root->descendants("variable_reference"))
            if (isNamed(r, name)) { stillReferenced = true; break; }
        if (!stillReferenced) {
            if (NodePtr variablesEl = root->element("variables")) {
                for (const NodePtr& v : variablesEl->elements("variable"))
                    if (isNamed(v, name)) v->remove();
            }
        }
        report(log, "Runtime prompt removed: " + name + " (no references left in the script)");
        changed = true;
    }

    // ---- Added ----
    std::optional<VariableDictionary> dict;
    bool dictLoaded = false;
    for (const std::string& name : added) {
        bool already = false;
        if (refsEl)
            for (const NodePtr& r : refsEl->elements("variable_reference"))
                if (isNamed(r, name)) { already = true; break; }
        if (already) continue;

        if (!dictLoaded) {
            if (loadDictionary) dict = loadDictionary();
            dictLoaded = true;
        }
        const VariableSample* sample = nullptr;
        if (dict)
            if (const VariableEntry* entry = dict->find(name))
                sample = entry->sampleFor(cube);
        if (!sample) {
            report(log, "[WARN] '" + name + "' is referenced in the script but is not in this connection's "
                        "variable dictionary, so it was not added as a runtime prompt. Create it in "
                        "Calculation Manager (or Pull again if it is new) and redeploy.");
            continue;
        }

        NodePtr variablesEl = root->element("variables");
        if (!variablesEl) {
            variablesEl = Node::makeElement("variables");
            root->addFirst(variablesEl);
        }
        NodePtr def;
        for (const NodePtr& v : variablesEl->elements("variable"))
            if (isNamed(v, name)) { def = v; break; }
        if (!def) {
            def = Document::parseFragment(sample->definitionXml);
            if (!def) continue;
            def->setAttr("id", nextId(root));
            setPropIfPresent(def, "plantype", cube);
            setPropIfPresent(def, "rule_name", ruleName);
            setPropIfPresent(def, "rule", ruleId);
            variablesEl->add(def);
        }

        if (!refsEl) {
            refsEl = Node::makeElement("variable_references");
            if (scriptEl) scriptEl->addBeforeSelf(refsEl);
            else rule->add(refsEl);
        }
        NodePtr reference = Document::parseFragment(sample->referenceXml);
        if (!reference) continue;
        reference->setAttr("id", def->attrOr("id"));
        setPropIfPresent(reference, "plantype", cube);
        setPropIfPresent(reference, "rule_name", ruleName);
        setPropIfPresent(reference, "rule", ruleId);
        refsEl->add(reference);

        report(log, "Runtime prompt added: " + name);
        changed = true;
    }

    if (changed && refsEl) {
        std::vector<NodePtr> ordered = refsEl->elements("variable_reference");

        if (groovy) {
            std::vector<std::string> header = RtpsHeader::names(editedScript);
            std::stable_sort(ordered.begin(), ordered.end(), [&](const NodePtr& a, const NodePtr& b) {
                auto rank = [&](const NodePtr& r) {
                    for (size_t h = 0; h < header.size(); h++)
                        if (isNamed(r, header[h])) return (long)h;
                    return (long)INT32_MAX;
                };
                return rank(a) < rank(b);
            });
            for (const NodePtr& r : ordered) r->remove();
            for (const NodePtr& r : ordered) refsEl->add(r);
        }

        int seq = 1;
        for (const NodePtr& r : ordered)
            setPropIfPresent(r, "seq", std::to_string(seq++));
    }

    return changed;
}

} // namespace RuleVariableSync

// ---------------------------------------------------------------- TemplateExpander.cs
namespace TemplateExpander {

std::string TemplateIssueToString(const TemplateIssue& i);

namespace {

struct Call {
    long start = 0, end = 0;   // end exclusive
    std::string name, application, planType;
    bool nameSet = false, appSet = false, ptSet = false;
    bool dtpsEmpty = true;
};

// Index of the ')' closing the '(' at open, skipping "quoted" text.
long matchingParen(const std::string& s, long open) {
    int depth = 0;
    bool inQuote = false;
    for (size_t i = (size_t)open; i < s.size(); i++) {
        char c = s[i];
        if (c == '"') inQuote = !inQuote;
        else if (inQuote) continue;
        else if (c == '(') depth++;
        else if (c == ')' && --depth == 0) return (long)i;
    }
    return -1;
}

std::optional<std::string> arg(const std::string& args, const std::string& name) {
    RxMatch m = rxMatch(args, "\\b" + name + "\\s*:=\\s*\"([^\"]*)\"", rxIgnoreCase);
    if (!m.ok) return std::nullopt;
    return m.str(1);
}

bool dtpsAreEmpty(const std::string& args) {
    RxMatch m = rxMatch(args, "\\bdtps\\s*:=\\s*\\(", rxIgnoreCase);
    if (!m.ok) return true;
    long open = m.end() - 1;
    long close = matchingParen(args, open);
    std::string inner = close < 0 ? args.substr((size_t)open + 1)
                                  : args.substr((size_t)open + 1, (size_t)(close - open - 1));
    return trim(inner).empty();
}

std::vector<Call> findCalls(const std::string& text) {
    static const std::string callStart = "%Template(";
    std::vector<Call> calls;
    size_t i = 0;
    while (i < text.size()) {
        if (text[i] == '/' && i + 1 < text.size() && text[i + 1] == '*') {
            size_t close = text.find("*/", i + 2);
            i = close == std::string::npos ? text.size() : close + 2;
            continue;
        }
        if (text[i] == '%' && i + callStart.size() <= text.size() &&
            ieq(text.substr(i, callStart.size()), callStart)) {
            long end = matchingParen(text, (long)(i + callStart.size() - 1));
            if (end < 0) { i += callStart.size(); continue; }
            std::string args = text.substr(i + callStart.size(), (size_t)end - (i + callStart.size()));
            Call c;
            c.start = (long)i;
            c.end = end + 1;
            if (auto v = arg(args, "name")) { c.name = *v; c.nameSet = true; }
            if (auto v = arg(args, "application")) { c.application = *v; c.appSet = true; }
            if (auto v = arg(args, "plantype")) { c.planType = *v; c.ptSet = true; }
            c.dtpsEmpty = dtpsAreEmpty(args);
            calls.push_back(c);
            i = (size_t)end + 1;
            continue;
        }
        i++;
    }
    return calls;
}

int lineOf(const std::string& text, long index) {
    int line = 1;
    for (long i = 0; i < index && i < (long)text.size(); i++)
        if (text[i] == '\n') line++;
    return line;
}

struct Cached { std::string script; std::string problem; bool hasProblem = false; };

Cached loadSimpleTemplate(const std::string& localFolder, const std::string& application,
                          const std::string& planType, const std::string& name) {
    Cached out;
    auto problem = [&](const std::string& p) {
        out.hasProblem = true;
        out.problem = p;
        return out;
    };
    if (trim(localFolder).empty())
        return problem("no local folder is configured, so the template can't be read");

    std::string path = pathJoin(pathJoin(localFolder, PathConstants::CalcManagerDirName, "CALC-Calculation Manager"),
                                pathJoin("resource", PathConstants::PlanningDirName, application),
                                pathJoin(planType, "Templates", PathConstants::toFileName(name)));
    if (!fileExists(path))
        return problem("the template was not found locally (run 'Pull Calculations' to fetch it)");

    auto text = readFile(path);
    xml::ParseError err;
    Document doc = text ? Document::parse(*text, &err) : Document{};
    if (!doc.root)
        return problem("the pulled template could not be read: " + (text ? err.message : "unreadable file"));

    NodePtr tmpl;
    for (const NodePtr& t : doc.root->descendantsAndSelf()) {
        if (t->name != "template") continue;
        if (ieq(t->attrOr("name"), name)) { tmpl = t; break; }
        if (!tmpl) tmpl = t;
    }
    // Match C#: named one preferred, else the first template anywhere.
    if (!tmpl) {
        auto all = doc.root->descendants("template");
        if (!all.empty()) tmpl = all[0];
    }
    if (!tmpl)
        return problem("the pulled file holds no template definition");

    if (!tmpl->descendants("template_prompt").empty())
        return problem("the template declares design-time prompts (DTPs)");
    if (!tmpl->descendants("component").empty() || !tmpl->descendants("statement").empty())
        return problem("it is a graphical template (components / conditions)");

    std::vector<NodePtr> scripts = tmpl->descendants("script");
    if (scripts.size() != 1 || scripts[0]->parentNode() != tmpl)
        return problem("the template is not a single plain script");

    out.script = scripts[0]->value();
    return out;
}

std::string expandText(const std::string& localFolder, const std::string& text, TemplateExpansion& result,
                       std::map<std::string, Cached, ILess>& cache,
                       std::vector<std::string>& chain, bool topLevel) {
    std::vector<Call> calls = findCalls(text);
    if (calls.empty()) return text;

    std::string sb;
    sb.reserve(text.size());
    long pos = 0;
    for (const Call& call : calls) {
        sb.append(text, (size_t)pos, (size_t)(call.start - pos));
        pos = call.end;

        std::string original = text.substr((size_t)call.start, (size_t)(call.end - call.start));
        int line = topLevel ? lineOf(text, call.start) : 0;
        std::string display = call.nameSet ? call.name : "(unnamed)";

        std::string problem;
        bool hasProblem = false;
        std::string body;
        std::string key = call.application + "." + call.planType + "." + call.name;

        bool inChain = false;
        for (const std::string& c : chain)
            if (ieq(c, key)) { inChain = true; break; }

        if (!call.nameSet || !call.appSet || !call.ptSet) {
            problem = "could not read the template's name, application and plan type";
            hasProblem = true;
        } else if (!call.dtpsEmpty) {
            problem = "it is called with design-time prompts (DTPs)";
            hasProblem = true;
        } else if (chain.size() >= 10 || inChain) {
            problem = "templates call each other in a loop";
            hasProblem = true;
        } else {
            auto it = cache.find(key);
            if (it == cache.end())
                it = cache.emplace(key, loadSimpleTemplate(localFolder, call.application, call.planType, call.name)).first;
            if (it->second.hasProblem) {
                problem = it->second.problem;
                hasProblem = true;
            } else {
                chain.push_back(key);
                body = expandText(localFolder, it->second.script, result, cache, chain, false);
                chain.pop_back();
            }
        }

        if (hasProblem) {
            if (!topLevel && !chain.empty()) {
                std::string last = chain.back();
                size_t dot = last.find_last_of('.');
                display += " (called from template '" + (dot == std::string::npos ? last : last.substr(dot + 1)) + "')";
            }
            bool dup = false;
            for (const TemplateIssue& i : result.issues)
                if (i.templateName == display && i.reason == problem && i.line == line) { dup = true; break; }
            if (!dup)
                result.issues.push_back({display, line, problem});
            sb += original;
            continue;
        }

        bool inlinedAlready = false;
        for (const std::string& k : result.inlined)
            if (ieq(k, key)) { inlinedAlready = true; break; }
        if (!inlinedAlready) result.inlined.push_back(key);
        sb += inlineText(key, body);
    }
    sb.append(text, (size_t)pos, std::string::npos);
    return sb;
}

} // namespace

std::string inlineText(const std::string& key, const std::string& templateScript) {
    std::string body = lfOnly(templateScript);
    if (endsWith(body, "\n")) body.pop_back();
    if (!endsWith(body, "\n")) body += "\n";
    return "/* Start Template:" + key + "*/\n" + body + "/* End Template:" + key + "*/\n";
}

TemplateExpansion expand(const std::string& localFolder, const std::string& script) {
    TemplateExpansion result;
    std::map<std::string, Cached, ILess> cache;
    std::vector<std::string> chain;
    result.script = expandText(localFolder, script, result, cache, chain, true);
    return result;
}

bool hasTemplateCalls(const std::string& script) { return !findCalls(script).empty(); }

} // namespace TemplateExpander

std::string TemplateIssue::toString() const {
    return (line > 0 ? "Line " + std::to_string(line) + ": " : "") + "'" + templateName + "' — " + reason;
}

// ---------------------------------------------------------------- CalculationParser.cs
namespace CalculationParser {

namespace {

std::string findArtifactFile(const std::string& dir, const std::string& name) {
    std::string direct = pathJoin(dir, PathConstants::toFileName(name));
    if (fileExists(direct)) return direct;
    if (!dirExists(dir)) return "";
    for (const std::string& f : listFiles(dir))
        if (PathConstants::fromFileName(fileName(f)) == name) return f;
    return "";
}

// (ext, scriptText?) — scriptText empty+false means "copy the artifact as-is".
struct Analyzed { std::string ext; bool hasScript = false; std::string scriptText; };

std::string fallbackExtension(const std::string& listingType) {
    return ieq(listingType, "Rule") ? ".js" : ".csc";
}

Analyzed analyzeArtifact(const std::string& filePath, const std::string& listingType) {
    Analyzed out;
    if (auto text = readFile(filePath)) {
        Document doc = Document::parse(*text);
        if (doc.root) {
            NodePtr scriptEl = ieq(doc.root->name, "script") ? doc.root : doc.root->firstDescendantNoCase("script");
            if (scriptEl) {
                std::string scriptType = lower(scriptEl->attrOr("type"));
                out.ext = scriptType.find("groovy") != std::string::npos ? ".js"
                        : scriptType.find("calc") != std::string::npos ? ".csc"
                        : fallbackExtension(listingType);
                out.hasScript = true;
                out.scriptText = scriptEl->value();
                return out;
            }
        }
    }
    out.ext = fallbackExtension(listingType);
    return out;
}

} // namespace

ExtractResult extractScripts(const std::string& basePath, const std::string& connectionName, const Progress& progress) {
    ExtractResult result;
    std::string calcManagerDir = pathJoin(basePath, PathConstants::CalcManagerDirName);
    if (!dirExists(calcManagerDir)) {
        report(progress, "CalcManager directory not found; nothing to parse.");
        return result;
    }

    // Locate listing.xml anywhere under CalcManager/.
    std::string listingPath;
    for (const std::string& f : listFilesRecursive(calcManagerDir))
        if (ieq(fileName(f), "listing.xml")) { listingPath = f; break; }
    if (listingPath.empty()) {
        report(progress, "listing.xml not found under CalcManager/; cannot determine artifacts.");
        return result;
    }
    report(progress, "Found listing.xml: " + listingPath);

    std::string infoDir = dirName(listingPath);
    std::string calcDir = dirName(infoDir);
    std::string resourceBase = pathJoin(calcDir, "resource");
    std::string scriptsDir = PathConstants::getScriptsRootPath(basePath, connectionName);
    result.scriptsDir = scriptsDir;

    std::string ipmDir = pathJoin(scriptsDir, PathConstants::IpmDirName);
    std::vector<std::string> keep{pathJoin(scriptsDir, PathConstants::WorkspaceSentinelName)};
    if (dirExists(ipmDir))
        for (const std::string& f : listFilesRecursive(ipmDir)) keep.push_back(f);
    ReadOnlyScripts::clearFiles(scriptsDir, keep);
    createDirs(scriptsDir);

    auto listingText = readFile(listingPath);
    xml::ParseError perr;
    Document listing = listingText ? Document::parse(*listingText, &perr) : Document{};
    if (!listing.root) {
        report(progress, "Failed to parse listing.xml: " + perr.message);
        return result;
    }

    std::vector<NodePtr> resources = listing.root->descendants("resource");
    if (ieq(listing.root->name, "resource")) resources.insert(resources.begin(), listing.root);
    report(progress, "Artifacts found in listing.xml: " + std::to_string(resources.size()));

    VariableDictionaryBuilder variables;
    EpmMetadata metadata = EpmMetadata::load(basePath);

    for (const NodePtr& res : resources) {
        std::string name = trim(res->attrOr("name"));
        std::string type = trim(res->attrOr("type"));
        std::string artifactPath = trim(res->attrOr("path"));
        if (name.empty() || artifactPath.empty()) continue;

        std::string relPath = replaceAll(trimStart(artifactPath, "/"), "/", "/");
        if (!PathConstants::isSafeRelativePath(resourceBase, relPath) ||
            !PathConstants::isSafeRelativePath(scriptsDir, relPath)) {
            report(progress, "  [WARN] Skipped '" + name + "': unexpected artifact path '" + artifactPath + "'");
            result.skipped++;
            continue;
        }
        std::string sourceFile = findArtifactFile(pathJoin(resourceBase, relPath), name);
        if (sourceFile.empty()) {
            report(progress, "  [WARN] Not found: " + pathJoin(resourceBase, relPath, name));
            result.skipped++;
            continue;
        }

        variables.add(sourceFile, name);

        std::string outDir = pathJoin(scriptsDir, relPath);
        createDirs(outDir);

        // RuleSets become .ini files.
        if (ieq(type, "RuleSet")) {
            try {
                auto srcText = readFile(sourceFile);
                Document srcDoc = srcText ? Document::parse(*srcText) : Document{};
                if (!srcDoc.root) throw EpmException("the pulled file could not be read");
                std::string ini = RuleSet::toIni(srcDoc, name);
                writeFile(pathJoin(outDir, PathConstants::toFileName(name) + RuleSet::IniSuffix), ini);
                result.copied++;
            } catch (const std::exception& ex) {
                report(progress, std::string("  [WARN] Could not write RuleSet '") + name + "': " + ex.what());
                result.skipped++;
            }
            continue;
        }

        // Graphical rules / templates become folders of step files.
        bool isTemplate = ieq(type, "Template");
        Document graphical;
        {
            auto srcText = readFile(sourceFile);
            if (srcText) {
                Document d = Document::parse(*srcText);
                if (d.root) {
                    bool isGraphical = isTemplate ? GraphicalRule::isGraphicalTemplate(d, name)
                                                  : GraphicalRule::isGraphical(d);
                    if (isGraphical) graphical = d;
                }
            }
        }
        if (graphical.root) {
            std::string what = isTemplate ? "graphical template" : "graphical rule";
            try {
                std::string ruleDir = pathJoin(outDir, PathConstants::toFileName(name));
                std::vector<std::string> parts = split(trim(trimEnd(trimStart(artifactPath, "/"), "/")), '/');
                const std::vector<std::string>* cubeDims = nullptr;
                std::vector<std::string> cubeDimsStorage;
                if (metadata.hasDimensions() && parts.size() >= 3) {
                    auto it = metadata.dims->cubes.find(parts[2]);
                    if (it != metadata.dims->cubes.end()) {
                        cubeDimsStorage = it->second;
                        cubeDims = &cubeDimsStorage;
                    }
                }
                int files = isTemplate
                    ? GraphicalRule::extractTemplate(graphical, name, ruleDir, progress, cubeDims)
                    : GraphicalRule::extract(graphical, name, ruleDir, progress, cubeDims);
                report(progress, "  " + std::string(isTemplate ? "Graphical template" : "Graphical rule") +
                                 " '" + name + "': " + std::to_string(files) + " files in " + ruleDir);
                result.copied++;
            } catch (const std::exception& ex) {
                report(progress, "  [WARN] Could not write " + what + " '" + name + "': " + ex.what());
                result.skipped++;
            }
            continue;
        }

        Analyzed a = analyzeArtifact(sourceFile, type);
        std::string destFile = pathJoin(outDir, PathConstants::toFileName(name) + a.ext);
        bool ok = a.hasScript ? writeFile(destFile, a.scriptText) : copyFile(sourceFile, destFile);
        if (ok) result.copied++;
        else {
            report(progress, "  [WARN] Could not copy '" + name + "'");
            result.skipped++;
        }
    }

    int emptied = ReadOnlyScripts::deleteEmptyFolders(scriptsDir);
    if (emptied > 0)
        report(progress, "Removed " + std::to_string(emptied) + " folder(s) left empty (rules or cubes no longer in the export).");

    report(progress, "Scripts ready: " + std::to_string(result.copied) + " copied, " +
                     std::to_string(result.skipped) + " skipped. Output folder: " + scriptsDir);

    VariableDictionary dict = variables.build();
    result.variables = variables.count();
    if (dict.save(basePath))
        report(progress, "Variable dictionary: " + std::to_string(result.variables) + " variables → " +
                         VariableDictionary::getPath(basePath));
    else
        report(progress, "  [WARN] Could not save the variable dictionary.");

    return result;
}

} // namespace CalculationParser

// ---------------------------------------------------------------- LocalChanges.cs
namespace LocalChanges {

bool isLocalCopy(const std::string& path) {
    return rxIsMatch(fileName(path), "\\.local\\.\\d{3}\\.[^.\\\\/]+$", rxIgnoreCase);
}

static std::string resourceRoot(const std::string& localFolder) {
    return pathJoin(localFolder, PathConstants::CalcManagerDirName, "CALC-Calculation Manager", "resource");
}

static std::string rel(const std::string& root, const std::string& path) {
    std::string r = trimEnd(root, "/");
    std::string p = path;
    if (startsWith(p, r)) p = p.substr(r.size());
    return trimStart(p, "/");
}

std::vector<Change> scan(const ConnectionConfig& cfg) {
    std::vector<Change> result;
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    if (!dirExists(root)) return result;
    std::string resources = resourceRoot(cfg.localFolderPath);

    // Graphical rules: a folder with .flow.json, compared step by step.
    std::vector<std::string> graphical;
    for (const std::string& f : listFilesRecursive(root)) {
        if (fileName(f) != GraphicalRule::ManifestName) continue;
        if (IpmFiles::isInEditDir(root, f)) continue;
        graphical.push_back(dirName(f));
    }
    for (const std::string& dir : graphical) {
        if (GraphicalRule::isTemplateFolder(dir)) continue;
        std::string relDir = rel(root, dir);
        std::string xmlPath = pathJoin(resources, relDir);
        std::optional<std::vector<std::string>> changed;
        if (fileExists(xmlPath)) {
            try {
                auto xmlText = readFile(xmlPath);
                GraphicalRule::Applied applied = GraphicalRule::apply(xmlText ? *xmlText : "", dir);
                std::vector<std::string> names;
                ISet seen;
                for (const std::string& c : applied.changes) {
                    size_t b = c.find(" [");
                    std::string n = b != std::string::npos && b > 0 ? c.substr(0, b) : c;
                    if (seen.insert(n).second) names.push_back(n);
                }
                changed = names;
            } catch (...) {
                changed = std::nullopt;   // files it can't read back: list them all
            }
        }
        std::vector<std::string> files;
        if (changed) {
            for (const std::string& f : *changed) {
                std::string full = pathJoin(dir, f);
                if (fileExists(full)) files.push_back(full);
            }
        } else {
            for (const std::string& f : listFiles(dir))
                if (fileName(f) != GraphicalRule::ManifestName && !isLocalCopy(f)) files.push_back(f);
        }
        std::string reason = fileExists(xmlPath) ? "changed" : "not in the last pull";
        for (const std::string& f : files)
            result.push_back({f, rel(root, f), reason});
    }

    // Script rules and templates.
    for (const std::string& f : listFilesRecursive(root)) {
        if (isLocalCopy(f) || startsWith(fileName(f), ".")) continue;
        if (IpmFiles::isInEditDir(root, f)) continue;
        bool insideGraphical = false;
        for (const std::string& g : graphical)
            if (istartsWith(f, g + "/")) { insideGraphical = true; break; }
        if (insideGraphical) continue;

        std::string relPath = rel(root, f);
        if (RuleSet::isRuleSetIni(f)) {
            std::string name = fileName(f);
            std::string stem = name.substr(0, name.size() - strlen(RuleSet::IniSuffix));
            std::string setXml = pathJoin(resources, dirName(relPath), stem);
            if (!fileExists(setXml)) {
                result.push_back({f, relPath, "not in the last pull"});
                continue;
            }
            bool changedSet;
            try {
                auto setText = readFile(setXml);
                Document setDoc = setText ? Document::parse(*setText) : Document{};
                NodePtr def = setDoc.root ? RuleSet::definition(setDoc, PathConstants::fromFileName(stem)) : nullptr;
                if (!def) changedSet = true;
                else {
                    NodePtr copy = def->clone();
                    auto iniText = readFile(f);
                    changedSet = !RuleSet::applyIni(copy, iniText ? *iniText : "", name).empty();
                }
            } catch (...) {
                changedSet = true;
            }
            if (changedSet) result.push_back({f, relPath, "changed"});
            continue;
        }

        std::string xmlPath = pathJoin(resources, dirName(relPath), fileStem(fileName(f)));
        if (!fileExists(xmlPath)) {
            result.push_back({f, relPath, "not in the last pull"});
            continue;
        }
        std::string text = readFileOr(f, "");
        std::string xmlText = readFileOr(xmlPath, "");
        bool differs = PackageBuilder::hasScript(xmlText)
            ? PackageBuilder::hasUndeployedChanges(text, xmlText)
            : normEol(text) != normEol(xmlText);
        if (differs) result.push_back({f, relPath, "changed"});
    }

    std::stable_sort(result.begin(), result.end(),
                     [](const Change& a, const Change& b) { return icompare(a.relative, b.relative) < 0; });
    return result;
}

std::vector<Change> localCopies(const ConnectionConfig& cfg) {
    std::vector<Change> out;
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    if (!dirExists(root)) return out;
    for (const std::string& f : listFilesRecursive(root))
        if (isLocalCopy(f) && !IpmFiles::isInEditDir(root, f))
            out.push_back({f, rel(root, f), "local copy"});
    return out;
}

std::string backup(const ConnectionConfig& cfg, const std::vector<Change>& files) {
    std::string dir = pathJoin(EpmMetadata::folder(cfg.localFolderPath), "backup",
                               localNowFormat("%Y%m%d-%H%M%S"));
    for (const Change& c : files) {
        std::string target = pathJoin(dir, c.relative);
        if (!copyFile(c.file, target))
            throw EpmException("could not copy " + c.file + " to " + target);
        setReadOnly(target, false);
    }
    return dir;
}

static std::string put(const std::string& from, const std::string& to) {
    copyFile(from, to);
    setReadOnly(to, false);
    return to;
}

std::string nextLocalName(const std::string& path) {
    std::string dir = dirName(path);
    std::string stem = fileStem(path);
    std::string ext = fileExt(path);
    for (int i = 1; i < 1000; i++) {
        char num[8];
        snprintf(num, sizeof(num), "%03d", i);
        std::string candidate = pathJoin(dir, stem + ".local." + num + ext);
        if (!fileExists(candidate)) return candidate;
    }
    return pathJoin(dir, stem + ".local." + localNowFormat("%Y%m%d%H%M%S") + ext);
}

std::vector<std::string> restoreAfterPull(const ConnectionConfig& cfg, const std::string& backupDir,
                                          const std::vector<Change>& keepBoth,
                                          const std::vector<Change>& copies) {
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    std::vector<std::string> written;
    for (const Change& c : copies)
        written.push_back(put(pathJoin(backupDir, c.relative), pathJoin(root, c.relative)));
    for (const Change& c : keepBoth) {
        std::string original = pathJoin(root, c.relative);
        std::string target = fileExists(original) ? nextLocalName(original) : original;
        written.push_back(put(pathJoin(backupDir, c.relative), target));
    }
    return written;
}

std::vector<std::string> restoreAfterFailedPull(const ConnectionConfig& cfg, const std::string& backupDir,
                                                const std::vector<Change>& files) {
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    std::vector<std::string> written;
    for (const Change& c : files) {
        std::string original = pathJoin(root, c.relative);
        if (!fileExists(original))
            written.push_back(put(pathJoin(backupDir, c.relative), original));
    }
    return written;
}

} // namespace LocalChanges

// ---------------------------------------------------------------- CubeDensity.cs
namespace CubeDensity {

static std::string densityFile(const std::string& localFolder) {
    return pathJoin(EpmMetadata::folder(localFolder), "density.json");
}

static std::map<std::string, std::vector<std::string>, ILess> loadDensity(const std::string& localFolder) {
    std::map<std::string, std::vector<std::string>, ILess> out;
    if (auto text = readFile(densityFile(localFolder))) {
        bool ok = false;
        JPtr root = JValue::parse(*text, &ok);
        if (ok && root && root->isObject())
            for (const auto& kv : root->obj) {
                std::vector<std::string> dims;
                if (kv.second && kv.second->isArray())
                    for (const JPtr& x : kv.second->arr)
                        if (x && x->isString()) dims.push_back(x->s);
                out[kv.first] = dims;
            }
    }
    return out;
}

bool defaultDense(const EpmMetadata::DimensionInfo* d) {
    return d && (ieq(d->dimType, "Account") || ieq(d->dimType, "Period"));
}
bool isAttribute(const EpmMetadata::DimensionInfo* d) {
    return d && icontains(d->dimType, "Attribute");
}
bool isChosen(const std::string& localFolder, const std::string& cube) {
    return loadDensity(localFolder).count(cube) > 0;
}
bool fromEpm(const EpmMetadata& md, const std::string& cube, const std::string& dimension) {
    const EpmMetadata::DimensionInfo* d = md.dims ? md.dims->get(cube, dimension) : nullptr;
    return d && !d->density.empty();
}

bool isDense(const std::string& localFolder, const EpmMetadata& md,
             const std::string& cube, const std::string& dimension) {
    const EpmMetadata::DimensionInfo* d = md.dims ? md.dims->get(cube, dimension) : nullptr;
    if (d && !d->density.empty()) return ieq(d->density, "Dense");
    auto chosen = loadDensity(localFolder);
    auto it = chosen.find(cube);
    if (!cube.empty() && it != chosen.end()) {
        for (const std::string& dd : it->second)
            if (ieq(dd, dimension)) return true;
        return false;
    }
    return defaultDense(d);
}

void setDense(const std::string& localFolder, const EpmMetadata& md,
              const std::string& cube, const std::string& dimension, bool dense) {
    auto chosen = loadDensity(localFolder);
    auto it = chosen.find(cube);
    if (it == chosen.end()) {
        std::vector<std::string> list;
        if (md.dims) {
            auto cit = md.dims->cubes.find(cube);
            if (cit != md.dims->cubes.end())
                for (const std::string& d : cit->second)
                    if (defaultDense(md.dims->get(cube, d))) list.push_back(d);
        }
        it = chosen.emplace(cube, list).first;
    }
    auto& list = it->second;
    list.erase(std::remove_if(list.begin(), list.end(),
                              [&](const std::string& d) { return ieq(d, dimension); }),
               list.end());
    if (dense) list.push_back(dimension);

    JPtr root = JValue::makeObject();
    for (const auto& kv : chosen) {
        JPtr arr = JValue::makeArray();
        for (const std::string& d : kv.second) arr->push(JValue::makeString(d));
        root->set(kv.first, arr);
    }
    writeFile(densityFile(localFolder), root->dump(true));
}

std::vector<std::pair<std::string, bool>> fixDimensions(const std::string& localFolder,
                                                        const EpmMetadata& md, const std::string& cube) {
    std::vector<std::pair<std::string, bool>> result;
    if (!md.hasDimensions() || cube.empty()) return result;
    auto cit = md.dims->cubes.find(cube);
    if (cit == md.dims->cubes.end()) return result;
    std::vector<std::pair<std::string, bool>> all;
    for (const std::string& d : cit->second) {
        if (isAttribute(md.dims->get(cube, d))) continue;
        all.emplace_back(d, isDense(localFolder, md, cube, d));
    }
    for (const auto& p : all)
        if (!p.second) result.push_back(p);
    for (const auto& p : all)
        if (p.second) result.push_back(p);
    return result;
}

} // namespace CubeDensity

// ---------------------------------------------------------------- RulePrompts.cs
namespace RulePrompts {

std::vector<RuntimePrompt> fromRuleXml(const std::string& ruleXml, const std::string& ruleName) {
    std::vector<RuntimePrompt> prompts;
    if (trim(ruleXml).empty()) return prompts;

    Document doc = Document::parse(ruleXml);
    if (!doc.root) return prompts;
    NodePtr rules = doc.root->element("rules");
    if (!rules) return prompts;
    NodePtr rule;
    for (const NodePtr& r : rules->elements("rule"))
        if (ieq(r->attrOr("name"), ruleName)) { rule = r; break; }
    if (!rule) {
        auto all = rules->elements("rule");
        if (all.empty()) return prompts;
        rule = all[0];
    }

    std::vector<NodePtr> references;
    if (NodePtr refsEl = rule->element("variable_references"))
        references = refsEl->elements("variable_reference");
    std::stable_sort(references.begin(), references.end(), [](const NodePtr& a, const NodePtr& b) {
        auto seqOf = [](const NodePtr& r) {
            int s;
            return tryParseInt(propOfNoCase(r, "seq"), s) ? s : INT32_MAX;
        };
        return seqOf(a) < seqOf(b);
    });

    NodePtr variablesEl = doc.root->element("variables");
    for (const NodePtr& r : references) {
        std::string name = r->attrOr("name");
        if (trim(name).empty()) continue;

        NodePtr def;
        if (variablesEl)
            for (const NodePtr& v : variablesEl->elements("variable"))
                if (ieq(v->attrOr("name"), name)) { def = v; break; }

        RuntimePrompt p;
        p.name = name;
        p.type = def ? def->attrOr("type") : "";
        p.dimension = def ? propOfNoCase(def, "dimension") : "";
        p.promptText = def ? propOfNoCase(def, "prompt_text") : "";
        if (p.promptText.empty()) p.promptText = name;
        p.hidden = ieq(propOfNoCase(r, "hidden"), "true");
        std::string value = propOfNoCase(r, "value");
        if (trim(value).empty() && def)
            if (NodePtr v = def->element("value")) value = v->value();
        if (trim(value).empty()) value = propOfNoCase(r, "validation_value");
        p.defaultValue = value;
        prompts.push_back(std::move(p));
    }
    return prompts;
}

} // namespace RulePrompts

} // namespace cse
