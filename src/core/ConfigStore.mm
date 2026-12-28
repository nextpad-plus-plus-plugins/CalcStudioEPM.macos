// Port of the Config/ stores. Passwords: DPAPI/ProtectedMemory become the login
// Keychain (saved) and an in-process map (session/action) — the process is the
// trust boundary either way.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include "ConfigStore.h"

#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonHMAC.h>
#include <CommonCrypto/CommonKeyDerivation.h>

namespace cse {

using json::JValue;
using json::JPtr;

// ---------------------------------------------------------------- ConfigStore (ConfigManager.cs)

namespace ConfigStore {

static std::string g_settingsDir;

void setSettingsDir(const std::string& dir) {
    g_settingsDir = dir;
    createDirs(dir);
}
std::string settingsDir() { return g_settingsDir; }

static std::string connectionsFile() { return pathJoin(g_settingsDir, "connections.json"); }

static std::string normalizeFolder(const std::string& path) {
    std::string p = trim(path);
    p = replaceAll(p, "\\", "/");
    p = fullPath(p);
    return trimEnd(p, "/");
}

bool sameFolder(const std::string& a, const std::string& b) {
    if (trim(a).empty() || trim(b).empty()) return false;
    return ieq(normalizeFolder(a), normalizeFolder(b));
}

static JPtr configToJson(const ConnectionConfig& c) {
    JPtr o = JValue::makeObject();
    o->set("Name", JValue::makeString(c.name));
    o->set("ServiceBaseUrl", JValue::makeString(c.serviceBaseUrl));
    o->set("Application", JValue::makeString(c.application));
    o->set("Username", JValue::makeString(c.username));
    o->set("EncryptedPassword", JValue::makeString(""));   // Keychain on macOS
    o->set("SavePassword", JValue::makeBool(c.savePassword));
    o->set("LocalFolderPath", JValue::makeString(c.localFolderPath));
    o->set("DefaultDeployMethod",
           JValue::makeString(c.defaultDeployMethod == DeployMethod::CmAndHp ? "CmAndHp" : "CmOnly"));
    o->set("PullDimensionMembers", JValue::makeBool(c.pullDimensionMembers));
    o->set("ReadOnly", JValue::makeBool(c.readOnly));
    o->set("PullIpm", JValue::makeBool(c.pullIpm));
    return o;
}

static ConnectionConfig configFromJson(const JPtr& o) {
    ConnectionConfig c;
    auto str = [&](const char* key) {
        const std::string* v = o->getString(key);
        return v ? *v : "";
    };
    auto boolean = [&](const char* key, bool fallback) {
        JPtr v = o->get(key);
        return v && v->type == json::JType::Bool ? v->b : fallback;
    };
    c.name = str("Name");
    c.serviceBaseUrl = str("ServiceBaseUrl");
    c.application = str("Application");
    c.username = str("Username");
    c.savePassword = boolean("SavePassword", true);
    c.localFolderPath = str("LocalFolderPath");
    c.defaultDeployMethod = ieq(str("DefaultDeployMethod"), "CmAndHp") ? DeployMethod::CmAndHp : DeployMethod::CmOnly;
    c.pullDimensionMembers = boolean("PullDimensionMembers", false);
    c.readOnly = boolean("ReadOnly", false);
    c.pullIpm = boolean("PullIpm", false);
    return c;
}

struct Store {
    std::string activeFolderPath;
    std::vector<ConnectionConfig> connections;
};

static Store loadStore() {
    Store store;
    auto text = readFile(connectionsFile());
    if (!text) return store;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) {
        // Keep an unreadable file instead of overwriting every connection.
        moveFile(connectionsFile(), connectionsFile() + ".unreadable-" + localNowFormat("%Y%m%d-%H%M%S"));
        return store;
    }
    if (const std::string* a = root->getString("ActiveFolderPath")) store.activeFolderPath = *a;
    if (JPtr conns = root->get("Connections"); conns && conns->isArray())
        for (const JPtr& o : conns->arr)
            if (o && o->isObject()) store.connections.push_back(configFromJson(o));
    return store;
}

static void saveStore(const Store& store) {
    createDirs(g_settingsDir);
    JPtr root = JValue::makeObject();
    root->set("ActiveFolderPath", JValue::makeString(store.activeFolderPath));
    JPtr conns = JValue::makeArray();
    for (const ConnectionConfig& c : store.connections) conns->push(configToJson(c));
    root->set("Connections", conns);
    writeFile(connectionsFile(), root->dump(true));
}

std::vector<ConnectionConfig> getAll() { return loadStore().connections; }

std::optional<ConnectionConfig> getActive() {
    Store store = loadStore();
    if (store.connections.empty()) return std::nullopt;
    if (!store.activeFolderPath.empty())
        for (const ConnectionConfig& c : store.connections)
            if (ieq(c.localFolderPath, store.activeFolderPath)) return c;
    return store.connections[0];
}

void upsertConfig(const ConnectionConfig& cfg, const std::string& replacingFolder) {
    if (trim(cfg.localFolderPath).empty())
        throw EpmException("LocalFolderPath must be set before saving.");
    Store store = loadStore();
    if (!trim(replacingFolder).empty() && !sameFolder(replacingFolder, cfg.localFolderPath))
        store.connections.erase(
            std::remove_if(store.connections.begin(), store.connections.end(),
                           [&](const ConnectionConfig& c) { return sameFolder(c.localFolderPath, replacingFolder); }),
            store.connections.end());

    bool replaced = false;
    for (ConnectionConfig& c : store.connections)
        if (sameFolder(c.localFolderPath, cfg.localFolderPath)) {
            c = cfg;
            replaced = true;
            break;
        }
    if (!replaced) store.connections.push_back(cfg);
    store.activeFolderPath = cfg.localFolderPath;
    saveStore(store);
}

void deleteConfig(const std::string& localFolderPath) {
    if (trim(localFolderPath).empty()) return;
    Store store = loadStore();
    store.connections.erase(
        std::remove_if(store.connections.begin(), store.connections.end(),
                       [&](const ConnectionConfig& c) { return ieq(c.localFolderPath, localFolderPath); }),
        store.connections.end());
    if (ieq(store.activeFolderPath, localFolderPath))
        store.activeFolderPath = store.connections.empty() ? "" : store.connections[0].localFolderPath;
    saveStore(store);
}

void setActive(const std::string& localFolderPath) {
    Store store = loadStore();
    store.activeFolderPath = localFolderPath;
    saveStore(store);
}

std::string folderConflict(const std::string& folder, const std::string& ignoreFolder,
                           const std::vector<ConnectionConfig>* connections) {
    if (trim(folder).empty()) return "";
    std::string f = normalizeFolder(folder);
    std::vector<ConnectionConfig> all = connections ? *connections : getAll();
    for (const ConnectionConfig& c : all) {
        if (trim(c.localFolderPath).empty()) continue;
        if (!ignoreFolder.empty() && sameFolder(c.localFolderPath, ignoreFolder)) continue;
        std::string o = normalizeFolder(c.localFolderPath);
        std::string name = trim(c.name).empty() ? c.localFolderPath : "'" + c.name + "'";
        if (ieq(f, o)) return "The folder is already used by the connection " + name + ".";
        if (istartsWith(f, o + "/"))
            return "The folder is inside the folder of the connection " + name + " (" + c.localFolderPath +
                   "). Connection folders can't be nested.";
        if (istartsWith(o, f + "/"))
            return "The folder contains the folder of the connection " + name + " (" + c.localFolderPath +
                   "). Connection folders can't be nested.";
    }
    return "";
}

} // namespace ConfigStore

// ---------------------------------------------------------------- Credentials.cs (Keychain)

namespace Credentials {

static NSString* const kService = @"CalcStudioEPM — Oracle EPM Cloud";

static std::string keyOf(const ConnectionConfig& cfg) {
    return cfg.localFolderPath + "|" + cfg.serviceBaseUrl + "|" + cfg.username;
}

static NSString* ns(const std::string& s) {
    return [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding] ?: @"";
}

// Session/action passwords live only in this process (the C# ProtectedMemory's
// trust boundary was the process too).
static std::map<std::string, std::string>& sessionMap() {
    static std::map<std::string, std::string> m;
    return m;
}
static std::map<std::string, std::string>& actionMap() {
    static std::map<std::string, std::string> m;
    return m;
}

static std::optional<std::string> keychainRead(const ConnectionConfig& cfg) {
    @autoreleasepool {
        NSDictionary* query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kService,
            (__bridge id)kSecAttrAccount: ns(keyOf(cfg)),
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        };
        CFTypeRef result = nullptr;
        OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (status != errSecSuccess || !result) return std::nullopt;
        NSData* data = (__bridge_transfer NSData*)result;
        return std::string((const char*)data.bytes, data.length);
    }
}

void savePassword(const ConnectionConfig& cfg, const std::string& password) {
    @autoreleasepool {
        deleteSavedPassword(cfg);
        NSDictionary* attrs = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kService,
            (__bridge id)kSecAttrAccount: ns(keyOf(cfg)),
            (__bridge id)kSecValueData: [NSData dataWithBytes:password.data() length:password.size()],
            (__bridge id)kSecAttrLabel: ns("CalcStudio EPM connection: " +
                                           (cfg.name.empty() ? cfg.serviceBaseUrl : cfg.name)),
        };
        SecItemAdd((__bridge CFDictionaryRef)attrs, nullptr);
    }
}

void deleteSavedPassword(const ConnectionConfig& cfg) {
    @autoreleasepool {
        NSDictionary* query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: kService,
            (__bridge id)kSecAttrAccount: ns(keyOf(cfg)),
        };
        SecItemDelete((__bridge CFDictionaryRef)query);
    }
}

bool isSaved(const ConnectionConfig& cfg) {
    return cfg.savePassword && keychainRead(cfg).has_value();
}
bool isAvailable(const ConnectionConfig& cfg) { return getPassword(cfg).has_value(); }

std::optional<std::string> getPassword(const ConnectionConfig& cfg) {
    if (cfg.savePassword)
        if (auto saved = keychainRead(cfg)) return saved;
    auto sit = sessionMap().find(keyOf(cfg));
    if (sit != sessionMap().end()) return sit->second;
    auto ait = actionMap().find(keyOf(cfg));
    if (ait != actionMap().end()) return ait->second;
    return std::nullopt;
}

void useForThisAction(const ConnectionConfig& cfg, const std::string& password) {
    if (password.empty()) return;
    actionMap()[keyOf(cfg)] = password;
}
void endAction() { actionMap().clear(); }
void rememberForSession(const ConnectionConfig& cfg, const std::string& password) {
    if (password.empty()) return;
    sessionMap()[keyOf(cfg)] = password;
}
void forgetSession(const ConnectionConfig& cfg) {
    sessionMap().erase(keyOf(cfg));
    actionMap().erase(keyOf(cfg));
}

} // namespace Credentials

// ---------------------------------------------------------------- ConnectionTransfer.cs

namespace ConnectionTransfer {

static const int kIterations = 200000;
static const char* kKeyCheckLabel = "CalcStudio key check";

struct Keys {
    std::vector<unsigned char> enc, mac;
};

static Keys derive(const std::string& key, const std::vector<unsigned char>& salt, int iterations) {
    std::vector<unsigned char> bytes(64);
    CCKeyDerivationPBKDF(kCCPBKDF2, key.data(), key.size(), salt.data(), salt.size(),
                         kCCPRFHmacAlgSHA256, (unsigned)iterations, bytes.data(), bytes.size());
    Keys k;
    k.enc.assign(bytes.begin(), bytes.begin() + 32);
    k.mac.assign(bytes.begin() + 32, bytes.end());
    return k;
}

static std::vector<unsigned char> hmac(const std::vector<unsigned char>& key, const unsigned char* data, size_t len) {
    std::vector<unsigned char> out(CC_SHA256_DIGEST_LENGTH);
    CCHmac(kCCHmacAlgSHA256, key.data(), key.size(), data, len, out.data());
    return out;
}

static bool fixedEquals(const std::vector<unsigned char>& a, const std::vector<unsigned char>& b) {
    if (a.size() != b.size()) return false;
    unsigned diff = 0;
    for (size_t i = 0; i < a.size(); i++) diff |= a[i] ^ b[i];
    return diff == 0;
}

// base64( IV[16] | ciphertext | HMAC-SHA256(IV | ciphertext)[32] )
static std::string encrypt(const Keys& keys, const std::string& plain) {
    std::vector<unsigned char> iv = randomBytes(16);
    std::vector<unsigned char> ct(plain.size() + kCCBlockSizeAES128);
    size_t ctLen = 0;
    CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
            keys.enc.data(), keys.enc.size(), iv.data(),
            plain.data(), plain.size(), ct.data(), ct.size(), &ctLen);
    std::vector<unsigned char> body = iv;
    body.insert(body.end(), ct.begin(), ct.begin() + (long)ctLen);
    std::vector<unsigned char> mac = hmac(keys.mac, body.data(), body.size());
    body.insert(body.end(), mac.begin(), mac.end());
    return base64Encode(body.data(), body.size());
}

static std::optional<std::string> decrypt(const Keys& keys, const std::string& encoded) {
    bool ok = false;
    std::vector<unsigned char> all = base64Decode(encoded, &ok);
    if (!ok || all.size() < 16 + 16 + 32) return std::nullopt;
    std::vector<unsigned char> body(all.begin(), all.end() - 32);
    std::vector<unsigned char> tag(all.end() - 32, all.end());
    if (!fixedEquals(hmac(keys.mac, body.data(), body.size()), tag)) return std::nullopt;
    std::vector<unsigned char> out(body.size());
    size_t outLen = 0;
    CCCryptorStatus status = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                     keys.enc.data(), keys.enc.size(), body.data(),
                                     body.data() + 16, body.size() - 16, out.data(), out.size(), &outLen);
    if (status != kCCSuccess) return std::nullopt;
    return std::string((const char*)out.data(), outLen);
}

bool ExportFile::hasPasswords() const {
    if (!hasProtection) return false;
    for (const ExportedConnection& c : connections)
        if (c.encryptedPassword && !c.encryptedPassword->empty()) return true;
    return false;
}

static JPtr exportedToJson(const ConnectionConfig& c, const std::optional<std::string>& password) {
    JPtr o = JValue::makeObject();
    o->set("Name", JValue::makeString(c.name));
    o->set("ServiceBaseUrl", JValue::makeString(c.serviceBaseUrl));
    o->set("Application", JValue::makeString(c.application));
    o->set("Username", JValue::makeString(c.username));
    o->set("SavePassword", JValue::makeBool(c.savePassword));
    o->set("LocalFolderPath", JValue::makeString(c.localFolderPath));
    o->set("DefaultDeployMethod",
           JValue::makeString(c.defaultDeployMethod == DeployMethod::CmAndHp ? "CmAndHp" : "CmOnly"));
    o->set("PullDimensionMembers", JValue::makeBool(c.pullDimensionMembers));
    o->set("ReadOnly", JValue::makeBool(c.readOnly));
    o->set("PullIpm", JValue::makeBool(c.pullIpm));
    if (password) o->set("Password", JValue::makeString(*password));
    return o;
}

int exportTo(const std::string& path, const std::vector<ConnectionConfig>& connections, const std::string& key) {
    JPtr file = JValue::makeObject();
    file->set("format", JValue::makeString(FormatName));
    file->set("version", JValue::makeInt(FormatVersion));
    file->set("exportedAt", JValue::makeString(utcNowFormat("%Y-%m-%dT%H:%M:%SZ")));

    std::optional<Keys> keys;
    JPtr protection;
    if (!key.empty()) {
        std::vector<unsigned char> salt = randomBytes(16);
        keys = derive(key, salt, kIterations);
        protection = JValue::makeObject();
        protection->set("kdf", JValue::makeString("PBKDF2-SHA256"));
        protection->set("iterations", JValue::makeInt(kIterations));
        protection->set("salt", JValue::makeString(base64Encode(salt.data(), salt.size())));
        protection->set("cipher", JValue::makeString("AES-256-CBC+HMAC-SHA256"));
        std::vector<unsigned char> check =
            hmac(keys->mac, (const unsigned char*)kKeyCheckLabel, strlen(kKeyCheckLabel));
        protection->set("keyCheck", JValue::makeString(base64Encode(check.data(), check.size())));
    }

    int passwords = 0;
    JPtr arr = JValue::makeArray();
    for (const ConnectionConfig& c : connections) {
        std::optional<std::string> password;
        if (keys && c.savePassword) {
            if (auto plain = Credentials::getPassword(c)) {
                password = encrypt(*keys, *plain);
                passwords++;
            }
        }
        arr->push(exportedToJson(c, password));
    }
    if (passwords > 0 && protection) file->set("passwordProtection", protection);
    file->set("connections", arr);
    if (!writeFile(path, file->dump(true)))
        throw EpmException("Could not write " + path + ".");
    return passwords;
}

ExportFile read(const std::string& path) {
    auto text = readFile(path);
    if (!text) throw EpmException("The file could not be read: " + path);
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject() ||
        !root->getString("format") || *root->getString("format") != FormatName ||
        !root->get("connections"))
        throw EpmException("The file is not a CalcStudio connections export.");
    ExportFile file;
    if (JPtr v = root->get("version"); v && v->type == json::JType::Int) file.version = (int)v->i;
    if (file.version > FormatVersion)
        throw EpmException("The file was exported by a newer CalcStudio (format " +
                           std::to_string(file.version) + "). Update the plugin to import it.");
    if (const std::string* s = root->getString("exportedAt")) file.exportedAt = *s;
    if (JPtr p = root->get("passwordProtection"); p && p->isObject()) {
        file.hasProtection = true;
        if (JPtr v = p->get("iterations"); v && v->type == json::JType::Int) file.iterations = (int)v->i;
        if (const std::string* s = p->getString("salt")) file.saltB64 = *s;
        if (const std::string* s = p->getString("keyCheck")) file.keyCheckB64 = *s;
        if (file.iterations < 10000 || file.iterations > 5000000)
            throw EpmException("The file's password protection settings are not valid.");
    }
    JPtr conns = root->get("connections");
    if (conns && conns->isArray())
        for (const JPtr& o : conns->arr) {
            if (!o || !o->isObject())
                throw EpmException("The file is not a CalcStudio connections export.");
            ExportedConnection ec;
            ec.config = ConfigStore::configFromJson(o);
            if (const std::string* pw = o->getString("Password")) ec.encryptedPassword = *pw;
            // The password goes to the service URL: no plain-http imports.
            std::string url = trim(ec.config.serviceBaseUrl);
            if (!istartsWith(url, "https://"))
                throw EpmException("The connection '" + ec.config.name + "' in the file has no https:// "
                                   "service URL ('" + ec.config.serviceBaseUrl + "'), so it can't be imported.");
            file.connections.push_back(std::move(ec));
        }
    return file;
}

static std::optional<Keys> keysFor(const ExportFile& file, const std::string& key) {
    if (!file.hasProtection || key.empty()) return std::nullopt;
    bool ok = false;
    std::vector<unsigned char> salt = base64Decode(file.saltB64, &ok);
    if (!ok) return std::nullopt;
    return derive(key, salt, file.iterations);
}

bool isKeyCorrect(const ExportFile& file, const std::string& key) {
    auto keys = keysFor(file, key);
    if (!keys) return false;
    bool ok = false;
    std::vector<unsigned char> expected = base64Decode(file.keyCheckB64, &ok);
    if (!ok) return false;
    return fixedEquals(hmac(keys->mac, (const unsigned char*)kKeyCheckLabel, strlen(kKeyCheckLabel)), expected);
}

ConnectionConfig toConfig(const ExportFile& file, const ExportedConnection& c, const std::string& key) {
    ConnectionConfig cfg = c.config;
    std::optional<std::string> password;
    if (c.encryptedPassword && !c.encryptedPassword->empty() && !key.empty())
        if (auto keys = keysFor(file, key)) password = decrypt(*keys, *c.encryptedPassword);
    cfg.savePassword = password.has_value();
    if (password) Credentials::savePassword(cfg, *password);
    return cfg;
}

} // namespace ConnectionTransfer

// ---------------------------------------------------------------- PluginSettings.cs

static std::string settingsFile() { return pathJoin(ConfigStore::settingsDir(), "settings.json"); }

PluginSettings PluginSettings::load() {
    PluginSettings s;
    auto text = readFile(settingsFile());
    if (!text) return s;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return s;
    auto boolean = [&](const char* key, bool fallback) {
        JPtr v = root->get(key);
        return v && v->type == json::JType::Bool ? v->b : fallback;
    };
    s.installCalcScriptLanguage = boolean("InstallCalcScriptLanguage", true);
    s.handleCalcScriptComments = boolean("HandleCalcScriptComments", true);
    s.autoCompleteCalcScript = boolean("AutoCompleteCalcScript", true);
    s.autoCompleteGroovy = boolean("AutoCompleteGroovy", true);
    return s;
}

static PluginSettings* g_settings = nullptr;

PluginSettings& PluginSettings::current() {
    if (!g_settings) g_settings = new PluginSettings(load());
    return *g_settings;
}

void PluginSettings::save(const PluginSettings& settings) {
    JPtr root = JValue::makeObject();
    root->set("InstallCalcScriptLanguage", JValue::makeBool(settings.installCalcScriptLanguage));
    root->set("HandleCalcScriptComments", JValue::makeBool(settings.handleCalcScriptComments));
    root->set("AutoCompleteCalcScript", JValue::makeBool(settings.autoCompleteCalcScript));
    root->set("AutoCompleteGroovy", JValue::makeBool(settings.autoCompleteGroovy));
    writeFile(settingsFile(), root->dump(true));
    if (!g_settings) g_settings = new PluginSettings();
    *g_settings = settings;
}

// ---------------------------------------------------------------- UiState.cs

static std::string uiStateFile() { return pathJoin(ConfigStore::settingsDir(), "ui_state.json"); }

UiState UiState::load() {
    UiState s;
    auto text = readFile(uiStateFile());
    if (!text) return s;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return s;
    if (JPtr v = root->get("LocalValidationNoticeCount"); v && v->type == json::JType::Int)
        s.localValidationNoticeCount = (int)v->i;
    if (JPtr v = root->get("LocalValidationNoticeDismissed"); v && v->type == json::JType::Bool)
        s.localValidationNoticeDismissed = v->b;
    if (JPtr files = root->get("LanguageFiles"); files && files->isObject())
        for (const auto& kv : files->obj) {
            if (!kv.second || !kv.second->isObject()) continue;
            GeneratedFile g;
            if (const std::string* h = kv.second->getString("Hash")) g.hash = *h;
            if (JPtr v = kv.second->get("Version"); v && v->type == json::JType::Int) g.version = (int)v->i;
            s.languageFiles[kv.first] = g;
        }
    if (JPtr sizes = root->get("WindowSizes"); sizes && sizes->isObject())
        for (const auto& kv : sizes->obj) {
            std::vector<int> wh;
            if (kv.second && kv.second->isArray())
                for (const JPtr& x : kv.second->arr)
                    if (x && x->type == json::JType::Int) wh.push_back((int)x->i);
            s.windowSizes[kv.first] = wh;
        }
    if (JPtr keep = root->get("PasswordKeep"); keep && keep->isObject())
        for (const auto& kv : keep->obj)
            if (kv.second && kv.second->isString()) s.passwordKeep[kv.first] = kv.second->s;
    return s;
}

void UiState::save() const {
    JPtr root = JValue::makeObject();
    root->set("LocalValidationNoticeCount", JValue::makeInt(localValidationNoticeCount));
    root->set("LocalValidationNoticeDismissed", JValue::makeBool(localValidationNoticeDismissed));
    JPtr files = JValue::makeObject();
    for (const auto& kv : languageFiles) {
        JPtr g = JValue::makeObject();
        g->set("Hash", JValue::makeString(kv.second.hash));
        g->set("Version", JValue::makeInt(kv.second.version));
        files->set(kv.first, g);
    }
    root->set("LanguageFiles", files);
    JPtr sizes = JValue::makeObject();
    for (const auto& kv : windowSizes) {
        JPtr arr = JValue::makeArray();
        for (int v : kv.second) arr->push(JValue::makeInt(v));
        sizes->set(kv.first, arr);
    }
    root->set("WindowSizes", sizes);
    JPtr keep = JValue::makeObject();
    for (const auto& kv : passwordKeep) keep->set(kv.first, JValue::makeString(kv.second));
    root->set("PasswordKeep", keep);
    writeFile(uiStateFile(), root->dump(true));
}

// ---------------------------------------------------------------- PromptValues.cs

namespace PromptValues {

static std::string promptValuesFile() { return pathJoin(ConfigStore::settingsDir(), "prompt_values.json"); }

static std::map<std::string, IMap, ILess> loadAll() {
    std::map<std::string, IMap, ILess> result;
    auto text = readFile(promptValuesFile());
    if (!text) return result;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return result;
    for (const auto& kv : root->obj) {
        IMap values;
        if (kv.second && kv.second->isObject())
            for (const auto& vk : kv.second->obj)
                if (vk.second && vk.second->isString()) values[vk.first] = vk.second->s;
        result[kv.first] = values;
    }
    return result;
}

IMap load(const std::string& connectionKey) {
    auto all = loadAll();
    auto it = all.find(connectionKey);
    return it != all.end() ? it->second : IMap{};
}

void save(const std::string& connectionKey, const IMap& values) {
    if (connectionKey.empty() || values.empty()) return;
    auto all = loadAll();
    IMap& stored = all[connectionKey];
    for (const auto& kv : values) stored[kv.first] = kv.second;
    JPtr root = JValue::makeObject();
    for (const auto& ck : all) {
        JPtr o = JValue::makeObject();
        for (const auto& kv : ck.second) o->set(kv.first, JValue::makeString(kv.second));
        root->set(ck.first, o);
    }
    writeFile(promptValuesFile(), root->dump(true));
}

int count() {
    int n = 0;
    for (const auto& kv : loadAll()) n += (int)kv.second.size();
    return n;
}
void clearAll() { deleteFile(promptValuesFile()); }

} // namespace PromptValues

// ---------------------------------------------------------------- PlanningPending.cs

namespace PlanningPending {

static std::string pendingFile() { return pathJoin(ConfigStore::settingsDir(), "planning_pending.json"); }

static std::map<std::string, ISet, ILess> loadAll() {
    std::map<std::string, ISet, ILess> result;
    auto text = readFile(pendingFile());
    if (!text) return result;
    bool ok = false;
    JPtr root = JValue::parse(*text, &ok);
    if (!ok || !root || !root->isObject()) return result;
    for (const auto& kv : root->obj) {
        ISet rules;
        if (kv.second && kv.second->isArray())
            for (const JPtr& x : kv.second->arr)
                if (x && x->isString()) rules.insert(x->s);
        result[kv.first] = rules;
    }
    return result;
}

static std::string keyOf(const std::string& planType, const std::string& cube, const std::string& ruleName) {
    return planType + "/" + cube + "/" + ruleName;
}

bool isPending(const std::string& connectionKey, const std::string& planType,
               const std::string& cube, const std::string& ruleName) {
    if (connectionKey.empty()) return false;
    auto all = loadAll();
    auto it = all.find(connectionKey);
    return it != all.end() && it->second.count(keyOf(planType, cube, ruleName)) > 0;
}

void set(const std::string& connectionKey, const std::string& planType,
         const std::string& cube, const std::string& ruleName, bool pending) {
    if (connectionKey.empty()) return;
    auto all = loadAll();
    ISet& rules = all[connectionKey];
    std::string key = keyOf(planType, cube, ruleName);
    bool changed = pending ? rules.insert(key).second : rules.erase(key) > 0;
    if (!changed) return;
    if (rules.empty()) all.erase(connectionKey);

    JPtr root = JValue::makeObject();
    for (const auto& kv : all) {
        JPtr arr = JValue::makeArray();
        for (const std::string& r : kv.second) arr->push(JValue::makeString(r));
        root->set(kv.first, arr);
    }
    writeFile(pendingFile(), root->dump(true));
}

int count() {
    int n = 0;
    for (const auto& kv : loadAll()) n += (int)kv.second.size();
    return n;
}
void clearAll() { deleteFile(pendingFile()); }

} // namespace PlanningPending

} // namespace cse
