#include "test.h"

#include <llvm/Support/raw_ostream.h>

#include <algorithm>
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
    for (Case *c : cases) {
        if (!filter.empty() && !llvm::StringRef(c->name).contains(filter)) continue;
        ran++;
        c->failures = 0;
        c->fn(*c);
        if (c->failures) {
            failed++;
            llvm::errs() << "FAIL " << c->name << "\n";
        }
    }
    llvm::errs() << "test-self: " << ran - failed << " passed, " << failed << " failed\n";
    return failed;
}

} // namespace bs::test
