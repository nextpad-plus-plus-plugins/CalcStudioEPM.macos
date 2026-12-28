// Port of NppPlugin/AutoComplete.cs — Scintilla's own autocomplete lists for
// CalcStudio scripts (Calc Script functions / SET options / {prompts} /
// "member names" with aliases / FIX( template, Groovy member chains, Auto
// Predict .ini values) plus the parameter-hint calltips.
//
// macOS host adaptations (bead nppmac-c3e.20 — the host's own autocompletion
// fights plugin lists):
//  • every SCI_AUTOCSHOW is deferred one main-queue turn, so it runs AFTER the
//    host's handleCharAdded (which cancels lists on non-word chars and would
//    otherwise kill a list we open on '@', '{', '.', ' ' or '(');
//  • while one of our lists is open, every further word character re-shows it
//    for the longer prefix (the host's no-API word completion would otherwise
//    replace it on a UDL buffer);
//  • SCN_AUTOCCOMPLETED is never forwarded by this host, so ALL insertion goes
//    through SCN_AUTOCSELECTION: we cancel the list there (Scintilla then
//    inserts nothing) and insert + fix up ourselves.
// Scintilla documents the cancel-in-AUTOCSELECTION technique explicitly.

#import <Cocoa/Cocoa.h>
#include "PluginShared.h"
#include "GroovySupport.h"
#include "Ipm.h"
#include "PackageBuilder.h"
#include "GraphicalRule.h"

#include <algorithm>
#include <cctype>
#include <regex>

namespace csp {

using namespace cse;

static const char* kSeparator = "\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80"
                                "\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80"
                                "\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80\xE2\x94\x80"; // ────…, no spaces

enum class ListKind { None, CalcFunctions, CalcSetOptions, CalcVariables, Members, FixTemplate, GroovyMembers, GroovyRtps };
enum class Script { None, CalcScript, Groovy };

static ListKind    g_kind = ListKind::None;
static std::string g_groovyType;
static intptr_t    g_prevIgnoreCase = 0, g_prevOrder = 0;
static intptr_t    g_anchorPos = -1;     // where the completable text begins (for re-shows)
static uint64_t    g_showSeq = 0;        // invalidates stale deferred shows

// Member completion state (mirrors the C# statics).
static std::map<std::string, std::string> g_memberPicks;   // list line → member
static intptr_t    g_memberStart = -1;
static std::string g_memberClose = "\"";
static std::string g_memberOpen;
static std::string g_dimension;          // "" = every dimension
static bool        g_haveDimension = false;

// FIX template state.
static std::vector<std::pair<std::string, bool>> g_fixDimensions;
static std::string g_fixIndent;

// Parameter-hint state.
static bool        g_hintActive = false;
static std::string g_hintText;
static intptr_t    g_hintPos = 0;

// ---------------------------------------------------------------- small helpers

static intptr_t sciS(NppHandle sci, uint32_t m, uintptr_t w = 0, intptr_t l = 0) { return sendSci(sci, m, w, l); }

static std::string sciRange(NppHandle sci, intptr_t start, intptr_t end) {
    if (end <= start) return "";
    std::string out((size_t)(end - start) + 1, '\0');
    Sci_TextRangeFull tr;
    tr.chrg.cpMin = (Sci_Position)start;
    tr.chrg.cpMax = (Sci_Position)end;
    tr.lpstrText = out.data();
    sciS(sci, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);
    out.resize(strlen(out.c_str()));
    return out;
}

static void sciReplace(NppHandle sci, intptr_t start, intptr_t end, const std::string& text) {
    sciS(sci, SCI_SETTARGETRANGE, (uintptr_t)start, end);
    sciS(sci, SCI_REPLACETARGET, text.size(), (intptr_t)text.c_str());
}

static std::string fullText(NppHandle sci) {
    intptr_t len = sciS(sci, SCI_GETLENGTH);
    return sciRange(sci, 0, std::min<intptr_t>(len, 4 * 1024 * 1024));
}

static std::string lastLine(const std::string& text) {
    size_t nl = text.rfind('\n');
    return nl == std::string::npos ? text : text.substr(nl + 1);
}

// ---------------------------------------------------------------- context

static bool isRuleIni(const std::string& path) {
    std::string name = fileName(path);
    return ieq(name, GraphicalRule::RuleIniName) && !GraphicalRule::ruleFolderOf(path).empty();
}

static std::optional<ConnectionConfig> connectionFor(const std::string& path) {
    if (path.empty()) return std::nullopt;
    std::optional<ConnectionConfig> best;
    size_t bestLen = 0;
    try {
        for (const ConnectionConfig& c : ConfigStore::getAll()) {
            if (trim(c.localFolderPath).empty()) continue;
            std::string folder = trimEnd(c.localFolderPath, "/") + "/";
            if (istartsWith(path, folder) && folder.size() > bestLen) { best = c; bestLen = folder.size(); }
        }
    } catch (...) { return std::nullopt; }
    return best;
}

static Script currentScript(std::string& path) {
    path = activeFilePath();
    std::string ext = lower(fileExt(path));
    if (ext == ".csc") return Script::CalcScript;
    if (isRuleIni(path)) return Script::CalcScript;
    if (ext == ".groovy") return Script::Groovy;
    if (ext == ".js" && icontains(path, ".Scripts/") && connectionFor(path)) return Script::Groovy;
    return Script::None;
}

static bool inCommentOrString(const std::string& text, Script script) {
    size_t open = text.rfind("/*");
    if (open != std::string::npos && text.find("*/", open) == std::string::npos) return true;
    std::string line = lastLine(text);
    auto count = [&line](char q) { return std::count(line.begin(), line.end(), q); };
    if (script == Script::Groovy) {
        size_t sl = line.find("//");
        if (sl != std::string::npos &&
            std::count(line.begin(), line.begin() + (long)sl, '"') % 2 == 0) return true;
        if (count('\'') % 2 == 1) return true;
    }
    return count('"') % 2 == 1;
}

// ---------------------------------------------------------------- the list

static void closeList(NppHandle sci) {
    if (g_kind == ListKind::None) return;
    if (g_kind == ListKind::Members || g_kind == ListKind::FixTemplate)
        sciS(sci, SCI_AUTOCSETSEPARATOR, ' ');
    g_kind = ListKind::None;
    g_anchorPos = -1;
    sciS(sci, SCI_AUTOCSETIGNORECASE, (uintptr_t)g_prevIgnoreCase);
    sciS(sci, SCI_AUTOCSETORDER, (uintptr_t)g_prevOrder);
}

// Deferred one main-queue turn so it outlives the host's handleCharAdded
// (which runs after the plugin notification and cancels/replaces lists).
static void show(NppHandle sci, ListKind kind, int lenEntered,
                 const std::vector<std::string>& items, char separator = ' ') {
    std::string list;
    for (const std::string& i : items) {
        if (i.empty() || i.find(separator) != std::string::npos) continue;
        if (!list.empty()) list.push_back(separator);
        list += i;
    }
    if (list.empty()) return;

    g_prevIgnoreCase = sciS(sci, SCI_AUTOCGETIGNORECASE);
    g_prevOrder      = sciS(sci, SCI_AUTOCGETORDER);
    g_kind = kind;

    uint64_t seq = ++g_showSeq;
    intptr_t caretAtShow = sciS(sci, SCI_GETCURRENTPOS);
    std::string listCopy = list;
    char sep = separator;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (seq != g_showSeq || g_kind != kind) return;                   // superseded
        if (sciS(sci, SCI_GETCURRENTPOS) != caretAtShow) return;          // caret moved on
        sciS(sci, SCI_AUTOCSETSEPARATOR, (uintptr_t)sep);
        sciS(sci, SCI_AUTOCSETIGNORECASE, 1);
        sciS(sci, SCI_AUTOCSETCASEINSENSITIVEBEHAVIOUR, 1);
        sciS(sci, SCI_AUTOCSETORDER, 2);           // custom order: keep our groups
        sciS(sci, SCI_AUTOCSETAUTOHIDE, 1);
        sciS(sci, SCI_AUTOCSETMAXHEIGHT, 12);
        sciS(sci, SCI_CALLTIPCANCEL);
        sciS(sci, SCI_AUTOCSHOW, (uintptr_t)lenEntered, (intptr_t)listCopy.c_str());
    });
}

// ---------------------------------------------------------------- calltips

static void showTip(NppHandle sci, intptr_t pos, const std::string& text, long hlStart, long hlEnd) {
    long bg = (long)sciS(sci, SCI_STYLEGETBACK, STYLE_DEFAULT);          // 0xBBGGRR
    long r = bg & 0xFF, g = (bg >> 8) & 0xFF, b = (bg >> 16) & 0xFF;
    bool dark = (r * 299 + g * 587 + b * 114) / 1000 < 128;
    long back, fore, hlt;
    if (dark) {
        auto lift = [](long v) { return std::min<long>(255, v + 0x22); };
        back = lift(r) | (lift(g) << 8) | (lift(b) << 16);
        fore = 0xDCDCDC;
        hlt  = 0xFFB66C;
    } else {
        back = 0xE1FFFF;
        fore = 0x202020;
        hlt  = 0xC05000;
    }
    sciS(sci, SCI_CALLTIPSETBACK, (uintptr_t)back);
    sciS(sci, SCI_CALLTIPSETFORE, (uintptr_t)fore);
    sciS(sci, SCI_CALLTIPSETFOREHLT, (uintptr_t)hlt);
    sciS(sci, SCI_CALLTIPSHOW, (uintptr_t)pos, (intptr_t)text.c_str());
    if (hlStart >= 0 && hlEnd > hlStart)
        sciS(sci, SCI_CALLTIPSETHLT, (uintptr_t)hlStart, hlEnd);
}

static void cancelHint(NppHandle sci) {
    if (!g_hintActive) return;
    g_hintActive = false;
    sciS(sci, SCI_CALLTIPCANCEL);
}

// The '(' of the call the end of text is inside, and the argument index.
static long innermostOpenParen(const std::string& text, Script script, int& argIndex) {
    argIndex = 0;
    int depth = 0;
    long stop = std::max<long>(0, (long)text.size() - 8000);
    for (long i = (long)text.size() - 1; i >= stop; i--) {
        char c = text[(size_t)i];
        if (c == '/' && i > 0 && text[(size_t)i - 1] == '*') {
            size_t o = text.rfind("/*", (size_t)i - 1);
            if (o == std::string::npos) return -1;
            i = (long)o;
            continue;
        }
        if (c == '"' || (c == '\'' && script == Script::Groovy)) {
            size_t o = i > 0 ? text.rfind(c, (size_t)i - 1) : std::string::npos;
            if (o == std::string::npos || (long)o == i) return -1;
            i = (long)o;
            continue;
        }
        if (c == ')' || c == ']') depth++;
        else if (c == '(') {
            if (depth == 0) return i;
            depth--;
        } else if (c == '[') {
            if (depth == 0) return -1;
            depth--;
        } else if (c == ',' && depth == 0) argIndex++;
        else if (depth == 0 && (c == ';' || (script == Script::Groovy && (c == '{' || c == '}'))))
            return -1;
    }
    return -1;
}

static std::vector<std::pair<int, int>> paramRanges(const std::string& signature) {
    std::vector<std::pair<int, int>> result;
    size_t open = signature.find('('), close = signature.rfind(')');
    if (open == std::string::npos || close == std::string::npos || close <= open + 1) return result;
    int depth = 0;
    size_t start = open + 1;
    for (size_t i = open + 1; i <= close; i++) {
        char c = i < close ? signature[i] : ',';
        if (c == '(' || c == '<') depth++;
        else if (c == ')' || c == '>') depth--;
        else if (c == ',' && depth == 0) {
            size_t a = start, b = i;
            while (a < b && (signature[a] == ' ' || signature[a] == '[')) a++;
            while (b > a && (signature[b - 1] == ' ' || signature[b - 1] == ']')) b--;
            if (b > a) result.push_back({(int)a, (int)b});
            start = i + 1;
        }
    }
    return result;
}

static void parameterHint(NppHandle sci, Script script, const std::string& before, intptr_t caret) {
    int arg = 0;
    long open = innermostOpenParen(before, script, arg);
    if (open < 0) { cancelHint(sci); return; }

    std::string head = trimEnd(before.substr(0, (size_t)open));
    std::vector<std::string> lines;
    size_t nameLength = 0;
    if (script == Script::CalcScript) {
        std::smatch m;
        if (std::regex_search(head, m, std::regex(R"(@\w+$)"))) {
            CalcScriptCatalog catalog = CalcScriptCatalog::load();
            for (const CalcFunction& f : catalog.functions)
                if (ieq(f.name, m.str()) && !trim(f.syntax).empty()) { lines.push_back(f.syntax); break; }
            nameLength = m.str().size();
        }
    } else {
        auto chain = GroovyTypeInference::parseChain(head);
        if (!chain.empty()) {
            const GroovyApi& api = GroovyApi::instance();
            std::string method = chain.back().name;
            const GroovyApi::TypeInfo* receiver = nullptr;
            if (chain.size() > 1) {
                std::vector<GroovyTypeInference::Segment> front(chain.begin(), chain.end() - 1);
                receiver = api.find(GroovyTypeInference::resolveChain(front, head, api, 0));
            }
            std::vector<std::string> found;
            if (receiver)
                for (const GroovyApi::Method* m : api.allMethods(receiver))
                    if (m->name == method) found.push_back(m->toString());
            if (found.empty())
                for (const auto& [tn, t] : api.types)
                    for (const auto& m : t.methods)
                        if (m.name == method) found.push_back(m.toString());
            std::vector<std::string> uniq;
            for (const std::string& s : found)
                if (std::find(uniq.begin(), uniq.end(), s) == uniq.end() && uniq.size() < 8) uniq.push_back(s);
            lines = uniq;
            nameLength = method.size();
        }
    }
    if (lines.empty()) { cancelHint(sci); return; }

    long pick = -1;
    for (size_t i = 0; i < lines.size(); i++)
        if ((int)paramRanges(lines[i]).size() > arg) { pick = (long)i; break; }
    if (pick < 0) pick = 0;
    std::string text = join(lines, "\n");
    long lineStart = 0;
    for (long i = 0; i < pick; i++) lineStart += (long)lines[(size_t)i].size() + 1;
    auto ranges = paramRanges(lines[(size_t)pick]);
    long hs = -1, he = -1;
    if (!ranges.empty()) {
        auto r = ranges[std::min<size_t>((size_t)arg, ranges.size() - 1)];
        hs = lineStart + r.first;
        he = lineStart + r.second;
    }

    size_t nameIndex = head.size() >= nameLength ? head.size() - nameLength : 0;
    intptr_t tipPos = caret - (intptr_t)(before.size() - nameIndex);   // UTF-8: bytes

    bool same = g_hintActive && g_hintText == text && g_hintPos == tipPos &&
                sciS(sci, SCI_CALLTIPACTIVE) != 0;
    if (same)
        sciS(sci, SCI_CALLTIPSETHLT, (uintptr_t)hs, he);
    else
        showTip(sci, tipPos, text, hs, he);
    g_hintActive = true;
    g_hintText = text;
    g_hintPos = tipPos;
}

// ---------------------------------------------------------------- members

static const int kMaxMemberItems = 400;

struct MemberIndex {
    std::shared_ptr<EpmMetadata::Dimensions> dims;   // identity of the load
    std::string cube, dimension;
    std::vector<std::string> names;                            // sorted, case-insensitive
    std::map<std::string, std::string, ILess> aliasOf;
    std::vector<std::string> aliases, aliasMembers;            // sorted by alias, parallel
};
static MemberIndex g_memberIndex;

static const MemberIndex& indexFor(const EpmMetadata& md, const std::string& cube,
                                   const std::string& dimension) {
    MemberIndex& c = g_memberIndex;
    if (c.dims == md.dims && ieq(c.cube, cube) && ieq(c.dimension, dimension)) return c;

    std::vector<const EpmMetadata::DimensionInfo*> dims;
    if (!cube.empty()) {
        auto it = md.dims->byCube.find(cube);
        if (it != md.dims->byCube.end())
            for (const auto& [n, d] : it->second) dims.push_back(&d);
    } else {
        for (const auto& [n, d] : md.dims->byName) dims.push_back(&d);
    }
    if (!dimension.empty()) {
        std::vector<const EpmMetadata::DimensionInfo*> only;
        for (const auto* d : dims)
            if (ieq(d->name, dimension)) only.push_back(d);
        if (!only.empty()) dims = only;
    }
    auto usable = [](const std::string& n) { return !n.empty() && n.find('\n') == std::string::npos; };

    c = MemberIndex{};
    c.dims = md.dims;
    c.cube = cube;
    c.dimension = dimension;
    std::set<std::string, ILess> nameSet;
    for (const auto* d : dims) {
        if (usable(d->name)) nameSet.insert(d->name);
        for (const std::string& m : d->members)
            if (usable(m)) nameSet.insert(m);
        for (const auto& n : d->nodes)
            if (usable(n.name) && usable(n.alias) && !ieq(n.alias, n.name) && !c.aliasOf.count(n.name))
                c.aliasOf[n.name] = n.alias;
    }
    c.names.assign(nameSet.begin(), nameSet.end());
    std::vector<std::pair<std::string, std::string>> byAlias(c.aliasOf.begin(), c.aliasOf.end());
    std::sort(byAlias.begin(), byAlias.end(),
              [](const auto& a, const auto& b) { return ILess()(a.second, b.second); });
    for (const auto& [member, alias] : byAlias) {
        c.aliases.push_back(alias);
        c.aliasMembers.push_back(member);
    }
    return c;
}

static size_t lowerBound(const std::vector<std::string>& sorted, const std::string& prefix) {
    ILess less;
    size_t lo = 0, hi = sorted.size();
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (less(sorted[mid], prefix)) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

static bool showMembers(NppHandle sci, const std::string& path, const std::string& prefix, bool inRuleCube) {
    auto cfg = connectionFor(path);
    if (!cfg) return false;
    EpmMetadata md = EpmMetadata::load(cfg->localFolderPath);
    if (!md.hasDimensions()) return false;
    std::string cube;
    if (inRuleCube) {
        try { cube = PackageBuilder::parseScriptPath(path).cube; } catch (...) {}
    }
    const MemberIndex& ix = indexFor(md, md.hasCube(cube) ? cube : "",
                                     g_haveDimension ? g_dimension : "");

    std::vector<std::string> byName, byAlias;
    std::set<std::string, ILess> seen;
    for (size_t i = lowerBound(ix.names, prefix);
         i < ix.names.size() && (int)byName.size() < kMaxMemberItems; i++) {
        if (!istartsWith(ix.names[i], prefix)) break;
        if (seen.insert(ix.names[i]).second) byName.push_back(ix.names[i]);
    }
    for (size_t i = lowerBound(ix.aliases, prefix);
         i < ix.aliases.size() && (int)(byName.size() + byAlias.size()) < kMaxMemberItems; i++) {
        if (!istartsWith(ix.aliases[i], prefix)) break;
        if (seen.insert(ix.aliasMembers[i]).second) byAlias.push_back(ix.aliasMembers[i]);
    }
    if (byName.empty() && byAlias.empty()) return true;

    g_memberPicks.clear();
    auto line = [&ix](const std::string& member) {
        auto it = ix.aliasOf.find(member);
        std::string text = it != ix.aliasOf.end() ? member + " - " + it->second : member;
        if (!g_memberPicks.count(text)) g_memberPicks[text] = member;
        return text;
    };
    std::vector<std::string> items;
    for (const std::string& m : byName) items.push_back(line(m));
    if (!byName.empty() && !byAlias.empty()) items.push_back(kSeparator);
    for (const std::string& m : byAlias) items.push_back(line(m));

    intptr_t pos = sciS(sci, SCI_GETCURRENTPOS);
    show(sci, ListKind::Members, 0, items, '\n');
    g_memberStart = pos - (intptr_t)prefix.size();
    g_anchorPos = g_memberStart;
    return true;
}

static long openCalcQuote(const std::string& line) {
    return std::count(line.begin(), line.end(), '"') % 2 == 1 ? (long)line.rfind('"') : -1;
}

static long openGroovyQuote(const std::string& line) {
    std::string l = line;
    size_t p;
    while ((p = l.find("\"\"\"")) != std::string::npos) l.replace(p, 3, "   ");
    while ((p = l.find("'''")) != std::string::npos) l.replace(p, 3, "   ");
    size_t q = l.find_last_of("\"'");
    if (q == std::string::npos) return -1;
    size_t comment = l.find("//");
    if (comment != std::string::npos && comment < q) {
        long quotesBefore = 0;
        for (size_t i = 0; i < comment; i++)
            if (l[i] == '"' || l[i] == '\'') quotesBefore++;
        if (quotesBefore % 2 == 0) return -1;
    }
    if (q > 0 && l[q - 1] == '\\') return (long)q;
    char quote = l[q];
    int count = 0;
    for (size_t i = 0; i <= q; i++)
        if (l[i] == quote && (i == 0 || l[i - 1] != '\\')) count++;
    return count % 2 == 1 ? (long)q : -1;
}

static bool memberCompletion(NppHandle sci, const std::string& path, const std::string& before, Script script) {
    g_memberOpen.clear();
    size_t open = before.rfind("/*");
    if (open != std::string::npos && before.find("*/", open) == std::string::npos) return false;

    std::string line = lastLine(before);
    long quote = script == Script::Groovy ? openGroovyQuote(line) : openCalcQuote(line);
    if (quote < 0) return false;
    std::string prefix = line.substr((size_t)quote + 1);
    if (prefix.empty() || prefix.size() > 80 ||
        prefix.find_first_of("{[&$") != std::string::npos) return true;
    g_memberClose = std::string(quote > 0 && line[(size_t)quote - 1] == '\\' ? "\\" : "") + line[(size_t)quote];
    if (script == Script::Groovy) return showMembers(sci, path, prefix, false);

    std::string beforeQuote = before.substr(0, before.size() - prefix.size() - 1);
    long stmt = -1;
    size_t semi = beforeQuote.rfind(';'), cmt = beforeQuote.rfind("*/");
    if (semi != std::string::npos) stmt = (long)semi;
    if (cmt != std::string::npos) stmt = std::max(stmt, (long)cmt + 1);
    std::string tail = beforeQuote.substr((size_t)(stmt + 1));
    std::smatch first;
    if (std::regex_search(tail, first, std::regex(R"(^\s*([A-Za-z_]\w*))")) &&
        CalcScriptChecks::isNonMemberStatement(first[1].str()))
        return true;
    int argIgnored = 0;
    long paren = innermostOpenParen(beforeQuote, Script::CalcScript, argIgnored);
    if (paren >= 0) {
        std::string head = trimEnd(beforeQuote.substr(0, (size_t)paren));
        if (iendsWith(head, "%Template")) return true;
        std::smatch fn;
        if (std::regex_search(head, fn, std::regex(R"(@(\w+)$)")) &&
            !CalcScriptChecks::isMemberFunction(fn[1].str()))
            return true;
    }
    return showMembers(sci, path, prefix, true);
}

// ---------------------------------------------------------------- 00 - Rule.ini values

static bool ruleIniValue(const std::string& before, std::string& value, bool& haveDim, std::string& dim) {
    value.clear();
    haveDim = false;
    dim.clear();
    std::string line = lastLine(before);
    std::string t = trimStart(line);
    if (startsWith(t, ";") || startsWith(t, "[")) return false;
    size_t eq = line.find('=');
    if (eq == std::string::npos) return false;
    std::string key = trim(line.substr(0, eq));
    value = line.substr(eq + 1);

    std::string head = before.substr(0, before.size() - line.size());
    std::string section;
    std::regex rx(R"((^|\n)[ \t]*\[([^\]\r\n]*)\])");
    for (std::sregex_iterator it(head.begin(), head.end(), rx), end; it != end; ++it)
        section = trim((*it)[2].str());
    if (ieq(section, "Global range") || iendsWith(section, " FIX")) {
        dim = key;
        haveDim = true;
        return !key.empty();
    }
    return ieq(key, "Member") || ieq(key, "Test");
}

static bool bareMemberCompletion(NppHandle sci, const std::string& path, const std::string& value) {
    std::string v = trimStart(value);
    if (v.empty() || v.size() > 80 ||
        v.find_first_of("\"@(),{}&[]:#->") != std::string::npos) return false;
    g_memberOpen = "\"";
    g_memberClose = "\"";
    return showMembers(sci, path, v, true);
}

// ---------------------------------------------------------------- FIX( template

static bool fixTemplateOffer(NppHandle sci, const std::string& path, const std::string& before, intptr_t pos) {
    std::string line = lastLine(before);
    std::smatch m;
    if (!std::regex_search(line, m,
            std::regex(R"(^([ \t]*)(?:.*?[\s;)])?(FIX|EXCLUDE)\s*\($)", std::regex::icase)))
        return false;
    if (inCommentOrString(before.substr(0, before.size() - 1), Script::CalcScript)) return false;

    intptr_t lineNo  = sciS(sci, SCI_LINEFROMPOSITION, (uintptr_t)pos);
    intptr_t lineEnd = sciS(sci, SCI_GETLINEENDPOSITION, (uintptr_t)lineNo);
    std::string after = trim(sciRange(sci, pos, lineEnd));
    if (!after.empty() && after != ")") return false;

    auto cfg = connectionFor(path);
    if (!cfg) return false;
    EpmMetadata md = EpmMetadata::load(cfg->localFolderPath);
    std::string cube;
    try { cube = PackageBuilder::parseScriptPath(path).cube; } catch (...) {}
    auto dims = CubeDensity::fixDimensions(cfg->localFolderPath, md, cube);
    if (dims.empty()) return false;

    g_fixDimensions = dims;
    g_fixIndent = m[1].str();
    long dense = (long)std::count_if(dims.begin(), dims.end(), [](const auto& d) { return d.second; });
    char header[160];
    snprintf(header, sizeof(header), "Dimensions of %s (%ld sparse, %ld dense)",
             cube.c_str(), (long)dims.size() - dense, dense);
    show(sci, ListKind::FixTemplate, 0, {header}, '\n');
    g_anchorPos = pos;
    return true;
}

static std::string fixTemplate(const std::vector<std::pair<std::string, bool>>& dims,
                               const std::string& indent, bool closeBracket, size_t& caret) {
    std::string inner = indent + "\t";
    auto comment = [](const std::pair<std::string, bool>& d) {
        return "/*" + d.first + (d.second ? " - Dense" : "") + "*/";
    };
    size_t width = 0;
    for (const auto& d : dims) width = std::max(width, comment(d).size() + 1);
    std::string sb;
    caret = std::string::npos;
    bool firstDense = true;
    bool anySparse = std::any_of(dims.begin(), dims.end(), [](const auto& d) { return !d.second; });
    for (const auto& d : dims) {
        if (d.second && firstDense && anySparse) sb += '\n';
        if (d.second) firstDense = false;
        std::string c = comment(d);
        sb += '\n' + inner + c + std::string(width - c.size(), ' ');
        if (caret == std::string::npos) caret = sb.size();
    }
    sb += '\n' + indent;
    if (closeBracket) sb += ')';
    if (caret == std::string::npos) caret = sb.size();
    return sb;
}

// ---------------------------------------------------------------- variables / Groovy

static void showVariablesList(NppHandle sci, const std::string& path,
                              std::vector<std::string> usedNames, ListKind kind) {
    std::set<std::string, ILess> usedSet;
    std::vector<std::string> used;
    for (const std::string& n : usedNames)
        if (!n.empty() && usedSet.insert(n).second) used.push_back(n);
    std::sort(used.begin(), used.end(), [](const std::string& a, const std::string& b) { return ILess()(a, b); });

    std::vector<std::string> others;
    if (auto cfg = connectionFor(path)) {
        try {
            if (auto dict = VariableDictionary::loadOrRebuild(cfg->localFolderPath)) {
                std::set<std::string, ILess> seen(usedSet);
                for (const VariableEntry& v : dict->variables)
                    if (!v.name.empty() && v.name.find(' ') == std::string::npos && seen.insert(v.name).second)
                        others.push_back(v.name);
                std::sort(others.begin(), others.end(),
                          [](const std::string& a, const std::string& b) { return ILess()(a, b); });
            }
        } catch (...) {}
    }
    if (used.empty() && others.empty()) return;
    std::vector<std::string> items = used;
    if (!used.empty() && !others.empty()) items.push_back(kSeparator);
    items.insert(items.end(), others.begin(), others.end());
    g_anchorPos = sciS(sci, SCI_GETCURRENTPOS);
    show(sci, kind, 0, items);
}

static void groovyDot(NppHandle sci, const std::string& path, const std::string& before) {
    auto chain = GroovyTypeInference::parseChain(before);
    if (chain.empty()) return;

    if (chain.size() == 1 && chain[0].name == "rtps" && !chain[0].call) {
        std::string text = fullText(sci);
        std::vector<std::string> used;
        std::regex hdr(R"(/\*\s*RTPS:([^*]*)\*/)");
        for (std::sregex_iterator it(text.begin(), text.end(), hdr), end; it != end; ++it) {
            std::string inner = (*it)[1].str();
            std::regex braces(R"(\{(\w+)\})");
            for (std::sregex_iterator jt(inner.begin(), inner.end(), braces), jend; jt != jend; ++jt)
                used.push_back((*jt)[1].str());
        }
        std::regex uses(R"(\brtps\.(\w+))");
        for (std::sregex_iterator it(text.begin(), text.end(), uses), end; it != end; ++it)
            used.push_back((*it)[1].str());
        showVariablesList(sci, path, used, ListKind::GroovyRtps);
        return;
    }

    const GroovyApi& api = GroovyApi::instance();
    std::string typeName = GroovyTypeInference::resolveChain(chain, before, api, 0);
    const GroovyApi::TypeInfo* type = api.find(typeName);

    std::vector<std::string> first;
    if (type) {
        bool staticAccess = chain.size() == 1 && !chain[0].call &&
                            api.find(chain[0].name) == type &&
                            !GroovyTypeInference::isLocalName(chain[0].name, before);
        auto methods = api.allMethods(type);
        std::set<std::string> seen;
        if (staticAccess) {
            for (const std::string& c : type->constants)
                if (seen.insert(c).second) first.push_back(c);
            for (const auto* m : methods)
                if (m->isStatic && seen.insert(m->name).second) first.push_back(m->name);
        } else {
            for (const auto* m : methods) {
                if (m->isStatic) continue;
                std::string p = GroovyApi::propertyOf(*m);
                if (!p.empty() && seen.insert(p).second) first.push_back(p);
            }
            for (const auto* m : methods)
                if (!m->isStatic && seen.insert(m->name).second) first.push_back(m->name);
        }
        std::sort(first.begin(), first.end(),
                  [](const std::string& a, const std::string& b) { return ILess()(a, b); });
    }
    std::set<std::string> inFirst(first.begin(), first.end());
    std::vector<std::string> rest;
    for (const std::string& n : api.allMethodNames())
        if (!inFirst.count(n)) rest.push_back(n);
    std::sort(rest.begin(), rest.end(),
              [](const std::string& a, const std::string& b) { return ILess()(a, b); });

    g_groovyType = type ? type->name : "";
    std::vector<std::string> items = first;
    if (!first.empty()) items.push_back(kSeparator);
    items.insert(items.end(), rest.begin(), rest.end());
    g_anchorPos = sciS(sci, SCI_GETCURRENTPOS);
    show(sci, ListKind::GroovyMembers, 0, items);
}

// ---------------------------------------------------------------- IPM .autopredict.ini

static void ipmCompletion(NppHandle sci, const std::string& path) {
    if (!PluginSettings::current().autoCompleteCalcScript) return;
    if (g_kind == ListKind::Members && sciS(sci, SCI_AUTOCACTIVE) != 0)
        sciS(sci, SCI_AUTOCCANCEL);

    intptr_t pos = sciS(sci, SCI_GETCURRENTPOS);
    std::string before = sciRange(sci, std::max<intptr_t>(0, pos - 40000), pos);
    std::string line = lastLine(before);
    std::string t = trimStart(line);
    size_t eq = line.find('=');
    if (startsWith(t, ";") || startsWith(t, "[") || eq == std::string::npos) return;
    std::string key = trim(line.substr(0, eq));
    std::string value = line.substr(eq + 1);
    int depth = 0;
    long comma = -1;
    bool quoted = false;
    for (size_t i = 0; i < value.size(); i++) {
        char c = value[i];
        if (c == '"') quoted = !quoted;
        else if (!quoted && (c == '(' || c == '[')) depth++;
        else if (!quoted && (c == ')' || c == ']')) depth = std::max(0, depth - 1);
        else if (!quoted && depth == 0 && c == ',') comma = (long)i;
    }
    std::string prefix = trimStart(value.substr((size_t)(comma + 1)));
    if (quoted || depth > 0 || prefix.empty() || prefix.size() > 80 ||
        prefix.find_first_of("\"(){}[]&@") != std::string::npos) return;

    std::string head = before.substr(0, before.size() - line.size());
    std::string section;
    std::regex rx(R"((^|\n)[ \t]*\[([^\]\r\n]*)\])");
    for (std::sregex_iterator it(head.begin(), head.end(), rx), end; it != end; ++it)
        section = trim((*it)[2].str());
    g_memberOpen.clear();
    g_memberClose.clear();

    if (ieq(key, "Calendar")) {
        auto cfg = connectionFor(path);
        if (!cfg) return;
        std::vector<std::string> names;
        try {
            for (const IpmCalendar& c : IpmContext::forConnection(*cfg).calendars)
                if (istartsWith(c.name, prefix)) names.push_back(c.name);
        } catch (...) { return; }
        if (names.empty()) return;
        g_memberPicks.clear();
        for (const std::string& n : names) g_memberPicks[n] = n;
        intptr_t p2 = sciS(sci, SCI_GETCURRENTPOS);
        show(sci, ListKind::Members, 0, names, '\n');
        g_memberStart = p2 - (intptr_t)prefix.size();
        g_anchorPos = g_memberStart;
        return;
    }
    std::string dim;
    if (!AutoPredictIni::isMemberLine(section, key, dim)) return;
    g_dimension = dim;
    g_haveDimension = !dim.empty();
    showMembers(sci, path, prefix, false);
}

// ---------------------------------------------------------------- selection → insertion + fixups

// SCN_AUTOCCOMPLETED never arrives on this host; everything happens here.
static void onSelection(NppHandle sci, SCNotification* scn) {
    if (g_kind == ListKind::None) return;
    ListKind kind = g_kind;
    std::string picked = scn->text ? scn->text : "";
    std::string groovyType = g_groovyType;
    intptr_t wordStart = (intptr_t)scn->position;      // where the completed word begins

    sciS(sci, SCI_AUTOCCANCEL);                        // Scintilla now inserts NOTHING
    closeList(sci);
    if (picked.empty() || picked == kSeparator) return;

    intptr_t pos = sciS(sci, SCI_GETCURRENTPOS);

    switch (kind) {
        case ListKind::CalcFunctions:
        case ListKind::CalcSetOptions:
        case ListKind::CalcVariables:
        case ListKind::GroovyMembers:
        case ListKind::GroovyRtps: {
            // The default insertion, done by hand: replace [wordStart, caret).
            if (wordStart < 0 || wordStart > pos) wordStart = pos;
            sciS(sci, SCI_BEGINUNDOACTION);
            sciReplace(sci, wordStart, pos, picked);
            intptr_t end = wordStart + (intptr_t)picked.size();
            sciS(sci, SCI_GOTOPOS, (uintptr_t)end);
            if (kind == ListKind::CalcVariables) {
                if ((char)sciS(sci, SCI_GETCHARAT, (uintptr_t)end) != '}') {
                    sciReplace(sci, end, end, "}");
                    sciS(sci, SCI_GOTOPOS, (uintptr_t)end + 1);
                } else {
                    sciS(sci, SCI_GOTOPOS, (uintptr_t)end + 1);
                }
            }
            sciS(sci, SCI_ENDUNDOACTION);

            if (kind == ListKind::CalcFunctions) {
                CalcScriptCatalog catalog = CalcScriptCatalog::load();
                for (const CalcFunction& f : catalog.functions)
                    if (ieq(f.name, picked) && !trim(f.syntax).empty()) {
                        showTip(sci, wordStart, f.syntax, -1, -1);
                        break;
                    }
            } else if (kind == ListKind::GroovyMembers) {
                const GroovyApi& api = GroovyApi::instance();
                const GroovyApi::TypeInfo* t = api.find(groovyType);
                std::vector<std::string> sigs;
                auto add = [&sigs](const std::string& s) {
                    if (sigs.size() < 8 && std::find(sigs.begin(), sigs.end(), s) == sigs.end())
                        sigs.push_back(s);
                };
                if (t) {
                    for (const auto* m : api.allMethods(t))
                        if (m->name == picked || GroovyApi::propertyOf(*m) == picked) add(m->toString());
                } else {
                    for (const auto& [tn, ti] : api.types)
                        for (const auto& m : ti.methods)
                            if (m.name == picked || GroovyApi::propertyOf(m) == picked) add(m.toString());
                }
                if (sigs.empty())
                    for (const auto& [tn, ti] : api.types)
                        for (const auto& m : ti.methods)
                            if (m.name == picked) add(ti.name + ": " + m.toString());
                if (sigs.empty() && t && t->hasConstant(picked)) sigs.push_back(t->name + "." + picked);
                if (!sigs.empty()) showTip(sci, wordStart, join(sigs, "\n"), -1, -1);
            }
            break;
        }
        case ListKind::Members: {
            auto it = g_memberPicks.find(picked);
            if (it == g_memberPicks.end() || g_memberStart < 0 || g_memberStart > pos) break;
            std::string member = g_memberOpen + it->second;
            sciS(sci, SCI_BEGINUNDOACTION);
            sciReplace(sci, g_memberStart, pos, member);
            intptr_t end = g_memberStart + (intptr_t)member.size();
            intptr_t docEnd = sciS(sci, SCI_GETLENGTH);
            intptr_t closeLen = (intptr_t)g_memberClose.size();
            if (closeLen == 0 ||
                sciRange(sci, end, std::min(end + closeLen, docEnd)) != g_memberClose) {
                if (closeLen > 0) sciReplace(sci, end, end, g_memberClose);
            }
            sciS(sci, SCI_ENDUNDOACTION);
            sciS(sci, SCI_GOTOPOS, (uintptr_t)(end + closeLen));
            break;
        }
        case ListKind::FixTemplate: {
            if (g_fixDimensions.empty() || g_anchorPos < 0 || g_anchorPos > pos) break;
            bool hasClose = (char)sciS(sci, SCI_GETCHARAT, (uintptr_t)pos) == ')';
            size_t caretChars = 0;
            std::string text = fixTemplate(g_fixDimensions, g_fixIndent, !hasClose, caretChars);
            sciS(sci, SCI_BEGINUNDOACTION);
            sciReplace(sci, g_anchorPos, pos, text);
            sciS(sci, SCI_ENDUNDOACTION);
            sciS(sci, SCI_GOTOPOS, (uintptr_t)(g_anchorPos + (intptr_t)caretChars));
            break;
        }
        default:
            break;
    }
}

// ---------------------------------------------------------------- char-added

static void onChar(NppHandle sci, int ch) {
    bool trigger = ch == '@' || ch == ' ' || ch == '{' || ch == '.' || ch == '(' || ch == ',' || ch == ')';
    bool memberChar = ch >= 0x20 && ch < 0x10000 && ch != '"';
    if (!trigger && !memberChar) return;
    std::string path;
    Script script = currentScript(path);
    if (script == Script::None) {
        std::string job;
        if (memberChar && IpmFiles::kindOf(path, &job) == IpmFiles::Kind::AutoPredict)
            ipmCompletion(sci, path);
        return;
    }
    if (script == Script::CalcScript && !PluginSettings::current().autoCompleteCalcScript) return;
    if (script == Script::Groovy && !PluginSettings::current().autoCompleteGroovy) return;

    // An open member list is rebuilt for the longer prefix (aliases can't be
    // narrowed by Scintilla); same as Windows.
    if (memberChar && g_kind == ListKind::Members && sciS(sci, SCI_AUTOCACTIVE) != 0)
        sciS(sci, SCI_AUTOCCANCEL);

    intptr_t pos = sciS(sci, SCI_GETCURRENTPOS);
    std::string before = sciRange(sci, std::max<intptr_t>(0, pos - 40000), pos);

    g_dimension.clear();
    g_haveDimension = false;
    if (isRuleIni(path)) {
        std::string value, dim;
        bool haveDim = false;
        if (!ruleIniValue(before, value, haveDim, dim)) return;
        g_dimension = dim;
        g_haveDimension = haveDim;
        before = value;
        if (memberChar && bareMemberCompletion(sci, path, value)) return;
    }

    if (memberChar && memberCompletion(sci, path, before, script)) return;

    // Host-clobber workaround: a word character while one of our non-member
    // lists is up re-shows the same list for the longer prefix (the host's own
    // word completion replaces the list right after this notification).
    bool wordChar = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                    (ch >= '0' && ch <= '9') || ch == '_';
    if (wordChar && g_kind != ListKind::None && g_kind != ListKind::Members &&
        g_kind != ListKind::FixTemplate && g_anchorPos >= 0 && g_anchorPos < pos) {
        ListKind kind = g_kind;
        intptr_t anchor = g_anchorPos;
        std::string prefix = sciRange(sci, anchor, pos);
        if (!prefix.empty() && prefix.size() <= 80) {
            switch (kind) {
                case ListKind::CalcFunctions: {
                    CalcScriptCatalog catalog = CalcScriptCatalog::load();
                    std::set<std::string> names;
                    for (const CalcFunction& f : catalog.functions) names.insert(upper(f.name));
                    show(sci, kind, (int)prefix.size(),
                         std::vector<std::string>(names.begin(), names.end()));
                    g_anchorPos = anchor;
                    return;
                }
                case ListKind::CalcSetOptions: {
                    CalcScriptCatalog catalog = CalcScriptCatalog::load();
                    std::set<std::string> opts;
                    for (const std::string& o : catalog.setOptions) opts.insert(upper(o));
                    show(sci, kind, (int)prefix.size(),
                         std::vector<std::string>(opts.begin(), opts.end()));
                    g_anchorPos = anchor;
                    return;
                }
                default:
                    // variables / Groovy members: items need not start with the
                    // prefix (aliases, properties); just keep the anchor and let
                    // the re-shown list filter by lenEntered.
                    g_showSeq++;   // drop any stale deferred show
                    g_kind = kind;
                    break;
            }
        }
    }

    if (!trigger) return;
    if (inCommentOrString(before.substr(0, before.size() - 1), script)) return;

    if (ch == '(' && script == Script::CalcScript && !isRuleIni(path) &&
        fixTemplateOffer(sci, path, before, pos))
        return;
    if (ch == '(' || ch == ',' || ch == ')') {
        parameterHint(sci, script, before, pos);
        return;
    }

    if (script == Script::CalcScript) {
        if (ch == '@') {
            CalcScriptCatalog catalog = CalcScriptCatalog::load();
            std::set<std::string> names;
            for (const CalcFunction& f : catalog.functions) names.insert(upper(f.name));
            g_anchorPos = pos - 1;   // the '@'
            show(sci, ListKind::CalcFunctions, 1,
                 std::vector<std::string>(names.begin(), names.end()));
        } else if (ch == ' ' &&
                   std::regex_search(before, std::regex(R"((^|[;\s])SET $)", std::regex::icase))) {
            CalcScriptCatalog catalog = CalcScriptCatalog::load();
            std::set<std::string> opts;
            for (const std::string& o : catalog.setOptions) opts.insert(upper(o));
            g_anchorPos = pos;
            show(sci, ListKind::CalcSetOptions, 0,
                 std::vector<std::string>(opts.begin(), opts.end()));
        } else if (ch == '{') {
            std::string text = fullText(sci);
            std::vector<std::string> used;
            std::regex rx(R"(\{\s*(\w+)\s*\})");
            for (std::sregex_iterator it(text.begin(), text.end(), rx), end; it != end; ++it)
                used.push_back((*it)[1].str());
            showVariablesList(sci, path, used, ListKind::CalcVariables);
        }
    } else if (ch == '.') {
        groovyDot(sci, path, before.substr(0, before.size() - 1));
    }
}

// ---------------------------------------------------------------- entry point

void autoCompleteOnNotification(SCNotification* scn) {
    if (!scn) return;
    NppHandle from = (NppHandle)(uintptr_t)scn->nmhdr.hwndFrom;
    if (from != g_npp._scintillaMainHandle && from != g_npp._scintillaSecondHandle) return;
    NppHandle sci = from;
    @try {
        switch (scn->nmhdr.code) {
            case SCN_CHARADDED:      onChar(sci, (int)scn->ch); break;
            case SCN_AUTOCSELECTION: onSelection(sci, scn); break;
            case SCN_AUTOCCANCELLED: closeList(sci); break;
            default: break;
        }
    } @catch (NSException*) {
        // never let an exception escape into the host
    }
}

} // namespace csp
