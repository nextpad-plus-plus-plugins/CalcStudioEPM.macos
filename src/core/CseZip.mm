// CalcStudioEPM.macos — minimal ZIP over zlib. See CseZip.h.
#include "CseZip.h"
#include "CseUtil.h"

#include <zlib.h>
#include <cstring>
#include <ctime>

namespace cse { namespace zip {

// ---------------------------------------------------------------- little-endian put/get

static void put16(std::string& b, unsigned v) { b += (char)(v & 0xFF); b += (char)((v >> 8) & 0xFF); }
static void put32(std::string& b, unsigned long v) {
    for (int k = 0; k < 4; k++) b += (char)((v >> (8 * k)) & 0xFF);
}
static unsigned get16(const std::string& b, size_t off) {
    return (unsigned char)b[off] | ((unsigned char)b[off + 1] << 8);
}
static unsigned long get32(const std::string& b, size_t off) {
    unsigned long v = 0;
    for (int k = 3; k >= 0; k--) v = (v << 8) | (unsigned char)b[off + (size_t)k];
    return v;
}

// ---------------------------------------------------------------- deflate / inflate (raw)

static bool deflateRaw(const std::string& in, std::string& out) {
    z_stream zs{};
    if (deflateInit2(&zs, Z_BEST_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return false;
    out.clear();
    out.resize(deflateBound(&zs, (uLong)in.size()));
    zs.next_in = (Bytef*)in.data();
    zs.avail_in = (uInt)in.size();
    zs.next_out = (Bytef*)out.data();
    zs.avail_out = (uInt)out.size();
    int rc = deflate(&zs, Z_FINISH);
    bool ok = rc == Z_STREAM_END;
    out.resize(zs.total_out);
    deflateEnd(&zs);
    return ok;
}
static bool inflateRaw(const char* in, size_t inLen, size_t rawSize, std::string& out) {
    z_stream zs{};
    if (inflateInit2(&zs, -15) != Z_OK) return false;
    out.assign(rawSize, '\0');
    zs.next_in = (Bytef*)in;
    zs.avail_in = (uInt)inLen;
    zs.next_out = (Bytef*)out.data();
    zs.avail_out = (uInt)out.size();
    int rc = inflate(&zs, Z_FINISH);
    bool ok = (rc == Z_STREAM_END || (rc == Z_BUF_ERROR && zs.avail_out == 0)) && zs.total_out == rawSize;
    inflateEnd(&zs);
    return ok;
}

// ---------------------------------------------------------------- writer

static unsigned dosTime() {
    time_t now = ::time(nullptr);
    struct tm t;
    localtime_r(&now, &t);
    return (unsigned)(((t.tm_hour & 0x1F) << 11) | ((t.tm_min & 0x3F) << 5) | ((t.tm_sec / 2) & 0x1F));
}
static unsigned dosDate() {
    time_t now = ::time(nullptr);
    struct tm t;
    localtime_r(&now, &t);
    int year = t.tm_year + 1900;
    if (year < 1980) year = 1980;
    return (unsigned)((((year - 1980) & 0x7F) << 9) | (((t.tm_mon + 1) & 0x0F) << 5) | (t.tm_mday & 0x1F));
}

void Writer::add(const std::string& entryName, const std::string& content) {
    Rec r;
    r.name = entryName;
    r.rawSize = content.size();
    r.crc = crc32(0, (const Bytef*)content.data(), (uInt)content.size());
    if (!deflateRaw(content, r.compressed) || r.compressed.size() >= content.size()) {
        r.compressed = content;
        r.stored = true;
    } else r.stored = false;
    _recs.push_back(std::move(r));
}

std::string Writer::finish() {
    std::string out;
    std::vector<size_t> offsets;
    unsigned dt = dosTime(), dd = dosDate();
    const unsigned flags = 1u << 11;   // UTF-8 names

    for (const Rec& r : _recs) {
        offsets.push_back(out.size());
        put32(out, 0x04034b50);            // local file header
        put16(out, 20);                    // version needed
        put16(out, flags);
        put16(out, r.stored ? 0 : 8);      // method
        put16(out, dt);
        put16(out, dd);
        put32(out, r.crc);
        put32(out, (unsigned long)r.compressed.size());
        put32(out, (unsigned long)r.rawSize);
        put16(out, (unsigned)r.name.size());
        put16(out, 0);                     // extra length
        out += r.name;
        out += r.compressed;
    }
    size_t cdStart = out.size();
    for (size_t k = 0; k < _recs.size(); k++) {
        const Rec& r = _recs[k];
        put32(out, 0x02014b50);            // central directory header
        put16(out, 20);                    // version made by
        put16(out, 20);                    // version needed
        put16(out, flags);
        put16(out, r.stored ? 0 : 8);
        put16(out, dt);
        put16(out, dd);
        put32(out, r.crc);
        put32(out, (unsigned long)r.compressed.size());
        put32(out, (unsigned long)r.rawSize);
        put16(out, (unsigned)r.name.size());
        put16(out, 0);                     // extra
        put16(out, 0);                     // comment
        put16(out, 0);                     // disk
        put16(out, 0);                     // internal attrs
        put32(out, 0);                     // external attrs
        put32(out, (unsigned long)offsets[k]);
        out += r.name;
    }
    size_t cdSize = out.size() - cdStart;
    put32(out, 0x06054b50);                // end of central directory
    put16(out, 0);
    put16(out, 0);
    put16(out, (unsigned)_recs.size());
    put16(out, (unsigned)_recs.size());
    put32(out, (unsigned long)cdSize);
    put32(out, (unsigned long)cdStart);
    put16(out, 0);                         // comment length
    return out;
}

// ---------------------------------------------------------------- reader

bool Reader::open(const std::string& archiveBytes) {
    _bytes = archiveBytes;
    _entries.clear();
    _names.clear();
    const std::string& b = _bytes;
    if (b.size() < 22) return false;

    // Find the end-of-central-directory record (scan the tail for its signature).
    size_t scanFrom = b.size() >= 22 + 65535 ? b.size() - 22 - 65535 : 0;
    long eocd = -1;
    for (size_t k = b.size() - 22 + 1; k-- > scanFrom;) {
        if ((unsigned char)b[k] == 0x50 && (unsigned char)b[k + 1] == 0x4b &&
            (unsigned char)b[k + 2] == 0x05 && (unsigned char)b[k + 3] == 0x06) {
            eocd = (long)k;
            break;
        }
    }
    if (eocd < 0) return false;
    unsigned count = get16(b, (size_t)eocd + 10);
    size_t cdOffset = get32(b, (size_t)eocd + 16);
    size_t p = cdOffset;
    for (unsigned k = 0; k < count; k++) {
        if (p + 46 > b.size() || get32(b, p) != 0x02014b50) return false;
        CEntry e;
        e.method = (unsigned short)get16(b, p + 10);
        e.compSize = get32(b, p + 20);
        e.rawSize = get32(b, p + 24);
        unsigned nameLen = get16(b, p + 28);
        unsigned extraLen = get16(b, p + 30);
        unsigned commentLen = get16(b, p + 32);
        e.localOffset = get32(b, p + 42);
        if (p + 46 + nameLen > b.size()) return false;
        e.name = b.substr(p + 46, nameLen);
        _entries.push_back(e);
        _names.push_back(e.name);
        p += 46 + nameLen + extraLen + commentLen;
    }
    return true;
}

std::optional<std::string> Reader::extract(const CEntry& e) const {
    const std::string& b = _bytes;
    size_t p = e.localOffset;
    if (p + 30 > b.size() || get32(b, p) != 0x04034b50) return std::nullopt;
    unsigned nameLen = get16(b, p + 26);
    unsigned extraLen = get16(b, p + 28);
    size_t dataOff = p + 30 + nameLen + extraLen;
    if (dataOff + e.compSize > b.size()) return std::nullopt;
    if (e.method == 0) {
        if (e.compSize != e.rawSize) return std::nullopt;
        return b.substr(dataOff, e.rawSize);
    }
    if (e.method != 8) return std::nullopt;
    std::string out;
    if (!inflateRaw(b.data() + dataOff, e.compSize, e.rawSize, out)) return std::nullopt;
    return out;
}

std::optional<std::string> Reader::read(const std::string& entryName) const {
    for (const CEntry& e : _entries)
        if (e.name == entryName) return extract(e);
    return std::nullopt;
}

bool Reader::extractToDirectory(const std::string& dir) const {
    std::string root = fullPath(dir);
    for (const CEntry& e : _entries) {
        std::string rel = replaceAll(e.name, "\\", "/");
        if (rel.empty()) continue;
        bool isDir = endsWith(rel, "/");
        std::string target = fullPath(pathJoin(root, rel));
        if (!startsWith(target, root + "/") && target != root) return false;   // zip-slip
        if (isDir) {
            createDirs(target);
            continue;
        }
        auto content = extract(e);
        if (!content) return false;
        if (!writeFile(target, *content)) return false;
    }
    return true;
}

bool extractFileToDirectory(const std::string& zipPath, const std::string& dir, std::string* error) {
    auto bytes = readFile(zipPath);
    if (!bytes) {
        if (error) *error = "could not read " + zipPath;
        return false;
    }
    Reader r;
    if (!r.open(*bytes)) {
        if (error) *error = "not a valid ZIP: " + zipPath;
        return false;
    }
    if (!r.extractToDirectory(dir)) {
        if (error) *error = "could not extract " + zipPath + " to " + dir;
        return false;
    }
    return true;
}

}} // namespace cse::zip
