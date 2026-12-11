// LSP 的协议层：位置换算（LSP 按 UTF-16 数列）、URI 和路径、标准输入输出上的消息（Content-Length 头 + JSON 正文）
#include "daemon/daemon.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>

#include <cstdio>
#include <mutex>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

namespace bs::daemon {

static unsigned utf8_len(u8 b) { return b < 0x80 ? 1 : b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4; }

json::Value position(const SourceFile &f, u32 offset) {
    u32 line = f.line_of(offset) - 1, start = f.line_starts[line];
    int64_t col = 0;
    for (u32 i = start; i < offset && i < f.text.size(); i += utf8_len((u8)f.text[i])) col += utf8_len((u8)f.text[i]) == 4 ? 2 : 1;
    return json::Object{{"line", (int64_t)line}, {"character", col}};
}

json::Value range(const SourceFile &f, Span s) { return json::Object{{"start", position(f, s.begin)}, {"end", position(f, s.end)}}; }

u32 offset_of(const SourceFile &f, int64_t line, int64_t character) {
    if (line < 0) return 0;
    if ((size_t)line >= f.line_starts.size()) return (u32)f.text.size();
    u32 i = f.line_starts[(size_t)line];
    for (int64_t units = 0; i < f.text.size() && f.text[i] != '\n' && units < character;) {
        unsigned n = utf8_len((u8)f.text[i]);
        units += n == 4 ? 2 : 1;
        i += n;
    }
    return std::min<u32>(i, (u32)f.text.size());
}

static int hex(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; }

std::string uri_to_path(StringRef uri) {
    if (!uri.consume_front("file://")) return uri.str();
    std::string p;
    for (size_t i = 0; i < uri.size(); i++) {
        if (uri[i] == '%' && i + 2 < uri.size() && hex(uri[i + 1]) >= 0 && hex(uri[i + 2]) >= 0) {
            p += (char)(hex(uri[i + 1]) * 16 + hex(uri[i + 2]));
            i += 2;
        } else {
            p += uri[i];
        }
    }
#ifdef _WIN32
    if (p.size() >= 3 && p[0] == '/' && p[2] == ':') p.erase(0, 1); // file:///C:/x → C:/x
#endif
    return p;
}

std::string path_to_uri(StringRef path) {
    llvm::SmallString<256> abs(path);
    llvm::sys::fs::make_absolute(abs);
    llvm::sys::path::remove_dots(abs, true);
    std::string p(abs);
    std::replace(p.begin(), p.end(), '\\', '/');
    std::string uri = p.starts_with("/") ? "file://" : "file:///";
    for (unsigned char c : p) {
        if (llvm::isAlnum(c) || StringRef("/-._~:").contains((char)c)) uri += (char)c;
        else uri += llvm::formatv("%{0:X-2}", (unsigned)c).str();
    }
    return uri;
}

std::optional<json::Value> read_message() {
    static bool binary = [] {
#ifdef _WIN32
        _setmode(_fileno(stdin), _O_BINARY);
        _setmode(_fileno(stdout), _O_BINARY);
#endif
        return true;
    }();
    (void)binary;
    size_t length = 0;
    bool have = false;
    for (;;) { // 头：一行一个，空行结束
        std::string line;
        int c;
        while ((c = std::getchar()) != EOF && c != '\n') line += (char)c;
        if (c == EOF) return std::nullopt;
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) {
            if (have) break;
            continue;
        }
        StringRef l(line);
        if (l.consume_front_insensitive("Content-Length:")) have = !l.trim().getAsInteger(10, length);
    }
    std::string body(length, '\0');
    if (length && std::fread(body.data(), 1, length, stdin) != length) return std::nullopt;
    llvm::Expected<json::Value> v = json::parse(body);
    if (!v) {
        llvm::consumeError(v.takeError());
        return json::Value(nullptr); // 坏的消息：交给分派忽略
    }
    return std::move(*v);
}

void write_message(const json::Value &msg) {
    static std::mutex mu;
    std::string body;
    llvm::raw_string_ostream os(body);
    os << msg;
    std::lock_guard<std::mutex> lock(mu);
    std::fprintf(stdout, "Content-Length: %zu\r\n\r\n", body.size());
    std::fwrite(body.data(), 1, body.size(), stdout);
    std::fflush(stdout);
}

// ---------------------------------------------------------------- 测试

TEST("LSP：位置按 UTF-16 数列、来回换得回来；URI 和路径") {
    Sources s;
    const SourceFile &f = s.add("t.bsl", "ab\n中文x\n😀y\n");
    auto pos = [&](u32 off) {
        json::Value v = position(f, off);
        const json::Object *o = v.getAsObject();
        return std::to_string(*o->getInteger("line")) + ":" + std::to_string(*o->getInteger("character"));
    };
    CHECK_EQ(pos(1), std::string("0:1"));
    CHECK_EQ(pos(9), std::string("1:2"));  // 中文：两个 UTF-16 单元
    CHECK_EQ(pos(15), std::string("2:2")); // 😀：代理对，两个单元
    CHECK_EQ(offset_of(f, 1, 2), 9u);
    CHECK_EQ(offset_of(f, 2, 2), 15u);
    CHECK_EQ(offset_of(f, 9, 0), (u32)f.text.size());
#ifdef _WIN32
    CHECK_EQ(uri_to_path("file:///c%3A/code/a%20b.bsl"), std::string("c:/code/a b.bsl"));
    CHECK(StringRef(path_to_uri("C:/code/a b.bsl")).starts_with("file:///C:/code/a%20b.bsl"));
#else
    CHECK_EQ(uri_to_path("file:///home/u/a%20b.bsl"), std::string("/home/u/a b.bsl"));
    CHECK_EQ(path_to_uri("/home/u/a b.bsl"), std::string("file:///home/u/a%20b.bsl"));
#endif
}

} // namespace bs::daemon
