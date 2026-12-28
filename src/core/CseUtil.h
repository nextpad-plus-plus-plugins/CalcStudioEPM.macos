// CalcStudioEPM.macos — shared helpers (strings, paths, files, regex).
// Port of scattered helpers from the Windows C# source (see README).
#pragma once

#include <string>
#include <vector>
#include <functional>
#include <optional>
#include <map>
#include <set>

namespace cse {

// ---------------------------------------------------------------- strings

// Case-insensitive (ASCII) comparison — the port of StringComparison.OrdinalIgnoreCase.
bool ieq(const std::string& a, const std::string& b);
bool istartsWith(const std::string& s, const std::string& prefix);
bool iendsWith(const std::string& s, const std::string& suffix);
bool startsWith(const std::string& s, const std::string& prefix);
bool endsWith(const std::string& s, const std::string& suffix);
bool icontains(const std::string& s, const std::string& needle);
int  icompare(const std::string& a, const std::string& b);   // ordinal ignore-case
std::string lower(std::string s);                            // ASCII lower
std::string upper(std::string s);                            // ASCII upper

std::string trim(const std::string& s);
std::string trimStart(const std::string& s, const char* set = " \t\r\n");
std::string trimEnd(const std::string& s, const char* set = " \t\r\n");

// (s ?? "").Replace("\r\n","\n").Replace('\r','\n')
std::string lfOnly(const std::string& s);
// lfOnly + TrimEnd() — LocalChanges.Norm / PackageBuilder.Normalize
std::string normEol(const std::string& s);
std::string replaceAll(std::string s, const std::string& from, const std::string& to);
std::vector<std::string> split(const std::string& s, char sep);
std::string join(const std::vector<std::string>& items, const std::string& sep);

// Ordinal-ignore-case comparator for std::map / std::set keyed like C#'s
// StringComparer.OrdinalIgnoreCase dictionaries.
struct ILess { bool operator()(const std::string& a, const std::string& b) const; };
using IMap  = std::map<std::string, std::string, ILess>;
using ISet  = std::set<std::string, ILess>;

// ---------------------------------------------------------------- paths (POSIX)

std::string pathJoin(const std::string& a, const std::string& b);
std::string pathJoin(const std::string& a, const std::string& b, const std::string& c);
std::string pathJoin(const std::string& a, const std::string& b, const std::string& c, const std::string& d);
std::string dirName(const std::string& path);        // Path.GetDirectoryName
std::string fileName(const std::string& path);       // Path.GetFileName
std::string fileStem(const std::string& path);       // Path.GetFileNameWithoutExtension
std::string fileExt(const std::string& path);        // Path.GetExtension (with dot, lowered by caller)
std::string fullPath(const std::string& path);       // Path.GetFullPath (lexical normalize, cwd-relative)

// ---------------------------------------------------------------- files

bool fileExists(const std::string& path);
bool dirExists(const std::string& path);
bool createDirs(const std::string& path);            // mkdir -p
std::optional<std::string> readFile(const std::string& path);           // nullopt when unreadable
std::string readFileOr(const std::string& path, const std::string& fallback);
bool writeFile(const std::string& path, const std::string& text);       // UTF-8, no BOM; creates parent dirs
bool copyFile(const std::string& from, const std::string& to);          // overwrite, clears read-only on target
bool deleteFile(const std::string& path);                               // clears read-only first
bool deleteTree(const std::string& path);                               // rm -rf equivalent (plugin-owned dirs only)
bool moveFile(const std::string& from, const std::string& to);

// The read-only file attribute, mapped to the user write bit (chmod u-w / u+w).
bool isReadOnly(const std::string& path);
bool setReadOnly(const std::string& path, bool readOnly);

// Directory listing (non-recursive / recursive), files only, full paths.
std::vector<std::string> listFiles(const std::string& dir);
std::vector<std::string> listFilesRecursive(const std::string& dir);
std::vector<std::string> listDirs(const std::string& dir);

// ---------------------------------------------------------------- regex (ICU via NSRegularExpression)

// Thin wrappers over NSRegularExpression operating on UTF-8 std::string.
// Group 0 = whole match. A group that did not participate has pos == -1.
struct RxMatch {
    bool ok = false;
    // Byte offsets into the UTF-8 subject.
    struct Group { long pos = -1; long len = 0; std::string text; };
    std::vector<Group> groups;
    long pos() const { return ok ? groups[0].pos : -1; }
    long end() const { return ok ? groups[0].pos + groups[0].len : -1; }
    const std::string& str(size_t i = 0) const;
    bool has(size_t i) const { return i < groups.size() && groups[i].pos >= 0; }
};

enum RxFlags { rxNone = 0, rxIgnoreCase = 1, rxSingleline = 2 /* dot matches \n */, rxMultiline = 4 };

RxMatch rxMatch(const std::string& subject, const std::string& pattern, int flags = rxNone, long start = 0);
std::vector<RxMatch> rxMatches(const std::string& subject, const std::string& pattern, int flags = rxNone);
bool rxIsMatch(const std::string& subject, const std::string& pattern, int flags = rxNone);
// Replacement callback; return the replacement text for each match.
std::string rxReplace(const std::string& subject, const std::string& pattern,
                      const std::function<std::string(const RxMatch&)>& repl, int flags = rxNone);

// ---------------------------------------------------------------- misc

// DateTime.UtcNow / Now formatted with strftime-style fixed formats.
std::string utcNowFormat(const char* strftimeFmt);     // e.g. "%Y%m%d_%H%M%S"
std::string localNowFormat(const char* strftimeFmt);
long long unixTimeMillis();

// int.TryParse (ordinal, optional leading/trailing space trimmed by caller)
bool tryParseInt(const std::string& s, int& out);
bool tryParseLong(const std::string& s, long long& out);

// FNV-1a over UTF-16-ish chars — GraphicalRule.Extractor.Fnv iterates C# chars;
// our names are ASCII in practice, so byte-wise FNV matches for ASCII input.
std::string fnv1a32Hex(const std::string& s);

// UTF-8 aware helpers used by the lexers: classify the byte at i, where bytes
// >= 0x80 (continuation or lead) count as letters (C# iterates Unicode chars;
// identifiers in these scripts are effectively [A-Za-z0-9_] + non-ASCII).
inline bool isAsciiDigit(unsigned char c) { return c >= '0' && c <= '9'; }
inline bool isAsciiAlpha(unsigned char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
bool isLetterByte(unsigned char c);          // ASCII letter or >= 0x80
bool isLetterOrDigitByte(unsigned char c);

// SHA-256 of a UTF-8 string, base64-encoded (CalcScriptLanguage.Hash).
std::string sha256Base64(const std::string& s);
// Random bytes (ConnectionTransfer).
std::vector<unsigned char> randomBytes(int n);
std::string base64Encode(const unsigned char* data, size_t len);
std::vector<unsigned char> base64Decode(const std::string& s, bool* ok = nullptr);

// A new GUID string (lowercase, hyphenated) — Guid.NewGuid().
std::string newGuid();

} // namespace cse
