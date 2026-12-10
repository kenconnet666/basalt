// 编译器自己的单元测试：写在被测文件的末尾（docs/compiler.md 第 4 节），`basalt test-self [名字里的一段]` 跑。
// 测试代码很小，直接编进编译器（自己定的：不单开测试构建，少一套配置）。
//   TEST("词法：数字") { CHECK(x == 1); }
#pragma once

#include <llvm/ADT/StringRef.h>
#include <llvm/Support/raw_ostream.h>

#include <string>

namespace bs::test {

struct Case {
    const char *name;
    void (*fn)(Case &);
    const char *file;
    int line;
    int failures = 0;
    Case *next = nullptr;
};

struct Register {
    Register(Case &c);
};

void fail(Case &c, const char *expr, const char *file, int line);
void fail_eq(Case &c, const char *expr, const std::string &l, const std::string &r, const char *file, int line);
template <class T> std::string show(const T &v) {
    std::string s;
    llvm::raw_string_ostream os(s);
    os << v;
    return s;
}
int run_all(llvm::StringRef filter); // 返回失败的个数

} // namespace bs::test

#define BS_TEST_CAT2(a, b) a##b
#define BS_TEST_CAT(a, b) BS_TEST_CAT2(a, b)
#define TEST(name)                                                                                                   \
    static void BS_TEST_CAT(test_fn_, __LINE__)(::bs::test::Case & t_);                                               \
    static ::bs::test::Case BS_TEST_CAT(test_case_, __LINE__){name, BS_TEST_CAT(test_fn_, __LINE__), __FILE__, __LINE__}; \
    static ::bs::test::Register BS_TEST_CAT(test_reg_, __LINE__){BS_TEST_CAT(test_case_, __LINE__)};                    \
    static void BS_TEST_CAT(test_fn_, __LINE__)([[maybe_unused]] ::bs::test::Case & t_)
// 两边不等时把两边的值都打出来（能写进 raw_ostream 的）
#define CHECK_EQ(a, b)                                                                                               \
    do {                                                                                                             \
        auto &&bs_l_ = (a);                                                                                          \
        auto &&bs_r_ = (b);                                                                                          \
        if (!(bs_l_ == bs_r_)) ::bs::test::fail_eq(t_, #a " == " #b, ::bs::test::show(bs_l_), ::bs::test::show(bs_r_), __FILE__, __LINE__); \
    } while (0)
#define CHECK(expr)                                                                                                  \
    do {                                                                                                             \
        if (!(expr)) ::bs::test::fail(t_, #expr, __FILE__, __LINE__);                                                \
    } while (0)
