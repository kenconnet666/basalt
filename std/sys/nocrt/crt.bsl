//! 不链 C 运行时（toolchain.md 第 3 节的 ④）时进程要的启动和 C 库的那几样，按系统各一份（crt.windows.bsl……）。
//! 这个文件夹只由编译器在这样的构建里读进来（load.Program.nocrt），不跟着 std.sys 的文件夹走：别的程序里不能有这些导出
//! （mainCRTStartup、__cpu_model 会顶掉 C 运行时的）。这一份是还没做的系统：没有导出，nocrt 也不会选到它们。
