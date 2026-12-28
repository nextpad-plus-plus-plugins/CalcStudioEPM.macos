// Port of Epm/SnapshotService.cs, MetadataService.cs, DeployService.cs,
// RuleExecutor.cs, RuleChangeCheck.cs and the online half of IpmService.cs.
// Everything here blocks and is meant for a background queue; progress
// callbacks arrive on that queue.
#pragma once

#include "EpmClient.h"
#include "Ipm.h"
#include "PackageBuilder.h"

#include <functional>
#include <optional>
#include <string>
#include <vector>

namespace cse {

// ---------------------------------------------------------------- MetadataService.cs
struct MetadataResult {
    int substitutionVariables = 0, userVariables = 0, cubes = 0, dimensions = 0, members = 0;
    bool dimensionsRequested = false;
    std::string variablesError, dimensionsError;
};

namespace MetadataService {
MetadataResult pull(const ConnectionConfig& cfg, bool includeDimensions, const Progress& log,
                    const Progress& status = nullptr, EpmClient* cancelClient = nullptr);
}

// ---------------------------------------------------------------- SnapshotService.cs
enum class PullStep { RequestExport, WaitForExport, Download, CleanUp, ExtractScripts, Metadata, Ipm };

struct PullResult {
    int copied = 0, skipped = 0;
    std::string scriptsDir;
    int variables = 0;
    std::string cleanupError;
    std::optional<MetadataResult> metadata;
    std::optional<std::vector<std::string>> changedSincePull;
    std::string previousPullLocal;    // display text, "" when unknown
    std::optional<IpmPullResult> ipm;
    std::string ipmError;
};

namespace SnapshotService {
using StepProgress = std::function<void(PullStep)>;
PullResult pullCalculations(const ConnectionConfig& cfg,
                            const Progress& progress,
                            const StepProgress& steps = nullptr,
                            bool includeDimensions = false,
                            const Progress& metadataStatus = nullptr,
                            bool includeCalculations = true,
                            bool includeMetadata = true,
                            bool includeIpm = false,
                            EpmClient** clientOut = nullptr);   // for cancellation
}

// ---------------------------------------------------------------- DeployService.cs
enum class DeployStep { BuildPackage, Upload, Import, CleanUp };

struct DeployResult {
    std::string jobId;
    std::string importDetails;
    std::string cleanupError;
};

namespace DeployService {
using StepProgress = std::function<void(DeployStep)>;
DeployResult deployRule(const ConnectionConfig& cfg, const std::string& planType,
                        const std::string& cube, const std::string& ruleName,
                        const DeployPlan& plan, const Progress& progress,
                        const StepProgress& steps = nullptr, EpmClient** clientOut = nullptr);
DeployResult deployRuleSet(const ConnectionConfig& cfg, const std::string& application,
                           const std::string& ruleSetName, const DeployPlan& plan,
                           const Progress& progress, const StepProgress& steps = nullptr,
                           EpmClient** clientOut = nullptr);
std::string buildSnapshotName(const std::string& username);
void uploadAndImport(EpmClient& client, const std::string& snapshotName, const std::string& zipBytes,
                     const std::string& what, DeployResult& result, const Progress& progress,
                     const StepProgress& steps);
std::string cleanUpSnapshot(EpmClient& client, const std::string& snapshotName, const Progress& progress);
}

// ---------------------------------------------------------------- RuleExecutor.cs
enum class ExecuteStep { Deploy, Submit, Run };

struct ExecuteResult {
    long long jobId = 0;
    std::string statusText;
    std::string details;
    std::string response;
    bool succeeded = false;     // RuleFailedException carried the result; here it's a flag
    std::string failureMessage;
};

namespace RuleExecutor {
using StepProgress = std::function<void(ExecuteStep)>;
ExecuteResult executeRule(const ConnectionConfig& cfg, const std::string& ruleName,
                          const IMap& rtpValues, const Progress& log,
                          const StepProgress& steps = nullptr, EpmClient** clientOut = nullptr);
ExecuteResult executeJob(const ConnectionConfig& cfg, const std::string& jobType,
                         const std::string& jobName, const json::JPtr& parameters,
                         const std::string& what, const Progress& log,
                         const StepProgress& steps = nullptr, EpmClient** clientOut = nullptr);
std::string extractResponse(const std::string& details);
}

// ---------------------------------------------------------------- RuleChangeCheck.cs
namespace RuleChangeCheck {
struct ArtifactUpdate {
    std::string artifactName, artifactType, modifiedBy, modifiedDate, path;
};
struct Result {
    std::optional<ArtifactUpdate> conflict;
    std::string pulledAtUtc;     // display text
    std::string note;
};
struct PullCheck {
    std::string pulledAtUtc;
    std::vector<ArtifactUpdate> changed;
};
void recordBaseline(EpmClient& client, const ConnectionConfig& cfg, const Progress& log);
Result check(const ConnectionConfig& cfg, const std::string& planType, const std::string& cube,
             const std::string& ruleName);
std::optional<PullCheck> changesSincePull(const ConnectionConfig& cfg);
void recordOwnDeploy(EpmClient& client, const ConnectionConfig& cfg, const std::string& planType,
                     const std::string& cube, const std::string& ruleName, const Progress& log);
std::string showDate(const std::string& s);
}

// ---------------------------------------------------------------- IpmService (online half)
namespace IpmService {
IpmPullResult pull(const ConnectionConfig& cfg, const Progress& log, EpmClient** clientOut = nullptr);
DeployResult deploy(const ConnectionConfig& cfg, const IpmDeployPlan& plan, const Progress& log,
                    const DeployService::StepProgress& steps = nullptr, EpmClient** clientOut = nullptr);
ExecuteResult runAutoPredict(const ConnectionConfig& cfg, const std::string& jobName, bool forceRun,
                             const std::string& paginatedDim, const Progress& log,
                             const RuleExecutor::StepProgress& steps = nullptr,
                             EpmClient** clientOut = nullptr);
}

} // namespace cse
