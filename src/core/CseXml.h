// CalcStudioEPM.macos — a small XML DOM with System.Xml.Linq semantics, plus the
// byte-exact EPM serializer (the port of Epm/RuleXmlWriter.cs).
//
// Scope: exactly what the EPM artifact XML needs — elements with attributes
// (document order preserved), text with entity decoding, CDATA kept as its own
// node kind, comments, no namespaces. Whitespace-only text nodes between
// markup are dropped, matching XDocument.Parse's default (LoadOptions.None),
// which the Windows code relies on for its "onlyElements" indentation rule.
#pragma once

#include <memory>
#include <string>
#include <vector>
#include <functional>
#include <optional>

namespace cse { namespace xml {

enum class NodeType { Element, Text, CData, Comment };

struct Node;
using NodePtr = std::shared_ptr<Node>;

struct Attr {
    std::string name;
    std::string value;
};

struct ParseError {
    bool ok = true;
    std::string message;
    operator bool() const { return ok; }
};

struct Node : std::enable_shared_from_this<Node> {
    NodeType type = NodeType::Element;
    std::string name;             // Element: local name
    std::string text;             // Text / CData / Comment: decoded content
    std::vector<Attr> attrs;      // Element only, in document order
    std::vector<NodePtr> kids;    // Element only, in document order
    std::weak_ptr<Node> parent;

    static NodePtr makeElement(const std::string& name);
    static NodePtr textNode(const std::string& text);
    static NodePtr cdata(const std::string& text);
    static NodePtr comment(const std::string& text);

    bool isElement() const { return type == NodeType::Element; }

    // ---- navigation (XElement style; name matches are ordinal, exact) ----
    NodePtr element(const std::string& name) const;              // first child element with name
    std::vector<NodePtr> elements() const;                       // child elements
    std::vector<NodePtr> elements(const std::string& name) const;
    std::vector<NodePtr> descendants() const;                    // all descendant elements (not self)
    std::vector<NodePtr> descendants(const std::string& name) const;
    std::vector<NodePtr> descendantsAndSelf() const;
    NodePtr firstDescendant(const std::string& name) const;      // Descendants(name).FirstOrDefault()
    // First descendant element whose name matches case-insensitively (FindScriptElement).
    NodePtr firstDescendantNoCase(const std::string& name) const;
    NodePtr parentNode() const { return parent.lock(); }

    // ---- attributes ----
    const std::string* attr(const std::string& name) const;      // null when absent
    std::string attrOr(const std::string& name, const std::string& fallback = "") const;
    void setAttr(const std::string& name, const std::string& value);   // keeps position; appends when new
    void removeAttr(const std::string& name);
    void removeAttributes() { attrs.clear(); }

    // ---- content ----
    // XElement.Value: every descendant Text/CData node's content, concatenated.
    std::string value() const;
    // XElement.Value setter: all nodes replaced by one text node (empty: none).
    void setValue(const std::string& text);
    bool hasCData() const;                                       // Nodes().OfType<XCData>().Any()
    void removeNodes() { for (auto& k : kids) k->parent.reset(); kids.clear(); }
    // SetElementValue(name, v): first child element's value set (created at the end when missing).
    void setElementValue(const std::string& name, const std::string& v);

    // ---- structure edits ----
    void add(const NodePtr& child);                              // append
    void addFirst(const NodePtr& child);
    void addAfterSelf(const NodePtr& sibling);                   // requires a parent
    void addBeforeSelf(const NodePtr& sibling);
    void remove();                                               // detach from parent
    NodePtr clone() const;                                       // new XElement(other): deep copy

    // ---- serialization ----
    // XElement.ToString(SaveOptions.DisableFormatting): compact, self-consistent.
    std::string toCompactString() const;
};

struct Document {
    NodePtr root;        // the root element (null when parse failed)
    std::string declaration;   // raw "<?xml …?>" text, without brackets' content changes (informational)

    static Document parse(const std::string& xmlText, ParseError* err = nullptr);
    // XElement.Parse: a single element fragment.
    static NodePtr parseFragment(const std::string& xmlText, ParseError* err = nullptr);
};

// Entity escaping used by the compact serializer.
std::string escapeText(const std::string& s);     // & < >
std::string escapeAttr(const std::string& s);     // & < > "

// ---------------------------------------------------------------- RuleXmlWriter
// Writes rule XML byte-for-byte the way EPM does (see Epm/RuleXmlWriter.cs):
//   calc(): "<?xml version = '1.0' encoding = 'UTF-8'?>\n" + one line, <x/> empties,
//           text with only '&' and '<' (plus "]]>") escaped.
//   hp():   "<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\n" + 2-space indent, "\n"
//           breaks, <x></x> empties, CDATA kept. Neither ends with a newline.
namespace rulewriter {
std::string calc(const Document& doc);
std::string hp(const Document& doc);
std::string calc(const NodePtr& root);
std::string hp(const NodePtr& root);
}

}} // namespace cse::xml
