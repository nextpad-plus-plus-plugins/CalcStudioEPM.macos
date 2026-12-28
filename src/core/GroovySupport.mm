// Port of the Groovy validation side. Section order: GroovyApi.cs,
// GroovyTypeInference.cs, GroovyLexer.cs, GroovyChecks.cs, GroovyValidator.cs.
#include "GroovySupport.h"
#include "ConfigStore.h"

#include <algorithm>

namespace cse {

using json::JValue;
using json::JPtr;

// ---------------------------------------------------------------- GroovyApi.cs

static std::string g_groovyApiPath;

void GroovyApi::setResourcePath(const std::string& jsonPath) { g_groovyApiPath = jsonPath; }

const GroovyApi& GroovyApi::instance() {
    static GroovyApi* api = []() {
        auto* a = new GroovyApi();
        auto text = readFile(g_groovyApiPath);
        if (text) {
            bool ok = false;
            JPtr root = JValue::parse(*text, &ok);
            if (ok && root && root->isObject()) {
                if (JPtr bindings = root->get("bindings"); bindings && bindings->isObject())
                    for (const auto& kv : bindings->obj)
                        if (kv.second && kv.second->isString()) a->bindings[kv.first] = kv.second->s;
                if (JPtr types = root->get("types"); types && types->isObject())
                    for (const auto& kv : types->obj) {
                        if (!kv.second || !kv.second->isObject()) continue;
                        TypeInfo t;
                        t.name = kv.first;
                        if (const std::string* s = kv.second->getString("package")) t.package = *s;
                        if (const std::string* s = kv.second->getString("kind")) t.kind = *s;
                        if (JPtr parents = kv.second->get("parents"); parents && parents->isArray())
                            for (const JPtr& p : parents->arr)
                                if (p && p->isString()) t.parents.push_back(p->s);
                        if (JPtr methods = kv.second->get("methods"); methods && methods->isArray())
                            for (const JPtr& m : methods->arr) {
                                if (!m || !m->isObject()) continue;
                                Method method;
                                if (const std::string* s = m->getString("name")) method.name = *s;
                                if (const std::string* s = m->getString("params")) method.params = *s;
                                if (const std::string* s = m->getString("returns")) method.returns = *s;
                                if (JPtr b = m->get("static"); b && b->type == json::JType::Bool) method.isStatic = b->b;
                                if (JPtr b = m->get("deprecated"); b && b->type == json::JType::Bool) method.deprecated = b->b;
                                t.methods.push_back(std::move(method));
                            }
                        if (JPtr constants = kv.second->get("constants"); constants && constants->isArray())
                            for (const JPtr& c : constants->arr)
                                if (c && c->isString()) t.constants.push_back(c->s);
                        a->types[kv.first] = std::move(t);
                    }
            }
        }
        return a;
    }();
    return *api;
}

std::string GroovyApi::baseName(const std::string& typeName) {
    std::string t = trim(typeName);
    size_t lt = t.find('<');
    if (lt != std::string::npos) t = t.substr(0, lt);
    t = replaceAll(replaceAll(t, "[]", ""), "...", "");
    return trim(t);
}

const GroovyApi::TypeInfo* GroovyApi::find(const std::string& typeName) const {
    if (trim(typeName).empty()) return nullptr;
    std::string t = baseName(typeName);
    auto it = types.find(t);
    if (it != types.end()) return &it->second;
    for (const auto& kv : types)
        if (endsWith(kv.first, "." + t)) return &kv.second;
    return nullptr;
}

std::string GroovyApi::elementType(const std::string& typeName) {
    std::string t = trim(typeName);
    size_t lt = t.find('<'), gt = t.rfind('>');
    if (lt == std::string::npos || gt == std::string::npos || gt < lt)
        return endsWith(t, "[]") ? t.substr(0, t.size() - 2) : "";
    std::string inner = trim(t.substr(lt + 1, gt - lt - 1));
    if (inner.find(',') != std::string::npos) return "";
    inner = replaceAll(replaceAll(inner, "? extends ", ""), "? super ", "");
    return trim(inner);
}

std::vector<const GroovyApi::Method*> GroovyApi::allMethods(const TypeInfo* t) const {
    std::vector<const Method*> out;
    std::set<std::string> seen, visited;
    std::vector<const TypeInfo*> queue;
    if (t) queue.push_back(t);
    while (!queue.empty()) {
        const TypeInfo* cur = queue.front();
        queue.erase(queue.begin());
        if (!visited.insert(cur->name).second) continue;
        for (const Method& m : cur->methods)
            if (seen.insert(m.name + m.params).second) out.push_back(&m);
        for (const std::string& p : cur->parents)
            if (const TypeInfo* pt = find(p)) queue.push_back(pt);
    }
    return out;
}

std::string GroovyApi::propertyOf(const Method& m) {
    if (m.params != "()" || m.returns == "void") return "";
    const std::string& n = m.name;
    if (n.size() > 3 && startsWith(n, "get") && isupper((unsigned char)n[3]))
        return std::string(1, (char)tolower((unsigned char)n[3])) + n.substr(4);
    if (n.size() > 2 && startsWith(n, "is") && isupper((unsigned char)n[2]) &&
        (m.returns == "boolean" || m.returns == "Boolean"))
        return std::string(1, (char)tolower((unsigned char)n[2])) + n.substr(3);
    return "";
}

std::string GroovyApi::memberType(const TypeInfo* receiver, const std::string& member, bool isCall) const {
    if (!receiver) return "";
    std::vector<const Method*> all = allMethods(receiver);
    std::map<std::string, int> returnCounts;
    std::vector<std::string> order;
    for (const Method* m : all) {
        bool matches = isCall ? m->name == member : propertyOf(*m) == member;
        if (!matches) continue;
        if (!returnCounts.count(m->returns)) order.push_back(m->returns);
        returnCounts[m->returns]++;
    }
    if (!order.empty()) {
        std::string best = order[0];
        for (const std::string& r : order)
            if (returnCounts[r] > returnCounts[best]) best = r;
        return best;
    }
    if (!isCall && receiver->hasConstant(member)) return receiver->name;
    return "";
}

std::vector<std::string> GroovyApi::allMethodNames() const {
    std::set<std::string> seen;
    std::vector<std::string> out;
    for (const auto& kv : types)
        for (const Method& m : kv.second.methods)
            if (seen.insert(m.name).second) out.push_back(m.name);
    return out;
}

// ---------------------------------------------------------------- GroovyTypeInference.cs

namespace GroovyTypeInference {

std::vector<Segment> parseChain(const std::string& text) {
    std::vector<Segment> segs;
    long i = (long)text.size() - 1;
    while (true) {
        bool call = false;
        if (i >= 0 && text[(size_t)i] == ')') {
            i = matchOpen(text, i, '(', ')');
            if (i < 0) return {};
            i--;
            call = true;
        } else if (i >= 0 && text[(size_t)i] == ']') {
            return {};
        }
        long end = i;
        while (i >= 0 && (isLetterOrDigitByte((unsigned char)text[(size_t)i]) ||
                          text[(size_t)i] == '_' || text[(size_t)i] == '$'))
            i--;
        std::string name = text.substr((size_t)(i + 1), (size_t)(end - i));
        if (name.empty() || isAsciiDigit((unsigned char)name[0])) return {};
        segs.insert(segs.begin(), {name, call});

        long j = i;
        while (j >= 0 && (text[(size_t)j] == ' ' || text[(size_t)j] == '\t')) j--;
        if (j >= 0 && text[(size_t)j] == '.') {
            i = j - 1;
            if (i >= 0 && text[(size_t)i] == '?') i--;
            while (i >= 0 && isspace((unsigned char)text[(size_t)i])) i--;
            continue;
        }
        return segs;
    }
}

long matchOpen(const std::string& s, long close, char open, char closer) {
    int depth = 0;
    char quote = '\0';
    for (long i = close; i >= 0; i--) {
        char c = s[(size_t)i];
        if (quote != '\0') {
            if (c == quote && (i == 0 || s[(size_t)i - 1] != '\\')) quote = '\0';
            continue;
        }
        if (c == '"' || c == '\'') {
            quote = c;
            continue;
        }
        if (c == closer) depth++;
        else if (c == open && --depth == 0) return i;
    }
    return -1;
}

bool isLocalName(const std::string& name, const std::string& context) {
    std::string escaped;
    for (char c : name) {
        if (!isLetterOrDigitByte((unsigned char)c) && c != '_') escaped += '\\';
        escaped += c;
    }
    return rxIsMatch(context, "\\b(?:def|var|final|[A-Z][\\w.]*(?:<[^>]*>)?)\\s+" + escaped + "\\s*[=;,)]");
}

static std::string localType(const std::string& name, const std::string& context,
                             const GroovyApi& api, int depth);

std::string resolveChain(const std::vector<Segment>& chain, const std::string& context,
                         const GroovyApi& api, int depth) {
    if (chain.empty() || depth > 4) return "";
    const Segment& head = chain[0];
    std::string type;
    if (!head.call) {
        type = localType(head.name, context, api, depth);
        if (type.empty()) {
            auto bit = api.bindings.find(head.name);
            if (bit != api.bindings.end()) type = bit->second;
            else if (api.find(head.name) && isupper((unsigned char)head.name[0]))
                type = api.find(head.name)->name;
        }
    }
    for (size_t k = 1; k < chain.size() && !type.empty(); k++)
        type = api.memberType(api.find(type), chain[k].name, chain[k].call);
    return type;
}

static std::string localType(const std::string& name, const std::string& context,
                             const GroovyApi& api, int depth) {
    std::string n;
    for (char c : name) {
        if (!isLetterOrDigitByte((unsigned char)c) && c != '_') n += '\\';
        n += c;
    }

    // Typed: Cube cube = …, DataGrid.DataCell cell ->, (Member m)
    {
        auto matches = rxMatches(context,
            "(?<![\\w.])([A-Z][\\w]*(?:\\.[A-Z]\\w*)*)(?:<[^<>]*(?:<[^<>]*>)?[^<>]*>)?(?:\\[\\])?\\s+" + n +
            "\\s*(?:=|;|,|\\)|->|:|$)", rxMultiline);
        if (!matches.empty()) {
            const RxMatch& typed = matches.back();
            if (api.find(typed.str(1))) return api.find(typed.str(1))->name;
            if (typed.str(1) != "String") return typed.str(1);
        }
    }

    // def x = <expression>
    {
        auto matches = rxMatches(context, "\\b(?:def|var|final)\\s+" + n + "\\s*=\\s*([^;\\n]+)");
        if (!matches.empty()) {
            const RxMatch& def = matches.back();
            std::string rhs = trim(trimEnd(trim(def.str(1)), ";"));
            return resolveChain(parseChain(rhs), context.substr(0, (size_t)def.pos()), api, depth + 1);
        }
    }

    // Closure parameter: receiver.each { x -> … }, or it
    {
        std::string pattern = name == "it"
            ? "\\.(each|eachWithIndex|find|findAll|collect|any|every|forEach|sort)\\s*\\{(?![^{}]*->)"
            : "\\.(each|eachWithIndex|find|findAll|collect|any|every|forEach|sort)\\s*\\{\\s*(?:[\\w.]+\\s+)?" + n +
              "\\s*(?:,\\s*\\w+\\s*)?->";
        auto matches = rxMatches(context, pattern);
        if (!matches.empty()) {
            const RxMatch& closure = matches.back();
            std::string before = context.substr(0, (size_t)closure.pos());
            std::string receiverType = resolveChain(parseChain(before), before, api, depth + 1);
            if (receiverType.empty()) return "";
            if (GroovyApi::baseName(receiverType) == "GridIterator") return "DataGrid.DataCell";
            return GroovyApi::elementType(receiverType);
        }
    }
    return "";
}

} // namespace GroovyTypeInference

// ---------------------------------------------------------------- GroovyLexer.cs

namespace {

enum class TokKind { Ident, Keyword, Number, String, Op, Newline };

struct Tok {
    TokKind kind;
    std::string text;
    long pos;
    bool inString = false;
};

// Case-SENSITIVE, like the C# HashSet<string> (IF is an identifier, if a keyword).
const std::set<std::string>& groovyKeywords() {
    static const std::set<std::string> s{
        "abstract", "as", "assert", "boolean", "break", "byte", "case", "catch", "char", "class",
        "const", "continue", "def", "default", "do", "double", "else", "enum", "extends", "false",
        "final", "finally", "float", "for", "goto", "if", "implements", "import", "in", "instanceof",
        "int", "interface", "long", "native", "new", "null", "package", "private", "protected",
        "public", "short", "static", "strictfp", "super", "switch", "synchronized", "this",
        "throw", "throws", "trait", "transient", "true", "try", "var", "void", "volatile", "while",
    };
    return s;
}

struct GroovyLexer {
    std::vector<Tok> tokens;
    std::vector<ValidationIssue> issues;
    std::string codeOnly;

    static GroovyLexer run(const std::string& script) {
        GroovyLexer lexer;
        lexer._s = script;
        lexer.codeOnly = script;
        lexer.lex(0, (long)script.size(), false);
        return lexer;
    }

private:
    std::string _s;

    void blank(long from, long to) {
        for (long k = std::max(0L, from); k < std::min(to, (long)codeOnly.size()); k++)
            if (codeOnly[(size_t)k] != '\n') codeOnly[(size_t)k] = ' ';
    }
    void add(TokKind kind, const std::string& text, long pos, bool inString) {
        tokens.push_back({kind, text, pos, inString});
    }
    void issue(const std::string& rule, long pos, const std::string& message) {
        ValidationIssue i;
        i.ruleId = rule;
        i.pos = pos;
        i.message = message;
        issues.push_back(i);
    }

    bool regexAllowedHere() const {
        if (tokens.empty()) return true;
        const Tok& t = tokens.back();
        if (t.kind == TokKind::Newline) return true;
        if (t.kind == TokKind::Ident || t.kind == TokKind::Number || t.kind == TokKind::String) return false;
        if (t.kind == TokKind::Keyword)
            return t.text != "this" && t.text != "super" && t.text != "true" &&
                   t.text != "false" && t.text != "null";
        return t.text != ")" && t.text != "]" && t.text != "}" && t.text != "++" && t.text != "--";
    }

    long matchingBrace(long open, long end) const {
        int depth = 0;
        for (long k = open; k < end; k++) {
            char c = _s[(size_t)k];
            if (c == '\\') { k++; continue; }
            if (c == '{') depth++;
            else if (c == '}' && --depth == 0) return k;
            else if (c == '\'' || c == '"') {
                for (k++; k < end && _s[(size_t)k] != c; k++)
                    if (_s[(size_t)k] == '\\') k++;
            }
        }
        return -1;
    }

    long lexQuoted(long i, long end, bool inString) {
        char q = _s[(size_t)i];
        bool triple = i + 2 < end && _s[(size_t)i + 1] == q && _s[(size_t)i + 2] == q;
        bool interpolates = q == '"';
        long start = i;
        add(TokKind::String, std::string(1, q), start, inString);
        i += triple ? 3 : 1;

        while (true) {
            if (i >= end) {
                issue("syntax.unterminated-string", start,
                      std::string("This string starting with ") + (triple ? std::string(3, q) : std::string(1, q)) +
                      " is never closed.");
                return end;
            }
            char c = _s[(size_t)i];
            if (c == '\\') { i += 2; continue; }
            if (!triple && c == '\n') {
                issue("syntax.unterminated-string", start,
                      std::string("This string starting with ") + q + " is not closed before the end of the line.");
                return i;
            }
            if (c == q && (!triple || (i + 2 < end && _s[(size_t)i + 1] == q && _s[(size_t)i + 2] == q)))
                return i + (triple ? 3 : 1);

            if (interpolates && c == '$' && i + 1 < end) {
                char n = _s[(size_t)i + 1];
                if (n == '{') {
                    long close = matchingBrace(i + 1, end);
                    if (close < 0) {
                        issue("syntax.unterminated-string", i, "This ${…} inside a string is never closed with }.");
                        return end;
                    }
                    lex(i + 2, close, true);
                    i = close + 1;
                    continue;
                }
                if (isLetterByte((unsigned char)n) || n == '_') {
                    long s0 = i + 1, k = s0;
                    while (k < end && (isLetterOrDigitByte((unsigned char)_s[(size_t)k]) || _s[(size_t)k] == '_')) k++;
                    add(TokKind::Ident, _s.substr((size_t)s0, (size_t)(k - s0)), s0, true);
                    i = k;
                    continue;
                }
            }
            i++;
        }
    }

    long lexSlashy(long i, long end, bool inString) {
        for (long k = i + 1; k < end; k++) {
            if (_s[(size_t)k] == '\\') { k++; continue; }
            if (_s[(size_t)k] == '\n') return -1;
            if (_s[(size_t)k] == '/') {
                if (k == i + 1) return -1;
                add(TokKind::String, "/", i, inString);
                return k + 1;
            }
        }
        return -1;
    }

    long lexDollarSlashy(long i, long end, bool inString) {
        size_t close = _s.find("/$", (size_t)i + 2);
        if (close == std::string::npos || (long)close >= end) {
            issue("syntax.unterminated-string", i, "This $/ string is never closed with /$.");
            return end;
        }
        add(TokKind::String, "$/", i, inString);
        return (long)close + 2;
    }

    void lex(long start, long end, bool inString) {
        static const char* multiCharOps[] = {
            "==~", "<=>", "...", "..<", "===", "!==", "**=", "<<=", ">>=", "?.@",
            "?.", "*.", ".&", ".@", "::", "->", "==", "!=", "<=", ">=", "&&", "||", "++", "--",
            "+=", "-=", "*=", "/=", "%=", "**", "<<", "?:", "=~", "..", "&=", "|=", "^=",
        };
        long i = start;
        while (i < end) {
            char c = _s[(size_t)i];
            char n = i + 1 < end ? _s[(size_t)i + 1] : '\0';

            if (c == '\n') {
                add(TokKind::Newline, "\n", i, inString);
                i++;
                continue;
            }
            if (c == ' ' || c == '\t' || c == '\r' || c == '\f' || c == '\v') { i++; continue; }

            if (c == '/' && n == '/') {
                long s0 = i;
                while (i < end && _s[(size_t)i] != '\n') i++;
                blank(s0, i);
                continue;
            }
            if (c == '/' && n == '*') {
                size_t closePos = _s.find("*/", (size_t)i + 2);
                if (closePos == std::string::npos || (long)closePos + 2 > end) {
                    issue("syntax.unterminated-comment", i, "This /* comment is never closed with */.");
                    blank(i, end);
                    return;
                }
                long close = (long)closePos;
                for (long k = i; k < close; k++)
                    if (_s[(size_t)k] == '\n') add(TokKind::Newline, "\n", k, inString);
                blank(i, close + 2);
                i = close + 2;
                continue;
            }
            if (c == '#' && n == '!' && i == 0) {
                while (i < end && _s[(size_t)i] != '\n') i++;
                continue;
            }

            if (c == '\'' || c == '"') {
                long s0 = i;
                i = lexQuoted(i, end, inString);
                blank(s0, i);
                continue;
            }
            if (c == '$' && n == '/') {
                long s0 = i;
                i = lexDollarSlashy(i, end, inString);
                blank(s0, i);
                continue;
            }
            if (c == '/' && regexAllowedHere()) {
                long after = lexSlashy(i, end, inString);
                if (after > 0) {
                    blank(i, after);
                    i = after;
                    continue;
                }
            }

            if (isLetterByte((unsigned char)c) || c == '_' || c == '$') {
                long s0 = i;
                while (i < end && (isLetterOrDigitByte((unsigned char)_s[(size_t)i]) ||
                                   _s[(size_t)i] == '_' || _s[(size_t)i] == '$'))
                    i++;
                std::string word = _s.substr((size_t)s0, (size_t)(i - s0));
                add(groovyKeywords().count(word) ? TokKind::Keyword : TokKind::Ident, word, s0, inString);
                continue;
            }

            if (isAsciiDigit((unsigned char)c) || (c == '.' && isAsciiDigit((unsigned char)n))) {
                long s0 = i;
                i++;
                while (i < end) {
                    char x = _s[(size_t)i];
                    if (isLetterOrDigitByte((unsigned char)x) || x == '_') { i++; continue; }
                    if (x == '.' && i + 1 < end && isAsciiDigit((unsigned char)_s[(size_t)i + 1])) { i++; continue; }
                    if ((x == '+' || x == '-') && i > 0 && (_s[(size_t)i - 1] == 'e' || _s[(size_t)i - 1] == 'E')) {
                        i++;
                        continue;
                    }
                    break;
                }
                add(TokKind::Number, _s.substr((size_t)s0, (size_t)(i - s0)), s0, inString);
                continue;
            }

            std::string op;
            for (const char* candidate : multiCharOps) {
                size_t len = strlen(candidate);
                if ((size_t)i + len <= (size_t)end && 0 == _s.compare((size_t)i, len, candidate)) {
                    op = candidate;
                    break;
                }
            }
            if (op.empty()) op = std::string(1, c);
            add(TokKind::Op, op, i, inString);
            i += (long)op.size();
        }
    }
};

bool isOpTok(const Tok& t, const char* op) { return t.kind == TokKind::Op && t.text == op; }

ValidationIssue gIssue(const std::string& rule, long pos, const std::string& message) {
    ValidationIssue i;
    i.ruleId = rule;
    i.pos = pos;
    i.message = message;
    return i;
}

// ---------------------------------------------------------------- GroovyValidator.CheckBrackets

void checkGroovyBrackets(const std::vector<Tok>& toks, std::vector<ValidationIssue>& issues) {
    std::vector<const Tok*> stack;
    auto closer = [](const std::string& open) {
        return open == "(" ? ")" : open == "[" ? "]" : "}";
    };
    for (const Tok& t : toks) {
        if (t.kind != TokKind::Op) continue;
        if (t.text == "(" || t.text == "[" || t.text == "{") {
            stack.push_back(&t);
            continue;
        }
        if (t.text != ")" && t.text != "]" && t.text != "}") continue;
        std::string open = t.text == ")" ? "(" : t.text == "]" ? "[" : "{";
        if (!stack.empty() && stack.back()->text == open) {
            stack.pop_back();
            continue;
        }
        bool anywhere = false;
        for (const Tok* s : stack)
            if (s->text == open) anywhere = true;
        if (anywhere) {
            while (stack.back()->text != open) {
                const Tok* unclosed = stack.back();
                stack.pop_back();
                issues.push_back(gIssue("syntax.unbalanced-brackets", unclosed->pos,
                    "'" + unclosed->text + "' is never closed (expected '" + closer(unclosed->text) +
                    "' before this '" + t.text + "')."));
            }
            stack.pop_back();
        } else {
            issues.push_back(gIssue("syntax.unbalanced-brackets", t.pos,
                "'" + t.text + "' has no matching '" + open + "'."));
        }
    }
    for (const Tok* unclosed : stack)
        issues.push_back(gIssue("syntax.unbalanced-brackets", unclosed->pos,
            "'" + unclosed->text + "' is never closed with '" + closer(unclosed->text) + "'."));
}

// ---------------------------------------------------------------- GroovyValidator.NameChecker

const std::set<std::string>& primitiveTypes() {
    static const std::set<std::string> s{"int", "long", "double", "float", "boolean", "char", "byte", "short", "void"};
    return s;
}
const std::set<std::string>& memberAccessOps() {
    static const std::set<std::string> s{".", "?.", "*.", ".&", ".@", "?.@", "::"};
    return s;
}
const std::set<std::string>& modifiers() {
    static const std::set<std::string> s{"public", "private", "protected", "static", "final",
                                         "synchronized", "abstract", "transient", "volatile"};
    return s;
}

class NameChecker {
public:
    NameChecker(const std::vector<Tok>& all, const GroovyValidationConfig& cfg,
                std::vector<ValidationIssue>& issues)
        : _cfg(cfg), _issues(issues) {
        bool newLine = true;
        for (const Tok& tok : all) {
            if (tok.kind == TokKind::Newline) {
                newLine = true;
                continue;
            }
            _t.push_back(tok);
            _lineStart.push_back(newLine);
            newLine = false;
        }
        for (const std::string& g : cfg.knownGlobals) _globals.insert(g);
        for (const std::string& f : cfg.knownFunctions) _functions.insert(f);
    }

    void run() {
        findMethods();
        _scopes.push_back(Scope{});

        for (long i = 0; i < (long)_t.size(); i++) {
            const Tok& tok = _t[(size_t)i];

            if (tok.kind == TokKind::Op && tok.text == "{" && !tok.inString) {
                openScope(i);
                continue;
            }
            if (tok.kind == TokKind::Op && tok.text == "}" && !tok.inString) {
                if (_scopes.size() > 1) _scopes.pop_back();
                continue;
            }

            if (tok.kind == TokKind::Keyword) {
                if (tok.text == "import" || tok.text == "package") {
                    while (i + 1 < (long)_t.size() && !_lineStart[(size_t)i + 1] && _t[(size_t)i + 1].text != ";") i++;
                    continue;
                }
                if (tok.text == "class" || tok.text == "interface" || tok.text == "enum" || tok.text == "trait") {
                    _nextBraceIsClass = true;
                    if (is(i + 1, TokKind::Ident)) {
                        _globals.insert(_t[(size_t)i + 1].text);
                        _declSites.insert(i + 1);
                    }
                    continue;
                }
                if (tok.text == "def" || tok.text == "var" || tok.text == "final") {
                    declareAfterDef(i);
                    continue;
                }
                if (primitiveTypes().count(tok.text)) declareTyped(i);
                continue;
            }

            if (tok.kind != TokKind::Ident) continue;

            if (!tok.inString && isupper((unsigned char)tok.text[0])) {
                declareTyped(i);
                continue;
            }
            if (_declSites.count(i)) continue;
            checkReference(i);
        }
    }

private:
    struct Scope {
        std::set<std::string> names{"it"};
        bool isMethod = false;
        bool isClass = false;
    };

    std::vector<Tok> _t;
    std::vector<bool> _lineStart;
    const GroovyValidationConfig& _cfg;
    std::vector<ValidationIssue>& _issues;
    std::set<std::string> _globals, _functions, _reported;
    std::map<long, std::vector<std::string>> _methodParams;
    std::set<long> _declSites;
    std::vector<Scope> _scopes;
    bool _nextBraceIsClass = false;

    bool is(long k, TokKind kind) const {
        return k >= 0 && k < (long)_t.size() && _t[(size_t)k].kind == kind;
    }
    bool isOp(long k, const char* op) const {
        return k >= 0 && k < (long)_t.size() && _t[(size_t)k].kind == TokKind::Op && _t[(size_t)k].text == op;
    }
    bool isMemberAccess(long k) const {
        return k >= 0 && k < (long)_t.size() && _t[(size_t)k].kind == TokKind::Op &&
               memberAccessOps().count(_t[(size_t)k].text) > 0;
    }
    long matchParen(long open) const {
        int depth = 0;
        for (long k = open; k < (long)_t.size(); k++) {
            if (isOp(k, "(")) depth++;
            else if (isOp(k, ")") && --depth == 0) return k;
        }
        return -1;
    }

    void findMethods() {
        for (long i = 0; i + 1 < (long)_t.size(); i++) {
            if (!is(i, TokKind::Ident) || !isOp(i + 1, "(")) continue;
            long prev = i - 1;
            bool typed = prev >= 0 &&
                ((_t[(size_t)prev].kind == TokKind::Keyword &&
                  (_t[(size_t)prev].text == "def" || primitiveTypes().count(_t[(size_t)prev].text) ||
                   modifiers().count(_t[(size_t)prev].text))) ||
                 (_t[(size_t)prev].kind == TokKind::Ident && isupper((unsigned char)_t[(size_t)prev].text[0]) &&
                  !isMemberAccess(prev - 1)) ||
                 isOp(prev, ">") || isOp(prev, "]"));
            if (!typed) continue;

            long close = matchParen(i + 1);
            if (close < 0) continue;
            long body = close + 1;
            if (is(body, TokKind::Keyword) && _t[(size_t)body].text == "throws")
                while (body < (long)_t.size() && !isOp(body, "{")) body++;
            if (!isOp(body, "{")) continue;

            _functions.insert(_t[(size_t)i].text);
            _declSites.insert(i);

            std::vector<std::string> names;
            int depth = 0;
            for (long k = i + 2; k < close; k++) {
                if (isOp(k, "(") || isOp(k, "[") || isOp(k, "{") || isOp(k, "<")) depth++;
                else if (isOp(k, ")") || isOp(k, "]") || isOp(k, "}") || isOp(k, ">")) depth--;
                else if (depth == 0 && is(k, TokKind::Ident) &&
                         (isOp(k + 1, ",") || k + 1 == close || isOp(k + 1, "="))) {
                    names.push_back(_t[(size_t)k].text);
                    _declSites.insert(k);
                }
            }
            _methodParams[body] = names;
        }
    }

    void openScope(long i) {
        Scope scope;
        scope.isClass = _nextBraceIsClass;
        _nextBraceIsClass = false;

        auto pit = _methodParams.find(i);
        if (pit != _methodParams.end()) {
            scope.isMethod = true;
            for (const std::string& p : pit->second) scope.names.insert(p);
        } else {
            std::vector<long> candidate;
            for (long k = i + 1; k < (long)_t.size(); k++) {
                const Tok& t = _t[(size_t)k];
                if (t.kind == TokKind::Op && t.text == "->") {
                    for (long c : candidate) {
                        scope.names.insert(_t[(size_t)c].text);
                        _declSites.insert(c);
                    }
                    break;
                }
                bool allowed = t.kind == TokKind::Ident ||
                               (t.kind == TokKind::Keyword &&
                                (primitiveTypes().count(t.text) || t.text == "def" || t.text == "final")) ||
                               (t.kind == TokKind::Op &&
                                (t.text == "," || t.text == "<" || t.text == ">" || t.text == "[" ||
                                 t.text == "]" || t.text == "." || t.text == "?"));
                if (!allowed) break;
                if (t.kind == TokKind::Ident && (isOp(k + 1, ",") || isOp(k + 1, "->"))) candidate.push_back(k);
            }
        }
        _scopes.push_back(std::move(scope));
    }

    void declare(long k) {
        _scopes.back().names.insert(_t[(size_t)k].text);
        _declSites.insert(k);
    }

    void declareList(long k) {
        declare(k);
        int depth = 0;
        for (long m = k + 1; m < (long)_t.size(); m++) {
            if (depth == 0 && _lineStart[(size_t)m]) break;
            if (isOp(m, "(") || isOp(m, "[") || isOp(m, "{")) depth++;
            else if (isOp(m, ")") || isOp(m, "]") || isOp(m, "}")) {
                if (depth == 0) break;
                depth--;
            } else if (depth == 0 && (isOp(m, ";") || isOp(m, "->"))) break;
            else if (depth == 0 && isOp(m, ",") && is(m + 1, TokKind::Ident) &&
                     (isOp(m + 2, "=") || isOp(m + 2, ",") || isOp(m + 2, ";") ||
                      m + 2 >= (long)_t.size() || _lineStart[(size_t)m + 2]))
                declare(m + 1);
        }
    }

    void declareAfterDef(long i) {
        long k = i + 1;
        while (is(k, TokKind::Keyword) && modifiers().count(_t[(size_t)k].text)) k++;

        if (isOp(k, "(")) {
            long close = matchParen(k);
            for (long m = k + 1; m < close; m++)
                if (is(m, TokKind::Ident) && (isOp(m + 1, ",") || m + 1 == close)) declare(m);
            return;
        }
        bool endsLine = k + 1 >= (long)_t.size() || _lineStart[(size_t)k + 1];
        if (is(k, TokKind::Ident) && (endsLine || (!isOp(k + 1, "(") && !is(k + 1, TokKind::Ident))))
            declareList(k);
    }

    void declareTyped(long i) {
        if (isMemberAccess(i - 1)) return;
        if (i > 0 && _t[(size_t)i - 1].kind == TokKind::Keyword &&
            (_t[(size_t)i - 1].text == "new" || _t[(size_t)i - 1].text == "as" ||
             _t[(size_t)i - 1].text == "instanceof"))
            return;

        long k = i + 1;
        while (isOp(k, ".") && is(k + 1, TokKind::Ident)) k += 2;
        if (isOp(k, "<")) {
            int depth = 0;
            for (; k < (long)_t.size(); k++) {
                if (isOp(k, "<")) depth++;
                else if (isOp(k, ">")) {
                    if (--depth == 0) {
                        k++;
                        break;
                    }
                } else if (!(is(k, TokKind::Ident) || isOp(k, ",") || isOp(k, "?") || isOp(k, ".") ||
                             isOp(k, "[") || isOp(k, "]") ||
                             (is(k, TokKind::Keyword) &&
                              (_t[(size_t)k].text == "extends" || _t[(size_t)k].text == "super" ||
                               primitiveTypes().count(_t[(size_t)k].text)))))
                    return;
            }
        }
        while (isOp(k, "[") && isOp(k + 1, "]")) k += 2;

        if (!is(k, TokKind::Ident) || _t[(size_t)k].inString) return;
        long after = k + 1;
        bool ends = after >= (long)_t.size() || _lineStart[(size_t)after] ||
                    isOp(after, "=") || isOp(after, ";") || isOp(after, ",") || isOp(after, ")") ||
                    isOp(after, ":") || isOp(after, "->") || isOp(after, "}") ||
                    (is(after, TokKind::Keyword) && _t[(size_t)after].text == "in");
        if (ends && !isOp(after, "(")) declareList(k);
    }

    bool isVisible(const std::string& name) const {
        bool crossedMethod = false;
        for (long s = (long)_scopes.size() - 1; s >= 0; s--) {
            const Scope& scope = _scopes[(size_t)s];
            if ((!crossedMethod || scope.isClass) && scope.names.count(name)) return true;
            if (scope.isMethod) crossedMethod = true;
        }
        return _globals.count(name) > 0;
    }

    void reportOnce(const std::string& rule, const Tok& tok, const std::string& name,
                    const std::string& message) {
        if (!_reported.insert(rule + ":" + name).second) return;
        _issues.push_back(gIssue(rule, tok.pos, message));
    }

    void checkReference(long i) {
        const Tok& tok = _t[(size_t)i];
        const std::string& name = tok.text;

        if (isMemberAccess(i - 1)) return;
        if (i > 0 && _t[(size_t)i - 1].kind == TokKind::Op && _t[(size_t)i - 1].text == "@") return;
        if (isOp(i + 1, ":") && !tok.inString) return;
        if (is(i + 1, TokKind::Keyword) && _t[(size_t)i + 1].text == "in" && i > 0 && isOp(i - 1, "(")) {
            declare(i);
            return;
        }

        bool call = isOp(i + 1, "(") ||
                    (!tok.inString &&
                     (_lineStart[(size_t)i] || isOp(i - 1, ";") || isOp(i - 1, "{") || isOp(i - 1, "->")) &&
                     i + 1 < (long)_t.size() && !_lineStart[(size_t)i + 1] &&
                     (_t[(size_t)i + 1].kind == TokKind::String || _t[(size_t)i + 1].kind == TokKind::Number ||
                      (_t[(size_t)i + 1].kind == TokKind::Ident && !isOp(i + 2, "="))));
        if (call) {
            if (_functions.count(name) || isVisible(name) || _globals.count(name)) return;
            reportOnce("unknown-function", tok, name,
                       "'" + name + "(…)' is not defined in this script and is not a known function.");
            return;
        }

        if (isOp(i + 1, "=") && !tok.inString && !isVisible(name)) {
            _globals.insert(name);
            reportOnce("binding-assignment", tok, name,
                       "'" + name + "' is assigned without def — it becomes a script-wide binding variable. "
                       "Use 'def " + name + " = …'.");
            return;
        }

        if (isVisible(name)) return;

        bool hiddenScriptLocal = _scopes[0].names.count(name) > 0;
        reportOnce("undeclared-variable", tok, name, hiddenScriptLocal
            ? "'" + name + "' is a script-level variable; it is not visible inside a method. Pass it as a parameter."
            : "'" + name + "' is not declared — no def, type or parameter defines it before this line.");
    }
};

// ---------------------------------------------------------------- GroovyValidator.CheckRtps

void checkRtps(const std::string& script, const std::vector<Tok>& toks,
               const VariableDictionary* dict, std::vector<ValidationIssue>& issues) {
    std::vector<std::string> header = RtpsHeader::names(script);
    ISet headerSet(header.begin(), header.end());
    ISet reported;

    std::vector<const Tok*> code;
    for (const Tok& t : toks)
        if (t.kind != TokKind::Newline) code.push_back(&t);

    for (long i = 0; i + 2 < (long)code.size(); i++) {
        if (!(code[(size_t)i]->kind == TokKind::Ident && code[(size_t)i]->text == "rtps" &&
              code[(size_t)i + 1]->kind == TokKind::Op && code[(size_t)i + 1]->text == "." &&
              code[(size_t)i + 2]->kind == TokKind::Ident))
            continue;
        if (i > 0 && code[(size_t)i - 1]->kind == TokKind::Op &&
            memberAccessOps().count(code[(size_t)i - 1]->text))
            continue;

        const Tok* name = code[(size_t)i + 2];
        const std::string& varName = name->text;

        if (!headerSet.count(varName) && reported.insert("hdr:" + varName).second)
            issues.push_back(gIssue("rtps.not-declared", name->pos,
                "rtps." + varName + " is used but {" + varName +
                "} is not in the /*RTPS: */ header, so Calculation Manager won't prompt for it."));

        if (dict && i + 4 < (long)code.size() && code[(size_t)i + 3]->text == "." &&
            code[(size_t)i + 4]->kind == TokKind::Ident &&
            (code[(size_t)i + 4]->text == "member" || code[(size_t)i + 4]->text == "members")) {
            const std::string& accessor = code[(size_t)i + 4]->text;
            const VariableEntry* entry = dict->find(varName);
            if (entry && !entry->type.empty() && !ieq(entry->type, accessor) &&
                reported.insert("type:" + varName + accessor).second) {
                std::string hint = entry->type == "member" ? ", use .member"
                                 : entry->type == "members" ? ", use .members"
                                 : ", it has no member(s)";
                issues.push_back(gIssue("rtps.type-usage", code[(size_t)i + 4]->pos,
                    "rtps." + varName + "." + accessor + " — " + varName + " is a " +
                    VariableEntry::labelFor(entry->type) + " prompt" + hint + "."));
            }
        }
    }

    if (dict && !dict->variables.empty()) {
        RxMatch h = rxMatch(script, "/\\*\\s*RTPS:(.*?)\\*/", rxSingleline);
        if (h.ok)
            for (const RxMatch& m : rxMatches(h.str(1), "\\{(\\w+)\\}"))
                if (!dict->find(m.str(1)))
                    issues.push_back(gIssue("rtps.unknown-variable", h.groups[1].pos + m.pos(),
                        "{" + m.str(1) + "} in the /*RTPS: */ header is not in this connection's variable "
                        "dictionary — Deploy can't add it as a prompt."));
    }
}

// ---------------------------------------------------------------- GroovyValidator.CheckRestricted

void checkRestricted(const std::string& codeOnly, const GroovyValidationConfig& cfg,
                     std::vector<ValidationIssue>& issues) {
    for (const RestrictedPattern& p : cfg.restricted) {
        std::string severity = lower(trim(p.severity.empty() ? "warning" : p.severity));
        if (severity == "off" || trim(p.pattern).empty()) continue;
        std::vector<RxMatch> matches = rxMatches(codeOnly, p.pattern);
        // An invalid pattern simply yields no matches with NSRegularExpression.
        for (const RxMatch& m : matches) {
            ValidationIssue issue;
            issue.ruleId = "restricted";
            issue.severity = severity;
            issue.pos = m.pos();
            issue.message = trim(p.message).empty() ? "'" + m.str(0) + "' is restricted." : p.message;
            issues.push_back(issue);
        }
    }
}

// ---------------------------------------------------------------- GroovyChecks.cs

const std::set<std::string>& universalMembers() {
    static const std::set<std::string> s{
        "each", "eachWithIndex", "collect", "collectMany", "collectEntries", "find", "findAll", "findResult",
        "findIndexOf", "any", "every", "inject", "sort", "sum", "max", "min", "count", "unique", "groupBy",
        "countBy", "size", "toString", "equals", "hashCode", "getClass", "with", "tap", "is", "isCase", "asType",
        "join", "contains", "first", "last", "iterator", "forEach", "stream", "use", "withCloseable", "close",
        "getAt", "putAt", "get", "put", "add", "addAll", "remove", "isEmpty", "keySet", "values", "entrySet",
        "toList", "toSet", "asList", "getProperty", "setProperty", "invokeMethod", "getMetaClass", "metaClass",
        "class", "properties", "identity", "dump", "inspect", "split", "grep", "reverse", "take", "drop",
        "subList", "indexOf", "flatten", "intersect", "minus", "plus", "clone", "compareTo", "name", "ordinal",
        "valueOf",
    };
    return s;
}

int countCallArguments(const std::vector<const Tok*>& toks, long open, long& close) {
    int depth = 0, commas = 0;
    bool any = false;
    for (long k = open; k < (long)toks.size(); k++) {
        const Tok& t = *toks[(size_t)k];
        if (t.kind == TokKind::Op && (t.text == "(" || t.text == "[" || t.text == "{")) {
            depth++;
            if (depth > 1) any = true;
            continue;
        }
        if (t.kind == TokKind::Op && (t.text == ")" || t.text == "]" || t.text == "}")) {
            if (--depth == 0) {
                close = k;
                return any ? commas + 1 : 0;
            }
            continue;
        }
        if (depth == 1 && t.kind == TokKind::Op && t.text == ",") { commas++; continue; }
        if (depth >= 1) any = true;
    }
    close = -1;
    return 0;
}

int paramCount(const std::string& ps) {
    std::string p = trim(trimEnd(trimStart(trim(ps), "("), ")"));
    if (p.empty()) return 0;
    int depth = 0, n = 1;
    for (char c : p) {
        if (c == '<') depth++;
        else if (c == '>') depth--;
        else if (c == ',' && depth == 0) n++;
    }
    return n;
}

void checkApi(const std::vector<const Tok*>& toks, const std::string& codeOnly,
              const GroovyValidationConfig& cfg, std::vector<ValidationIssue>& issues) {
    const GroovyApi& api = GroovyApi::instance();
    if (api.types.empty()) return;
    ISet allowed(cfg.knownApiMembers.begin(), cfg.knownApiMembers.end());
    std::set<std::string> reported;

    for (long i = 1; i < (long)toks.size(); i++) {
        const Tok& name = *toks[(size_t)i];
        if (name.kind != TokKind::Ident || name.inString) continue;
        const Tok& dot = *toks[(size_t)i - 1];
        if (dot.kind != TokKind::Op || (dot.text != "." && dot.text != "?.")) continue;

        std::string before = codeOnly.substr(0, (size_t)dot.pos);
        auto chain = GroovyTypeInference::parseChain(before);
        if (chain.empty()) continue;
        const GroovyApi::TypeInfo* type =
            api.find(GroovyTypeInference::resolveChain(chain, before, api, 0));
        if (!type) continue;

        bool call = i + 1 < (long)toks.size() && toks[(size_t)i + 1]->kind == TokKind::Op &&
                    (toks[(size_t)i + 1]->text == "(" || toks[(size_t)i + 1]->text == "{");
        std::vector<const GroovyApi::Method*> methods;
        for (const GroovyApi::Method* m : api.allMethods(type))
            if (m->name == name.text) methods.push_back(m);

        if (methods.empty()) {
            bool known = universalMembers().count(name.text) || type->hasConstant(name.text) ||
                         (!call && !api.memberType(type, name.text, false).empty()) ||
                         allowed.count(type->name + "." + name.text) || allowed.count("*." + name.text);
            if (!known && reported.insert("u:" + type->name + "." + name.text).second)
                issues.push_back(gIssue("api.unknown-member", name.pos,
                    type->name + " has no " + (call ? "method" : "property") + " '" + name.text +
                    "' in the EPM Groovy API. If it does exist, add \"" + type->name + "." + name.text +
                    "\" to Known API members (Configure… › Groovy validation)."));
            continue;
        }

        bool allDeprecated = true;
        for (const GroovyApi::Method* m : methods)
            if (!m->deprecated) allDeprecated = false;
        if (allDeprecated && reported.insert("d:" + type->name + "." + name.text).second)
            issues.push_back(gIssue("api.deprecated", name.pos,
                type->name + "." + name.text + " is deprecated in the EPM Groovy API."));

        if (!call || toks[(size_t)i + 1]->text != "(") continue;
        long close = -1;
        int args = countCallArguments(toks, i + 1, close);
        if (close < 0) continue;
        if (close + 1 < (long)toks.size() && toks[(size_t)close + 1]->kind == TokKind::Op &&
            toks[(size_t)close + 1]->text == "{")
            args++;
        bool fits = false;
        for (const GroovyApi::Method* m : methods) {
            int n = paramCount(m->params);
            bool varargs = m->params.find("...") != std::string::npos;
            if (varargs ? args >= n - 1 : args == n) fits = true;
        }
        if (!fits) {
            std::vector<std::string> sigs;
            ISet seenSigs;
            for (const GroovyApi::Method* m : methods) {
                std::string sig = m->name + m->params;
                if (seenSigs.insert(sig).second && sigs.size() < 4) sigs.push_back(sig);
            }
            issues.push_back(gIssue("api.argument-count", name.pos,
                type->name + "." + name.text + " is called with " + std::to_string(args) + " argument" +
                (args == 1 ? "" : "s") + "; it takes: " + join(sigs, "  |  ")));
        }
    }
}

long matchParenInText(const std::string& s, long open) {
    int depth = 0;
    for (long k = open; k < (long)s.size(); k++) {
        if (s[(size_t)k] == '(') depth++;
        else if (s[(size_t)k] == ')' && --depth == 0) return k;
    }
    return -1;
}

void checkGrids(const std::string& code, std::vector<ValidationIssue>& issues) {
    for (const RxMatch& m : rxMatches(code, "\\.\\s*loadGrid\\s*\\(")) {
        size_t lineStart = code.rfind('\n', (size_t)m.pos());
        lineStart = lineStart == std::string::npos ? 0 : lineStart + 1;
        std::string head = code.substr(lineStart, (size_t)m.pos() - lineStart);
        if (rxIsMatch(head, "\\btry\\s*\\(")) continue;
        long close = matchParenInText(code, m.end() - 1);
        if (close > 0) {
            std::string after = code.substr((size_t)close + 1,
                                            std::min((size_t)40, code.size() - (size_t)close - 1));
            if (rxIsMatch(after, "^\\s*\\.\\s*(use|withCloseable)\\b")) continue;
        }
        RxMatch target = rxMatch(head, "(\\w+)\\s*=[^=]*$");
        if (target.ok) {
            std::string escaped;
            for (char c : target.str(1)) {
                if (!isLetterOrDigitByte((unsigned char)c) && c != '_') escaped += '\\';
                escaped += c;
            }
            if (rxIsMatch(code, "\\b" + escaped + "\\s*\\??\\.\\s*(close|use|withCloseable)\\b")) continue;
        }
        issues.push_back(gIssue("grid.not-closed", m.pos() + 1,
            "This grid from loadGrid(…) is never closed: call .close() on it, or use "
            "cube.loadGrid(…).withCloseable { … }, so EPM releases it."));
    }
}

void checkUnusedPrompts(const std::string& script, const std::vector<const Tok*>& toks,
                        std::vector<ValidationIssue>& issues) {
    RxMatch h = rxMatch(script, "/\\*\\s*RTPS:(.*?)\\*/", rxSingleline);
    if (!h.ok) return;
    ISet used;
    for (long i = 0; i + 2 < (long)toks.size(); i++)
        if (toks[(size_t)i]->kind == TokKind::Ident && toks[(size_t)i]->text == "rtps" &&
            toks[(size_t)i + 1]->kind == TokKind::Op &&
            (toks[(size_t)i + 1]->text == "." || toks[(size_t)i + 1]->text == "?.") &&
            toks[(size_t)i + 2]->kind == TokKind::Ident)
            used.insert(toks[(size_t)i + 2]->text);
    for (const RxMatch& m : rxMatches(script, "\\brtps\\s*(?:\\[\\s*|\\.get\\s*\\(\\s*)[\"']([^\"']+)[\"']"))
        used.insert(m.str(1));

    for (const RxMatch& m : rxMatches(h.str(1), "\\{(\\w+)\\}"))
        if (!used.count(m.str(1)))
            issues.push_back(gIssue("rtps.unused", h.groups[1].pos + m.pos(),
                "{" + m.str(1) + "} is in the /*RTPS: */ header, so users are asked for it, but the "
                "script never reads rtps." + m.str(1) + "."));
}

void checkGroovyIfConditions(const std::vector<const Tok*>& toks, std::vector<ValidationIssue>& issues) {
    for (long i = 0; i + 1 < (long)toks.size(); i++) {
        if (!(toks[(size_t)i]->kind == TokKind::Keyword && toks[(size_t)i]->text == "if" &&
              toks[(size_t)i + 1]->kind == TokKind::Op && toks[(size_t)i + 1]->text == "("))
            continue;
        int depth = 0;
        for (long k = i + 1; k < (long)toks.size(); k++) {
            const Tok& t = *toks[(size_t)k];
            if (t.kind != TokKind::Op || t.inString) continue;
            if (t.text == "(") depth++;
            else if (t.text == ")") {
                if (--depth == 0) break;
            } else if (t.text == "=" && depth == 1)
                issues.push_back(gIssue("if.assignment", t.pos,
                    "'=' in an if condition assigns a value; use '==' to compare."));
        }
    }
}

long endOfSingle(const std::string& s, long i) {
    for (; i < (long)s.size() && s[(size_t)i] != '\n'; i++) {
        if (s[(size_t)i] == '\\') { i++; continue; }
        if (s[(size_t)i] == '\'') return i;
    }
    return -1;
}

void checkSingleQuoted(const std::string& script, const std::vector<const Tok*>& toks,
                       std::vector<ValidationIssue>& issues) {
    for (const Tok* t : toks) {
        if (t->kind != TokKind::String || t->text != "'" || t->inString) continue;
        bool triple = (size_t)t->pos + 2 < script.size() && script[(size_t)t->pos + 1] == '\'' &&
                      script[(size_t)t->pos + 2] == '\'';
        long start = t->pos + (triple ? 3 : 1);
        long end;
        if (triple) {
            size_t close = script.find("'''", (size_t)start);
            end = close == std::string::npos ? -1 : (long)close;
        } else end = endOfSingle(script, start);
        if (end < 0) continue;
        std::string body = script.substr((size_t)start, (size_t)(end - start));
        if (rxIsMatch(body, "\\$\\{|\\$[A-Za-z_]"))
            issues.push_back(gIssue("string.single-quoted-interpolation", t->pos,
                "'…' strings are not interpolated: ${…} stays as literal text here. Use \"…\" (or \"\"\"…\"\"\")."));
    }
}

bool inComment(const std::string& s, long pos) {
    size_t open = s.rfind("/*", (size_t)pos);
    if (open != std::string::npos) {
        size_t close = s.find("*/", open);
        if (close == std::string::npos || (long)close > pos) return true;
    }
    size_t lineStart = s.rfind('\n', (size_t)pos);
    lineStart = lineStart == std::string::npos ? 0 : lineStart + 1;
    size_t sl = s.find("//", lineStart);
    if (sl == std::string::npos || (long)sl >= pos) return false;
    int quotes = 0;
    for (size_t k = lineStart; k < sl; k++)
        if (s[k] == '"') quotes++;
    return quotes % 2 == 0;
}

void reportSubVar(const EpmMetadata& md, const std::string& name, const std::string& cube, long pos,
                  ISet& reported, std::vector<ValidationIssue>& issues) {
    if (!reported.insert("sv:" + name).second) return;
    auto problem = CalcScriptChecks::subVarProblem(md, name, cube);
    if (problem)
        issues.push_back(gIssue(startsWith(*problem, "exists") ? "subvar.wrong-cube" : "subvar.unknown",
                                pos, "Substitution variable '" + name + "' " + *problem));
}

void checkGroovyMetadata(const std::string& script, const std::string& code,
                         const ValidationContext* ctx, std::vector<ValidationIssue>& issues) {
    if (!ctx) return;
    const EpmMetadata& md = ctx->metadata;
    auto inCode = [&](long pos) {
        return pos < (long)code.size() && code[(size_t)pos] != ' ';
    };
    ISet reported;

    if (md.hasVariables()) {
        for (const RxMatch& m : rxMatches(script,
                 "(?:getDimension\\s*\\(\\s*[\"']([^\"']+)[\"'][^)]*\\)\\s*\\.\\s*)?getUserVariable\\s*\\(\\s*[\"']([^\"']+)[\"']")) {
            long at = m.groups[2].pos - 1;
            if (!inCode(m.pos())) continue;
            std::string name = m.str(2);
            const EpmMetadata::UserVariable* uv = md.userVariableNamed(name);
            if (!uv) {
                if (reported.insert("uv:" + name).second)
                    issues.push_back(gIssue("uservar.unknown", at,
                        "'" + name + "' is not a user variable of the application (as of the last pull, " +
                        (md.vars ? md.vars->pulledAt : "") + ")."));
            } else if (m.has(1) && !ieq(uv->dimension, m.str(1))) {
                issues.push_back(gIssue("uservar.wrong-dimension", at,
                    "User variable '" + name + "' belongs to " + uv->dimension + ", not " + m.str(1) + "."));
            }
        }

        for (const RxMatch& m : rxMatches(script, "getSubstitutionVariable(?:Value)?\\s*\\(\\s*[\"']([^\"']+)[\"']")) {
            if (!inCode(m.pos())) continue;
            reportSubVar(md, m.str(1), ctx->cube, m.groups[1].pos - 1, reported, issues);
        }

        for (const RxMatch& m : rxMatches(script, "&([A-Za-z_]\\w*)")) {
            if (inCode(m.pos()) || inComment(script, m.pos())) continue;
            reportSubVar(md, m.str(1), ctx->cube, m.pos(), reported, issues);
        }
    }

    if (md.hasDimensions()) {
        for (const RxMatch& m : rxMatches(script, "getDimension\\s*\\(\\s*[\"']([^\"']+)[\"']")) {
            if (!inCode(m.pos())) continue;
            std::string dim = m.str(1);
            if (!md.dimensionExists(dim) && reported.insert("dim:" + dim).second)
                issues.push_back(gIssue("dimension.unknown", m.groups[1].pos - 1,
                    "'" + dim + "' is not a dimension of the application (dimensions downloaded " +
                    (md.dims ? md.dims->pulledAt : "") + ")."));
        }
        for (const RxMatch& m : rxMatches(script,
                 "getDimension\\s*\\(\\s*[\"']([^\"']+)[\"'][^)]*\\)\\s*\\.\\s*getMember\\s*\\(\\s*[\"']([^\"']+)[\"']")) {
            if (!inCode(m.pos())) continue;
            std::string dim = m.str(1), mbr = m.str(2);
            if (!md.dimensionExists(dim)) continue;
            bool inDim = false;
            for (const std::string& d : md.dimensionsOfMember(mbr))
                if (ieq(d, dim)) inDim = true;
            if (!inDim && reported.insert("m:" + mbr).second)
                issues.push_back(gIssue("member.unknown", m.groups[2].pos - 1,
                    "'" + mbr + "' is not a member or alias of " + dim + " (dimensions downloaded " +
                    (md.dims ? md.dims->pulledAt : "") + ")."));
        }
    }
}

} // namespace

// ---------------------------------------------------------------- GroovyValidator.cs

namespace GroovyValidator {

std::vector<ValidationIssue> validate(const std::string& script, const GroovyValidationConfig& cfg,
                                      const VariableDictionary* dictionary,
                                      const ValidationContext* context) {
    // Graphical rules: the .js holds raw XML — nothing to check as Groovy.
    std::string head = trimStart(script);
    if (startsWith(head, "<?xml") || startsWith(head, "<HBRRepo")) {
        ValidationIssue i;
        i.ruleId = "not-groovy";
        i.severity = "warning";
        i.pos = 0;
        i.line = 1;
        i.column = 1;
        i.message = "This file holds the rule's XML, not a Groovy script (graphical rule, or an older "
                    "pull) — there is nothing to validate.";
        return {i};
    }

    GroovyLexer lexer = GroovyLexer::run(script);
    std::vector<ValidationIssue> raw = lexer.issues;

    checkGroovyBrackets(lexer.tokens, raw);
    NameChecker(lexer.tokens, cfg, raw).run();
    checkRtps(script, lexer.tokens, dictionary, raw);
    checkRestricted(lexer.codeOnly, cfg, raw);
    // GroovyChecks.Run:
    std::vector<const Tok*> code;
    for (const Tok& t : lexer.tokens)
        if (t.kind != TokKind::Newline) code.push_back(&t);
    checkApi(code, lexer.codeOnly, cfg, raw);
    checkGrids(lexer.codeOnly, raw);
    checkUnusedPrompts(script, code, raw);
    checkGroovyIfConditions(code, raw);
    checkSingleQuoted(script, code, raw);
    checkGroovyMetadata(script, lexer.codeOnly, context, raw);

    // Apply severities, drop "off" rules, add line/column, de-duplicate, sort.
    std::vector<long> starts;
    starts.push_back(0);
    for (size_t i = 0; i < script.size(); i++)
        if (script[i] == '\n') starts.push_back((long)i + 1);
    auto lineOf = [&](long pos) {
        long lo = 0, hi = (long)starts.size() - 1;
        while (lo < hi) {
            long mid = (lo + hi + 1) / 2;
            if (starts[(size_t)mid] <= pos) lo = mid;
            else hi = mid - 1;
        }
        return lo;
    };
    std::stable_sort(raw.begin(), raw.end(),
                     [](const ValidationIssue& a, const ValidationIssue& b) { return a.pos < b.pos; });
    std::vector<ValidationIssue> result;
    std::set<std::string> seen;
    for (ValidationIssue issue : raw) {
        std::string severity = !issue.severity.empty() ? issue.severity : cfg.severityOf(issue.ruleId);
        if (severity != "error" && severity != "warning") continue;
        if (!seen.insert(issue.ruleId + "@" + std::to_string(issue.pos)).second) continue;
        issue.severity = severity;
        long line = std::max(lineOf(issue.pos), 0L);
        issue.line = (int)line + 1;
        issue.column = (int)(issue.pos - starts[(size_t)line]) + 1;
        result.push_back(std::move(issue));
    }
    return result;
}

} // namespace GroovyValidator

} // namespace cse
