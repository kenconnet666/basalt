// basalt 的运行时里还是 C 的部分（接口在 basalt_rt.h；别的都在 std 里，docs/toolchain.md 第 3 节的清单）：
// 只剩覆盖率数据的空定义（basalt 还写不出弱定义）。进程内的 clang 编好（按内容缓存）、和程序一起链。
#include "basalt_rt.h"

// 覆盖率的数据：profile 运行时（-fprofile-instr-generate）的强定义盖掉这个空的。它平时在 atexit 里写，panic 不跑 atexit，
// std.diag.runtime 的 bs_exit_now 自己写
[[gnu::weak]] int __llvm_profile_write_file(void) { return 0; }
