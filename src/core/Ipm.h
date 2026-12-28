// Port of Epm/Ipm/* and the offline halves of IpmService.cs: where the IPM
// artifacts live, the Auto Predict / Calendars .ini round trips, local-change
// scanning and the Planning-only deploy package.
#pragma once

#include "EpmCore.h"

#include <optional>
#include <string>
#include <vector>

namespace cse {

// ---------------------------------------------------------------- IpmFiles
namespace IpmFiles {

inline const char* AutoPredictFolder = "Auto Predict";
inline const char* AutoPredictSuffix = ".autopredict.ini";
inline const char* CalendarsIni      = "Calendars.ini";
inline const char* EventsXml         = "Events.xml";

inline const char* GlobalArtifacts  = "/Global Artifacts";
inline const char* AutoPredictPath  = "/Global Artifacts/Auto Predict";
inline const char* CalendarArtifact = "Calendar";
inline const char* EventsArtifact   = "Events";

enum class Kind { None, AutoPredict, Calendars, Events };

std::string packageDir(const std::string& localFolder);
std::string editDir(const ConnectionConfig& cfg);
std::string hpDir(const std::string& localFolder);               // "" when never pulled
std::string globalArtifactsDir(const std::string& localFolder);  // ""
std::string pulledCalendar(const std::string& localFolder);      // ""
std::string pulledEvents(const std::string& localFolder);        // ""
std::string pulledAutoPredict(const std::string& localFolder, const std::string& jobName);   // ""
Kind kindOf(const std::string& path, std::string* jobName = nullptr);
bool isInEditDir(const std::string& scriptsRoot, const std::string& file);

} // namespace IpmFiles

// ---------------------------------------------------------------- IpmCalendar / IpmContext / IpmMembers
struct IpmCalendar {
    std::string name, id;
    std::vector<std::string> cubes;
};

class IpmMembers {
public:
    explicit IpmMembers(const EpmMetadata& md) : _md(md) {}
    bool hasDimensions() const { return _md.hasDimensions(); }
    // The member's name (quoted when needed), or {id:…}.
    std::string show(const std::string& id) const;
    // The ID of the member named item in dimension; "" with problem set when there is none.
    std::string idOf(const std::string& dimension, const std::string& item, std::string& problem) const;
private:
    const EpmMetadata& _md;
    mutable std::map<std::string, IMap, ILess> _ids;
    const IMap* idsOf(const std::string& dimension) const;
};

struct IpmContext {
    std::string application;
    EpmMetadata metadata;
    std::unique_ptr<IpmMembers> members;
    std::vector<IpmCalendar> calendars;

    static IpmContext forConnection(const ConnectionConfig& cfg);
    const IpmCalendar* calendar(const std::string& name) const;
};

// ---------------------------------------------------------------- IpmList
namespace IpmList {
std::vector<std::string> splitList(const std::string& s);
std::string joinList(const std::vector<std::string>& items);
std::string quote(const std::string& name);
std::string unquote(const std::string& item);
bool splitPeriod(const std::string& v, std::string& year, std::string& period);
bool parseBool(const std::string& v, bool& b);
std::string show(const json::JPtr& t);
json::JPtr parseTyped(const json::JPtr& current, const std::string& text, std::string& problem);
std::string xmlText(const xml::Document& doc);    // HP-style serialization
}

// ---------------------------------------------------------------- AutoPredictIni
namespace AutoPredictIni {
struct Applied {
    std::string xmlText;
    std::vector<std::string> changes;
};
std::string jobName(const std::string& xmlText);                 // throws EpmException
std::string toIni(const std::string& xmlText, const IpmContext& ctx);
Applied apply(const std::string& xmlText, const std::string& iniText,
              const IpmContext& ctx, const std::string& fileName);
// For autocomplete: does [section] key hold members, and of which dimension ("" = any)?
bool isMemberLine(const std::string& section, const std::string& key, std::string& dimension);
}

// ---------------------------------------------------------------- IpmCalendarIni
namespace IpmCalendarIni {
struct Applied {
    std::string xmlText;
    std::vector<std::string> changes;
    std::vector<std::string> notes;
};
std::vector<IpmCalendar> read(const std::string& xmlText);
std::string toIni(const std::string& xmlText, const std::string& application);
Applied apply(const std::string& xmlText, const std::string& iniText,
              const std::string& fileName, const std::string& modifiedBy);
}

// ---------------------------------------------------------------- IpmService (offline parts)
struct IpmPullResult {
    int autoPredictJobs = 0, calendars = 0, skipped = 0;
    bool events = false;
    std::string folder;
    std::string cleanupError;
};

struct IpmDeployPlan {
    IpmFiles::Kind kind = IpmFiles::Kind::None;
    std::string artifactName, parentPath;
    std::string pulledPath;
    std::string xmlText;
    std::vector<std::string> changes;
    std::vector<std::string> notes;

    bool isAutoPredict() const { return kind == IpmFiles::Kind::AutoPredict; }
    std::string label() const;
};

namespace IpmService {
inline const char* AutoPredictJobType = "Auto Predict";

// Writes the files to edit ({name}.Scripts/IPM) from the pulled package.
void writeEditFiles(const ConnectionConfig& cfg, IpmPullResult& result, const Progress& log);
// The IPM files with saved changes that weren't deployed.
std::vector<LocalChanges::Change> scan(const ConnectionConfig& cfg);
std::vector<LocalChanges::Change> localCopies(const ConnectionConfig& cfg);
// What deploying the IPM file path sends; nullopt when it isn't one. Throws EpmException.
std::optional<IpmDeployPlan> plan(const ConnectionConfig& cfg, const std::string& path);
// The LCM package for one IPM artifact (HP-{app} only).
std::string buildPackage(const ConnectionConfig& cfg, const IpmDeployPlan& plan);
// The dimensions a job can page through.
std::vector<std::string> paginationDimensions(const ConnectionConfig& cfg, const std::string& jobName);
}

} // namespace cse
