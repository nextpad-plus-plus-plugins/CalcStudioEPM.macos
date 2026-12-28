// CalcStudioEPM.macos — mini XML DOM + EPM rule serializer. See CseXml.h.
#include "CseXml.h"
#include "CseUtil.h"

#include <cstdio>

namespace cse { namespace xml {

// ---------------------------------------------------------------- nodes

NodePtr Node::makeElement(const std::string& name) {
    auto n = std::make_shared<Node>();
    n->type = NodeType::Element;
    n->name = name;
    return n;
}
NodePtr Node::textNode(const std::string& text) {
    auto n = std::make_shared<Node>();
    n->type = NodeType::Text;
    n->text = text;
    return n;
}
NodePtr Node::cdata(const std::string& text) {
    auto n = std::make_shared<Node>();
    n->type = NodeType::CData;
    n->text = text;
    return n;
}
NodePtr Node::comment(const std::string& text) {
    auto n = std::make_shared<Node>();
    n->type = NodeType::Comment;
    n->text = text;
    return n;
}

NodePtr Node::element(const std::string& n) const {
    for (const NodePtr& k : kids)
        if (k->type == NodeType::Element && k->name == n) return k;
    return nullptr;
}
std::vector<NodePtr> Node::elements() const {
    std::vector<NodePtr> out;
    for (const NodePtr& k : kids)
        if (k->type == NodeType::Element) out.push_back(k);
    return out;
}
std::vector<NodePtr> Node::elements(const std::string& n) const {
    std::vector<NodePtr> out;
    for (const NodePtr& k : kids)
        if (k->type == NodeType::Element && k->name == n) out.push_back(k);
    return out;
}
static void collectDescendants(const Node* n, const std::string* name, std::vector<NodePtr>& out) {
    for (const NodePtr& k : n->kids) {
        if (k->type == NodeType::Element) {
            if (!name || k->name == *name) out.push_back(k);
            collectDescendants(k.get(), name, out);
        }
    }
}
std::vector<NodePtr> Node::descendants() const {
    std::vector<NodePtr> out;
    collectDescendants(this, nullptr, out);
    return out;
}
std::vector<NodePtr> Node::descendants(const std::string& n) const {
    std::vector<NodePtr> out;
    collectDescendants(this, &n, out);
    return out;
}
std::vector<NodePtr> Node::descendantsAndSelf() const {
    std::vector<NodePtr> out;
    out.push_back(std::const_pointer_cast<Node>(shared_from_this()));
    collectDescendants(this, nullptr, out);
    return out;
}
NodePtr Node::firstDescendant(const std::string& n) const {
    for (const NodePtr& k : kids) {
        if (k->type != NodeType::Element) continue;
        if (k->name == n) return k;
        if (NodePtr hit = k->firstDescendant(n)) return hit;
    }
    return nullptr;
}
NodePtr Node::firstDescendantNoCase(const std::string& n) const {
    for (const NodePtr& k : kids) {
        if (k->type != NodeType::Element) continue;
        if (ieq(k->name, n)) return k;
        if (NodePtr hit = k->firstDescendantNoCase(n)) return hit;
    }
    return nullptr;
}

const std::string* Node::attr(const std::string& n) const {
    for (const Attr& a : attrs)
        if (a.name == n) return &a.value;
    return nullptr;
}
std::string Node::attrOr(const std::string& n, const std::string& fallback) const {
    const std::string* v = attr(n);
    return v ? *v : fallback;
}
void Node::setAttr(const std::string& n, const std::string& v) {
    for (Attr& a : attrs)
        if (a.name == n) { a.value = v; return; }
    attrs.push_back({n, v});
}
void Node::removeAttr(const std::string& n) {
    for (size_t i = 0; i < attrs.size(); i++)
        if (attrs[i].name == n) { attrs.erase(attrs.begin() + (long)i); return; }
}

static void collectValue(const Node* n, std::string& out) {
    for (const NodePtr& k : n->kids) {
        if (k->type == NodeType::Text || k->type == NodeType::CData) out += k->text;
        else if (k->type == NodeType::Element) collectValue(k.get(), out);
    }
}
std::string Node::value() const {
    if (type != NodeType::Element) return text;
    std::string out;
    collectValue(this, out);
    return out;
}
void Node::setValue(const std::string& t) {
    // XElement.Value = "" keeps an empty XText node in XLinq, but RuleXmlWriter
    // only looks at Nodes().Count, and the Windows code never assigns "" on a
    // path that reaches it — an empty value stays an empty element here.
    removeNodes();
    if (!t.empty()) add(textNode(t));
}
bool Node::hasCData() const {
    for (const NodePtr& k : kids)
        if (k->type == NodeType::CData) return true;
    return false;
}
void Node::setElementValue(const std::string& n, const std::string& v) {
    if (NodePtr existing = element(n)) { existing->setValue(v); return; }
    NodePtr e = Node::makeElement(n);
    e->setValue(v);
    add(e);
}

void Node::add(const NodePtr& child) {
    child->parent = shared_from_this();
    kids.push_back(child);
}
void Node::addFirst(const NodePtr& child) {
    child->parent = shared_from_this();
    kids.insert(kids.begin(), child);
}
void Node::addAfterSelf(const NodePtr& sibling) {
    NodePtr p = parent.lock();
    if (!p) return;
    for (size_t i = 0; i < p->kids.size(); i++) {
        if (p->kids[i].get() == this) {
            sibling->parent = p;
            p->kids.insert(p->kids.begin() + (long)i + 1, sibling);
            return;
        }
    }
}
void Node::addBeforeSelf(const NodePtr& sibling) {
    NodePtr p = parent.lock();
    if (!p) return;
    for (size_t i = 0; i < p->kids.size(); i++) {
        if (p->kids[i].get() == this) {
            sibling->parent = p;
            p->kids.insert(p->kids.begin() + (long)i, sibling);
            return;
        }
    }
}
void Node::remove() {
    NodePtr p = parent.lock();
    if (!p) return;
    for (size_t i = 0; i < p->kids.size(); i++) {
        if (p->kids[i].get() == this) {
            p->kids.erase(p->kids.begin() + (long)i);
            parent.reset();
            return;
        }
    }
}
NodePtr Node::clone() const {
    auto n = std::make_shared<Node>();
    n->type = type;
    n->name = name;
    n->text = text;
    n->attrs = attrs;
    for (const NodePtr& k : kids) {
        NodePtr kc = k->clone();
        kc->parent = n;
        n->kids.push_back(kc);
    }
    return n;
}

// ---------------------------------------------------------------- parsing

namespace {

struct Parser {
    const std::string& s;
    size_t i = 0;
    ParseError err;

    explicit Parser(const std::string& text) : s(text) {}

    bool fail(const std::string& message) {
        if (err.ok) {
            err.ok = false;
            err.message = message + " (offset " + std::to_string(i) + ")";
        }
        return false;
    }
    bool atEnd() const { return i >= s.size(); }
    char peek() const { return i < s.size() ? s[i] : '\0'; }
    bool starts(const char* lit) const {
        size_t n = strlen(lit);
        return i + n <= s.size() && 0 == s.compare(i, n, lit);
    }
    void skipWs() {
        while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
    }

    static bool isNameChar(unsigned char c) {
        return isLetterOrDigitByte(c) || c == '_' || c == '-' || c == '.' || c == ':';
    }
    std::string readName() {
        size_t start = i;
        while (i < s.size() && isNameChar((unsigned char)s[i])) i++;
        return s.substr(start, i - start);
    }

    // Decode entities in s[start, end).
    std::string decode(size_t start, size_t end) {
        std::string out;
        out.reserve(end - start);
        for (size_t k = start; k < end; k++) {
            if (s[k] != '&') { out += s[k]; continue; }
            size_t semi = s.find(';', k + 1);
            if (semi == std::string::npos || semi - k > 12) { out += '&'; continue; }
            std::string ent = s.substr(k + 1, semi - k - 1);
            if (ent == "amp") out += '&';
            else if (ent == "lt") out += '<';
            else if (ent == "gt") out += '>';
            else if (ent == "quot") out += '"';
            else if (ent == "apos") out += '\'';
            else if (!ent.empty() && ent[0] == '#') {
                long cp = 0;
                bool okNum = false;
                if (ent.size() > 1 && (ent[1] == 'x' || ent[1] == 'X')) {
                    char* e = nullptr;
                    cp = strtol(ent.c_str() + 2, &e, 16);
                    okNum = e && *e == '\0' && e != ent.c_str() + 2;
                } else {
                    char* e = nullptr;
                    cp = strtol(ent.c_str() + 1, &e, 10);
                    okNum = e && *e == '\0' && e != ent.c_str() + 1;
                }
                if (!okNum || cp <= 0 || cp > 0x10FFFF) { out += '&'; continue; }
                // UTF-8 encode the code point.
                unsigned int c = (unsigned int)cp;
                if (c < 0x80) out += (char)c;
                else if (c < 0x800) {
                    out += (char)(0xC0 | (c >> 6));
                    out += (char)(0x80 | (c & 0x3F));
                } else if (c < 0x10000) {
                    out += (char)(0xE0 | (c >> 12));
                    out += (char)(0x80 | ((c >> 6) & 0x3F));
                    out += (char)(0x80 | (c & 0x3F));
                } else {
                    out += (char)(0xF0 | (c >> 18));
                    out += (char)(0x80 | ((c >> 12) & 0x3F));
                    out += (char)(0x80 | ((c >> 6) & 0x3F));
                    out += (char)(0x80 | (c & 0x3F));
                }
            } else { out += '&'; continue; }
            k = semi;
        }
        return out;
    }

    static bool whitespaceOnly(const std::string& t) {
        for (char c : t)
            if (c != ' ' && c != '\t' && c != '\r' && c != '\n') return false;
        return true;
    }

    // Parses misc items (decl, comments outside root, PIs, doctype) and the root element.
    NodePtr parseDocument(std::string& declarationOut) {
        while (!atEnd()) {
            skipWs();
            if (atEnd()) break;
            if (starts("<?")) {
                size_t close = s.find("?>", i + 2);
                if (close == std::string::npos) { fail("unterminated processing instruction"); return nullptr; }
                declarationOut = s.substr(i, close + 2 - i);
                i = close + 2;
                continue;
            }
            if (starts("<!--")) {
                size_t close = s.find("-->", i + 4);
                if (close == std::string::npos) { fail("unterminated comment"); return nullptr; }
                i = close + 3;
                continue;
            }
            if (starts("<!DOCTYPE") || starts("<!doctype")) {
                size_t close = s.find('>', i);
                if (close == std::string::npos) { fail("unterminated DOCTYPE"); return nullptr; }
                i = close + 1;
                continue;
            }
            if (peek() == '<') return parseElement();
            fail("content outside the root element");
            return nullptr;
        }
        fail("no root element");
        return nullptr;
    }

    NodePtr parseElement() {
        if (peek() != '<') { fail("expected '<'"); return nullptr; }
        i++;
        std::string name = readName();
        if (name.empty()) { fail("expected an element name"); return nullptr; }
        NodePtr el = Node::makeElement(name);

        // Attributes
        while (true) {
            skipWs();
            if (atEnd()) { fail("unterminated start tag"); return nullptr; }
            if (starts("/>")) { i += 2; return el; }
            if (peek() == '>') { i++; break; }
            std::string an = readName();
            if (an.empty()) { fail("expected an attribute name"); return nullptr; }
            skipWs();
            if (peek() != '=') { fail("expected '=' after attribute name"); return nullptr; }
            i++;
            skipWs();
            char q = peek();
            if (q != '"' && q != '\'') { fail("expected a quoted attribute value"); return nullptr; }
            i++;
            size_t start = i;
            while (i < s.size() && s[i] != q) i++;
            if (atEnd()) { fail("unterminated attribute value"); return nullptr; }
            el->attrs.push_back({an, decode(start, i)});
            i++;   // closing quote
        }

        // Content
        while (true) {
            if (atEnd()) { fail("unterminated element <" + name + ">"); return nullptr; }
            if (starts("</")) {
                i += 2;
                std::string closeName = readName();
                skipWs();
                if (peek() != '>') { fail("malformed end tag"); return nullptr; }
                i++;
                if (closeName != name) { fail("mismatched end tag </" + closeName + "> for <" + name + ">"); return nullptr; }
                return el;
            }
            if (starts("<![CDATA[")) {
                size_t close = s.find("]]>", i + 9);
                if (close == std::string::npos) { fail("unterminated CDATA"); return nullptr; }
                NodePtr c = Node::cdata(s.substr(i + 9, close - (i + 9)));
                c->parent = el;
                el->kids.push_back(c);
                i = close + 3;
                continue;
            }
            if (starts("<!--")) {
                size_t close = s.find("-->", i + 4);
                if (close == std::string::npos) { fail("unterminated comment"); return nullptr; }
                NodePtr c = Node::comment(s.substr(i + 4, close - (i + 4)));
                c->parent = el;
                el->kids.push_back(c);
                i = close + 3;
                continue;
            }
            if (starts("<?")) {
                size_t close = s.find("?>", i + 2);
                if (close == std::string::npos) { fail("unterminated processing instruction"); return nullptr; }
                i = close + 2;   // PIs inside content are dropped
                continue;
            }
            if (peek() == '<') {
                NodePtr child = parseElement();
                if (!child) return nullptr;
                child->parent = el;
                el->kids.push_back(child);
                continue;
            }
            // Text run
            size_t start = i;
            while (i < s.size() && s[i] != '<') i++;
            std::string raw = s.substr(start, i - start);
            std::string decoded = decode(start, start + raw.size());
            if (!whitespaceOnly(decoded))
                // XLinq normalizes nothing inside text; it drops only whitespace-only runs.
                {
                    NodePtr t = Node::textNode(decoded);
                    t->parent = el;
                    // Adjacent runs can only happen around CDATA/comments; keep them separate,
                    // matching XLinq's node list after parse.
                    el->kids.push_back(t);
                }
        }
    }
};

} // namespace

Document Document::parse(const std::string& xmlText, ParseError* err) {
    Document doc;
    Parser p(xmlText);
    doc.root = p.parseDocument(doc.declaration);
    if (doc.root) {
        p.skipWs();
        // trailing comments / whitespace allowed
        while (!p.atEnd() && p.starts("<!--")) {
            size_t close = xmlText.find("-->", p.i + 4);
            if (close == std::string::npos) break;
            p.i = close + 3;
            p.skipWs();
        }
    }
    if (!p.err.ok) doc.root = nullptr;
    if (err) *err = p.err;
    return doc;
}
NodePtr Document::parseFragment(const std::string& xmlText, ParseError* err) {
    Document d = parse(xmlText, err);
    return d.root;
}

// ---------------------------------------------------------------- compact serializer

std::string escapeText(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '&') out += "&amp;";
        else if (c == '<') out += "&lt;";
        else if (c == '>') out += "&gt;";
        else out += c;
    }
    return out;
}
std::string escapeAttr(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
        if (c == '&') out += "&amp;";
        else if (c == '<') out += "&lt;";
        else if (c == '>') out += "&gt;";
        else if (c == '"') out += "&quot;";
        else if (c == '\r') out += "&#xD;";
        else if (c == '\n') out += "&#xA;";
        else if (c == '\t') out += "&#x9;";
        else out += c;
    }
    return out;
}

static void writeCompact(const Node* n, std::string& out) {
    switch (n->type) {
        case NodeType::Text:
            out += escapeText(n->text);
            return;
        case NodeType::CData:
            out += "<![CDATA[";
            out += replaceAll(n->text, "]]>", "]]]]><![CDATA[>");
            out += "]]>";
            return;
        case NodeType::Comment:
            out += "<!--";
            out += n->text;
            out += "-->";
            return;
        case NodeType::Element:
            break;
    }
    out += '<';
    out += n->name;
    for (const Attr& a : n->attrs) {
        out += ' ';
        out += a.name;
        out += "=\"";
        out += escapeAttr(a.value);
        out += '"';
    }
    if (n->kids.empty()) { out += " />"; return; }   // XLinq writes "<x />"
    out += '>';
    for (const NodePtr& k : n->kids) writeCompact(k.get(), out);
    out += "</";
    out += n->name;
    out += '>';
}
std::string Node::toCompactString() const {
    std::string out;
    writeCompact(this, out);
    return out;
}

// ---------------------------------------------------------------- RuleXmlWriter

namespace rulewriter {

// Text the way EPM writes it: only '&' and '<' (plus the '>' of "]]>").
static std::string epmEscapeText(const std::string& s) {
    std::string out = replaceAll(replaceAll(s, "&", "&amp;"), "<", "&lt;");
    return replaceAll(out, "]]>", "]]&gt;");
}
static std::string epmEscapeAttr(const std::string& s) {
    return replaceAll(replaceAll(replaceAll(s, "&", "&amp;"), "<", "&lt;"), "\"", "&quot;");
}

static void writeNode(std::string& sb, const Node* node, int depth, bool indent, bool emptyAsPair);

static void writeElement(std::string& sb, const Node* el, int depth, bool indent, bool emptyAsPair) {
    sb += '<';
    sb += el->name;
    for (const Attr& a : el->attrs) {
        sb += ' ';
        sb += a.name;
        sb += "=\"";
        sb += epmEscapeAttr(a.value);
        sb += '"';
    }
    if (el->kids.empty()) {
        sb += emptyAsPair ? ("></" + el->name + ">") : "/>";
        return;
    }
    sb += '>';

    bool onlyElements = true;
    for (const NodePtr& k : el->kids)
        if (k->type != NodeType::Element && k->type != NodeType::Comment) { onlyElements = false; break; }

    if (indent && onlyElements) {
        for (const NodePtr& k : el->kids) {
            sb += '\n';
            sb.append((size_t)(2 * (depth + 1)), ' ');
            writeNode(sb, k.get(), depth + 1, indent, emptyAsPair);
        }
        sb += '\n';
        sb.append((size_t)(2 * depth), ' ');
    } else {
        for (const NodePtr& k : el->kids)
            writeNode(sb, k.get(), depth, /*indent*/ false, emptyAsPair);
    }
    sb += "</";
    sb += el->name;
    sb += '>';
}

static void writeNode(std::string& sb, const Node* node, int depth, bool indent, bool emptyAsPair) {
    switch (node->type) {
        case NodeType::Element:
            writeElement(sb, node, depth, indent, emptyAsPair);
            break;
        case NodeType::CData:
            sb += "<![CDATA[";
            sb += replaceAll(node->text, "]]>", "]]]]><![CDATA[>");
            sb += "]]>";
            break;
        case NodeType::Text:
            sb += epmEscapeText(node->text);
            break;
        case NodeType::Comment:
            sb += "<!--";
            sb += node->text;
            sb += "-->";
            break;
    }
}

static std::string write(const NodePtr& root, bool indent, bool emptyAsPair) {
    std::string sb;
    if (root) writeElement(sb, root.get(), 0, indent, emptyAsPair);
    return sb;
}

std::string calc(const NodePtr& root) {
    return "<?xml version = '1.0' encoding = 'UTF-8'?>\n" + write(root, /*indent*/ false, /*emptyAsPair*/ false);
}
std::string hp(const NodePtr& root) {
    return "<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n" + write(root, /*indent*/ true, /*emptyAsPair*/ true);
}
std::string calc(const Document& doc) { return calc(doc.root); }
std::string hp(const Document& doc) { return hp(doc.root); }

} // namespace rulewriter

}} // namespace cse::xml
