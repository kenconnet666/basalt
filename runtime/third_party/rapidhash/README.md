# rapidhash（第三方，原样）

`[]const u8` 的 `#hash`（运行时的 `bs_hash_bytes`）、std 的 `HashMap` / `hash.rapidhash` 用它（docs/std.md 第 1、5 节）。

- 来源：https://github.com/Nicoshev/rapidhash ，提交 `1ae7842f59f25929a338e5a76e3fa350673e48e1`（2026-08-19），rapidhash V3；MIT 许可证，见 `LICENSE`。
- 只拷了 `rapidhash.h`（单头文件，`static inline`），没改；`runtime/basalt_rt.c` include 它。