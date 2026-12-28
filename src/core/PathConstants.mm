// Port of PathConstants.cs. Separators are POSIX here; the artifact-name escapes
// stay the Windows set, because EPM's own exports use them and the pulled files
// must round-trip by name on every platform.
#include "PathConstants.h"
#include "CseUtil.h"

namespace cse {
namespace PathConstants {

static const char* kInvalid = "/\\:*?\"<>|";

std::string getScriptsDirName(const std::string& connectionName) {
    std::string t = trim(connectionName);
    if (t.empty()) return ScriptsDirName;
    std::string safe;
    for (char c : connectionName) safe += strchr(kInvalid, c) && c != '\0' ? '_' : c;
    safe = trim(safe);
    return (safe.empty() ? std::string(ScriptsDirName) : safe) + ".Scripts";
}

std::string getScriptsRootPath(const std::string& localFolderPath, const std::string& connectionName) {
    return pathJoin(localFolderPath, CalcManagerDirName, getScriptsDirName(connectionName));
}

std::string toFileName(const std::string& artifactName) {
    // "." and ".." would name the folder itself or its parent.
    std::string trimmedDots = artifactName;
    size_t firstNonDot = trimmedDots.find_first_not_of('.');
    if (firstNonDot == std::string::npos && !artifactName.empty())
        return replaceAll(artifactName, ".", "%2E");

    std::string out;
    out.reserve(artifactName.size());
    for (unsigned char c : artifactName) {
        if (c != 0 && strchr(kInvalid, (char)c)) {
            char buf[8];
            snprintf(buf, sizeof(buf), "%%%02X", c);
            out += buf;
        } else out += (char)c;
    }
    return out;
}

std::string fromFileName(const std::string& fileName) {
    // Only the escapes toFileName produces are decoded: %2F %5C %3A %2A %3F %22 %3C %3E %7C
    static const char* codes[] = {"2F", "5C", "3A", "2A", "3F", "22", "3C", "3E", "7C"};
    std::string out;
    out.reserve(fileName.size());
    for (size_t i = 0; i < fileName.size(); i++) {
        if (fileName[i] == '%' && i + 2 < fileName.size()) {
            std::string hex = upper(fileName.substr(i + 1, 2));
            bool known = false;
            for (const char* c : codes)
                if (hex == c) { known = true; break; }
            if (known) {
                out += (char)strtol(hex.c_str(), nullptr, 16);
                i += 2;
                continue;
            }
        }
        out += fileName[i];
    }
    return out;
}

bool isSafeRelativePath(const std::string& root, const std::string& relative) {
    if (relative.empty()) return false;
    if (relative[0] == '/' || relative[0] == '\\') return false;
    if (relative.find(':') != std::string::npos) return false;
    // Windows checks GetInvalidPathChars; control characters cover the practical set.
    for (unsigned char c : relative)
        if (c < 0x20) return false;
    // Split on both separators, as the Windows code does.
    std::string norm = replaceAll(relative, "\\", "/");
    for (const std::string& part : split(norm, '/')) {
        if (part.empty()) return false;
        if (part.find_first_not_of('.') == std::string::npos) return false;   // "." / ".."
    }
    std::string full = fullPath(pathJoin(root, norm));
    std::string rootFull = trimEnd(fullPath(root), "/") + "/";
    return istartsWith(full, rootFull);
}

} // namespace PathConstants
} // namespace cse
