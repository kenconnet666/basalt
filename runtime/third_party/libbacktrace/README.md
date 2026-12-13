# libbacktrace（第三方，原样）

panic 时的栈回溯在 Linux、macOS 上读 DWARF 用它（`runtime/basalt_rt.c`；Windows 用系统的 DbgHelp 读 PDB）。

- 来源：https://github.com/ianlancetaylor/libbacktrace ，提交 `0b9b49cf4a2c9229fc052d6716e1528b2f23e91a`（2026-09-03）；BSD 许可证，见 `LICENSE`。
- 拷了 Linux / ELF 要的文件（`ALLOC_FILE = mmap`、`VIEW_FILE = mmapio`、`FORMAT_FILE = elf`、`BACKTRACE_FILE = backtrace simple`，和公共的那几个）。
  2026-12-13 加了 macOS 的 `macho.c`（同一个提交，`FORMAT_FILE = macho`），`config.h` 末尾 `__APPLE__` 时改几个宏（没有 dl_iterate_phdr，用 dyld 数镜像）。
- 改了一处（`dwarf.c`，标了 `basalt：`）：DWARF 5 的目录表里相对的目录接上第 0 项（编译目录）——clang 把编译目录下面的文件记成相对的目录，原来打出来是相对路径。
- `config.h`、`backtrace-supported.h` 是在 Debian 13（x86_64、clang 23）上跑 `./configure` 生成的；`config.h` 里关掉了 `HAVE_ZLIB` / `HAVE_ZSTD`
  （`elf.c` 自己会解压压缩的调试段，不链系统的 zlib / zstd：只装我们的工具链就能编）。
- 按 docs/build.md 第 5.1 节以后要接进我们的分配器（现在用它自己的 mmap）。
- 构建：Linux 上和运行时一起编（`compiler/driver/toolchain_linux.c` 列出这些文件），`-O2`，按内容缓存。
