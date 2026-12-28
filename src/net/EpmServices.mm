// Port of the online services. Section order: MetadataService, RuleChangeCheck,
// SnapshotService, DeployService, RuleExecutor, IpmService (online half).
#import <Foundation/Foundation.h>
#include "EpmServices.h"
#include "ConfigStore.h"
#include "CseZip.h"
#include "GraphicalRule.h"
#include "PathConstants.h"
#include "RuleSet.h"

namespace cse {

using json::JValue;
using json::JPtr;
using xml::Document;
using xml::NodePtr;

// ---------------------------------------------------------------- MetadataService.cs

namespace MetadataService {

namespace {

void flatten(const JPtr& node, EpmMetadata::DimensionInfo& info, bool isRoot, const std::string& parent) {
    std::string name = isRoot ? info.name : (node->getString("name") ? *node->getString("name") : "");
    auto fieldsOf = [](const JPtr& n) -> JPtr {
        if (!n || !n->isObject()) return nullptr;
        JPtr fields = JValue::makeObject();
        for (const auto& p : n->obj) {
            if (p.first == "name" || p.first == "alias" || p.first == "children") continue;
            JPtr v = p.second;
            if (!v || v->isNull()) continue;
            std::string text;
            switch (v->type) {
                case json::JType::Bool: text = v->b ? "true" : "false"; break;
                case json::JType::Int:
                case json::JType::Double: text = json::numberText(v); break;
                case json::JType::String: text = v->s; break;
                default: text = v->dump(false); break;
            }
            if (text.empty() || text == "[]" || text == "{}") continue;
            fields->set(p.first, JValue::makeString(text));
        }
        return fields->obj.empty() ? nullptr : fields;
    };
    if (isRoot) {
        info.fields = fieldsOf(node);
    } else if (!name.empty()) {
        info.members.push_back(name);
        std::string alias = node->getString("alias") ? *node->getString("alias") : "";
        bool hasAlias = !alias.empty() && alias != name;
        if (hasAlias) info.aliases.push_back(alias);
        EpmMetadata::MemberNode n;
        n.name = name;
        n.alias = hasAlias ? alias : "";
        n.parent = parent;
        n.fields = fieldsOf(node);
        info.nodes.push_back(std::move(n));
    }
    if (JPtr children = node->get("children"); children && children->isArray())
        for (const JPtr& child : children->arr)
            if (child && child->isObject()) flatten(child, info, false, name);
}

std::string urlEscape(const std::string& s) {
    @autoreleasepool {
        NSString* str = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding];
        NSString* escaped = [str stringByAddingPercentEncodingWithAllowedCharacters:
                                     [NSCharacterSet URLPathAllowedCharacterSet]];
        return escaped ? std::string([escaped UTF8String]) : s;
    }
}

} // namespace

MetadataResult pull(const ConnectionConfig& cfg, bool includeDimensions, const Progress& log,
                    const Progress& status, EpmClient* cancelClient) {
    MetadataResult result;
    result.dimensionsRequested = includeDimensions;
    auto logm = [&](const std::string& m) { report(log, "[metadata] " + m); };
    std::string varsText = "variables…";
    std::string dimsText = includeDimensions ? "dimensions waiting" : "";
    auto showStatus = [&]() {
        report(status, dimsText.empty() ? varsText : varsText + "; " + dimsText);
    };
    showStatus();

    EpmClient client(cfg);

    // ---- Substitution and user variables ----
    try {
        EpmMetadata::Variables vars;
        vars.pulledAt = localNowFormat("%Y-%m-%dT%H:%M:%S");
        bool ok = false;
        JPtr sv = JValue::parse(client.getLargeJson("substitutionvariables"), &ok);
        if (ok && sv)
            if (JPtr items = sv->get("items"); items && items->isArray())
                for (const JPtr& item : items->arr) {
                    if (!item || !item->isObject()) continue;
                    EpmMetadata::SubstitutionVariable x;
                    if (const std::string* s = item->getString("name")) x.name = *s;
                    if (const std::string* s = item->getString("value")) x.value = *s;
                    if (const std::string* s = item->getString("planType")) x.planType = *s;
                    vars.substitutionVariables.push_back(x);
                }
        JPtr uv = JValue::parse(client.getLargeJson("uservariables?offset=0&limit=-1"), &ok);
        if (ok && uv)
            if (JPtr items = uv->get("items"); items && items->isArray())
                for (const JPtr& item : items->arr) {
                    if (!item || !item->isObject()) continue;
                    EpmMetadata::UserVariable x;
                    if (const std::string* s = item->getString("name")) x.name = *s;
                    if (const std::string* s = item->getString("dimension")) x.dimension = *s;
                    if (const std::string* s = item->getString("definition")) x.definition = *s;
                    vars.userVariables.push_back(x);
                }
        EpmMetadata::saveVariables(cfg.localFolderPath, vars);
        result.substitutionVariables = (int)vars.substitutionVariables.size();
        result.userVariables = (int)vars.userVariables.size();
        logm(std::to_string(result.substitutionVariables) + " substitution variables, " +
             std::to_string(result.userVariables) + " user variables saved.");
        varsText = std::to_string(result.substitutionVariables) + " substitution, " +
                   std::to_string(result.userVariables) + " user variables";
    } catch (const std::exception& ex) {
        result.variablesError = ex.what();
        logm(std::string("Could not download substitution / user variables: ") + ex.what());
        varsText = "variables failed";
    }
    if (includeDimensions) dimsText = "cubes…";
    showStatus();
    if (!includeDimensions) return result;

    // ---- Dimensions and members ----
    try {
        EpmMetadata previous = EpmMetadata::load(cfg.localFolderPath);
        EpmMetadata::Dimensions dims;
        dims.pulledAt = localNowFormat("%Y-%m-%dT%H:%M:%S");

        bool ok = false;
        JPtr pt = JValue::parse(client.getLargeJson("plantypes"), &ok);
        std::vector<std::string> cubes;
        if (ok && pt)
            if (JPtr items = pt->get("items"); items && items->isArray())
                for (const JPtr& item : items->arr) {
                    if (!item || !item->isObject()) continue;
                    std::string cube;
                    if (const std::string* s = item->getString("cubeName")) cube = *s;
                    else if (const std::string* s2 = item->getString("planTypeName")) cube = *s2;
                    if (trim(cube).empty()) continue;
                    bool dup = false;
                    for (const std::string& c : cubes)
                        if (ieq(c, cube)) dup = true;
                    if (!dup) cubes.push_back(cube);
                }
        logm(std::to_string(cubes.size()) + " cubes: " + join(cubes, ", "));
        dimsText = "dimensions of " + std::to_string(cubes.size()) + " cubes…";
        showStatus();

        struct Pair { std::string cube, dim, dimType, density; };
        std::vector<Pair> pairs;
        for (const std::string& cube : cubes) {
            JPtr d = JValue::parse(
                client.getLargeJson("plantypes/" + urlEscape(cube) + "/dimensions?limit=-1"), &ok);
            std::vector<std::string> names;
            if (ok && d)
                if (JPtr items = d->get("items"); items && items->isArray())
                    for (const JPtr& item : items->arr) {
                        if (!item || !item->isObject()) continue;
                        std::string name = item->getString("name") ? *item->getString("name") : "";
                        if (trim(name).empty()) continue;
                        names.push_back(name);
                        pairs.push_back({cube, name,
                                         item->getString("dimType") ? *item->getString("dimType") : "",
                                         item->getString("density") ? *item->getString("density") : ""});
                    }
            dims.cubes[cube] = names;
            logm(cube + ": " + std::to_string(names.size()) + " dimensions");
        }

        std::vector<std::string> failed;
        int finished = 0;
        for (const Pair& pr : pairs) {
            if (cancelClient && cancelClient->cancelled()) throw EpmException("Cancelled.");
            try {
                std::string jsonText = client.getLargeJson(
                    "plantypes/" + urlEscape(pr.cube) + "/dimensions/" + urlEscape(pr.dim));
                bool parsed = false;
                JPtr root = JValue::parse(jsonText, &parsed);
                if (!parsed || !root) throw EpmException("the dimension response is not JSON");
                EpmMetadata::DimensionInfo info;
                info.name = pr.dim;
                info.dimType = pr.dimType;
                info.density = pr.density;
                flatten(root, info, true, pr.dim);
                // shared members: dedupe
                ISet seenM(info.members.begin(), info.members.end());
                info.members.assign(seenM.begin(), seenM.end());
                ISet seenA(info.aliases.begin(), info.aliases.end());
                info.aliases.assign(seenA.begin(), seenA.end());
                dims.byCube[pr.cube][pr.dim] = std::move(info);
                logm(pr.cube + " / " + pr.dim + ": " +
                     std::to_string(dims.byCube[pr.cube][pr.dim].members.size()) + " members");
            } catch (const std::exception& ex) {
                failed.push_back(pr.cube + "/" + pr.dim);
                logm(pr.cube + " / " + pr.dim + ": could not download its members — " + ex.what());
                const EpmMetadata::DimensionInfo* old =
                    previous.hasDimensions() ? previous.dims->get(pr.cube, pr.dim) : nullptr;
                if (old) dims.byCube[pr.cube][pr.dim] = *old;
            }
            finished++;
            dimsText = "dimensions " + std::to_string(finished) + " of " + std::to_string(pairs.size()) +
                       (failed.empty() ? "" : " (" + std::to_string(failed.size()) + " failed)");
            showStatus();
        }

        EpmMetadata::saveDimensions(cfg.localFolderPath, dims);
        dims.buildUnion();
        result.cubes = (int)dims.cubes.size();
        result.dimensions = (int)dims.byName.size();
        for (const auto& kv : dims.byName) result.members += (int)kv.second.members.size();
        if (!failed.empty())
            result.dimensionsError = std::to_string(failed.size()) + " dimension(s) failed: " +
                                     join(failed, ", ") + " (kept their previous members)";
        logm("Dimensions saved: " + std::to_string(result.dimensions) + " dimensions, " +
             std::to_string(result.members) + " members.");
    } catch (const std::exception& ex) {
        result.dimensionsError = ex.what();
        logm(std::string("Could not download dimensions: ") + ex.what() +
             " (the previous dimensions are kept)");
    }
    return result;
}

} // namespace MetadataService

// ---------------------------------------------------------------- RuleChangeCheck.cs

namespace RuleChangeCheck {

namespace {

const char* kCategory = "Calculation Manager";
const int kBaselineDays = 180;

struct Store {
    std::string pulledAtUtc;
    std::vector<ArtifactUpdate> baseline;
    std::map<std::string, ArtifactUpdate, ILess> deployed;
    ISet pendingOwn;
};

std::string storeFile(const std::string& localFolder) {
    return pathJoin(EpmMetadata::folder(localFolder), "rule_changes.json");
}

JPtr updateToJson(const ArtifactUpdate& u) {
    JPtr o = JValue::makeObject();
    o->set("ArtifactName", JValue::makeString(u.artifactName));
    o->set("ArtifactType", JValue::makeString(u.artifactType));
    o->set("ModifiedBy", JValue::makeString(u.modifiedBy));
    o->set("ModifiedDate", JValue::makeString(u.modifiedDate));
    o->set("Path", JValue::makeString(u.path));
    return o;
}
ArtifactUpdate updateFromJson(const JPtr& o) {
    ArtifactUpdate u;
    auto str = [&](const char* k) { return o->getString(k) ? *o->getString(k) : ""; };
    u.artifactName = str("ArtifactName");
    u.artifactType = str("ArtifactType");
    u.modifiedBy = str("ModifiedBy");
    u.modifiedDate = str("ModifiedDate");
    u.path = str("Path");
    return u;
}

std::optional<Store> loadStore(const std::string& localFolder) {
    auto text = readFile(storeFile(localFolder));
    if (!text) return std::nullopt;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return std::nullopt;
    Store s;
    if (const std::string* p = root->getString("PulledAtUtc")) s.pulledAtUtc = *p;
    if (JPtr b = root->get("Baseline"); b && b->isArray())
        for (const JPtr& o : b->arr)
            if (o && o->isObject()) s.baseline.push_back(updateFromJson(o));
    if (JPtr d = root->get("Deployed"); d && d->isObject())
        for (const auto& kv : d->obj)
            if (kv.second && kv.second->isObject()) s.deployed[kv.first] = updateFromJson(kv.second);
    if (JPtr p = root->get("PendingOwn"); p && p->isArray())
        for (const JPtr& x : p->arr)
            if (x && x->isString()) s.pendingOwn.insert(x->s);
    return s;
}

void saveStore(const std::string& localFolder, const Store& s) {
    createDirs(EpmMetadata::folder(localFolder));
    JPtr root = JValue::makeObject();
    root->set("PulledAtUtc", JValue::makeString(s.pulledAtUtc));
    JPtr baseline = JValue::makeArray();
    for (const ArtifactUpdate& u : s.baseline) baseline->push(updateToJson(u));
    root->set("Baseline", baseline);
    JPtr deployed = JValue::makeObject();
    for (const auto& kv : s.deployed) deployed->set(kv.first, updateToJson(kv.second));
    root->set("Deployed", deployed);
    JPtr pending = JValue::makeArray();
    for (const std::string& k : s.pendingOwn) pending->push(JValue::makeString(k));
    root->set("PendingOwn", pending);
    writeFile(storeFile(localFolder), root->dump(true));
}

std::vector<ArtifactUpdate> query(EpmClient& client, const std::string& artifactName,
                                  const std::string& startDate, const std::string& endDate) {
    JPtr body = JValue::makeObject();
    body->set("artifactName", JValue::makeString(artifactName));
    body->set("artifactType", JValue::makeString("*"));
    body->set("modifiedBy", JValue::makeString("*"));
    body->set("startDate", JValue::makeString(startDate));
    body->set("endDate", JValue::makeString(endDate));
    JPtr cats = JValue::makeArray();
    cats->push(JValue::makeString(kCategory));
    body->set("categories", cats);
    JPtr resp = client.postJson("/interop/rest/v2/migration/artifactupdates", body);
    if (!resp) throw EpmException("empty response from List Updated Artifacts");
    int status = 0;
    if (JPtr v = resp->get("status"); v && v->isNumber())
        status = v->type == json::JType::Int ? (int)v->i : (int)v->d;
    if (status != 0)
        throw EpmException("List Updated Artifacts returned status " + std::to_string(status) + ": " +
                           (resp->getString("details") ? *resp->getString("details") : ""));
    std::vector<ArtifactUpdate> out;
    if (JPtr items = resp->get("items"); items && items->isArray())
        for (const JPtr& i : items->arr) {
            if (!i || !i->isObject()) continue;
            ArtifactUpdate u;
            if (const std::string* s = i->getString("artifactName")) u.artifactName = *s;
            if (const std::string* s = i->getString("artifactType")) u.artifactType = *s;
            else if (const std::string* s2 = i->getString("artifacttype")) u.artifactType = *s2;
            if (const std::string* s = i->getString("modifiedBy")) u.modifiedBy = *s;
            if (const std::string* s = i->getString("modifiedDate")) u.modifiedDate = *s;
            if (const std::string* s = i->getString("path")) u.path = *s;
            if (!u.artifactName.empty()) out.push_back(u);
        }
    return out;
}

std::optional<double> parseEpmDate(const std::string& sIn) {
    @autoreleasepool {
        std::string s = trim(sIn);
        if (s.empty()) return std::nullopt;
        static NSArray* formats = @[
            @"MM/dd/yyyy HH:mm:ss", @"M/d/yyyy H:mm:ss", @"MM/dd/yyyy hh:mm:ss a", @"M/d/yyyy h:mm:ss a",
            @"MM/dd/yyyy HH:mm", @"MM/dd/yyyy",
            @"yyyy-MM-dd HH:mm:ss", @"yyyy-MM-dd HH:mm:ss.SSS", @"yyyy-MM-dd'T'HH:mm:ss",
            @"yyyy-MM-dd HH:mm", @"yyyy-MM-dd",
        ];
        NSString* str = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding];
        for (NSString* fmt in formats) {
            NSDateFormatter* f = [NSDateFormatter new];
            f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
            f.dateFormat = fmt;
            NSDate* d = [f dateFromString:str];
            if (d) return d.timeIntervalSince1970;
        }
        return std::nullopt;
    }
}

bool newer(const std::string& a, const std::string& b) {
    auto da = parseEpmDate(a), db = parseEpmDate(b);
    if (da && db) return *da > *db;
    return a > b;
}

bool sameUser(const std::string& a, const std::string& b) {
    auto norm = [](const std::string& s) {
        std::string t = trim(s);
        size_t at = t.find('@');
        return at != std::string::npos && at > 0 ? t.substr(0, at) : t;
    };
    return ieq(norm(a), norm(b));
}

bool pathHasSegment(const std::string& path, const std::string& segment) {
    if (path.empty() || segment.empty()) return false;
    for (const std::string& p : split(path, '/'))
        if (ieq(p, segment)) return true;
    return false;
}

std::optional<ArtifactUpdate> latestOf(const std::vector<ArtifactUpdate>& items,
                                       const std::string& ruleName, const std::string& cube) {
    std::vector<const ArtifactUpdate*> named;
    for (const ArtifactUpdate& u : items)
        if (ieq(u.artifactName, ruleName)) named.push_back(&u);
    std::vector<const ArtifactUpdate*> inCube;
    for (const ArtifactUpdate* u : named)
        if (pathHasSegment(u->path, cube)) inCube.push_back(u);
    if (!inCube.empty()) named = inCube;
    const ArtifactUpdate* best = nullptr;
    for (const ArtifactUpdate* u : named)
        if (!best || newer(u->modifiedDate, best->modifiedDate)) best = u;
    if (!best) return std::nullopt;
    return *best;
}

std::string dayOffset(int days) {
    @autoreleasepool {
        NSDate* d = [NSDate dateWithTimeIntervalSinceNow:days * 86400.0];
        NSDateFormatter* f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        f.dateFormat = @"yyyy-MM-dd";
        return std::string([[f stringFromDate:d] UTF8String]);
    }
}

std::string keyOf(const std::string& planType, const std::string& cube, const std::string& rule) {
    return planType + "/" + cube + "/" + rule;
}

} // namespace

std::string showDate(const std::string& s) {
    @autoreleasepool {
        auto t = parseEpmDate(s);
        if (!t) return s;
        NSDateFormatter* f = [NSDateFormatter new];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        f.dateFormat = @"yyyy-MM-dd HH:mm";
        return std::string([[f stringFromDate:[NSDate dateWithTimeIntervalSince1970:*t]] UTF8String]) + " UTC";
    }
}

void recordBaseline(EpmClient& client, const ConnectionConfig& cfg, const Progress& log) {
    try {
        std::vector<ArtifactUpdate> items = query(client, "*", dayOffset(-kBaselineDays), dayOffset(1));
        Store s;
        s.pulledAtUtc = utcNowFormat("%Y-%m-%d %H:%M:%S");
        s.baseline = items;
        saveStore(cfg.localFolderPath, s);
        report(log, "Change tracking: " + std::to_string(items.size()) + " Calculation Manager change(s) in "
                    "the last " + std::to_string(kBaselineDays) + " days recorded (Deploy warns about newer ones).");
    } catch (const std::exception& ex) {
        report(log, std::string("[WARN] Change tracking unavailable (") + ex.what() +
                    "): Deploy can't warn about rules changed in EPM after this pull.");
        deleteFile(storeFile(cfg.localFolderPath));
    }
}

Result check(const ConnectionConfig& cfg, const std::string& planType, const std::string& cube,
             const std::string& ruleName) {
    auto store = loadStore(cfg.localFolderPath);
    Result result;
    if (!store) {
        result.note = "not checked: no change-tracking data — pull once with this version";
        return result;
    }
    result.pulledAtUtc = store->pulledAtUtc;

    std::string key = keyOf(planType, cube, ruleName);
    std::vector<ArtifactUpdate> now;
    {
        EpmClient client(cfg);
        now = query(client, ruleName, dayOffset(-kBaselineDays - 2), dayOffset(1));
    }
    auto latest = latestOf(now, ruleName, cube);
    if (!latest) {
        result.note = "no change since the pull";
        return result;
    }

    if (store->pendingOwn.count(key) && sameUser(latest->modifiedBy, cfg.username)) {
        store->pendingOwn.erase(key);
        store->deployed[key] = *latest;
        saveStore(cfg.localFolderPath, *store);
        result.note = "the latest change is this Mac's deploy";
        return result;
    }

    std::optional<ArtifactUpdate> baseline;
    auto dit = store->deployed.find(key);
    if (dit != store->deployed.end()) baseline = dit->second;
    else baseline = latestOf(store->baseline, ruleName, cube);
    if (!baseline || newer(latest->modifiedDate, baseline->modifiedDate))
        result.conflict = latest;
    else
        result.note = "no change since the pull";
    return result;
}

std::optional<PullCheck> changesSincePull(const ConnectionConfig& cfg) {
    auto store = loadStore(cfg.localFolderPath);
    if (!store) return std::nullopt;
    std::vector<ArtifactUpdate> now;
    {
        EpmClient client(cfg);
        now = query(client, "*", dayOffset(-kBaselineDays - 2), dayOffset(1));
    }
    PullCheck result;
    result.pulledAtUtc = store->pulledAtUtc;

    std::map<std::string, std::vector<const ArtifactUpdate*>> groups;
    std::vector<std::string> order;
    for (const ArtifactUpdate& u : now) {
        std::string key = lower(u.artifactName) + "\x01" + lower(u.path);
        if (!groups.count(key)) order.push_back(key);
        groups[key].push_back(&u);
    }
    for (const std::string& key : order) {
        const ArtifactUpdate* latest = nullptr;
        for (const ArtifactUpdate* u : groups[key])
            if (!latest || newer(u->modifiedDate, latest->modifiedDate)) latest = u;

        const ArtifactUpdate* baseline = nullptr;
        for (const ArtifactUpdate& b : store->baseline)
            if (ieq(b.artifactName, latest->artifactName) && ieq(b.path, latest->path))
                if (!baseline || newer(b.modifiedDate, baseline->modifiedDate)) baseline = &b;
        if (baseline && !newer(latest->modifiedDate, baseline->modifiedDate)) continue;

        bool own = false;
        for (const auto& kv : store->deployed)
            if (ieq(kv.second.artifactName, latest->artifactName) &&
                !newer(latest->modifiedDate, kv.second.modifiedDate))
                own = true;
        if (!own && sameUser(latest->modifiedBy, cfg.username))
            for (const std::string& k : store->pendingOwn)
                if (iendsWith(k, "/" + latest->artifactName)) own = true;
        if (!own) result.changed.push_back(*latest);
    }
    return result;
}

void recordOwnDeploy(EpmClient& client, const ConnectionConfig& cfg, const std::string& planType,
                     const std::string& cube, const std::string& ruleName, const Progress& log) {
    auto store = loadStore(cfg.localFolderPath);
    if (!store) return;
    std::string key = keyOf(planType, cube, ruleName);
    try {
        auto latest = latestOf(query(client, ruleName, dayOffset(-1), dayOffset(1)), ruleName, cube);
        if (latest && sameUser(latest->modifiedBy, cfg.username)) {
            store->deployed[key] = *latest;
            store->pendingOwn.erase(key);
        } else store->pendingOwn.insert(key);
    } catch (const std::exception& ex) {
        store->pendingOwn.insert(key);
        report(log, std::string("  Change tracking: could not read the rule's new change date (") +
                    ex.what() + ").");
    }
    saveStore(cfg.localFolderPath, *store);
}

} // namespace RuleChangeCheck

// ---------------------------------------------------------------- SnapshotService.cs

namespace SnapshotService {

namespace {

std::string lastSegment(const std::string& url) {
    std::string u = trimEnd(url, "/");
    size_t slash = u.find_last_of('/');
    return slash != std::string::npos ? u.substr(slash + 1) : u;
}

void downloadSnapshot(EpmClient& client, const std::string& snapshotName, const std::string& tempZip,
                      const Progress& progress) {
    report(progress, "Requesting download of '" + snapshotName + ".zip'…");
    MigrationExportResponse downloadResp = client.initiateSnapshotDownload(snapshotName);
    report(progress, "Download response: status=" + std::to_string(downloadResp.status) +
                     ", links=" + std::to_string(downloadResp.links.size()));

    InteropJobStatusResponse completed;
    bool haveCompleted = false;
    if (downloadResp.status == -1) {
        std::string dlStatusUrl = downloadResp.jobStatusUrl();
        if (dlStatusUrl.empty())
            throw EpmException("Download response had status=-1 but no 'Job Status' link to poll.");
        report(progress, "Download job accepted (ID: " + lastSegment(dlStatusUrl) +
                         "). Waiting for file to be ready…");
        completed = client.pollInteropJobByUrl(dlStatusUrl, 10 * 60);
        haveCompleted = true;
    } else if (downloadResp.status != 0) {
        throw EpmException("Download request returned unexpected status " +
                           std::to_string(downloadResp.status) + ".");
    }

    std::string fileUrl;
    if (haveCompleted)
        for (const EpmLink& l : completed.links)
            if (ieq(l.action, "GET") && !ieq(l.rel, "Job Status") && !ieq(l.rel, "self")) fileUrl = l.href;
    if (fileUrl.empty())
        fileUrl = client.serviceBaseUrl() + "/interop/rest/v1/files/outbox/" + snapshotName + ".zip";
    report(progress, "Fetching file from: " + fileUrl);
    client.getFile(fileUrl, tempZip);

    auto bytes = readFile(tempZip);
    size_t size = bytes ? bytes->size() : 0;
    report(progress, "Fetch complete (" + std::to_string(size) + " bytes). Validating…");
    if (!bytes || bytes->size() < 4 || (*bytes)[0] != 'P' || (*bytes)[1] != 'K')
        throw EpmException("Downloaded file is not a valid ZIP (" + std::to_string(size) +
                           " bytes). Server response:\n" + (bytes ? bytes->substr(0, 2000) : ""));
    report(progress, "ZIP valid (" + std::to_string(size / 1024) + " KB).");
}

std::string deleteSnapshotBestEffort(EpmClient& client, const std::string& snapshotName,
                                     const Progress& progress) {
    report(progress, "Deleting server snapshot '" + snapshotName + "'…");
    try {
        bool deleted = client.deleteSnapshot(snapshotName, progress);
        report(progress, deleted ? "Server snapshot deleted."
                                 : "Note: snapshot not found on server (may have been deleted already).");
        return deleted ? "" : "EPM Cloud reported the snapshot as not found.";
    } catch (const std::exception& ex) {
        report(progress, std::string("[WARN] Could not delete server snapshot: ") + ex.what());
        return ex.what();
    }
}

void pullIpmInto(const ConnectionConfig& cfg, PullResult& result, const Progress& progress,
                 const StepProgress& steps, bool alone, EpmClient** clientOut) {
    if (steps) steps(PullStep::Ipm);
    try {
        result.ipm = IpmService::pull(cfg, progress, clientOut);
    } catch (const std::exception& ex) {
        if (alone) throw;
        result.ipmError = ex.what();
        report(progress, std::string("[IPM] [WARN] ") + ex.what());
    }
}

} // namespace

PullResult pullCalculations(const ConnectionConfig& cfg, const Progress& progress,
                            const StepProgress& steps, bool includeDimensions,
                            const Progress& metadataStatus, bool includeCalculations,
                            bool includeMetadata, bool includeIpm, EpmClient** clientOut) {
    if (!includeCalculations && !includeMetadata && !includeIpm)
        throw EpmException("Nothing to pull.");
    PullResult result;

    // Metadata runs on its own queue, in parallel with the export.
    __block MetadataResult metadataResult;
    dispatch_semaphore_t metadataDone = dispatch_semaphore_create(0);
    if (includeMetadata) {
        ConnectionConfig cfgCopy = cfg;
        bool dims = includeDimensions;
        Progress log = progress, status = metadataStatus;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            try {
                metadataResult = MetadataService::pull(cfgCopy, dims, log, status);
            } catch (const std::exception& ex) {
                metadataResult.dimensionsRequested = dims;
                metadataResult.variablesError = ex.what();
            }
            dispatch_semaphore_signal(metadataDone);
        });
    }

    if (!includeCalculations) {
        if (includeMetadata) {
            if (steps) steps(PullStep::Metadata);
            dispatch_semaphore_wait(metadataDone, DISPATCH_TIME_FOREVER);
            result.metadata = metadataResult;
            report(progress, std::string("Variables") +
                             (includeDimensions ? ", dimensions and members" : "") +
                             " updated; the calculation scripts were left as they are.");
        }
        if (includeIpm) pullIpmInto(cfg, result, progress, steps, !includeMetadata, clientOut);
        return result;
    }

    std::string snapshotName = "AllCalcArtifacts_" + utcNowFormat("%Y%m%d_%H%M%S");
    std::string tempDir = pathJoin(std::string([NSTemporaryDirectory() UTF8String]),
                                   "CalcStudioEPM_" + newGuid());
    std::string tempZip = pathJoin(tempDir, snapshotName + ".zip");

    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    bool exportAccepted = false, cleanedUp = false;
    try {
        if (steps) steps(PullStep::RequestExport);
        report(progress, "Submitting 'Calculation Manager' export (snapshot: " + snapshotName + ")…");
        MigrationExportResponse exportResponse =
            client.exportMigrationCategory(snapshotName, "Calculation Manager");
        report(progress, "Export response: status=" + std::to_string(exportResponse.status) +
                         ", links=" + std::to_string(exportResponse.links.size()));
        std::string statusUrl = exportResponse.jobStatusUrl();
        if (statusUrl.empty())
            throw EpmException("Export response did not include a 'Job Status' link. Cannot poll for completion.");
        exportAccepted = true;
        report(progress, "Export job accepted (ID: " + lastSegment(statusUrl) + "). Polling for completion…");

        if (steps) steps(PullStep::WaitForExport);
        client.pollInteropJobByUrl(statusUrl, 30 * 60);
        report(progress, "Export job " + lastSegment(statusUrl) + " completed.");

        // What changed since the previous pull, then record the new baseline.
        try {
            auto since = RuleChangeCheck::changesSincePull(cfg);
            if (since) {
                result.previousPullLocal = since->pulledAtUtc;
                ISet seen;
                std::vector<std::string> names;
                for (const auto& c : since->changed)
                    if (seen.insert(c.artifactName).second) names.push_back(c.artifactName);
                result.changedSincePull = names;
                report(progress, "Change check: " + std::to_string(names.size()) +
                                 " Calculation Manager change(s) since the last pull.");
            }
        } catch (const std::exception& ex) {
            report(progress, std::string("Change check not possible: ") + ex.what());
        }
        RuleChangeCheck::recordBaseline(client, cfg, progress);

        if (steps) steps(PullStep::Download);
        createDirs(tempDir);
        std::string downloadError;
        for (int attempt = 1; attempt <= 2; attempt++) {
            try {
                downloadSnapshot(client, snapshotName, tempZip, progress);
                downloadError.clear();
                break;
            } catch (const std::exception& ex) {
                downloadError = ex.what();
                if (attempt == 1) {
                    report(progress, std::string("[WARN] Download failed: ") + ex.what());
                    report(progress, "Retrying the download once in 5 s…");
                    [NSThread sleepForTimeInterval:5];
                }
            }
        }

        if (steps) steps(PullStep::CleanUp);
        result.cleanupError = deleteSnapshotBestEffort(client, snapshotName, progress);
        cleanedUp = true;
        if (!downloadError.empty())
            throw EpmException("The download failed twice: " + downloadError +
                               (result.cleanupError.empty()
                                    ? " (the export was removed from EPM Cloud)"
                                    : " (the export could not be removed from EPM Cloud: " +
                                          result.cleanupError + ")"));

        if (steps) steps(PullStep::ExtractScripts);
        std::string calcManagerDir = pathJoin(cfg.localFolderPath, PathConstants::CalcManagerDirName);
        ReadOnlyScripts::clearDirectory(
            calcManagerDir, {PathConstants::getScriptsRootPath(cfg.localFolderPath, cfg.name)});
        createDirs(calcManagerDir);

        std::string zipError;
        if (!zip::extractFileToDirectory(tempZip, calcManagerDir, &zipError))
            throw EpmException("Could not extract the snapshot: " + zipError);
        report(progress, "Extraction complete. Parsing Calculation Manager XML files…");

        CalculationParser::ExtractResult extracted =
            CalculationParser::extractScripts(cfg.localFolderPath, cfg.name, progress);
        result.copied = extracted.copied;
        result.skipped = extracted.skipped;
        result.scriptsDir = extracted.scriptsDir;
        result.variables = extracted.variables;

        if (cfg.readOnly) {
            int marked = ReadOnlyScripts::apply(calcManagerDir, true);
            report(progress, "Read-only connection: " + std::to_string(marked) +
                             " pulled files marked read-only.");
        }

        if (includeMetadata) {
            if (steps) steps(PullStep::Metadata);
            report(progress, "Scripts ready; waiting for the metadata download to finish…");
            dispatch_semaphore_wait(metadataDone, DISPATCH_TIME_FOREVER);
            result.metadata = metadataResult;
        }
    } catch (const std::exception& ex) {
        if (includeMetadata) dispatch_semaphore_wait(metadataDone, DISPATCH_TIME_FOREVER);
        deleteTree(tempDir);
        if (exportAccepted && !cleanedUp) {
            report(progress, std::string("The pull stopped (") + ex.what() +
                             "). Removing the export from EPM Cloud so it isn't left behind…");
            deleteSnapshotBestEffort(client, snapshotName, progress);
        }
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    deleteTree(tempDir);
    report(progress, "Pull complete. All Calculation Manager scripts are up to date.");
    if (clientOut) *clientOut = nullptr;

    if (includeIpm) pullIpmInto(cfg, result, progress, steps, false, clientOut);
    return result;
}

} // namespace SnapshotService

// ---------------------------------------------------------------- DeployService.cs

namespace DeployService {

std::string buildSnapshotName(const std::string& username) {
    std::string part = username.empty() ? "User" : username;
    size_t at = part.find('@');
    if (at != std::string::npos && at > 0) part = part.substr(0, at);
    std::string safe;
    for (char c : part)
        safe += (isLetterOrDigitByte((unsigned char)c) || c == '_' || c == '-') ? c : '_';
    return "NPP_" + safe + "_" + utcNowFormat("%Y%m%d%H%M%S");
}

void uploadAndImport(EpmClient& client, const std::string& snapshotName, const std::string& zipBytes,
                     const std::string& what, DeployResult& result, const Progress& progress,
                     const StepProgress& steps) {
    if (steps) steps(DeployStep::Upload);
    try {
        client.uploadSnapshot(snapshotName, zipBytes, progress);
    } catch (const EpmException& ex) {
        throw EpmException(std::string("Upload failed: ") + ex.what());
    }
    report(progress, "Upload complete.");

    if (steps) steps(DeployStep::Import);
    report(progress, "Starting migration import job…");
    MigrationExportResponse importResp = client.importSnapshot(snapshotName);
    if (importResp.status > 0)
        throw EpmException("EPM rejected the import (status " + std::to_string(importResp.status) + "): " +
                           (importResp.details.empty() ? "(no details)" : importResp.details));
    if (importResp.status == 0) {
        report(progress, what + " deployed successfully to EPM Cloud (synchronous).");
        return;
    }
    std::string statusUrl = importResp.jobStatusUrl();
    if (statusUrl.empty())
        throw EpmException("Import response did not include a 'Job Status' link. Cannot poll for completion.");
    std::string jobId = trimEnd(statusUrl, "/");
    size_t slash = jobId.find_last_of('/');
    if (slash != std::string::npos) jobId = jobId.substr(slash + 1);
    result.jobId = jobId;
    report(progress, "Import job accepted (ID: " + jobId + "). Waiting for completion…");

    InteropJobStatusResponse finalStatus;
    try {
        finalStatus = client.pollInteropJobByUrl(statusUrl, 30 * 60);
    } catch (const EpmException& ex) {
        throw EpmException("Import job " + jobId + " failed: " + ex.what());
    }
    result.importDetails = trim(finalStatus.details);
    if (result.importDetails.empty())
        report(progress, what + " deployed successfully to EPM Cloud (job " + jobId + ").");
    else
        report(progress, what + " deployed (job " + jobId + "): " + finalStatus.details);
}

std::string cleanUpSnapshot(EpmClient& client, const std::string& snapshotName, const Progress& progress) {
    report(progress, "Deleting temporary snapshot '" + snapshotName + "'…");
    try {
        bool deleted = client.deleteSnapshot(snapshotName, progress);
        report(progress, deleted ? "Temporary snapshot deleted."
                                 : "Note: temporary snapshot not found on server.");
        return deleted ? "" : "EPM Cloud reported the snapshot as not found.";
    } catch (const std::exception& ex) {
        report(progress, std::string("Note: could not delete temporary snapshot: ") + ex.what());
        return ex.what();
    }
}

DeployResult deployRule(const ConnectionConfig& cfg, const std::string& planType,
                        const std::string& cube, const std::string& ruleName,
                        const DeployPlan& plan, const Progress& progress,
                        const StepProgress& steps, EpmClient** clientOut) {
    DeployResult result;
    std::string snapshotName = buildSnapshotName(cfg.username);
    report(progress, "Snapshot name: " + snapshotName + ".zip");

    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    if (steps) steps(DeployStep::BuildPackage);
    report(progress, "Building deployment package for " + plan.targetsText() + "…");
    for (const std::string& t : plan.inlinedTemplates)
        report(progress, "  Planning copy: inlined template " + t);
    for (const std::string& b : plan.planningBlockers)
        report(progress, "  [ACTION NEEDED] Not deployable to Planning: " + b);

    std::string deployedRuleXml;
    std::string zipBytes;
    try {
        zipBytes = PackageBuilder::build(
            cfg.application, planType, cube, ruleName, plan.content, cfg.username,
            cfg.localFolderPath, plan.planningScript, deployedRuleXml, progress,
            plan.ruleXml.empty() ? std::nullopt : std::optional<std::string>(plan.ruleXml));
    } catch (const EpmException&) {
        if (clientOut) *clientOut = nullptr;
        throw;
    } catch (const std::exception& ex) {
        if (clientOut) *clientOut = nullptr;
        throw EpmException(std::string("Failed to build deployment package: ") + ex.what());
    }
    report(progress, "Package built (" + std::to_string(zipBytes.size() / 1024) + " KB). Proceeding with upload…");

    try {
        uploadAndImport(client, snapshotName, zipBytes, "Rule '" + ruleName + "'", result, progress, steps);

        PackageBuilder::saveDeployedRuleXml(cfg.localFolderPath, planType, cube, ruleName, deployedRuleXml);
        PlanningPending::set(cfg.localFolderPath, planType, cube, ruleName, !plan.includesPlanning());
        RuleChangeCheck::recordOwnDeploy(client, cfg, planType, cube, ruleName, progress);

        if (steps) steps(DeployStep::CleanUp);
        result.cleanupError = cleanUpSnapshot(client, snapshotName, progress);
    } catch (...) {
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    if (clientOut) *clientOut = nullptr;
    return result;
}

DeployResult deployRuleSet(const ConnectionConfig& cfg, const std::string& application,
                           const std::string& ruleSetName, const DeployPlan& plan,
                           const Progress& progress, const StepProgress& steps, EpmClient** clientOut) {
    if (plan.ruleXml.empty()) throw EpmException("The RuleSet plan has no XML.");
    DeployResult result;
    std::string snapshotName = buildSnapshotName(cfg.username);
    report(progress, "Snapshot name: " + snapshotName + ".zip");

    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    try {
        if (steps) steps(DeployStep::BuildPackage);
        report(progress, "Building the deployment package for RuleSet '" + ruleSetName +
                         "' (Calculation Manager only)…");
        std::string zipBytes = PackageBuilder::buildRuleSet(application, ruleSetName, plan.ruleXml,
                                                            cfg.username, cfg.localFolderPath);
        report(progress, "Package built (" + std::to_string(zipBytes.size() / 1024) +
                         " KB). Proceeding with upload…");

        uploadAndImport(client, snapshotName, zipBytes, "RuleSet '" + ruleSetName + "'",
                        result, progress, steps);

        std::string pulled = RuleSet::pulledPath(cfg.localFolderPath, application, ruleSetName);
        writeFile(pulled, plan.ruleXml);

        RuleChangeCheck::recordOwnDeploy(client, cfg, application, RuleSet::FolderName, ruleSetName, progress);

        if (steps) steps(DeployStep::CleanUp);
        result.cleanupError = cleanUpSnapshot(client, snapshotName, progress);
    } catch (...) {
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    if (clientOut) *clientOut = nullptr;
    return result;
}

} // namespace DeployService

// ---------------------------------------------------------------- RuleExecutor.cs

namespace RuleExecutor {

std::string extractResponse(const std::string& details) {
    std::string s = lfOnly(details);
    RxMatch m = rxMatch(s, "^\\s*Log messages\\s*:[ \\t]*\\n?", rxIgnoreCase);
    if (m.ok && m.pos() == 0) s = s.substr((size_t)m.end());
    return trimEnd(s, "\n \t");
}

ExecuteResult executeJob(const ConnectionConfig& cfg, const std::string& jobType,
                         const std::string& jobName, const json::JPtr& parametersIn,
                         const std::string& what, const Progress& log,
                         const StepProgress& steps, EpmClient** clientOut) {
    if (trim(jobName).empty()) throw EpmException("Job name must not be empty.");
    JPtr parameters = parametersIn && parametersIn->isObject() ? parametersIn : JValue::makeObject();
    std::string lowerWhat = lower(what);
    ExecuteResult result;

    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    try {
        if (steps) steps(ExecuteStep::Submit);
        report(log, "Submitting " + jobType + " job '" + jobName + "'…");
        for (const auto& kv : parameters->obj)
            report(log, "  " + kv.first + " = " + IpmList::show(kv.second));

        JPtr body = JValue::makeObject();
        body->set("jobType", JValue::makeString(jobType));
        body->set("jobName", JValue::makeString(jobName));
        body->set("parameters", parameters);
        JPtr submittedRaw = client.postJson("jobs", body);
        if (!submittedRaw)
            throw EpmException("EPM Cloud returned an empty response to the job submission.");
        report(log, "  Response: " + submittedRaw->dump(false));

        PlanningJobStatus job;
        if (JPtr v = submittedRaw->get("jobId"); v && v->type == json::JType::Int) job.jobId = v->i;
        if (JPtr v = submittedRaw->get("status")) job.statusRaw = v->isString() ? v->s : v->asString();
        if (const std::string* v = submittedRaw->getString("details")) job.details = *v;
        if (const std::string* v = submittedRaw->getString("descriptiveStatus")) job.descriptiveStatus = *v;
        if (const std::string* v = submittedRaw->getString("jobStatus")) job.jobStatus = *v;
        result.jobId = job.jobId;
        report(log, what + " job " + std::to_string(job.jobId) + " submitted — " + job.statusText() + ".");

        if (steps) steps(ExecuteStep::Run);
        double deadline = [NSDate date].timeIntervalSince1970 + 30 * 60;
        std::string lastStatus = job.statusText();
        std::string finalJson;
        while (job.isRunning() && job.jobId > 0) {
            if (client.cancelled()) throw EpmException("Cancelled.");
            if ([NSDate date].timeIntervalSince1970 > deadline)
                throw EpmException(what + " job " + std::to_string(job.jobId) +
                                   " did not finish within 30 minutes. It may still be running — "
                                   "check the Jobs console in EPM Cloud.");
            [NSThread sleepForTimeInterval:EpmClient::jobPollIntervalSeconds()];
            job = client.getJobStatus(job.jobId);
            finalJson = job.rawJson;
            if (job.statusText() != lastStatus) {
                report(log, what + " job " + std::to_string(job.jobId) + ": " + job.statusText());
                lastStatus = job.statusText();
            }
        }
        if (!finalJson.empty()) report(log, "  Final status: " + finalJson);

        result.statusText = job.statusText();
        result.details = job.details;
        result.response = extractResponse(job.details);

        report(log, "");
        report(log, "──────── " + what + " output ────────");
        if (result.response.empty())
            report(log, "» (the " + lowerWhat + " returned no messages)");
        else
            for (const std::string& line : split(result.response, '\n'))
                report(log, "» " + line);
        report(log, "─────────────────────────────");

        result.succeeded = job.statusCode() == 0;
        if (!result.succeeded)
            result.failureMessage = "The " + lowerWhat + " finished with status '" + job.statusText() + "'." +
                                    (result.response.empty() ? "" : " See the response below.");
    } catch (...) {
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    if (clientOut) *clientOut = nullptr;
    return result;
}

ExecuteResult executeRule(const ConnectionConfig& cfg, const std::string& ruleName,
                          const IMap& rtpValues, const Progress& log,
                          const StepProgress& steps, EpmClient** clientOut) {
    if (trim(ruleName).empty()) throw EpmException("Rule name must not be empty.");
    JPtr parameters = JValue::makeObject();
    for (const auto& kv : rtpValues) parameters->set(kv.first, JValue::makeString(kv.second));
    return executeJob(cfg, "RULES", ruleName, parameters, "Rule", log, steps, clientOut);
}

} // namespace RuleExecutor

// ---------------------------------------------------------------- IpmService (online half)

namespace IpmService {

namespace {

// The migration category holding Planning's Global Artifacts, and the paths to export.
std::pair<std::string, std::vector<std::string>> findArtifacts(EpmClient& client, const std::string& app,
                                                               const Progress& log) {
    static const char* otherCategories[] = {
        "Calculation Manager", "Groups and Membership", "Document Repository",
        "Data Management", "Data Integration",
    };
    std::vector<std::string> categories;
    try {
        bool ok = false;
        JPtr list = JValue::parse(client.getLargeJson("/interop/rest/v2/migration/categories/list"), &ok);
        if (ok && list)
            if (JPtr items = list->get("items"); items && items->isArray())
                for (const JPtr& i : items->arr) {
                    if (!i || !i->isObject()) continue;
                    std::string n;
                    if (const std::string* s = i->getString("categoryName")) n = *s;
                    else if (const std::string* s2 = i->getString("name")) n = *s2;
                    if (trim(n).empty()) continue;
                    bool dup = false;
                    for (const std::string& c : categories)
                        if (ieq(c, n)) dup = true;
                    if (!dup) categories.push_back(n);
                }
        report(log, "[IPM] Migration categories: " + join(categories, ", "));
    } catch (const std::exception& ex) {
        report(log, std::string("[IPM] Could not list the migration categories: ") + ex.what());
    }
    if (categories.empty()) categories.push_back("Core");

    // Order: Core first, then names containing Planning, then the rest.
    std::stable_sort(categories.begin(), categories.end(), [](const std::string& a, const std::string& b) {
        auto rank = [](const std::string& c) {
            if (ieq(c, "Core")) return 0;
            if (icontains(c, "Planning")) return 1;
            return 2;
        };
        return rank(a) < rank(b);
    });

    std::vector<std::string> searched;
    for (const std::string& category : categories) {
        bool skip = false;
        for (const char* other : otherCategories)
            if (ieq(category, other)) skip = true;
        if (skip) continue;
        searched.push_back(category);

        JPtr tree;
        try {
            JPtr body = JValue::makeObject();
            body->set("categoryName", JValue::makeString(category));
            bool ok = false;
            tree = JValue::parse(
                client.postLargeJson("/interop/rest/v2/migration/categories/artifacts/list", body), &ok);
            if (!ok || !tree) throw EpmException("not JSON");
        } catch (const std::exception& ex) {
            report(log, "[IPM] '" + category + "': could not list its artifacts — " + ex.what());
            continue;
        }
        if (JPtr s = tree->get("status"); s && s->isNumber() && (s->type == json::JType::Int ? s->i : s->d) > 0) {
            report(log, "[IPM] '" + category + "': " +
                        (tree->getString("details") ? *tree->getString("details") : ""));
            continue;
        }

        std::vector<std::pair<std::string, std::string>> found;   // (what, path)
        std::function<void(const JPtr&, const std::string&)> walk =
            [&](const JPtr& nodes, const std::string& parent) {
                if (!nodes || !nodes->isArray()) return;
                for (const JPtr& n : nodes->arr) {
                    if (!n || !n->isObject()) continue;
                    std::string name;
                    if (const std::string* s = n->getString("name")) name = *s;
                    else if (const std::string* s2 = n->getString("displayName")) name = *s2;
                    std::string nodePath = n->getString("path") ? *n->getString("path") : "";
                    std::string full = trimEnd(nodePath, "/") + "/" + name;
                    if (ieq(parent, "Global Artifacts")) {
                        if (ieq(name, IpmFiles::AutoPredictFolder)) found.push_back({name, full + "/"});
                        else if (ieq(name, IpmFiles::CalendarArtifact) || ieq(name, IpmFiles::EventsArtifact))
                            found.push_back({name, full});
                    }
                    walk(n->get("children"), name);
                }
            };
        walk(tree->get("items"), "");
        if (found.empty()) {
            report(log, "[IPM] '" + category + "': no IPM artifacts.");
            continue;
        }

        std::vector<std::pair<std::string, std::string>> mine;
        for (const auto& f : found)
            if (icontains(f.second, "/" + app + "/")) mine.push_back(f);
        if (!mine.empty()) found = mine;
        std::vector<std::string> paths;
        ISet seenWhat;
        for (const auto& f : found)
            if (seenWhat.insert(f.first).second) paths.push_back(f.second);
        report(log, "[IPM] '" + category + "' holds the IPM artifacts: " + join(paths, " · "));
        return {category, paths};
    }
    throw EpmException(
        "EPM's migration lists don't show the IPM artifacts (Global Artifacts › Auto Predict, Calendar, "
        "Events) in any category searched (" + join(searched, ", ") + "). Check in EPM (Tools › Migration) "
        "that the application has them and that this user is a Service Administrator.");
}

// Unzips the export into {LocalFolder}/IPM (emptied first), keeping only the IPM artifacts.
void extractIpm(const ConnectionConfig& cfg, const std::string& zipPath, const Progress& log) {
    std::string dir = IpmFiles::packageDir(cfg.localFolderPath);
    ReadOnlyScripts::clearDirectory(dir);
    createDirs(dir);
    std::string zipError;
    if (!zip::extractFileToDirectory(zipPath, dir, &zipError))
        throw EpmException("Could not extract the IPM export: " + zipError);

    std::string hp = IpmFiles::hpDir(cfg.localFolderPath);
    if (hp.empty()) throw EpmException("The IPM export holds no Planning (HP-…) package.");
    for (const std::string& other : listDirs(dir)) {
        if (ieq(other, hp)) continue;
        report(log, "[IPM] Not part of IPM, removed: " + fileName(other));
        ReadOnlyScripts::deleteDirectory(other);
    }
    std::string resource = pathJoin(hp, "resource");
    std::string global = pathJoin(resource, "Global Artifacts") + "/";
    std::string autoPredict = pathJoin(trimEnd(global, "/"), IpmFiles::AutoPredictFolder) + "/";
    if (dirExists(resource))
        for (const std::string& f : listFilesRecursive(resource)) {
            bool keep = istartsWith(f, autoPredict) ||
                        ieq(f, global + std::string(IpmFiles::CalendarArtifact) + ".xml") ||
                        ieq(f, global + std::string(IpmFiles::EventsArtifact) + ".xml");
            if (keep) continue;
            report(log, "[IPM] Not part of IPM, removed: " + f.substr(resource.size() + 1));
            deleteFile(f);
        }
    ReadOnlyScripts::deleteEmptyFolders(resource);
}

} // namespace

IpmPullResult pull(const ConnectionConfig& cfg, const Progress& log, EpmClient** clientOut) {
    auto logm = [&](const std::string& m) { report(log, "[IPM] " + m); };
    IpmPullResult result;
    std::string snapshotName = "IPM_" + utcNowFormat("%Y%m%d_%H%M%S");
    std::string tempDir = pathJoin(std::string([NSTemporaryDirectory() UTF8String]),
                                   "CalcStudioEPM_" + newGuid());
    std::string tempZip = pathJoin(tempDir, snapshotName + ".zip");

    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    try {
        auto [category, paths] = findArtifacts(client, cfg.application, log);

        logm("Submitting the IPM export from '" + category + "' (snapshot: " + snapshotName + "): " +
             join(paths, " · "));
        MigrationExportResponse exportResp =
            client.exportMigrationArtifacts(snapshotName, category, paths);
        if (exportResp.status > 0)
            throw EpmException("EPM rejected the IPM export (status " + std::to_string(exportResp.status) +
                               "): " + (exportResp.details.empty() ? "(no details)" : exportResp.details));
        bool cleanedUp = false;
        try {
            if (exportResp.status != 0) {
                std::string statusUrl = exportResp.jobStatusUrl();
                if (statusUrl.empty())
                    throw EpmException("The IPM export response has no 'Job Status' link to wait on.");
                logm("Export accepted; waiting for it…");
                InteropJobStatusResponse done = client.pollInteropJobByUrl(statusUrl, 30 * 60);
                logm("Export done. details='" + done.details + "'");
            }

            createDirs(tempDir);
            std::string downloadError;
            for (int attempt = 1; attempt <= 2; attempt++) {
                try {
                    // Same download flow as the calculations pull.
                    MigrationExportResponse dl = client.initiateSnapshotDownload(snapshotName);
                    if (dl.status == -1) {
                        std::string dlStatus = dl.jobStatusUrl();
                        if (dlStatus.empty())
                            throw EpmException("Download response had no 'Job Status' link.");
                        InteropJobStatusResponse completed = client.pollInteropJobByUrl(dlStatus, 10 * 60);
                        std::string fileUrl;
                        for (const EpmLink& l : completed.links)
                            if (ieq(l.action, "GET") && !ieq(l.rel, "Job Status") && !ieq(l.rel, "self"))
                                fileUrl = l.href;
                        if (fileUrl.empty())
                            fileUrl = client.serviceBaseUrl() + "/interop/rest/v1/files/outbox/" +
                                      snapshotName + ".zip";
                        client.getFile(fileUrl, tempZip);
                    } else if (dl.status == 0) {
                        client.getFile(client.serviceBaseUrl() + "/interop/rest/v1/files/outbox/" +
                                           snapshotName + ".zip",
                                       tempZip);
                    } else {
                        throw EpmException("Download request returned unexpected status " +
                                           std::to_string(dl.status) + ".");
                    }
                    downloadError.clear();
                    break;
                } catch (const std::exception& ex) {
                    downloadError = ex.what();
                    if (attempt == 1) {
                        logm(std::string("[WARN] Download failed: ") + ex.what() + ". Retrying once in 5 s…");
                        [NSThread sleepForTimeInterval:5];
                    }
                }
            }

            // Delete the snapshot whether or not the download worked.
            try {
                bool deleted = client.deleteSnapshot(snapshotName, log);
                result.cleanupError = deleted ? "" : "EPM Cloud reported the snapshot as not found.";
            } catch (const std::exception& ex) {
                result.cleanupError = ex.what();
            }
            cleanedUp = true;
            if (!downloadError.empty())
                throw EpmException("The IPM download failed twice: " + downloadError);

            extractIpm(cfg, tempZip, log);
            IpmService::writeEditFiles(cfg, result, log);
        } catch (const std::exception& ex) {
            if (!cleanedUp) {
                logm(std::string("The IPM pull stopped (") + ex.what() +
                     "). Removing its export from EPM Cloud…");
                try {
                    client.deleteSnapshot(snapshotName, log);
                } catch (...) { /* best effort */ }
            }
            throw;
        }
    } catch (...) {
        deleteTree(tempDir);
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    deleteTree(tempDir);
    if (clientOut) *clientOut = nullptr;
    logm("IPM ready in " + result.folder + ": " + std::to_string(result.autoPredictJobs) +
         " Auto Predict job(s), " + std::to_string(result.calendars) + " calendar(s)" +
         (result.events ? ", events." : "."));
    return result;
}

DeployResult deploy(const ConnectionConfig& cfg, const IpmDeployPlan& plan, const Progress& log,
                    const DeployService::StepProgress& steps, EpmClient** clientOut) {
    DeployResult result;
    std::string snapshotName = DeployService::buildSnapshotName(cfg.username);
    report(log, "Snapshot name: " + snapshotName + ".zip");
    EpmClient client(cfg);
    if (clientOut) *clientOut = &client;
    try {
        if (steps) steps(DeployStep::BuildPackage);
        report(log, "Building the deployment package for " + plan.label() + " (Planning only)…");
        std::string zipBytes;
        try {
            zipBytes = buildPackage(cfg, plan);
        } catch (const EpmException&) {
            throw;
        } catch (const std::exception& ex) {
            throw EpmException(std::string("Failed to build deployment package: ") + ex.what());
        }
        report(log, "Package built (" + std::to_string(zipBytes.size() / 1024) +
                    " KB). Proceeding with upload…");

        DeployService::uploadAndImport(client, snapshotName, zipBytes, plan.label(), result, log, steps);

        // What was imported is now the pulled version.
        if (!writeFile(plan.pulledPath, plan.xmlText))
            report(log, "  [WARN] Could not record the deployed version locally.");

        if (steps) steps(DeployStep::CleanUp);
        result.cleanupError = DeployService::cleanUpSnapshot(client, snapshotName, log);
    } catch (...) {
        if (clientOut) *clientOut = nullptr;
        throw;
    }
    if (clientOut) *clientOut = nullptr;
    return result;
}

ExecuteResult runAutoPredict(const ConnectionConfig& cfg, const std::string& jobName, bool forceRun,
                             const std::string& paginatedDim, const Progress& log,
                             const RuleExecutor::StepProgress& steps, EpmClient** clientOut) {
    JPtr parameters = JValue::makeObject();
    parameters->set("forceRun", JValue::makeBool(forceRun));
    parameters->set("paginatedDim", JValue::makeString(paginatedDim));
    return RuleExecutor::executeJob(cfg, AutoPredictJobType, jobName, parameters,
                                    AutoPredictJobType, log, steps, clientOut);
}

} // namespace IpmService

} // namespace cse
