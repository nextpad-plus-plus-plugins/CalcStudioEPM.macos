// Port of Epm/EpmClient.cs. NSURLSession with semaphore waits; credentials are
// pinned to the connection's own https host (EnsureSameService).
#import <Foundation/Foundation.h>
#include "EpmClient.h"
#include "ConfigStore.h"

namespace cse {

using json::JValue;
using json::JPtr;

static NSString* ns(const std::string& s) {
    return [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding] ?: @"";
}

// ---------------------------------------------------------------- response models

std::string MigrationExportResponse::jobStatusUrl() const {
    for (const EpmLink& l : links)
        if (ieq(l.rel, "Job Status")) return l.href;
    return "";
}

int PlanningJobStatus::statusCode() const {
    int n;
    if (tryParseInt(statusRaw, n)) return n;
    std::string s = !statusRaw.empty() ? statusRaw : !descriptiveStatus.empty() ? descriptiveStatus : jobStatus;
    if (icontains(s, "progress") || icontains(s, "process")) return -1;
    if (icontains(s, "complete")) return 0;
    return 1;
}
std::string PlanningJobStatus::statusText() const {
    if (!trim(descriptiveStatus).empty()) return descriptiveStatus;
    if (!trim(jobStatus).empty()) return jobStatus;
    switch (statusCode()) {
        case -1: return "Processing";
        case 0:  return "Completed";
        case 2:  return "Cancel pending";
        case 3:  return "Cancelled";
        case 4:  return "Invalid parameter";
        default: return "Error";
    }
}

// ---------------------------------------------------------------- impl

struct EpmClient::Impl {
    ConnectionConfig config;
    NSURLSession* session = nil;
    std::string authHeader;      // "Basic <base64>"
    std::string serviceHost;     // host:port the credentials may go to
    int servicePort = 443;

    std::string planningBase() const {
        return trimEnd(config.serviceBaseUrl, "/") + "/HyperionPlanning/rest/v3/applications/" +
               su([ns(config.application)
                      stringByAddingPercentEncodingWithAllowedCharacters:
                          [NSCharacterSet URLPathAllowedCharacterSet]]);
    }
    static std::string su(NSString* s) { return s ? std::string([s UTF8String]) : std::string(); }

    void ensureSameService(NSURL* target) const {
        if (target && ieq(su(target.scheme), "https") && ieq(su(target.host), serviceHost)) {
            int port = target.port ? target.port.intValue : 443;
            if (port == servicePort) return;
        }
        std::string where = target ? su(target.scheme) + "://" + su(target.host) : "(no address)";
        throw EpmException("Refused to send the EPM credentials to " + where +
                           ": it is not the connection's service https://" + serviceHost + ".");
    }

    struct Response {
        long status = 0;
        std::string body;
    };

    Response send(const std::string& method, const std::string& url, const std::string& contentType,
                  const std::string& body, double timeoutSeconds, const std::string& destPath = "",
                  const IMap& extraHeaders = {}) {
        @autoreleasepool {
            NSURL* u = [NSURL URLWithString:ns(url)];
            if (!u) throw EpmException("Invalid URL: " + url);
            ensureSameService(u);

            NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:u];
            req.HTTPMethod = ns(method);
            req.timeoutInterval = timeoutSeconds;
            [req setValue:ns(authHeader) forHTTPHeaderField:@"Authorization"];
            [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
            if (!contentType.empty()) [req setValue:ns(contentType) forHTTPHeaderField:@"Content-Type"];
            for (const auto& kv : extraHeaders)
                [req setValue:ns(kv.second) forHTTPHeaderField:ns(kv.first)];
            if (!body.empty() || method == "PATCH" || method == "POST")
                req.HTTPBody = [NSData dataWithBytes:body.data() length:body.size()];

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSData* data = nil;
            __block NSURLResponse* response = nil;
            __block NSError* error = nil;
            NSURLSessionDataTask* task =
                [session dataTaskWithRequest:req
                           completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
                               data = d;
                               response = r;
                               error = e;
                               dispatch_semaphore_signal(sem);
                           }];
            [task resume];
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

            if (error)
                throw EpmException("HTTP error calling " + method + " " + url + ": " +
                                   su(error.localizedDescription));
            Response out;
            if ([response isKindOfClass:[NSHTTPURLResponse class]])
                out.status = ((NSHTTPURLResponse*)response).statusCode;
            if (data) out.body.assign((const char*)data.bytes, data.length);
            if (!destPath.empty() && out.status >= 200 && out.status < 300) {
                createDirs(dirName(destPath));
                if (!writeFile(destPath, out.body))
                    throw EpmException("Could not save the download to " + destPath);
            }
            return out;
        }
    }

    Response ensureSuccess(Response r, const std::string& what) {
        if (r.status >= 200 && r.status < 300) return r;
        if (r.status == 401) Credentials::forgetSession(config);
        std::string detail = trim(r.body).empty() ? "HTTP " + std::to_string(r.status) : r.body;
        throw EpmException("EPM API returned HTTP " + std::to_string(r.status) + ": " + detail, (int)r.status);
    }
};

// ---------------------------------------------------------------- client

EpmClient::EpmClient(const ConnectionConfig& config) : _impl(new Impl) {
    _impl->config = config;

    NSURL* u = [NSURL URLWithString:ns(trim(config.serviceBaseUrl))];
    if (!u || !ieq(Impl::su(u.scheme), "https") || trim(Impl::su(u.host)).empty())
        throw EpmException("The service URL of the connection '" + config.name +
                           "' must be an https:// address (it is '" + config.serviceBaseUrl +
                           "'). Correct it in Configure EPM Connection.");
    _impl->serviceHost = Impl::su(u.host);
    _impl->servicePort = u.port ? u.port.intValue : 443;

    auto password = Credentials::getPassword(config);
    if (!password)
        throw EpmException("No password is available for the connection '" + config.name +
                           "'. Run the action again and enter it when asked.");
    std::string credentials = config.username + ":" + *password;
    _impl->authHeader = "Basic " + base64Encode((const unsigned char*)credentials.data(), credentials.size());

    NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.HTTPAdditionalHeaders = @{};
    cfg.timeoutIntervalForRequest = 120;
    _impl->session = [NSURLSession sessionWithConfiguration:cfg];
}

EpmClient::~EpmClient() {
    if (_impl && _impl->session) [_impl->session invalidateAndCancel];
}

std::string EpmClient::planningBase() const { return _impl->planningBase(); }
std::string EpmClient::interopBase() const {
    return trimEnd(_impl->config.serviceBaseUrl, "/") + "/interop/rest/v1";
}
std::string EpmClient::serviceBaseUrl() const { return trimEnd(_impl->config.serviceBaseUrl, "/"); }

static std::string resolveUrl(EpmClient::Impl* impl, const std::string& relativeUrl) {
    if (istartsWith(relativeUrl, "http://") || istartsWith(relativeUrl, "https://")) return relativeUrl;
    if (istartsWith(relativeUrl, "/interop"))
        return trimEnd(impl->config.serviceBaseUrl, "/") + relativeUrl;
    return trimEnd(impl->planningBase(), "/") + "/" + trimStart(relativeUrl, "/");
}

std::string EpmClient::getLargeJson(const std::string& relativeUrl) {
    auto r = _impl->ensureSuccess(_impl->send("GET", resolveUrl(_impl.get(), relativeUrl), "", "", 120), relativeUrl);
    return r.body;
}
json::JPtr EpmClient::getJson(const std::string& relativeUrl) {
    auto r = _impl->ensureSuccess(_impl->send("GET", resolveUrl(_impl.get(), relativeUrl), "", "", 30), relativeUrl);
    bool ok = false;
    JPtr j = JValue::parse(r.body, &ok);
    return ok ? j : nullptr;
}
json::JPtr EpmClient::postJson(const std::string& relativeUrl, const json::JPtr& body) {
    std::string payload = body ? body->dump(false) : "{}";
    auto r = _impl->ensureSuccess(
        _impl->send("POST", resolveUrl(_impl.get(), relativeUrl), "application/json", payload, 30), relativeUrl);
    bool ok = false;
    JPtr j = JValue::parse(r.body, &ok);
    return ok ? j : nullptr;
}
std::string EpmClient::postLargeJson(const std::string& relativeUrl, const json::JPtr& body) {
    std::string payload = body ? body->dump(false) : "{}";
    auto r = _impl->ensureSuccess(
        _impl->send("POST", resolveUrl(_impl.get(), relativeUrl), "application/json", payload, 120), relativeUrl);
    return r.body;
}

void EpmClient::downloadFile(const std::string& url, const std::string& destPath) {
    _impl->ensureSuccess(_impl->send("GET", url, "", "", 120, destPath), url);
}

void EpmClient::testConnection() {
    _impl->ensureSuccess(_impl->send("GET", _impl->planningBase(), "", "", 30), "connection test");
}

PlanningJobStatus EpmClient::getJobStatus(long long jobId) {
    JPtr raw = getJson("jobs/" + std::to_string(jobId));
    if (!raw) throw EpmException("Received an empty status response for job " + std::to_string(jobId) + ".");
    PlanningJobStatus s;
    s.rawJson = raw->dump(false);
    if (JPtr v = raw->get("jobId"); v && v->type == json::JType::Int) s.jobId = v->i;
    if (const std::string* v = raw->getString("jobName")) s.jobName = *v;
    if (JPtr v = raw->get("status")) s.statusRaw = v->isString() ? v->s : v->asString();
    if (const std::string* v = raw->getString("details")) s.details = *v;
    if (const std::string* v = raw->getString("descriptiveStatus")) s.descriptiveStatus = *v;
    if (const std::string* v = raw->getString("jobStatus")) s.jobStatus = *v;
    return s;
}

static MigrationExportResponse parseMigrationResponse(const std::string& body) {
    MigrationExportResponse out;
    bool ok = false;
    JPtr root = JValue::parse(body, &ok);
    if (!ok || !root || !root->isObject()) return out;
    if (JPtr v = root->get("status"); v && v->isNumber())
        out.status = v->type == json::JType::Int ? (int)v->i : (int)v->d;
    if (const std::string* v = root->getString("details")) out.details = *v;
    if (JPtr links = root->get("links"); links && links->isArray())
        for (const JPtr& l : links->arr) {
            if (!l || !l->isObject()) continue;
            EpmLink link;
            if (const std::string* s = l->getString("href")) link.href = *s;
            if (const std::string* s = l->getString("action")) link.action = *s;
            if (const std::string* s = l->getString("rel")) link.rel = *s;
            out.links.push_back(link);
        }
    return out;
}

MigrationExportResponse EpmClient::exportMigrationCategory(const std::string& snapshotName,
                                                           const std::string& categoryName) {
    JPtr body = JValue::makeObject();
    body->set("snapshotName", JValue::makeString(snapshotName));
    JPtr cats = JValue::makeArray();
    JPtr cat = JValue::makeObject();
    cat->set("categoryName", JValue::makeString(categoryName));
    cats->push(cat);
    body->set("categories", cats);
    std::string url = serviceBaseUrl() + "/interop/rest/v2/migration/categories/artifacts/export";
    auto r = _impl->ensureSuccess(_impl->send("POST", url, "application/json", body->dump(false), 30), url);
    return parseMigrationResponse(r.body);
}

MigrationExportResponse EpmClient::exportMigrationArtifacts(const std::string& snapshotName,
                                                            const std::string& categoryName,
                                                            const std::vector<std::string>& selectedArtifacts) {
    JPtr body = JValue::makeObject();
    body->set("snapshotName", JValue::makeString(snapshotName));
    JPtr cats = JValue::makeArray();
    JPtr cat = JValue::makeObject();
    cat->set("categoryName", JValue::makeString(categoryName));
    JPtr sel = JValue::makeArray();
    for (const std::string& a : selectedArtifacts) sel->push(JValue::makeString(a));
    cat->set("selectedArtifacts", sel);
    cats->push(cat);
    body->set("categories", cats);
    std::string url = serviceBaseUrl() + "/interop/rest/v2/migration/categories/artifacts/export";
    auto r = _impl->ensureSuccess(_impl->send("POST", url, "application/json", body->dump(false), 30), url);
    return parseMigrationResponse(r.body);
}

MigrationExportResponse EpmClient::initiateSnapshotDownload(const std::string& snapshotName) {
    JPtr body = JValue::makeObject();
    body->set("fileName", JValue::makeString(snapshotName + ".zip"));
    std::string url = serviceBaseUrl() + "/interop/rest/v2/files/download";
    auto r = _impl->ensureSuccess(_impl->send("POST", url, "application/json", body->dump(false), 30), url);
    return parseMigrationResponse(r.body);
}

InteropJobStatusResponse EpmClient::pollInteropJobByUrl(const std::string& statusUrl, double timeoutSeconds) {
    double deadline = [NSDate date].timeIntervalSince1970 + timeoutSeconds;
    while ([NSDate date].timeIntervalSince1970 < deadline) {
        if (_cancelled) throw EpmException("Cancelled.");
        [NSThread sleepForTimeInterval:jobPollIntervalSeconds()];
        auto r = _impl->ensureSuccess(_impl->send("GET", statusUrl, "", "", 30), statusUrl);
        MigrationExportResponse status = parseMigrationResponse(r.body);
        if (status.status == 0) return status;
        if (status.status != -1)
            throw EpmException("Interop job ended with status " + std::to_string(status.status) + ": " +
                               (status.details.empty() ? "(no details)" : status.details));
    }
    throw EpmException("Interop job did not complete within " +
                       std::to_string((int)(timeoutSeconds / 60)) + " minutes.");
}

void EpmClient::uploadSnapshot(const std::string& snapshotName, const std::string& zipBytes,
                               const Progress& progress) {
    std::string zipFileName = snapshotName + ".zip";
    std::string uploadBase = serviceBaseUrl() + "/interop/rest/v2/files/upload";

    // ── Step 1: create the upload session ──
    report(progress, "Creating upload session…");
    JPtr body = JValue::makeObject();
    body->set("fileName", JValue::makeString(zipFileName));
    body->set("fileSize", JValue::makeInt((long long)zipBytes.size()));
    auto r1 = _impl->ensureSuccess(
        _impl->send("POST", uploadBase, "application/json", body->dump(false), 30), uploadBase);
    MigrationExportResponse session = parseMigrationResponse(r1.body);
    if (session.status == 1)
        throw EpmException("EPM rejected upload session creation: " +
                           (session.details.empty() ? "unknown error" : session.details) +
                           "\nThe previous deploy may have left a partial upload. Try again — the "
                           "timestamp-based name ensures a fresh session.");
    long long jobId = 0;
    {
        bool ok = false;
        JPtr root = JValue::parse(r1.body, &ok);
        if (ok && root && root->isObject()) {
            for (const char* key : {"jobId", "id", "uploadId", "jobID", "job_id", "sessionId"}) {
                JPtr v = root->get(key);
                if (v && v->type == json::JType::Int && v->i > 0) {
                    jobId = v->i;
                    break;
                }
                if (v && v->isString()) {
                    long long alt;
                    if (tryParseLong(v->s, alt) && alt > 0) {
                        jobId = alt;
                        break;
                    }
                }
            }
        }
    }
    std::string patchUrl;
    for (const EpmLink& l : session.links)
        if (ieq(l.action, "PATCH")) patchUrl = l.href;
    if (jobId <= 0 && !patchUrl.empty()) {
        std::string tail = trimEnd(patchUrl, "/");
        size_t slash = tail.find_last_of('/');
        if (slash != std::string::npos) tryParseLong(tail.substr(slash + 1), jobId);
    }
    if (jobId <= 0)
        throw EpmException("Upload session did not return a job ID.\nRaw session response: " + r1.body);
    if (patchUrl.empty()) patchUrl = uploadBase + "/" + std::to_string(jobId);

    // ── Step 2: PATCH the content with Oracle's Chunk-Range header ──
    report(progress, "Uploading " + std::to_string(zipBytes.size() / 1024) + " KB (session " +
                     std::to_string(jobId) + ")…");
    std::string chunkRange = "0-" + std::to_string(zipBytes.size() - 1);
    report(progress, "  PATCH " + patchUrl + "  Chunk-Range: " + chunkRange);
    IMap headers;
    headers["Chunk-Range"] = chunkRange;
    auto r2 = _impl->send("PATCH", patchUrl, "application/octet-stream", zipBytes, 120, "", headers);
    if (r2.status < 200 || r2.status >= 300)
        throw EpmException("EPM API returned HTTP " + std::to_string(r2.status) + ": " + r2.body);
    {
        MigrationExportResponse patchResult = parseMigrationResponse(r2.body);
        report(progress, "  → HTTP " + std::to_string(r2.status) + ", status=" +
                         std::to_string(patchResult.status));
        bool hasJsonStatus = !trim(r2.body).empty() && trimStart(r2.body)[0] == '{';
        if (hasJsonStatus && patchResult.status != 0)
            throw EpmException("EPM rejected the uploaded content (status " +
                               std::to_string(patchResult.status) + "): " +
                               (patchResult.details.empty() ? r2.body : patchResult.details));
    }

    // ── Step 3: complete — trigger extraction ──
    report(progress, "Triggering extraction…");
    auto r3 = _impl->ensureSuccess(
        _impl->send("POST", uploadBase + "/" + std::to_string(jobId) + "/complete",
                    "application/json", "{}", 30),
        "upload complete");
    MigrationExportResponse completeResp = parseMigrationResponse(r3.body);

    // ── Step 4: poll extraction ──
    long long extractJobId = jobId;
    {
        bool ok = false;
        JPtr root = JValue::parse(r3.body, &ok);
        if (ok && root)
            if (JPtr v = root->get("jobId"); v && v->type == json::JType::Int && v->i > 0)
                extractJobId = v->i;
    }
    std::string statusUrl = completeResp.jobStatusUrl();
    if (statusUrl.empty())
        statusUrl = serviceBaseUrl() + "/interop/rest/v2/status/jobs/" + std::to_string(extractJobId);
    report(progress, "Waiting for extraction (job " + std::to_string(extractJobId) + ")…");
    pollInteropJobByUrl(statusUrl, 5 * 60);
}

static bool looksLikeNotFound(const std::string& details) {
    return icontains(details, "not found") || icontains(details, "does not exist") ||
           icontains(details, "not exist");
}

bool EpmClient::deleteSnapshot(const std::string& snapshotName, const Progress& progress) {
    std::string url = serviceBaseUrl() + "/interop/rest/v2/files/delete";
    JPtr body = JValue::makeObject();
    body->set("fileName", JValue::makeString(snapshotName));
    auto r = _impl->send("DELETE", url, "application/json", body->dump(false), 30);
    MigrationExportResponse result = parseMigrationResponse(r.body);
    report(progress, "  DELETE " + url + " {\"fileName\":\"" + snapshotName + "\"} → HTTP " +
                     std::to_string(r.status) + ", status=" + std::to_string(result.status) +
                     ", details='" + result.details + "'");
    if (r.status >= 200 && r.status < 300 && result.status == 0) return true;
    std::string details = result.details.empty() ? r.body : result.details;
    if (r.status == 404 || result.status == 8 || looksLikeNotFound(details)) return false;
    throw EpmException("Could not delete '" + snapshotName + "' (HTTP " + std::to_string(r.status) +
                       ", status " + std::to_string(result.status) + "): " + details, (int)r.status);
}

MigrationExportResponse EpmClient::importSnapshot(const std::string& snapshotName) {
    std::string url = serviceBaseUrl() + "/interop/rest/v2/snapshots/import";
    JPtr body = JValue::makeObject();
    body->set("snapshotName", JValue::makeString(snapshotName));
    auto r = _impl->ensureSuccess(_impl->send("POST", url, "application/json", body->dump(false), 30), url);
    return parseMigrationResponse(r.body);
}

} // namespace cse
