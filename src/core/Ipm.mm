// Port of Epm/Ipm/IpmFiles.cs, AutoPredictIni.cs, IpmCalendarIni.cs and the
// offline halves of IpmService.cs. Section order follows the C# files.
#include "Ipm.h"
#include "CseZip.h"
#include "GraphicalRule.h"
#include "PathConstants.h"

#include <algorithm>

namespace cse {

using xml::Node;
using xml::NodePtr;
using xml::Document;
using json::JValue;
using json::JPtr;

// ---------------------------------------------------------------- IpmFiles.cs
namespace IpmFiles {

std::string packageDir(const std::string& localFolder) {
    return pathJoin(localFolder, PathConstants::IpmDirName);
}
std::string editDir(const ConnectionConfig& cfg) {
    return pathJoin(PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name), PathConstants::IpmDirName);
}
std::string hpDir(const std::string& localFolder) {
    std::string dir = packageDir(localFolder);
    if (!dirExists(dir)) return "";
    for (const std::string& d : listDirs(dir)) {
        if (!istartsWith(fileName(d), "HP-")) continue;
        if (fileExists(pathJoin(d, "info", "listing.xml"))) return d;
    }
    return "";
}
std::string globalArtifactsDir(const std::string& localFolder) {
    std::string hp = hpDir(localFolder);
    return hp.empty() ? "" : pathJoin(hp, "resource", "Global Artifacts");
}
std::string pulledCalendar(const std::string& localFolder) {
    std::string g = globalArtifactsDir(localFolder);
    return g.empty() ? "" : pathJoin(g, std::string(CalendarArtifact) + ".xml");
}
std::string pulledEvents(const std::string& localFolder) {
    std::string g = globalArtifactsDir(localFolder);
    return g.empty() ? "" : pathJoin(g, std::string(EventsArtifact) + ".xml");
}
std::string pulledAutoPredict(const std::string& localFolder, const std::string& jobName) {
    std::string g = globalArtifactsDir(localFolder);
    if (g.empty()) return "";
    std::string dir = pathJoin(g, AutoPredictFolder);
    std::string path = pathJoin(dir, PathConstants::toFileName(jobName) + ".xml");
    if (fileExists(path)) return path;
    if (!dirExists(dir)) return "";
    for (const std::string& f : listFiles(dir)) {
        if (!iendsWith(f, ".xml")) continue;
        try {
            if (ieq(AutoPredictIni::jobName(readFileOr(f, "")), jobName)) return f;
        } catch (...) { /* not a job file */ }
    }
    return "";
}

static bool isIpmDir(const std::string& dir) {
    if (dir.empty() || !ieq(fileName(dir), PathConstants::IpmDirName)) return false;
    return iendsWith(fileName(dirName(dir)), ".Scripts");
}

Kind kindOf(const std::string& path, std::string* jobName) {
    if (jobName) jobName->clear();
    if (path.empty() || LocalChanges::isLocalCopy(path)) return Kind::None;
    std::string file = fileName(path);
    std::string dir = dirName(path);
    if (iendsWith(file, AutoPredictSuffix) && ieq(fileName(dir), AutoPredictFolder) && isIpmDir(dirName(dir))) {
        if (jobName)
            *jobName = PathConstants::fromFileName(file.substr(0, file.size() - strlen(AutoPredictSuffix)));
        return Kind::AutoPredict;
    }
    if (!isIpmDir(dir)) return Kind::None;
    if (ieq(file, CalendarsIni)) return Kind::Calendars;
    if (ieq(file, EventsXml)) return Kind::Events;
    return Kind::None;
}

bool isInEditDir(const std::string& scriptsRoot, const std::string& file) {
    return istartsWith(file, pathJoin(scriptsRoot, PathConstants::IpmDirName) + "/");
}

} // namespace IpmFiles

// ---------------------------------------------------------------- IpmContext / IpmMembers

std::string IpmMembers::show(const std::string& id) const {
    auto hit = _md.memberById(id);
    if (hit) return IpmList::quote(hit->node->name);
    return "{id:" + id + "}";
}

const IMap* IpmMembers::idsOf(const std::string& dimension) const {
    auto it = _ids.find(dimension);
    if (it != _ids.end()) return &it->second;
    if (!_md.dims) return nullptr;
    auto dit = _md.dims->byName.find(dimension);
    if (dit == _md.dims->byName.end()) return nullptr;
    IMap map;
    for (const EpmMetadata::MemberNode& n : dit->second.nodes) {
        std::string id = n.id();
        if (!id.empty() && !map.count(n.name)) map[n.name] = id;
    }
    for (const EpmMetadata::MemberNode& n : dit->second.nodes) {
        std::string id = n.id();
        if (!id.empty() && !n.alias.empty() && !map.count(n.alias)) map[n.alias] = id;
    }
    return &(_ids[dimension] = std::move(map));
}

std::string IpmMembers::idOf(const std::string& dimension, const std::string& item, std::string& problem) const {
    problem.clear();
    std::string v = IpmList::unquote(item);
    RxMatch m = rxMatch(v, "^\\{id:\\s*([^}]+?)\\s*\\}$", rxIgnoreCase);
    if (m.ok) return m.str(1);
    if (rxIsMatch(v, "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")) return v;
    if (!_md.hasDimensions()) {
        problem = "'" + v + "': member names need the dimensions and members (tick 'Download dimensions "
                  "and members' in Configure EPM Connection and pull them).";
        return "";
    }
    const IMap* byName = idsOf(dimension);
    if (!byName) {
        problem = "'" + dimension + "' is not a dimension of the application.";
        return "";
    }
    auto it = byName->find(v);
    if (it != byName->end()) return it->second;
    bool isMember = false;
    auto dit = _md.dims->byName.find(dimension);
    if (dit != _md.dims->byName.end())
        for (const std::string& mem : dit->second.members)
            if (ieq(mem, v)) { isMember = true; break; }
    problem = isMember
        ? dimension + " '" + v + "' has no member ID in the downloaded dimensions; pull the dimensions and members again."
        : "'" + v + "' is not a member of " + dimension + ".";
    return "";
}

IpmContext IpmContext::forConnection(const ConnectionConfig& cfg) {
    IpmContext ctx;
    ctx.application = cfg.application;
    ctx.metadata = EpmMetadata::load(cfg.localFolderPath);
    ctx.members = std::make_unique<IpmMembers>(ctx.metadata);
    std::string cal = IpmFiles::pulledCalendar(cfg.localFolderPath);
    if (!cal.empty() && fileExists(cal)) {
        try {
            ctx.calendars = IpmCalendarIni::read(readFileOr(cal, ""));
        } catch (...) { /* leave empty */ }
    }
    return ctx;
}

const IpmCalendar* IpmContext::calendar(const std::string& name) const {
    for (const IpmCalendar& c : calendars)
        if (ieq(c.name, name)) return &c;
    return nullptr;
}

// ---------------------------------------------------------------- IpmList
namespace IpmList {

std::vector<std::string> splitList(const std::string& s) {
    std::vector<std::string> items;
    std::string sb;
    int depth = 0;
    bool quoted = false;
    for (char c : s) {
        if (c == '"') quoted = !quoted;
        else if (!quoted && (c == '(' || c == '[')) depth++;
        else if (!quoted && (c == ')' || c == ']')) depth = std::max(0, depth - 1);
        else if (!quoted && depth == 0 && c == ',') {
            items.push_back(trim(sb));
            sb.clear();
            continue;
        }
        sb += c;
    }
    items.push_back(trim(sb));
    std::vector<std::string> out;
    for (const std::string& x : items)
        if (!x.empty()) out.push_back(x);
    return out;
}

std::string joinList(const std::vector<std::string>& items) { return join(items, ", "); }

std::string quote(const std::string& name) {
    bool needs = name.find(',') != std::string::npos || name.find('"') != std::string::npos ||
                 name != trim(name);
    return needs ? "\"" + replaceAll(name, "\"", "\"\"") + "\"" : name;
}

std::string unquote(const std::string& item) {
    std::string t = trim(item);
    if (t.size() >= 2 && t.front() == '"' && t.back() == '"')
        return replaceAll(t.substr(1, t.size() - 2), "\"\"", "\"");
    return t;
}

bool splitPeriod(const std::string& v, std::string& year, std::string& period) {
    size_t arrow = v.find("->");
    year = arrow == std::string::npos ? "" : trim(v.substr(0, arrow));
    period = arrow == std::string::npos ? "" : trim(v.substr(arrow + 2));
    return arrow != std::string::npos && arrow > 0 && !year.empty() && !period.empty();
}

bool parseBool(const std::string& v, bool& b) {
    std::string t = trim(v);
    b = ieq(t, "true");
    return b || ieq(t, "false");
}

std::string show(const JPtr& t) {
    if (!t || t->isNull()) return "";
    switch (t->type) {
        case json::JType::Bool:   return t->b ? "true" : "false";
        case json::JType::String: return t->s;
        case json::JType::Int:
        case json::JType::Double: return json::numberText(t);
        default: return t->dump(false);
    }
}

JPtr parseTyped(const JPtr& current, const std::string& text, std::string& problem) {
    problem.clear();
    std::string v = trim(text);
    json::JType type = current ? current->type : json::JType::String;
    switch (type) {
        case json::JType::Bool: {
            bool b;
            if (parseBool(v, b)) return JValue::makeBool(b);
            problem = "must be true or false";
            return nullptr;
        }
        case json::JType::Int: {
            long long l;
            if (tryParseLong(v, l)) return JValue::makeInt(l);
            problem = "must be a whole number";
            return nullptr;
        }
        case json::JType::Double: {
            char* end = nullptr;
            double d = strtod(v.c_str(), &end);
            if (!v.empty() && end == v.c_str() + v.size()) return JValue::makeDouble(d);
            problem = "must be a number";
            return nullptr;
        }
        case json::JType::String:
        case json::JType::Null:
            return JValue::makeString(v);
        default: {
            bool ok = false;
            JPtr parsed = JValue::parse(v, &ok);
            if (ok) return parsed;
            problem = "must be JSON";
            return nullptr;
        }
    }
}

std::string xmlText(const Document& doc) { return xml::rulewriter::hp(doc); }

} // namespace IpmList

// ---------------------------------------------------------------- AutoPredictIni.cs
namespace AutoPredictIni {

static const char* kTypes = "1 Types";
static const char* kCalendar = "2 Calendar";
static const char* kHistorical = "3 Historical Data";
static const char* kFuture = "4 Future Data";
static const char* kPrepare = "5 Prepare Data";
static const char* kSettings = "6 Model Settings";
static const char* kSteps[] = {kTypes, kCalendar, kHistorical, kFuture, kPrepare, kSettings};

static const char* kBar = " | ";
static const char* kOutputRole = "Output";
static const char* kDriverRole = "Driver";
static const char* kInputTypeKey = "Input type";
static const char* kCalendarKey = "Calendar";
static const char* kMissingKey = "Missing values";
static const char* kOutliersKey = "Outliers";

static const char* kAutoPredict = "Auto Predict";
static const char* kAdvanced = "Advanced Predictions";
static const char* kNoPrediction = "None";

static const std::pair<const char*, const char*> kInsights[] = {
    {"Forecast Variance & Bias Insights", "isHistoricalInsightJob"},
    {"Prediction Insights",               "isPredictionInsightJob"},
    {"Anomaly Insights",                  "isAnomalyInsightJob"},
    {"Period Movement Variance Insights", "isMovementVarianceInsightJob"},
};

struct SliceDef { const char* type; const char* section; const char* key; };
static const SliceDef kSlices[] = {
    {"Historical data source slice",       kHistorical, "Members"},
    {"Historical forecast slice",          kHistorical, "Historical forecast"},
    {"Base prediction target slice",       kFuture,     "Members"},
    {"Fitted Values Slice",                kFuture,     "Fitted values"},
    {"Best case prediction target slice",  kFuture,     "Best case"},
    {"Worst case prediction target slice", kFuture,     "Worst case"},
    {"Future forecast slice",              kFuture,     "Future forecast"},
};
static const char* kBestCase = "Best case prediction target slice";
static const char* kWorstCase = "Worst case prediction target slice";

static const std::pair<const char*, const char*> kPrepareOptions[] = {
    {"Predict missing input driver values",                "isImputeFutureValues"},
    {"Enable automated feature engineering and selection", "isEnableFeatureSelection"},
};
static const char* kPrepareOptionsUnivariate[] =
    {"fillInMissingValues", "minimumMissingValueThreshold", "fillMissingLastPeriodHistData", "adjustOutliers"};

// ---- XML helpers ----

static NodePtr rootOf(const Document& doc) {
    if (!doc.root || doc.root->name != "APBatch")
        throw EpmException("The file is not an Auto Predict job (no <APBatch>).");
    return doc.root;
}
std::string jobName(const std::string& xmlText) {
    Document doc = Document::parse(xmlText);
    return rootOf(doc)->attrOr("name");
}
static bool flag(const NodePtr& e, const std::string& attr) {
    return ieq(e->attrOr(attr), "true");
}
static std::string prediction(const NodePtr& r) {
    return flag(r, "isMultivariateJob") ? kAdvanced : flag(r, "isAutoPredictJob") ? kAutoPredict : kNoPrediction;
}
static const SliceDef* keyOf(const NodePtr& slice) {
    std::string type = slice->attrOr("sliceDefType");
    for (const SliceDef& s : kSlices)
        if (ieq(s.type, type)) return &s;
    return nullptr;
}
static std::string membersOf(const NodePtr& slice) {
    NodePtr sel = slice->element("MbrSelection");
    return sel ? sel->value() : "";
}
static std::vector<NodePtr> shownSlices(const NodePtr& r) {
    ISet seen;
    std::vector<NodePtr> out;
    for (const NodePtr& s : r->elements("SliceMapping")) {
        if (!keyOf(s)) continue;
        if (!seen.insert(s->attrOr("sliceDefType")).second) continue;
        out.push_back(s);
    }
    std::stable_sort(out.begin(), out.end(), [](const NodePtr& a, const NodePtr& b) {
        auto rank = [](const NodePtr& s) {
            std::string type = s->attrOr("sliceDefType");
            for (size_t i = 0; i < sizeof(kSlices) / sizeof(kSlices[0]); i++)
                if (ieq(kSlices[i].type, type)) return (int)i;
            return INT32_MAX;
        };
        return rank(a) < rank(b);
    });
    return out;
}
static NodePtr sliceOfType(const NodePtr& r, const char* type) {
    for (const NodePtr& s : r->elements("SliceMapping"))
        if (s->attrOr("sliceDefType") == type) return s;
    return nullptr;
}
static std::optional<std::vector<std::string>> scopeDimensions(const NodePtr& r) {
    if (!flag(r, "isMultivariateJob")) return std::nullopt;
    NodePtr best = sliceOfType(r, kBestCase);
    if (!best) return std::nullopt;
    return IpmList::splitList(membersOf(best));
}
static bool isScopeHeader(const NodePtr& r, const NodePtr& slice) {
    std::string type = slice->attrOr("sliceDefType");
    if (!flag(r, "isMultivariateJob") || (type != kBestCase && type != kWorstCase)) return false;
    NodePtr best = sliceOfType(r, kBestCase);
    return best && membersOf(slice) == membersOf(best);
}
static bool perDimension(const NodePtr& slice, const std::string& key,
                         const std::optional<std::vector<std::string>>& scope) {
    return scope && key == "Members" && IpmList::splitList(membersOf(slice)).size() == scope->size();
}
static JPtr optionsOf(const NodePtr& r) {
    NodePtr el = r->element("APPredictionOptions");
    std::string jsonText = el ? el->value() : "";
    if (trim(jsonText).empty()) return nullptr;
    bool ok = false;
    JPtr j = JValue::parse(jsonText, &ok);
    return ok ? j : nullptr;
}
static JPtr mappingOf(const NodePtr& r) {
    NodePtr el = r->element("MLModelMapping");
    std::string jsonText = el ? el->value() : "";
    if (trim(jsonText).empty()) return nullptr;
    bool ok = false;
    JPtr j = JValue::parse(jsonText, &ok);
    return ok ? j : nullptr;
}
static std::vector<JPtr> featuresOf(const JPtr& group) {
    std::vector<JPtr> out;
    if (!group || !group->isObject()) return out;
    JPtr arr = group->get("feature");
    if (arr && arr->isArray())
        for (const JPtr& f : arr->arr)
            if (f && f->isObject()) out.push_back(f);
    return out;
}
static ISet outputsOf(const JPtr& group) {
    ISet out;
    if (!group || !group->isObject()) return out;
    JPtr arr = group->get("outputFeatures");
    if (arr && arr->isArray())
        for (const JPtr& t : arr->arr)
            if (t && t->isString()) out.insert(t->s);
    return out;
}
static std::pair<std::string, std::string> optionKey(const std::string& option, bool multivariate) {
    if (multivariate) {
        for (const auto& p : kPrepareOptions)
            if (option == p.second) return {kPrepare, p.first};
    } else {
        for (const char* u : kPrepareOptionsUnivariate)
            if (option == u) return {kPrepare, option};
    }
    return {kSettings, option};
}

bool isMemberLine(const std::string& section, const std::string& key, std::string& dimension) {
    dimension.clear();
    if (section.find(kBar) != std::string::npos) {
        if (ieq(key, kInputTypeKey) || ieq(key, kCalendarKey)) return false;
        dimension = key;
        return !key.empty();
    }
    if (!ieq(section, kHistorical) && !ieq(section, kFuture)) return false;
    bool isSliceKey = false;
    for (const SliceDef& s : kSlices)
        if (ieq(s.key, key)) { isSliceKey = true; break; }
    if (!isSliceKey) dimension = key;
    return !key.empty();
}

// ---- pull: XML → .ini ----

static std::string period(const NodePtr& d) {
    if (!d) return "";
    return d->attrOr("year") + "->" + d->attrOr("period");
}

std::string toIni(const std::string& xmlText, const IpmContext& ctx) {
    Document doc = Document::parse(xmlText);
    NodePtr r = rootOf(doc);
    std::string name = r->attrOr("name");
    bool multi = flag(r, "isMultivariateJob");
    JPtr mapping = multi ? mappingOf(r) : nullptr;
    JPtr options = optionsOf(r);
    auto scope = scopeDimensions(r);
    std::vector<std::string> L{
        "; " + name + " — Auto Predict · " + ctx.application,
        "; The sections follow EPM's Auto Predict wizard: 1 Types · 2 Calendar · 3 Historical Data ·",
        "; 4 Future Data · 5 Prepare Data · 6 Model Settings.",
        "; Deploy (from this file) imports the job into Planning only: Auto Predict is not part of",
        "; Calculation Manager. Execute runs it as an Auto Predict job.",
        "; Members by name, lists separated by commas: type a few letters for the member list. A line",
        "; left out keeps its value; settings not shown here (insight thresholds …) stay as in EPM.",
    };
    bool unnamed = false;
    auto showIds = [&](const JPtr& ids) {
        std::vector<std::string> shown;
        if (ids && ids->isArray())
            for (const JPtr& t : ids->arr) {
                std::string s = ctx.members->show(t && t->isString() ? t->s : "");
                if (startsWith(s, "{id:")) unnamed = true;
                shown.push_back(s);
            }
        return IpmList::joinList(shown);
    };

    std::vector<std::string> body;

    // ---- 1 Types ----
    body.push_back(std::string("[") + kTypes + "]");
    {
        NodePtr desc = r->element("description");
        body.push_back("Description = " + replaceAll(replaceAll(desc ? desc->value() : "", "\r", " "), "\n", " "));
    }
    body.push_back(std::string("; ") + kAutoPredict + ", " + kAdvanced + " or " + kNoPrediction +
                   " (" + kAdvanced + " is chosen when the job is created in EPM)");
    body.push_back("Generate predictions = " + prediction(r));
    body.push_back("; Insights: true or false");
    for (const auto& ins : kInsights)
        body.push_back(std::string(ins.first) + " = " + (flag(r, ins.second) ? "true" : "false"));
    body.push_back("");

    // ---- 2 Calendar ----
    body.push_back(std::string("[") + kCalendar + "]");
    if (!ctx.calendars.empty()) {
        std::vector<std::string> names;
        for (const IpmCalendar& c : ctx.calendars) names.push_back(c.name);
        body.push_back("; Calendars (Calendars.ini): " + join(names, ", "));
    }
    body.push_back(std::string(kCalendarKey) + " = " + r->attrOr("calendarName"));
    NodePtr range = r->element("APBatchDateRange");
    if (range) {
        body.push_back("Historical periods = " + range->attrOr("historicalPeriod"));
        body.push_back("Future periods = " + range->attrOr("futurePeriod"));
        body.push_back("; Start and end of the prediction: year->period");
        body.push_back("Start = " + period(range->element("startDate")));
        body.push_back("End = " + period(range->element("endDate")));
    }
    body.push_back("");

    // ---- 3 Historical Data, 4 Future Data ----
    for (const char* step : {kHistorical, kFuture}) {
        body.push_back(std::string("[") + step + "]");
        body.push_back(step == kHistorical
            ? "; Define Model Scope: where the historical data that trains the model is"
            : "; Define Model Scope: where the prediction data is stored");
        for (const NodePtr& s : shownSlices(r)) {
            const SliceDef* k = keyOf(s);
            if (std::string(k->section) != step || isScopeHeader(r, s)) continue;
            std::vector<std::string> items = IpmList::splitList(membersOf(s));
            if (perDimension(s, k->key, scope)) {
                for (size_t i = 0; i < scope->size(); i++)
                    body.push_back((*scope)[i] + " = " + items[i]);
            } else {
                if (std::string(k->key) != "Members") body.push_back(std::string("; ") + k->type);
                body.push_back(std::string(k->key) + " = " + IpmList::joinList(items));
            }
        }
        body.push_back("");

        if (!mapping) continue;
        JPtr group = mapping->get(step == kHistorical ? "features" : "forecastFeatures");
        ISet outputs = outputsOf(group);
        if (step == kHistorical) {
            body.push_back("; Output to predict and drivers (inputs): one section each, in this order. Add a driver with a");
            body.push_back(std::string("; new [") + kHistorical + kBar + kDriverRole + kBar +
                           "name] section (and its " + kFuture + " one, else it copies this");
            body.push_back("; one); delete both sections to remove it. An empty dimension line removes that dimension.");
            body.push_back("");
        }
        for (const JPtr& f : featuresOf(group)) {
            std::string fname = f->getString("featureName") ? *f->getString("featureName") : "";
            body.push_back(std::string("[") + step + kBar +
                           (outputs.count(fname) ? kOutputRole : kDriverRole) + kBar + fname + "]");
            body.push_back(std::string(kInputTypeKey) + " = " +
                           (f->getString("inputType") ? *f->getString("inputType") : ""));
            body.push_back(std::string(kCalendarKey) + " = " +
                           (f->getString("frequency") ? *f->getString("frequency") : ""));
            JPtr dms = f->get("dimMappings");
            if (dms && dms->isArray())
                for (const JPtr& dm : dms->arr) {
                    if (!dm || !dm->isObject()) continue;
                    std::string dim = dm->getString("dimension") ? *dm->getString("dimension") : "";
                    body.push_back(dim + " = " + showIds(dm->get("members")));
                }
            body.push_back("");
        }
    }

    // ---- 5 Prepare Data ----
    body.push_back(std::string("[") + kPrepare + "]");
    if (options && options->isObject())
        for (const auto& p : options->obj) {
            auto [section, key] = optionKey(p.first, multi);
            if (section == kPrepare) body.push_back(key + " = " + IpmList::show(p.second));
        }
    if (mapping) {
        body.push_back(std::string("; Per output and driver — ") + kMissingKey +
                       ": none, zero …  " + kOutliersKey + ": none, three_sigma (Replace with z_score) …");
        for (const JPtr& f : featuresOf(mapping->get("features"))) {
            std::string fname = f->getString("featureName") ? *f->getString("featureName") : "";
            body.push_back(fname + kBar + kMissingKey + " = " +
                           (f->getString("missingValues") ? *f->getString("missingValues") : ""));
            body.push_back(fname + kBar + kOutliersKey + " = " +
                           (f->getString("outliers") ? *f->getString("outliers") : ""));
        }
    }
    body.push_back("");

    // ---- 6 Model Settings ----
    body.push_back(std::string("[") + kSettings + "]");
    body.push_back("; Prediction options as EPM stores them: true / false, numbers, text");
    if (options && options->isObject())
        for (const auto& p : options->obj) {
            auto [section, key] = optionKey(p.first, multi);
            if (section == kSettings) body.push_back(key + " = " + IpmList::show(p.second));
        }

    if (unnamed)
        L.push_back("; {id:…} is a member whose name isn't known: download the dimensions and members (Configure EPM "
                    "Connection), then pull IPM again. It is kept as it is.");
    L.push_back("");
    for (const std::string& b : body) L.push_back(b);
    return trimEnd(join(L, "\n"), "\n") + "\n";
}

// ---- deploy: .ini → XML ----

namespace {

struct FeatureSection {
    std::string section, role, name;
};

std::vector<FeatureSection> sectionsOf(const GraphicalRule::IniSections& ini, const std::string& step,
                                       std::vector<std::string>& problems) {
    std::vector<FeatureSection> list;
    for (const auto& sec : ini) {
        const std::string& key = sec.first;
        size_t first = key.find(kBar);
        if (first == std::string::npos || !ieq(trim(key.substr(0, first)), step)) continue;
        size_t second = key.find(kBar, first + strlen(kBar));
        std::string role = second == std::string::npos ? "" : trim(key.substr(first + strlen(kBar), second - first - strlen(kBar)));
        std::string name = second == std::string::npos ? "" : trim(key.substr(second + strlen(kBar)));
        std::string normalizedRole;
        for (const char* r : {kOutputRole, kDriverRole})
            if (ieq(r, role)) normalizedRole = r;
        if (normalizedRole.empty() || name.empty()) {
            problems.push_back("[" + key + "] should be [" + step + kBar + kOutputRole + kBar +
                               "name] or [" + step + kBar + kDriverRole + kBar + "name].");
            continue;
        }
        bool dup = false;
        for (const FeatureSection& x : list)
            if (ieq(x.name, name)) { dup = true; break; }
        if (dup) {
            problems.push_back("[" + key + "]: '" + name + "' has more than one section in " + step + ".");
            continue;
        }
        list.push_back({key, normalizedRole, name});
    }
    return list;
}

JPtr namedFeature(const std::vector<JPtr>& list, const std::string& n) {
    for (const JPtr& x : list)
        if (x->getString("featureName") && ieq(*x->getString("featureName"), n)) return x;
    return nullptr;
}

std::string calendarNames(const IpmContext& ctx) {
    if (ctx.calendars.empty()) return "none pulled";
    std::vector<std::string> names;
    for (const IpmCalendar& c : ctx.calendars) names.push_back(c.name);
    return join(names, ", ");
}

using GetFn = std::function<std::optional<std::string>(const std::string&, const std::string&)>;

void applyFeatureRows(const JPtr& f, const std::string& section, const GraphicalRule::IniSections& ini,
                      const IpmContext& ctx, const GetFn& get, std::vector<std::string>& problems) {
    auto type = get(section, kInputTypeKey);
    if (type && !type->empty()) f->set("inputType", JValue::makeString(*type));
    auto cal = get(section, kCalendarKey);
    std::string currentFreq = f->getString("frequency") ? *f->getString("frequency") : "";
    if (cal && !ieq(*cal, currentFreq)) {
        const IpmCalendar* c = ctx.calendar(*cal);
        if (!c)
            problems.push_back("[" + section + "] Calendar: '" + *cal +
                               "' is not a calendar in EPM (the pulled ones: " + calendarNames(ctx) + ").");
        else {
            f->set("frequency", JValue::makeString(c->name));
            f->set("frequencyUuid", JValue::makeString(c->id));
        }
    }

    std::vector<JPtr> maps;
    if (JPtr dm = f->get("dimMappings"); dm && dm->isArray())
        for (const JPtr& x : dm->arr)
            if (x && x->isObject()) maps.push_back(x);

    const auto* rowsPtr = GraphicalRule::iniSection(ini, section);
    if (rowsPtr)
        for (const auto& kv : *rowsPtr) {
            if (ieq(kv.first, kInputTypeKey) || ieq(kv.first, kCalendarKey)) continue;
            auto dim = get(section, kv.first);
            JPtr dmFound;
            for (const JPtr& m : maps)
                if (m->getString("dimension") && ieq(*m->getString("dimension"), kv.first)) { dmFound = m; break; }
            std::vector<std::string> items = IpmList::splitList(dim ? *dim : "");
            if (items.empty()) {
                if (dmFound)
                    maps.erase(std::remove(maps.begin(), maps.end(), dmFound), maps.end());
                continue;
            }
            JPtr ids = JValue::makeArray();
            // A member shown as it was keeps its ID.
            IMap shownBefore;
            if (dmFound)
                if (JPtr mem = dmFound->get("members"); mem && mem->isArray())
                    for (const JPtr& t : mem->arr) {
                        std::string id = t && t->isString() ? t->s : "";
                        std::string shown = IpmList::unquote(ctx.members->show(id));
                        if (!shownBefore.count(shown)) shownBefore[shown] = id;
                    }
            for (const std::string& item : items) {
                auto sit = shownBefore.find(IpmList::unquote(item));
                if (sit != shownBefore.end()) {
                    ids->push(JValue::makeString(sit->second));
                    continue;
                }
                std::string dimName = dmFound && dmFound->getString("dimension")
                    ? *dmFound->getString("dimension") : kv.first;
                std::string problem;
                std::string id = ctx.members->idOf(dimName, item, problem);
                if (id.empty()) problems.push_back("[" + section + "] " + kv.first + ": " + problem);
                else ids->push(JValue::makeString(id));
            }
            if (!dmFound) {
                dmFound = JValue::makeObject();
                dmFound->set("dimension", JValue::makeString(kv.first));
                maps.push_back(dmFound);
            }
            dmFound->set("members", ids);
        }
    JPtr arr = JValue::makeArray();
    for (const JPtr& m : maps) arr->push(m);
    f->set("dimMappings", arr);
}

std::map<std::string, std::vector<std::string>, ILess> dimsOfFeature(const JPtr& f) {
    std::map<std::string, std::vector<std::string>, ILess> out;
    if (JPtr dm = f->get("dimMappings"); dm && dm->isArray())
        for (const JPtr& m : dm->arr) {
            if (!m || !m->isObject()) continue;
            std::string dim = m->getString("dimension") ? *m->getString("dimension") : "";
            if (out.count(dim)) continue;
            std::vector<std::string> ids;
            if (JPtr mem = m->get("members"); mem && mem->isArray())
                for (const JPtr& t : mem->arr)
                    if (t && t->isString()) ids.push_back(t->s);
            out[dim] = ids;
        }
    return out;
}

void describe(const std::vector<JPtr>& oldHist, const ISet& oldOutputs, const std::vector<JPtr>& oldFut,
              const std::vector<JPtr>& newHist, const std::vector<JPtr>& newFut,
              const std::vector<FeatureSection>& secs, const IpmContext& ctx,
              std::vector<std::string>& changes) {
    auto roleOf = [&](const std::string& n) -> std::string {
        for (const FeatureSection& s : secs)
            if (ieq(s.name, n)) return s.role;
        return kDriverRole;
    };
    auto nameOf = [](const JPtr& f) { return f->getString("featureName") ? *f->getString("featureName") : ""; };

    for (const JPtr& o : oldHist)
        if (!namedFeature(newHist, nameOf(o)))
            changes.push_back("removed " + std::string(oldOutputs.count(nameOf(o)) ? "output" : "driver") +
                              " '" + nameOf(o) + "'");
    for (const JPtr& n : newHist)
        if (!namedFeature(oldHist, nameOf(n)))
            changes.push_back("added " + lower(roleOf(nameOf(n))) + " '" + nameOf(n) + "'");
    {
        std::vector<std::string> kept;
        for (const JPtr& n : newHist)
            if (namedFeature(oldHist, nameOf(n))) kept.push_back(nameOf(n));
        std::vector<std::string> oldOrder;
        for (const JPtr& o : oldHist) {
            std::string n = nameOf(o);
            for (const std::string& k : kept)
                if (ieq(k, n)) { oldOrder.push_back(n); break; }
        }
        bool sameOrder = kept.size() == oldOrder.size();
        for (size_t i = 0; sameOrder && i < kept.size(); i++)
            if (!ieq(kept[i], oldOrder[i])) sameOrder = false;
        if (!sameOrder) changes.push_back("the order of the outputs and drivers");
    }

    struct StepSet { const char* step; const std::vector<JPtr>* before; const std::vector<JPtr>* after; };
    for (const StepSet& ss : {StepSet{kHistorical, &oldHist, &newHist}, StepSet{kFuture, &oldFut, &newFut}})
        for (const JPtr& n : *ss.after) {
            std::string name = nameOf(n);
            JPtr o = namedFeature(*ss.before, name);
            if (!o) continue;
            std::string label = std::string("[") + ss.step + kBar + roleOf(name) + kBar + name + "]";
            for (const auto& pk : {std::pair<const char*, const char*>{"inputType", kInputTypeKey},
                                   {"frequency", kCalendarKey}}) {
                std::string ov = o->getString(pk.first) ? *o->getString(pk.first) : "";
                std::string nv = n->getString(pk.first) ? *n->getString(pk.first) : "";
                if (ov != nv) changes.push_back(label + " " + pk.second + ": " + ov + " → " + nv);
            }
            if (std::string(ss.step) == kHistorical)
                for (const auto& pk : {std::pair<const char*, const char*>{"missingValues", kMissingKey},
                                       {"outliers", kOutliersKey}}) {
                    std::string ov = o->getString(pk.first) ? *o->getString(pk.first) : "";
                    std::string nv = n->getString(pk.first) ? *n->getString(pk.first) : "";
                    if (ov != nv)
                        changes.push_back(std::string("[") + kPrepare + "] " + name + kBar + pk.second +
                                          ": " + ov + " → " + nv);
                }
            auto om = dimsOfFeature(o);
            auto nm = dimsOfFeature(n);
            std::set<std::string, ILess> dims;
            for (const auto& kv : om) dims.insert(kv.first);
            for (const auto& kv : nm) dims.insert(kv.first);
            for (const std::string& dim : dims) {
                auto a = om.find(dim), b = nm.find(dim);
                bool bothSame = a != om.end() && b != nm.end() && a->second.size() == b->second.size();
                if (bothSame)
                    for (size_t i = 0; i < a->second.size(); i++)
                        if (!ieq(a->second[i], b->second[i])) { bothSame = false; break; }
                if (bothSame) continue;
                auto showList = [&](const std::vector<std::string>* ids) {
                    if (!ids) return std::string("(none)");
                    std::vector<std::string> shown;
                    for (const std::string& id : *ids) shown.push_back(ctx.members->show(id));
                    return IpmList::joinList(shown);
                };
                changes.push_back(label + " " + dim + ": " +
                                  showList(a != om.end() ? &a->second : nullptr) + " → " +
                                  showList(b != nm.end() ? &b->second : nullptr));
            }
        }
}

bool applyFeatures(const JPtr& mapping, const GraphicalRule::IniSections& ini, const IpmContext& ctx,
                   const GetFn& get, ISet& used, std::vector<std::string>& problems,
                   std::vector<std::string>& changes) {
    JPtr hist = mapping->get("features");
    JPtr fut = mapping->get("forecastFeatures");
    if (!hist || !hist->isObject()) return false;
    std::string before = mapping->dump(false);
    std::vector<FeatureSection> histSecs = sectionsOf(ini, kHistorical, problems);
    std::vector<FeatureSection> futSecs = sectionsOf(ini, kFuture, problems);
    bool anyOutput = false;
    for (const FeatureSection& s : histSecs)
        if (s.role == kOutputRole) anyOutput = true;
    if (!anyOutput) {
        problems.push_back(std::string("an output is needed: a [") + kHistorical + kBar + kOutputRole +
                           kBar + "name] section.");
        return false;
    }
    for (const FeatureSection& f : futSecs) {
        const FeatureSection* h = nullptr;
        for (const FeatureSection& x : histSecs)
            if (ieq(x.name, f.name)) { h = &x; break; }
        if (!h)
            problems.push_back("[" + f.section + "] has no [" + kHistorical + kBar + f.role + kBar +
                               f.name + "] section.");
        else if (h->role != f.role)
            problems.push_back("[" + f.section + "]: '" + f.name + "' is an " + lower(h->role) +
                               " in " + kHistorical + ".");
    }

    std::vector<JPtr> oldHist = featuresOf(hist);
    std::vector<JPtr> oldFut = featuresOf(fut);

    std::vector<JPtr> newHist, newFut;
    for (const FeatureSection& s : histSecs) {
        JPtr f;
        JPtr old = namedFeature(oldHist, s.name);
        if (old) f = old->clone();
        else {
            // A new output or driver: shaped like an existing one, with only the lines written.
            ISet outs = outputsOf(hist);
            JPtr like;
            for (const JPtr& x : oldHist) {
                std::string n = x->getString("featureName") ? *x->getString("featureName") : "";
                if ((outs.count(n) > 0) == (s.role == kOutputRole)) { like = x; break; }
            }
            if (!like && !oldHist.empty()) like = oldHist[0];
            f = like ? like->clone() : JValue::makeObject();
            f->set("label", JValue::makeString(""));
            f->set("dimMappings", JValue::makeArray());
            f->set("missingValues", JValue::makeString("none"));
            f->set("outliers", JValue::makeString("none"));
        }
        f->set("featureName", JValue::makeString(s.name));
        applyFeatureRows(f, s.section, ini, ctx, get, problems);
        newHist.push_back(f);

        const FeatureSection* fs = nullptr;
        for (const FeatureSection& x : futSecs)
            if (ieq(x.name, s.name)) { fs = &x; break; }
        JPtr oldF = namedFeature(oldFut, s.name);
        JPtr g = oldF ? oldF->clone() : f->clone();
        g->set("featureName", JValue::makeString(s.name));
        if (fs) applyFeatureRows(g, fs->section, ini, ctx, get, problems);
        newFut.push_back(g);
    }

    // 5 Prepare Data: per output and driver, on both copies.
    if (const auto* prepRows = GraphicalRule::iniSection(ini, kPrepare))
        for (const auto& kv : *prepRows) {
            size_t bar = kv.first.rfind(kBar);
            if (bar == std::string::npos) continue;
            std::string fname = trim(kv.first.substr(0, bar));
            std::string what = trim(kv.first.substr(bar + strlen(kBar)));
            std::string propName = ieq(what, kMissingKey) ? "missingValues"
                                 : ieq(what, kOutliersKey) ? "outliers" : "";
            if (propName.empty()) continue;   // reported as an unknown line
            used.insert(std::string(kPrepare) + "\x01" + kv.first);
            JPtr h = namedFeature(newHist, fname);
            if (!h) {
                problems.push_back(std::string("[") + kPrepare + "] " + kv.first + ": '" + fname +
                                   "' is not an output or driver.");
                continue;
            }
            std::string v = trim(kv.second);
            if (v.empty()) {
                problems.push_back(std::string("[") + kPrepare + "] " + kv.first + " can't be empty.");
                continue;
            }
            h->set(propName, JValue::makeString(v));
            if (JPtr ff = namedFeature(newFut, fname)) ff->set(propName, JValue::makeString(v));
        }

    auto names = [&](const char* role) {
        JPtr arr = JValue::makeArray();
        for (const FeatureSection& x : histSecs)
            if (x.role == role) arr->push(JValue::makeString(x.name));
        return arr;
    };
    auto fill = [&](const JPtr& group, const std::vector<JPtr>& features) {
        group->set("outputFeatures", names(kOutputRole));
        group->set("inputFeatures", names(kDriverRole));
        JPtr arr = JValue::makeArray();
        for (const JPtr& f : features) arr->push(f);
        group->set("feature", arr);
    };
    std::vector<JPtr> previousHist;
    for (const JPtr& x : oldHist) previousHist.push_back(x->clone());
    ISet previousOutputs = outputsOf(hist);
    fill(hist, newHist);
    if (fut && fut->isObject()) {
        fill(fut, newFut);
    } else {
        JPtr g = hist->clone();
        JPtr arr = JValue::makeArray();
        for (const JPtr& f : newFut) arr->push(f);
        g->set("feature", arr);
        mapping->set("forecastFeatures", g);
    }

    if (mapping->dump(false) == before) return false;
    describe(previousHist, previousOutputs, oldFut, newHist, newFut, histSecs, ctx, changes);
    return true;
}

} // namespace

Applied apply(const std::string& xmlText, const std::string& iniText, const IpmContext& ctx,
              const std::string& fileName) {
    GraphicalRule::IniSections ini;
    try {
        ini = GraphicalRule::parseIni(iniText);
    } catch (const FormatError& ex) {
        throw EpmException(fileName + ": " + ex.what());
    }

    Document doc = Document::parse(xmlText);
    NodePtr r = rootOf(doc);
    bool multi = flag(r, "isMultivariateJob");
    std::vector<std::string> problems, changes;
    ISet used;

    for (const auto& sec : ini) {
        std::map<std::string, int, ILess> counts;
        for (const auto& kv : sec.second)
            if (++counts[kv.first] == 2)
                problems.push_back("[" + sec.first + "] '" + kv.first + "' appears more than once.");
    }

    GetFn get = [&](const std::string& section, const std::string& key) -> std::optional<std::string> {
        const auto* rows = GraphicalRule::iniSection(ini, section);
        if (!rows) return std::nullopt;
        for (const auto& kv : *rows)
            if (ieq(kv.first, key)) {
                used.insert(section + "\x01" + kv.first);
                return trim(kv.second);
            }
        return std::nullopt;
    };
    auto changed = [&](const std::string& section, const std::string& key,
                       const std::string& before, const std::string& after) {
        changes.push_back("[" + section + "] " + key + ": " + (before.empty() ? "(none)" : before) +
                          " → " + (after.empty() ? "(none)" : after));
    };

    // ---- 1 Types ----
    if (auto desc = get(kTypes, "Description")) {
        NodePtr d = r->element("description");
        std::string before = d ? d->value() : "";
        if (*desc != replaceAll(replaceAll(before, "\r", " "), "\n", " ")) {
            if (!d) {
                d = Node::makeElement("description");
                r->addFirst(d);
            }
            d->setValue(*desc);
            changed(kTypes, "Description", before, *desc);
        }
    }
    if (auto pred = get(kTypes, "Generate predictions")) {
        std::string want;
        for (const char* p : {kAutoPredict, kAdvanced, kNoPrediction})
            if (ieq(p, *pred)) want = p;
        std::string cur = prediction(r);
        if (want.empty())
            problems.push_back(std::string("[") + kTypes + "] Generate predictions must be " + kAutoPredict +
                               ", " + kAdvanced + " or " + kNoPrediction + ", not '" + *pred + "'.");
        else if (want != cur) {
            if (want == kAdvanced || cur == kAdvanced)
                problems.push_back(std::string("[") + kTypes + "] Generate predictions: switching to or from " +
                                   kAdvanced + " is done in EPM (it needs outputs and drivers).");
            else {
                r->setAttr("isAutoPredictJob", want == kAutoPredict ? "true" : "false");
                changed(kTypes, "Generate predictions", cur, want);
            }
        }
    }
    for (const auto& ins : kInsights) {
        auto v = get(kTypes, ins.first);
        if (!v) continue;
        bool on;
        if (!IpmList::parseBool(*v, on)) {
            problems.push_back(std::string("[") + kTypes + "] " + ins.first +
                               " must be true or false, not '" + *v + "'.");
            continue;
        }
        if (on == flag(r, ins.second)) continue;
        changed(kTypes, ins.first, flag(r, ins.second) ? "true" : "false", on ? "true" : "false");
        r->setAttr(ins.second, on ? "true" : "false");
    }

    // ---- 2 Calendar ----
    if (auto cal = get(kCalendar, kCalendarKey)) {
        if (!ieq(*cal, r->attrOr("calendarName"))) {
            const IpmCalendar* c = ctx.calendar(*cal);
            if (!c)
                problems.push_back(std::string("[") + kCalendar + "] '" + *cal +
                                   "' is not a calendar in EPM (the pulled ones: " + calendarNames(ctx) +
                                   "). A new calendar is deployed from Calendars.ini first.");
            else {
                changed(kCalendar, kCalendarKey, r->attrOr("calendarName"), c->name);
                r->setAttr("calendarName", c->name);
                r->setAttr("calendarUuid", c->id);
            }
        }
    }
    NodePtr range = r->element("APBatchDateRange");
    if (range) {
        for (const auto& pk : {std::pair<const char*, const char*>{"Historical periods", "historicalPeriod"},
                               {"Future periods", "futurePeriod"}}) {
            auto v = get(kCalendar, pk.first);
            if (!v || *v == range->attrOr(pk.second)) continue;
            int n;
            if (!tryParseInt(*v, n) || n < 0) {
                problems.push_back(std::string("[") + kCalendar + "] " + pk.first +
                                   " must be a whole number, not '" + *v + "'.");
                continue;
            }
            changed(kCalendar, pk.first, range->attrOr(pk.second), std::to_string(n));
            range->setAttr(pk.second, std::to_string(n));
        }
        for (const auto& pk : {std::pair<const char*, const char*>{"Start", "startDate"},
                               {"End", "endDate"}}) {
            auto v = get(kCalendar, pk.first);
            NodePtr d = range->element(pk.second);
            if (!v || !d || replaceAll(*v, " ", "") == replaceAll(period(d), " ", "")) continue;
            std::string year, per;
            if (!IpmList::splitPeriod(*v, year, per)) {
                problems.push_back(std::string("[") + kCalendar + "] " + pk.first +
                                   " must be year->period (e.g. FY26->Jan), not '" + *v + "'.");
                continue;
            }
            changed(kCalendar, pk.first, period(d), year + "->" + per);
            d->setAttr("year", year);
            d->setAttr("period", per);
        }
    }

    // ---- Model Scope and the other slices ----
    auto scope = scopeDimensions(r);
    for (const NodePtr& s : shownSlices(r)) {
        const SliceDef* k = keyOf(s);
        if (isScopeHeader(r, s)) continue;
        std::vector<std::string> items = IpmList::splitList(membersOf(s));
        std::vector<std::string> after;
        bool perDim = perDimension(s, k->key, scope);
        if (perDim) {
            for (size_t i = 0; i < scope->size(); i++) {
                auto v = get(k->section, (*scope)[i]);
                after.push_back(!v ? items[i] : join(IpmList::splitList(*v), ","));
            }
        } else {
            auto v = get(k->section, k->key);
            if (!v) continue;
            after = IpmList::splitList(*v);
        }
        bool anyEmpty = after.empty();
        for (const std::string& x : after)
            if (x.empty()) anyEmpty = true;
        if (anyEmpty) {
            problems.push_back(std::string("[") + k->section + "] " +
                               (perDim ? "the Model Scope lines" : k->key) + " can't be empty.");
            continue;
        }
        std::string joined = join(after, ",");
        if (joined == membersOf(s)) continue;
        std::string what = perDim ? "Model Scope" : k->key;
        if (items.size() + after.size() <= 12) {
            changed(k->section, what, IpmList::joinList(items), IpmList::joinList(after));
        } else {
            std::vector<std::string> added, removed;
            for (const std::string& x : after) {
                bool inOld = false;
                for (const std::string& y : items)
                    if (y == x) { inOld = true; break; }
                if (!inOld) added.push_back(x);
            }
            for (const std::string& y : items) {
                bool inNew = false;
                for (const std::string& x : after)
                    if (x == y) { inNew = true; break; }
                if (!inNew) removed.push_back(y);
            }
            std::vector<std::string> parts;
            if (!added.empty()) parts.push_back("added " + IpmList::joinList(added));
            if (!removed.empty()) parts.push_back("removed " + IpmList::joinList(removed));
            if (added.empty() && removed.empty()) parts.push_back("order changed");
            changes.push_back("[" + std::string(k->section) + "] " + what + ": " + join(parts, "; "));
        }
        s->setElementValue("MbrSelection", joined);
    }

    // ---- Prediction options ----
    JPtr options = optionsOf(r);
    if (options && options->isObject()) {
        bool any = false;
        for (auto& p : options->obj) {
            auto [section, key] = optionKey(p.first, multi);
            auto v = get(section, key);
            if (!v) continue;
            std::string problem;
            JPtr parsed = IpmList::parseTyped(p.second, *v, problem);
            if (!problem.empty()) {
                problems.push_back("[" + section + "] " + key + " " + problem + ", not '" + *v + "'.");
                continue;
            }
            if (JValue::deepEquals(parsed, p.second)) continue;
            changed(section, key, IpmList::show(p.second), IpmList::show(parsed));
            p.second = parsed;
            any = true;
        }
        if (any)
            if (NodePtr el = r->element("APPredictionOptions")) {
                el->removeNodes();
                el->add(Node::cdata(options->dump(false)));
            }
    }

    // ---- Outputs and drivers ----
    std::vector<std::string> featureSections;
    for (const auto& sec : ini)
        if (sec.first.find(kBar) != std::string::npos) featureSections.push_back(sec.first);
    JPtr mapping = multi ? mappingOf(r) : nullptr;
    if (mapping && mapping->isObject()) {
        if (applyFeatures(mapping, ini, ctx, get, used, problems, changes))
            if (NodePtr el = r->element("MLModelMapping")) {
                el->removeNodes();
                el->add(Node::cdata(mapping->dump(false)));
            }
    } else if (!featureSections.empty()) {
        problems.push_back("[" + featureSections[0] + "]: outputs and drivers are only part of " +
                           kAdvanced + ".");
    }

    // ---- Unknown sections and lines ----
    for (const auto& sec : ini) {
        bool isFeature = sec.first.find(kBar) != std::string::npos;
        bool knownStep = false;
        for (const char* s : kSteps)
            if (ieq(s, sec.first)) knownStep = true;
        if (!isFeature && !knownStep) {
            problems.push_back("[" + sec.first + "] is not a section of an Auto Predict job (they are: " +
                               join({kTypes, kCalendar, kHistorical, kFuture, kPrepare, kSettings}, ", ") +
                               ", and the outputs and drivers).");
            continue;
        }
        if (isFeature && !mapping) continue;
        for (const auto& kv : sec.second)
            if (!used.count(sec.first + "\x01" + kv.first))
                problems.push_back("[" + sec.first + "] unknown line '" + kv.first + "'.");
    }

    if (!problems.empty()) {
        std::vector<std::string> distinct;
        ISet seen;
        for (const std::string& p : problems)
            if (seen.insert(p).second) distinct.push_back(p);
        throw EpmException(fileName + " can't be deployed:\n\n• " + join(distinct, "\n• "));
    }
    Applied out;
    out.xmlText = IpmList::xmlText(doc);
    out.changes = changes;
    return out;
}

} // namespace AutoPredictIni

// ---------------------------------------------------------------- IpmCalendarIni.cs
namespace IpmCalendarIni {

namespace {

struct CalField { const char* key; const char* jsonKey; bool isList; };
const CalField kFields[] = {
    {"Cubes",                   "planType",             true},
    {"Members",                 "membersExpression",    false},
    {"Start",                   "startDate",            false},
    {"Current",                 "currentDate",          false},
    {"End",                     "endDate",              false},
    {"Historical periods",      "historicalPeriods",    false},
    {"Future periods",          "futurePeriods",        false},
    {"Date mapping frequency",  "dateMappingFreq",      false},
    {"Date mapping start date", "dateMappingStartDate", false},
    {"Dimensions",              "dims",                 true},
};
const char* kDescriptionKey = "Description";
const char* kIdJson = "id";

std::vector<NodePtr> calendarsOf(const Document& doc) {
    if (!doc.root) return {};
    return doc.root->elements("IPMCalendar");
}
JPtr detailsOf(const NodePtr& cal) {
    NodePtr d = cal->element("IPMCalendarDetails");
    std::string jsonText = d ? d->value() : "";
    if (trim(jsonText).empty()) return JValue::makeObject();
    bool ok = false;
    JPtr j = JValue::parse(jsonText, &ok);
    return ok && j && j->isObject() ? j : JValue::makeObject();
}
std::string showField(const JPtr& t, bool isList) {
    if (!isList) return IpmList::show(t);
    std::vector<std::string> items;
    if (t && t->isArray())
        for (const JPtr& x : t->arr)
            items.push_back(IpmList::quote(x && x->isString() ? x->s : IpmList::show(x)));
    return IpmList::joinList(items);
}

} // namespace

std::vector<IpmCalendar> read(const std::string& xmlText) {
    std::vector<IpmCalendar> out;
    Document doc = Document::parse(xmlText);
    for (const NodePtr& c : calendarsOf(doc)) {
        JPtr d = detailsOf(c);
        IpmCalendar cal;
        cal.name = c->attrOr("name");
        cal.id = d->getString(kIdJson) ? *d->getString(kIdJson) : "";
        if (JPtr pt = d->get("planType"); pt && pt->isArray())
            for (const JPtr& x : pt->arr)
                if (x && x->isString()) cal.cubes.push_back(x->s);
        out.push_back(std::move(cal));
    }
    return out;
}

std::string toIni(const std::string& xmlText, const std::string& application) {
    std::vector<std::string> L{
        "; Calendars — IPM · " + application,
        "; One section per calendar, named like it. Start, Current, End: year->period (substitution",
        "; variables allowed, e.g. &Budget_Year->Jan). Cubes and Dimensions: lists separated by commas.",
        "; Deploy (from this file) imports the calendars into Planning only. A new section adds a",
        "; calendar. Auto Predict jobs refer to a calendar by an ID kept out of sight: renaming a section",
        "; makes a new calendar, and a section removed here is kept as it is (remove calendars in EPM).",
        "",
    };
    Document doc = Document::parse(xmlText);
    for (const NodePtr& c : calendarsOf(doc)) {
        JPtr d = detailsOf(c);
        L.push_back("[" + c->attrOr("name") + "]");
        L.push_back(std::string(kDescriptionKey) + " = " + c->attrOr("description"));
        for (const CalField& f : kFields)
            if (d->hasKey(f.jsonKey))
                L.push_back(std::string(f.key) + " = " + showField(d->get(f.jsonKey), f.isList));
        for (const auto& p : d->obj) {
            if (p.first == kIdJson) continue;
            bool known = false;
            for (const CalField& f : kFields)
                if (p.first == f.jsonKey) { known = true; break; }
            if (!known) L.push_back(p.first + " = " + IpmList::show(p.second));
        }
        L.push_back("");
    }
    return trimEnd(join(L, "\n"), "\n") + "\n";
}

Applied apply(const std::string& xmlText, const std::string& iniText,
              const std::string& fileName, const std::string& modifiedBy) {
    GraphicalRule::IniSections ini;
    try {
        ini = GraphicalRule::parseIni(iniText);
    } catch (const FormatError& ex) {
        throw EpmException(fileName + ": " + ex.what());
    }

    Document doc = Document::parse(xmlText);
    if (!doc.root || doc.root->name != "IPMCalendars")
        throw EpmException("The pulled Calendar.xml has no <IPMCalendars>. Pull IPM again.");
    std::vector<std::string> problems, changes, notes;
    std::vector<NodePtr> before = calendarsOf(doc);
    std::vector<NodePtr> after;

    for (const auto& sec : ini) {
        std::string name = trim(sec.first);
        {
            std::map<std::string, int, ILess> counts;
            for (const auto& kv : sec.second)
                if (++counts[kv.first] == 2)
                    problems.push_back("[" + name + "] '" + kv.first + "' appears more than once.");
        }
        NodePtr old;
        for (const NodePtr& c : before)
            if (ieq(c->attrOr("name"), name)) { old = c; break; }
        NodePtr cal;
        if (old) cal = old->clone();
        else {
            cal = Node::makeElement("IPMCalendar");
            cal->setAttr("name", name);
            cal->setAttr("description", "");
            cal->setAttr("modifiedBy", modifiedBy);
            cal->add(Node::makeElement("IPMCalendarDetails"));
        }
        JPtr d = detailsOf(cal);
        std::string beforeJson = d->dump(false);
        std::string beforeDesc = cal->attrOr("description");
        if (!old) d->set(kIdJson, JValue::makeString(newGuid()));

        for (const auto& kv : sec.second) {
            std::string v = trim(kv.second);
            if (ieq(kv.first, kDescriptionKey)) {
                cal->setAttr("description", v);
                continue;
            }
            const CalField* field = nullptr;
            for (const CalField& f : kFields)
                if (ieq(f.key, kv.first)) { field = &f; break; }
            std::string jsonKey = field ? field->jsonKey : "";
            if (jsonKey.empty())
                for (const auto& p : d->obj)
                    if (p.first != kIdJson && ieq(p.first, kv.first)) { jsonKey = p.first; break; }
            if (jsonKey.empty()) {
                problems.push_back("[" + name + "] unknown line '" + kv.first + "'.");
                continue;
            }
            if (field && field->isList) {
                JPtr arr = JValue::makeArray();
                for (const std::string& item : IpmList::splitList(v))
                    arr->push(JValue::makeString(IpmList::unquote(item)));
                d->set(jsonKey, arr);
                continue;
            }
            JPtr current = d->get(jsonKey);
            if (!current) {
                bool numeric = jsonKey == "historicalPeriods" || jsonKey == "futurePeriods" ||
                               jsonKey == "dateMappingFreq";
                current = numeric ? JValue::makeInt(0) : JValue::makeString("");
            }
            std::string problem;
            JPtr parsed = IpmList::parseTyped(current, v, problem);
            if (!problem.empty())
                problems.push_back("[" + name + "] " + kv.first + " " + problem + ", not '" + v + "'.");
            else
                d->set(jsonKey, parsed);
        }
        if (!old)
            for (const CalField& f : kFields)
                if (std::string(f.jsonKey) != "dateMappingStartDate" && !d->hasKey(f.jsonKey))
                    problems.push_back("[" + name + "] is a new calendar: '" + f.key + "' is needed.");

        if (NodePtr details = cal->element("IPMCalendarDetails")) {
            details->removeNodes();
            details->add(Node::cdata(d->dump(false)));
        }
        after.push_back(cal);
        if (!old) {
            changes.push_back("new calendar [" + name + "]");
        } else {
            if (beforeDesc != cal->attrOr("description"))
                changes.push_back("[" + name + "] " + kDescriptionKey + ": " + beforeDesc +
                                  " → " + cal->attrOr("description"));
            bool ok = false;
            JPtr was = JValue::parse(beforeJson, &ok);
            if (!ok || !was) was = JValue::makeObject();
            for (const auto& p : d->obj) {
                if (JValue::deepEquals(p.second, was->get(p.first))) continue;
                const CalField* f = nullptr;
                for (const CalField& x : kFields)
                    if (p.first == x.jsonKey) { f = &x; break; }
                std::string key = f ? f->key : p.first;
                bool isList = f && f->isList;
                changes.push_back("[" + name + "] " + key + ": " + showField(was->get(p.first), isList) +
                                  " → " + showField(p.second, isList));
            }
        }
    }
    for (const NodePtr& gone : before) {
        bool stillThere = false;
        for (const NodePtr& a : after)
            if (ieq(a->attrOr("name"), gone->attrOr("name"))) { stillThere = true; break; }
        if (!stillThere) {
            notes.push_back("[" + gone->attrOr("name") + "] isn't in " + fileName +
                            ": it is kept as it is (calendars are removed in EPM).");
            after.push_back(gone->clone());
        }
    }

    if (!problems.empty()) {
        std::vector<std::string> distinct;
        ISet seen;
        for (const std::string& p : problems)
            if (seen.insert(p).second) distinct.push_back(p);
        throw EpmException(fileName + " can't be deployed:\n\n• " + join(distinct, "\n• "));
    }
    doc.root->removeNodes();
    for (const NodePtr& a : after) doc.root->add(a);
    Applied out;
    out.xmlText = IpmList::xmlText(doc);
    out.changes = changes;
    out.notes = notes;
    return out;
}

} // namespace IpmCalendarIni

// ---------------------------------------------------------------- IpmService.cs (offline parts)

std::string IpmDeployPlan::label() const {
    if (kind == IpmFiles::Kind::AutoPredict) return "Auto Predict '" + artifactName + "'";
    if (kind == IpmFiles::Kind::Calendars) return "the IPM calendars";
    return "the IPM events";
}

namespace IpmService {

void writeEditFiles(const ConnectionConfig& cfg, IpmPullResult& result, const Progress& log) {
    std::string edit = IpmFiles::editDir(cfg);
    ReadOnlyScripts::clearFiles(edit);
    createDirs(edit);
    result.folder = edit;
    IpmContext ctx = IpmContext::forConnection(cfg);

    std::string global = IpmFiles::globalArtifactsDir(cfg.localFolderPath);
    std::string apDir = global.empty() ? "" : pathJoin(global, IpmFiles::AutoPredictFolder);
    if (!apDir.empty() && dirExists(apDir)) {
        std::string target = pathJoin(edit, IpmFiles::AutoPredictFolder);
        createDirs(target);
        std::vector<std::string> xmlFiles;
        for (const std::string& f : listFiles(apDir))
            if (iendsWith(f, ".xml")) xmlFiles.push_back(f);
        std::stable_sort(xmlFiles.begin(), xmlFiles.end(),
                         [](const std::string& a, const std::string& b) { return icompare(a, b) < 0; });
        for (const std::string& xmlFile : xmlFiles) {
            try {
                std::string xmlText = readFileOr(xmlFile, "");
                std::string name = AutoPredictIni::jobName(xmlText);
                writeFile(pathJoin(target, PathConstants::toFileName(name) + IpmFiles::AutoPredictSuffix),
                          AutoPredictIni::toIni(xmlText, ctx));
                result.autoPredictJobs++;
            } catch (const std::exception& ex) {
                report(log, "[WARN] " + fileName(xmlFile) + ": could not be written as an .ini — " + ex.what());
                result.skipped++;
            }
        }
    }

    std::string calendar = IpmFiles::pulledCalendar(cfg.localFolderPath);
    if (!calendar.empty() && fileExists(calendar)) {
        std::string xmlText = readFileOr(calendar, "");
        writeFile(pathJoin(edit, IpmFiles::CalendarsIni), IpmCalendarIni::toIni(xmlText, cfg.application));
        result.calendars = (int)ctx.calendars.size();
    }
    std::string events = IpmFiles::pulledEvents(cfg.localFolderPath);
    if (!events.empty() && fileExists(events)) {
        copyFile(events, pathJoin(edit, IpmFiles::EventsXml));
        setReadOnly(pathJoin(edit, IpmFiles::EventsXml), false);
        result.events = true;
    }
    ReadOnlyScripts::deleteEmptyFolders(edit);

    if (cfg.readOnly) {
        int marked = ReadOnlyScripts::apply(edit, true) +
                     ReadOnlyScripts::apply(IpmFiles::packageDir(cfg.localFolderPath), true);
        report(log, "Read-only connection: " + std::to_string(marked) + " IPM files marked read-only.");
    }
}

std::vector<LocalChanges::Change> scan(const ConnectionConfig& cfg) {
    std::vector<LocalChanges::Change> result;
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    std::string edit = IpmFiles::editDir(cfg);
    if (!dirExists(edit)) return result;
    for (const std::string& f : listFilesRecursive(edit)) {
        if (LocalChanges::isLocalCopy(f) || startsWith(fileName(f), ".")) continue;
        std::optional<std::string> reason;
        try {
            auto planOpt = plan(cfg, f);
            if (!planOpt) reason = "not in the last pull";
            else if (!planOpt->changes.empty() || !planOpt->notes.empty()) reason = "changed";
        } catch (const EpmException& ex) {
            reason = icontains(ex.what(), "isn't in the last IPM pull") ? "not in the last pull" : "changed";
        } catch (...) {
            reason = "changed";
        }
        if (reason) {
            std::string relPath = f;
            std::string r = trimEnd(root, "/");
            if (startsWith(relPath, r)) relPath = trimStart(relPath.substr(r.size()), "/");
            result.push_back({f, relPath, *reason});
        }
    }
    std::stable_sort(result.begin(), result.end(),
                     [](const LocalChanges::Change& a, const LocalChanges::Change& b) {
                         return icompare(a.relative, b.relative) < 0;
                     });
    return result;
}

std::vector<LocalChanges::Change> localCopies(const ConnectionConfig& cfg) {
    std::vector<LocalChanges::Change> out;
    std::string root = PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name);
    std::string edit = IpmFiles::editDir(cfg);
    if (!dirExists(edit)) return out;
    for (const std::string& f : listFilesRecursive(edit)) {
        if (!LocalChanges::isLocalCopy(f)) continue;
        std::string relPath = f;
        std::string r = trimEnd(root, "/");
        if (startsWith(relPath, r)) relPath = trimStart(relPath.substr(r.size()), "/");
        out.push_back({f, relPath, "local copy"});
    }
    return out;
}

std::optional<IpmDeployPlan> plan(const ConnectionConfig& cfg, const std::string& path) {
    std::string job;
    IpmFiles::Kind kind = IpmFiles::kindOf(path, &job);
    if (kind == IpmFiles::Kind::None) return std::nullopt;
    std::string text = readFileOr(path, "");
    std::string file = fileName(path);
    const std::string& local = cfg.localFolderPath;

    IpmDeployPlan out;
    out.kind = kind;
    switch (kind) {
        case IpmFiles::Kind::AutoPredict: {
            std::string pulled = IpmFiles::pulledAutoPredict(local, job);
            if (pulled.empty())
                throw EpmException("'" + job + "' isn't in the last IPM pull. Auto Predict jobs are created in EPM; "
                                   "pull IPM to get a new one (or one renamed there).");
            std::string xmlText = readFileOr(pulled, "");
            IpmContext ctx = IpmContext::forConnection(cfg);
            AutoPredictIni::Applied a = AutoPredictIni::apply(xmlText, text, ctx, file);
            out.artifactName = AutoPredictIni::jobName(xmlText);
            out.parentPath = IpmFiles::AutoPredictPath;
            out.pulledPath = pulled;
            out.xmlText = a.xmlText;
            out.changes = a.changes;
            return out;
        }
        case IpmFiles::Kind::Calendars: {
            std::string pulled = IpmFiles::pulledCalendar(local);
            if (pulled.empty() || !fileExists(pulled))
                throw EpmException("The calendars aren't in the last IPM pull. Pull IPM first.");
            IpmCalendarIni::Applied a = IpmCalendarIni::apply(readFileOr(pulled, ""), text, file, cfg.username);
            out.artifactName = IpmFiles::CalendarArtifact;
            out.parentPath = IpmFiles::GlobalArtifacts;
            out.pulledPath = pulled;
            out.xmlText = a.xmlText;
            out.changes = a.changes;
            out.notes = a.notes;
            return out;
        }
        default: {
            std::string pulled = IpmFiles::pulledEvents(local);
            if (pulled.empty() || !fileExists(pulled))
                throw EpmException("The events aren't in the last IPM pull. Pull IPM first.");
            xml::ParseError perr;
            Document check = Document::parse(text, &perr);
            if (!check.root)
                throw EpmException(file + " is not valid XML: " + perr.message);
            auto norm = [](const std::string& s) { return trim(replaceAll(s, "\r\n", "\n")); };
            out.artifactName = IpmFiles::EventsArtifact;
            out.parentPath = IpmFiles::GlobalArtifacts;
            out.pulledPath = pulled;
            out.xmlText = text;
            if (norm(text) != norm(readFileOr(pulled, ""))) out.changes.push_back(file);
            return out;
        }
    }
}

std::string buildPackage(const ConnectionConfig& cfg, const IpmDeployPlan& planIn) {
    std::string pkg = IpmFiles::packageDir(cfg.localFolderPath);
    std::string hp = IpmFiles::hpDir(cfg.localFolderPath);
    if (hp.empty()) throw EpmException("IPM was never pulled for this connection. Pull IPM first.");
    std::string hpFolder = fileName(hp);
    std::string resource = planIn.pulledPath;
    std::string hpTrim = trimEnd(hp, "/");
    if (startsWith(resource, hpTrim)) resource = trimStart(resource.substr(hpTrim.size()), "/");

    auto docText = [](const Document& doc) {
        std::string decl = doc.declaration.empty() ? "" : doc.declaration + "\n";
        return decl + doc.root->toCompactString();
    };

    auto manifest = [&](const std::string& path) {
        auto text = readFile(path);
        if (!text) throw EpmException(path + " is missing. Pull IPM again.");
        Document doc = Document::parse(*text);
        if (!doc.root) throw EpmException(path + " could not be read. Pull IPM again.");
        std::vector<NodePtr> tasks = doc.root->descendants("Task");
        if (ieq(doc.root->name, "Task")) tasks.insert(tasks.begin(), doc.root);
        for (const NodePtr& task : tasks) {
            for (const NodePtr& a : task->elements("Artifact")) a->remove();
            NodePtr artifact = Node::makeElement("Artifact");
            artifact->setAttr("recursive", "false");
            artifact->setAttr("parentPath", planIn.parentPath);
            artifact->setAttr("pattern", planIn.artifactName);
            task->add(artifact);
        }
        return docText(doc);
    };

    std::string listingPath = pathJoin(hp, "info", "listing.xml");
    auto listingText = readFile(listingPath);
    if (!listingText) throw EpmException(listingPath + " is missing. Pull IPM again.");
    Document listing = Document::parse(*listingText);
    if (!listing.root) throw EpmException(listingPath + " could not be read. Pull IPM again.");
    for (const NodePtr& e : listing.root->elements("resource")) {
        bool keep = ieq(e->attrOr("name"), planIn.artifactName) && ieq(e->attrOr("path"), planIn.parentPath);
        if (!keep) e->remove();
    }
    for (const NodePtr& e : listing.root->elements("folder")) {
        std::string folderPath = e->attrOr("path");
        bool keep = istartsWith(planIn.parentPath + "/", folderPath + "/");
        if (!keep) e->remove();
    }
    if (listing.root->elements("resource").empty()) {
        NodePtr res = Node::makeElement("resource");
        res->setAttr("name", planIn.artifactName);
        res->setAttr("id", planIn.artifactName);
        res->setAttr("type", planIn.isAutoPredict() ? "APJob"
                           : planIn.kind == IpmFiles::Kind::Calendars ? "IPM Calendar" : "IPM Event");
        res->setAttr("path", planIn.parentPath);
        res->setAttr("pathAlias", planIn.parentPath);
        listing.root->addFirst(res);
    }

    zip::Writer zipW;
    if (fileExists(pathJoin(pkg, "Export.xml")))
        zipW.add("Export.xml", manifest(pathJoin(pkg, "Export.xml")));
    zipW.add("Import.xml", manifest(pathJoin(pkg, "Import.xml")));
    zipW.add(hpFolder + "/Import.xml", manifest(pathJoin(hp, "Import.xml")));
    zipW.add(hpFolder + "/info/listing.xml", docText(listing));
    std::string sourceInfo = pathJoin(hp, "info", "sourceInfo.xml");
    if (auto si = readFile(sourceInfo)) zipW.add(hpFolder + "/info/sourceInfo.xml", *si);
    zipW.add(hpFolder + "/" + resource, planIn.xmlText);
    return zipW.finish();
}

std::vector<std::string> paginationDimensions(const ConnectionConfig& cfg, const std::string& jobName) {
    EpmMetadata md = EpmMetadata::load(cfg.localFolderPath);
    if (!md.hasDimensions()) return {};
    std::vector<std::string> cubes;
    try {
        std::string pulled = IpmFiles::pulledAutoPredict(cfg.localFolderPath, jobName);
        if (!pulled.empty()) {
            Document doc = Document::parse(readFileOr(pulled, ""));
            std::string calendarName = doc.root ? doc.root->attrOr("calendarName") : "";
            IpmContext ctx = IpmContext::forConnection(cfg);
            if (const IpmCalendar* c = ctx.calendar(calendarName)) cubes = c->cubes;
        }
    } catch (...) { /* defaults below */ }
    std::vector<std::string> dims;
    for (const std::string& cube : cubes) {
        auto it = md.dims->cubes.find(cube);
        if (it != md.dims->cubes.end())
            dims.insert(dims.end(), it->second.begin(), it->second.end());
    }
    if (dims.empty())
        for (const auto& kv : md.dims->byName) dims.push_back(kv.first);
    ISet seen;
    std::vector<std::string> out;
    for (const std::string& d : dims)
        if (seen.insert(d).second) out.push_back(d);
    std::stable_sort(out.begin(), out.end(),
                     [](const std::string& a, const std::string& b) { return icompare(a, b) < 0; });
    return out;
}

} // namespace IpmService

} // namespace cse
