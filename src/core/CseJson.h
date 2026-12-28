// CalcStudioEPM.macos — a small JSON value with Json.NET-like semantics:
// object properties keep their insertion order (JObject does), integers and
// doubles stay distinct kinds, and serialization is deterministic, so
// "ToString(Formatting.None) changed?" comparisons work the same way.
#pragma once

#include <memory>
#include <string>
#include <vector>
#include <optional>

namespace cse { namespace json {

enum class JType { Null, Bool, Int, Double, String, Array, Object };

struct JValue;
using JPtr = std::shared_ptr<JValue>;

struct JValue {
    JType type = JType::Null;
    bool b = false;
    long long i = 0;
    double d = 0;
    std::string s;
    std::vector<JPtr> arr;
    std::vector<std::pair<std::string, JPtr>> obj;   // ordered properties

    static JPtr makeNull();
    static JPtr makeBool(bool v);
    static JPtr makeInt(long long v);
    static JPtr makeDouble(double v);
    static JPtr makeString(const std::string& v);
    static JPtr makeArray();
    static JPtr makeObject();

    bool isNull()   const { return type == JType::Null; }
    bool isObject() const { return type == JType::Object; }
    bool isArray()  const { return type == JType::Array; }
    bool isString() const { return type == JType::String; }
    bool isNumber() const { return type == JType::Int || type == JType::Double; }

    // ---- object access ----
    JPtr get(const std::string& key) const;                       // null ptr when absent
    const std::string* getString(const std::string& key) const;   // (string)obj["key"]
    void set(const std::string& key, const JPtr& v);              // keeps position; appends when new
    void removeKey(const std::string& key);
    bool hasKey(const std::string& key) const { return get(key) != nullptr; }

    // ---- array access ----
    void push(const JPtr& v) { arr.push_back(v); }

    // (string)token — Json.NET's string conversion for scalars; "" for null ptrs is the caller's job.
    std::string asString() const;

    JPtr clone() const;                                            // DeepClone
    static bool deepEquals(const JPtr& a, const JPtr& b);          // JToken.DeepEquals

    std::string dump(bool indented = false) const;                 // ToString(Formatting.None / Indented)

    static JPtr parse(const std::string& text, bool* ok = nullptr);
};

// Convenience: number→text the way Convert.ToString(value, InvariantCulture) shows it.
std::string numberText(const JPtr& v);

}} // namespace cse::json
