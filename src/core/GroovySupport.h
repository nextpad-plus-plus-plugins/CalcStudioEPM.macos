// Port of Epm/Validation/GroovyLexer.cs, GroovyValidator.cs, GroovyChecks.cs,
// Epm/GroovyApi.cs and Epm/GroovyTypeInference.cs.
#pragma once

#include "Validation.h"

#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace cse {

// ---------------------------------------------------------------- GroovyApi.cs
class GroovyApi {
public:
    struct Method {
        std::string name;
        std::string params;     // "(String name, boolean flag)"
        std::string returns;
        bool isStatic = false;
        bool deprecated = false;
        std::string toString() const { return returns + " " + name + params; }
    };
    struct TypeInfo {
        std::string name;
        std::string package;
        std::string kind;
        std::vector<std::string> parents;
        std::vector<Method> methods;
        std::vector<std::string> constants;
        bool hasConstant(const std::string& c) const {
            for (const std::string& x : constants)
                if (x == c) return true;
            return false;
        }
    };

    std::map<std::string, std::string> bindings;   // operation → Operation …
    std::map<std::string, TypeInfo> types;

    // Where resources/groovy_api.json lives; the plugin sets it at startup.
    static void setResourcePath(const std::string& jsonPath);
    static const GroovyApi& instance();

    const TypeInfo* find(const std::string& typeName) const;
    static std::string baseName(const std::string& typeName);
    static std::string elementType(const std::string& typeName);   // "" when none
    std::vector<const Method*> allMethods(const TypeInfo* t) const;
    static std::string propertyOf(const Method& m);                 // "" when not a property getter
    std::string memberType(const TypeInfo* receiver, const std::string& member, bool isCall) const;
    std::vector<std::string> allMethodNames() const;
};

// ---------------------------------------------------------------- GroovyTypeInference.cs
namespace GroovyTypeInference {
struct Segment {
    std::string name;
    bool call = false;
};
std::vector<Segment> parseChain(const std::string& text);
long matchOpen(const std::string& s, long close, char open, char closer);
std::string resolveChain(const std::vector<Segment>& chain, const std::string& context,
                         const GroovyApi& api, int depth);
bool isLocalName(const std::string& name, const std::string& context);
}

} // namespace cse
