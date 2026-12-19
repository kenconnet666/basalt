//! 不链 C 运行时（toolchain.md 第 3 节的 ④）时进程要的启动和 C 库的那几样，按系统各一份（start.windows.bsl……）。
//! 这个包只由编译器在这样的构建里读进来（load.Program.nocrt；wasi/stubs.bsl 例外：wasm32-wasi 上补 wasi-libc 没有的那几个，放在子目录里、不算这个包的模块（宿主上测这个包时不编它））：别的程序里不能有这些导出（mainCRTStartup、__cpu_model 会顶掉
//! C 运行时的）。这一份是还没做的系统：没有导出，nocrt 也不会选到它们。
