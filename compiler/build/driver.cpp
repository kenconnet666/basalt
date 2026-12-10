#include "build/driver.h"

#include "sema/check.h"

#include <llvm/IR/LLVMContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/raw_ostream.h>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

std::string display_path(StringRef p) {
    llvm::SmallString<256> s(p);
    path::native(s, path::Style::posix);
    std::string out(s);
    if (StringRef(out).starts_with("./")) out.erase(0, 2);
    return out;
}

// 文件名去掉 .bsl 是符号名的前缀（不是名字的字符换成 _）
static std::string module_name(StringRef file) {
    std::string stem = std::string(path::stem(file));
    for (char &c : stem)
        if (!isalnum((unsigned char)c) && c != '_') c = '_';
    if (stem.empty() || isdigit((unsigned char)stem[0])) stem = "_" + stem;
    return stem;
}

namespace {

// 一次编译的状态：源文件、诊断、语法树、类型、HIR
struct Frontend {
    Sources sources;
    Diags diags{sources};
    AstArena arena;
    TypeTable types;
    const SourceFile *file = nullptr;
    std::unique_ptr<hir::Program> program;

    bool load(const std::string &input, llvm::raw_ostream &diag) {
        std::string err;
        file = sources.load(input, &err);
        if (!file) {
            diag << "error: can't read " << input << ": " << err << "\n";
            return false;
        }
        // 显示的路径统一成 /（文件已经读进来了，路径只用来显示）
        const_cast<SourceFile *>(file)->path = display_path(input);
        return true;
    }

    bool check_all(llvm::raw_ostream &diag) {
        Module m = parse(*file, lex(*file, diags), arena, diags);
        program = check(m, module_name(file->path), types, diags);
        diags.render(diag);
        return diags.errors() == 0;
    }
};

bool emit(const Toolchain &tc, const BuildOptions &o, Frontend &fe, llvm::LLVMContext &ctx, std::unique_ptr<llvm::Module> &module,
          std::unique_ptr<llvm::TargetMachine> &tm, llvm::raw_ostream &diag) {
    (void)tc;
    std::string err;
    tm = make_target_machine(o.release, &err);
    if (!tm) {
        diag << "error: no target machine: " << err << "\n";
        return false;
    }
    CodegenOptions co;
    co.release = o.release;
    module = emit_module(*fe.program, fe.sources, ctx, *tm, co);
    if (!verify_module(*module, &err)) {
        diag << "internal error: the generated IR is invalid (a compiler bug):\n" << err << "\n";
        return false;
    }
    optimize_module(*module, *tm, o.release);
    return true;
}

} // namespace

bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag) {
    Frontend fe;
    if (!fe.load(o.input, diag) || !fe.check_all(diag)) return false;
    if (!fe.program->main) {
        diag << "error: " << fe.file->path << " has no 'pub fn main() void'\n";
        return false;
    }
    llvm::LLVMContext ctx;
    std::unique_ptr<llvm::Module> module;
    std::unique_ptr<llvm::TargetMachine> tm;
    if (!emit(tc, o, fe, ctx, module, tm, diag)) return false;
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(*module, *tm, obj)) {
        diag << "internal error: emitting the object file failed\n";
        return false;
    }
    std::string stem = module_name(fe.file->path);
    std::string kind = o.release ? "release" : "debug";
    llvm::SmallString<256> obj_path(o.out_dir);
    path::append(obj_path, "obj", kind, stem + ".o");
    fs::create_directories(path::parent_path(obj_path));
    {
        std::error_code ec;
        llvm::raw_fd_ostream os(obj_path, ec, fs::OF_None);
        if (ec) {
            diag << "error: can't write " << obj_path << ": " << ec.message() << "\n";
            return false;
        }
        os.write(obj.data(), obj.size());
    }
    std::vector<std::string> objs = {std::string(obj_path)};
    std::string err;
    llvm::SmallString<256> cache(o.out_dir);
    path::append(cache, "cache");
    if (!runtime_objects(tc, o.release, std::string(cache), objs, &err)) {
        diag << "error: " << err << "\n";
        return false;
    }
    if (o.exe.empty()) {
        llvm::SmallString<256> e(o.out_dir);
        path::append(e, "bin", kind, stem + exe_suffix());
        exe = std::string(e);
    } else {
        exe = o.exe;
    }
    std::string link_output;
    if (!link_exe(tc, objs, exe, &link_output)) {
        diag << "error: linking failed:\n" << link_output;
        return false;
    }
    return true;
}

int dump(const Toolchain &tc, StringRef what, const BuildOptions &o) {
    Frontend fe;
    if (!fe.load(o.input, llvm::errs())) return 1;
    if (what == "tokens") {
        std::vector<Token> toks = lex(*fe.file, fe.diags);
        for (const Token &t : toks) {
            llvm::outs() << fe.file->line_of(t.begin) << ":" << fe.file->col_of(t.begin) << " " << tok_id(t.kind);
            if (t.end > t.begin) llvm::outs() << " " << StringRef(fe.file->text).slice(t.begin, t.end);
            llvm::outs() << "\n";
        }
        fe.diags.render(llvm::errs());
        return fe.diags.errors() ? 1 : 0;
    }
    if (what == "llvm") {
        if (!fe.check_all(llvm::errs())) return 1;
        llvm::LLVMContext ctx;
        std::unique_ptr<llvm::Module> module;
        std::unique_ptr<llvm::TargetMachine> tm;
        if (!emit(tc, o, fe, ctx, module, tm, llvm::errs())) return 1;
        module->print(llvm::outs(), nullptr);
        return 0;
    }
    llvm::errs() << "error: basalt dump takes 'tokens' or 'llvm'\n";
    return 2;
}

} // namespace bs
