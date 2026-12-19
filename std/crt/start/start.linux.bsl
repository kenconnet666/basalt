//! Linux 上不链 C 库（toolchain.md 第 3 节的 ④）：进程入口 _start、exit、abort。std 用到的 C 库函数在 linux/
//! （basalt 写的一个小 C 库：系统调用、文件、内存、线程……）。程序静态链接（-static -nostdlib -no-pie），没有动态加载器。
//! 和 Windows 共用的（atexit、strlen）在 libc.bsl，__cpu_model 在 cpu_model.bsl。x86_64、aarch64（和架构有关的在 linux/arch.<架构>.bsl）。

import ..libc.common as libc; // 单独读进来的运行时模块：名字要显式导入
import ..cpu.cpu_model;
import ..linux.sys;
import ..linux.thread;
import ..linux.stdio;
import ..linux.time;
import ..linux.process;

extern fn main(argc: i32, argv: ?[*]?[*:0]u8) i32; // 编译器生成的 C 的 main（调 bs_rt_init、程序的 main）

// 进程入口 _start 按架构在 linux/arch.<架构>.bsl：清掉帧指针、把栈顶（argc、argv……）交给 bs_linux_start

@export("environ")
var environment: ?[*]?[*:0]u8 = null;

const at_phdr: usize = 3;
const at_phnum: usize = 5;
const at_sysinfo_ehdr: usize = 33; // vDSO 的 ELF 头

export fn bs_linux_start(sp: [*]usize) noreturn {
    const argc = sp[0];
    const argv: [*]?[*:0]u8 = #ptr_from_int([*]?[*:0]u8, #int_from_ptr(sp) + #size_of(usize));
    const envp = argv + (argc + 1);
    environment = envp;
    var n: usize = 0;
    while (envp[n] != null) n += 1;
    const aux: [*]usize = #ptr_from_int([*]usize, #int_from_ptr(envp + (n + 1)));
    process.auxv = #int_from_ptr(aux);
    var phdr: usize = 0;
    var phnum: usize = 0;
    var vdso: usize = 0;
    var i: usize = 0;
    while (aux[i] != 0) : (i += 2) {
        if (aux[i] == at_phdr) phdr = aux[i + 1];
        if (aux[i] == at_phnum) phnum = aux[i + 1];
        if (aux[i] == at_sysinfo_ehdr) vdso = aux[i + 1];
    }
    sys.tls_init(phdr, phnum);
    stdio.init();
    thread.init_main();
    time.init_vdso(vdso);
    cpu_model.detect_cpu();
    exit(main(argc as i32, argv));
}

// C 库的 exit：倒着跑 atexit 登记的，写出 stdout 攒着的，结束进程
export fn exit(code: i32) noreturn {
    libc.run_atexit();
    _ = stdio.flush_all();
    sys.exit_now(code);
}

export fn _exit(code: i32) noreturn {
    sys.exit_now(code);
}

// C 库的 abort：给自己发 SIGABRT（恢复默认的处理、放开它），还活着就按 134 退出
export fn abort() noreturn {
    _ = stdio.flush_all();
    thread.raise_default(6);
    sys.exit_now(134);
}
