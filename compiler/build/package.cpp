// 包（build.md 第 2 节）：package.jsonc 的 JSONC 解析、找文件所在的包、读包的描述（name、prefix）。
// 依赖（"deps" 的本地目录、下载的包）、"overrides"、"warnings" 接着在这里做。
#include "build/driver.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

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

// 读 dir/package.jsonc：name（要能当名字）、prefix（可选，默认 name）；报错指到 package.jsonc 的行列（B001）
void read_config(Package &pkg, const std::string &config, Sources &sources, Diags &diags) {
    auto buf = llvm::MemoryBuffer::getFile(config);
    if (!buf) {
        diags.error("B001", Span{}, "can't read " + display_path(config) + ": " + buf.getError().message());
        return;
    }
    const SourceFile &f = sources.add(display_path(config), (*buf)->getBuffer().str());
    pkg.config = f.id;
    auto span = [&](const Json &j) { return Span{f.id, j.offset, j.offset + j.length()}; };
    Json root;
    JsonParser p(f.text);
    if (!p.parse(root)) {
        diags.error("B001", Span{f.id, p.err_at, p.err_at + 1}, "package.jsonc: " + p.err);
        return;
    }
    if (!root.is_object()) {
        diags.error("B001", span(root), "package.jsonc holds an object: { \"name\": \"…\" }");
        return;
    }
    const Json *name = root.get("name"), *prefix = root.get("prefix");
    if (!name || !name->is_string() || !good_name(name->str))
        diags.error("B001", span(name ? *name : root), "\"name\" must be a name usable in code (letters, digits and _, not starting with a digit)");
    else
        pkg.name = pkg.prefix = name->str;
    if (prefix && (!prefix->is_string() || !good_name(prefix->str)))
        diags.error("B001", span(*prefix), "\"prefix\" must be a name usable in code (letters, digits and _, not starting with a digit)");
    else if (prefix)
        pkg.prefix = prefix->str;
}

} // namespace

Package find_package(StringRef file, Sources &sources, Diags &diags) {
    Package pkg;
    llvm::SmallString<256> dir(path::parent_path(file_key(file)));
    for (;;) {
        llvm::SmallString<256> config(dir);
        path::append(config, "package.jsonc");
        if (fs::is_regular_file(config)) {
            pkg.dir = std::string(dir);
            pkg.name = pkg.prefix = name_part(path::filename(dir)); // package.jsonc 读坏时用目录名，免得后面连着报
            read_config(pkg, std::string(config), sources, diags);
            return pkg;
        }
        std::string up = path::parent_path(dir).str(); // 先拷出来：它指着 dir 自己的内存
        if (up.empty() || up == dir) break;
        dir = up;
    }
    pkg.implicit = true;
    pkg.dir = std::string(path::parent_path(file_key(file)));
    pkg.name = pkg.prefix = name_part(path::stem(file));
    return pkg;
}

// ---------------------------------------------------------------- 测试

static std::string jsonc_error(StringRef text) {
    Json j;
    JsonParser p(text);
    return p.parse(j) ? std::string() : p.err;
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

TEST("包：名字要能当代码里的名字") {
    CHECK(good_name("game"));
    CHECK(good_name("my_game2"));
    CHECK(!good_name("2d"));
    CHECK(!good_name("my-game"));
    CHECK_EQ(name_part("my-game"), std::string("my_game"));
    CHECK_EQ(name_part("2d"), std::string("_2d"));
}

} // namespace bs
