// LSP 的服务端：编辑器打开的文档（全量同步）、后台分析的线程、按方法分派请求和通知。
// 改了的文档放进待分析的集合，后台线程一个个拿出来分析（同一个文档连着改几次只分析最后的样子），分析完发诊断；
// 存盘的（和刚打开的）文档在没有待分析的时候再按 release 档优化一遍收优化备注（慢，排在分析后面），和诊断合在一起发；
// 请求查这个文档最近一次分析的结果（还没分析过的当场分析）。发消息经 send（标准输入输出上线程安全）。
#include "daemon/daemon.h"
#include "test.h"

#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>

#include <condition_variable>
#include <mutex>
#include <set>
#include <thread>

namespace bs::daemon {

namespace {

struct Doc {
    std::string uri, path, text;
    int64_t version = 0;
};

const json::Object *obj(const json::Value *v) { return v ? v->getAsObject() : nullptr; }

} // namespace

struct LspServer::Impl {
    const Toolchain *tc;
    Send send;
    bool threaded;
    std::mutex mu;
    std::map<std::string, Doc> docs;                          // canonical_path → 文档
    std::map<std::string, std::shared_ptr<Analysis>> results; // canonical_path（入口）→ 最近一次分析
    std::set<std::string> published;                          // 发过非空诊断的文件（canonical_path）
    std::set<std::string> dirty;                              // 待分析的文档
    std::set<std::string> remarks_dirty;                      // 待收优化备注的文档（存盘、打开时）
    // 每个文件最近的诊断和优化备注（合在一起发）、拼 URI 用的路径；入口 → 它的备注落在哪些文件
    std::map<std::string, json::Array> diag_items, remark_items;
    std::map<std::string, std::string> file_paths;
    std::map<std::string, std::set<std::string>> remark_files;
    std::condition_variable cv;
    bool stop = false;
    std::thread worker;

    Impl(const Toolchain *t, Send s, bool th) : tc(t), send(std::move(s)), threaded(th) {
        if (threaded) worker = std::thread([this] { work(); });
    }
    ~Impl() {
        {
            std::lock_guard<std::mutex> lock(mu);
            stop = true;
        }
        cv.notify_all();
        if (worker.joinable()) worker.join();
    }

    std::map<std::string, std::string> overlay() const { // 调用方拿着锁
        std::map<std::string, std::string> o;
        for (const auto &[key, d] : docs) o[key] = d.text;
        return o;
    }

    // 分析一个打开的文档、存结果、发诊断
    std::shared_ptr<Analysis> run(const std::string &key) {
        std::string path;
        std::map<std::string, std::string> ov;
        {
            std::lock_guard<std::mutex> lock(mu);
            auto it = docs.find(key);
            if (it == docs.end()) return nullptr;
            path = it->second.path;
            ov = overlay();
        }
        std::shared_ptr<Analysis> a = analyze(tc, path, ov);
        std::lock_guard<std::mutex> lock(mu);
        if (!docs.count(key)) return a; // 分析的时候关掉了
        results[key] = a;
        for (auto &[file, fd] : diagnostics(*a)) {
            diag_items[file] = std::move(fd.items);
            file_paths[file] = fd.path;
            publish(file);
        }
        return a;
    }

    // 发一个文件的诊断（加上它的优化备注）；调用方拿着锁
    void publish(const std::string &file) {
        json::Array all = diag_items[file];
        for (const json::Value &r : remark_items[file]) all.push_back(r);
        if (all.empty() && !published.count(file)) return;
        auto d = docs.find(file);
        std::string uri = d != docs.end() ? d->second.uri : path_to_uri(file_paths[file]);
        bool empty = all.empty();
        send(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/publishDiagnostics"}, {"params", json::Object{{"uri", uri}, {"diagnostics", std::move(all)}}}});
        if (empty) published.erase(file);
        else published.insert(file);
    }

    // 一个打开的文档当入口收优化备注（读磁盘上的文件），换掉它上次的、重发涉及的文件
    void run_remarks(const std::string &key) {
        std::string path;
        {
            std::lock_guard<std::mutex> lock(mu);
            auto it = docs.find(key);
            if (it == docs.end() || !tc) return;
            path = it->second.path;
        }
        std::map<std::string, FileDiagnostics> found = remark_diagnostics(*tc, path);
        std::lock_guard<std::mutex> lock(mu);
        if (!docs.count(key)) return;
        std::set<std::string> touched = remark_files[key];
        for (const std::string &f : touched) remark_items[f] = json::Array{};
        remark_files[key].clear();
        for (auto &[file, fd] : found) {
            remark_items[file] = std::move(fd.items);
            file_paths.emplace(file, fd.path);
            remark_files[key].insert(file);
            touched.insert(file);
        }
        for (const std::string &f : touched) publish(f);
    }

    void work() {
        for (;;) {
            std::string key;
            bool remarks = false;
            {
                std::unique_lock<std::mutex> lock(mu);
                cv.wait(lock, [&] { return stop || !dirty.empty() || !remarks_dirty.empty(); });
                if (stop) return;
                std::set<std::string> &queue = !dirty.empty() ? dirty : remarks_dirty; // 分析先，备注排后面
                remarks = &queue == &remarks_dirty;
                key = *queue.begin();
                queue.erase(queue.begin());
            }
            if (remarks) run_remarks(key);
            else run(key);
        }
    }

    // with_remarks：存盘、打开时也重新收优化备注（打字时不收：要按 release 档优化整个程序）
    void changed(const std::string &key, bool with_remarks = false) {
        if (!threaded) {
            run(key);
            if (with_remarks) run_remarks(key);
            return;
        }
        {
            std::lock_guard<std::mutex> lock(mu);
            dirty.insert(key);
            if (with_remarks) remarks_dirty.insert(key);
        }
        cv.notify_all();
    }

    // 请求落在哪个文档、它最近一次的分析和其中这个文件（还没分析过的当场分析）
    struct Target {
        std::shared_ptr<Analysis> a;
        const SourceFile *f = nullptr;
        std::string text; // 文档现在的文字（格式化用）
    };
    Target target(const json::Object &params) {
        Target t;
        const json::Object *td = params.getObject("textDocument");
        std::optional<StringRef> uri = td ? td->getString("uri") : std::nullopt;
        if (!uri) return t;
        std::string key = canonical_path(uri_to_path(*uri)), path;
        {
            std::lock_guard<std::mutex> lock(mu);
            auto d = docs.find(key);
            if (d == docs.end()) return t;
            t.text = d->second.text;
            path = d->second.path;
            if (auto r = results.find(key); r != results.end()) t.a = r->second;
            else dirty.erase(key); // 当场分析：后台线程不用再分析一遍
        }
        if (!t.a) t.a = run(key);
        if (t.a) t.f = t.a->file(path);
        return t;
    }

    static u32 offset(const SourceFile &f, const json::Object &params) {
        const json::Object *p = params.getObject("position");
        return p ? offset_of(f, p->getInteger("line").value_or(0), p->getInteger("character").value_or(0)) : 0;
    }

    json::Value capabilities() const {
        return json::Object{{"capabilities", json::Object{{"textDocumentSync", json::Object{{"openClose", true}, {"change", 1}, {"save", true}}},
                                                          {"hoverProvider", true},
                                                          {"definitionProvider", true},
                                                          {"referencesProvider", true},
                                                          {"documentSymbolProvider", true},
                                                          {"documentFormattingProvider", true},
                                                          {"completionProvider", json::Object{{"triggerCharacters", json::Array{".", "@", "#"}}}},
                                                          {"renameProvider", json::Object{{"prepareProvider", true}}},
                                                          {"codeActionProvider", json::Object{{"codeActionKinds", json::Array{"quickfix", "refactor.extract", "refactor.rewrite"}}}},
                                                          {"inlayHintProvider", true},
                                                          {"signatureHelpProvider", json::Object{{"triggerCharacters", json::Array{"(", ","}}, {"retriggerCharacters", json::Array{","}}}},
                                                          {"semanticTokensProvider", json::Object{{"legend", semantic_legend()}, {"full", true}}}}},
                            {"serverInfo", json::Object{{"name", "basalt"}}}};
    }

    // 请求的结果；不认的方法是 nullopt（回 MethodNotFound）；请求没做成的原因写进 failure（回 RequestFailed）
    std::optional<json::Value> request(StringRef method, const json::Object &params, std::string &failure) {
        if (method == "initialize") return capabilities();
        if (method == "shutdown") return json::Value(nullptr);
        if (method == "textDocument/completion") { // 按文档现在的文字当场查（不等后台的分析）
            const json::Object *td = params.getObject("textDocument");
            std::optional<StringRef> uri = td ? td->getString("uri") : std::nullopt;
            if (!uri) return json::Value(nullptr);
            std::string key = canonical_path(uri_to_path(*uri)), path, text;
            std::map<std::string, std::string> ov;
            {
                std::lock_guard<std::mutex> lock(mu);
                auto d = docs.find(key);
                if (d == docs.end()) return json::Value(nullptr);
                path = d->second.path, text = d->second.text, ov = overlay();
            }
            Sources s;
            const SourceFile &f = s.add(path, text);
            return completion(tc, f, offset(f, params), ov);
        }
        if (method == "textDocument/prepareRename" || method == "textDocument/rename" || method == "textDocument/semanticTokens/full" ||
            method == "textDocument/codeAction" || method == "textDocument/inlayHint") {
            Target t = target(params);
            if (!t.f) return json::Value(nullptr);
            if (method == "textDocument/semanticTokens/full") return semantic_tokens(*t.a, *t.f);
            if (method == "textDocument/codeAction" || method == "textDocument/inlayHint") {
                const json::Object *r = params.getObject("range");
                auto at = [&](const char *k) {
                    const json::Object *p = r ? r->getObject(k) : nullptr;
                    return p ? offset_of(*t.f, p->getInteger("line").value_or(0), p->getInteger("character").value_or(0)) : 0;
                };
                if (method == "textDocument/inlayHint") return inlay_hints(*t.a, *t.f, at("start"), at("end"));
                return code_actions(*t.a, *t.f, at("start"), at("end"));
            }
            u32 off = offset(*t.f, params);
            json::Value r = method == "textDocument/rename" ? rename(*t.a, *t.f, off, params.getString("newName").value_or(""), &failure)
                                                            : prepare_rename(*t.a, *t.f, off, &failure);
            if (r.kind() != json::Value::Null) failure.clear();
            return r;
        }
        if (method == "textDocument/signatureHelp") { // 按文档现在的文字找调用、拿最近一次的分析找被调的函数
            Target t = target(params);
            if (!t.a || t.text.empty()) return json::Value(nullptr);
            Sources s;
            const SourceFile &cur = s.add(t.f ? t.f->path : "doc.bsl", t.text);
            return signature_help(*t.a, t.f, cur, offset(cur, params));
        }
        if (method == "textDocument/formatting") {
            Target t = target(params);
            if (t.text.empty() && !t.f) return json::Value(nullptr);
            Sources s; // 按文档现在的文字格式化（不等分析）
            return formatting(s.add(t.f ? t.f->path : "doc.bsl", t.text));
        }
        if (method == "textDocument/hover" || method == "textDocument/definition" || method == "textDocument/references" ||
            method == "textDocument/documentSymbol") {
            Target t = target(params);
            if (!t.f) return method == "textDocument/documentSymbol" || method == "textDocument/references" ? json::Value(json::Array{}) : json::Value(nullptr);
            if (method == "textDocument/documentSymbol") return document_symbols(*t.a, *t.f);
            u32 off = offset(*t.f, params);
            if (method == "textDocument/hover") {
                std::optional<json::Value> h = hover(*t.a, *t.f, off);
                return h ? std::move(*h) : json::Value(nullptr);
            }
            if (method == "textDocument/definition") return definition(*t.a, *t.f, off);
            const json::Object *ctx = params.getObject("context");
            return references(*t.a, *t.f, off, ctx && ctx->getBoolean("includeDeclaration").value_or(false));
        }
        return std::nullopt;
    }

    void notification(StringRef method, const json::Object &params) {
        const json::Object *td = params.getObject("textDocument");
        std::optional<StringRef> uri = td ? td->getString("uri") : std::nullopt;
        if (!uri) return;
        std::string path = uri_to_path(*uri), key = canonical_path(path);
        if (method == "textDocument/didOpen" || method == "textDocument/didChange") {
            std::string text;
            if (method == "textDocument/didOpen") {
                text = td->getString("text").value_or("").str();
            } else { // 全量同步：最后一个改动就是整篇
                const json::Array *changes = params.getArray("contentChanges");
                if (!changes || changes->empty()) return;
                const json::Object *last = changes->back().getAsObject();
                if (!last || !last->getString("text")) return;
                text = last->getString("text")->str();
            }
            {
                std::lock_guard<std::mutex> lock(mu);
                Doc &d = docs[key];
                d.uri = uri->str(), d.path = path, d.text = std::move(text), d.version = td->getInteger("version").value_or(d.version);
            }
            changed(key, method == "textDocument/didOpen");
        } else if (method == "textDocument/didSave") {
            changed(key, true); // 别的文件可能跟着变了（没打开的从磁盘读）
        } else if (method == "textDocument/didClose") {
            std::lock_guard<std::mutex> lock(mu);
            docs.erase(key);
            results.erase(key);
            dirty.erase(key);
            remarks_dirty.erase(key);
            for (const std::string &f : remark_files[key]) remark_items.erase(f);
            remark_files.erase(key);
            diag_items.erase(key);
            remark_items.erase(key);
            if (published.erase(key))
                send(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/publishDiagnostics"},
                                  {"params", json::Object{{"uri", *uri}, {"diagnostics", json::Array{}}}}});
        }
    }
};

LspServer::LspServer(const Toolchain *tc, Send send, bool threaded) : impl_(std::make_unique<Impl>(tc, std::move(send), threaded)) {}
LspServer::~LspServer() = default;

void LspServer::handle(const json::Value &msg) {
    const json::Object *m = msg.getAsObject();
    if (!m) return;
    std::optional<StringRef> method = m->getString("method");
    const json::Value *id = m->get("id");
    static const json::Object empty;
    const json::Object *params = obj(m->get("params"));
    if (!params) params = &empty;
    if (!method) return; // 回复（我们不发请求）
    if (*method == "exit") {
        exited_ = true;
        return;
    }
    if (!id) {
        impl_->notification(*method, *params);
        return;
    }
    std::string failure;
    std::optional<json::Value> result = impl_->request(*method, *params, failure);
    if (!failure.empty()) impl_->send(json::Object{{"jsonrpc", "2.0"}, {"id", *id}, {"error", json::Object{{"code", -32803}, {"message", failure}}}});
    else if (result) impl_->send(json::Object{{"jsonrpc", "2.0"}, {"id", *id}, {"result", std::move(*result)}});
    else impl_->send(json::Object{{"jsonrpc", "2.0"}, {"id", *id}, {"error", json::Object{{"code", -32601}, {"message", "method not found: " + method->str()}}}});
}

int run_lsp(const Toolchain *tc) {
    llvm::CrashRecoveryContext::Enable(); // 分析时编译器崩了只算那次分析失败（analyze）
    LspServer server(tc, write_message, /*threaded=*/true);
    while (!server.exited()) {
        std::optional<json::Value> msg = read_message();
        if (!msg) return 1; // 编辑器没说 exit 就关了管道
        server.handle(*msg);
    }
    return 0;
}

// ---------------------------------------------------------------- 测试

TEST("LSP：打开文档发诊断；悬停看类型和文档、跳到声明、引用、大纲、格式化、签名提示") {
    llvm::SmallString<256> dir;
    CHECK(!llvm::sys::fs::createUniqueDirectory("basalt-lsp", dir));
    llvm::SmallString<256> file(dir);
    llvm::sys::path::append(file, "app.bsl");
    std::string uri = path_to_uri(file);
    {
        std::error_code ec;
        llvm::raw_fd_ostream os(file, ec); // 编辑器里打开的一般存过盘（下面 didOpen 给的是没存盘的新内容）
        os << "pub fn main() void {}\n";
    }
    std::vector<json::Value> sent;
    LspServer s(nullptr, [&](const json::Value &v) { sent.push_back(v); }, /*threaded=*/false);
    auto request = [&](int64_t id, StringRef method, json::Object params) -> json::Value {
        s.handle(json::Object{{"jsonrpc", "2.0"}, {"id", id}, {"method", method}, {"params", std::move(params)}});
        for (auto it = sent.rbegin(); it != sent.rend(); ++it)
            if (const json::Object *o = it->getAsObject(); o && o->getInteger("id") == id) return o->get("result") ? *o->get("result") : json::Value(nullptr);
        return nullptr;
    };
    auto at = [&](int64_t line, int64_t ch) {
        return json::Object{{"textDocument", json::Object{{"uri", uri}}}, {"position", json::Object{{"line", line}, {"character", ch}}}};
    };
    auto text = [](const json::Value &v) {
        std::string out;
        llvm::raw_string_ostream os(out);
        os << v;
        return out;
    };
    CHECK(text(request(1, "initialize", {})).find("hoverProvider") != std::string::npos);
    const char *src = "const Vec2 = struct { x: f32, y: f32 };\n"
                      "fn len2(v: Vec2) f32 { return v.x * v.x + v.y * v.y; }\n"
                      "pub fn main() void {\n"
                      "    const count: u32 = 5;\n"
                      "    const twice = count  * 2;\n"
                      "    _ = twice;\n"
                      "    _ = len2(Vec2{ .x = 1, .y = 2 });\n"
                      "    missing();\n"
                      "}\n";
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didOpen"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"languageId", "basalt"}, {"version", 1}, {"text", src}}}}}});
    std::string diags;
    for (const json::Value &v : sent)
        if (text(v).find("publishDiagnostics") != std::string::npos && text(v).find(uri) != std::string::npos) diags = text(v);
    CHECK(diags.find("unknown function 'missing'") != std::string::npos);
    CHECK(diags.find("\"line\":7") != std::string::npos);
    CHECK(text(request(2, "textDocument/hover", at(4, 19))).find("count: u32") != std::string::npos); // 第 5 行的 count
    CHECK(text(request(3, "textDocument/hover", at(1, 32))).find("field x: f32") != std::string::npos); // v.x 的 x
    CHECK(text(request(4, "textDocument/hover", at(6, 9))).find("fn len2") != std::string::npos);
    std::string def = text(request(5, "textDocument/definition", at(4, 19)));
    CHECK(def.find("\"line\":3") != std::string::npos);
    json::Object refs = at(3, 10);
    refs["context"] = json::Object{{"includeDeclaration", true}};
    std::string r = text(request(6, "textDocument/references", std::move(refs)));
    CHECK(r.find("\"line\":3") != std::string::npos && r.find("\"line\":4") != std::string::npos);
    std::string syms = text(request(7, "textDocument/documentSymbol", json::Object{{"textDocument", json::Object{{"uri", uri}}}}));
    CHECK(syms.find("\"Vec2\"") != std::string::npos && syms.find("\"main\"") != std::string::npos && syms.find("\"x\"") != std::string::npos);
    std::string fmt = text(request(8, "textDocument/formatting", json::Object{{"textDocument", json::Object{{"uri", uri}}}}));
    CHECK(fmt.find("count * 2") != std::string::npos); // 两个空格并成一个
    // 补全：单独的名字（局部先、模块的声明、关键字）、x. 后面是字段，类型的位置只给类型
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 2}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", std::string(src) + "fn more(v: Vec2) f32 {\n    const cou = v.\n    return co\n}\n"}}}}}}});
    std::string fields = text(request(10, "textDocument/completion", at(10, 18)));
    CHECK(fields.find("\"label\":\"x\"") != std::string::npos && fields.find("\"label\":\"y\"") != std::string::npos);
    CHECK(fields.find("\"label\":\"len2\"") == std::string::npos); // . 后面只给成员
    std::string names = text(request(11, "textDocument/completion", at(11, 13)));
    CHECK(names.find("\"label\":\"cou\"") != std::string::npos && names.find("\"label\":\"const\"") != std::string::npos &&
          names.find("\"label\":\"continue\"") != std::string::npos);
    CHECK(names.find("\"label\":\"return\"") == std::string::npos); // 按打了的 co 筛
    std::string all = text(request(12, "textDocument/completion", at(11, 11)));
    CHECK(all.find("\"label\":\"len2\"") != std::string::npos && all.find("\"label\":\"v\"") != std::string::npos);
    // # 后面是内建
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 3}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "pub fn main() void {\n    _ = #che\n}\n"}}}}}}});
    std::string builtins = text(request(19, "textDocument/completion", at(1, 12)));
    CHECK(builtins.find("\"label\":\"checked_add\"") != std::string::npos && builtins.find("\"label\":\"sqrt\"") == std::string::npos);
    // @allow(. 后面是警告的种类
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 3}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "@allow(.unused, .na)\nfn f() void {}\n"}}}}}}});
    std::string kinds = text(request(23, "textDocument/completion", at(0, 19)));
    CHECK(kinds.find("\"label\":\"naming\"") != std::string::npos && kinds.find("\"label\":\"unused\"") == std::string::npos);
    // 改名：局部变量改声明和用处；字段也能改；std 里的改不了
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 3}}}, {"contentChanges", json::Array{json::Object{{"text", src}}}}}}});
    json::Object rn = at(4, 19);
    rn["newName"] = "n";
    std::string edits = text(request(13, "textDocument/rename", std::move(rn)));
    CHECK(edits.find("\"line\":3") != std::string::npos && edits.find("\"line\":4") != std::string::npos && edits.find("\"newText\":\"n\"") != std::string::npos);
    CHECK(text(request(14, "textDocument/prepareRename", at(1, 32))).find("\"placeholder\":\"x\"") != std::string::npos); // v.x 的字段也能改
    json::Object bad = at(4, 19);
    bad["newName"] = "const";
    request(15, "textDocument/rename", std::move(bad));
    CHECK(text(sent.back()).find("isn't a name") != std::string::npos);
    // 语义着色：count 的声明是 readonly 的 variable、len2 的调用是 function
    std::string sem = text(request(16, "textDocument/semanticTokens/full", json::Object{{"textDocument", json::Object{{"uri", uri}}}}));
    CHECK(sem.find("\"data\":[") != std::string::npos && sem.find("\"data\":[]") == std::string::npos);
    // 没用到的声明也着色；模块的 const 带 constant（编辑器给常量的颜色），const 的局部变量只是 readonly
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 4}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "import std.core.io;\nconst LIMIT: u32 = 1;\nconst Color = enum { red, green };\n"
                                                                                                         "pub fn main() void {\n    const n: u32 = 2;\n    var m: u32 = 3;\n"
                                                                                                         "    m += n;\n}\n"}}}}}}});
    std::map<std::pair<int64_t, int64_t>, std::pair<int64_t, int64_t>> toks; // (行, 列) → (种类, 修饰)
    std::string semtext = text(request(24, "textDocument/semanticTokens/full", json::Object{{"textDocument", json::Object{{"uri", uri}}}}));
    if (llvm::Expected<json::Value> v = json::parse(semtext)) {
        const json::Array *d = v->getAsObject() ? v->getAsObject()->getArray("data") : nullptr;
        int64_t line = 0, col = 0;
        for (size_t i = 0; d && i + 4 < d->size(); i += 5) {
            int64_t dl = *(*d)[i].getAsInteger(), dc = *(*d)[i + 1].getAsInteger();
            line += dl;
            col = dl ? dc : col + dc;
            toks[{line, col}] = {*(*d)[i + 3].getAsInteger(), *(*d)[i + 4].getAsInteger()};
        }
    } else {
        llvm::consumeError(v.takeError());
    }
    using TM = std::pair<int64_t, int64_t>;
    auto tok = [&](int64_t line, int64_t col) { return toks[std::make_pair(line, col)]; };
    CHECK(tok(0, 7) == TM(0, 0));  // import std.core.io 的 std、core、io：namespace，指到模块的引用（没用到的 import 也着）
    CHECK(tok(0, 11) == TM(0, 0));
    CHECK(tok(0, 16) == TM(0, 0));
    CHECK(tok(1, 6) == TM(6, 7));  // LIMIT：variable，declaration | readonly | constant，没用到
    CHECK(tok(2, 21) == TM(8, 1)); // red：enumMember 的声明，没用到
    CHECK(tok(4, 10) == TM(6, 3)); // n：variable，declaration | readonly
    CHECK(tok(5, 8) == TM(6, 1));  // m：variable 的声明
    // 快速修复：没用的局部变量改成 _名字
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 4}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "pub fn main() void {\n    const unused: u32 = 1;\n}\n"}}}}}}});
    json::Object ca{{"textDocument", json::Object{{"uri", uri}}},
                    {"range", json::Object{{"start", json::Object{{"line", 1}, {"character", 10}}}, {"end", json::Object{{"line", 1}, {"character", 10}}}}}};
    std::string actions = text(request(17, "textDocument/codeAction", std::move(ca)));
    CHECK(actions.find("rename it to '_unused'") != std::string::npos && actions.find("\"newText\":\"_\"") != std::string::npos);
    CHECK(actions.find("Allow this warning here: @allow(.unused)") != std::string::npos && actions.find("\"newText\":\"    @allow(.unused)\\n\"") != std::string::npos);
    // 行内提示：没写类型的 const 推出来的类型
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 5}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "pub fn main() void {\n    const n = 1 as u16;\n    _ = n;\n}\n"}}}}}}});
    json::Object ih{{"textDocument", json::Object{{"uri", uri}}},
                    {"range", json::Object{{"start", json::Object{{"line", 0}, {"character", 0}}}, {"end", json::Object{{"line", 4}, {"character", 0}}}}}};
    std::string hints = text(request(18, "textDocument/inlayHint", std::move(ih)));
    CHECK(hints.find("\": u16\"") != std::string::npos && hints.find("\"character\":11") != std::string::npos);
    // 文档注释：悬停显示签名和文档、参数显示它的 @param；签名提示给当前参数和它的说明
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "textDocument/didChange"},
                          {"params", json::Object{{"textDocument", json::Object{{"uri", uri}, {"version", 6}}},
                                                  {"contentChanges", json::Array{json::Object{{"text", "// 面积。\n"
                                                                                                       "// @param w 宽\n"
                                                                                                       "// @param h 高\n"
                                                                                                       "// @return w 乘 h\n"
                                                                                                       "fn area(w: u32, h: u32) u32 { return w * h; }\n"
                                                                                                       "pub fn main() void {\n"
                                                                                                       "    _ = area(2, 3);\n"
                                                                                                       "    const h: u32 = 4;\n"
                                                                                                       "    _ = area(1, h);\n"
                                                                                                       "}\n"}}}}}}});
    std::string doc_hover = text(request(19, "textDocument/hover", at(6, 9)));
    CHECK(doc_hover.find("fn area(w: u32, h: u32) u32") != std::string::npos && doc_hover.find("**Returns** w 乘 h") != std::string::npos);
    CHECK(text(request(20, "textDocument/hover", at(4, 41))).find("高") != std::string::npos); // 体里的 h
    std::string sig = text(request(21, "textDocument/signatureHelp", at(6, 16)));
    CHECK(sig.find("\"activeParameter\":1") != std::string::npos && sig.find("\"label\":[16,22]") != std::string::npos && sig.find("宽") != std::string::npos);
    // 参数名的行内提示：area(2, 3) 标 w: 和 h:，area(1, h) 的 h 就是同名的变量，不标
    json::Object ph{{"textDocument", json::Object{{"uri", uri}}},
                    {"range", json::Object{{"start", json::Object{{"line", 0}, {"character", 0}}}, {"end", json::Object{{"line", 10}, {"character", 0}}}}}};
    std::string phints = text(request(22, "textDocument/inlayHint", std::move(ph)));
    auto count = [&](StringRef s) { size_t n = 0; for (size_t at = phints.find(s.str()); at != std::string::npos; at = phints.find(s.str(), at + 1)) n++; return n; };
    CHECK(count("\"w:\"") == 2 && count("\"h:\"") == 1 && phints.find("\"kind\":2") != std::string::npos);
    CHECK(text(request(9, "shutdown", {})) == "null");
    s.handle(json::Object{{"jsonrpc", "2.0"}, {"method", "exit"}});
    CHECK(s.exited());
    llvm::sys::fs::remove_directories(dir);
}

} // namespace bs::daemon
