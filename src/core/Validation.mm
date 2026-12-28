// Port of Epm/Validation/CalcScriptLexer.cs, CalcScriptValidator.cs,
// CalcScriptChecks.cs, ValidationContext.cs and the two validation configs.
// (The Groovy side lives in GroovySupport.mm.)
#include "Validation.h"
#include "ConfigStore.h"
#include "GraphicalRule.h"
#include "PathConstants.h"

#include <algorithm>

namespace cse {

using json::JValue;
using json::JPtr;

// ---------------------------------------------------------------- ValidationContext.cs

ValidationContext ValidationContext::forFolder(const std::string& localFolder, const std::string& cube) {
    ValidationContext ctx;
    ctx.localFolder = localFolder;
    ctx.cube = cube;
    if (!trim(localFolder).empty()) ctx.metadata = EpmMetadata::load(localFolder);
    return ctx;
}

// ---------------------------------------------------------------- CalcScriptLexer.cs

namespace {

enum class CsKind { Word, Function, String, Number, Rtp, SubVar, Planning, Missing, Op };

struct CsTok {
    CsKind kind;
    std::string text;
    long pos;
};

struct CalcScriptLexer {
    std::vector<CsTok> tokens;
    std::vector<ValidationIssue> issues;

    static CalcScriptLexer run(const std::string& script) {
        CalcScriptLexer lexer;
        lexer.lex(script);
        return lexer;
    }

private:
    void add(CsKind kind, const std::string& text, long pos) { tokens.push_back({kind, text, pos}); }
    void issue(const std::string& rule, long pos, const std::string& message) {
        ValidationIssue i;
        i.ruleId = rule;
        i.pos = pos;
        i.message = message;
        issues.push_back(i);
    }
    long word(const std::string& s, long start, CsKind kind, long tokPos) {
        long i = start;
        while (i < (long)s.size() && (isLetterOrDigitByte((unsigned char)s[(size_t)i]) || s[(size_t)i] == '_')) i++;
        add(kind, s.substr((size_t)start, (size_t)(i - start)), tokPos);
        return i;
    }

    void lex(const std::string& s) {
        static const char* multiCharOps[] = {"->", "==", "<>", "!=", "<=", ">="};
        long i = 0, end = (long)s.size();
        while (i < end) {
            char c = s[(size_t)i];
            char n = i + 1 < end ? s[(size_t)i + 1] : '\0';

            if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v') { i++; continue; }

            if (c == '/' && n == '*') {
                size_t close = s.find("*/", (size_t)i + 2);
                if (close == std::string::npos) {
                    issue("syntax.unterminated-comment", i, "This /* comment is never closed with */.");
                    return;
                }
                i = (long)close + 2;
                continue;
            }
            if (c == '/' && n == '/') {
                while (i < end && s[(size_t)i] != '\n') i++;
                continue;
            }

            if (c == '"') {
                long k = i + 1;
                while (k < end && s[(size_t)k] != '"' && s[(size_t)k] != '\n') k++;
                if (k >= end || s[(size_t)k] != '"') {
                    issue("syntax.unterminated-string", i, "This \"quoted name\" is not closed before the end of the line.");
                    i = k;
                    continue;
                }
                add(CsKind::String, s.substr((size_t)i + 1, (size_t)(k - i - 1)), i);
                i = k + 1;
                continue;
            }

            if (c == '{') {
                long k = i + 1;
                while (k < end && (isLetterOrDigitByte((unsigned char)s[(size_t)k]) || s[(size_t)k] == '_' ||
                                   s[(size_t)k] == ' ' || s[(size_t)k] == '\t'))
                    k++;
                std::string inner = trim(s.substr((size_t)i + 1, (size_t)(k - i - 1)));
                if (k < end && s[(size_t)k] == '}' && !inner.empty() &&
                    inner.find(' ') == std::string::npos && inner.find('\t') == std::string::npos) {
                    add(CsKind::Rtp, inner, i);
                    i = k + 1;
                    continue;
                }
            }

            if (c == '[' && n == '[') {
                size_t close = s.find("]]", (size_t)i + 2);
                if (close == std::string::npos) {
                    issue("syntax.unterminated-expression", i, "This [[Planning expression is never closed with ]].");
                    return;
                }
                add(CsKind::Planning, s.substr((size_t)i + 2, close - (size_t)i - 2), i);
                i = (long)close + 2;
                continue;
            }

            if (c == '&' && (isLetterByte((unsigned char)n) || n == '_')) { i = word(s, i + 1, CsKind::SubVar, i); continue; }
            if (c == '@' && (isLetterByte((unsigned char)n) || n == '_')) { i = word(s, i + 1, CsKind::Function, i); continue; }
            if (c == '#' && isLetterByte((unsigned char)n)) { i = word(s, i + 1, CsKind::Missing, i); continue; }

            if (isAsciiDigit((unsigned char)c) || (c == '.' && isAsciiDigit((unsigned char)n))) {
                long s0 = i;
                while (i < end) {
                    char x = s[(size_t)i];
                    if (isAsciiDigit((unsigned char)x) || x == '.') { i++; continue; }
                    if ((x == 'e' || x == 'E') && i + 1 < end &&
                        (isAsciiDigit((unsigned char)s[(size_t)i + 1]) || s[(size_t)i + 1] == '-' || s[(size_t)i + 1] == '+')) {
                        i++;
                        continue;
                    }
                    if ((x == '-' || x == '+') && i > 0 && (s[(size_t)i - 1] == 'e' || s[(size_t)i - 1] == 'E')) {
                        i++;
                        continue;
                    }
                    break;
                }
                if (i < end && (isLetterByte((unsigned char)s[(size_t)i]) || s[(size_t)i] == '_')) {
                    i = word(s, s0, CsKind::Word, s0);   // unquoted member starting with a digit
                    continue;
                }
                add(CsKind::Number, s.substr((size_t)s0, (size_t)(i - s0)), s0);
                continue;
            }

            if (isLetterByte((unsigned char)c) || c == '_') { i = word(s, i, CsKind::Word, i); continue; }

            std::string op;
            for (const char* candidate : multiCharOps) {
                size_t len = strlen(candidate);
                if ((size_t)i + len <= s.size() && 0 == s.compare((size_t)i, len, candidate)) {
                    op = candidate;
                    break;
                }
            }
            if (op.empty()) op = std::string(1, c);
            add(CsKind::Op, op, i);
            i += (long)op.size();
        }
    }
};

bool isOp(const CsTok& t, const char* op) { return t.kind == CsKind::Op && t.text == op; }
bool isWordIs(const CsTok& t, const char* w) { return ieq(t.text, w); }

ValidationIssue makeIssue(const std::string& rule, long pos, const std::string& message) {
    ValidationIssue i;
    i.ruleId = rule;
    i.pos = pos;
    i.message = message;
    return i;
}

} // namespace

// ---------------------------------------------------------------- ValidationResults (CalcScriptValidator.cs)

namespace {

std::vector<long> lineStarts(const std::string& s) {
    std::vector<long> starts{0};
    for (size_t i = 0; i < s.size(); i++)
        if (s[i] == '\n') starts.push_back((long)i + 1);
    return starts;
}

std::vector<ValidationIssue> finishIssues(const std::string& script, std::vector<ValidationIssue> raw,
                                          const std::function<std::string(const std::string&)>& severityOf) {
    std::vector<long> starts = lineStarts(script);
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
        std::string severity = !issue.severity.empty() ? issue.severity : severityOf(issue.ruleId);
        if (severity != "error" && severity != "warning") continue;
        if (!seen.insert(issue.ruleId + "@" + std::to_string(issue.pos)).second) continue;

        long line = std::max(lineOf(issue.pos), 0L);
        issue.severity = severity;
        issue.line = (int)line + 1;
        issue.column = (int)(issue.pos - starts[(size_t)line]) + 1;
        issue.message = rxReplace(issue.message, "\\{line:(\\d+)\\}", [&](const RxMatch& m) {
            long p = atol(m.str(1).c_str());
            return std::to_string(lineOf(p) + 1);
        });
        result.push_back(std::move(issue));
    }
    return result;
}

} // namespace

// ---------------------------------------------------------------- CalcScriptChecks.cs

namespace CalcScriptChecks {

static const ISet& memberFunctions() {
    static const ISet s{
        "RELATIVE", "CHILDREN", "ICHILDREN", "DESCENDANTS", "IDESCENDANTS", "LDESCENDANTS", "ILDESCENDANTS",
        "RDESCENDANTS", "IRDESCENDANTS", "ANCESTORS", "IANCESTORS", "ALLANCESTORS", "IALLANCESTORS",
        "LANCESTORS", "ILANCESTORS", "SIBLINGS", "ISIBLINGS", "LSIBLINGS", "RSIBLINGS", "ILSIBLINGS",
        "IRSIBLINGS", "PARENT", "LIST", "REMOVE", "INTERSECT", "MERGE", "RANGE", "XRANGE", "ISMBR", "ISDESC",
        "ISIDESC", "ISCHILD", "ISICHILD", "ISANCEST", "ISIANCEST", "ISPARENT", "ISIPARENT", "ISSIBLING",
        "ISISIBLING", "ISSAMEGEN", "ISSAMELEV", "PRIOR", "NEXT", "PRIORS", "NEXTS", "SHIFT", "SUMRANGE",
        "AVGRANGE", "MAXRANGE", "MINRANGE", "MAXSRANGE", "MINSRANGE", "CURRMBRRANGE", "GENMBRS", "LEVMBRS",
        "PARENTVAL", "ANCESTVAL", "SANCESTVAL", "SPARENTVAL", "NAME", "ATTRIBUTE", "ACCUM", "PTD",
    };
    return s;
}
static const ISet& nonMemberStatements() {
    static const ISet s{"DATAEXPORT", "DATAEXPORTCOND", "DATAIMPORTBIN", "SET", "VAR", "ARRAY", "THREADVAR"};
    return s;
}

bool isMemberFunction(const std::string& nameNoAt) { return memberFunctions().count(nameNoAt) > 0; }
bool isNonMemberStatement(const std::string& word) { return nonMemberStatements().count(word) > 0; }

std::optional<std::string> subVarProblem(const EpmMetadata& md, const std::string& name, const std::string& cube) {
    auto found = md.substitutionVariablesNamed(name);
    if (found.empty())
        return "is not a substitution variable of the application (as of the last pull, " +
               (md.vars ? md.vars->pulledAt : "") + ").";
    if (cube.empty()) return std::nullopt;
    for (const auto& v : found)
        if (ieq(v.planType, "ALL") || ieq(v.planType, cube)) return std::nullopt;
    std::vector<std::string> planTypes;
    for (const auto& v : found) planTypes.push_back(v.planType);
    return "exists only for " + join(planTypes, ", ") + ", not for " + cube + ".";
}

} // namespace CalcScriptChecks

// ---------------------------------------------------------------- CalcScriptValidator.cs + CalcScriptChecks.Run

namespace CalcScriptValidator {

namespace {

long matchParenToks(const std::vector<CsTok>& toks, long open) {
    int depth = 0;
    for (long k = open; k < (long)toks.size(); k++) {
        if (isOp(toks[(size_t)k], "(")) depth++;
        else if (isOp(toks[(size_t)k], ")") && --depth == 0) return k;
    }
    return -1;
}
long matchBraceToks(const std::vector<CsTok>& toks, long open) {
    int depth = 0;
    for (long k = open; k < (long)toks.size(); k++) {
        if (isOp(toks[(size_t)k], "{")) depth++;
        else if (isOp(toks[(size_t)k], "}") && --depth == 0) return k;
    }
    return -1;
}
bool statementStart(const std::vector<CsTok>& toks, long i) {
    if (i == 0) return true;
    const CsTok& p = toks[(size_t)i - 1];
    if (p.kind == CsKind::Op && (p.text == ";" || p.text == "(" || p.text == ")")) return true;
    return p.kind == CsKind::Word &&
           (isWordIs(p, "ENDFIX") || isWordIs(p, "ENDFIXPARALLEL") || isWordIs(p, "ENDEXCLUDE") ||
            isWordIs(p, "ENDLOOP") || isWordIs(p, "ENDIF") || isWordIs(p, "ELSE"));
}
std::string showTok(const CsTok& t) {
    switch (t.kind) {
        case CsKind::String:   return "\"" + t.text + "\"";
        case CsKind::Function: return "@" + t.text;
        case CsKind::Rtp:      return "{" + t.text + "}";
        case CsKind::SubVar:   return "&" + t.text;
        default:               return t.text;
    }
}

// ---- Blocks + brackets ----

void checkStructure(const std::vector<CsTok>& toks, const CalcScriptCatalog& catalog,
                    std::vector<ValidationIssue>& issues) {
    std::map<std::string, const CalcBlock*, ILess> opens, closes, middles;
    for (const CalcBlock& b : catalog.blocks) {
        if (!trim(b.open).empty()) opens[b.open] = &b;
        if (!trim(b.close).empty()) closes[b.close] = &b;
        for (const std::string& m : b.middle) middles[m] = &b;
    }

    struct Open {
        const CalcBlock* block;
        const CsTok* tok;
        int parenDepth;
    };
    std::vector<Open> blocks;
    std::vector<const CsTok*> parens;

    for (long i = 0; i < (long)toks.size(); i++) {
        const CsTok& t = toks[(size_t)i];

        if (isOp(t, "(")) { parens.push_back(&t); continue; }
        if (isOp(t, ")")) {
            if (parens.empty()) {
                issues.push_back(makeIssue("syntax.unbalanced-brackets", t.pos, "')' has no matching '('."));
                continue;
            }
            while (!blocks.empty() && blocks.back().parenDepth >= (int)parens.size()) {
                Open o = blocks.back();
                blocks.pop_back();
                issues.push_back(makeIssue("block.unbalanced", o.tok->pos,
                    o.block->open + " is not closed with " + o.block->close + " before the ')' on this member block."));
            }
            parens.pop_back();
            continue;
        }

        if (t.kind != CsKind::Word) continue;
        if (i > 0 && isOp(toks[(size_t)i - 1], "->")) continue;

        auto oit = opens.find(t.text);
        if (oit != opens.end()) {
            const CalcBlock* opened = oit->second;
            if (opened->requiresMemberBlock && parens.empty())
                issues.push_back(makeIssue("block.outside-member-block", t.pos,
                    opened->open + " must be inside a member block, e.g. \"Account\" ( " + opened->open +
                    " (…) … " + opened->close + "; )."));
            blocks.push_back({opened, &t, (int)parens.size()});
            continue;
        }
        auto mit = middles.find(t.text);
        if (mit != middles.end()) {
            const CalcBlock* mid = mit->second;
            if (blocks.empty() || !ieq(blocks.back().block->open, mid->open)) {
                std::string extra = blocks.empty() ? "."
                    : " (the innermost open block is " + blocks.back().block->open + " on line {line:" +
                      std::to_string(blocks.back().tok->pos) + "}).";
                issues.push_back(makeIssue("block.unbalanced", t.pos,
                    upper(t.text) + " without an open " + mid->open + extra));
            }
            continue;
        }
        auto cit = closes.find(t.text);
        if (cit != closes.end()) {
            const CalcBlock* closed = cit->second;
            if (!blocks.empty() && ieq(blocks.back().block->open, closed->open)) {
                blocks.pop_back();
            } else {
                bool anywhere = false;
                for (const Open& o : blocks)
                    if (ieq(o.block->open, closed->open)) anywhere = true;
                if (anywhere) {
                    while (!ieq(blocks.back().block->open, closed->open)) {
                        Open o = blocks.back();
                        blocks.pop_back();
                        issues.push_back(makeIssue("block.unbalanced", o.tok->pos,
                            o.block->open + " is never closed with " + o.block->close +
                            " (found " + closed->close + " first)."));
                    }
                    blocks.pop_back();
                } else {
                    issues.push_back(makeIssue("block.unbalanced", t.pos,
                        closed->close + " without a matching " + closed->open + "."));
                }
            }
        }
    }

    for (const Open& o : blocks)
        issues.push_back(makeIssue("block.unbalanced", o.tok->pos,
            o.block->open + " is never closed with " + o.block->close + "."));
    for (const CsTok* p : parens)
        issues.push_back(makeIssue("syntax.unbalanced-brackets", p->pos, "'(' is never closed with ')'."));
}

void checkOtherBrackets(const std::vector<CsTok>& toks, std::vector<ValidationIssue>& issues) {
    std::vector<const CsTok*> stack;
    for (const CsTok& t : toks) {
        if (t.kind != CsKind::Op) continue;
        if (t.text == "{" || t.text == "[") { stack.push_back(&t); continue; }
        if (t.text != "}" && t.text != "]") continue;
        std::string open = t.text == "}" ? "{" : "[";
        if (!stack.empty() && stack.back()->text == open) { stack.pop_back(); continue; }
        issues.push_back(makeIssue("syntax.unbalanced-brackets", t.pos,
            "'" + t.text + "' has no matching '" + open + "'."));
    }
    for (const CsTok* o : stack)
        issues.push_back(makeIssue("syntax.unbalanced-brackets", o->pos,
            "'" + o->text + "' is never closed with '" + std::string(o->text == "{" ? "}" : "]") + "'."));
}

// ---- Functions ----

int countArguments(const std::vector<CsTok>& toks, long open, bool& closed) {
    int depth = 0, commas = 0;
    bool any = false;
    for (long k = open; k < (long)toks.size(); k++) {
        const CsTok& t = toks[(size_t)k];
        if (isOp(t, "(")) {
            depth++;
            if (depth > 1) any = true;
            continue;
        }
        if (isOp(t, ")")) {
            if (--depth == 0) {
                closed = true;
                return any ? commas + 1 : 0;
            }
            continue;
        }
        if (depth == 1 && isOp(t, ",")) { commas++; continue; }
        if (depth >= 1) any = true;
    }
    closed = false;
    return 0;
}

void checkFunctions(const std::vector<CsTok>& toks, const CalcScriptCatalog& catalog,
                    std::vector<ValidationIssue>& issues) {
    std::map<std::string, const CalcFunction*, ILess> functions;
    for (const CalcFunction& f : catalog.functions) {
        if (trim(f.name).empty()) continue;
        std::string key = startsWith(f.name, "@") ? f.name : "@" + f.name;
        functions[key] = &f;
    }
    ISet constants;
    for (const std::string& c : catalog.constants)
        constants.insert(startsWith(c, "@") ? c : "@" + c);

    for (long i = 0; i < (long)toks.size(); i++) {
        if (toks[(size_t)i].kind != CsKind::Function) continue;
        const CsTok& t = toks[(size_t)i];
        std::string name = "@" + t.text;
        if (constants.count(name)) continue;

        auto fit = functions.find(name);
        if (fit == functions.end()) {
            issues.push_back(makeIssue("function.unknown", t.pos,
                upper(name) + " is not a known function. If it exists, add it to calcscript_catalog.json (Edit rules…)."));
            continue;
        }
        const CalcFunction* fn = fit->second;

        if (!(i + 1 < (long)toks.size() && isOp(toks[(size_t)i + 1], "("))) {
            issues.push_back(makeIssue("function.missing-parentheses", t.pos,
                upper(name) + " must be followed by its parameters in brackets: " + fn->syntax));
            continue;
        }

        bool closed = false;
        int args = countArguments(toks, i + 1, closed);
        if (!closed) continue;

        bool tooFew = args < fn->minArgs;
        bool tooMany = fn->maxArgs >= 0 && args > fn->maxArgs;
        if (tooFew || tooMany) {
            std::string expected = fn->maxArgs < 0 ? "at least " + std::to_string(fn->minArgs)
                                 : fn->minArgs == fn->maxArgs ? std::to_string(fn->minArgs)
                                 : std::to_string(fn->minArgs) + " to " + std::to_string(fn->maxArgs);
            issues.push_back(makeIssue("function.argument-count", t.pos,
                upper(name) + " takes " + expected + " parameter" + (expected == "1" ? "" : "s") +
                " but has " + std::to_string(args) + ". Syntax: " + fn->syntax));
        }
    }
}

// ---- SET commands ----

void checkSetOptions(const std::vector<CsTok>& toks, const CalcScriptCatalog& catalog,
                     std::vector<ValidationIssue>& issues) {
    ISet options(catalog.setOptions.begin(), catalog.setOptions.end());
    for (long i = 0; i + 1 < (long)toks.size(); i++) {
        if (toks[(size_t)i].kind != CsKind::Word || !ieq(toks[(size_t)i].text, "SET")) continue;
        if (i > 0) {
            const CsTok& prev = toks[(size_t)i - 1];
            bool stmtStart = prev.kind == CsKind::Op && (prev.text == ";" || prev.text == ")" || prev.text == "(");
            if (!stmtStart) continue;
        }
        const CsTok& option = toks[(size_t)i + 1];
        if (option.kind == CsKind::Word && !options.count(option.text))
            issues.push_back(makeIssue("command.unknown-set", option.pos,
                "SET " + upper(option.text) + " is not a known SET command. If it is valid, add it to "
                "SetOptions in calcscript_catalog.json."));
    }
}

// ---- Runtime prompts ----

void checkPrompts(const std::vector<CsTok>& toks, const VariableDictionary* dict,
                  std::vector<ValidationIssue>& issues) {
    if (!dict || dict->variables.empty()) return;
    ISet reported;
    for (const CsTok& t : toks) {
        if (t.kind != CsKind::Rtp) continue;
        if (dict->find(t.text)) continue;
        if (!reported.insert(t.text).second) continue;
        issues.push_back(makeIssue("rtp.unknown-variable", t.pos,
            "{" + t.text + "} is not in this connection's variable dictionary — Deploy can't add it as a runtime prompt."));
    }
}

// ---- CalcScriptChecks.Run ----

ISet catalogKeywords(const CalcScriptCatalog& c) {
    ISet k{
        "SET", "TO", "AND", "OR", "NOT", "ON", "OFF", "HIGH", "LOW", "DEFAULT", "LEVEL0", "INPUT", "ALL",
        "SKIPNONE", "SKIPMISSING", "SKIPZERO", "SKIPBOTH", "CELL", "BLOCK", "TOPDOWN", "BOTTOMUP", "GEN", "LEV",
        "TRUE", "FALSE", "VAR", "ARRAY", "THREADVAR", "Template",
    };
    for (const std::string& cmd : c.commands)
        for (const std::string& w : split(cmd, ' '))
            if (!w.empty()) k.insert(w);
    for (const std::string& s : c.setOptions) k.insert(s);
    for (const CalcBlock& b : c.blocks) {
        k.insert(b.open);
        k.insert(b.close);
        for (const std::string& m : b.middle) k.insert(m);
    }
    return k;
}

ISet declaredVariables(const std::vector<CsTok>& toks) {
    ISet names;
    for (long i = 0; i < (long)toks.size(); i++) {
        const CsTok& t = toks[(size_t)i];
        if (!(t.kind == CsKind::Word && (isWordIs(t, "VAR") || isWordIs(t, "ARRAY") || isWordIs(t, "THREADVAR"))))
            continue;
        for (long k = i + 1; k < (long)toks.size() && !isOp(toks[(size_t)k], ";"); k++) {
            if (toks[(size_t)k].kind == CsKind::Word &&
                (k == i + 1 || isOp(toks[(size_t)k - 1], ",")))
                names.insert(toks[(size_t)k].text);
            if (isOp(toks[(size_t)k], "=") || isOp(toks[(size_t)k], "["))
                while (k + 1 < (long)toks.size() && !isOp(toks[(size_t)k + 1], ",") && !isOp(toks[(size_t)k + 1], ";"))
                    k++;
        }
    }
    return names;
}

void checkTemplates(const std::vector<CsTok>& toks, const ValidationContext* ctx,
                    std::vector<ValidationIssue>& issues) {
    for (long i = 0; i + 2 < (long)toks.size(); i++) {
        if (!(isOp(toks[(size_t)i], "%") && toks[(size_t)i + 1].kind == CsKind::Word &&
              isWordIs(toks[(size_t)i + 1], "Template") && isOp(toks[(size_t)i + 2], "(")))
            continue;
        long close = matchParenToks(toks, i + 2);
        if (close < 0) continue;

        IMap args;
        std::vector<const CsTok*> passed;
        int depth = 0;
        for (long k = i + 3; k < close; k++) {
            if (isOp(toks[(size_t)k], "(")) depth++;
            else if (isOp(toks[(size_t)k], ")")) depth--;
            else if (depth == 0 && toks[(size_t)k].kind == CsKind::Word && k + 3 < close &&
                     isOp(toks[(size_t)k + 1], ":") && isOp(toks[(size_t)k + 2], "=") &&
                     toks[(size_t)k + 3].kind == CsKind::String)
                args[toks[(size_t)k].text] = toks[(size_t)k + 3].text;
            else if (depth == 1 && toks[(size_t)k].kind == CsKind::String && k + 2 < close &&
                     isOp(toks[(size_t)k + 1], ":") && isOp(toks[(size_t)k + 2], "="))
                passed.push_back(&toks[(size_t)k]);
        }

        const CsTok& at = toks[(size_t)i];
        std::vector<std::string> missing;
        for (const char* a : {"name", "application", "plantype"})
            if (!args.count(a)) missing.push_back(std::string(a) + ":=\"…\"");
        if (!missing.empty()) {
            issues.push_back(makeIssue("template.missing-argument", at.pos,
                "%Template needs " + join(missing, ", ") + "."));
            continue;
        }
        if (!ctx || trim(ctx->localFolder).empty()) continue;

        std::string calcRoot = pathJoin(ctx->localFolder, PathConstants::CalcManagerDirName, "CALC-Calculation Manager");
        if (!dirExists(calcRoot)) continue;
        std::string file = pathJoin(pathJoin(calcRoot, "resource", PathConstants::PlanningDirName, args["application"]),
                                    pathJoin(args["plantype"], "Templates", PathConstants::toFileName(args["name"])));
        if (!fileExists(file)) {
            issues.push_back(makeIssue("template.not-found", at.pos,
                "Template '" + args["name"] + "' (" + args["application"] + " / " + args["plantype"] +
                ") is not in the last pull. Check the name, or pull again if it was created since."));
            continue;
        }

        ISet declared;
        auto text = readFile(file);
        if (!text) continue;
        for (const RxMatch& m : rxMatches(*text, "<template_prompt name=\"([^\"]+)\""))
            declared.insert(m.str(1));
        for (const CsTok* dtp : passed) {
            if (declared.count(dtp->text)) continue;
            std::vector<std::string> names(declared.begin(), declared.end());
            std::sort(names.begin(), names.end());
            issues.push_back(makeIssue("template.unknown-dtp", dtp->pos,
                "Template '" + args["name"] + "' has no design-time prompt '" + dtp->text + "'" +
                (declared.empty() ? " (it declares none)." : ". It declares: " + join(names, ", ") + ".") +
                " The value passed here is ignored."));
        }
    }
}

void checkMemberBlocks(const std::vector<CsTok>& toks, const ISet& keywords,
                       std::vector<ValidationIssue>& issues) {
    for (long i = 0; i + 1 < (long)toks.size(); i++) {
        const CsTok& t = toks[(size_t)i];
        bool head = t.kind == CsKind::String || (t.kind == CsKind::Word && !keywords.count(t.text));
        if (!head || !isOp(toks[(size_t)i + 1], "(")) continue;
        if (i > 0 && !statementStart(toks, i)) continue;

        long close = matchParenToks(toks, i + 1);
        if (close < 0) continue;
        int depth = 0;
        for (long k = i + 2; k < close; k++) {
            if (isOp(toks[(size_t)k], "(")) depth++;
            else if (isOp(toks[(size_t)k], ")")) depth--;
            else if (depth == 0 && toks[(size_t)k].kind == CsKind::Word && statementStart(toks, k)) {
                static const ISet bad{
                    "FIX", "FIXPARALLEL", "EXCLUDE", "SET", "CALC", "AGG", "CLEARDATA", "CLEARBLOCK",
                    "DATACOPY", "DATAEXPORT", "DATAEXPORTCOND", "DATAIMPORTBIN", "DATAMERGE", "CCONV",
                    "CLEARCCTRACK",
                };
                if (bad.count(toks[(size_t)k].text))
                    issues.push_back(makeIssue("block.command-in-member-block", toks[(size_t)k].pos,
                        upper(toks[(size_t)k].text) + " can't be used inside the member block " + showTok(t) +
                        "( … ): a member block holds formulas, IF and LOOP only."));
            }
        }
        i = close;
    }
}

void checkIfConditions(const std::vector<CsTok>& toks, std::vector<ValidationIssue>& issues) {
    for (long i = 0; i + 1 < (long)toks.size(); i++) {
        if (!(toks[(size_t)i].kind == CsKind::Word &&
              (isWordIs(toks[(size_t)i], "IF") || isWordIs(toks[(size_t)i], "ELSEIF")) &&
              isOp(toks[(size_t)i + 1], "(")))
            continue;
        long close = matchParenToks(toks, i + 1);
        for (long k = i + 2; k < close; k++)
            if (isOp(toks[(size_t)k], "="))
                issues.push_back(makeIssue("if.assignment", toks[(size_t)k].pos,
                    "'=' in an " + upper(toks[(size_t)i].text) + " condition assigns a value; use '==' to compare."));
    }
}

void checkFixParallel(const std::vector<CsTok>& toks, std::vector<ValidationIssue>& issues) {
    int depth = 0;
    bool any = false;
    for (const CsTok& t : toks) {
        if (t.kind != CsKind::Word) continue;
        if (isWordIs(t, "FIXPARALLEL")) {
            any = true;
            if (depth > 0)
                issues.push_back(makeIssue("fixparallel.nested", t.pos,
                    "FIXPARALLEL can't be nested inside another FIXPARALLEL."));
            depth++;
        } else if (isWordIs(t, "ENDFIXPARALLEL") && depth > 0) depth--;
    }
    if (any) return;
    for (long i = 0; i < (long)toks.size(); i++)
        if (toks[(size_t)i].kind == CsKind::Word && isWordIs(toks[(size_t)i], "THREADVAR") &&
            statementStart(toks, i))
            issues.push_back(makeIssue("threadvar.outside-fixparallel", toks[(size_t)i].pos,
                "THREADVAR declares variables for FIXPARALLEL threads, but this script has no FIXPARALLEL — use VAR."));
}

void checkCommands(const std::vector<CsTok>& toks, std::vector<ValidationIssue>& issues) {
    for (long i = 0; i < (long)toks.size(); i++) {
        const CsTok& t = toks[(size_t)i];
        if (t.kind != CsKind::Word || !statementStart(toks, i)) continue;

        if (isWordIs(t, "DATACOPY")) {
            bool to = false;
            for (long k = i + 1; k < (long)toks.size() && !isOp(toks[(size_t)k], ";"); k++)
                if (toks[(size_t)k].kind == CsKind::Word && isWordIs(toks[(size_t)k], "TO")) {
                    to = true;
                    break;
                }
            if (!to)
                issues.push_back(makeIssue("datacopy.missing-to", t.pos,
                    "DATACOPY needs a source and a target: DATACOPY \"From\" TO \"To\";"));
        } else if ((isWordIs(t, "FIX") || isWordIs(t, "FIXPARALLEL") || isWordIs(t, "EXCLUDE")) &&
                   i + 2 < (long)toks.size() && isOp(toks[(size_t)i + 1], "(") && isOp(toks[(size_t)i + 2], ")")) {
            issues.push_back(makeIssue("fix.empty", t.pos, upper(t.text) + " () has no members."));
        }
    }
}

void checkSmartCharacters(const std::string& script, std::vector<ValidationIssue>& issues) {
    // Blank comments and "member names" so their characters don't count.
    std::string code = rxReplace(script, "/\\*.*?\\*/|//[^\\n]*|\"[^\"\\n]*\"", [](const RxMatch& m) {
        std::string out;
        for (char c : m.str(0)) out += c == '\n' ? '\n' : ' ';
        return out;
    }, rxSingleline);

    struct Smart { const char* utf8; const char* what; };
    static const Smart smart[] = {
        {"\u201c", "\u201c (curly quote) — use \""}, {"\u201d", "\u201d (curly quote) — use \""},
        {"\u2018", "\u2018 (curly quote) — use '"}, {"\u2019", "\u2019 (curly quote) — use '"},
        {"\u2013", "\u2013 (en dash) — use -"}, {"\u2014", "\u2014 (em dash) — use -"},
        {"\u00a0", "a non-breaking space — use a normal space"},
    };
    for (const Smart& s : smart) {
        size_t pos = 0;
        while ((pos = code.find(s.utf8, pos)) != std::string::npos) {
            issues.push_back(makeIssue("text.smart-characters", (long)pos,
                std::string("Found ") + s.what + ". Essbase doesn't accept it in calc script code."));
            pos += strlen(s.utf8);
        }
    }
}

void checkSubstitutionVariables(const std::vector<CsTok>& toks, const ValidationContext* ctx,
                                std::vector<ValidationIssue>& issues) {
    if (!ctx || !ctx->metadata.hasVariables()) return;
    ISet reported;
    for (const CsTok& t : toks) {
        if (t.kind != CsKind::SubVar) continue;
        if (!reported.insert(t.text).second) continue;
        auto problem = CalcScriptChecks::subVarProblem(ctx->metadata, t.text, ctx->cube);
        if (problem)
            issues.push_back(makeIssue(startsWith(*problem, "exists") ? "subvar.wrong-cube" : "subvar.unknown",
                                       t.pos, "&" + t.text + " " + *problem));
    }
}

void checkMembers(const std::vector<CsTok>& toks, const ISet& keywords, const ValidationContext* ctx,
                  std::vector<ValidationIssue>& issues) {
    if (!ctx || !ctx->metadata.hasDimensions()) return;
    const EpmMetadata& md = ctx->metadata;

    ISet variables = declaredVariables(toks);
    ISet reported;
    std::vector<std::pair<std::string, int>> functions;   // (name, depth)
    int depth = 0;
    bool skipStatement = false;
    int braces = 0;
    long templateUntil = -1;

    for (long i = 0; i < (long)toks.size(); i++) {
        const CsTok& t = toks[(size_t)i];
        if (isOp(t, "{")) { braces++; continue; }
        if (isOp(t, "}")) { braces = std::max(0, braces - 1); continue; }
        if (braces == 0 && statementStart(toks, i) && t.kind == CsKind::Word)
            skipStatement = CalcScriptChecks::isNonMemberStatement(t.text);
        if (isOp(t, ";")) {
            if (braces == 0) skipStatement = false;
            continue;
        }
        if (braces > 0) continue;
        if (isOp(t, "%") && i + 2 < (long)toks.size() && isWordIs(toks[(size_t)i + 1], "Template")) {
            templateUntil = matchParenToks(toks, i + 2);
            continue;
        }
        if (i <= templateUntil) continue;

        if (isOp(t, "(")) {
            depth++;
            if (i > 0 && toks[(size_t)i - 1].kind == CsKind::Function)
                functions.emplace_back(toks[(size_t)i - 1].text, depth);
            continue;
        }
        if (isOp(t, ")")) {
            if (!functions.empty() && functions.back().second == depth) functions.pop_back();
            depth--;
            continue;
        }
        if (skipStatement) continue;

        bool memberContext = functions.empty() || CalcScriptChecks::isMemberFunction(functions.back().first);
        if (!memberContext) continue;

        std::string name, rule;
        if (t.kind == CsKind::String) {
            name = t.text;
            if (name.empty() || name.find_first_of("[{$&") != std::string::npos) continue;
            rule = "member.unknown";
        } else if (t.kind == CsKind::Word) {
            name = t.text;
            if (keywords.count(name) || variables.count(name)) continue;
            if (i > 0 && isOp(toks[(size_t)i - 1], "[")) continue;
            if (i + 1 < (long)toks.size() && isOp(toks[(size_t)i + 1], ":")) continue;
            rule = "member.unknown-unquoted";
        } else continue;

        bool cubeKnown = md.hasCube(ctx->cube);
        if (!md.dimensionsOfMember(name, cubeKnown ? ctx->cube : "").empty()) continue;
        if (!reported.insert(rule + ":" + name).second) continue;
        std::vector<std::string> elsewhere = cubeKnown ? md.dimensionsOfMember(name) : std::vector<std::string>{};
        std::string shown = t.kind == CsKind::String ? "\"" + name + "\"" : name;
        if (!elsewhere.empty()) {
            std::vector<std::string> cubes;
            for (const auto& c : md.dims->byCube) {
                bool has = false;
                for (const auto& d : c.second)
                    for (const std::string& mem : d.second.members)
                        if (ieq(mem, name)) { has = true; break; }
                if (has) cubes.push_back(c.first);
            }
            std::sort(cubes.begin(), cubes.end());
            issues.push_back(makeIssue("member.not-in-cube", t.pos,
                shown + " is a member of " + join(elsewhere, " / ") + " but not valid in " + ctx->cube +
                " (it is in " + join(cubes, ", ") + ")."));
            continue;
        }
        issues.push_back(makeIssue(rule, t.pos,
            shown + " is not a member or alias of any dimension (dimensions downloaded " +
            (md.dims ? md.dims->pulledAt : "") + ")."));
    }
}

// ---- statement ends ----

bool newLineBetween(const std::string& script, const CsTok& a, const CsTok& b) {
    if (b.pos <= a.pos) return false;
    return script.find('\n', (size_t)a.pos) < (size_t)b.pos;
}

void checkStatementEnds(const std::string& script, const std::vector<CsTok>& toks,
                        const CalcScriptCatalog& catalog, const ISet& keywords, bool isTemplate,
                        std::vector<ValidationIssue>& issues) {
    static const ISet blockOpens{"FIX", "FIXPARALLEL", "EXCLUDE", "LOOP", "IF", "ELSEIF"};
    static const ISet blockEnds{"ENDFIX", "ENDFIXPARALLEL", "ENDEXCLUDE", "ENDLOOP", "ENDIF", "ELSE"};
    static const ISet joiners{"AND", "OR", "NOT", "TO"};

    ISet commandWords{"SET"};
    for (const std::string& cmd : catalog.commands) {
        std::vector<std::string> words = split(cmd, ' ');
        if (!words.empty()) commandWords.insert(words[0]);
    }

    std::vector<long> closers;
    long open = -1, prev = -1;

    auto missing = [&](const std::string& where) {
        issues.push_back(makeIssue("syntax.missing-semicolon", toks[(size_t)prev].pos,
            "This statement doesn't end with ';' (" + where + "). Every formula and command needs one; "
            "FIX, IF, LOOP and their ENDs, and \"Member\"( … ) blocks don't."));
    };
    auto canEnd = [&](const CsTok& t) {
        if (t.kind == CsKind::String || t.kind == CsKind::Number || t.kind == CsKind::Rtp ||
            t.kind == CsKind::SubVar || t.kind == CsKind::Missing || t.kind == CsKind::Planning)
            return true;
        if (t.kind == CsKind::Word && !joiners.count(t.text) && !commandWords.count(t.text)) return true;
        return isOp(t, ")") || isOp(t, "}");
    };
    auto canStart = [&](const CsTok& t) {
        if (t.kind == CsKind::String || t.kind == CsKind::Rtp || t.kind == CsKind::Function || isOp(t, "%"))
            return true;
        return t.kind == CsKind::Word && !joiners.count(t.text);
    };

    long i = 0;
    while (i < (long)toks.size()) {
        const CsTok& t = toks[(size_t)i];

        if (!closers.empty() && i == closers.back()) {
            if (open >= 0) missing("the member block closes on the next ')'");
            open = -1;
            closers.pop_back();
            i++;
            continue;
        }
        if (isOp(t, ";")) {
            open = -1;
            i++;
            continue;
        }

        if (open >= 0) {
            bool blockWord = t.kind == CsKind::Word &&
                             (blockOpens.count(t.text) || blockEnds.count(t.text)) &&
                             !isOp(toks[(size_t)prev], "->");
            if (blockWord) {
                missing(upper(t.text) + " follows it");
                open = -1;
                continue;   // t starts the next statement
            }
            if (canEnd(toks[(size_t)prev]) && canStart(t) && newLineBetween(script, toks[(size_t)prev], t)) {
                missing("the next line starts another statement");
                open = -1;
                continue;
            }
            if (isOp(t, "(") || isOp(t, "{")) {
                long close = isOp(t, "(") ? matchParenToks(toks, i) : matchBraceToks(toks, i);
                if (close < 0) return;
                prev = close;
                i = close + 1;
                continue;
            }
            prev = i;
            i++;
            continue;
        }

        // ---- a statement starts at t ----
        if (t.kind == CsKind::Word && blockOpens.count(t.text)) {
            i++;
            if (i < (long)toks.size() && isOp(toks[(size_t)i], "(")) {
                long close = matchParenToks(toks, i);
                if (close < 0) return;
                i = close + 1;
            }
            continue;
        }
        if (t.kind == CsKind::Word && blockEnds.count(t.text)) { i++; continue; }
        if (isOp(t, "%") && i + 2 < (long)toks.size() && isWordIs(toks[(size_t)i + 1], "Template") &&
            isOp(toks[(size_t)i + 2], "(")) {
            long close = matchParenToks(toks, i + 2);
            if (close < 0) return;
            i = close + 1;
            continue;
        }
        bool head = t.kind == CsKind::String || t.kind == CsKind::Rtp ||
                    (t.kind == CsKind::Word && !keywords.count(t.text));
        if (head && i + 1 < (long)toks.size() && isOp(toks[(size_t)i + 1], "(")) {
            long close = matchParenToks(toks, i + 1);
            if (close < 0) return;
            closers.push_back(close);
            i += 2;
            continue;
        }
        open = prev = i;
        i++;
    }
    if (open >= 0 && !isTemplate) missing("the script ends");
}

} // namespace

std::vector<ValidationIssue> validate(const std::string& scriptIn, const CalcScriptCatalog& catalog,
                                      const VariableDictionary* dictionary, bool isTemplate,
                                      const ValidationContext* context) {
    const std::string& script = scriptIn;
    CalcScriptLexer lexer = CalcScriptLexer::run(script);
    std::vector<ValidationIssue> raw = lexer.issues;
    const std::vector<CsTok>& toks = lexer.tokens;
    ISet keywords = catalogKeywords(catalog);

    if (!isTemplate) {
        checkStructure(toks, catalog, raw);
        checkOtherBrackets(toks, raw);
    }
    checkFunctions(toks, catalog, raw);
    checkSetOptions(toks, catalog, raw);
    checkPrompts(toks, dictionary, raw);
    // CalcScriptChecks.Run:
    checkTemplates(toks, context, raw);
    checkMemberBlocks(toks, keywords, raw);
    checkIfConditions(toks, raw);
    checkFixParallel(toks, raw);
    checkCommands(toks, raw);
    checkSmartCharacters(script, raw);
    checkSubstitutionVariables(toks, context, raw);
    checkMembers(toks, keywords, context, raw);
    checkStatementEnds(script, toks, catalog, keywords, isTemplate, raw);

    return finishIssues(script, std::move(raw),
                        [&](const std::string& id) { return catalog.severityOf(id); });
}

} // namespace CalcScriptValidator

// ---------------------------------------------------------------- CalcScriptCatalog.cs

std::string CalcScriptCatalog::severityOf(const std::string& ruleId) const {
    auto it = rules.find(ruleId);
    return it != rules.end() ? lower(trim(it->second)) : "warning";
}

CalcScriptCatalog CalcScriptCatalog::defaults() {
    CalcScriptCatalog c;
    static const std::pair<const char*, const char*> defaultRules[] = {
        {"syntax.unbalanced-brackets", "error"},
        {"syntax.unterminated-string", "error"},
        {"syntax.unterminated-comment", "error"},
        {"syntax.unterminated-prompt", "error"},
        {"syntax.unterminated-expression", "error"},
        {"block.unbalanced", "error"},
        {"block.outside-member-block", "error"},
        {"function.unknown", "error"},
        {"function.argument-count", "error"},
        {"function.missing-parentheses", "error"},
        {"command.unknown-set", "warning"},
        {"rtp.unknown-variable", "warning"},
        {"template.missing-argument", "error"},
        {"template.not-found", "warning"},
        {"template.unknown-dtp", "warning"},
        {"block.command-in-member-block", "error"},
        {"if.assignment", "error"},
        {"fixparallel.nested", "error"},
        {"threadvar.outside-fixparallel", "warning"},
        {"datacopy.missing-to", "error"},
        {"fix.empty", "error"},
        {"text.smart-characters", "error"},
        {"subvar.unknown", "warning"},
        {"subvar.wrong-cube", "warning"},
        {"member.unknown", "warning"},
        {"member.unknown-unquoted", "off"},
        {"member.not-in-cube", "warning"},
        {"syntax.missing-semicolon", "error"},
    };
    for (const auto& kv : defaultRules) c.rules[kv.first] = kv.second;
    c.blocks = {
        {"FIX", "ENDFIX", {}, false},
        {"FIXPARALLEL", "ENDFIXPARALLEL", {}, false},
        {"EXCLUDE", "ENDEXCLUDE", {}, false},
        {"LOOP", "ENDLOOP", {}, false},
        {"IF", "ENDIF", {"ELSEIF", "ELSE"}, true},
    };
    c.commands = {
        "AGG", "ARRAY", "CALC ALL", "CALC AVERAGE", "CALC DIM", "CALC FIRST", "CALC LAST",
        "CALC TWOPASS", "CCONV", "CLEARBLOCK", "CLEARCCTRACK", "CLEARDATA", "DATACOPY",
        "DATAEXPORT", "DATAEXPORTCOND", "DATAIMPORTBIN", "DATAMERGE", "POSTFIXPARALLEL",
        "THREADVAR", "USE_MDX_INSERT", "VAR",
    };
    c.setOptions = {
        "AGGMISSG", "CACHE", "CALCDIAGNOSTICS", "CALCPARALLEL", "CALCTASKDIMS", "CCTRACKCALC",
        "CLEARUPDATESTATUS", "COPYMISSINGBLOCK", "CREATEBLOCKONEQ", "CREATENONMISSINGBLK",
        "DATAEXPORTOPTIONS", "DATAIMPORTIGNORETIMESTAMP", "EMPTYMEMBERSETS", "FRMLBOTTOMUP",
        "FRMLRTDYNAMIC", "HYBRIDBSOINCALCSCRIPT", "MSG", "NOTICE", "REMOTECALC",
        "RUNTIMESUBVARS", "SCAPERSPECTIVE", "TRACE", "TRACEID", "UPDATECALC", "UPTOLOCAL",
        "LOCKBLOCK", "CALCHASHTBL", "MSG", "NOTICE",
    };
    c.functions = essbaseFunctions();
    std::vector<CalcFunction> cm = calcManagerFunctions();
    c.functions.insert(c.functions.end(), cm.begin(), cm.end());
    c.functions.push_back({"@HSPNUMTOSTRING", 1, 1, "@HspNumToString(number)", "Planning"});
    c.constants = {"@_TRUE", "@_FALSE"};
    return c;
}

std::string CalcScriptCatalog::filePath() {
    return pathJoin(ConfigStore::settingsDir(), "calcscript_catalog.json");
}

static JPtr catalogToJson(const CalcScriptCatalog& c) {
    JPtr root = JValue::makeObject();
    JPtr rules = JValue::makeObject();
    for (const auto& kv : c.rules) rules->set(kv.first, JValue::makeString(kv.second));
    root->set("Rules", rules);
    JPtr functions = JValue::makeArray();
    for (const CalcFunction& f : c.functions) {
        JPtr o = JValue::makeObject();
        o->set("Name", JValue::makeString(f.name));
        o->set("MinArgs", JValue::makeInt(f.minArgs));
        o->set("MaxArgs", JValue::makeInt(f.maxArgs));
        o->set("Syntax", JValue::makeString(f.syntax));
        o->set("Source", JValue::makeString(f.source));
        functions->push(o);
    }
    root->set("Functions", functions);
    JPtr constants = JValue::makeArray();
    for (const std::string& s : c.constants) constants->push(JValue::makeString(s));
    root->set("Constants", constants);
    JPtr blocks = JValue::makeArray();
    for (const CalcBlock& b : c.blocks) {
        JPtr o = JValue::makeObject();
        o->set("Open", JValue::makeString(b.open));
        o->set("Close", JValue::makeString(b.close));
        JPtr mid = JValue::makeArray();
        for (const std::string& m : b.middle) mid->push(JValue::makeString(m));
        o->set("Middle", mid);
        o->set("RequiresMemberBlock", JValue::makeBool(b.requiresMemberBlock));
        blocks->push(o);
    }
    root->set("Blocks", blocks);
    JPtr commands = JValue::makeArray();
    for (const std::string& s : c.commands) commands->push(JValue::makeString(s));
    root->set("Commands", commands);
    JPtr setOptions = JValue::makeArray();
    for (const std::string& s : c.setOptions) setOptions->push(JValue::makeString(s));
    root->set("SetOptions", setOptions);
    return root;
}

static std::vector<std::string> jsonStringArray(const JPtr& o, const char* key) {
    std::vector<std::string> out;
    if (!o) return out;
    JPtr a = o->get(key);
    if (a && a->isArray())
        for (const JPtr& x : a->arr)
            if (x && x->isString()) out.push_back(x->s);
    return out;
}

void CalcScriptCatalog::save(const CalcScriptCatalog& cfg) {
    writeFile(filePath(), catalogToJson(cfg)->dump(true));
}

CalcScriptCatalog CalcScriptCatalog::load() {
    CalcScriptCatalog defaultsCfg = defaults();
    auto text = readFile(filePath());
    if (!text) {
        save(defaultsCfg);
        return defaultsCfg;
    }
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return defaultsCfg;

    CalcScriptCatalog cfg;
    if (JPtr rules = root->get("Rules"); rules && rules->isObject())
        for (const auto& kv : rules->obj)
            if (kv.second && kv.second->isString()) cfg.rules[kv.first] = kv.second->s;
    for (const auto& kv : defaultsCfg.rules)
        if (!cfg.rules.count(kv.first)) cfg.rules[kv.first] = kv.second;

    if (JPtr functions = root->get("Functions"); functions && functions->isArray())
        for (const JPtr& o : functions->arr) {
            if (!o || !o->isObject()) continue;
            CalcFunction f;
            if (const std::string* s = o->getString("Name")) f.name = *s;
            if (JPtr v = o->get("MinArgs"); v && v->type == json::JType::Int) f.minArgs = (int)v->i;
            if (JPtr v = o->get("MaxArgs"); v && v->type == json::JType::Int) f.maxArgs = (int)v->i;
            if (const std::string* s = o->getString("Syntax")) f.syntax = *s;
            if (const std::string* s = o->getString("Source")) f.source = *s;
            cfg.functions.push_back(f);
        }
    ISet known;
    for (const CalcFunction& f : cfg.functions) known.insert(f.name);
    for (const CalcFunction& f : defaultsCfg.functions)
        if (!known.count(f.name)) cfg.functions.push_back(f);

    if (JPtr blocks = root->get("Blocks"); blocks && blocks->isArray())
        for (const JPtr& o : blocks->arr) {
            if (!o || !o->isObject()) continue;
            CalcBlock b;
            if (const std::string* s = o->getString("Open")) b.open = *s;
            if (const std::string* s = o->getString("Close")) b.close = *s;
            b.middle = jsonStringArray(o, "Middle");
            if (JPtr v = o->get("RequiresMemberBlock"); v && v->type == json::JType::Bool)
                b.requiresMemberBlock = v->b;
            cfg.blocks.push_back(b);
        }
    ISet blockOpens;
    for (const CalcBlock& b : cfg.blocks) blockOpens.insert(b.open);
    for (const CalcBlock& b : defaultsCfg.blocks)
        if (!blockOpens.count(b.open)) cfg.blocks.push_back(b);

    auto unionList = [](std::vector<std::string> mine, const std::vector<std::string>& defaultsList) {
        ISet seen(mine.begin(), mine.end());
        for (const std::string& s : defaultsList)
            if (seen.insert(s).second) mine.push_back(s);
        return mine;
    };
    cfg.commands = unionList(jsonStringArray(root, "Commands"), defaultsCfg.commands);
    cfg.setOptions = unionList(jsonStringArray(root, "SetOptions"), defaultsCfg.setOptions);
    cfg.constants = unionList(jsonStringArray(root, "Constants"), defaultsCfg.constants);
    return cfg;
}

// ---------------------------------------------------------------- GroovyValidationConfig.cs

std::string GroovyValidationConfig::severityOf(const std::string& ruleId) const {
    auto it = rules.find(ruleId);
    return it != rules.end() ? lower(trim(it->second)) : "warning";
}

GroovyValidationConfig GroovyValidationConfig::defaults() {
    GroovyValidationConfig c;
    static const std::pair<const char*, const char*> defaultRules[] = {
        {"syntax.unbalanced-brackets", "error"},
        {"syntax.unterminated-string", "error"},
        {"syntax.unterminated-comment", "error"},
        {"undeclared-variable", "error"},
        {"unknown-function", "warning"},
        {"binding-assignment", "warning"},
        {"rtps.not-declared", "warning"},
        {"rtps.unknown-variable", "warning"},
        {"rtps.type-usage", "warning"},
        {"api.unknown-member", "warning"},
        {"api.argument-count", "warning"},
        {"api.deprecated", "warning"},
        {"grid.not-closed", "warning"},
        {"rtps.unused", "warning"},
        {"if.assignment", "warning"},
        {"string.single-quoted-interpolation", "warning"},
        {"uservar.unknown", "warning"},
        {"uservar.wrong-dimension", "warning"},
        {"subvar.unknown", "warning"},
        {"subvar.wrong-cube", "warning"},
        {"dimension.unknown", "warning"},
        {"member.unknown", "warning"},
    };
    for (const auto& kv : defaultRules) c.rules[kv.first] = kv.second;
    c.knownApiMembers = {"DataGridDefinitionBuilder.addPov"};
    c.restrictedDefaultsVersion = CurrentRestrictedDefaultsVersion;
    c.knownGlobals = {
        "operation", "rtps", "rule",
        "it", "this", "super", "binding", "args", "out", "owner", "delegate", "metaClass",
        "java", "javax", "groovy", "oracle",
    };
    c.knownFunctions = {
        "println", "print", "printf", "sprintf", "sleep", "evaluate",
        "throwVetoException", "messageBundle", "messageBundleLoader",
        "cscParams", "executeJob", "currentTimeMillis", "csvWriter", "csvIterator",
        "json", "getEpmAutomate",
    };
    c.restricted = {
        {"\\bSystem\\s*\\.\\s*exit\\b", "System.exit is not allowed in EPM Groovy rules.", "warning"},
        {"\\bRuntime\\s*\\.\\s*getRuntime\\b", "Runtime access is blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bProcessBuilder\\b", "Starting processes is blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bnew\\s+File\\s*\\(", "File system access is blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bThread\\s*\\.", "Threads are blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bClass\\s*\\.\\s*forName\\b", "Reflection (Class.forName) is blocked by the EPM Groovy sandbox.", "warning"},
        {"@Grab\\b", "@Grab (downloading libraries) is not available in EPM.", "warning"},
        {"\\.execute\\s*\\(\\s*\\)", "Executing commands is blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bnew\\s+(?:java\\.net\\.)?URL\\s*\\(",
         "Network access (URL) is blocked by the EPM Groovy sandbox; use the EPM connection APIs.", "warning"},
        {"\\b(?:Server)?Socket\\b", "Sockets are blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bGroovyShell\\b|\\bEval\\s*\\.",
         "Evaluating code at run time (GroovyShell / Eval) is blocked by the EPM Groovy sandbox.", "warning"},
        {"\\bSystem\\s*\\.\\s*(?:getProperty|getenv|setProperty)\\b",
         "System properties and environment variables are blocked by the EPM Groovy sandbox.", "warning"},
        {"\\.metaClass\\s*\\.\\s*\\w+\\s*=",
         "Changing classes through metaClass is blocked by the EPM Groovy sandbox.", "warning"},
    };
    return c;
}

std::string GroovyValidationConfig::filePath() {
    return pathJoin(ConfigStore::settingsDir(), "groovy_validation.json");
}

void GroovyValidationConfig::save(const GroovyValidationConfig& cfg) {
    JPtr root = JValue::makeObject();
    JPtr rules = JValue::makeObject();
    for (const auto& kv : cfg.rules) rules->set(kv.first, JValue::makeString(kv.second));
    root->set("Rules", rules);
    JPtr globals = JValue::makeArray();
    for (const std::string& s : cfg.knownGlobals) globals->push(JValue::makeString(s));
    root->set("KnownGlobals", globals);
    JPtr functions = JValue::makeArray();
    for (const std::string& s : cfg.knownFunctions) functions->push(JValue::makeString(s));
    root->set("KnownFunctions", functions);
    JPtr restricted = JValue::makeArray();
    for (const RestrictedPattern& p : cfg.restricted) {
        JPtr o = JValue::makeObject();
        o->set("Pattern", JValue::makeString(p.pattern));
        o->set("Message", JValue::makeString(p.message));
        o->set("Severity", JValue::makeString(p.severity));
        restricted->push(o);
    }
    root->set("Restricted", restricted);
    JPtr apiMembers = JValue::makeArray();
    for (const std::string& s : cfg.knownApiMembers) apiMembers->push(JValue::makeString(s));
    root->set("KnownApiMembers", apiMembers);
    root->set("RestrictedDefaultsVersion", JValue::makeInt(cfg.restrictedDefaultsVersion));
    writeFile(filePath(), root->dump(true));
}

GroovyValidationConfig GroovyValidationConfig::load() {
    GroovyValidationConfig defaultsCfg = defaults();
    auto text = readFile(filePath());
    if (!text) {
        save(defaultsCfg);
        return defaultsCfg;
    }
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return defaultsCfg;

    GroovyValidationConfig cfg;
    if (JPtr rules = root->get("Rules"); rules && rules->isObject())
        for (const auto& kv : rules->obj)
            if (kv.second && kv.second->isString()) cfg.rules[kv.first] = kv.second->s;
    for (const auto& kv : defaultsCfg.rules)
        if (!cfg.rules.count(kv.first)) cfg.rules[kv.first] = kv.second;
    cfg.knownGlobals = root->hasKey("KnownGlobals") ? jsonStringArray(root, "KnownGlobals") : defaultsCfg.knownGlobals;
    cfg.knownFunctions = root->hasKey("KnownFunctions") ? jsonStringArray(root, "KnownFunctions") : defaultsCfg.knownFunctions;
    cfg.knownApiMembers = root->hasKey("KnownApiMembers") ? jsonStringArray(root, "KnownApiMembers") : defaultsCfg.knownApiMembers;
    if (JPtr restricted = root->get("Restricted"); restricted && restricted->isArray()) {
        for (const JPtr& o : restricted->arr) {
            if (!o || !o->isObject()) continue;
            RestrictedPattern p;
            if (const std::string* s = o->getString("Pattern")) p.pattern = *s;
            if (const std::string* s = o->getString("Message")) p.message = *s;
            if (const std::string* s = o->getString("Severity")) p.severity = *s;
            cfg.restricted.push_back(p);
        }
    } else cfg.restricted = defaultsCfg.restricted;
    if (JPtr v = root->get("RestrictedDefaultsVersion"); v && v->type == json::JType::Int)
        cfg.restrictedDefaultsVersion = (int)v->i;

    if (cfg.restrictedDefaultsVersion < CurrentRestrictedDefaultsVersion) {
        ISet have;
        for (const RestrictedPattern& r : cfg.restricted) have.insert(r.pattern);
        size_t from = cfg.restrictedDefaultsVersion < 2 ? 8 : defaultsCfg.restricted.size();
        for (size_t k = from; k < defaultsCfg.restricted.size(); k++)
            if (!have.count(defaultsCfg.restricted[k].pattern))
                cfg.restricted.push_back(defaultsCfg.restricted[k]);
        cfg.restrictedDefaultsVersion = CurrentRestrictedDefaultsVersion;
        save(cfg);
    }
    return cfg;
}

} // namespace cse
