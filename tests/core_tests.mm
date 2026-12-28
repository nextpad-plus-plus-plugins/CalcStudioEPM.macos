// Offline golden tests — the port of CalcStudioEPM.Tests (PullRoundTripTests,
// IpmTests, UnitTests) plus sanity checks for the mac-only infrastructure
// (XML round trip, ZIP, RTPS header, template expansion).
#import <Foundation/Foundation.h>

#include "ConfigStore.h"
#include "CseZip.h"
#include "EpmCore.h"
#include "GraphicalRule.h"
#include "GroovySupport.h"
#include "Ipm.h"
#include "PackageBuilder.h"
#include "PathConstants.h"
#include "RuleSet.h"
#include "Validation.h"

#include <cstdio>

using namespace cse;

static int g_pass = 0, g_fail = 0;

#define CHECK(cond, what)                                                        \
    do {                                                                         \
        if (cond) {                                                              \
            g_pass++;                                                            \
        } else {                                                                 \
            g_fail++;                                                            \
            printf("[FAIL] %s (%s:%d)\n", what, __FILE__, __LINE__);             \
        }                                                                        \
    } while (0)

#define CHECK_EQ(a, b, what)                                                     \
    do {                                                                         \
        auto va = (a);                                                           \
        auto vb = (b);                                                           \
        if (va == vb) {                                                          \
            g_pass++;                                                            \
        } else {                                                                 \
            g_fail++;                                                            \
            std::ostringstream oss;                                              \
            oss << what << " — expected «" << vb << "», got «" << va << "»";     \
            printf("[FAIL] %s (%s:%d)\n", oss.str().c_str(), __FILE__, __LINE__);\
        }                                                                        \
    } while (0)

#include <sstream>

// ---------------------------------------------------------------- test data (TestData.cs)

static std::string g_testRoot;
static const char* kFixtures = CSE_FIXTURES_DIR;

static std::string newFolder() {
    static int counter = 0;
    std::string dir = pathJoin(g_testRoot, "t" + std::to_string(++counter));
    createDirs(dir);
    return dir;
}

static void copyFolder(const std::string& from, const std::string& to,
                       const std::function<bool(const std::string&)>& skipDir = nullptr) {
    createDirs(to);
    for (const std::string& f : listFiles(from)) {
        std::string target = pathJoin(to, fileName(f));
        copyFile(f, target);
        setReadOnly(target, false);
    }
    for (const std::string& d : listDirs(from)) {
        if (skipDir && skipDir(d)) continue;
        copyFolder(d, pathJoin(to, fileName(d)), skipDir);
    }
}

static std::string copyFixture(const std::string& name) {
    std::string dir = newFolder();
    copyFolder(pathJoin(kFixtures, name), dir);
    return dir;
}

static ConnectionConfig connection(const std::string& localFolder, const std::string& name,
                                   const std::string& application) {
    ConnectionConfig cfg;
    cfg.name = name;
    cfg.application = application;
    cfg.localFolderPath = localFolder;
    cfg.username = "demo.user";
    return cfg;
}

static std::string lines(const std::vector<std::string>& items) {
    std::string out;
    for (const std::string& i : items) out += "\n  " + i;
    return out;
}

// ---------------------------------------------------------------- infrastructure sanity

static void testXmlRoundTrip() {
    const char* calcText =
        "<?xml version = '1.0' encoding = 'UTF-8'?>\n"
        "<HBRRepo><variables/><rules><rule id=\"1\" name=\"R &amp; D\"><property name=\"application\">App</property>"
        "<script type=\"calcscript\">FIX(\"A\")\n  \"X\" = 1 &lt; 2;\nENDFIX</script></rule></rules>"
        "<components/><deployobjects><deployobject obj_type=\"1\" name=\"R &amp; D\" obj_id=\"1\"/></deployobjects></HBRRepo>";
    xml::Document doc = xml::Document::parse(calcText);
    CHECK(doc.root != nullptr, "calc XML parses");
    CHECK_EQ(xml::rulewriter::calc(doc), std::string(calcText), "RuleXmlWriter.calc is byte-identical");

    xml::Document doc2 = xml::Document::parse("<a><b>x</b><c><![CDATA[1]]2]]></c><!--note--><d/></a>");
    CHECK(doc2.root != nullptr, "mixed XML parses");
    CHECK_EQ(doc2.root->element("c")->value(), std::string("1]]2"), "CDATA value decoded");
    CHECK_EQ(doc2.root->value(), std::string("x1]]2"), "element value concatenates descendants");

    // HP style: indentation + <x></x> empties + CDATA kept.
    xml::Document doc3 = xml::Document::parse("<r><rule name=\"N\"><script><![CDATA[S]]></script><e/></rule></r>");
    std::string hp = xml::rulewriter::hp(doc3);
    CHECK(hp.find("<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n") == 0, "hp declaration");
    CHECK(hp.find("  <rule name=\"N\">") != std::string::npos, "hp indents");
    CHECK(hp.find("<![CDATA[S]]>") != std::string::npos, "hp keeps CDATA");
    CHECK(hp.find("<e></e>") != std::string::npos, "hp writes empty pairs");
}

static void testZipRoundTrip() {
    zip::Writer w;
    w.add("a/b.txt", "hello zip");
    std::string big(70000, 'x');
    w.add("big.bin", big);
    std::string bytes = w.finish();
    zip::Reader r;
    CHECK(r.open(bytes), "zip opens");
    CHECK_EQ(r.names().size(), (size_t)2, "zip entry count");
    CHECK_EQ(*r.read("a/b.txt"), std::string("hello zip"), "zip entry reads back");
    CHECK(*r.read("big.bin") == big, "compressed entry reads back");
    std::string dir = newFolder();
    CHECK(r.extractToDirectory(dir), "zip extracts");
    CHECK_EQ(readFileOr(pathJoin(dir, "a/b.txt"), ""), std::string("hello zip"), "extracted file content");
}

static void testRtpsHeader() {
    auto names = RtpsHeader::names("/*RTPS: {A} {B} */\ncode");
    CHECK_EQ(names.size(), (size_t)2, "RTPS names count");
    auto plan = RtpsHeader::planAdd("/*RTPS: {A} */\n", "B", "\n");
    CHECK(plan.has_value(), "planAdd adds");
    CHECK_EQ(plan->text, std::string("/*RTPS: {A} {B} */"), "planAdd rebuilds header");
    CHECK(!RtpsHeader::planAdd("/*RTPS: {A} */", "a", "\n").has_value(), "planAdd ignores case-insensitive dupe");

    auto fresh = RtpsHeader::planAdd("code", "X", "\n");
    CHECK(fresh && fresh->start == 0 && fresh->end == 0 && fresh->text == "/*RTPS: {X} */\n",
          "planAdd inserts a new header");
}

// ---------------------------------------------------------------- UnitTests.cs: PathConstantsTests

static void testPathConstants() {
    struct Row { const char* artifact; const char* file; };
    static const Row rows[] = {
        {"FCST/BUD - Online - DAB", "FCST%2FBUD - Online - DAB"},
        {"I/C Eliminations", "I%2FC Eliminations"},
        {"a:b*c?d\"e<f>g|h\\i", "a%3Ab%2Ac%3Fd%22e%3Cf%3Eg%7Ch%5Ci"},
        {"Plain name", "Plain name"},
    };
    for (const Row& r : rows) {
        CHECK_EQ(PathConstants::toFileName(r.artifact), std::string(r.file), "ToFileName");
        CHECK_EQ(PathConstants::fromFileName(r.file), std::string(r.artifact), "FromFileName");
    }
    CHECK_EQ(PathConstants::fromFileName("Rate%20Table"), std::string("Rate%20Table"),
             "other escapes are left alone");
    CHECK_EQ(PathConstants::toFileName(".."), std::string("%2E%2E"), "dots alone are encoded");

    std::string root = g_testRoot;
    CHECK(PathConstants::isSafeRelativePath(root, "Planning\\Vision\\Plan1\\Rules"), "safe path ok");
    CHECK(!PathConstants::isSafeRelativePath(root, "..\\outside"), "parent escape rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, "Planning\\..\\..\\outside"), "nested escape rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, "C:\\Windows"), "drive path rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, "\\\\server\\share"), "UNC rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, "Planning\\.\\Rules"), "dot segment rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, ""), "empty rejected");
    CHECK(!PathConstants::isSafeRelativePath(root, "/rooted"), "rooted rejected");

    CHECK_EQ(PathConstants::getScriptsDirName("Prod: EU"), std::string("Prod_ EU.Scripts"), "scripts folder name");
}

// ---------------------------------------------------------------- UnitTests.cs: IpmListTests

static void testIpmList() {
    auto items = IpmList::splitList(
        "Final, @Relative(Total Entity, 0), \"Cost, Freight\", [CC_1].[CC_2],No Product,");
    std::vector<std::string> expected{
        "Final", "@Relative(Total Entity, 0)", "\"Cost, Freight\"", "[CC_1].[CC_2]", "No Product"};
    CHECK(items == expected, "IpmList.Split keeps functions, quotes and brackets");

    CHECK_EQ(IpmList::quote("North"), std::string("North"), "quote only when needed");
    CHECK_EQ(IpmList::quote("Cost, Freight"), std::string("\"Cost, Freight\""), "quote with comma");
    CHECK_EQ(IpmList::unquote(IpmList::quote("Say \"hi\"")), std::string("Say \"hi\""), "quote round trip");

    std::string year, period;
    CHECK(IpmList::splitPeriod("FY26->Sep", year, period) && year == "FY26" && period == "Sep", "period split");
    CHECK(IpmList::splitPeriod("&Budget_Year -> Jan", year, period) && year == "&Budget_Year" && period == "Jan",
          "period split with spaces");
    CHECK(!IpmList::splitPeriod("FY26", year, period), "period needs both parts");
}

// ---------------------------------------------------------------- UnitTests.cs: ValidatorTests

static std::string issueIds(const std::vector<ValidationIssue>& issues) {
    std::vector<std::string> out;
    for (const ValidationIssue& i : issues)
        out.push_back(i.ruleId + " (" + i.severity + ") line " + std::to_string(i.line) + ": " + i.message);
    return lines(out);
}
static bool reports(const std::vector<ValidationIssue>& issues, const std::string& ruleId) {
    for (const ValidationIssue& i : issues)
        if (i.ruleId == ruleId) return true;
    return false;
}

static void testValidators() {
    CalcScriptCatalog catalog = CalcScriptCatalog::defaults();
    GroovyValidationConfig gcfg = GroovyValidationConfig::defaults();

    auto calc = [&](const std::string& script) {
        return CalcScriptValidator::validate(script, catalog);
    };
    auto groovy = [&](const std::string& script) {
        return GroovyValidator::validate(script, gcfg);
    };

    {
        auto issues = calc("SET UPDATECALC OFF;\nFIX(\"Actual\", \"Working\")\n  \"Revenue\" = \"Units\" * \"Price\";\nENDFIX\n");
        bool anyError = false;
        for (const ValidationIssue& i : issues)
            if (i.isError()) anyError = true;
        if (anyError) printf("calc issues:%s\n", issueIds(issues).c_str());
        CHECK(!anyError, "clean calc script has no errors");
    }
    CHECK(reports(calc("FIX(\"Actual\")\n  \"Revenue\" = 1;\n"), "block.unbalanced"), "unclosed FIX");
    CHECK(reports(calc("FIX(\"Actual\"\n  \"Revenue\" = 1;\nENDFIX\n"), "syntax.unbalanced-brackets"),
          "unbalanced brackets");
    CHECK(reports(calc("FIX(\"Actual)\nENDFIX\n"), "syntax.unterminated-string"), "unterminated string");
    CHECK(reports(calc("FIX(@NOSUCHFUNCTION(\"Entity\"))\n  \"Revenue\" = 1;\nENDFIX\n"), "function.unknown"),
          "unknown function");

    {
        auto issues = groovy("def cube = operation.application.getCube(\"Plan1\")\nprintln \"cube: ${cube.name}\"\n");
        bool anyError = false;
        for (const ValidationIssue& i : issues)
            if (i.isError()) anyError = true;
        if (anyError) printf("groovy issues:%s\n", issueIds(issues).c_str());
        CHECK(!anyError, "clean groovy script has no errors");
    }
    CHECK(reports(groovy("if (true) {\n  println 'x'\n"), "syntax.unbalanced-brackets"),
          "groovy unbalanced brackets");

    // Every script of the Demo fixture validates without the validator failing.
    {
        std::string local = copyFixture("Demo");
        CalculationParser::extractScripts(local, "Demo");
        std::string scripts = PathConstants::getScriptsRootPath(local, "Demo");
        int n = 0;
        for (const std::string& f : listFilesRecursive(scripts)) {
            std::string text = readFileOr(f, "");
            if (iendsWith(f, ".csc")) { calc(text); n++; }
            else if (iendsWith(f, ".js")) { groovy(text); n++; }
        }
        CHECK(n >= 5, "demo scripts validated without crashing");
    }
}

// ---------------------------------------------------------------- PullRoundTripTests.cs

struct Extracted {
    ConnectionConfig cfg;
    std::string scripts;
    CalculationParser::ExtractResult result;
};

static Extracted extractDemo(const std::string& local) {
    Extracted out;
    out.cfg = connection(local, "Demo", "EPBCS");
    std::vector<std::string> log;
    out.result = CalculationParser::extractScripts(local, out.cfg.name,
                                                   [&](const std::string& l) { log.push_back(l); });
    if (out.result.skipped > 0) {
        std::vector<std::string> warnings;
        for (const std::string& l : log)
            if (l.find("[WARN]") != std::string::npos || l.find("kipp") != std::string::npos)
                warnings.push_back(l);
        printf("[FAIL] %d artifact(s) skipped:%s\n", out.result.skipped, lines(warnings).c_str());
        g_fail++;
    } else g_pass++;
    out.scripts = PathConstants::getScriptsRootPath(local, out.cfg.name);
    return out;
}

static void assertNothingChanged(const ConnectionConfig& cfg, const char* what) {
    std::vector<LocalChanges::Change> changes = LocalChanges::scan(cfg);
    if (!changes.empty()) {
        std::vector<std::string> shown;
        for (const auto& c : changes) shown.push_back(c.relative + ": " + c.reason);
        printf("[FAIL] %s — files read back as changed right after the pull:%s\n", what, lines(shown).c_str());
        g_fail++;
    } else g_pass++;
}

static void testDemoEveryKindIsExtracted() {
    std::string local = copyFixture("Demo");
    Extracted e = extractDemo(local);

    CHECK_EQ(e.result.skipped, 0, "no artifacts skipped");
    std::string app = pathJoin(e.scripts, "Planning", "EPBCS");
    const std::string expected[] = {
        "Plan1/Rules/DataExport_Test.csc",
        "OEP_FS/Rules/I%2FC Eliminations.csc",
        "OEP_FS/Rules/Planning to SM.js",
        std::string("Plan1/Rules/Clear Actuals/") + GraphicalRule::ManifestName,
        std::string("Plan1/Rules/Clear Actuals/") + GraphicalRule::RuleIniName,
        std::string("Plan1/Rules/Nested Branches/") + GraphicalRule::ManifestName,
        "Plan1/Rules/Nested Branches/01 1-THEN 01 - Level 1 step.csc",
        "Plan1/Rules/Empty Rule.csc",
        std::string("RuleSets/Update Rates") + RuleSet::IniSuffix,
    };
    for (const std::string& rel : expected) {
        bool exists = fileExists(pathJoin(app, rel));
        if (!exists) printf("[FAIL] %s was not written\n", rel.c_str());
        CHECK(exists, "expected pulled file exists");
    }
}

static void testDemoReadsBackUnchanged() {
    Extracted e = extractDemo(copyFixture("Demo"));
    assertNothingChanged(e.cfg, "DemoFixture_ReadsBackUnchanged");
}

static void testEditedScriptIsReported() {
    Extracted e = extractDemo(copyFixture("Demo"));
    std::string file = pathJoin(e.scripts, "Planning/EPBCS/Plan1/Rules/DataExport_Test.csc");
    writeFile(file, readFileOr(file, "") + "\n/* edited */\n");

    std::vector<LocalChanges::Change> changes = LocalChanges::scan(e.cfg);
    CHECK_EQ(changes.size(), (size_t)1, "one change reported");
    if (!changes.empty()) {
        CHECK_EQ(changes[0].reason, std::string("changed"), "reason is changed");
        CHECK(endsWith(changes[0].relative, "DataExport_Test.csc"), "the edited file is the change");
    }
}

static void testEditedRuleSetIniIsReported() {
    Extracted e = extractDemo(copyFixture("Demo"));
    std::string ini = pathJoin(e.scripts, std::string("Planning/EPBCS/RuleSets/Update Rates") + RuleSet::IniSuffix);
    std::string text = readFileOr(ini, "");
    std::string edited = text.find("Run in parallel = false") != std::string::npos
        ? replaceAll(text, "Run in parallel = false", "Run in parallel = true")
        : replaceAll(text, "Run in parallel = true", "Run in parallel = false");
    CHECK(text != edited, "the RuleSet .ini has a 'Run in parallel' line");
    writeFile(ini, edited);

    std::vector<LocalChanges::Change> changes = LocalChanges::scan(e.cfg);
    CHECK_EQ(changes.size(), (size_t)1, "one RuleSet change reported");
    if (!changes.empty())
        CHECK(endsWith(changes[0].relative, RuleSet::IniSuffix), "the .ini is the change");
}

static void testDeepStepsInALongFolder() {
    std::string fixture = copyFixture("Demo");
    long fill = std::max(1L, 125L - (long)fixture.size() - 1);
    std::string local = pathJoin(fixture, std::string((size_t)fill, 'x'));
    copyFolder(pathJoin(fixture, PathConstants::CalcManagerDirName),
               pathJoin(local, PathConstants::CalcManagerDirName));
    Extracted e = extractDemo(local);

    std::string nested = pathJoin(e.scripts, "Planning/EPBCS/Plan1/Rules/Nested Branches");
    std::vector<std::string> steps;
    for (const std::string& f : listFiles(nested))
        if (endsWith(f, ".csc")) steps.push_back(fileName(f));
    CHECK_EQ(steps.size(), (size_t)12, "12 steps written");
    bool hasLevel1 = false, hasShort = false;
    std::string deepest;
    for (const std::string& s : steps) {
        if (s == "01 1-THEN 01 - Level 1 step.csc") hasLevel1 = true;
        if (startsWith(s, "01-E01-E01-E01-E01-E01-E01-E01-E01-E01-E01-E01-T01")) {
            hasShort = true;
            deepest = s;
        }
    }
    CHECK(hasLevel1, "shallow step keeps its full name");
    CHECK(hasShort, "deepest step written short");
    for (const std::string& f : listFilesRecursive(e.scripts))
        if (f.size() >= 260) {
            printf("[FAIL] %zu characters: %s\n", f.size(), f.c_str());
            g_fail++;
            break;
        }
    g_pass++;   // path-length scan done
    assertNothingChanged(e.cfg, "DeepSteps read back");

    if (!deepest.empty()) {
        std::string path = pathJoin(nested, deepest);
        writeFile(path, replaceAll(readFileOr(path, ""), "CLEARDATA", "CLEARBLOCK ALL; CLEARDATA"));
        std::vector<LocalChanges::Change> changes = LocalChanges::scan(e.cfg);
        CHECK_EQ(changes.size(), (size_t)1, "edited deep step reported");
        if (!changes.empty())
            CHECK_EQ(fileName(changes[0].file), deepest, "the deep step is the change");
    }
}

static void testEmptyRule() {
    Extracted e = extractDemo(copyFixture("Demo"));
    std::string file = pathJoin(e.scripts, "Planning/EPBCS/Plan1/Rules/Empty Rule.csc");
    CHECK_EQ(readFileOr(file, "?"), std::string(""), "empty rule is an empty file");
    assertNothingChanged(e.cfg, "EmptyRule unchanged");

    writeFile(file, "CLEARDATA \"OEP_Plan\";\n");
    std::vector<LocalChanges::Change> changes = LocalChanges::scan(e.cfg);
    CHECK_EQ(changes.size(), (size_t)1, "written empty rule reported");
    if (!changes.empty())
        CHECK_EQ(fileName(changes[0].file), std::string("Empty Rule.csc"), "the empty rule is the change");
}

static void testCalculationsPullLeavesIpmAlone() {
    std::string local = copyFixture("Demo");
    std::string ipm = pathJoin(PathConstants::getScriptsRootPath(local, "Demo"),
                               PathConstants::IpmDirName, "Auto Predict");
    createDirs(ipm);
    std::string mine = pathJoin(ipm, std::string("Job") + IpmFiles::AutoPredictSuffix);
    writeFile(mine, "[1 Types]\n");

    Extracted e = extractDemo(local);
    CHECK(fileExists(mine), "the pull left the IPM folder's files");
    assertNothingChanged(e.cfg, "IPM files not reported by the calculations' check");
}

// ---------------------------------------------------------------- IpmTests.cs

struct IpmHarness {
    ConnectionConfig cfg;
    std::string edit;
    IpmPullResult result;

    std::string jobIni(const std::string& job) const {
        return pathJoin(edit, IpmFiles::AutoPredictFolder, job + IpmFiles::AutoPredictSuffix);
    }
    std::string calendars() const { return pathJoin(edit, IpmFiles::CalendarsIni); }
};

static IpmHarness ipmPull() {
    IpmHarness h;
    h.cfg = connection(copyFixture("Ipm"), "Test", "Vision");
    IpmService::writeEditFiles(h.cfg, h.result, nullptr);
    h.edit = IpmFiles::editDir(h.cfg);
    return h;
}

static const char* kAdvanced = "Revenue - Advanced";
static const char* kUnivariate = "Revenue - Forecast";

static void editFile(const std::string& path, const std::string& from, const std::string& to,
                     const char* what) {
    std::string text = readFileOr(path, "");
    bool found = text.find(from) != std::string::npos;
    if (!found) printf("[FAIL] '%s' is not in %s\n", from.c_str(), fileName(path).c_str());
    CHECK(found, what);
    writeFile(path, replaceAll(text, from, to));
}

static void testIpmPullWritesFiles() {
    IpmHarness h = ipmPull();
    CHECK_EQ(h.result.autoPredictJobs, 2, "2 Auto Predict jobs");
    CHECK_EQ(h.result.calendars, 2, "2 calendars");
    CHECK(h.result.events, "events written");
    CHECK_EQ(h.result.skipped, 0, "no IPM artifacts skipped");
    CHECK(fileExists(h.jobIni(kAdvanced)), "advanced job ini exists");
    CHECK(fileExists(h.jobIni(kUnivariate)), "univariate job ini exists");
    CHECK(fileExists(h.calendars()), "calendars ini exists");
    CHECK(fileExists(pathJoin(h.edit, IpmFiles::EventsXml)), "events xml exists");
}

static void testIpmPullReadsBackUnchanged() {
    IpmHarness h = ipmPull();
    auto changes = IpmService::scan(h.cfg);
    if (!changes.empty()) {
        std::vector<std::string> shown;
        for (const auto& c : changes) shown.push_back(c.relative + ": " + c.reason);
        printf("[FAIL] IPM changed right after pull:%s\n", lines(shown).c_str());
    }
    CHECK(changes.empty(), "IPM reads back unchanged");
    for (const std::string& f : listFilesRecursive(h.edit)) {
        auto plan = IpmService::plan(h.cfg, f);
        CHECK(plan.has_value(), "every IPM file plans");
        if (plan) {
            bool clean = plan->changes.empty() && plan->notes.empty();
            if (!clean) {
                std::vector<std::string> all = plan->changes;
                all.insert(all.end(), plan->notes.begin(), plan->notes.end());
                printf("[FAIL] %s:%s\n", fileName(f).c_str(), lines(all).c_str());
            }
            CHECK(clean, "IPM plan has no changes right after pull");
        }
    }
}

static void testAdvancedJobIniShape() {
    IpmHarness h = ipmPull();
    std::string ini = readFileOr(h.jobIni(kAdvanced), "");
    const char* order[] = {
        "[1 Types]", "[2 Calendar]", "[3 Historical Data]", "[3 Historical Data | Output | Revenue]",
        "[3 Historical Data | Driver | Units]", "[3 Historical Data | Driver | Price]", "[4 Future Data]",
        "[4 Future Data | Output | Revenue]", "[5 Prepare Data]", "[6 Model Settings]",
    };
    long at = -1;
    for (const char* section : order) {
        size_t next = ini.find(section);
        bool found = next != std::string::npos && (long)next > at;
        if (!found) printf("[FAIL] %s missing or out of order\n", section);
        CHECK(found, "wizard section order");
        if (found) at = (long)next;
    }
    CHECK(ini.find("Generate predictions = Advanced Predictions") != std::string::npos, "advanced marker");
    CHECK(ini.find("Version = Final") != std::string::npos, "model scope per dimension");
    CHECK(ini.find("Entity = North, South") != std::string::npos, "member IDs shown as names");
    CHECK(ini.find("Product = Product B") != std::string::npos, "the future's own members");
    CHECK(ini.find("Revenue | Missing values = zero") != std::string::npos, "prepare-data rows");
    CHECK(ini.find("algorithms = Auto") != std::string::npos, "model settings rows");
    CHECK(ini.find("{id:") == std::string::npos, "all members named");
    CHECK(ini.find("Best case") == std::string::npos, "scope dimension names are not a setting");
}

static void testWithoutDimensionsIdsRoundTrip() {
    IpmHarness h = ipmPull();
    deleteTree(pathJoin(h.cfg.localFolderPath, ".epm"));
    IpmPullResult again;
    IpmService::writeEditFiles(h.cfg, again, nullptr);
    std::string ini = readFileOr(h.jobIni(kAdvanced), "");
    CHECK(ini.find("Account = {id:aaaaaaaa-0000-4000-8000-000000000001}") != std::string::npos,
          "unknown members stay as ids");
    CHECK(IpmService::scan(h.cfg).empty(), "id-only ini still reads back unchanged");
}

static void testLocalChangesIgnoreIpm() {
    IpmHarness h = ipmPull();
    editFile(h.jobIni(kAdvanced), "Historical periods = 24", "Historical periods = 30", "period line found");
    CHECK(LocalChanges::scan(h.cfg).empty(), "the calculations' scan ignores the IPM folder");
    CHECK_EQ(IpmService::scan(h.cfg).size(), (size_t)1, "the IPM scan sees the edit");
}

static void testAdvancedJobEdits() {
    IpmHarness h = ipmPull();
    std::string path = h.jobIni(kAdvanced);
    editFile(path,
             "[3 Historical Data | Output | Revenue]\nInput type = Cell Value\nCalendar = Budget Calendar\nAccount = Revenue\nEntity = North, South",
             "[3 Historical Data | Output | Revenue]\nInput type = Cell Value\nCalendar = Budget Calendar\nAccount = Revenue\nEntity = North",
             "output section found");
    // Remove the driver Units (both steps and its Prepare Data lines).
    std::string text = readFileOr(path, "");
    for (const char* step : {"3 Historical Data", "4 Future Data"}) {
        std::string header = std::string("[") + step + " | Driver | Units]";
        size_t start = text.find(header);
        CHECK(start != std::string::npos, "Units section found");
        size_t end = text.find("\n[", start + 1);
        text.erase(start, end + 1 - start);
    }
    {
        std::vector<std::string> keep;
        for (const std::string& l : split(text, '\n'))
            if (!startsWith(l, "Units | ")) keep.push_back(l);
        text = join(keep, "\n");
    }
    text = replaceAll(text, "[4 Future Data]\n",
                      "[3 Historical Data | Driver | Freight]\nCalendar = Budget Calendar\n"
                      "Account = \"Cost, Freight\"\nEntity = No Entity\n\n[4 Future Data]\n");
    text = replaceAll(text, "Price | Outliers = three_sigma", "Price | Outliers = none");
    text = replaceAll(text, "Start = FY26->Jan", "Start = FY26->Mar");
    text = replaceAll(text, "Scenario = Plan", "Scenario = Forecast");
    writeFile(path, text);

    auto plan = IpmService::plan(h.cfg, path);
    CHECK(plan.has_value(), "edited job plans");
    if (!plan) return;
    ISet expected{
        "[2 Calendar] Start: FY26->Jan \u2192 FY26->Mar",
        "[4 Future Data] Model Scope: Predicted, Periodic, Plan \u2192 Predicted, Periodic, Forecast",
        "removed driver 'Units'",
        "added driver 'Freight'",
        "[3 Historical Data | Output | Revenue] Entity: North, South \u2192 North",
        "[5 Prepare Data] Price | Outliers: three_sigma \u2192 none",
    };
    bool sameChanges = plan->changes.size() == expected.size();
    for (const std::string& c : plan->changes)
        if (!expected.count(c)) sameChanges = false;
    if (!sameChanges) printf("[FAIL] changes:%s\n", lines(plan->changes).c_str());
    CHECK(sameChanges, "advanced edit change list");

    xml::Document doc = xml::Document::parse(plan->xmlText);
    CHECK(doc.root != nullptr, "deployed XML parses");
    bool ok = false;
    json::JPtr m;
    if (doc.root)
        if (xml::NodePtr el = doc.root->element("MLModelMapping"))
            m = json::JValue::parse(el->value(), &ok);
    CHECK(ok && m, "MLModelMapping parses");
    if (ok && m) {
        auto inputNames = [&](const char* group) {
            std::vector<std::string> out;
            if (json::JPtr g = m->get(group))
                if (json::JPtr arr = g->get("inputFeatures"); arr && arr->isArray())
                    for (const json::JPtr& t : arr->arr)
                        if (t && t->isString()) out.push_back(t->s);
            return out;
        };
        std::vector<std::string> wantInputs{"Price", "Freight"};
        CHECK(inputNames("features") == wantInputs, "historical drivers reordered");
        CHECK(inputNames("forecastFeatures") == wantInputs, "future drivers reordered");

        auto feature = [&](const char* group, const std::string& name) -> json::JPtr {
            if (json::JPtr g = m->get(group))
                if (json::JPtr arr = g->get("feature"); arr && arr->isArray())
                    for (const json::JPtr& f : arr->arr)
                        if (f && f->getString("featureName") && *f->getString("featureName") == name) return f;
            return nullptr;
        };
        auto members = [&](const json::JPtr& f, const std::string& dim) {
            std::vector<std::string> out;
            if (f)
                if (json::JPtr dms = f->get("dimMappings"); dms && dms->isArray())
                    for (const json::JPtr& d : dms->arr)
                        if (d && d->getString("dimension") && *d->getString("dimension") == dim)
                            if (json::JPtr mem = d->get("members"); mem && mem->isArray())
                                for (const json::JPtr& t : mem->arr)
                                    if (t && t->isString()) out.push_back(t->s);
            return out;
        };
        CHECK(members(feature("features", "Revenue"), "Entity") ==
                  std::vector<std::string>{"eeeeeeee-0000-4000-8000-000000000001"},
              "Revenue entity narrowed to North");
        json::JPtr freight = feature("forecastFeatures", "Freight");
        CHECK(members(freight, "Account") == std::vector<std::string>{"aaaaaaaa-0000-4000-8000-000000000004"},
              "the future copies a new driver's historical members");
        CHECK(freight && freight->getString("frequencyUuid") &&
                  *freight->getString("frequencyUuid") == "11111111-0000-4000-8000-000000000002",
              "new driver's calendar id");
        json::JPtr price = feature("forecastFeatures", "Price");
        CHECK(price && price->getString("outliers") && *price->getString("outliers") == "none",
              "prepare-data change applies to both copies");
    }
    if (doc.root) {
        xml::NodePtr fitted;
        for (const xml::NodePtr& s : doc.root->elements("SliceMapping"))
            if (s->attrOr("sliceDefType") == "Base prediction target slice") fitted = s;
        CHECK(fitted != nullptr, "base prediction slice present");
        if (fitted) {
            xml::NodePtr sel = fitted->element("MbrSelection");
            CHECK(sel && sel->value() == "Predicted,Periodic,Forecast", "model scope slice updated");
        }
    }
}

static void testAdvancedJobProblems() {
    IpmHarness h = ipmPull();
    std::string path = h.jobIni(kAdvanced);
    editFile(path, "Entity = North, South", "Entity = North, Atlantis", "entity row");
    editFile(path, "Historical periods = 24", "Historical periods = many", "periods row");
    editFile(path, "Generate predictions = Advanced Predictions", "Generate predictions = Auto Predict", "pred row");
    writeFile(path, readFileOr(path, "") + "\n[7 Extras]\nFoo = 1\n");

    bool threw = false;
    std::string message;
    try {
        IpmService::plan(h.cfg, path);
    } catch (const EpmException& ex) {
        threw = true;
        message = ex.what();
    }
    CHECK(threw, "problems throw");
    CHECK(message.find("'Atlantis' is not a member of Entity") != std::string::npos, "bad member reported");
    CHECK(message.find("Historical periods must be a whole number") != std::string::npos, "bad number reported");
    CHECK(message.find("switching to or from Advanced Predictions is done in EPM") != std::string::npos,
          "prediction switch reported");
    CHECK(message.find("[7 Extras] is not a section") != std::string::npos, "unknown section reported");
}

static void testUnivariateJobEdits() {
    IpmHarness h = ipmPull();
    std::string path = h.jobIni(kUnivariate);
    std::string ini = readFileOr(path, "");
    CHECK(ini.find("Generate predictions = Auto Predict") != std::string::npos, "univariate marker");
    CHECK(ini.find("Anomaly Insights = true") != std::string::npos, "insight flag shown");
    CHECK(ini.find("Members = Actual, Final, Periodic, ILvl0Descendants(Total Revenue)") != std::string::npos,
          "member list shown");

    editFile(path, "Generate predictions = Auto Predict", "Generate predictions = None", "pred row");
    editFile(path, "Prediction Insights = false", "Prediction Insights = true", "insight row");
    editFile(path, "fillInMissingValues = true", "fillInMissingValues = false", "fill row");

    auto plan = IpmService::plan(h.cfg, path);
    CHECK(plan.has_value(), "univariate plan");
    if (!plan) return;
    if (plan->changes.size() != 3) printf("[FAIL] changes:%s\n", lines(plan->changes).c_str());
    CHECK_EQ(plan->changes.size(), (size_t)3, "3 changes");
    xml::Document doc = xml::Document::parse(plan->xmlText);
    CHECK(doc.root && doc.root->attrOr("isAutoPredictJob") == "false", "prediction off");
    CHECK(doc.root && doc.root->attrOr("isPredictionInsightJob") == "true", "insight on");
    CHECK(doc.root && doc.root->element("InsightResource") != nullptr, "unshown settings kept");
    if (doc.root)
        if (xml::NodePtr opt = doc.root->element("APPredictionOptions")) {
            bool ok = false;
            json::JPtr j = json::JValue::parse(opt->value(), &ok);
            json::JPtr v = ok && j ? j->get("fillInMissingValues") : nullptr;
            CHECK(v && v->type == json::JType::Bool && !v->b, "fillInMissingValues now false");
        }
}

static void testCalendarsEditAddKeep() {
    IpmHarness h = ipmPull();
    std::string text = readFileOr(h.calendars(), "");
    size_t forecast = text.find("[Forecast Calendar]");
    CHECK(forecast != std::string::npos, "forecast calendar section");
    size_t next = text.find("\n[", forecast + 1);
    text.erase(forecast, next + 1 - forecast);
    text = replaceAll(text, "Future periods = 12", "Future periods = 18");
    text += "\n[Quarterly]\nCubes = Plan1\nMembers = ILvl0Descendants(Years)->ILvl0Descendants(YearTotal)\n"
            "Start = FY25->Jan\nCurrent = FY26->Jan\nEnd = FY27->Dec\nHistorical periods = 12\nFuture periods = 24\n"
            "Date mapping frequency = 3\nDimensions = Years, Period\n";
    writeFile(h.calendars(), text);

    auto plan = IpmService::plan(h.cfg, h.calendars());
    CHECK(plan.has_value(), "calendars plan");
    if (!plan) return;
    ISet expected{"[Budget Calendar] Future periods: 12 \u2192 18", "new calendar [Quarterly]"};
    bool same = plan->changes.size() == expected.size();
    for (const std::string& c : plan->changes)
        if (!expected.count(c)) same = false;
    if (!same) printf("[FAIL] calendar changes:%s\n", lines(plan->changes).c_str());
    CHECK(same, "calendar change list");
    CHECK_EQ(plan->notes.size(), (size_t)1, "the calendar left out is noted");

    std::vector<IpmCalendar> after = IpmCalendarIni::read(plan->xmlText);
    ISet names;
    for (const IpmCalendar& c : after) names.insert(c.name);
    CHECK(names.count("Budget Calendar") && names.count("Quarterly") && names.count("Forecast Calendar") &&
              names.size() == 3,
          "all three calendars in the deployed XML");
    for (const IpmCalendar& c : after) {
        if (c.name == "Budget Calendar")
            CHECK_EQ(c.id, std::string("11111111-0000-4000-8000-000000000002"), "a calendar keeps its ID");
        if (c.name == "Quarterly")
            CHECK(c.id.size() == 36, "a new calendar gets an ID");
    }
}

static void testIpmPackage() {
    IpmHarness h = ipmPull();
    std::string path = h.jobIni(kAdvanced);
    editFile(path, "Future periods = 12", "Future periods = 6", "future periods row");
    auto plan = IpmService::plan(h.cfg, path);
    CHECK(plan.has_value(), "package plan");
    if (!plan) return;
    std::string zipBytes = IpmService::buildPackage(h.cfg, *plan);

    zip::Reader r;
    CHECK(r.open(zipBytes), "package is a zip");
    ISet names(r.names().begin(), r.names().end());
    const char* expected[] = {
        "Export.xml", "Import.xml", "HP-Vision/Import.xml", "HP-Vision/info/listing.xml",
        "HP-Vision/info/sourceInfo.xml",
        "HP-Vision/resource/Global Artifacts/Auto Predict/Revenue - Advanced.xml",
    };
    CHECK_EQ(names.size(), (size_t)6, "package holds 6 entries");
    for (const char* e : expected)
        CHECK(names.count(e) > 0, "package entry present");

    for (const char* manifest : {"Import.xml", "HP-Vision/Import.xml", "Export.xml"}) {
        auto content = r.read(manifest);
        CHECK(content.has_value(), "manifest readable");
        if (!content) continue;
        xml::Document doc = xml::Document::parse(*content);
        std::vector<xml::NodePtr> artifacts = doc.root ? doc.root->descendants("Artifact") : std::vector<xml::NodePtr>{};
        CHECK_EQ(artifacts.size(), (size_t)1, "one Artifact per manifest");
        if (artifacts.size() == 1) {
            CHECK_EQ(artifacts[0]->attrOr("parentPath"), std::string("/Global Artifacts/Auto Predict"),
                     "artifact parent path");
            CHECK_EQ(artifacts[0]->attrOr("pattern"), std::string(kAdvanced), "artifact pattern");
        }
    }
    if (auto listing = r.read("HP-Vision/info/listing.xml")) {
        xml::Document doc = xml::Document::parse(*listing);
        auto resources = doc.root ? doc.root->elements("resource") : std::vector<xml::NodePtr>{};
        CHECK_EQ(resources.size(), (size_t)1, "listing narrowed to one resource");
        if (resources.size() == 1)
            CHECK_EQ(resources[0]->attrOr("name"), std::string(kAdvanced), "listing names the job");
    }
    if (auto xmlEntry = r.read("HP-Vision/resource/Global Artifacts/Auto Predict/Revenue - Advanced.xml"))
        CHECK(*xmlEntry == plan->xmlText, "package carries the applied XML");
}

static void testMemberLinesForAutocomplete() {
    std::string dim;
    CHECK(AutoPredictIni::isMemberLine("3 Historical Data | Output | Revenue", "Entity", dim) && dim == "Entity",
          "output dimension line");
    CHECK(!AutoPredictIni::isMemberLine("3 Historical Data | Output | Revenue", "Calendar", dim),
          "calendar line is not members");
    CHECK(AutoPredictIni::isMemberLine("4 Future Data", "Version", dim) && dim == "Version", "scope line");
    CHECK(AutoPredictIni::isMemberLine("3 Historical Data", "Members", dim) && dim.empty(),
          "member list takes any dimension");
    CHECK(!AutoPredictIni::isMemberLine("6 Model Settings", "algorithms", dim), "settings are not members");
}

// ---------------------------------------------------------------- extras: template expansion + rule sync

static void testTemplateExpansionAndSync() {
    TemplateExpansion exp = TemplateExpander::expand("", "A;\n/* %Template(name:=\"X\") in comment */\nB;\n");
    CHECK(exp.canDeployToPlanning(), "calls in comments are inert");
    CHECK(!TemplateExpander::hasTemplateCalls("X;"), "no calls");
    CHECK(TemplateExpander::hasTemplateCalls("%Template(name:=\"X\", application:=\"A\", plantype:=\"P\")"),
          "call detected");
    TemplateExpansion missing = TemplateExpander::expand(
        "", "%Template(name:=\"X\", application:=\"A\", plantype:=\"P\")");
    CHECK(!missing.canDeployToPlanning(), "unknown template blocks planning");
    CHECK_EQ(TemplateExpander::inlineText("A.P.X", "body\n\n"),
             std::string("/* Start Template:A.P.X*/\nbody\n/* End Template:A.P.X*/\n"),
             "inline text trims one trailing break");
}

// ---------------------------------------------------------------- main

int main() {
    @autoreleasepool {
        g_testRoot = pathJoin(std::string([NSTemporaryDirectory() UTF8String]),
                              "CalcStudioEPM.tests." + std::to_string(unixTimeMillis()));
        createDirs(g_testRoot);
        ConfigStore::setSettingsDir(pathJoin(g_testRoot, "settings"));

        testXmlRoundTrip();
        testZipRoundTrip();
        testRtpsHeader();
        testPathConstants();
        testIpmList();
        testValidators();
        testDemoEveryKindIsExtracted();
        testDemoReadsBackUnchanged();
        testEditedScriptIsReported();
        testEditedRuleSetIniIsReported();
        testDeepStepsInALongFolder();
        testEmptyRule();
        testCalculationsPullLeavesIpmAlone();
        testIpmPullWritesFiles();
        testIpmPullReadsBackUnchanged();
        testAdvancedJobIniShape();
        testWithoutDimensionsIdsRoundTrip();
        testLocalChangesIgnoreIpm();
        testAdvancedJobEdits();
        testAdvancedJobProblems();
        testUnivariateJobEdits();
        testCalendarsEditAddKeep();
        testIpmPackage();
        testMemberLinesForAutocomplete();
        testTemplateExpansionAndSync();

        deleteTree(g_testRoot);
        printf("RESULT: %s (%d checks, %d failures)\n", g_fail ? "FAILURES" : "ALL PASS", g_pass + g_fail, g_fail);
        return g_fail ? 1 : 0;
    }
}
