// 源文件、位置、诊断。诊断是数据：命令行、用例、以后的 LSP 共用一份（docs/build.md 第 4.5 节）。
// 编号按层分：L 词法、P 语法、S 语义（S1xx 是警告），和存档 basalt-c 的一样；文字用英文。
#pragma once

#include <llvm/ADT/STLFunctionalExtras.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/ADT/Twine.h>
#include <llvm/Support/raw_ostream.h>

#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace bs {

using u8 = uint8_t;
using u16 = uint16_t;
using u32 = uint32_t;
using u64 = uint64_t;
using i32 = int32_t;
using i64 = int64_t;
using llvm::StringRef;

// 一段源码：字节偏移 [begin, end)；file 是 Sources 里的编号（0 = 没有位置）
struct Span {
    u32 file = 0;
    u32 begin = 0;
    u32 end = 0;
    Span to(Span other) const { return {file, begin, other.end > end ? other.end : end}; }
};

struct SourceFile {
    u32 id = 0;
    std::string path; // 显示用（命令行上怎么写就怎么显示）
    std::string text;
    std::vector<u32> line_starts;

    u32 line_of(u32 offset) const; // 从 1 数
    u32 col_of(u32 offset) const;  // 从 1 数，按码点（中文一个字一列）
    StringRef line_text(u32 line) const; // 不含换行
};

class Sources {
public:
    const SourceFile &add(std::string path, std::string text);
    const SourceFile *load(const std::string &path, std::string *error); // 读不到返回 nullptr
    const SourceFile &get(u32 id) const { return *files_[id - 1]; }
    u32 count() const { return (u32)files_.size(); } // 编号是 1..count
    // 编辑器里没存盘的内容（LSP）：canonical_path → 文字；load 先查它
    void set_overlay(const std::map<std::string, std::string> *o) { overlay_ = o; }

private:
    std::vector<std::unique_ptr<SourceFile>> files_;
    const std::map<std::string, std::string> *overlay_ = nullptr;
};

// 判断两个路径是不是同一个文件用的键：绝对路径、去掉 . 和 ..、本机的分隔符（Windows 上小写）；不碰磁盘
std::string canonical_path(StringRef p);

// hint：弱警告（LSP 的 Hint、JetBrains 的 weak warning；命令行默认不显示，--hints 才显示；不算警告的个数，--deny-warnings 不管它）
enum class Severity : u8 { error, warning, note, hint };

// 机器能直接用的改法（basalt fix、LSP 的快速修复）：几处“把这段换成这些字”一起改才对；只给改了不会变意思的
struct Fix {
    std::string title; // "remove the unused import"
    std::vector<std::pair<Span, std::string>> edits;
};

struct Diag {
    Severity severity = Severity::error;
    std::string code; // "S002"
    Span span;
    std::string message;
    std::vector<Diag> notes;
    std::vector<Fix> fixes;
};

class Diags {
public:
    explicit Diags(const Sources &sources) : sources_(sources) {}
    Diag &error(StringRef code, Span span, const llvm::Twine &message);
    Diag &warning(StringRef code, Span span, const llvm::Twine &message);
    Diag &hint(StringRef code, Span span, const llvm::Twine &message);
    // 给刚报的那条加一条 note
    void note(Span span, const llvm::Twine &message);
    // 给第 first 条起报的每一条加一条 note（泛型实例里的报错：在哪里实例化的）
    void note_since(size_t first, Span span, const llvm::Twine &message);
    // 第 first 条起、位置在 within 里的：改报在 at，说明前面加上 prefix（贴进来的 inline fn 里才出的错报在调用处）
    void retarget(size_t first, Span within, Span at, const std::string &prefix);
    size_t count() const { return list_.size(); }
    // 去掉第 n 条起报的（试一种写法行不行时用，比如重载的实参能不能落到参数上）
    void truncate(size_t n);
    // 第 first 条起报的里一模一样的（级别、编号、位置、说明）只留第一条（inline for 每遍都查一次体，同一个错只报一次）
    void dedupe(size_t first);
    // 第 first 条起报的、位置在 within 里的去掉（#compile_error 报了以后这个函数里连带的错）
    void drop_since(size_t first, Span within);
    // 按包的设置调报过的：留着、变成错误、去掉（计数跟着改）
    enum Action { Keep, ToError, Drop };
    void adjust(llvm::function_ref<Action(const Diag &)> f);
    unsigned errors() const { return errors_; }
    unsigned warnings() const { return warnings_; }
    const std::vector<Diag> &all() const { return list_; }
    const Sources &sources() const { return sources_; }
    // file:line:col: error[S002]: message，下面一行源码和指着位置的 ^；note 缩进跟在后面
    void render(llvm::raw_ostream &os) const;
    void render_one(llvm::raw_ostream &os, const Diag &d, bool is_note = false) const;

private:
    const Sources &sources_;
    std::vector<Diag> list_;
    unsigned errors_ = 0, warnings_ = 0;
};

// 诊断写成什么样（--format=json，build.md 第 4.5 节）：text 给人看；json 一条一行（给 CI 和别的工具读）。
// 整个进程一个设置：main 读命令行时定；LSP / MCP 不碰（它们自己转成协议里的样子）
enum class DiagFormat : u8 { text, json };
void set_diag_format(DiagFormat f);
DiagFormat diag_format();
// 命令行显示弱警告（--hints）
void set_show_hints(bool on);
bool show_hints();

// 不带位置的诊断（读不到文件、链接失败……）：report(os) << "can't read " << f;
// 这一句结束时按 diag_format 写出（text 是 "error: …"，json 是一行 {"severity":…,"message":…}），json 的输出里就不混进别的行
class Report {
public:
    Report(llvm::raw_ostream &os, Severity s) : os_(os), severity_(s), buf_(text_) {}
    Report(const Report &) = delete;
    Report &operator=(const Report &) = delete;
    ~Report();
    template <class T> Report &operator<<(const T &v) {
        buf_ << v;
        return *this;
    }

private:
    llvm::raw_ostream &os_;
    Severity severity_;
    std::string text_;
    llvm::raw_string_ostream buf_;
};
inline Report report(llvm::raw_ostream &os, Severity s = Severity::error) { return Report(os, s); }

} // namespace bs
