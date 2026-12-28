// Port of Config/CalcScriptLanguage.cs. The keyword grouping, folding layout,
// delimiter table and both palettes are carried over 1:1; only the XML writer
// is this file's own (the host reads UDLs structurally).
#include "CalcScriptLanguage.h"
#include "ConfigStore.h"
#include "CseXml.h"

#include <algorithm>

namespace cse {
namespace CalcScriptLanguage {

using xml::Node;
using xml::NodePtr;

namespace {

const char* LightFile = "Calc Script - Essbase.udl.xml";
const char* DarkFile  = "Calc Script - Essbase_DM.udl.xml";

struct Palette {
    const char *comment, *number, *function, *setOption, *command, *logical, *argument,
               *constant, *subVar, *tmpl, *op, *block, *member, *prompt;
};
const Palette LightP = {
    "3A8A3A", "6B3A94", "C9802E", "C0403F",
    "3550C0", "3268C2", "B04AA6",
    "84365F", "9C7A2E", "92573B", "B04AA6", "3550C0", "5E4F96", "2A6E6E",
};
const Palette DarkP = {
    "7D9C6C", "B9A8DC", "E0B076", "E08A86",
    "7AA2CC", "78B8DA", "D691BF",
    "C48EAB", "D6BD8E", "CBB892", "D691BF", "86B2DE", "E2DCF0", "7FC2C2",
};

std::vector<std::string> group(ISet& used, std::vector<std::string> words) {
    std::vector<std::string> out;
    for (std::string w : words) {
        w = upper(trim(w));
        if (w.empty()) continue;
        if (!used.insert(w).second) continue;
        out.push_back(w);
    }
    // Longest first, then ordinal: "ELSE" before "ELSEIF" misparses an ELSEIF.
    std::stable_sort(out.begin(), out.end(), [](const std::string& a, const std::string& b) {
        if (a.size() != b.size()) return a.size() > b.size();
        return a < b;
    });
    return out;
}

NodePtr kw(const std::string& name, const std::string& value) {
    NodePtr e = Node::makeElement("Keywords");
    e->setAttr("name", name);
    e->setValue(value);
    return e;
}

NodePtr st(const std::string& name, const char* fg, int fontStyle, bool darkMode) {
    NodePtr e = Node::makeElement("WordsStyle");
    e->setAttr("name", name);
    e->setAttr("fgColor", fg ? fg : (darkMode ? "DCDCCC" : "000000"));
    e->setAttr("bgColor", darkMode ? "3F3F3F" : "FFFFFF");
    e->setAttr("colorStyle", fg ? "1" : "0");
    e->setAttr("fontName", "");
    e->setAttr("fontStyle", std::to_string(fontStyle));
    e->setAttr("nesting", "0");
    return e;
}

// An indented writer close to XDocument.ToString(): enough for the host's UDL reader.
void writeIndented(const NodePtr& el, std::string& out, int depth) {
    out.append((size_t)depth * 2, ' ');
    out += "<" + el->name;
    for (const xml::Attr& a : el->attrs)
        out += " " + a.name + "=\"" + xml::escapeAttr(a.value) + "\"";
    auto children = el->elements();
    std::string text = el->value();
    if (children.empty() && text.empty()) {
        out += " />\n";
        return;
    }
    if (children.empty()) {
        out += ">" + xml::escapeText(text) + "</" + el->name + ">\n";
        return;
    }
    out += ">\n";
    for (const NodePtr& c : children) writeIndented(c, out, depth + 1);
    out.append((size_t)depth * 2, ' ');
    out += "</" + el->name + ">\n";
}

std::string build(const CalcScriptCatalog& c, bool darkMode) {
    ISet used;
    std::vector<const CalcBlock*> withMiddle, plain;
    for (const CalcBlock& b : c.blocks)
        (b.middle.empty() ? plain : withMiddle).push_back(&b);
    auto names = [](const std::vector<const CalcBlock*>& blocks, bool open) {
        std::vector<std::string> out;
        for (const CalcBlock* b : blocks) out.push_back(open ? b->open : b->close);
        return out;
    };
    std::vector<std::string> middles;
    for (const CalcBlock* b : withMiddle)
        for (const std::string& m : b->middle) middles.push_back(m);

    std::vector<std::string> fold1Open   = group(used, names(withMiddle, true));
    std::vector<std::string> fold1Middle = group(used, middles);
    std::vector<std::string> fold1Close  = group(used, names(withMiddle, false));
    std::vector<std::string> fold2Open   = group(used, names(plain, true));
    std::vector<std::string> fold2Close  = group(used, names(plain, false));

    std::vector<std::string> logical = group(used, {"AND", "OR", "NOT"});
    std::vector<std::string> constantsSeed{"#MISSING", "#MI", "TRUE", "FALSE"};
    constantsSeed.insert(constantsSeed.end(), c.constants.begin(), c.constants.end());
    std::vector<std::string> constants = group(used, constantsSeed);
    std::vector<std::string> arguments = group(used, {
        "SKIPNONE", "SKIPMISSING", "SKIPZERO", "SKIPBOTH",
        "CELL", "BLOCK", "TOPDOWN", "BOTTOMUP",
        "GEN", "LEV",
    });
    std::vector<std::string> functionNames;
    for (const CalcFunction& f : c.functions) functionNames.push_back(f.name);
    std::vector<std::string> functions = group(used, functionNames);
    std::vector<std::string> commandWords;
    for (const std::string& cmd : c.commands)
        for (const std::string& w : split(cmd, ' '))
            if (!w.empty()) commandWords.push_back(w);
    commandWords.push_back("SET");
    commandWords.push_back("TO");
    std::vector<std::string> commands = group(used, commandWords);
    std::vector<std::string> setSeed = c.setOptions;
    for (const char* extra : {
             "ON", "OFF", "HIGH", "LOW", "DEFAULT", "LEVEL0", "INPUT",
             "DATAEXPORTLEVEL", "DATAEXPORTDYNAMICCALC", "DATAEXPORTNONEXISTINGBLOCKS",
             "DATAEXPORTDECIMAL", "DATAEXPORTPRECISION", "DATAEXPORTCOLFORMAT",
             "DATAEXPORTCOLHEADER", "DATAEXPORTDIMHEADER", "DATAEXPORTRELATIONALFILE",
             "DATAEXPORTOVERWRITEFILE", "DATAEXPORTDRYRUN"})
        setSeed.push_back(extra);
    std::vector<std::string> setOptions = group(used, setSeed);
    std::vector<std::string> tmpl = group(used, {"TEMPLATE", "NAME", "APPLICATION", "PLANTYPE", "DTPS"});

    const Palette& p = darkMode ? DarkP : LightP;

    NodePtr lang = Node::makeElement("UserLang");
    lang->setAttr("name", darkMode ? DarkName : Name);
    lang->setAttr("ext", Extension);
    if (darkMode) lang->setAttr("darkModeTheme", "yes");
    lang->setAttr("udlVersion", "2.1");

    NodePtr settings = Node::makeElement("Settings");
    NodePtr global = Node::makeElement("Global");
    global->setAttr("caseIgnored", "yes");
    global->setAttr("allowFoldOfComments", "no");
    global->setAttr("foldCompact", "no");
    global->setAttr("forcePureLC", "0");
    global->setAttr("decimalSeparator", "0");
    settings->add(global);
    NodePtr prefix = Node::makeElement("Prefix");
    for (int i = 1; i <= 8; i++)
        prefix->setAttr("Keywords" + std::to_string(i), i == 7 ? "yes" : "no");
    settings->add(prefix);
    lang->add(settings);

    auto joinWords = [](const std::vector<std::string>& words) { return join(words, " "); };
    NodePtr lists = Node::makeElement("KeywordLists");
    lists->add(kw("Comments", ""));
    lists->add(kw("Numbers, prefix1", ""));
    lists->add(kw("Numbers, prefix2", ""));
    lists->add(kw("Numbers, extras1", ""));
    lists->add(kw("Numbers, extras2", ""));
    lists->add(kw("Numbers, suffix1", ""));
    lists->add(kw("Numbers, suffix2", ""));
    lists->add(kw("Numbers, range", ""));
    lists->add(kw("Operators1", "( ) [ ] , ; : -> + - * / % = < > !"));
    lists->add(kw("Operators2", ""));
    lists->add(kw("Folders in code1, open", joinWords(fold1Open)));
    lists->add(kw("Folders in code1, middle", joinWords(fold1Middle)));
    lists->add(kw("Folders in code1, close", joinWords(fold1Close)));
    lists->add(kw("Folders in code2, open", joinWords(fold2Open)));
    lists->add(kw("Folders in code2, middle", ""));
    lists->add(kw("Folders in code2, close", joinWords(fold2Close)));
    lists->add(kw("Folders in comment, open", ""));
    lists->add(kw("Folders in comment, middle", ""));
    lists->add(kw("Folders in comment, close", ""));
    lists->add(kw("Keywords1", joinWords(functions)));
    lists->add(kw("Keywords2", joinWords(setOptions)));
    lists->add(kw("Keywords3", joinWords(commands)));
    lists->add(kw("Keywords4", joinWords(logical)));
    lists->add(kw("Keywords5", joinWords(arguments)));
    lists->add(kw("Keywords6", joinWords(constants)));
    lists->add(kw("Keywords7", "&"));
    lists->add(kw("Keywords8", joinWords(tmpl)));
    lists->add(kw("Delimiters",
                  "00\" 01 02((EOL \")) 03{ 04 05((EOL })) 06/* 07 08*/ "
                  "09 10 11 12 13 14 15 16 17 18 19 20 21 22 23"));
    lang->add(lists);

    NodePtr styles = Node::makeElement("Styles");
    {
        NodePtr d = Node::makeElement("WordsStyle");
        d->setAttr("name", "DEFAULT");
        d->setAttr("fgColor", darkMode ? "DCDCCC" : "000000");
        d->setAttr("bgColor", darkMode ? "3F3F3F" : "FFFFFF");
        d->setAttr("colorStyle", "0");
        d->setAttr("fontName", "");
        d->setAttr("fontStyle", "0");
        d->setAttr("nesting", "0");
        styles->add(d);
    }
    styles->add(st("COMMENTS", p.comment, 0, darkMode));
    styles->add(st("LINE COMMENTS", p.comment, 0, darkMode));
    styles->add(st("NUMBERS", p.number, 0, darkMode));
    styles->add(st("KEYWORDS1", p.function, 0, darkMode));
    styles->add(st("KEYWORDS2", p.setOption, 0, darkMode));
    styles->add(st("KEYWORDS3", p.command, 0, darkMode));
    styles->add(st("KEYWORDS4", p.logical, 1, darkMode));
    styles->add(st("KEYWORDS5", p.argument, 0, darkMode));
    styles->add(st("KEYWORDS6", p.constant, 1, darkMode));
    styles->add(st("KEYWORDS7", p.subVar, 0, darkMode));
    styles->add(st("KEYWORDS8", p.tmpl, 2, darkMode));
    styles->add(st("OPERATORS", p.op, 1, darkMode));
    styles->add(st("FOLDER IN CODE1", p.block, 1, darkMode));
    styles->add(st("FOLDER IN CODE2", p.block, 1, darkMode));
    styles->add(st("FOLDER IN COMMENT", p.comment, 0, darkMode));
    styles->add(st("DELIMITERS1", p.member, 0, darkMode));
    styles->add(st("DELIMITERS2", p.prompt, 1, darkMode));
    styles->add(st("DELIMITERS3", p.comment, 0, darkMode));
    styles->add(st("DELIMITERS4", nullptr, 0, darkMode));
    styles->add(st("DELIMITERS5", nullptr, 0, darkMode));
    styles->add(st("DELIMITERS6", nullptr, 0, darkMode));
    styles->add(st("DELIMITERS7", nullptr, 0, darkMode));
    styles->add(st("DELIMITERS8", nullptr, 0, darkMode));
    lang->add(styles);

    std::string out = "<!-- " + std::string(Name) + (darkMode ? " (dark mode)" : "") +
                      " — generated by CalcStudio for Oracle EPM from calcscript_catalog.json. "
                      "Delete this file and restart Nextpad++ to regenerate it. -->\n";
    out += "<NotepadPlus>\n";
    writeIndented(lang, out, 1);
    out += "</NotepadPlus>\n";
    return out;
}

std::string hashOf(const std::string& content) {
    return sha256Base64(replaceAll(content, "\r\n", "\n"));
}

bool isOursAndOutdated(const std::string& path, const UiState& ui) {
    std::string content = readFileOr(path, "");
    auto it = ui.languageFiles.find(lower(path));
    if (it != ui.languageFiles.end())
        return it->second.version < StyleVersion && it->second.hash == hashOf(content);
    return content.find("generated by NppEPMPlugin") != std::string::npos ||
           content.find("generated by CalcStudio") != std::string::npos;
}

void writeOurs(const std::string& path, const std::string& content, UiState& ui) {
    writeFile(path, content);
    UiState::GeneratedFile rec;
    rec.hash = hashOf(content);
    rec.version = StyleVersion;
    ui.languageFiles[lower(path)] = rec;
}

std::vector<std::string> otherLanguagesFor(const std::string& nppSettingsDir, const std::string& ext) {
    std::vector<std::string> names;
    std::vector<std::string> files{pathJoin(nppSettingsDir, "userDefineLang.xml")};
    std::string dir = pathJoin(nppSettingsDir, "userDefineLangs");
    if (dirExists(dir))
        for (const std::string& f : listFiles(dir))
            if (iendsWith(f, ".xml")) files.push_back(f);

    ISet seen;
    for (const std::string& f : files) {
        auto text = readFile(f);
        if (!text) continue;
        xml::Document doc = xml::Document::parse(*text);
        if (!doc.root) continue;
        std::vector<NodePtr> langs = doc.root->descendants("UserLang");
        if (doc.root->name == "UserLang") langs.insert(langs.begin(), doc.root);
        for (const NodePtr& ul : langs) {
            std::string name = ul->attrOr("name");
            if (name == Name || name == DarkName) continue;
            for (const std::string& e : split(ul->attrOr("ext"), ' '))
                if (ieq(trim(e), ext) && seen.insert(name).second)
                    names.push_back(name);
        }
    }
    return names;
}

} // namespace

Files files(const std::string& nppSettingsDir) {
    Files f;
    std::string dir = pathJoin(nppSettingsDir, "userDefineLangs");
    f.light = pathJoin(dir, LightFile);
    f.dark = pathJoin(dir, DarkFile);
    f.lightExists = fileExists(f.light);
    f.darkExists = fileExists(f.dark);
    return f;
}

InstallResult ensureInstalled(const std::string& nppSettingsDir, const Progress& log) {
    InstallResult result;
    if (trim(nppSettingsDir).empty()) return result;

    Files f = files(nppSettingsDir);
    UiState ui = UiState::load();
    bool lightOld = f.lightExists && isOursAndOutdated(f.light, ui);
    bool darkOld = f.darkExists && isOursAndOutdated(f.dark, ui);
    if (f.lightExists && f.darkExists && !lightOld && !darkOld) return result;

    CalcScriptCatalog catalog = CalcScriptCatalog::load();
    createDirs(dirName(f.light));
    struct Target { std::string path; bool darkMode; bool outdated; bool exists; };
    for (const Target& t : {Target{f.light, false, lightOld, f.lightExists},
                            Target{f.dark, true, darkOld, f.darkExists}}) {
        if (t.exists && !t.outdated) continue;
        std::string content = build(catalog, t.darkMode);
        if (t.exists && readFileOr(t.path, "") == content) {
            // The file already holds exactly what this version generates —
            // only the ledger entry was missing (fresh config dir, migrated
            // machine, or a pre-seeded probe slot). Adopt it silently: no
            // rewrite, no "updated — restart" notice.
            UiState::GeneratedFile rec;
            rec.hash = hashOf(content);
            rec.version = StyleVersion;
            ui.languageFiles[lower(t.path)] = rec;
            continue;
        }
        writeOurs(t.path, content, ui);
        report(log, std::string(t.outdated ? "Updated" : "Installed") + " user language '" +
                    (t.darkMode ? DarkName : Name) + "': " + t.path);
        if (t.outdated) result.updated = true;
        else result.installed = true;
    }
    ui.save();

    if (result.installed)
        result.otherLanguagesForCsc = otherLanguagesFor(nppSettingsDir, Extension);
    return result;
}

std::vector<std::string> otherLanguagesForCsc(const std::string& nppSettingsDir) {
    if (trim(nppSettingsDir).empty()) return {};
    return otherLanguagesFor(nppSettingsDir, Extension);
}

void reinstall(const std::string& nppSettingsDir, const Progress& log) {
    Files f = files(nppSettingsDir);
    CalcScriptCatalog catalog = CalcScriptCatalog::load();
    createDirs(dirName(f.light));
    UiState ui = UiState::load();
    writeOurs(f.light, build(catalog, false), ui);
    writeOurs(f.dark, build(catalog, true), ui);
    ui.save();
    report(log, std::string("Reinstalled user language '") + Name + "' (light + dark) in " + dirName(f.light));
}

void removeFiles(const std::string& nppSettingsDir, const Progress& log) {
    Files f = files(nppSettingsDir);
    deleteFile(f.light);
    deleteFile(f.dark);
    report(log, std::string("Removed user language '") + Name + "' from " + dirName(f.light));
}

} // namespace CalcScriptLanguage
} // namespace cse
