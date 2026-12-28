// CalcStudioEPM.macos — minimal ZIP read/write over the SDK's zlib: what the
// EPM pull (extract a snapshot) and deploy (build an LCM package in memory)
// need. Deflate-compressed entries, UTF-8 names, no zip64 (EPM artifacts are
// far below 4 GB), no encryption.
#pragma once

#include <string>
#include <vector>
#include <optional>

namespace cse { namespace zip {

struct Entry {
    std::string name;       // forward-slash path inside the archive
    std::string data;
};

// ZipArchive(Create): add text entries, then take the bytes.
class Writer {
public:
    void add(const std::string& entryName, const std::string& content);
    std::string finish();            // the complete archive
private:
    struct Rec { std::string name; std::string compressed; unsigned long crc; size_t rawSize; bool stored; };
    std::vector<Rec> _recs;
};

// ZipArchive(Read).
class Reader {
public:
    // Parses the central directory; false when the bytes are not a ZIP.
    bool open(const std::string& archiveBytes);
    const std::vector<std::string>& names() const { return _names; }
    std::optional<std::string> read(const std::string& entryName) const;
    // ZipFile.ExtractToDirectory with zip-slip protection; returns false on any failure.
    bool extractToDirectory(const std::string& dir) const;
private:
    struct CEntry { std::string name; unsigned short method; size_t compSize, rawSize; size_t localOffset; };
    std::string _bytes;
    std::vector<CEntry> _entries;
    std::vector<std::string> _names;
    std::optional<std::string> extract(const CEntry& e) const;
};

bool extractFileToDirectory(const std::string& zipPath, const std::string& dir, std::string* error = nullptr);

}} // namespace cse::zip
