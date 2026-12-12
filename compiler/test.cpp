#include "test.h"

#include <llvm/Support/Format.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <vector>

namespace bs::test {

static Case *&head() {
    static Case *h = nullptr;
    return h;
}

Register::Register(Case &c) {
    c.next = head();
    head() = &c;
}

void fail(Case &c, const char *expr, const char *file, int line) {
    c.failures++;
    llvm::errs() << "  CHECK failed: " << expr << "  (" << file << ":" << line << ")\n";
}

void fail_eq(Case &c, const char *expr, const std::string &l, const std::string &r, const char *file, int line) {
    c.failures++;
    llvm::errs() << "  CHECK_EQ failed: " << expr << "  (" << file << ":" << line << ")\n    left:  " << l << "\n    right: " << r << "\n";
}

int run_all(llvm::StringRef filter) {
    // 登记是倒着链的：收起来按文件和行排一下，输出稳定
    std::vector<Case *> cases;
    for (Case *c = head(); c; c = c->next) cases.push_back(c);
    std::sort(cases.begin(), cases.end(), [](Case *a, Case *b) {
        int f = strcmp(a->file, b->file);
        return f != 0 ? f < 0 : a->line < b->line;
    });
    int failed = 0, ran = 0;
    std::vector<std::pair<double, const char *>> took; // 每个测试用了多久：全跑时打最慢的几个（CI 里看哪个慢）
    for (Case *c : cases) {
        if (!filter.empty() && !llvm::StringRef(c->name).contains(filter)) continue;
        ran++;
        c->failures = 0;
        auto t0 = std::chrono::steady_clock::now();
        c->fn(*c);
        took.push_back({std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count(), c->name});
        if (c->failures) {
            failed++;
            llvm::errs() << "FAIL " << c->name << "\n";
        }
    }
    if (filter.empty()) {
        std::sort(took.begin(), took.end(), [](auto &a, auto &b) { return a.first > b.first; });
        for (size_t k = 0; k < 5 && k < took.size() && took[k].first >= 1; k++)
            llvm::errs() << llvm::format("slow %5.1f s  ", took[k].first) << took[k].second << "\n";
    }
    llvm::errs() << "test-self: " << ran - failed << " passed, " << failed << " failed\n";
    return failed;
}

} // namespace bs::test
