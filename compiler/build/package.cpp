// 包（build.md 第 2 节）：package.jsonc 的 JSONC 解析、找文件所在的包、读包的描述（name、prefix）。
// 依赖（"deps" 的本地目录、下载的包）、"overrides"、"warnings" 接着在这里做。
#include "build/driver.h"
#include "test.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/SHA256.h>
#include <llvm/Support/TimeProfiler.h>

#include <chrono>
#include <deque>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

namespace {

// ---------------------------------------------------------------- JSONC
// 照存档 base/json.c：一棵树（配置文件小，不做流式）；认 // 和 /* */ 注释、结尾的逗号；每个值记下开头的位置（报错指到 package.jsonc 的行列）

struct Json {
    enum class Kind : u8 { null, boolean, number, string, array, object } kind = Kind::null;
    u32 offset = 0;
    std::string str;
    double num = 0;
    bool b = false;
    std::vector<Json> items;
    std::vector<std::string> keys; // object：和 items 一一对应

    const Json *get(StringRef key) const {
        for (size_t i = 0; i < keys.size(); i++)
            if (keys[i] == key) return &items[i];
        return nullptr;
    }
    bool is_string() const { return kind == Kind::string; }
    bool is_object() const { return kind == Kind::object; }
    // 值在文字里占的一段（字符串带引号；别的标出开头一个字符）
    u32 length() const { return kind == Kind::string ? (u32)str.size() + 2 : 1; }
};

class JsonParser {
public:
    explicit JsonParser(StringRef text) : t_(text) {}

    // 出错时 err 是说明、err_at 是位置
    bool parse(Json &out) {
        if (!value(out, 0)) return false;
        ws();
        if (pos_ < t_.size()) return fail("unexpected text after the value");
        return true;
    }
    std::string err;
    u32 err_at = 0;

private:
    StringRef t_;
    size_t pos_ = 0;

    bool fail(const char *what) {
        if (err.empty()) err = what, err_at = (u32)pos_;
        return false;
    }
    bool at(char c) const { return pos_ < t_.size() && t_[pos_] == c; }

    void ws() {
        while (pos_ < t_.size()) {
            char c = t_[pos_];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                pos_++;
            } else if (c == '/' && pos_ + 1 < t_.size() && t_[pos_ + 1] == '/') {
                while (pos_ < t_.size() && t_[pos_] != '\n') pos_++;
            } else if (c == '/' && pos_ + 1 < t_.size() && t_[pos_ + 1] == '*') {
                size_t end = t_.find("*/", pos_ + 2);
                pos_ = end == StringRef::npos ? t_.size() : end + 2;
            } else {
                break;
            }
        }
    }

    unsigned hex4() {
        unsigned v = 0;
        for (int i = 0; i < 4 && pos_ < t_.size(); i++, pos_++) v = v * 16 + llvm::hexDigitValue(t_[pos_]);
        return v;
    }

    static void utf8(std::string &out, unsigned cp) {
        if (cp < 0x80) {
            out += (char)cp;
        } else if (cp < 0x800) {
            out += (char)(0xC0 | (cp >> 6)), out += (char)(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            out += (char)(0xE0 | (cp >> 12)), out += (char)(0x80 | ((cp >> 6) & 0x3F)), out += (char)(0x80 | (cp & 0x3F));
        } else {
            out += (char)(0xF0 | (cp >> 18)), out += (char)(0x80 | ((cp >> 12) & 0x3F)), out += (char)(0x80 | ((cp >> 6) & 0x3F)), out += (char)(0x80 | (cp & 0x3F));
        }
    }

    bool string(std::string &out) {
        pos_++; // "
        while (pos_ < t_.size() && t_[pos_] != '"') {
            char c = t_[pos_++];
            if (c != '\\') {
                out += c;
                continue;
            }
            if (pos_ >= t_.size()) break;
            char e = t_[pos_++];
            switch (e) {
            case 'n': out += '\n'; break;
            case 'r': out += '\r'; break;
            case 't': out += '\t'; break;
            case 'b': out += '\b'; break;
            case 'f': out += '\f'; break;
            case 'u': {
                unsigned cp = hex4();
                if (cp >= 0xD800 && cp < 0xDC00 && pos_ + 6 <= t_.size() && t_[pos_] == '\\' && t_[pos_ + 1] == 'u') { // 代理对
                    pos_ += 2;
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (hex4() - 0xDC00);
                }
                utf8(out, cp);
                break;
            }
            default: out += e; break; // \" \\ \/
            }
        }
        if (pos_ >= t_.size()) return fail("unterminated string");
        pos_++;
        return true;
    }

    bool container(Json &out, unsigned depth, bool object) {
        pos_++; // [ 或 {
        out.kind = object ? Json::Kind::object : Json::Kind::array;
        char close = object ? '}' : ']';
        ws();
        if (at(close)) {
            pos_++;
            return true;
        }
        for (;;) {
            ws();
            if (object) {
                std::string key;
                if (!at('"') || !string(key)) return fail("expected a key");
                ws();
                if (!at(':')) return fail("expected ':'");
                pos_++;
                out.keys.push_back(std::move(key));
            }
            out.items.emplace_back();
            if (!value(out.items.back(), depth + 1)) return false;
            ws();
            if (at(',')) {
                pos_++;
                ws();
                if (at(close)) { // 结尾的逗号
                    pos_++;
                    return true;
                }
                continue;
            }
            if (at(close)) {
                pos_++;
                return true;
            }
            return fail(object ? "expected ',' or '}'" : "expected ',' or ']'");
        }
    }

    bool value(Json &out, unsigned depth) {
        if (depth > 256) return fail("nested too deeply");
        ws();
        out.offset = (u32)pos_;
        if (pos_ >= t_.size()) return fail("unexpected end");
        char c = t_[pos_];
        StringRef rest = t_.substr(pos_);
        if (c == '{' || c == '[') return container(out, depth, c == '{');
        if (c == '"') {
            out.kind = Json::Kind::string;
            return string(out.str);
        }
        if (rest.starts_with("true") || rest.starts_with("false")) {
            out.kind = Json::Kind::boolean;
            out.b = c == 't';
            pos_ += out.b ? 4 : 5;
            return true;
        }
        if (rest.starts_with("null")) {
            pos_ += 4;
            return true;
        }
        if (c == '-' || llvm::isDigit(c)) {
            size_t n = rest.find_first_not_of("+-0123456789.eE");
            StringRef num = rest.substr(0, n);
            out.kind = Json::Kind::number;
            if (num.getAsDouble(out.num)) return fail("malformed number");
            pos_ += num.size();
            return true;
        }
        return fail("unexpected character");
    }
};

// 能当代码里的名字（字母、数字、_，不以数字开头）
bool good_name(StringRef s) {
    if (s.empty() || llvm::isDigit(s[0])) return false;
    return llvm::all_of(s, [](char c) { return llvm::isAlnum(c) || c == '_'; });
}

// 依赖的 "dir"：压缩包里的相对路径，不许往外走（..）
bool good_subdir(StringRef s) {
    if (s.empty() || path::is_absolute(s) || s.starts_with("/") || s.starts_with("\\")) return false;
    for (auto it = path::begin(s), end = path::end(s); it != end; ++it)
        if (*it == "..") return false;
    return true;
}

// 包名：一段或者几段名字用 . 连起来（std.core、std.http：std. 开头的留给官方的包，用户 2026-12-11 定）
bool good_package_name(StringRef s) {
    llvm::SmallVector<StringRef, 4> parts;
    s.split(parts, '.');
    return llvm::all_of(parts, good_name);
}


// 写 JSON 的字符串（basalt add 写进 package.jsonc）
std::string json_string(StringRef s) {
    std::string out = "\"";
    for (char c : s) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\t': out += "\\t"; break;
        default: out += c;
        }
    }
    return out + "\"";
}

// 往上找第一个有 package.jsonc 的目录（start 是文件时从它所在的目录起）；没有是空串
std::string package_dir_of(StringRef start) {
    std::string dir = file_key(start);
    if (!fs::is_directory(dir)) dir = path::parent_path(dir).str();
    for (;;) {
        if (fs::is_regular_file(path_join(dir, "package.jsonc"))) return dir;
        std::string up = path::parent_path(dir).str(); // 先拷出来：它指着 dir 自己的内存
        if (up.empty() || up == dir) return {};
        dir = up;
    }
}

// ---------------------------------------------------------------- 外部包的仓库（照存档 driver/pkgs.c）
// 用户定的：链接 + 哈希就是钉死的版本，下载一次解进全机器一份的 pkgs/<哈希>/，之后离线也能编。自己定的：
// - 哈希算解开后的文件（相对路径 + 内容），不算压缩包；只有一个顶层目录时去掉它（GitHub 的源码包是 仓库-版本/ 一层）；
// - 下载用 curl、解压用 tar（Windows 用 System32 里自带的；Linux 上 .zip 用 unzip），下载和构建都不执行包里的代码；
// - 镜像 BASALT_PACKAGE_MIRROR 换掉 https://github.com/ 这个前缀，私有仓库的令牌 BASALT_GITHUB_TOKEN 只发给 github 的地址。

constexpr StringRef kHashPrefix = "sha256-";

// 目录树的内容哈希：文件按相对路径（/ 分隔）的字节序排，每个依次喂 路径、0、8 字节小端的长度、内容；空目录不算
std::string tree_hash(StringRef dir) {
    std::vector<std::string> rel;
    std::error_code ec;
    for (fs::recursive_directory_iterator it(dir, ec), end; it != end && !ec; it.increment(ec)) {
        if (it->type() != fs::file_type::regular_file) continue;
        std::string r = StringRef(it->path()).drop_front(dir.size() + 1).str();
        std::replace(r.begin(), r.end(), '\\', '/');
        rel.push_back(r);
    }
    std::sort(rel.begin(), rel.end());
    llvm::SHA256 h;
    for (const std::string &r : rel) {
        auto buf = llvm::MemoryBuffer::getFile(path_join(dir, r), /*IsText=*/false);
        StringRef text = buf ? (*buf)->getBuffer() : StringRef();
        uint8_t head[9] = {0};
        for (int k = 0; k < 8; k++) head[1 + k] = (uint8_t)((uint64_t)text.size() >> (8 * k));
        h.update(r);
        h.update(llvm::ArrayRef<uint8_t>(head));
        h.update(text);
    }
    return (kHashPrefix + llvm::toHex(h.final(), /*LowerCase=*/true)).str();
}

// 哈希 → 仓库里的目录；哈希的样子不对是空串
std::string hash_dir(StringRef store, StringRef hash) {
    if (!hash.starts_with(kHashPrefix) || hash.size() != kHashPrefix.size() + 64) return {};
    StringRef hex = hash.drop_front(kHashPrefix.size());
    if (!llvm::all_of(hex, [](char c) { return llvm::isDigit(c) || (c >= 'a' && c <= 'f'); })) return {};
    return path_join(store, hex);
}

// Windows：系统自带的 curl / tar（System32 里的：Git 带的 GNU tar 不认盘符、不解 zip）；Linux：PATH 里的
std::string tool(StringRef name) {
#ifdef _WIN32
    if (auto root = llvm::sys::Process::GetEnv("SystemRoot")) return path_join(*root, "System32", (name + ".exe").str());
#endif
    if (auto p = llvm::sys::findProgramByName(name)) return *p;
    return name.str();
}

// 跑一个工具（只防卡死：大包慢慢下）；失败时 err 是它的标准错误
bool run_tool(const std::vector<std::string> &argv, const char *what, std::string &err) {
    llvm::SmallString<128> log;
    if (fs::createTemporaryFile("basalt-tool", "txt", log)) log.clear();
    std::vector<StringRef> args(argv.begin(), argv.end());
    std::optional<StringRef> redirects[] = {StringRef(""), StringRef(""), StringRef(log)};
    std::string exec_err;
    int rc = run_process(argv[0], args, redirects, 600, &exec_err);
    std::string out;
    if (!log.empty()) {
        if (auto buf = llvm::MemoryBuffer::getFile(log)) out = (*buf)->getBuffer().rtrim().str();
        fs::remove(log);
    }
    if (rc == 0) return true;
    err = rc < 0 ? std::string(what) + ": can't run '" + argv[0] + "'" + (exec_err.empty() ? "" : " (" + exec_err + ")") : std::string(what) + " failed: " + out;
    return false;
}

bool download(std::string url, StringRef file, std::string &err) {
    auto mirror = llvm::sys::Process::GetEnv("BASALT_PACKAGE_MIRROR");
    if (mirror && !mirror->empty() && StringRef(url).starts_with("https://github.com/"))
        url = StringRef(*mirror).rtrim('/').str() + "/" + url.substr(19);
    std::vector<std::string> argv = {tool("curl"), "-fsSL", "-o", file.str()};
    auto token = llvm::sys::Process::GetEnv("BASALT_GITHUB_TOKEN");
    if (token && !token->empty() && StringRef(url).contains("github")) argv.insert(argv.end(), {"-H", "Authorization: Bearer " + *token});
    argv.push_back(url);
    return run_tool(argv, "downloading the package", err);
}

bool extract(StringRef archive, StringRef dir, std::string &err) {
#ifndef _WIN32
    if (archive.ends_with(".zip")) return run_tool({"unzip", "-q", archive.str(), "-d", dir.str()}, "unpacking the package (unzip)", err);
#endif
    return run_tool({tool("tar"), "-xf", archive.str(), "-C", dir.str()}, "unpacking the package (tar)", err);
}

// 下载 url、解开、算哈希、放进仓库（want 非空时要对得上；已经在仓库里就不下载）；hash 是解开后的内容哈希
bool fetch_package(StringRef store, StringRef url, StringRef want, std::string &hash, std::string &err) {
    if (!want.empty()) {
        std::string dest = hash_dir(store, want);
        if (dest.empty()) {
            err = "'" + want.str() + "' is not a package hash (sha256- and 64 hex digits)";
            return false;
        }
        if (fs::is_directory(dest)) {
            hash = want.str();
            return true;
        }
    }
    std::string tmp = path_join(store, "tmp-" + std::to_string(llvm::sys::Process::getProcessId()) + "-" +
                                      std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::string unpacked = path_join(tmp, "x");
    if (fs::create_directories(unpacked)) {
        err = "can't create " + unpacked;
        return false;
    }
    StringRef name = path::filename(StringRef(url).split('?').first);
    std::string archive = path_join(tmp, name.empty() ? StringRef("package.tar.gz") : name);
    bool ok = download(url.str(), archive, err) && extract(archive, unpacked, err);
    if (ok) {
        std::string root = unpacked;
        std::vector<std::string> dirs;
        size_t files = 0;
        std::error_code ec;
        for (fs::directory_iterator it(unpacked, ec), end; it != end && !ec; it.increment(ec))
            it->type() == fs::file_type::directory_file ? dirs.push_back(it->path()) : (void)++files;
        if (dirs.size() == 1 && files == 0) root = dirs[0];
        std::string got = tree_hash(root);
        if (!want.empty() && got != want) {
            err = "the content hash of " + url.str() + " is " + got + ", but package.jsonc says " + want.str() + " (the package changed: check it, then update the hash)";
            ok = false;
        } else {
            // 同时跑的另一个构建可能已经放好了同样的内容：在了就用它的
            std::string dest = hash_dir(store, got);
            if (fs::rename(root, dest) && !fs::is_directory(dest)) {
                err = "can't move the package into " + dest;
                ok = false;
            }
            hash = got;
        }
    }
    fs::remove_directories(tmp);
    return ok;
}

// ---------------------------------------------------------------- 依赖图

// 读入口所在的包和它（递归）的依赖（照存档 sema/resolve.c 的 load_package / load_dep）：
// 一次构建里一个包只有一个版本（B004，用户 2026-12-09 定）、根包的 overrides 换掉整个依赖图里同名的、环（B003）、前缀撞了（B005）
class Graph {
public:
    explicit Graph(Frontend &fe) : fe_(fe), D(fe.diags), store_(fe.store.empty() ? package_store() : fe.store) {}

    // dir 里的包（dir 要有 package.jsonc）；同一个目录只读一次。from：要它的那个依赖（根包是空的）
    unsigned load(const std::string &dir, bool root, Span from) {
        for (unsigned i = 0; i < fe_.packages.size(); i++) {
            const Package &p = fe_.packages[i];
            if (p.implicit || p.dir != dir) continue;
            if (p.state == 1) {
                D.error("B003", from, "packages depend on each other in a cycle (through " + display_path(dir) + ")");
                return kNoUnit;
            }
            return i;
        }
        std::string config = path_join(dir, "package.jsonc");
        if (!fs::is_regular_file(config)) {
            D.error("B001", from, "no package.jsonc in " + display_path(dir));
            return kNoUnit;
        }
        Package p;
        p.dir = p.source = dir;
        p.name = p.prefix = name_part(path::filename(dir)); // package.jsonc 读坏时用目录名，免得后面连着报
        p.state = 1;
        fe_.packages.push_back(std::move(p));
        unsigned id = (unsigned)fe_.packages.size() - 1;
        read(id, config, root);
        fe_.packages[id].state = 2;
        return id;
    }

private:
    Frontend &fe_;
    Diags &D;
    std::string store_;
    std::deque<Json> configs_; // 留着：根包的 overrides 读依赖的依赖时还要用
    const Json *overrides_ = nullptr;
    std::string overrides_dir_;
    u32 overrides_file_ = 0;

    static Span span(u32 file, const Json &j) { return Span{file, j.offset, j.offset + j.length()}; }

    // package.jsonc：name、prefix、warnings、deps；根包还有 overrides。报错指到它的行列（B001）
    void read(unsigned id, const std::string &config, bool root) {
        auto buf = llvm::MemoryBuffer::getFile(config);
        if (!buf) {
            D.error("B001", Span{}, "can't read " + display_path(config) + ": " + buf.getError().message());
            return;
        }
        const SourceFile &f = fe_.sources.add(display_path(config), (*buf)->getBuffer().str());
        fe_.packages[id].config = f.id;
        configs_.emplace_back();
        Json &j = configs_.back();
        JsonParser p(f.text);
        if (!p.parse(j)) {
            D.error("B001", Span{f.id, p.err_at, p.err_at + 1}, "package.jsonc: " + p.err);
            return;
        }
        if (!j.is_object()) {
            D.error("B001", span(f.id, j), "package.jsonc holds an object: { \"name\": \"…\" }");
            return;
        }
        const Json *name = j.get("name"), *prefix = j.get("prefix");
        if (!name || !name->is_string() || !good_package_name(name->str))
            D.error("B001", span(f.id, name ? *name : j), "\"name\" must be names usable in code joined by '.' (letters, digits and _, not starting with a digit)");
        else
            fe_.packages[id].name = fe_.packages[id].prefix = name->str;
        if (prefix && (!prefix->is_string() || !good_name(prefix->str)))
            D.error("B001", span(f.id, *prefix), "\"prefix\" must be a name usable in code (letters, digits and _, not starting with a digit)");
        else if (prefix)
            fe_.packages[id].prefix = prefix->str;
        for (unsigned q = 0; q < fe_.packages.size(); q++) // 符号名靠前缀分开：两个包撞了就撞名
            if (q != id && fe_.packages[q].prefix == fe_.packages[id].prefix)
                D.error("B005", span(f.id, prefix ? *prefix : name ? *name : j), "this package and the one in " + display_path(fe_.packages[q].dir) +
                                                                                     " both use the prefix '" + fe_.packages[id].prefix + "'; set a different \"prefix\" in one's package.jsonc");
        if (const Json *w = j.get("warnings")) { // { "unused": "error", "naming": "off" }：只管这个包自己的代码
            if (!w->is_object()) D.error("B001", span(f.id, *w), "\"warnings\" must be an object");
            for (size_t i = 0; w->is_object() && i < w->keys.size(); i++) {
                const Json &level = w->items[i];
                int k = llvm::is_contained(kWarningKinds, w->keys[i]) ? warning_kind(w->keys[i]) : -1; // 只认名字（不认 S101）
                int v = !level.is_string() ? -1 : level.str == "warn" ? 0 : level.str == "error" ? 1 : level.str == "off" ? 2 : -1;
                if (k < 0) {
                    std::string kinds;
                    for (const char *s : kWarningKinds) kinds += (kinds.empty() ? "" : ", ") + std::string(s);
                    D.error("B001", span(f.id, level), "unknown kind of warning '" + w->keys[i] + "' (" + kinds + ")");
                }
                else if (v < 0)
                    D.error("B001", span(f.id, level), "a warning's level is \"warn\", \"error\" or \"off\"");
                else
                    fe_.packages[id].warn[k] = (u8)v;
            }
        }
        if (const Json *c = j.get("c")) c_config(fe_.packages[id], f.id, *c);
        if (root) {
            if (const Json *ov = j.get("overrides"); ov && !ov->is_object()) D.error("B001", span(f.id, *ov), "\"overrides\" must be an object");
            else overrides_ = ov, overrides_dir_ = fe_.packages[id].dir, overrides_file_ = f.id;
        }
        const Json *deps = j.get("deps");
        if (!deps) return;
        if (!deps->is_object()) {
            D.error("B001", span(f.id, *deps), "\"deps\" must be an object");
            return;
        }
        for (size_t i = 0; i < deps->keys.size(); i++) {
            const std::string &dname = deps->keys[i];
            const Json *ov = overrides_ ? overrides_->get(dname) : nullptr; // 根包选定的那个
            unsigned d = ov ? dep(id, dname, *ov, overrides_dir_, overrides_file_) : dep(id, dname, deps->items[i], fe_.packages[id].dir, f.id);
            if (d != kNoUnit) fe_.packages[id].deps.push_back({dname, d});
        }
    }

    // "c": { "sources": […], "include": […], "defines": { … }, "libs": […], "lib_dirs": […], "hooks": true, "modules": { 名字: { "headers", "strip_prefix", "defines", "link" } } }
    void c_config(Package &pk, u32 file, const Json &c) {
        if (!c.is_object()) {
            D.error("B001", span(file, c), "\"c\" must be an object");
            return;
        }
        auto strings = [&](const Json &obj, const char *key, std::vector<std::string> &out, bool path) {
            const Json *a = obj.get(key);
            if (!a) return;
            if (a->kind != Json::Kind::array) {
                D.error("B001", span(file, *a), std::string("\"") + key + "\" must be a list of strings");
                return;
            }
            for (const Json &s : a->items) {
                if (!s.is_string()) D.error("B001", span(file, s), std::string("\"") + key + "\" must be a list of strings");
                else out.push_back(path ? file_key(path_join(pk.dir, s.str)) : s.str);
            }
        };
        auto defines = [&](const Json &obj, std::vector<std::string> &out) {
            const Json *d = obj.get("defines");
            if (!d) return;
            if (!d->is_object()) {
                D.error("B001", span(file, *d), "\"defines\" must be an object: { \"NAME\": \"value\" }");
                return;
            }
            for (size_t i = 0; i < d->keys.size(); i++) {
                const Json &v = d->items[i];
                std::string val = v.is_string() ? v.str : v.kind == Json::Kind::boolean ? (v.b ? "1" : "0") : "";
                if (v.kind == Json::Kind::number) val = v.num == (double)(long long)v.num ? std::to_string((long long)v.num) : std::to_string(v.num);
                out.push_back(d->keys[i] + "=" + val);
            }
        };
        strings(c, "sources", pk.c.sources, true);
        strings(c, "include", pk.c.include, true);
        strings(c, "libs", pk.c.libs, false);
        strings(c, "lib_dirs", pk.c.lib_dirs, true);
        defines(c, pk.c.defines);
        if (const Json *h = c.get("hooks")) {
            if (h->kind != Json::Kind::boolean) D.error("B001", span(file, *h), "\"hooks\" must be true or false");
            else pk.c.hooks = h->b;
        }
        const Json *ms = c.get("modules");
        if (!ms) return;
        if (!ms->is_object()) {
            D.error("B001", span(file, *ms), "\"modules\" must be an object: { \"name\": { \"headers\": […] } }");
            return;
        }
        for (size_t i = 0; i < ms->keys.size(); i++) {
            const Json &m = ms->items[i];
            if (!m.is_object() || !good_name(ms->keys[i])) {
                D.error("B001", span(file, m), "a C module is \"name\": { \"headers\": […] } with a name usable in code");
                continue;
            }
            CModule cm;
            cm.name = ms->keys[i];
            strings(m, "headers", cm.headers, false);
            strings(m, "strip_prefix", cm.strip_prefix, false);
            strings(m, "link", cm.link, false);
            defines(m, cm.defines);
            pk.c.modules.push_back(std::move(cm));
        }
    }

    // 一个依赖：本地的 {"path"}，或者外部包的 {"url", "hash"}（缺的下载进仓库），外部包可以再带 "dir"：包在压缩包里的哪个子目录
    // （第十三批：外面的项目引用 monorepo 里的一个包；同一个压缩包按哈希只下载一份，几个子目录是几个包）。
    // 同名的依赖来源不一样时报错、列出谁要哪个，报了以后照样用先读进来的那个（免得后面一串"名字没定义"）
    unsigned dep(unsigned owner, const std::string &dname, const Json &spec, const std::string &base, u32 file) {
        const Json *p = spec.get("path"), *url = spec.get("url"), *hash = spec.get("hash"), *sub = spec.get("dir");
        if (!spec.is_object() || (p != nullptr) == (url != nullptr) || (p && !p->is_string()) || (url && !url->is_string())) {
            D.error("B001", span(file, spec), "dependency '" + dname + "' needs either \"path\" or \"url\" and \"hash\"");
            return kNoUnit;
        }
        if (url && (!hash || !hash->is_string())) {
            D.error("B001", span(file, spec), "dependency '" + dname + "' has a \"url\" but no \"hash\" (basalt add writes both)");
            return kNoUnit;
        }
        if (sub && (!url || !sub->is_string() || !good_subdir(sub->str))) {
            D.error("B001", span(file, *sub), "dependency '" + dname + "': \"dir\" goes with \"url\" and names a folder inside the downloaded package (relative, no ..)");
            return kNoUnit;
        }
        std::string source = url ? url->str + (sub ? "#" + sub->str : "") : std::string(); // 外部包认的是 地址#子目录
        std::string ddir = p ? file_key(path_join(base, p->str)) : std::string();
        for (const Package &q : fe_.packages)
            for (auto &[n, di] : q.deps) {
                const Package &d = fe_.packages[di];
                if (n != dname || (url ? d.external && d.source == source : !d.external && d.dir == ddir)) continue;
                D.error("B004", span(file, spec), "package '" + dname + "' is required in two versions: '" + q.name + "' wants " + display_path(d.source) + ", '" +
                                                      fe_.packages[owner].name + "' wants " + (url ? source : display_path(ddir)) +
                                                      "; pick one in the root package's \"overrides\"");
                return di;
            }
        if (url) {
            ddir = hash_dir(store_, hash->str);
            if (ddir.empty() || !fs::is_directory(ddir)) {
                llvm::errs() << "basalt: fetching '" << dname << "' from " << url->str << "\n";
                std::string got, why;
                if (!fetch_package(store_, url->str, hash->str, got, why)) {
                    D.error("B002", span(file, *url), "dependency '" + dname + "': " + why);
                    return kNoUnit;
                }
                ddir = hash_dir(store_, got);
            }
            if (sub) ddir = path_join(ddir, sub->str);
        }
        unsigned d = load(ddir, false, span(file, spec));
        if (d != kNoUnit && url) fe_.packages[d].external = true, fe_.packages[d].source = source;
        return d;
    }
};

} // namespace

// b 是绝对路径（C:/x、/x）时就是 b（同 Python 的 os.path.join；package.jsonc 的 "path" 能写绝对路径）
std::string path_join(StringRef a, StringRef b) {
    if (path::is_absolute(b)) return b.str();
    llvm::SmallString<256> s(a);
    path::append(s, b);
    return std::string(s);
}
std::string path_join(StringRef a, StringRef b, StringRef c) { return path_join(path_join(a, b), c); }

std::optional<std::vector<std::string>> workspace_members(StringRef dir, llvm::raw_ostream &diag) {
    std::string file = path_join(dir, "basalt.workspace.jsonc");
    auto buf = llvm::MemoryBuffer::getFile(file);
    if (!buf) return std::nullopt;
    std::vector<std::string> out;
    auto bad = [&](const std::string &why) {
        report(diag) << display_path(file) << ": " << why;
        return std::vector<std::string>{};
    };
    JsonParser p((*buf)->getBuffer());
    Json j;
    if (!p.parse(j)) return bad(p.err);
    const Json *ms = j.is_object() ? j.get("members") : nullptr;
    if (!ms || ms->kind != Json::Kind::array || ms->items.empty()) return bad("a workspace is { \"members\": [\"path\", …] } with at least one member");
    for (const Json &m : ms->items) {
        if (!m.is_string()) return bad("members are folders (strings)");
        if (!fs::exists(path_join(path_join(dir, m.str), "package.jsonc"))) return bad("member '" + m.str + "' has no package.jsonc");
        out.push_back(m.str);
    }
    return out;
}

std::string package_store() {
    if (auto env = llvm::sys::Process::GetEnv("BASALT_PKGS_DIR"); env && !env->empty()) return *env;
#ifdef _WIN32
    if (auto local = llvm::sys::Process::GetEnv("LOCALAPPDATA")) return path_join(*local, "basalt", "pkgs");
#else
    if (auto home = llvm::sys::Process::GetEnv("HOME")) return path_join(*home, ".local/share/basalt", "pkgs");
#endif
    return "basalt-pkgs";
}

// 标准库（std.core 这个包）的文件夹：BASALT_STD；不然从编译器的可执行文件往上找有 std/core/index.bsl 的那层
// （装好的工具链是它的根下面的 std/core/，开发时是仓库的 std/core/）；都没有是空
std::string std_dir() {
    if (auto env = llvm::sys::Process::GetEnv("BASALT_STD"); env && !env->empty()) return *env;
    static int anchor;
    std::string exe = fs::getMainExecutable(nullptr, &anchor);
    for (std::string d = std::string(path::parent_path(exe)); !d.empty();) {
        if (fs::is_regular_file(path_join(d, "std/core/index.bsl"))) return path_join(d, "std/core");
        std::string up = std::string(path::parent_path(d));
        if (up == d) break;
        d = up;
    }
    return {};
}

void Frontend::load_packages(StringRef entry) {
    llvm::TimeTraceScope trace("packages");
    std::string dir = package_dir_of(entry);
    if (!dir.empty()) {
        Graph(*this).load(dir, true, Span{});
    } else {
        Package p; // 散文件：只有它自己的隐式包（名字是文件名）
        p.implicit = true;
        p.dir = std::string(path::parent_path(file_key(entry)));
        p.name = p.prefix = name_part(path::stem(entry));
        packages.push_back(std::move(p));
    }
    // 标准库：每个包都能 import std.…（只看得见 std/core/index.bsl 导出的）。它也是带 package.jsonc 的包，照普通的包读；
    // 根包就是 std（在 std 里写代码、basalt doc std/core）时 load 按目录去重拿到的就是根包。别的包用它时同下载的包：警告不报、不改名、不进覆盖率
    if (std::string sd = std_dir(); !sd.empty()) {
        unsigned id = Graph(*this).load(file_key(sd), false, Span{});
        if (id != kNoUnit) {
            std_package = (int)id;
            Package &p = packages[id];
            if (id != 0) p.external = true;
            if (p.name != "std.core") diags.error("B001", Span{p.config, 0, 0}, "the standard library's package.jsonc must have \"name\": \"std.core\" (import std.core.… looks for that name)");
        }
    }
}

int add_dependency(StringRef url, StringRef name, StringRef store, llvm::raw_ostream &out, StringRef subdir) {
    if (!subdir.empty() && !good_subdir(subdir)) {
        report(out) << "--dir names a folder inside the downloaded package (relative, no ..)";
        return 1;
    }
    std::string dir = package_dir_of(".");
    if (dir.empty()) {
        report(out) << "basalt add runs in a package (a folder with package.jsonc, or below one)";
        return 1;
    }
    std::string file = path_join(dir, "package.jsonc");
    auto buf = llvm::MemoryBuffer::getFile(file);
    std::string text = buf ? (*buf)->getBuffer().str() : std::string();
    Json j;
    JsonParser p(text);
    if (!buf || !p.parse(j) || !j.is_object()) {
        report(out) << display_path(file) << ": " << (!buf ? "can't read it" : p.err.empty() ? "it holds no object" : p.err);
        return 1;
    }
    std::string hash, err;
    if (!fetch_package(store, url, "", hash, err)) {
        report(out) << err;
        return 1;
    }
    std::string pkg_dir = hash_dir(store, hash);
    if (!subdir.empty()) pkg_dir = path_join(pkg_dir, subdir);
    if (!fs::is_regular_file(path_join(pkg_dir, "package.jsonc"))) {
        report(out) << "the package at " << url << (subdir.empty() ? "" : " in '" + subdir.str() + "'") << " has no package.jsonc";
        return 1;
    }
    std::string dname = name.str();
    if (dname.empty()) { // 名字默认是包自己 package.jsonc 的 name
        auto pbuf = llvm::MemoryBuffer::getFile(path_join(pkg_dir, "package.jsonc"));
        Json pj;
        JsonParser pp(pbuf ? (*pbuf)->getBuffer() : StringRef());
        if (pbuf && pp.parse(pj) && pj.get("name") && pj.get("name")->is_string()) dname = pj.get("name")->str;
        if (dname.empty()) {
            report(out) << "the package at " << url << " has no package.jsonc with a \"name\": give the name yourself (basalt add <url> <name>)";
            return 1;
        }
    }
    const Json *deps = j.get("deps");
    if (deps && deps->get(dname)) {
        report(out) << display_path(file) << " already has a dependency named '" << dname << "' (remove it first to replace it)";
        return 1;
    }
    std::string entry = json_string(dname) + ": { \"url\": " + json_string(url) + ", \"hash\": " + json_string(hash) +
                        (subdir.empty() ? std::string() : ", \"dir\": " + json_string(subdir)) + " }";
    // 插进去，别的文字（注释、空白）照原样：有 deps 就放在它的 { 后面，没有就在最外层的 } 前面加一个
    std::string updated;
    if (deps && deps->is_object()) {
        size_t at = deps->offset + 1;
        updated = text.substr(0, at) + "\n        " + entry + (deps->keys.empty() ? "" : ",") + text.substr(at);
    } else {
        size_t end = StringRef(text).rfind('}');
        size_t prev = StringRef(text).substr(0, end).find_last_not_of(" \t\r\n");
        bool comma = prev != StringRef::npos && text[prev] != ',' && text[prev] != '{';
        updated = text.substr(0, prev + 1) + (comma ? "," : "") + "\n    \"deps\": { " + entry + " }" + text.substr(prev + 1);
    }
    std::error_code ec;
    llvm::raw_fd_ostream os(file, ec);
    if (ec) {
        report(out) << "can't write " << display_path(file) << ": " << ec.message();
        return 1;
    }
    os << updated;
    out << "added '" << dname << "' (" << hash << ")\n";
    return 0;
}

// ---------------------------------------------------------------- 测试

static std::string jsonc_error(StringRef text) {
    Json j;
    JsonParser p(text);
    return p.parse(j) ? std::string() : p.err;
}

TEST("path_join：相对的接在后面，绝对的（C:/x、/x）就是它") {
    std::string rel = path_join("/a", "b");
    CHECK(StringRef(rel).starts_with("/a") && StringRef(rel).ends_with("b") && rel.size() == 4);
#ifdef _WIN32
    CHECK_EQ(path_join("C:/a", "D:/x/y"), std::string("D:/x/y"));
#else
    CHECK_EQ(path_join("/a", "/x/y"), std::string("/x/y"));
#endif
}

TEST("JSONC：注释、结尾的逗号、转义和代理对、位置") {
    Json j;
    JsonParser p("// 包\n{\n  \"name\": \"app\", /* 名字 */\n  \"deps\": [\"a\", \"b\",],\n  \"s\": \"a\\n\\u4e2d\\ud83d\\ude00\", \"n\": -2.5,\n}\n");
    CHECK(p.parse(j));
    CHECK_EQ(j.get("name")->str, std::string("app"));
    CHECK_EQ(j.get("name")->offset, 19u); // "// 包\n{\n  \"name\": " 是 19 个字节
    CHECK_EQ(j.get("deps")->items.size(), (size_t)2);
    CHECK_EQ(j.get("s")->str, std::string("a\n中😀"));
    CHECK_EQ(j.get("n")->num, -2.5);
    CHECK(j.get("missing") == nullptr);
    CHECK_EQ(jsonc_error("{\n  \"a\": 1\n  \"b\": 2\n}"), std::string("expected ',' or '}'"));
    CHECK_EQ(jsonc_error("{} x"), std::string("unexpected text after the value"));
    CHECK_EQ(jsonc_error("{\"a\": }"), std::string("unexpected character"));
}

static void write_file(const std::string &p, StringRef text) {
    fs::create_directories(path::parent_path(p));
    std::error_code ec;
    llvm::raw_fd_ostream os(p, ec);
    os << text;
}

// 在 dir 里放一个小包（名字 name、index.bsl 的 value() 返回 value），打成 dir/<name>-<value>.tar.gz，返回它的 file:// 地址
static std::string make_archive(const std::string &dir, const std::string &name, int value) {
    std::string src = path_join(dir, "src-" + name + "-" + std::to_string(value), name + "-1.0");
    write_file(path_join(src, "package.jsonc"), "{ \"name\": \"" + name + "\" }\n");
    write_file(path_join(src, "index.bsl"), "pub fn value() u32 {\n    return " + std::to_string(value) + ";\n}\n");
    std::string archive = path_join(dir, name + "-" + std::to_string(value) + ".tar.gz");
    std::string err;
    run_tool({tool("tar"), "-czf", archive, "-C", path::parent_path(src).str(), path::filename(src).str()}, "tar", err);
    std::string url = archive;
    std::replace(url.begin(), url.end(), '\\', '/');
    return url[0] == '/' ? "file://" + url : "file:///" + url;
}

TEST("外部包：内容哈希只看相对路径和内容；file:// 下载、解开、去掉顶层目录、进仓库；在了就不下载；哈希对不上报错；basalt add 写进 package.jsonc") {
    llvm::SmallString<256> tmp;
    CHECK(!fs::createUniqueDirectory("basalt-pkgs", tmp));
    std::string dir = file_key(tmp), store = path_join(dir, "store");
    write_file(path_join(dir, "one", "a.txt"), "A");
    write_file(path_join(dir, "one", "sub/b.txt"), "B");
    write_file(path_join(dir, "two", "sub/b.txt"), "B");
    write_file(path_join(dir, "two", "a.txt"), "A");
    std::string h1 = tree_hash(path_join(dir, "one"));
    CHECK(StringRef(h1).starts_with("sha256-") && h1.size() == 71);
    CHECK_EQ(h1, tree_hash(path_join(dir, "two")));
    write_file(path_join(dir, "two", "a.txt"), "a");
    CHECK(h1 != tree_hash(path_join(dir, "two")));
    CHECK(hash_dir(store, "sha256-xyz").empty() && hash_dir(store, "md5-0").empty());

    std::string url = make_archive(dir, "mathx", 7), hash, err;
    CHECK(fetch_package(store, url, "", hash, err));
    CHECK_EQ(err, std::string());
    std::string pd = hash_dir(store, hash);
    CHECK(fs::is_regular_file(path_join(pd, "index.bsl"))); // 顶层的 mathx-1.0/ 去掉了
    CHECK_EQ(tree_hash(pd), hash);
    std::string again;
    CHECK(fetch_package(store, "file:///nowhere", hash, again, err) && again == hash); // 已经在仓库里：不下载
    std::string wrong = "sha256-" + std::string(64, '0');
    CHECK(!fetch_package(store, url, wrong, again, err) && StringRef(err).contains("but package.jsonc says"));
    CHECK(!fetch_package(store, "file:///nowhere/x.tar.gz", "", again, err) && StringRef(err).contains("downloading the package failed"));

    std::string app = path_join(dir, "app");
    write_file(path_join(app, "package.jsonc"), "// 应用\n{\n    \"name\": \"app\"\n}\n");
    CHECK_EQ(package_dir_of(path_join(app, "sub/x.bsl")), app);
    llvm::SmallString<256> cwd;
    fs::current_path(cwd);
    fs::set_current_path(app);
    std::string out;
    llvm::raw_string_ostream os(out);
    CHECK_EQ(add_dependency(url, "", store, os), 0);
    CHECK(StringRef(out).contains("added 'mathx'"));
    auto text = [&] { return llvm::MemoryBuffer::getFile(path_join(app, "package.jsonc")).get()->getBuffer().str(); };
    CHECK(StringRef(text()).starts_with("// 应用") && StringRef(text()).contains("\"hash\": \"" + hash + "\""));
    CHECK_EQ(add_dependency(url, "", store, os), 1);
    CHECK(StringRef(out).contains("already has a dependency"));
    std::string url2 = make_archive(dir, "geo", 3); // 已经有 deps：插进它的 { 后面
    CHECK_EQ(add_dependency(url2, "", store, os), 0);
    Json j;
    std::string updated = text(); // JsonParser 只拿 StringRef：文字要活到解析完
    JsonParser p(updated);
    CHECK(p.parse(j) && j.get("deps")->get("geo") && j.get("deps")->get("mathx"));
    fs::set_current_path(cwd);
    fs::remove_directories(dir);
}

TEST("包：std 也是带 package.jsonc 的包；别的包用它时算 external，根包就是 std 时不算、不重复读") {
    std::string sd = std_dir();
    CHECK(!sd.empty() && fs::is_regular_file(path_join(sd, "package.jsonc")));
    if (sd.empty()) return;
    Frontend app; // 散文件：隐式包 + std
    app.load_packages(path_join(path::parent_path(sd).str(), "tests/cases/run/attrs.bsl"));
    CHECK_EQ(app.diags.errors(), 0u);
    CHECK(app.std_package == 1 && app.packages.size() == 2u);
    CHECK(app.packages[1].name == "std.core" && app.packages[1].external && app.packages[1].config != 0);
    Frontend self; // 在 std 里：根包就是 std
    self.load_packages(path_join(sd, "mem/index.bsl"));
    CHECK_EQ(self.diags.errors(), 0u);
    CHECK(self.std_package == 0 && self.packages.size() == 1u && !self.packages[0].external);
}

TEST("外部包的 dir：同一个压缩包里的两个包各是各的、只下载一份；dir 不许往外走") {
    llvm::SmallString<256> tmp;
    CHECK(!fs::createUniqueDirectory("basalt-pkgs-dir", tmp));
    std::string dir = file_key(tmp), store = path_join(dir, "store");
    std::string src = path_join(dir, "src", "mono-1.0");
    for (const char *n : {"alpha", "beta"}) {
        std::string pd = path_join(src, "packages", n);
        write_file(path_join(pd, "package.jsonc"), std::string("{ \"name\": \"") + n + "\" }\n");
        write_file(path_join(pd, "index.bsl"), "pub fn value() u32 {\n    return 1;\n}\n");
    }
    std::string archive = path_join(dir, "mono.tar.gz"), err;
    CHECK(run_tool({tool("tar"), "-czf", archive, "-C", path_join(dir, "src"), "mono-1.0"}, "tar", err));
    std::string url = archive;
    std::replace(url.begin(), url.end(), '\\', '/');
    url = url[0] == '/' ? "file://" + url : "file:///" + url;
    std::string hash;
    CHECK(fetch_package(store, url, "", hash, err));
    std::string app = path_join(dir, "app");
    write_file(path_join(app, "package.jsonc"), "{ \"name\": \"app\", \"deps\": {\n"
                                                "  \"alpha\": { \"url\": \"" + url + "\", \"hash\": \"" + hash + "\", \"dir\": \"packages/alpha\" },\n"
                                                "  \"beta\": { \"url\": \"" + url + "\", \"hash\": \"" + hash + "\", \"dir\": \"packages/beta\" } } }\n");
    write_file(path_join(app, "main.bsl"), "pub fn main() void {}\n");
    Frontend fe;
    fe.store = store;
    fe.load_packages(path_join(app, "main.bsl"));
    CHECK_EQ(fe.diags.errors(), 0u);
    unsigned found = 0;
    for (const Package &p : fe.packages)
        if (p.name == "alpha" || p.name == "beta") {
            found++;
            CHECK(p.external && StringRef(p.source).ends_with("#packages/" + p.name));
            CHECK(StringRef(display_path(p.dir)).starts_with(display_path(hash_dir(store, hash))));
        }
    CHECK_EQ(found, 2u);
    write_file(path_join(app, "package.jsonc"), "{ \"name\": \"app\", \"deps\": { \"alpha\": { \"url\": \"" + url + "\", \"hash\": \"" + hash +
                                                "\", \"dir\": \"../x\" } } }\n");
    Frontend bad;
    bad.store = store;
    bad.load_packages(path_join(app, "main.bsl"));
    CHECK(bad.diags.errors() > 0);
    fs::remove_directories(dir);
}

TEST("包的 C 配置：lib_dirs 相对包的目录（链接时 -L）") {
    llvm::SmallString<128> dir;
    CHECK(!fs::createUniqueDirectory("basalt-libdirs", dir));
    std::string root(dir);
    auto write = [](const std::string &p, StringRef text) {
        std::error_code ec;
        llvm::raw_fd_ostream os(p, ec);
        os << text;
        return !ec;
    };
    CHECK(write(path_join(root, "package.jsonc"), "{ \"name\": \"app\", \"c\": { \"libs\": [\"foo\"], \"lib_dirs\": [\"lib\"] } }\n"));
    CHECK(write(path_join(root, "main.bsl"), "pub fn main() void {}\n"));
    Frontend fe;
    fe.load_packages(path_join(root, "main.bsl"));
    CHECK_EQ(fe.diags.errors(), 0u);
    CHECK(!fe.packages.empty() && fe.packages[0].c.libs.size() == 1u && fe.packages[0].c.lib_dirs.size() == 1u);
    if (!fe.packages.empty() && fe.packages[0].c.lib_dirs.size() == 1u)
        CHECK(StringRef(fe.packages[0].c.lib_dirs[0]).ends_with("lib") && path::is_absolute(fe.packages[0].c.lib_dirs[0]));
    fs::remove_directories(root);
}

TEST("包：名字要能当代码里的名字") {
    CHECK(good_name("game"));
    CHECK(good_name("my_game2"));
    CHECK(!good_name("2d"));
    CHECK(!good_name("my-game"));
    CHECK(good_package_name("std.core") && good_package_name("game") && !good_package_name("std.") && !good_package_name("a..b"));
    CHECK_EQ(name_part("my-game"), std::string("my_game"));
    CHECK_EQ(name_part("2d"), std::string("_2d"));
}

} // namespace bs
