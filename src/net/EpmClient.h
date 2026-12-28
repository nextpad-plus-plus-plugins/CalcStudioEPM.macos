// Port of Epm/EpmClient.cs over NSURLSession. All calls are synchronous and
// meant to run on a background queue (the C# original awaited them off the UI
// thread); they throw EpmException on any failure, like the original.
#pragma once

#include "EpmCore.h"
#include "CseJson.h"

#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace cse {

struct EpmLink {
    std::string href, action, rel;
};

struct MigrationExportResponse {
    int status = 0;
    std::string details;
    std::vector<EpmLink> links;
    std::string jobStatusUrl() const;
};
using InteropJobStatusResponse = MigrationExportResponse;
using UploadSessionResponse = MigrationExportResponse;   // + jobId below where needed

struct PlanningJobStatus {
    long long jobId = 0;
    std::string jobName;
    std::string statusRaw;            // documented as an integer, read leniently
    std::string details;
    std::string descriptiveStatus;
    std::string jobStatus;
    std::string rawJson;

    int statusCode() const;
    bool isRunning() const {
        int c = statusCode();
        return c == -1 || c == 2;
    }
    std::string statusText() const;
};

class EpmClient {
public:
    explicit EpmClient(const ConnectionConfig& config);   // throws EpmException (url / password)
    ~EpmClient();

    // Generic JSON calls (relative URLs resolve like the C# BuildUrl).
    std::string getLargeJson(const std::string& relativeUrl);
    json::JPtr getJson(const std::string& relativeUrl);
    json::JPtr postJson(const std::string& relativeUrl, const json::JPtr& body);
    std::string postLargeJson(const std::string& relativeUrl, const json::JPtr& body);

    void downloadFile(const std::string& url, const std::string& destPath);
    void getFile(const std::string& url, const std::string& destPath) { downloadFile(url, destPath); }

    void testConnection();
    PlanningJobStatus getJobStatus(long long jobId);
    static double jobPollIntervalSeconds() { return 3.0; }

    MigrationExportResponse exportMigrationCategory(const std::string& snapshotName,
                                                    const std::string& categoryName);
    MigrationExportResponse exportMigrationArtifacts(const std::string& snapshotName,
                                                     const std::string& categoryName,
                                                     const std::vector<std::string>& selectedArtifacts);
    MigrationExportResponse initiateSnapshotDownload(const std::string& snapshotName);
    InteropJobStatusResponse pollInteropJobByUrl(const std::string& statusUrl, double timeoutSeconds);
    void uploadSnapshot(const std::string& snapshotName, const std::string& zipBytes,
                        const Progress& progress = nullptr);
    bool deleteSnapshot(const std::string& snapshotName, const Progress& progress = nullptr);
    MigrationExportResponse importSnapshot(const std::string& snapshotName);

    std::string planningBase() const;
    std::string interopBase() const;
    std::string serviceBaseUrl() const;

    // Cancellation: a flag the progress window sets; polling loops check it.
    void requestCancel() { _cancelled = true; }
    bool cancelled() const { return _cancelled; }

    struct Impl;   // implementation detail (public so file-local helpers can take it)

private:
    std::unique_ptr<Impl> _impl;
    volatile bool _cancelled = false;
};

} // namespace cse
