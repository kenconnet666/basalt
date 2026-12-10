// 包里的 C++ 源文件：只经 C 接口和 basalt 互通（extern "C"）；异常不出 C++ 这边
#include "cpkg.h"

#include <stdexcept>
#include <string>
#include <vector>

extern "C" int cxx_words(int n) {
    std::vector<std::string> words;
    for (int i = 0; i < n; i++) words.push_back(std::to_string(i * 11));
    std::string all;
    for (const std::string &w : words) all += w;
    try {
        if (n < 0) throw std::invalid_argument("negative");
    } catch (const std::exception &) {
        return -1;
    }
    return (int)all.size() * 1000 + cpkg_sum3(n, n, n); // 反过来调 basalt export 的函数
}
