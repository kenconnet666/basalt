// 覆盖率（--coverage，第八批；llvm.md 第 5 节、syntax.md 第 18 节）：
// - 生成：自举的编译器（selfhost/codegen/coverage.bsl）在一段段代码前插 llvm.instrprof.increment、记下每个计数管的区域；
//   这里把它们写成 LLVM 的覆盖映射：每个函数一条 __llvm_covfun、每个模块一条 __llvm_covmap（文件表）。格式见
//   https://llvm.org/docs/CoverageMappingFormat.html，做法照 rustc 的 coverageinfo/mapgen（非 clang 的前端自己写映射）。
//   计数的降级（InstrProfilingLoweringPass，ext.cpp）和写 .profraw（compiler-rt 的 profile 运行时）同 clang 的 -fprofile-instr-generate
// - 报告：跑完在进程里合并 .profraw（同 llvm-profdata merge）、读回可执行文件里的映射（同 llvm-cov），按行算：
//   打印每个文件跑到的行数和没跑到的行，写 lcov 给编辑器、LSP 标没跑到的行
#include "native.h"

#include <llvm/IR/Constants.h>
#include <llvm/IR/GlobalVariable.h>
#include <llvm/ProfileData/Coverage/CoverageMapping.h>
#include <llvm/ProfileData/Coverage/CoverageMappingWriter.h>
#include <llvm/ProfileData/InstrProf.h>
#include <llvm/ProfileData/InstrProfReader.h>
#include <llvm/ProfileData/InstrProfWriter.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/Threading.h>
#include <llvm/Support/Format.h>
#include <llvm/Support/FormatVariadic.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/Transforms/Utils/ModuleUtils.h>

#include <algorithm>
#include <atomic>
#include <map>

namespace bs {

namespace cov = llvm::coverage;

namespace {

// 整行是 //* 或者 *//（块注释的开头、结尾；同词法的认法）
enum class BlockMark { none, open, close };
BlockMark block_mark(llvm::StringRef text, u32 line_begin) {
    size_t eol = text.find('\n', line_begin);
    llvm::StringRef t = text.slice(line_begin, eol == llvm::StringRef::npos ? text.size() : eol).trim(" \t\r");
    return t == "//*" ? BlockMark::open : t == "*//" ? BlockMark::close : BlockMark::none;
}

// 先写进同目录的临时文件再改名：别的进程读到的要么是旧的要么是完整的新的；改名失败（Windows 上目标正被别人打开）时
// 目标里已经是同样的内容也算成了
bool write_file_atomic(const std::string &p, llvm::ArrayRef<char> data) {
    static std::atomic<unsigned> serial{0};
    llvm::sys::fs::create_directories(llvm::sys::path::parent_path(p));
    std::string tmp = p + ".tmp" + std::to_string(llvm::sys::Process::getProcessId()) + "." + std::to_string(llvm::get_threadid()) + "." +
                      std::to_string(serial.fetch_add(1));
    std::error_code ec;
    {
        llvm::raw_fd_ostream os(tmp, ec, llvm::sys::fs::OF_None);
        if (ec) return false;
        os.write(data.data(), data.size());
    }
    if (!llvm::sys::fs::rename(tmp, p)) return true;
    llvm::sys::fs::remove(tmp);
    auto now = llvm::MemoryBuffer::getFile(p);
    return now && (*now)->getBuffer() == llvm::StringRef(data.data(), data.size());
}

} // namespace

std::string coverage_path(llvm::StringRef p) {
    llvm::SmallString<256> abs(p);
    llvm::sys::fs::make_absolute(abs);
    llvm::sys::path::remove_dots(abs, true);
    std::string s(abs);
    std::replace(s.begin(), s.end(), '\\', '/');
    return s;
}

void emit_coverage_map(llvm::Module &m, const std::vector<CoverageFunction> &fns, llvm::function_ref<std::string(u32)> path_of) {
    if (fns.empty()) return; // 没有函数时不写文件表（llvm-cov 读到只有文件表的模块会报错，rustc 踩过：#133606）
    llvm::LLVMContext &ctx = m.getContext();
    llvm::Triple tt(m.getTargetTriple());
    // 文件表：第一项是编译目录（相对路径按它算；我们写的都是绝对路径），后面是用到的源文件
    std::vector<std::string> names;
    llvm::SmallString<256> cwd;
    llvm::sys::fs::current_path(cwd);
    names.push_back(coverage_path(cwd));
    std::map<u32, unsigned> ids;
    auto add_file = [&](u32 file) {
        if (ids.emplace(file, (unsigned)names.size()).second) names.push_back(coverage_path(path_of(file)));
    };
    for (const CoverageFunction &f : fns) {
        add_file(f.file);
        for (const CoverageRegion &r : f.regions) add_file(r.file);
    }
    std::string table;
    {
        llvm::raw_string_ostream os(table);
        cov::CoverageFilenamesSectionWriter(names).write(os, /*Compress=*/false);
    }
    u64 table_hash = llvm::IndexedInstrProf::ComputeHash(table);
    llvm::Type *i32 = llvm::Type::getInt32Ty(ctx), *i64 = llvm::Type::getInt64Ty(ctx);
    std::string fun_section = llvm::getInstrProfSectionName(llvm::IPSK_covfun, tt.getObjectFormat());
    std::vector<llvm::GlobalValue *> used;
    for (const CoverageFunction &f : fns) {
        // 函数自己的文件表（虚的文件编号 → 模块文件表的下标）：0 是函数写在的文件，后面是贴进来的代码所在的文件
        std::vector<unsigned> files = {ids[f.file]};
        std::map<u32, unsigned> local = {{f.file, 0}};
        std::vector<cov::CounterMappingRegion> regions;
        for (const CoverageRegion &r : f.regions) {
            auto [it, fresh] = local.emplace(r.file, (unsigned)files.size());
            if (fresh) files.push_back(ids[r.file]);
            if (r.is_branch()) // 条件的真、假各一个计数（同 clang 的 -fcoverage-mapping 的分支区域）
                regions.push_back(cov::CounterMappingRegion::makeBranchRegion(cov::Counter::getCounter(r.counter), cov::Counter::getCounter(r.false_counter), it->second,
                                                                              r.line1, r.col1, r.line2, r.col2));
            else
                regions.push_back(cov::CounterMappingRegion::makeRegion(cov::Counter::getCounter(r.counter), it->second, r.line1, r.col1, r.line2, r.col2));
        }
        std::string mapping;
        {
            llvm::raw_string_ostream os(mapping);
            cov::CoverageMappingWriter(files, {}, regions).write(os);
        }
        // 一条记录：函数名的哈希、映射的长度、函数的哈希（和计数里的一样）、文件表的哈希、映射（紧排，长度是 32 位）
        u64 name_hash = llvm::IndexedInstrProf::ComputeHash(f.name);
        llvm::Constant *rec = llvm::ConstantStruct::getAnon(
            ctx,
            {llvm::ConstantInt::get(i64, name_hash), llvm::ConstantInt::get(i32, mapping.size()), llvm::ConstantInt::get(i64, f.hash),
             llvm::ConstantInt::get(i64, table_hash), llvm::ConstantDataArray::getString(ctx, mapping, false)},
            /*Packed=*/true);
        std::string var = llvm::formatv("__covrec_{0:X-}u", name_hash);
        auto *gv = new llvm::GlobalVariable(m, rec->getType(), true, llvm::GlobalValue::LinkOnceODRLinkage, rec, var);
        gv->setVisibility(llvm::GlobalValue::HiddenVisibility);
        gv->setSection(fun_section);
        gv->setAlignment(llvm::Align(8));
        if (tt.supportsCOMDAT()) gv->setComdat(m.getOrInsertComdat(var));
        used.push_back(gv);
    }
    // 模块的文件表：四个 32 位（两个不用了、写 0）、文件表
    llvm::Constant *header = llvm::ConstantStruct::getAnon(ctx, {llvm::ConstantInt::get(i32, 0), llvm::ConstantInt::get(i32, table.size()),
                                                                 llvm::ConstantInt::get(i32, 0), llvm::ConstantInt::get(i32, cov::CovMapVersion::CurrentVersion)});
    llvm::Constant *map = llvm::ConstantStruct::getAnon(ctx, {header, llvm::ConstantDataArray::getString(ctx, table, false)});
    auto *gv = new llvm::GlobalVariable(m, map->getType(), true, llvm::GlobalValue::PrivateLinkage, map, llvm::getCoverageMappingVarName());
    gv->setSection(llvm::getInstrProfSectionName(llvm::IPSK_covmap, tt.getObjectFormat()));
    gv->setAlignment(llvm::Align(8));
    used.push_back(gv);
    llvm::appendToUsed(m, used); // 没人引用：不标的话优化器、链接器会删掉
}

namespace {

// 一行里有没有代码：行注释、只有括号和分隔符（`}`、`});`）的不算；字符串、字符、\\ 的多行字符串里的 // 不是注释
bool line_has_code(llvm::StringRef line) {
    for (size_t i = 0; i < line.size(); i++) {
        char c = line[i], n = i + 1 < line.size() ? line[i + 1] : 0;
        if (c == '/' && n == '/') return false;
        if (c == '\\' && n == '\\') return true;
        if (c == '"' || c == '\'') return true;
        if (!llvm::StringRef("{}()[];, \t\r").contains(c)) return true;
    }
    return false;
}

// 每一行算不算代码（它们落在哪个区域里只是碰巧）：空行、只有注释、只有括号的不算；//* … *// 的块整个不算（能嵌套）
std::vector<bool> code_lines(llvm::StringRef text) {
    std::vector<bool> out;
    unsigned depth = 0;
    for (u32 ls = 0;;) {
        size_t eol = text.find('\n', ls);
        u32 le = eol == llvm::StringRef::npos ? (u32)text.size() : (u32)eol;
        BlockMark m = block_mark(text, ls);
        if (m == BlockMark::open) depth++;
        else if (m == BlockMark::close && depth) depth--;
        out.push_back(!depth && m == BlockMark::none && line_has_code(text.slice(ls, le)));
        if (eol == llvm::StringRef::npos) break;
        ls = le + 1;
    }
    return out;
}

// 报告里的路径：在当前目录底下的写相对的
std::string shown(llvm::StringRef abs) {
    llvm::SmallString<256> cwd;
    llvm::sys::fs::current_path(cwd);
    std::string base = coverage_path(cwd) + "/";
    return abs.starts_with(base) ? abs.substr(base.size()).str() : abs.str();
}

// 没跑到的行写成区间：9, 17-18
std::string ranges(const std::vector<unsigned> &lines) {
    std::string s;
    for (size_t i = 0; i < lines.size();) {
        size_t j = i;
        while (j + 1 < lines.size() && lines[j + 1] == lines[j] + 1) j++;
        if (!s.empty()) s += ", ";
        s += std::to_string(lines[i]);
        if (j > i) s += "-" + std::to_string(lines[j]);
        i = j + 1;
    }
    return s;
}

} // namespace

bool merge_profiles(const std::vector<std::string> &inputs, const std::string &out, std::string *err, std::string *warning) {
    llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs = llvm::vfs::getRealFileSystem();
    llvm::InstrProfWriter writer(/*Sparse=*/true);
    for (const std::string &in : inputs) {
        auto reader = llvm::InstrProfReader::create(in, *vfs);
        if (!reader) {
            *err = "can't read the counts in " + in + " (did the program exit normally?): " + llvm::toString(reader.takeError());
            return false;
        }
        if (llvm::Error e = writer.mergeProfileKind((*reader)->getProfileKind())) {
            *err = in + ": " + llvm::toString(std::move(e));
            return false;
        }
        for (llvm::NamedInstrProfRecord &r : **reader)
            writer.addRecord(std::move(r), 1, [&](llvm::Error e) { // 计数溢出这类：照 llvm-profdata 只警告
                std::string w = llvm::toString(std::move(e));
                if (warning) *warning = std::move(w);
            });
        if ((*reader)->hasError()) {
            *err = "bad counts in " + in + ": " + llvm::toString((*reader)->getError());
            return false;
        }
    }
    std::error_code ec;
    llvm::raw_fd_ostream os(out, ec);
    if (ec) {
        *err = "can't write " + out + ": " + ec.message();
        return false;
    }
    if (llvm::Error e = writer.write(os)) {
        *err = llvm::toString(std::move(e));
        return false;
    }
    return true;
}

bool coverage_report(const std::string &exe, const std::string &profraw, const std::vector<std::string> &files, llvm::raw_ostream &out,
                     std::string *err) {
    llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs = llvm::vfs::getRealFileSystem();
    // 合并：.profraw → 索引过的 .profdata（也留着给 llvm-cov 用）
    llvm::SmallString<256> profdata(profraw);
    llvm::sys::path::replace_extension(profdata, ".profdata");
    std::string warning;
    if (!merge_profiles({profraw}, profdata.str().str(), err, &warning)) return false;
    auto mapping = cov::CoverageMapping::load({exe}, profdata.str(), *vfs);
    if (!mapping) {
        *err = "can't read the coverage mapping in " + exe + ": " + llvm::toString(mapping.takeError());
        return false;
    }
    // 按行：有区域落在这行的才算（isMapped）；跑过的次数是这行上各区域的最大值（同 llvm-cov）
    llvm::SmallString<256> lcov_path(profraw);
    llvm::sys::path::replace_extension(lcov_path, ".lcov");
    std::string lcov;
    unsigned all = 0, all_hit = 0, all_br = 0, all_br_hit = 0;
    for (const std::string &file : files) {
        cov::CoverageData data = (*mapping)->getCoverageForFile(file);
        auto buf = llvm::MemoryBuffer::getFile(file);
        if (!buf) continue;
        std::vector<bool> code = code_lines((*buf)->getBuffer());
        unsigned total = 0, hit = 0;
        std::vector<unsigned> missed;
        lcov += "TN:\nSF:" + file + "\n";
        if (data.begin() != data.end()) // getLineCoverageStats 要至少一段（空的取 begin() 就崩）：没有映射的文件算 0 行
        for (const cov::LineCoverageStats &s : cov::getLineCoverageStats(data)) {
            unsigned line = s.getLine();
            if (!s.isMapped() || line == 0 || line > code.size() || !code[line - 1]) continue;
            total++;
            if (s.getExecutionCount()) hit++;
            else missed.push_back(line);
            lcov += "DA:" + std::to_string(line) + "," + std::to_string(s.getExecutionCount()) + "\n";
        }
        lcov += "LF:" + std::to_string(total) + "\nLH:" + std::to_string(hit) + "\n";
        // 按分支：每个条件（if、while、and / or 的左边）真、假各算一支；编译期就定了的条件（两边都折掉的）不算
        unsigned br_total = 0, br_hit = 0, block = 0;
        std::vector<unsigned> br_missed;
        for (const cov::CountedRegion &b : data.getBranches()) {
            if (b.TrueFolded && b.FalseFolded) continue;
            bool reached = b.ExecutionCount + b.FalseExecutionCount > 0;
            u64 counts[2] = {b.ExecutionCount, b.FalseExecutionCount};
            for (unsigned k = 0; k < 2; k++) {
                br_total++;
                if (counts[k]) br_hit++;
                lcov += "BRDA:" + std::to_string(b.LineStart) + "," + std::to_string(block) + "," + std::to_string(k) + "," + (reached ? std::to_string(counts[k]) : "-") + "\n";
            }
            block++;
            if (!counts[0] || !counts[1]) br_missed.push_back(b.LineStart);
        }
        lcov += "BRF:" + std::to_string(br_total) + "\nBRH:" + std::to_string(br_hit) + "\nend_of_record\n";
        all += total, all_hit += hit, all_br += br_total, all_br_hit += br_hit;
        out << "coverage: " << shown(file) << ": " << hit << " of " << total << " lines"
            << llvm::format(" (%.1f%%)", total ? 100.0 * hit / total : 100.0);
        if (!missed.empty()) out << "; not run: " << ranges(missed);
        if (br_total) {
            std::sort(br_missed.begin(), br_missed.end());
            br_missed.erase(std::unique(br_missed.begin(), br_missed.end()), br_missed.end());
            out << "; branches " << br_hit << " of " << br_total;
            if (!br_missed.empty()) out << ", one side never taken: " << ranges(br_missed);
        }
        out << "\n";
    }
    if (files.size() > 1) {
        out << "coverage: total " << all_hit << " of " << all << " lines" << llvm::format(" (%.1f%%)", all ? 100.0 * all_hit / all : 100.0);
        if (all_br) out << "; branches " << all_br_hit << " of " << all_br;
        out << "\n";
    }
    if (!write_file_atomic(std::string(lcov_path), llvm::ArrayRef<char>(lcov.data(), lcov.size()))) {
        *err = "can't write " + std::string(lcov_path);
        return false;
    }
    out << "coverage: lcov: " << coverage_path(lcov_path) << "\n"; // 编辑器插件从这行找 lcov
    if (!warning.empty()) out << "coverage: note: " << warning << "\n";
    return true;
}

} // namespace bs
