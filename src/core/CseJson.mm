// CalcStudioEPM.macos — ordered JSON. See CseJson.h.
#include "CseJson.h"
#include "CseUtil.h"

#include <cmath>
#include <cstdio>
#include <cstring>

namespace cse { namespace json {

JPtr JValue::makeNull()   { auto v = std::make_shared<JValue>(); v->type = JType::Null; return v; }
JPtr JValue::makeBool(bool b)   { auto v = std::make_shared<JValue>(); v->type = JType::Bool; v->b = b; return v; }
JPtr JValue::makeInt(long long i) { auto v = std::make_shared<JValue>(); v->type = JType::Int; v->i = i; return v; }
JPtr JValue::makeDouble(double d) { auto v = std::make_shared<JValue>(); v->type = JType::Double; v->d = d; return v; }
JPtr JValue::makeString(const std::string& s) { auto v = std::make_shared<JValue>(); v->type = JType::String; v->s = s; return v; }
JPtr JValue::makeArray()  { auto v = std::make_shared<JValue>(); v->type = JType::Array; return v; }
JPtr JValue::makeObject() { auto v = std::make_shared<JValue>(); v->type = JType::Object; return v; }

JPtr JValue::get(const std::string& key) const {
    for (const auto& kv : obj)
        if (kv.first == key) return kv.second;
    return nullptr;
}
const std::string* JValue::getString(const std::string& key) const {
    JPtr v = get(key);
    return v && v->type == JType::String ? &v->s : nullptr;
}
void JValue::set(const std::string& key, const JPtr& v) {
    for (auto& kv : obj)
        if (kv.first == key) { kv.second = v; return; }
    obj.emplace_back(key, v);
}
void JValue::removeKey(const std::string& key) {
    for (size_t k = 0; k < obj.size(); k++)
        if (obj[k].first == key) { obj.erase(obj.begin() + (long)k); return; }
}

std::string JValue::asString() const {
    switch (type) {
        case JType::String: return s;
        case JType::Bool:   return b ? "True" : "False";   // Json.NET (string) gives "True"? No —
        // (string)JToken for a boolean gives "True"/"False" via Convert; but IpmList.Show
        // handles booleans itself, and the port's callers never stringify booleans this way.
        case JType::Int: {
            char buf[32];
            snprintf(buf, sizeof(buf), "%lld", i);
            return buf;
        }
        case JType::Double: {
            JPtr self = std::make_shared<JValue>(*this);
            return numberText(self);
        }
        default: return "";
    }
}

JPtr JValue::clone() const {
    auto v = std::make_shared<JValue>();
    v->type = type; v->b = b; v->i = i; v->d = d; v->s = s;
    for (const JPtr& a : arr) v->arr.push_back(a ? a->clone() : nullptr);
    for (const auto& kv : obj) v->obj.emplace_back(kv.first, kv.second ? kv.second->clone() : nullptr);
    return v;
}

bool JValue::deepEquals(const JPtr& a, const JPtr& b) {
    if (!a || !b) return (!a || a->isNull()) && (!b || b->isNull());
    if (a->type != b->type) {
        // Json.NET treats 1 (int) and 1.0 (float) as equal numbers.
        if (a->isNumber() && b->isNumber()) {
            double x = a->type == JType::Int ? (double)a->i : a->d;
            double y = b->type == JType::Int ? (double)b->i : b->d;
            return x == y;
        }
        return false;
    }
    switch (a->type) {
        case JType::Null:   return true;
        case JType::Bool:   return a->b == b->b;
        case JType::Int:    return a->i == b->i;
        case JType::Double: return a->d == b->d;
        case JType::String: return a->s == b->s;
        case JType::Array:
            if (a->arr.size() != b->arr.size()) return false;
            for (size_t k = 0; k < a->arr.size(); k++)
                if (!deepEquals(a->arr[k], b->arr[k])) return false;
            return true;
        case JType::Object:
            // JToken.DeepEquals on objects ignores property ORDER but needs the same set.
            if (a->obj.size() != b->obj.size()) return false;
            for (const auto& kv : a->obj) {
                JPtr other = b->get(kv.first);
                if (!other && !(kv.second == nullptr || kv.second->isNull())) return false;
                if (!deepEquals(kv.second, other ? other : makeNull())) return false;
            }
            return true;
    }
    return false;
}

// ---------------------------------------------------------------- serialization

static void escapeJson(const std::string& s, std::string& out) {
    out += '"';
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else out += (char)c;
        }
    }
    out += '"';
}

std::string numberText(const JPtr& v) {
    if (!v) return "";
    if (v->type == JType::Int) {
        char buf[32];
        snprintf(buf, sizeof(buf), "%lld", v->i);
        return buf;
    }
    if (v->type != JType::Double) return v->asString();
    double d = v->d;
    if (std::isnan(d)) return "NaN";
    if (std::isinf(d)) return d > 0 ? "Infinity" : "-Infinity";
    // Shortest round-trip: try increasing precision.
    char buf[64];
    for (int prec = 1; prec <= 17; prec++) {
        snprintf(buf, sizeof(buf), "%.*g", prec, d);
        double back = strtod(buf, nullptr);
        if (back == d) break;
    }
    return buf;
}

static void dumpValue(const JValue* v, std::string& out, bool indented, int depth) {
    auto newline = [&](int dep) {
        if (!indented) return;
        out += '\n';
        out.append((size_t)dep * 2, ' ');
    };
    if (!v) { out += "null"; return; }
    switch (v->type) {
        case JType::Null:   out += "null"; return;
        case JType::Bool:   out += v->b ? "true" : "false"; return;
        case JType::Int: {
            char buf[32];
            snprintf(buf, sizeof(buf), "%lld", v->i);
            out += buf;
            return;
        }
        case JType::Double: {
            std::string t = numberText(std::make_shared<JValue>(*v));
            // JSON requires a numeric literal; Json.NET writes x.0 for whole doubles.
            if (t.find_first_of(".eEnI") == std::string::npos) t += ".0";
            out += t;
            return;
        }
        case JType::String: escapeJson(v->s, out); return;
        case JType::Array:
            if (v->arr.empty()) { out += "[]"; return; }
            out += '[';
            for (size_t k = 0; k < v->arr.size(); k++) {
                if (k) out += ',';
                newline(depth + 1);
                dumpValue(v->arr[k].get(), out, indented, depth + 1);
            }
            newline(depth);
            out += ']';
            return;
        case JType::Object:
            if (v->obj.empty()) { out += "{}"; return; }
            out += '{';
            for (size_t k = 0; k < v->obj.size(); k++) {
                if (k) out += ',';
                newline(depth + 1);
                escapeJson(v->obj[k].first, out);
                out += indented ? ": " : ":";
                dumpValue(v->obj[k].second.get(), out, indented, depth + 1);
            }
            newline(depth);
            out += '}';
            return;
    }
}

std::string JValue::dump(bool indented) const {
    std::string out;
    dumpValue(this, out, indented, 0);
    return out;
}

// ---------------------------------------------------------------- parsing

namespace {
struct JParser {
    const std::string& s;
    size_t i = 0;
    bool ok = true;

    explicit JParser(const std::string& text) : s(text) {}

    void skipWs() {
        while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
    }
    bool fail() { ok = false; return false; }

    JPtr parseValue() {
        skipWs();
        if (i >= s.size()) { ok = false; return nullptr; }
        char c = s[i];
        if (c == '{') return parseObject();
        if (c == '[') return parseArray();
        if (c == '"') {
            std::string str;
            if (!parseString(str)) return nullptr;
            return JValue::makeString(str);
        }
        if (0 == s.compare(i, 4, "true"))  { i += 4; return JValue::makeBool(true); }
        if (0 == s.compare(i, 5, "false")) { i += 5; return JValue::makeBool(false); }
        if (0 == s.compare(i, 4, "null"))  { i += 4; return JValue::makeNull(); }
        return parseNumber();
    }
    JPtr parseObject() {
        JPtr o = JValue::makeObject();
        i++;   // {
        skipWs();
        if (i < s.size() && s[i] == '}') { i++; return o; }
        while (true) {
            skipWs();
            std::string key;
            if (i >= s.size() || s[i] != '"' || !parseString(key)) { ok = false; return nullptr; }
            skipWs();
            if (i >= s.size() || s[i] != ':') { ok = false; return nullptr; }
            i++;
            JPtr v = parseValue();
            if (!ok) return nullptr;
            o->obj.emplace_back(key, v);
            skipWs();
            if (i < s.size() && s[i] == ',') { i++; continue; }
            if (i < s.size() && s[i] == '}') { i++; return o; }
            ok = false;
            return nullptr;
        }
    }
    JPtr parseArray() {
        JPtr a = JValue::makeArray();
        i++;   // [
        skipWs();
        if (i < s.size() && s[i] == ']') { i++; return a; }
        while (true) {
            JPtr v = parseValue();
            if (!ok) return nullptr;
            a->arr.push_back(v);
            skipWs();
            if (i < s.size() && s[i] == ',') { i++; continue; }
            if (i < s.size() && s[i] == ']') { i++; return a; }
            ok = false;
            return nullptr;
        }
    }
    bool parseString(std::string& out) {
        i++;   // opening quote
        while (i < s.size()) {
            char c = s[i];
            if (c == '"') { i++; return true; }
            if (c != '\\') { out += c; i++; continue; }
            if (i + 1 >= s.size()) return fail();
            char e = s[i + 1];
            i += 2;
            switch (e) {
                case '"':  out += '"';  break;
                case '\\': out += '\\'; break;
                case '/':  out += '/';  break;
                case 'b':  out += '\b'; break;
                case 'f':  out += '\f'; break;
                case 'n':  out += '\n'; break;
                case 'r':  out += '\r'; break;
                case 't':  out += '\t'; break;
                case 'u': {
                    if (i + 4 > s.size()) return fail();
                    unsigned int cp = (unsigned int)strtoul(s.substr(i, 4).c_str(), nullptr, 16);
                    i += 4;
                    if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() && s[i] == '\\' && s[i + 1] == 'u') {
                        unsigned int lo = (unsigned int)strtoul(s.substr(i + 2, 4).c_str(), nullptr, 16);
                        if (lo >= 0xDC00 && lo <= 0xDFFF) {
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                            i += 6;
                        }
                    }
                    if (cp < 0x80) out += (char)cp;
                    else if (cp < 0x800) {
                        out += (char)(0xC0 | (cp >> 6));
                        out += (char)(0x80 | (cp & 0x3F));
                    } else if (cp < 0x10000) {
                        out += (char)(0xE0 | (cp >> 12));
                        out += (char)(0x80 | ((cp >> 6) & 0x3F));
                        out += (char)(0x80 | (cp & 0x3F));
                    } else {
                        out += (char)(0xF0 | (cp >> 18));
                        out += (char)(0x80 | ((cp >> 12) & 0x3F));
                        out += (char)(0x80 | ((cp >> 6) & 0x3F));
                        out += (char)(0x80 | (cp & 0x3F));
                    }
                    break;
                }
                default: return fail();
            }
        }
        return fail();
    }
    JPtr parseNumber() {
        size_t start = i;
        if (i < s.size() && (s[i] == '-' || s[i] == '+')) i++;
        bool isDouble = false;
        while (i < s.size()) {
            char c = s[i];
            if (c >= '0' && c <= '9') { i++; continue; }
            if (c == '.' || c == 'e' || c == 'E' || c == '+' || c == '-') {
                if (c == '.' || c == 'e' || c == 'E') isDouble = true;
                if ((c == '+' || c == '-') && !(i > start && (s[i-1] == 'e' || s[i-1] == 'E'))) break;
                i++;
                continue;
            }
            break;
        }
        std::string num = s.substr(start, i - start);
        if (num.empty() || num == "-" || num == "+") { ok = false; return nullptr; }
        if (!isDouble) {
            long long v;
            if (tryParseLong(num, v)) return JValue::makeInt(v);
        }
        return JValue::makeDouble(strtod(num.c_str(), nullptr));
    }
};
} // namespace

JPtr JValue::parse(const std::string& text, bool* okOut) {
    JParser p(text);
    JPtr v = p.parseValue();
    p.skipWs();
    bool ok = p.ok && v != nullptr && p.i == text.size();
    if (okOut) *okOut = ok;
    return ok ? v : nullptr;
}

}} // namespace cse::json
