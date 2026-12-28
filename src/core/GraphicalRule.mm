// Port of Epm/GraphicalRule.cs. Section order follows the C# file.
#include "GraphicalRule.h"
#include "PathConstants.h"

#include <algorithm>

namespace cse {
namespace GraphicalRule {

using xml::Node;
using xml::NodePtr;
using xml::Document;
using json::JValue;
using json::JPtr;

static const char* FormulaExt = ".formula.csc";

// ---------------------------------------------------------------- helpers (bottom of the C# file)

// Case-SENSITIVE property lookup, as the C# Prop does.
static NodePtr propElement(const NodePtr& e, const std::string& name) {
    if (!e) return nullptr;
    for (const NodePtr& p : e->elements("property"))
        if (p->attrOr("name") == name) return p;
    return nullptr;
}
static std::string prop(const NodePtr& e, const std::string& name) {
    NodePtr p = propElement(e, name);
    return p ? p->value() : "";
}
static void addProp(const NodePtr& e, const std::string& name, const std::string& value) {
    if (value.empty()) return;
    NodePtr p = Node::makeElement("property");
    p->setAttr("name", name);
    p->setValue(lfOnly(value));
    e->add(p);
}
static void setProp(const NodePtr& e, const std::string& name, const std::string& value) {
    NodePtr p = propElement(e, name);
    if (value.empty()) {
        if (p) p->remove();
        return;
    }
    if (!p) {
        p = Node::makeElement("property");
        p->setAttr("name", name);
        auto props = e->elements("property");
        if (!props.empty()) props.back()->addAfterSelf(p);
        else e->addFirst(p);
    }
    if (trim(p->value()) != trim(value)) p->setValue(lfOnly(value));
}

static std::string userInput(const NodePtr& holder) {
    if (!holder) return "";
    NodePtr expr = holder->element("expression");
    NodePtr ui = expr ? expr->element("user_inp") : nullptr;
    return ui ? ui->value() : "";
}
static bool hasUserInput(const NodePtr& holder) {
    if (!holder) return false;
    NodePtr expr = holder->element("expression");
    return expr && expr->element("user_inp") != nullptr;
}

// The dimension holder: a loop's <source><slice>, or <globalrange> / template_slice_prompt itself.
static NodePtr dimensionsOf(const NodePtr& holder) {
    if (!holder) return nullptr;
    if (NodePtr slice = holder->element("slice")) return slice;
    if (holder->name == "globalrange" || holder->name == "template_slice_prompt") return holder;
    return nullptr;
}
using KvList = std::vector<std::pair<std::string, std::string>>;
static KvList sliceOf(const NodePtr& holder) {
    KvList out;
    NodePtr dims = dimensionsOf(holder);
    if (!dims) return out;
    for (const NodePtr& d : dims->elements("dimension"))
        out.emplace_back(d->attrOr("name"), trim(userInput(d)));
    return out;
}

static std::string oneLine(const std::string& s) { return replaceAll(lfOnly(s), "\n", " "); }
static bool sameText(const std::string& a, const std::string& b) {
    return trimEnd(lfOnly(a)) == trimEnd(lfOnly(b));
}

static std::string safeName(const std::string& s) {
    static const char* invalid = "\"<>:/\\|?*";
    std::string r;
    for (unsigned char c : s)
        r += (c < 0x20 || strchr(invalid, (char)c)) ? '_' : (char)c;
    r = trimEnd(trim(r), ".");
    if (r.empty()) return "Step";
    if (r.size() > 80) r = trimEnd(r.substr(0, 80), " ");
    return r;
}

// "A built condition as text" — Condition().
static std::string renderCondition(const NodePtr& e);
static std::string conditionText(const NodePtr& holder) {
    if (!holder) return "…";
    NodePtr expr = holder->element("expression");
    std::string text = renderCondition(expr ? expr : holder);
    return text.empty() ? "…" : text;
}
static std::string renderCondition(const NodePtr& e) {
    if (!e) return "";
    if (e->name == "user_inp") return trim(oneLine(e->value()));
    if (e->name == "biop") {
        std::vector<std::pair<int, NodePtr>> ordered;
        for (const NodePtr& x : e->elements("expression")) {
            int seq = 0;
            tryParseInt(x->attrOr("seq", "0"), seq);
            ordered.emplace_back(seq, x);
        }
        std::stable_sort(ordered.begin(), ordered.end(),
                         [](const auto& a, const auto& b) { return a.first < b.first; });
        static const std::pair<const char*, const char*> ops[] = {
            {"eq", "="}, {"ne", "<>"}, {"gt", ">"}, {"lt", "<"},
            {"ge", ">="}, {"le", "<="}, {"and", "AND"}, {"or", "OR"},
        };
        std::string type = e->attrOr("type");
        std::string op = type;
        for (const auto& kv : ops)
            if (type == kv.first) { op = kv.second; break; }
        bool nested = false;
        for (const NodePtr& x : e->elements("expression"))
            if (x->element("biop")) { nested = true; break; }
        std::string out;
        for (size_t k = 0; k < ordered.size(); k++) {
            std::string part = renderCondition(ordered[k].second);
            if (nested && part.find(' ') != std::string::npos) part = "(" + part + ")";
            if (k) out += " " + op + " ";
            out += part;
        }
        return out;
    }
    auto kids = e->elements();
    if (!kids.empty()) return renderCondition(kids[0]);
    return trim(oneLine(e->value()));
}

static std::string typedTest(const NodePtr& test) {
    if (!test) return "";
    NodePtr expr = test->element("expression");
    NodePtr ui = expr ? expr->element("user_inp") : nullptr;
    return ui ? ui->value() : "";
}
static bool hasTypedTest(const NodePtr& test) {
    if (!test) return false;
    NodePtr expr = test->element("expression");
    return expr && expr->element("user_inp") != nullptr;
}

// ---------------------------------------------------------------- manifest (.flow.json)

namespace {

struct FileEntry {
    std::string step;
    std::string type;           // script | formula
    std::string componentId;
    bool editable = true;
};
struct SectionEntry {
    std::string kind;           // globalrange | loop | memberblock | if | template | templateslice
    std::string path;
    std::string prompt;
};
struct Manifest {
    std::string rule;
    int version = 1;
    bool isTemplate = false;
    std::vector<std::pair<std::string, FileEntry>> files;       // ordered, keyed by file name
    std::vector<std::pair<std::string, SectionEntry>> sections; // ordered, keyed by title

    const FileEntry* file(const std::string& name) const {
        for (const auto& kv : files)
            if (kv.first == name) return &kv.second;
        return nullptr;
    }
    bool hasFile(const std::string& name) const { return file(name) != nullptr; }
    const SectionEntry* section(const std::string& title) const {
        for (const auto& kv : sections)
            if (kv.first == title) return &kv.second;
        return nullptr;
    }
};

std::string manifestToJson(const Manifest& m) {
    JPtr root = JValue::makeObject();
    root->set("Rule", JValue::makeString(m.rule));
    root->set("Version", JValue::makeInt(m.version));
    root->set("Template", JValue::makeBool(m.isTemplate));
    JPtr files = JValue::makeObject();
    for (const auto& kv : m.files) {
        JPtr f = JValue::makeObject();
        f->set("Step", JValue::makeString(kv.second.step));
        f->set("Type", JValue::makeString(kv.second.type));
        f->set("ComponentId", JValue::makeString(kv.second.componentId));
        f->set("Editable", JValue::makeBool(kv.second.editable));
        files->set(kv.first, f);
    }
    root->set("Files", files);
    JPtr sections = JValue::makeObject();
    for (const auto& kv : m.sections) {
        JPtr s = JValue::makeObject();
        s->set("Kind", JValue::makeString(kv.second.kind));
        s->set("Path", JValue::makeString(kv.second.path));
        if (!kv.second.prompt.empty()) s->set("Prompt", JValue::makeString(kv.second.prompt));
        sections->set(kv.first, s);
    }
    root->set("Sections", sections);
    return root->dump(true);
}

std::optional<Manifest> manifestFromJson(const std::string& text) {
    bool ok = false;
    JPtr root = JValue::parse(text, &ok);
    if (!ok || !root || !root->isObject()) return std::nullopt;
    Manifest m;
    if (const std::string* r = root->getString("Rule")) m.rule = *r;
    if (JPtr v = root->get("Version"); v && v->type == json::JType::Int) m.version = (int)v->i;
    if (JPtr t = root->get("Template"); t && t->type == json::JType::Bool) m.isTemplate = t->b;
    if (JPtr files = root->get("Files"); files && files->isObject())
        for (const auto& kv : files->obj) {
            if (!kv.second || !kv.second->isObject()) continue;
            FileEntry e;
            if (const std::string* s = kv.second->getString("Step")) e.step = *s;
            if (const std::string* s = kv.second->getString("Type")) e.type = *s;
            if (const std::string* s = kv.second->getString("ComponentId")) e.componentId = *s;
            if (JPtr b = kv.second->get("Editable"); b && b->type == json::JType::Bool) e.editable = b->b;
            m.files.emplace_back(kv.first, e);
        }
    if (JPtr sections = root->get("Sections"); sections && sections->isObject())
        for (const auto& kv : sections->obj) {
            if (!kv.second || !kv.second->isObject()) continue;
            SectionEntry e;
            if (const std::string* s = kv.second->getString("Kind")) e.kind = *s;
            if (const std::string* s = kv.second->getString("Path")) e.path = *s;
            if (const std::string* s = kv.second->getString("Prompt")) e.prompt = *s;
            m.sections.emplace_back(kv.first, e);
        }
    return m;
}

std::optional<Manifest> readManifest(const std::string& folder) {
    auto text = readFile(pathJoin(folder, ManifestName));
    if (!text) return std::nullopt;
    return manifestFromJson(*text);
}

} // namespace

// ---------------------------------------------------------------- detection

NodePtr ruleElement(const Document& doc) {
    if (!doc.root) return nullptr;
    NodePtr rules = doc.root->element("rules");
    return rules ? rules->element("rule") : nullptr;
}
bool isGraphical(const Document& doc) {
    NodePtr rule = ruleElement(doc);
    return rule && rule->element("statement") != nullptr;
}
NodePtr templateElement(const Document& doc, const std::string& name) {
    if (!doc.root) return nullptr;
    NodePtr templates = doc.root->element("templates");
    if (!templates) return nullptr;
    for (const NodePtr& t : templates->elements("template"))
        if (ieq(t->attrOr("name"), name)) return t;
    return nullptr;
}
bool isGraphicalTemplate(const Document& doc, const std::string& name) {
    NodePtr t = templateElement(doc, name);
    return t && t->element("statement") != nullptr;
}
std::string ruleFolderOf(const std::string& path) {
    if (path.empty()) return "";
    std::string dir = dirName(path);
    if (!dir.empty() && fileExists(pathJoin(dir, ManifestName))) return dir;
    return "";
}
bool isTemplateFolder(const std::string& folder) {
    auto m = readManifest(folder);
    return m && m->isTemplate;
}

std::function<bool(const std::string&)> alwaysReadOnly() {
    auto cache = std::make_shared<std::map<std::string, std::optional<Manifest>, ILess>>();
    return [cache](const std::string& file) {
        std::string dir = dirName(file);
        auto it = cache->find(dir);
        if (it == cache->end()) {
            std::optional<Manifest> m;
            if (fileExists(pathJoin(dir, ManifestName))) m = readManifest(dir);
            it = cache->emplace(dir, std::move(m)).first;
        }
        if (!it->second) return false;
        std::string name = fileName(file);
        if (it->second->isTemplate) return name != ManifestName;
        const FileEntry* e = it->second->file(name);
        return e && !e->editable;
    };
}

// ---------------------------------------------------------------- FormulaModel

namespace {

struct FormulaRow {
    std::string comment, destination;
    bool hasExpression = false;
    std::string expression;
};
struct FormulaBlock {
    std::string label, member, condition, conditionComment, test;
    std::vector<FormulaRow> rows;
};
struct FormulaModel {
    std::string caption, description, comment;
    std::vector<FormulaBlock> blocks;

    static FormulaModel fromXml(const NodePtr& comp);
    std::string render(const std::string& ruleName) const;
    static FormulaModel parse(const std::string& text);   // throws FormatError
    void toXml(const NodePtr& comp) const;
    bool sameAs(const FormulaModel& o) const { return key() == o.key(); }
    std::string key() const;
    static bool roundTrips(const NodePtr& comp, const std::string& rendered);
};

std::string esc(const std::string& s) { return replaceAll(s, "*/", "*\\/"); }
std::string unesc(const std::string& s) { return replaceAll(s, "*\\/", "*/"); }

std::vector<std::string> commentLines(const std::string& comment, const std::string& indent) {
    std::vector<std::string> lines = split(lfOnly(comment), '\n');
    std::vector<std::string> out;
    for (size_t i = 0; i < lines.size(); i++)
        out.push_back(indent + (i == 0 ? "/* " : "   ") + esc(lines[i]) +
                      (i == lines.size() - 1 ? " */" : ""));
    return out;
}

FormulaModel FormulaModel::fromXml(const NodePtr& comp) {
    FormulaModel m;
    m.caption = prop(comp, "caption");
    m.description = prop(comp, "description");
    m.comment = prop(comp, "comment");
    NodePtr formulae = comp->element("formulae");
    if (formulae)
        for (const NodePtr& cb : formulae->elements("conditionblock")) {
            FormulaBlock b;
            b.label = prop(cb, "commentblock");
            b.member = trim(prop(cb, "memberblock"));
            b.condition = trim(prop(cb, "condition"));
            b.conditionComment = prop(cb, "comment");
            b.test = trim(typedTest(cb->element("test")));
            for (const NodePtr& f : cb->elements("formula")) {
                FormulaRow r;
                r.comment = prop(f, "comment");
                if (NodePtr dest = f->element("destination"))
                    if (NodePtr ui = dest->element("user_inp")) r.destination = trim(ui->value());
                if (NodePtr expr = f->element("expression")) {
                    r.hasExpression = true;
                    if (NodePtr ui = expr->element("user_inp")) r.expression = trim(ui->value());
                }
                b.rows.push_back(std::move(r));
            }
            m.blocks.push_back(std::move(b));
        }
    return m;
}

std::string FormulaModel::render(const std::string& ruleName) const {
    std::vector<std::string> o{
        "/* Formula step \"" + esc(caption) + "\" of the graphical rule " + esc(ruleName) + ".",
        "   One  \"Destination\" = expression;  per row, or  \"Member\";  to calculate a member's formula.",
        "   A comment just above a row (or an IF) is its comment. Keep the lines starting /*# : they",
        "   map this file back to the step. Inside comments, *\\/ stands for the characters * and /. */",
    };
    if (!caption.empty())     o.push_back("/*# caption: " + esc(caption) + " */");
    if (!description.empty()) o.push_back("/*# description: " + esc(oneLine(description)) + " */");
    if (!comment.empty())     o.push_back("/*# comment: " + esc(oneLine(comment)) + " */");
    for (size_t i = 0; i < blocks.size(); i++) {
        const FormulaBlock& b = blocks[i];
        o.push_back("");
        o.push_back("/*# block " + std::to_string(i + 1) +
                    (b.label.empty() ? "" : ": " + esc(oneLine(b.label))) + " */");
        std::string ind;
        if (!b.member.empty()) {
            o.push_back(b.member + " (");
            ind = "    ";
        }
        if (!b.condition.empty()) {
            if (!b.conditionComment.empty())
                for (const std::string& line : commentLines(b.conditionComment, ind)) o.push_back(line);
            o.push_back(ind + (ieq(b.condition, "ELSE") ? b.condition : b.condition + " (" + b.test + ")"));
            ind += "    ";
        }
        for (const FormulaRow& r : b.rows) {
            if (!r.comment.empty())
                for (const std::string& line : commentLines(r.comment, ind)) o.push_back(line);
            o.push_back(ind + (!r.hasExpression ? r.destination + ";" : r.destination + " = " + r.expression + ";"));
        }
        bool chainContinues = i + 1 < blocks.size() &&
            (ieq(blocks[i + 1].condition, "ELSEIF") || ieq(blocks[i + 1].condition, "ELSE"));
        if (!b.condition.empty() && !chainContinues) o.push_back(ind.substr(4) + "ENDIF");
        if (!b.member.empty()) o.push_back(")");
    }
    return join(o, "\n") + "\n";
}

FormulaModel FormulaModel::parse(const std::string& text) {
    FormulaModel m;
    std::vector<std::string> lines = split(lfOnly(text), '\n');
    FormulaBlock* b = nullptr;
    std::optional<std::string> pending;
    int pendingLine = 0;
    bool seenContent = false;

    auto fail = [](int lineNo, const std::string& msg) -> void {
        throw FormatError("line " + std::to_string(lineNo) + ": " + msg);
    };

    for (size_t i = 0; i < lines.size(); i++) {
        std::string raw = lines[i];
        std::string line = trim(raw);
        if (line.empty()) continue;

        if (startsWith(line, "/*")) {
            size_t start = i;
            size_t col = raw.find("/*");
            std::string indent = raw.substr(0, col);
            std::vector<std::string> parts;
            std::string rest = raw.substr(col + 2);
            while (true) {
                size_t close = rest.find("*/");
                if (close != std::string::npos) {
                    if (!trim(rest.substr(close + 2)).empty())
                        fail((int)i + 1, "put nothing after */ on the same line.");
                    parts.push_back(rest.substr(0, close));
                    break;
                }
                parts.push_back(rest);
                if (++i >= lines.size())
                    fail((int)start + 1, "this /* comment is never closed with */.");
                rest = lines[i];
                std::string lead = indent + "   ";
                if (startsWith(rest, lead)) rest = rest.substr(lead.size());
                else if (startsWith(rest, indent)) rest = rest.substr(indent.size());
            }
            if (!parts.empty() && startsWith(parts[0], " ")) parts[0] = parts[0].substr(1);
            size_t last = parts.size() - 1;
            if (!parts.empty() && endsWith(parts[last], " "))
                parts[last] = parts[last].substr(0, parts[last].size() - 1);
            std::string body = unesc(join(parts, "\n"));

            if (startsWith(body, "#")) {
                RxMatch meta = rxMatch(body, "^#\\s*(caption|description|comment):\\s?(.*)$",
                                       rxIgnoreCase | rxSingleline);
                RxMatch blk = rxMatch(body, "^#\\s*block\\s*\\d*\\s*(?::\\s?(.*))?$",
                                      rxIgnoreCase | rxSingleline);
                if (blk.ok) {
                    if (pending) fail(pendingLine, "a comment must be followed by a row or an IF.");
                    m.blocks.emplace_back();
                    b = &m.blocks.back();
                    b->label = blk.has(1) ? blk.str(1) : "";
                    seenContent = true;
                } else if (meta.ok && !b) {
                    std::string which = lower(meta.str(1));
                    std::string v = meta.str(2);
                    if (which == "caption") m.caption = trim(v);
                    else if (which == "description") m.description = v;
                    else m.comment = v;
                } else {
                    fail((int)start + 1, "unknown /*# line (use caption:, description:, comment: or block).");
                }
                continue;
            }
            if (!seenContent && m.caption.empty() && m.blocks.empty() &&
                (startsWith(body, "Formula step") || startsWith(body, "READ ONLY")))
                continue;
            if (pending) fail(pendingLine, "a comment must be followed by a row or an IF.");
            pending = body;
            pendingLine = (int)start + 1;
            continue;
        }
        if (startsWith(line, "//"))
            fail((int)i + 1, "write comments as /* … */ (a // line is not a comment in Calc Script).");

        seenContent = true;
        if (!b) {
            m.blocks.emplace_back();
            b = &m.blocks.back();
        }

        RxMatch cond = rxMatch(line, "^(IF|ELSEIF)\\s*\\((.*)\\)$|^(ELSE)$", rxIgnoreCase);
        if (cond.ok) {
            if (!b->condition.empty() || !b->rows.empty())
                fail((int)i + 1, "one IF / ELSEIF / ELSE per block — start a new block with /*# block */.");
            b->condition = upper(cond.has(1) ? cond.str(1) : cond.str(3));
            b->test = trim(cond.str(2));
            b->conditionComment = pending.value_or("");
            pending.reset();
            continue;
        }
        if (ieq(line, "ENDIF") || ieq(line, "ENDIF;") || line == ")" || line == ");") continue;
        RxMatch member = rxMatch(line, "^(.*\\S)\\s*\\($");
        if (member.ok && b->member.empty() && b->condition.empty() && b->rows.empty()) {
            if (pending) fail(pendingLine, "a comment must be followed by a row or an IF.");
            b->member = trim(member.str(1));
            continue;
        }
        if (!endsWith(line, ";"))
            fail((int)i + 1, "a row ends with ';' — one  \"Destination\" = expression;  per line.");
        std::string row = trim(line.substr(0, line.size() - 1));
        RxMatch assign = rxMatch(row, "^(.*?)(?<![=!<>])=(?!=)(.*)$");
        FormulaRow r;
        r.comment = pending.value_or("");
        r.destination = trim(assign.ok ? assign.str(1) : row);
        r.hasExpression = assign.ok;
        if (assign.ok) r.expression = trim(assign.str(2));
        pending.reset();
        if (r.destination.empty())
            fail((int)i + 1, "the row has no destination member.");
        b->rows.push_back(std::move(r));
    }
    if (pending) throw FormatError("line " + std::to_string(pendingLine) + ": a comment must be followed by a row or an IF.");
    return m;
}

void FormulaModel::toXml(const NodePtr& comp) const {
    setProp(comp, "caption", caption);
    setProp(comp, "description", description);
    setProp(comp, "comment", comment);
    NodePtr formulae = comp->element("formulae");
    if (!formulae) {
        formulae = Node::makeElement("formulae");
        comp->add(formulae);
    }
    formulae->removeNodes();
    for (const FormulaBlock& b : blocks) {
        NodePtr cb = Node::makeElement("conditionblock");
        addProp(cb, "comment", b.conditionComment);
        addProp(cb, "commentblock", b.label);
        addProp(cb, "condition", b.condition);
        addProp(cb, "memberblock", b.member);
        if (!b.condition.empty() && !ieq(b.condition, "ELSE")) {
            NodePtr test = Node::makeElement("test");
            NodePtr expr = Node::makeElement("expression");
            NodePtr ui = Node::makeElement("user_inp");
            ui->setValue(b.test);
            expr->add(ui);
            test->add(expr);
            cb->add(test);
        }
        for (const FormulaRow& r : b.rows) {
            NodePtr f = Node::makeElement("formula");
            addProp(f, "comment", r.comment);
            addProp(f, "formulatype", !r.hasExpression ? "Member Formula" : "Formula");
            NodePtr dest = Node::makeElement("destination");
            NodePtr dui = Node::makeElement("user_inp");
            dui->setValue(r.destination);
            dest->add(dui);
            f->add(dest);
            if (r.hasExpression) {
                NodePtr expr = Node::makeElement("expression");
                NodePtr eui = Node::makeElement("user_inp");
                eui->setValue(r.expression);
                expr->add(eui);
                f->add(expr);
            }
            cb->add(f);
        }
        formulae->add(cb);
    }
}

static std::string normLines(const std::string& s) {
    std::vector<std::string> lines = split(lfOnly(s), '\n');
    for (std::string& l : lines) l = trimEnd(l);
    return trim(join(lines, "\n"));
}

std::string FormulaModel::key() const {
    std::string sb = normLines(caption) + "\x01" + normLines(description) + "\x01" + normLines(comment);
    for (const FormulaBlock& b : blocks) {
        sb += "\x02" + normLines(b.label) + "\x01" + normLines(b.member) + "\x01" +
              upper(normLines(b.condition)) + "\x01" + normLines(b.conditionComment) + "\x01" + normLines(b.test);
        for (const FormulaRow& r : b.rows)
            sb += "\x03" + normLines(r.comment) + "\x01" + normLines(r.destination) + "\x01" +
                  (!r.hasExpression ? std::string("\x04") : normLines(r.expression));
    }
    return sb;
}

static std::string canon(const NodePtr& e) {
    if (!e) return "";
    std::string sb = "<" + e->name;
    std::vector<xml::Attr> sorted = e->attrs;
    std::stable_sort(sorted.begin(), sorted.end(),
                     [](const xml::Attr& a, const xml::Attr& b) { return a.name < b.name; });
    for (const xml::Attr& a : sorted) sb += " " + a.name + "=" + a.value;
    sb += ">";
    if (e->elements().empty()) sb += normLines(e->value());
    for (const NodePtr& c : e->elements()) sb += canon(c);
    return sb + "</>";
}

bool FormulaModel::roundTrips(const NodePtr& comp, const std::string& rendered) {
    try {
        FormulaModel original = fromXml(comp);
        if (!parse(rendered).sameAs(original)) return false;
        static const ISet known{"caption", "description", "comment", "application", "plantype"};
        for (const NodePtr& e : comp->elements())
            if (e->name != "property" && e->name != "formulae") return false;
        for (const NodePtr& p : comp->elements("property"))
            if (!known.count(p->attrOr("name"))) return false;
        NodePtr copy = comp->clone();
        original.toXml(copy);
        return canon(copy->element("formulae")) == canon(comp->element("formulae"));
    } catch (...) {
        return false;
    }
}

} // namespace

// ---------------------------------------------------------------- pull: XML → folder

namespace {

bool isSystemPrompt(const NodePtr& p) {
    return p->name == "restricted_prompt" && p->attrOr("type") != "Restricted List";
}
bool isSimplePrompt(const NodePtr& p) {
    if (p->name != "template_prompt" && p->name != "restricted_prompt") return false;
    if (isSystemPrompt(p)) return false;
    if (p->attrOr("type") == "Separator") return false;
    if (p->elements("value").size() > 1) return false;
    NodePtr value = p->element("value");
    if (value && value->value().find('\n') != std::string::npos) return false;
    return true;
}

std::vector<NodePtr> editablePrompts(const NodePtr& templateRef,
                                     const std::function<bool(const NodePtr&)>& kind) {
    std::vector<NodePtr> all;
    if (templateRef)
        if (NodePtr prompts = templateRef->element("template_prompts"))
            all = prompts->elements();
    std::map<std::string, int, ILess> counts;
    for (const NodePtr& p : all) counts[p->attrOr("name")]++;
    std::vector<NodePtr> out;
    for (const NodePtr& p : all)
        if (kind(p) && counts[p->attrOr("name")] <= 1) out.push_back(p);
    return out;
}
std::vector<std::string> repeatedPrompts(const NodePtr& templateRef) {
    std::vector<NodePtr> all;
    if (templateRef)
        if (NodePtr prompts = templateRef->element("template_prompts"))
            all = prompts->elements();
    std::map<std::string, int, ILess> counts;
    std::vector<std::string> order;
    for (const NodePtr& p : all) {
        std::string n = p->attrOr("name");
        if (++counts[n] == 2) order.push_back(n);
    }
    return order;
}

std::string promptDescription(const NodePtr& promptEl, const NodePtr& definition) {
    std::string type = promptEl->attrOr("type");
    std::vector<std::string> allowed;
    if (definition)
        for (const NodePtr& item : definition->elements("restricted_prompt_item")) {
            std::string v = prop(item, "prompt");
            if (!v.empty()) allowed.push_back(v);
        }
    std::string asked = promptEl->attrOr("isPrompt");
    std::string out = type;
    if (!allowed.empty()) out += ": " + join(allowed, " | ");
    if (asked == "true" || asked == "yes") out += ", asked at run time";
    return out;
}

struct Section {
    std::string title;
    std::vector<std::string> notes;
    KvList values;
};
bool isNoteRow(const std::pair<std::string, std::string>& v) { return startsWith(v.first, ";"); }

struct Extractor {
    std::string folder, ruleName;
    Progress log;
    const std::vector<std::string>* cubeDimensions = nullptr;
    const Document* doc = nullptr;
    bool isTemplate = false;

    Manifest manifest;
    std::vector<std::string> flow;
    std::vector<Section> sections;
    std::vector<std::string> readOnlyFiles;

    KvList allDimensions(const KvList& used) const {
        if (!cubeDimensions || cubeDimensions->empty()) return used;
        IMap byName;
        for (const auto& u : used)
            if (!byName.count(u.first)) byName[u.first] = u.second;
        KvList all;
        for (const std::string& d : *cubeDimensions) {
            auto it = byName.find(d);
            all.emplace_back(d, it != byName.end() ? it->second : "");
        }
        for (const auto& u : used) {
            bool inCube = false;
            for (const std::string& d : *cubeDimensions)
                if (ieq(d, u.first)) { inCube = true; break; }
            if (!inCube) all.push_back(u);
        }
        return all;
    }

    std::string makeFileName(std::string num, const std::string& label, const std::string& ext) const {
        long fits = 259 - (long)folder.size() - 1 - (long)ext.size();
        if ((long)num.size() > fits) {
            std::string full = num;
            num = replaceAll(replaceAll(num, " 1-THEN ", "-T"), " 2-ELSE ", "-E");
            if ((long)num.size() > fits) num = "step-" + fnv1a32Hex(full);
        }
        long room = fits - (long)num.size() - 3;
        std::string safe = safeName(label);
        if (room < 8) return num + ext;
        std::string trimmed = (long)safe.size() > room ? trimEnd(safe.substr(0, (size_t)room), " ") : safe;
        return num + " - " + trimmed + ext;
    }

    void addSection(const std::string& title, const KvList& values, const std::string& kind,
                    const std::string& path, const std::vector<std::string>& notes = {},
                    const std::string& prompt = "") {
        sections.push_back({title, notes, values});
        manifest.sections.emplace_back(title, SectionEntry{kind, path, prompt});
    }

    std::string realRuleName(const std::string& name) const {
        if (!doc || !doc->root) return name;
        if (NodePtr rules = doc->root->element("rules"))
            for (const NodePtr& r : rules->elements("rule"))
                if (ieq(r->attrOr("name"), name)) return r->attrOr("name");
        return name;
    }

    void addTemplatePrompts(const std::string& num, const std::string& tName, const NodePtr& tr,
                            const std::string& here) {
        std::vector<NodePtr> prompts;
        if (tr)
            if (NodePtr p = tr->element("template_prompts")) prompts = p->elements();
        NodePtr defs;
        if (NodePtr tmpl = templateElement(*doc, tName)) defs = tmpl->element("template_prompts");
        auto defOf = [&](const NodePtr& p) -> NodePtr {
            if (!defs) return nullptr;
            for (const NodePtr& d : defs->elements())
                if (d->attrOr("name") == p->attrOr("name")) return d;
            return nullptr;
        };

        std::vector<std::string> system;
        for (const NodePtr& p : prompts)
            if (isSystemPrompt(p)) {
                NodePtr v = p->element("value");
                system.push_back(p->attrOr("name") + " = " + (v ? v->value() : ""));
            }
        std::vector<NodePtr> simple = editablePrompts(tr, isSimplePrompt);
        std::vector<std::string> repeated = repeatedPrompts(tr);
        if (!simple.empty() || !system.empty()) {
            std::vector<std::string> notes;
            if (!system.empty()) notes.push_back("; Template for: " + join(system, " · "));
            if (!repeated.empty())
                notes.push_back("; Listed more than once in this step, so changed in Calculation Manager: " +
                                join(repeated, ", "));
            KvList values;
            // Grouped by description, in the order the template lists them.
            std::vector<std::string> groupOrder;
            std::map<std::string, KvList> groups;
            for (const NodePtr& p : simple) {
                std::string desc = promptDescription(p, defOf(p));
                if (!groups.count(desc)) groupOrder.push_back(desc);
                NodePtr v = p->element("value");
                groups[desc].emplace_back(p->attrOr("name"), oneLine(v ? v->value() : ""));
            }
            for (const std::string& g : groupOrder) {
                values.emplace_back("; " + g, "");
                for (const auto& kv : groups[g]) values.push_back(kv);
            }
            addSection(num + " Template " + tName, values, "template", here, notes);
        }
        for (const NodePtr& p : editablePrompts(tr, [](const NodePtr& x) { return x->name == "template_slice_prompt"; })) {
            std::string pName = p->attrOr("name");
            addSection(num + " Template " + tName + " · " + pName, sliceOf(p), "templateslice", here,
                       {"; " + promptDescription(p, defOf(p)) + " — Dimension = members, one line per dimension"},
                       pName);
        }
    }

    void walk(const std::vector<NodePtr>& statements, const std::string& prefix,
              const std::string& path, int depth) {
        for (const NodePtr& st : statements) {
            std::string seq = st->attrOr("seq", "0");
            int seqNum;
            char buf[16];
            std::string num;
            if (tryParseInt(seq, seqNum)) {
                snprintf(buf, sizeof(buf), "%02d", seqNum);
                num = prefix + buf;
            } else num = prefix + safeName(seq);
            std::string here = path + seq;
            std::string pad((size_t)depth * 2, ' ');
            std::string type = st->attrOr("type");
            std::string kind = type == "component" ? st->attrOr("kind") : type;
            std::string off;
            for (const NodePtr& e : st->elements())
                if (prop(e, "disabled") == "true") { off = "  (disabled)"; break; }

            if (kind == "script" || kind == "formula") {
                NodePtr comp = st->element("component");
                std::string caption = prop(comp, "caption");
                std::string when;
                if (comp && comp->element("test"))
                    when = "  when " + conditionText(comp->element("test"));
                std::string label = trim(caption).empty() ? (kind == "script" ? "Script" : "Formula") : caption;
                std::string file = makeFileName(num, label, kind == "script" ? ".csc" : FormulaExt);
                FileEntry entry;
                entry.step = num;
                entry.type = kind;
                entry.componentId = comp ? comp->attrOr("id") : "";
                if (kind == "script") {
                    NodePtr script = comp ? comp->element("script") : nullptr;
                    writeFile(pathJoin(folder, file), script ? script->value() : "");
                } else {
                    FormulaModel model = FormulaModel::fromXml(comp);
                    std::string text = model.render(ruleName);
                    entry.editable = FormulaModel::roundTrips(comp, text);
                    if (!entry.editable && !isTemplate) {
                        text = "/* READ ONLY: this formula step has settings this file format can't hold, so it is edited\n"
                               "   in Calculation Manager only. */\n" + text;
                        readOnlyFiles.push_back(pathJoin(folder, file));
                        report(log, "  Graphical rule '" + ruleName + "': formula step " + num +
                                    " is read only (settings this format can't hold).");
                    }
                    writeFile(pathJoin(folder, file), text);
                }
                manifest.files.emplace_back(file, entry);
                flow.push_back(";  " + pad + num + "  " + (kind == "script" ? "Script" : "Formula") +
                               (trim(caption).empty() ? "" : " «" + caption + "»") + "  →  " + file +
                               (entry.editable || isTemplate ? "" : "  (read only)") + when + off);
            } else if (kind == "loop") {
                NodePtr loop = st->element("loop");
                NodePtr source;
                if (loop)
                    if (NodePtr test = loop->element("test"))
                        if (NodePtr expr = test->element("expression"))
                            source = expr->element("source");
                KvList used = sliceOf(source);
                std::string caption = prop(loop, "caption");
                std::vector<std::string> usedNames;
                for (const auto& d : used)
                    if (!d.second.empty()) usedNames.push_back(d.first);
                flow.push_back(";  " + pad + num + "  FIX" +
                               (trim(caption).empty() ? "" : " «" + caption + "»") +
                               "  (" + join(usedNames, ", ") + ")" + off);
                addSection(num + " FIX", allDimensions(used), "loop", here);
                walk(loop ? loop->elements("statement") : std::vector<NodePtr>{}, num + ".", here + "/", depth + 1);
            } else if (kind == "memberblock") {
                NodePtr mb = st->element("memberblock");
                std::string member = prop(mb, "memberblock");
                flow.push_back(";  " + pad + num + "  Member block  " + trim(member) + "( … )" + off);
                addSection(num + " Member block", {{"Member", trim(member)}}, "memberblock", here);
                walk(mb ? mb->elements("statement") : std::vector<NodePtr>{}, num + ".", here + "/", depth + 1);
            } else if (kind == "if") {
                NodePtr iff = st->element("if");
                NodePtr test = iff ? iff->element("test") : nullptr;
                bool typed = hasTypedTest(test);
                std::string shown = typed ? typedTest(test) : conditionText(test);
                flow.push_back(";  " + pad + num + "  IF (" + trim(shown) + ")" + off);
                if (typed)
                    addSection(num + " IF", {{"Test", trim(typedTest(test))}}, "if", here);
                for (const char* branch : {"then", "else"}) {
                    NodePtr br = iff ? iff->element(branch) : nullptr;
                    if (!br) continue;
                    flow.push_back(";  " + pad + "    " + upper(branch));
                    walk(br->elements("statement"),
                         num + (strcmp(branch, "then") == 0 ? " 1-THEN " : " 2-ELSE "),
                         here + "/" + branch + "/", depth + 2);
                }
                flow.push_back(";  " + pad + "    ENDIF");
            } else if (type == "template") {
                NodePtr tr = st->element("template_ref");
                std::string tName = tr ? tr->attrOr("name") : "";
                flow.push_back(";  " + pad + num + "  Template «" + tName + "»" + off);
                addTemplatePrompts(num, tName, tr, here);
            } else if (type == "rule") {
                flow.push_back(";  " + pad + num + "  Rule «" + realRuleName(st->attrOr("name")) +
                               "»  (runs that rule)" + off);
            } else {
                flow.push_back(";  " + pad + num + "  " + (kind.empty() ? type : kind) +
                               " (edited in Calculation Manager)" + off);
            }
        }
    }
};

int extractOwner(const Document& doc, const NodePtr& rule, const std::string& ruleName,
                 const std::string& folder, const Progress& log,
                 const std::vector<std::string>* cubeDimensions, bool isTemplate) {
    if (!rule) throw EpmException("the file holds no graphical definition for '" + ruleName + "'.");
    if (folder.size() > 230)
        throw EpmException("the folder path is too long (" + std::to_string(folder.size()) +
                           " characters): use a shorter local folder.");
    createDirs(folder);
    Extractor w;
    w.folder = folder;
    w.ruleName = ruleName;
    w.log = log;
    w.cubeDimensions = cubeDimensions;
    w.doc = &doc;
    w.isTemplate = isTemplate;
    w.manifest.rule = ruleName;
    w.manifest.isTemplate = isTemplate;

    NodePtr global = rule->element("globalrange");
    if (global) {
        KvList dims = w.allDimensions(sliceOf(global));
        std::vector<std::string> shown;
        for (const auto& d : dims)
            if (!d.second.empty()) shown.push_back(d.first + " = " + d.second);
        w.flow.push_back(";  Global range  FIX (" + join(shown, ", ") + ")");
        w.sections.push_back({"Global range", {}, dims});
        w.manifest.sections.emplace_back("Global range", SectionEntry{"globalrange", "globalrange", ""});
    }
    w.walk(rule->elements("statement"), "", "", 0);

    std::vector<std::string> ini;
    if (isTemplate) {
        ini = {
            "; " + ruleName + " — graphical template · " + prop(rule, "application") + " / " +
                prop(rule, "plantype") + "  (READ ONLY)",
            "; Templates are changed in Calculation Manager: these files show what this one does. Rules",
            "; pass values to its design-time prompts in their own 00 - Rule.ini.",
            ";",
        };
        NodePtr promptsEl = rule->element("template_prompts");
        std::vector<NodePtr> defs;
        if (promptsEl)
            for (const NodePtr& p : promptsEl->elements())
                if (p->attrOr("type") != "Separator") defs.push_back(p);
        if (!defs.empty()) {
            ini.push_back("; Design-time prompts");
            size_t width = 0;
            for (const NodePtr& p : defs) width = std::max(width, p->attrOr("name").size());
            for (const NodePtr& p : defs) {
                NodePtr v = p->element("value");
                std::string value = v ? v->value() : "";
                std::string name = p->attrOr("name");
                name.resize(width, ' ');
                ini.push_back(";   " + name + "  " + promptDescription(p, p) +
                              (value.empty() ? "" : "  · default " + oneLine(value)));
            }
            ini.push_back(";");
        }
    } else {
        ini = {
            "; " + ruleName + " — graphical rule · " + prop(rule, "application") + " / " + prop(rule, "plantype"),
            "; The steps and their order are changed in Calculation Manager. Here you can change",
            "; the values in the [sections] below; each step's code is in its numbered file.",
            "; Under each FIX, one line per dimension of the cube: Dimension = members (empty = not fixed).",
            "; Under each template step, the values it passes to the template's design-time prompts.",
            "; Deploy (from any of these files) sends the rule to Calculation Manager only:",
            "; deploy it to Planning from Calculation Manager.",
            ";",
        };
    }
    ini.push_back("; Flow");
    for (const std::string& f : w.flow) ini.push_back(f);
    ini.push_back("");
    for (const Section& sec : w.sections) {
        ini.push_back("[" + sec.title + "]");
        for (const std::string& n : sec.notes) ini.push_back(n);
        size_t width = 0;
        for (const auto& v : sec.values)
            if (!isNoteRow(v)) width = std::max(width, v.first.size());
        for (const auto& v : sec.values) {
            if (isNoteRow(v)) {
                ini.push_back(v.first);
            } else {
                std::string key = v.first;
                key.resize(width, ' ');
                ini.push_back(key + " = " + v.second);
            }
        }
        ini.push_back("");
    }
    std::string iniPath = pathJoin(folder, isTemplate ? TemplateIniName : RuleIniName);
    writeFile(iniPath, join(ini, "\n"));
    writeFile(pathJoin(folder, ManifestName), manifestToJson(w.manifest));

    std::vector<std::string> readOnly;
    if (isTemplate) {
        for (const auto& kv : w.manifest.files) readOnly.push_back(pathJoin(folder, kv.first));
        readOnly.push_back(iniPath);
    } else readOnly = w.readOnlyFiles;
    for (const std::string& ro : readOnly) setReadOnly(ro, true);
    return (int)w.manifest.files.size() + 1;
}

} // namespace

int extract(const Document& doc, const std::string& ruleName, const std::string& folder,
            const Progress& log, const std::vector<std::string>* cubeDimensions) {
    return extractOwner(doc, ruleElement(doc), ruleName, folder, log, cubeDimensions, false);
}
int extractTemplate(const Document& doc, const std::string& name, const std::string& folder,
                    const Progress& log, const std::vector<std::string>* cubeDimensions) {
    return extractOwner(doc, templateElement(doc, name), name, folder, log, cubeDimensions, true);
}

// ---------------------------------------------------------------- .ini parsing

IniSections parseIni(const std::string& text) {
    IniSections result;
    std::vector<std::pair<std::string, std::string>>* current = nullptr;
    std::vector<std::string> lines = split(lfOnly(text), '\n');
    for (size_t i = 0; i < lines.size(); i++) {
        std::string line = trim(lines[i]);
        if (line.empty() || startsWith(line, ";")) continue;
        if (startsWith(line, "[")) {
            if (!endsWith(line, "]"))
                throw FormatError("line " + std::to_string(i + 1) + ": a section header must end with ']'.");
            std::string name = trim(line.substr(1, line.size() - 2));
            for (const auto& s : result)
                if (ieq(s.first, name))
                    throw FormatError("line " + std::to_string(i + 1) + ": [" + name + "] appears twice.");
            result.emplace_back(name, std::vector<std::pair<std::string, std::string>>{});
            current = &result.back().second;
            continue;
        }
        size_t eq = line.find('=');
        if (eq == std::string::npos || eq == 0)
            throw FormatError("line " + std::to_string(i + 1) + ": expected 'Name = value'.");
        if (!current)
            throw FormatError("line " + std::to_string(i + 1) + ": a value before any [section].");
        current->emplace_back(trim(line.substr(0, eq)), trim(line.substr(eq + 1)));
    }
    return result;
}

const std::vector<std::pair<std::string, std::string>>* iniSection(const IniSections& ini, const std::string& name) {
    for (const auto& s : ini)
        if (ieq(s.first, name)) return &s.second;
    return nullptr;
}

// ---------------------------------------------------------------- deploy: folder → XML

namespace {

// The statement at a path like "1/1/then/2".
NodePtr resolveStatement(const NodePtr& rule, const std::string& path) {
    NodePtr container = rule, statement;
    for (const std::string& part : split(path, '/')) {
        if (part == "then" || part == "else") {
            NodePtr iff = statement ? statement->element("if") : nullptr;
            container = iff ? iff->element(part) : nullptr;
            if (!container) return nullptr;
            continue;
        }
        statement = nullptr;
        if (container)
            for (const NodePtr& s : container->elements("statement"))
                if (s->attrOr("seq") == part) { statement = s; break; }
        if (!statement) return nullptr;
        std::string type = statement->attrOr("type");
        NodePtr holder = statement->element(type);
        container = holder ? holder : statement;
    }
    return statement;
}

bool applySlice(const NodePtr& holder, const KvList& values) {
    NodePtr slice = dimensionsOf(holder);
    if (!slice) throw FormatError("the pulled rule has no member selection here — pull again.");
    {
        std::map<std::string, int, ILess> counts;
        std::vector<std::string> dupes;
        for (const auto& v : values)
            if (++counts[v.first] == 2) dupes.push_back(v.first);
        if (!dupes.empty()) throw FormatError(join(dupes, ", ") + " appears more than once.");
    }

    auto selected = [](const KvList& kv) {
        IMap out;
        for (const auto& x : kv)
            if (!trim(x.second).empty()) out[x.first] = trim(x.second);
        return out;
    };
    IMap before = selected(sliceOf(holder));
    IMap after = selected(values);
    if (before.size() == after.size()) {
        bool same = true;
        for (const auto& x : before) {
            auto it = after.find(x.first);
            if (it == after.end() || it->second != x.second) { same = false; break; }
        }
        if (same) return false;
    }

    std::map<std::string, NodePtr, ILess> existing;
    for (const NodePtr& d : slice->elements("dimension"))
        existing.emplace(d->attrOr("name"), d);
    std::vector<NodePtr> rebuilt;
    for (const auto& v : values) {
        std::string members = trim(v.second);
        NodePtr d;
        auto it = existing.find(v.first);
        if (it != existing.end()) d = it->second;
        if (members.empty()) {
            if (!d) continue;
            if (NodePtr expr = d->element("expression")) expr->remove();
            rebuilt.push_back(d);
            continue;
        }
        if (!d) {
            d = Node::makeElement("dimension");
            d->setAttr("name", v.first);
        }
        NodePtr expr = d->element("expression");
        NodePtr ui = expr ? expr->element("user_inp") : nullptr;
        if (ui) {
            if (trim(ui->value()) != members) ui->setValue(members);
        } else {
            if (expr) expr->remove();
            expr = Node::makeElement("expression");
            ui = Node::makeElement("user_inp");
            ui->setValue(members);
            expr->add(ui);
            d->add(expr);
        }
        rebuilt.push_back(d);
    }
    bool numbered = slice->name != "template_slice_prompt";
    if (!numbered)
        for (const NodePtr& d : slice->elements("dimension"))
            if (d->attr("seq")) { numbered = true; break; }
    if (numbered) {
        int seq = 1;
        for (const NodePtr& d : rebuilt) d->setAttr("seq", std::to_string(seq++));
    }
    for (const NodePtr& d : slice->elements("dimension")) d->remove();
    for (const NodePtr& d : rebuilt) slice->add(d);
    return true;
}

bool applyTemplatePrompts(const NodePtr& templateRef, const KvList& values) {
    std::map<std::string, NodePtr, ILess> prompts;
    for (const NodePtr& p : editablePrompts(templateRef, isSimplePrompt))
        prompts.emplace(p->attrOr("name"), p);
    {
        std::map<std::string, int, ILess> counts;
        std::vector<std::string> dupes;
        for (const auto& v : values)
            if (++counts[v.first] == 2) dupes.push_back(v.first);
        if (!dupes.empty()) throw FormatError(join(dupes, ", ") + " appears more than once.");
    }

    bool changed = false;
    for (const auto& v : values) {
        auto it = prompts.find(v.first);
        if (it == prompts.end()) {
            std::vector<std::string> names;
            for (const auto& kv : prompts) names.push_back(kv.first);
            throw FormatError("'" + v.first + "' is not a prompt of this template step (expected " +
                              join(names, ", ") + ").");
        }
        std::string now = trim(v.second);
        NodePtr value = it->second->element("value");
        std::string current = value ? trim(value->value()) : "";
        if (current == now) continue;
        if (now.empty()) {
            if (value) value->remove();
        } else if (value) {
            value->setValue(now);
        } else {
            NodePtr nv = Node::makeElement("value");
            nv->setValue(now);
            it->second->add(nv);
        }
        changed = true;
    }
    return changed;
}

bool applySection(const NodePtr& rule, const SectionEntry& sec, const KvList& values) {
    auto one = [&](const std::vector<std::string>& keys) {
        IMap d;
        for (const auto& v : values) d[v.first] = v.second;
        for (const auto& kv : d) {
            bool known = false;
            for (const std::string& k : keys)
                if (ieq(k, kv.first)) { known = true; break; }
            if (!known)
                throw FormatError("unknown key '" + kv.first + "' (expected " + join(keys, ", ") + ").");
        }
        for (const std::string& k : keys)
            if (!d.count(k)) throw FormatError("'" + k + " = …' is missing.");
        return d;
    };

    if (sec.kind == "globalrange")
        return applySlice(rule->element("globalrange"), values);

    NodePtr st = resolveStatement(rule, sec.path);
    if (!st) throw FormatError("its step is no longer in the rule — pull again.");
    if (sec.kind == "loop") {
        NodePtr loop = st->element("loop");
        NodePtr source;
        if (loop)
            if (NodePtr test = loop->element("test"))
                if (NodePtr expr = test->element("expression"))
                    source = expr->element("source");
        return applySlice(source, values);
    }
    if (sec.kind == "memberblock") {
        std::string member = one({"Member"}).at("Member");
        NodePtr mb = st->element("memberblock");
        NodePtr p;
        if (mb)
            for (const NodePtr& x : mb->elements("property"))
                if (x->attrOr("name") == "memberblock") { p = x; break; }
        if (!p || trim(p->value()) == trim(member)) return false;
        p->setValue(trim(member));
        return true;
    }
    if (sec.kind == "if") {
        std::string test = one({"Test"}).at("Test");
        NodePtr iff = st->element("if");
        NodePtr ui;
        if (iff)
            if (NodePtr t = iff->element("test"))
                if (NodePtr expr = t->element("expression"))
                    ui = expr->element("user_inp");
        if (!ui || trim(ui->value()) == trim(test)) return false;
        ui->setValue(trim(test));
        return true;
    }
    if (sec.kind == "template")
        return applyTemplatePrompts(st->element("template_ref"), values);
    if (sec.kind == "templateslice") {
        NodePtr prompt;
        for (const NodePtr& p : editablePrompts(st->element("template_ref"),
                                                [](const NodePtr& x) { return x->name == "template_slice_prompt"; }))
            if (p->attrOr("name") == sec.prompt) { prompt = p; break; }
        if (!prompt)
            throw FormatError("the template step no longer has the prompt '" + sec.prompt + "' — pull again.");
        return applySlice(prompt, values);
    }
    return false;
}

// Template prompt values count too: one can hold a runtime prompt ("{Years}").
std::string allText(const NodePtr& rule) {
    std::vector<std::string> parts;
    for (const NodePtr& s : rule->descendants("script")) parts.push_back(s->value());
    for (const NodePtr& u : rule->descendants("user_inp")) parts.push_back(u->value());
    for (const NodePtr& tp : rule->descendants("template_prompts"))
        for (const NodePtr& v : tp->descendants("value")) parts.push_back(v->value());
    return join(parts, "\n");
}

} // namespace

Applied apply(const std::string& ruleXml, const std::string& folder) {
    xml::ParseError perr;
    Document doc = Document::parse(ruleXml, &perr);
    if (!doc.root) throw EpmException("The pulled rule XML could not be read: " + perr.message);
    NodePtr rule = ruleElement(doc);
    if (!rule) throw EpmException("The pulled rule XML has no <rule> element.");
    if (!isGraphical(doc)) throw EpmException("The pulled rule is not a graphical rule any more: pull again.");

    auto manifest = readManifest(folder);
    if (!manifest)
        throw EpmException("Could not read " + std::string(ManifestName) + " in " + folder + ". Pull again.");
    if (manifest->isTemplate)
        throw EpmException("'" + manifest->rule + "' is a template: templates are changed in Calculation Manager. "
                           "Its values are set in the 00 - Rule.ini of the rules that use it.");

    Applied result;
    result.doc = doc;
    result.textBefore = allText(rule);
    std::vector<std::string> problems;

    // ---- Script and formula steps, by component id ----
    for (const auto& kv : manifest->files) {
        std::string file = pathJoin(folder, kv.first);
        NodePtr comp;
        for (const NodePtr& c : rule->descendants("component"))
            if (c->attrOr("id") == kv.second.componentId) { comp = c; break; }
        if (!comp) {
            problems.push_back(kv.first + ": its step (component " + kv.second.componentId +
                               ") is no longer in the rule — pull again.");
            continue;
        }
        if (!fileExists(file)) {
            problems.push_back(kv.first + " is missing: every step needs its file (restore it, or pull again).");
            continue;
        }
        std::string text = readFileOr(file, "");

        if (kv.second.type == "script") {
            NodePtr script = comp->element("script");
            if (!script) {
                problems.push_back(kv.first + ": the step has no script in the pulled rule.");
                continue;
            }
            if (sameText(text, script->value())) continue;
            bool wasCData = script->hasCData();
            script->removeNodes();
            std::string lf = lfOnly(text);
            script->add(wasCData ? Node::cdata(lf) : Node::textNode(lf));
            result.changes.push_back(kv.first);
        } else {
            FormulaModel current = FormulaModel::fromXml(comp);
            FormulaModel edited;
            try {
                edited = FormulaModel::parse(text);
            } catch (const FormatError& ex) {
                problems.push_back(kv.first + ": " + ex.what());
                continue;
            }
            if (edited.sameAs(current)) continue;
            if (!kv.second.editable) {
                problems.push_back(kv.first + " is read only (edit this formula step in Calculation Manager).");
                continue;
            }
            edited.toXml(comp);
            result.changes.push_back(kv.first);
        }
    }

    // ---- 00 - Rule.ini ----
    std::string iniPath = pathJoin(folder, RuleIniName);
    if (!manifest->sections.empty()) {
        if (!fileExists(iniPath)) {
            problems.push_back(std::string(RuleIniName) + " is missing (restore it, or pull again).");
        } else {
            std::optional<IniSections> ini;
            try {
                ini = parseIni(readFileOr(iniPath, ""));
            } catch (const FormatError& ex) {
                problems.push_back(std::string(RuleIniName) + ": " + ex.what());
            }
            if (ini) {
                for (const auto& sec : *ini)
                    if (!manifest->section(sec.first))
                        problems.push_back(std::string(RuleIniName) + ": [" + sec.first +
                                           "] is not a section of this rule (steps are added in Calculation Manager).");
                for (const auto& sec : manifest->sections) {
                    const auto* values = iniSection(*ini, sec.first);
                    if (!values) {
                        problems.push_back(std::string(RuleIniName) + ": section [" + sec.first + "] is missing.");
                        continue;
                    }
                    try {
                        if (applySection(rule, sec.second, *values))
                            result.changes.push_back(std::string(RuleIniName) + " [" + sec.first + "]");
                    } catch (const FormatError& ex) {
                        problems.push_back(std::string(RuleIniName) + " [" + sec.first + "]: " + ex.what());
                    }
                }
            }
        }
    }

    for (const std::string& f : listFiles(folder)) {
        std::string name = fileName(f);
        if (!manifest->hasFile(name) && name != RuleIniName && name != ManifestName)
            result.ignored.push_back(name);
    }

    if (!problems.empty())
        throw EpmException("The graphical rule can't be deployed:\n\n• " + join(problems, "\n• "));
    result.textAfter = allText(rule);
    return result;
}

std::vector<std::string> stepFiles(const std::string& folder) {
    std::vector<std::string> out;
    auto m = readManifest(folder);
    if (!m) return out;
    std::vector<std::string> names;
    for (const auto& kv : m->files) names.push_back(kv.first);
    std::sort(names.begin(), names.end());
    for (const std::string& n : names) out.push_back(pathJoin(folder, n));
    return out;
}

} // namespace GraphicalRule
} // namespace cse
