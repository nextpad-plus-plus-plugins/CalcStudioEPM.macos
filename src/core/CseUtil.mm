// CalcStudioEPM.macos — shared helpers. Foundation-only (no AppKit): the core
// library and its offline tests link this.
#import <Foundation/Foundation.h>
#include "CseUtil.h"

#include <CommonCrypto/CommonDigest.h>
#include <Security/SecRandom.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cstring>
#include <ctime>

namespace cse {

// ---------------------------------------------------------------- strings

static inline char lowerCh(char c) { return (c >= 'A' && c <= 'Z') ? char(c + 32) : c; }

bool ieq(const std::string& a, const std::string& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); i++)
        if (lowerCh(a[i]) != lowerCh(b[i])) return false;
    return true;
}
int icompare(const std::string& a, const std::string& b) {
    size_t n = std::min(a.size(), b.size());
    for (size_t i = 0; i < n; i++) {
        char x = lowerCh(a[i]), y = lowerCh(b[i]);
        if (x != y) return x < y ? -1 : 1;
    }
    return a.size() == b.size() ? 0 : (a.size() < b.size() ? -1 : 1);
}
bool ILess::operator()(const std::string& a, const std::string& b) const { return icompare(a, b) < 0; }

bool startsWith(const std::string& s, const std::string& p) {
    return s.size() >= p.size() && 0 == s.compare(0, p.size(), p);
}
bool endsWith(const std::string& s, const std::string& p) {
    return s.size() >= p.size() && 0 == s.compare(s.size() - p.size(), p.size(), p);
}
bool istartsWith(const std::string& s, const std::string& p) {
    if (s.size() < p.size()) return false;
    for (size_t i = 0; i < p.size(); i++)
        if (lowerCh(s[i]) != lowerCh(p[i])) return false;
    return true;
}
bool iendsWith(const std::string& s, const std::string& p) {
    if (s.size() < p.size()) return false;
    size_t off = s.size() - p.size();
    for (size_t i = 0; i < p.size(); i++)
        if (lowerCh(s[off + i]) != lowerCh(p[i])) return false;
    return true;
}
bool icontains(const std::string& s, const std::string& needle) {
    if (needle.empty()) return true;
    if (s.size() < needle.size()) return false;
    for (size_t i = 0; i + needle.size() <= s.size(); i++) {
        size_t j = 0;
        while (j < needle.size() && lowerCh(s[i + j]) == lowerCh(needle[j])) j++;
        if (j == needle.size()) return true;
    }
    return false;
}
std::string lower(std::string s) { for (char& c : s) c = lowerCh(c); return s; }
std::string upper(std::string s) { for (char& c : s) c = (c >= 'a' && c <= 'z') ? char(c - 32) : c; return s; }

std::string trimStart(const std::string& s, const char* set) {
    size_t i = s.find_first_not_of(set);
    return i == std::string::npos ? "" : s.substr(i);
}
std::string trimEnd(const std::string& s, const char* set) {
    size_t i = s.find_last_not_of(set);
    return i == std::string::npos ? "" : s.substr(0, i + 1);
}
std::string trim(const std::string& s) { return trimStart(trimEnd(s)); }

std::string lfOnly(const std::string& s) {
    std::string r;
    r.reserve(s.size());
    for (size_t i = 0; i < s.size(); i++) {
        if (s[i] == '\r') {
            r += '\n';
            if (i + 1 < s.size() && s[i + 1] == '\n') i++;
        } else r += s[i];
    }
    return r;
}
std::string normEol(const std::string& s) { return trimEnd(lfOnly(s)); }

std::string replaceAll(std::string s, const std::string& from, const std::string& to) {
    if (from.empty()) return s;
    std::string out;
    out.reserve(s.size());
    size_t pos = 0;
    while (true) {
        size_t hit = s.find(from, pos);
        if (hit == std::string::npos) { out.append(s, pos, std::string::npos); return out; }
        out.append(s, pos, hit - pos);
        out += to;
        pos = hit + from.size();
    }
}
std::vector<std::string> split(const std::string& s, char sep) {
    std::vector<std::string> out;
    size_t start = 0;
    for (size_t i = 0; i <= s.size(); i++) {
        if (i == s.size() || s[i] == sep) {
            out.push_back(s.substr(start, i - start));
            start = i + 1;
        }
    }
    return out;
}
std::string join(const std::vector<std::string>& items, const std::string& sep) {
    std::string out;
    for (size_t i = 0; i < items.size(); i++) { if (i) out += sep; out += items[i]; }
    return out;
}

// ---------------------------------------------------------------- paths

std::string pathJoin(const std::string& a, const std::string& b) {
    if (a.empty()) return b;
    if (b.empty()) return a;
    if (b[0] == '/') return b;                         // rooted wins, like Path.Combine
    return endsWith(a, "/") ? a + b : a + "/" + b;
}
std::string pathJoin(const std::string& a, const std::string& b, const std::string& c) {
    return pathJoin(pathJoin(a, b), c);
}
std::string pathJoin(const std::string& a, const std::string& b, const std::string& c, const std::string& d) {
    return pathJoin(pathJoin(pathJoin(a, b), c), d);
}
std::string dirName(const std::string& path) {
    std::string p = trimEnd(path, "/");
    size_t slash = p.find_last_of('/');
    if (slash == std::string::npos) return "";
    if (slash == 0) return "/";
    return p.substr(0, slash);
}
std::string fileName(const std::string& path) {
    std::string p = trimEnd(path, "/");
    size_t slash = p.find_last_of('/');
    return slash == std::string::npos ? p : p.substr(slash + 1);
}
std::string fileStem(const std::string& path) {
    std::string name = fileName(path);
    size_t dot = name.find_last_of('.');
    return dot == std::string::npos ? name : name.substr(0, dot);
}
std::string fileExt(const std::string& path) {
    std::string name = fileName(path);
    size_t dot = name.find_last_of('.');
    return dot == std::string::npos ? "" : name.substr(dot);
}
std::string fullPath(const std::string& path) {
    std::string p = path;
    if (p.empty()) return p;
    if (p[0] != '/') {
        char cwd[4096];
        if (getcwd(cwd, sizeof(cwd))) p = pathJoin(cwd, p);
    }
    // Lexically resolve "." and ".." (Path.GetFullPath does not hit the disk either).
    std::vector<std::string> parts;
    for (const std::string& seg : split(p, '/')) {
        if (seg.empty() || seg == ".") continue;
        if (seg == "..") { if (!parts.empty()) parts.pop_back(); continue; }
        parts.push_back(seg);
    }
    return "/" + join(parts, "/");
}

// ---------------------------------------------------------------- files

static NSString* ns(const std::string& s) { return [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding] ?: @""; }
static std::string su(NSString* s) { return s ? std::string([s UTF8String]) : std::string(); }

bool fileExists(const std::string& path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}
bool dirExists(const std::string& path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}
bool createDirs(const std::string& path) {
    if (path.empty()) return false;
    return [[NSFileManager defaultManager] createDirectoryAtPath:ns(path)
                                     withIntermediateDirectories:YES attributes:nil error:nil];
}
std::optional<std::string> readFile(const std::string& path) {
    @autoreleasepool {
        NSData* d = [NSData dataWithContentsOfFile:ns(path)];
        if (!d) return std::nullopt;
        std::string s((const char*)d.bytes, d.length);
        // Strip a UTF-8 BOM, as StreamReader/File.ReadAllText(UTF8) do.
        if (s.size() >= 3 && (unsigned char)s[0] == 0xEF && (unsigned char)s[1] == 0xBB && (unsigned char)s[2] == 0xBF)
            s.erase(0, 3);
        return s;
    }
}
std::string readFileOr(const std::string& path, const std::string& fallback) {
    auto r = readFile(path);
    return r ? *r : fallback;
}
bool writeFile(const std::string& path, const std::string& text) {
    @autoreleasepool {
        createDirs(dirName(path));
        // File.WriteAllText overwrites a read-only target with an exception on
        // Windows; our callers clear the attribute first where it matters, and
        // WriteText targets are plugin-written files — clear it defensively.
        if (fileExists(path) && isReadOnly(path)) setReadOnly(path, false);
        NSData* d = [NSData dataWithBytes:text.data() length:text.size()];
        return [d writeToFile:ns(path) atomically:YES];
    }
}
bool copyFile(const std::string& from, const std::string& to) {
    @autoreleasepool {
        createDirs(dirName(to));
        NSFileManager* fm = [NSFileManager defaultManager];
        if (fileExists(to)) { setReadOnly(to, false); [fm removeItemAtPath:ns(to) error:nil]; }
        return [fm copyItemAtPath:ns(from) toPath:ns(to) error:nil];
    }
}
bool deleteFile(const std::string& path) {
    if (!fileExists(path)) return true;
    setReadOnly(path, false);
    return [[NSFileManager defaultManager] removeItemAtPath:ns(path) error:nil];
}
bool deleteTree(const std::string& path) {
    @autoreleasepool {
        if (!dirExists(path) && !fileExists(path)) return true;
        // Clear read-only bits so removeItemAtPath succeeds everywhere.
        for (const std::string& f : listFilesRecursive(path)) setReadOnly(f, false);
        return [[NSFileManager defaultManager] removeItemAtPath:ns(path) error:nil];
    }
}
bool moveFile(const std::string& from, const std::string& to) {
    createDirs(dirName(to));
    return [[NSFileManager defaultManager] moveItemAtPath:ns(from) toPath:ns(to) error:nil];
}

bool isReadOnly(const std::string& path) {
    struct stat st;
    if (::stat(path.c_str(), &st) != 0) return false;
    return (st.st_mode & S_IWUSR) == 0;
}
bool setReadOnly(const std::string& path, bool readOnly) {
    struct stat st;
    if (::stat(path.c_str(), &st) != 0) return false;
    mode_t mode = readOnly ? (st.st_mode & mode_t(~(S_IWUSR | S_IWGRP | S_IWOTH)))
                           : (st.st_mode | S_IWUSR);
    if (mode == st.st_mode) return true;
    return ::chmod(path.c_str(), mode) == 0;
}

std::vector<std::string> listFiles(const std::string& dir) {
    @autoreleasepool {
        std::vector<std::string> out;
        NSArray* names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:ns(dir) error:nil];
        for (NSString* n in [names sortedArrayUsingSelector:@selector(compare:)]) {
            std::string full = pathJoin(dir, su(n));
            if (fileExists(full)) out.push_back(full);
        }
        return out;
    }
}
std::vector<std::string> listDirs(const std::string& dir) {
    @autoreleasepool {
        std::vector<std::string> out;
        NSArray* names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:ns(dir) error:nil];
        for (NSString* n in [names sortedArrayUsingSelector:@selector(compare:)]) {
            std::string full = pathJoin(dir, su(n));
            if (dirExists(full)) out.push_back(full);
        }
        return out;
    }
}
std::vector<std::string> listFilesRecursive(const std::string& dir) {
    std::vector<std::string> out;
    if (!dirExists(dir)) return out;
    std::vector<std::string> stack{dir};
    while (!stack.empty()) {
        std::string d = stack.back();
        stack.pop_back();
        for (const std::string& f : listFiles(d)) out.push_back(f);
        for (const std::string& sub : listDirs(d)) stack.push_back(sub);
    }
    return out;
}

// ---------------------------------------------------------------- regex

const std::string& RxMatch::str(size_t i) const {
    static const std::string empty;
    return i < groups.size() ? groups[i].text : empty;
}

// UTF-16 <-> UTF-8 offset mapping: NSRegularExpression works on UTF-16 ranges,
// our callers use UTF-8 byte offsets. Build per-call maps (subjects are small).
namespace {
struct U16Map {
    NSString* str;
    std::vector<long> u16ToU8;   // index: UTF-16 unit → UTF-8 byte offset
    std::vector<long> u8ToU16;   // index: UTF-8 byte → UTF-16 unit offset
};
U16Map buildMap(const std::string& utf8) {
    U16Map m;
    m.str = ns(utf8);
    NSUInteger n16 = m.str.length;
    m.u16ToU8.assign(n16 + 1, 0);
    m.u8ToU16.assign(utf8.size() + 1, 0);
    long b = 0;
    NSUInteger u = 0;
    while (u < n16) {
        unichar c = [m.str characterAtIndex:u];
        int u16len = 1;
        unsigned int cp = c;
        if (c >= 0xD800 && c <= 0xDBFF && u + 1 < n16) {
            unichar lo = [m.str characterAtIndex:u + 1];
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                cp = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
                u16len = 2;
            }
        }
        int u8len = cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
        for (int k = 0; k < u16len; k++) m.u16ToU8[u + k] = b;
        for (int k = 0; k < u8len && b + k <= (long)utf8.size(); k++) m.u8ToU16[b + k] = (long)u;
        u += u16len;
        b += u8len;
    }
    m.u16ToU8[n16] = (long)utf8.size();
    if (!utf8.empty()) m.u8ToU16[utf8.size()] = (long)n16;
    return m;
}
NSRegularExpression* makeRx(const std::string& pattern, int flags) {
    NSRegularExpressionOptions opt = 0;
    if (flags & rxIgnoreCase) opt |= NSRegularExpressionCaseInsensitive;
    if (flags & rxSingleline) opt |= NSRegularExpressionDotMatchesLineSeparators;
    if (flags & rxMultiline)  opt |= NSRegularExpressionAnchorsMatchLines;
    static NSMutableDictionary* cache = [NSMutableDictionary new];
    NSString* key = [NSString stringWithFormat:@"%d|%@", (int)opt, ns(pattern)];
    NSRegularExpression* rx;
    @synchronized (cache) {
        rx = cache[key];
        if (!rx) {
            rx = [NSRegularExpression regularExpressionWithPattern:ns(pattern) options:opt error:nil];
            if (rx) cache[key] = rx;
        }
    }
    return rx;
}
RxMatch toMatch(NSTextCheckingResult* r, const U16Map& m, const std::string& subject) {
    RxMatch out;
    if (!r) return out;
    out.ok = true;
    for (NSUInteger g = 0; g < r.numberOfRanges; g++) {
        NSRange range = [r rangeAtIndex:g];
        RxMatch::Group grp;
        if (range.location != NSNotFound) {
            grp.pos = m.u16ToU8[range.location];
            long endB = m.u16ToU8[range.location + range.length];
            grp.len = endB - grp.pos;
            grp.text = subject.substr((size_t)grp.pos, (size_t)grp.len);
        }
        out.groups.push_back(grp);
    }
    return out;
}
} // namespace

RxMatch rxMatch(const std::string& subject, const std::string& pattern, int flags, long start) {
    @autoreleasepool {
        NSRegularExpression* rx = makeRx(pattern, flags);
        if (!rx) return {};
        U16Map m = buildMap(subject);
        long startClamped = std::min(std::max(start, 0L), (long)subject.size());
        NSUInteger u16start = (NSUInteger)m.u8ToU16[startClamped];
        NSTextCheckingResult* r = [rx firstMatchInString:m.str options:0
                                                   range:NSMakeRange(u16start, m.str.length - u16start)];
        return toMatch(r, m, subject);
    }
}
std::vector<RxMatch> rxMatches(const std::string& subject, const std::string& pattern, int flags) {
    @autoreleasepool {
        std::vector<RxMatch> out;
        NSRegularExpression* rx = makeRx(pattern, flags);
        if (!rx) return out;
        U16Map m = buildMap(subject);
        NSArray* rs = [rx matchesInString:m.str options:0 range:NSMakeRange(0, m.str.length)];
        for (NSTextCheckingResult* r in rs) out.push_back(toMatch(r, m, subject));
        return out;
    }
}
bool rxIsMatch(const std::string& subject, const std::string& pattern, int flags) {
    return rxMatch(subject, pattern, flags).ok;
}
std::string rxReplace(const std::string& subject, const std::string& pattern,
                      const std::function<std::string(const RxMatch&)>& repl, int flags) {
    std::vector<RxMatch> ms = rxMatches(subject, pattern, flags);
    std::string out;
    long pos = 0;
    for (const RxMatch& m : ms) {
        out.append(subject, (size_t)pos, (size_t)(m.pos() - pos));
        out += repl(m);
        pos = m.end();
    }
    out.append(subject, (size_t)pos, std::string::npos);
    return out;
}

// ---------------------------------------------------------------- misc

std::string utcNowFormat(const char* fmt) {
    time_t now = ::time(nullptr);
    struct tm tmv;
    gmtime_r(&now, &tmv);
    char buf[64];
    strftime(buf, sizeof(buf), fmt, &tmv);
    return buf;
}
std::string localNowFormat(const char* fmt) {
    time_t now = ::time(nullptr);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char buf[64];
    strftime(buf, sizeof(buf), fmt, &tmv);
    return buf;
}
long long unixTimeMillis() {
    return (long long)([NSDate date].timeIntervalSince1970 * 1000.0);
}

bool tryParseInt(const std::string& s, int& out) {
    long long v;
    if (!tryParseLong(s, v) || v < INT_MIN || v > INT_MAX) return false;
    out = (int)v;
    return true;
}
bool tryParseLong(const std::string& s, long long& out) {
    std::string t = trim(s);
    if (t.empty()) return false;
    char* end = nullptr;
    errno = 0;
    long long v = strtoll(t.c_str(), &end, 10);
    if (errno != 0 || end != t.c_str() + t.size()) return false;
    out = v;
    return true;
}

std::string fnv1a32Hex(const std::string& s) {
    unsigned int h = 2166136261u;
    for (unsigned char c : s) { h ^= c; h *= 16777619u; }
    char buf[9];
    snprintf(buf, sizeof(buf), "%08x", h);
    return buf;
}

bool isLetterByte(unsigned char c) { return isAsciiAlpha(c) || c >= 0x80; }
bool isLetterOrDigitByte(unsigned char c) { return isAsciiAlpha(c) || isAsciiDigit(c) || c >= 0x80; }

std::string sha256Base64(const std::string& s) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(s.data(), (CC_LONG)s.size(), digest);
    return base64Encode(digest, sizeof(digest));
}
std::vector<unsigned char> randomBytes(int n) {
    std::vector<unsigned char> b((size_t)n);
    SecRandomCopyBytes(kSecRandomDefault, (size_t)n, b.data());
    return b;
}
std::string base64Encode(const unsigned char* data, size_t len) {
    @autoreleasepool {
        NSData* d = [NSData dataWithBytes:data length:len];
        return su([d base64EncodedStringWithOptions:0]);
    }
}
std::vector<unsigned char> base64Decode(const std::string& s, bool* ok) {
    @autoreleasepool {
        NSData* d = [[NSData alloc] initWithBase64EncodedString:ns(s)
                                                        options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (ok) *ok = d != nil;
        if (!d) return {};
        const unsigned char* p = (const unsigned char*)d.bytes;
        return std::vector<unsigned char>(p, p + d.length);
    }
}
std::string newGuid() {
    @autoreleasepool {
        return lower(su([[NSUUID UUID] UUIDString]));
    }
}

} // namespace cse
