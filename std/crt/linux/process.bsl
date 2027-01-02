//*
信号、子进程（posix_spawn 照 musl 的 posix_spawn.c：clone(CLONE_VM | CLONE_VFORK) 在单独的栈上做文件动作、execve，
出错的 errno 写回共用的内存）、fork / exec、ptrace、环境变量、随机数、本地时间（读 TZif）、dl_*（静态的程序只有自己）。
*//

import .sys.{Sys, call, call6, raw, raw6, int, s, p, map, unmap, set_errno, phdrs, phdr_count, load_bias};
import .arch.{clone, restorer_addr};
import .abi;
import .abi.{
    KernelAction, SigSet, kernel_action, action_flags, sigset_in, sigset_out, sigset_bytes, sigset_all, sigchld,
    sig_block, sig_setmask
};
import .mem.{malloc, free};

// ---------------------------------------------------------------- 信号
// std 给的 struct sigaction 按 glibc 的通用布局（不链 C 库时各架构都是它）：handler、128 字节的掩码、flags（4 + 4 空）、restorer；
// 内核的按架构（abi.KernelAction）。x86_64 上处理函数返回到 arch 的 restore_rt（调 rt_sigreturn），别的返回到内核给的蹦床（vDSO）

const LibcAction = struct { handler: usize, mask: abi.LibcSigset, flags: i32, restorer: usize }; // 64 位上 flags 后面自然补 4 字节
const sa_restorer: u32 = 0x04000000;

export fn sigaction(sig: i32, act: ?*const LibcAction, old: ?*LibcAction) i32 {
    var k = KernelAction{};
    var ko = KernelAction{};
    if (act) |a| {
        const restorer = restorer_addr();
        k = kernel_action(
            a.handler, #bit_cast(u32, a.flags) | (if (restorer != 0) sa_restorer else 0), restorer, sigset_in(&a.mask)
        );
    }
    const r = call6(
        .rt_sigaction, s(sig), if (act != null) #int_from_ptr(&k) else 0, if (old != null) #int_from_ptr(&ko) else 0,
        sigset_bytes, 0, 0
    );
    if (r < 0) return -1;
    if (old) |o| {
        o.* = .{
            .handler = ko.handler,
            .mask = undefined,
            .flags = #bit_cast(i32, action_flags(ko)),
            .restorer = ko.restorer
        };
        sigset_out(ko.mask, &o.mask);
    }
    return 0;
}

// stack_t 两边一样
export fn sigaltstack(next: ?*const anyopaque, previous: ?*anyopaque) i32 {
    return int(call(.sigaltstack, p(next), p(previous), 0));
}

export fn kill(pid: i32, sig: i32) i32 {
    return int(call(.kill, s(pid), s(sig), 0));
}

export fn raise(sig: i32) i32 {
    return int(call(.tgkill, s(raw(.getpid, 0, 0, 0)), s(raw(.gettid, 0, 0, 0)), s(sig)));
}

// ---------------------------------------------------------------- 环境变量

extern var environ: ?[*]?[*:0]u8;

fn env_matches(entry: [*:0]const u8, name: [*:0]const u8) bool {
    var i: usize = 0;
    while (name[i] != 0) : (i += 1) {
        if (entry[i] != name[i]) return false;
    }
    return entry[i] == '=';
}

pub export fn getenv(name: [*:0]const u8) ?[*:0]u8 {
    const env = environ ?? return null;
    var i: usize = 0;
    while (env[i]) |e| : (i += 1) {
        if (env_matches(e, name)) {
            var n: usize = 0;
            while (name[n] != 0) n += 1;
            return #ptr_from_int([*:0]u8, #int_from_ptr(e) + n + 1);
        }
    }
    return null;
}

// 改或加一个：“名字=值”放进新分配的串；加的时候换一个大一格的数组（入口时内核给的那份不能变长；旧的是自己分配的也不放：
// 别处可能还拿着 getenv 返回的指针，同 musl 留着）
export fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: i32) i32 {
    var n: usize = 0;
    while (name[n] != 0) : (n += 1) {
        if (name[n] == '=') {
            set_errno(22);
            return -1;
        }
    }
    if (n == 0) {
        set_errno(22);
        return -1;
    }
    var v: usize = 0;
    while (value[v] != 0) v += 1;
    const env = environ;
    var count: usize = 0;
    if (env) |e| {
        while (e[count]) |entry| : (count += 1) {
            if (env_matches(entry, name)) {
                if (overwrite == 0) return 0;
                e[count] = entry_of(name, n, value, v) ?? return -1;
                return 0;
            }
        }
    }
    const fresh_entry = entry_of(name, n, value, v) ?? return -1;
    const block = malloc((count + 2) * #size_of(usize)) ?? return -1;
    const fresh: [*]?[*:0]u8 = #ptr_from_int([*]?[*:0]u8, #int_from_ptr(block));
    if (env) |e| {
        for i in [0..count) { fresh[i] = e[i]; }
    }
    fresh[count] = fresh_entry;
    fresh[count + 1] = null;
    environ = fresh;
    return 0;
}

fn entry_of(name: [*:0]const u8, n: usize, value: [*:0]const u8, v: usize) ?[*:0]u8 {
    const out = malloc(n + v + 2) ?? return null;
    for i in [0..n) { out[i] = name[i]; }
    out[n] = '=';
    for i in [0..v) { out[n + 1 + i] = value[i]; }
    out[n + 1 + v] = 0;
    return #ptr_from_int([*:0]u8, #int_from_ptr(out));
}

// 从数组里拿掉（后面的往前挪）
export fn unsetenv(name: [*:0]const u8) i32 {
    const env = environ ?? return 0;
    var i: usize = 0;
    while (env[i]) |e| {
        if (env_matches(e, name)) {
            var j = i;
            while (env[j] != null) : (j += 1) env[j] = env[j + 1];
        } else {
            i += 1;
        }
    }
    return 0;
}

export fn getrandom(buf: [*]u8, len: usize, flags: u32) isize {
    return call(.getrandom, #int_from_ptr(buf), len, flags);
}

// 一次最多 256 字节（同 glibc）
export fn getentropy(buf: [*]u8, len: usize) i32 {
    if (len > 256) {
        set_errno(5); // EIO
        return -1;
    }
    var at: usize = 0;
    while (at < len) {
        const r = getrandom(buf + at, len - at, 0);
        if (r < 0) return -1;
        at += r as usize;
    }
    return 0;
}

export fn setpgid(pid: i32, pgid: i32) i32 {
    return int(call(.setpgid, s(pid), s(pgid), 0));
}

// 辅助向量（入口时内核给的，start.linux.bsl 记下）
pub var auxv: usize = 0;

export fn getauxval(kind: usize) usize {
    if (auxv == 0) return 0;
    const aux: [*]const usize = #ptr_from_int([*]const usize, auxv);
    var i: usize = 0;
    while (aux[i] != 0) : (i += 2) {
        if (aux[i] == kind) return aux[i + 1];
    }
    set_errno(2); // ENOENT
    return 0;
}

// ---------------------------------------------------------------- fork / exec / ptrace

export fn fork() i32 {
    return int(call6(.clone, sigchld, 0, 0, 0, 0, 0)); // 同 fork(2)
}

fn environ_addr() usize {
    return if (environ) |e| #int_from_ptr(e) else 0;
}

export fn execve(path: [*:0]const u8, argv: *const anyopaque, envp: ?*const anyopaque) i32 {
    return int(call(.execve, #int_from_ptr(path), #int_from_ptr(argv), p(envp)));
}

export fn execv(path: [*:0]const u8, argv: *const anyopaque) i32 {
    return int(call(.execve, #int_from_ptr(path), #int_from_ptr(argv), environ_addr()));
}

// ptrace(req, pid, addr, data)：PEEKTEXT / PEEKDATA / PEEKUSER 照 glibc 把读到的字作为返回值（内核写进 data 指着的地方）
export fn ptrace(req: i32, pid: i32, addr: usize, data: usize) i64 {
    if (req >= 1 and req <= 3) {
        var word: i64 = 0;
        if (call6(.ptrace, s(req), s(pid), addr, #int_from_ptr(&word), 0, 0) < 0) return -1;
        set_errno(0);
        return word;
    }
    return call6(.ptrace, s(req), s(pid), addr, data, 0, 0);
}

export fn personality(persona: usize) i32 { // unsigned long
    return int(call(.personality, persona, 0, 0));
}

export fn waitpid(pid: i32, status: ?*anyopaque, options: i32) i32 {
    return int(call6(.wait4, s(pid), p(status), s(options), 0, 0, 0));
}

export fn waitid(kind: i32, id: u32, info: ?*anyopaque, options: i32) i32 {
    return int(call6(.waitid, s(kind), id, p(info), s(options), 0, 0));
}

// ---------------------------------------------------------------- posix_spawn
// posix_spawnattr_t（std 给的缓冲区比这大：只用前几个字）：[0] 标志、[1] 进程组。posix_spawn_file_actions_t（[10]usize）：[0] 动作数组、[1] 个数、[2] 容量

const Action = struct { kind: u32, fd: i32, newfd: i32, flags: i32, mode: u32, path: ?[*:0]u8 };
const act_dup2: u32 = 1;
const act_open: u32 = 2;
const act_chdir: u32 = 3;
const setpgroup: u64 = 2; // POSIX_SPAWN_SETPGROUP
const setsid: u64 = 0x80; // POSIX_SPAWN_SETSID
const setsigdef: u64 = 4; // POSIX_SPAWN_SETSIGDEF

export fn posix_spawnattr_init(attr: *[42]usize) i32 {
    for i in [0..42) { attr[i] = 0; }
    return 0;
}

export fn posix_spawnattr_destroy(attr: *[42]usize) i32 {
    _ = attr;
    return 0;
}

export fn posix_spawnattr_setflags(attr: *[42]usize, flags: i16) i32 {
    attr[0] = #bit_cast(u16, flags) as usize;
    return 0;
}

export fn posix_spawnattr_setpgroup(attr: *[42]usize, pgroup: i32) i32 {
    attr[1] = #bit_cast(u32, pgroup) as usize;
    return 0;
}

// 只记头一个字：前 32 个信号够用
export fn posix_spawnattr_setsigdefault(attr: *[42]usize, set: *const [16]u64) i32 {
    attr[2] = #trunc(usize, set[0]);
    return 0;
}

export fn posix_spawn_file_actions_init(fa: *[10]usize) i32 {
    for i in [0..10) { fa[i] = 0; }
    return 0;
}

fn actions(fa: *[10]usize) [*]Action {
    return #ptr_from_int([*]Action, fa[0]);
}

export fn posix_spawn_file_actions_destroy(fa: *[10]usize) i32 {
    if (fa[0] != 0) {
        const list = actions(fa);
        for i in [0..fa[1]) {
            if (list[i].path) |q| free(#ptr_from_int([*]u8, #int_from_ptr(q)));
        }
        free(#ptr_from_int([*]u8, fa[0]));
    }
    fa[0] = 0;
    fa[1] = 0;
    fa[2] = 0;
    return 0;
}

fn add(fa: *[10]usize, a: Action) i32 {
    if (fa[1] == fa[2]) {
        const cap = if (fa[2] == 0) 4 else fa[2] * 2;
        const fresh = malloc(cap * #size_of(Action)) ?? return 12; // ENOMEM
        if (fa[0] != 0) {
            const old: [*]const u8 = #ptr_from_int([*]const u8, fa[0]);
            for i in [0 .. (fa[1] * #size_of(Action))) { fresh[i] = old[i]; }
            free(#ptr_from_int([*]u8, fa[0]));
        }
        fa[0] = #int_from_ptr(fresh);
        fa[2] = cap;
    }
    actions(fa)[fa[1]] = a;
    fa[1] += 1;
    return 0;
}

fn dup_string(text: [*:0]const u8) ?[*:0]u8 {
    var n: usize = 0;
    while (text[n] != 0) n += 1;
    const out = malloc(n + 1) ?? return null;
    for i in [0 .. (n + 1)) { out[i] = text[i]; }
    return #ptr_from_int([*:0]u8, #int_from_ptr(out));
}

export fn posix_spawn_file_actions_adddup2(fa: *[10]usize, fd: i32, newfd: i32) i32 {
    return add(fa, .{ .kind = act_dup2, .fd = fd, .newfd = newfd, .flags = 0, .mode = 0, .path = null });
}

export fn posix_spawn_file_actions_addopen(fa: *[10]usize, fd: i32, path: [*:0]const u8, flags: i32, mode: u32) i32 {
    const copy = dup_string(path) ?? return 12;
    return add(fa, .{ .kind = act_open, .fd = fd, .newfd = 0, .flags, .mode, .path = copy });
}

export fn posix_spawn_file_actions_addchdir_np(fa: *[10]usize, path: [*:0]const u8) i32 {
    const copy = dup_string(path) ?? return 12;
    return add(fa, .{ .kind = act_chdir, .fd = 0, .newfd = 0, .flags = 0, .mode = 0, .path = copy });
}

// 子进程那边要的：和父进程共用内存（CLONE_VM），父进程停着等它 exec 或退出（CLONE_VFORK）
const Spawn = struct {
    file: [*:0]const u8,
    search: bool, // 名字里没有 /：按 PATH 找
    actions: ?*[10]usize,
    attr: ?*[42]usize,
    argv: [*]?[*:0]const u8,
    envp: usize, // 环境变量数组的地址（没给是 environ）
    old_mask: SigSet,
    err: i32 = 0, // 子进程走不到 exec 时写的 errno
};

fn spawn(
    pid: *i32, file: [*:0]const u8, search: bool, fa: ?*[10]usize, attr: ?*[42]usize, argv: [*]?[*:0]const u8,
    envp: ?[*]?[*:0]const u8
) i32 {
    const stack_len: usize = 64 * 1024; // 子进程只做几个系统调用、拼 PATH 里的路径
    const stack = map(stack_len) ?? return 11;
    defer unmap(stack, stack_len);
    var all = sigset_all;
    var job = Spawn{
        .file,
        .search,
        .actions = fa,
        .attr,
        .argv,
        .envp = if (envp) |e| #int_from_ptr(e) else environ_addr(),
        .old_mask = sigset_all
    };
    // 子进程跑起来以前挡住全部信号（父进程的处理函数不能在共用内存的子进程里跑），两边各自恢复
    _ = raw6(
        Sys.rt_sigprocmask as usize, sig_block, #int_from_ptr(&all), #int_from_ptr(&job.old_mask), sigset_bytes, 0, 0
    );
    const r = clone(0x100 | 0x4000 | sigchld, stack + stack_len, 0, 0, 0, #int_from_ptr(&job), child_entry()); // CLONE_VM | CLONE_VFORK
    _ = raw6(Sys.rt_sigprocmask as usize, sig_setmask, #int_from_ptr(&job.old_mask), 0, sigset_bytes, 0, 0);
    if (r < 0) return #trunc(i32, -r);
    if (job.err != 0) {
        var status: i32 = 0;
        _ = raw6(Sys.wait4 as usize, #bit_cast(usize, r), #int_from_ptr(&status), 0, 0, 0, 0);
        return job.err;
    }
    pid.* = #trunc(i32, r);
    return 0;
}

fn child_entry() usize {
    const f: *fn (*Spawn) void = spawn_child;
    return #int_from_ptr(f);
}

fn spawn_child(job: *Spawn) void {
    job.err = child_steps(job);
    while (true) _ = raw(.exit, 127, 0, 0);
}

// 子进程：设进程组 / 会话、做文件动作、恢复信号掩码、exec；返回的是 errno（exec 成功就不回来）
fn child_steps(job: *Spawn) i32 {
    if (job.attr) |a| {
        if (a[0] & setpgroup != 0) {
            const r = raw(.setpgid, 0, a[1], 0);
            if (r < 0) return #trunc(i32, -r);
        }
        // 自己一个会话；要在文件动作前面：之后打开的第一个终端就是它的控制终端
        if (a[0] & setsid != 0) _ = raw(.setsid, 0, 0, 0);
        if (a[0] & setsigdef != 0) {
            const plain: [8]usize = #zero([8]usize); // struct sigaction：处理函数、标志、掩码都是 0（SIG_DFL）
            var bits = a[2];
            var n: usize = 1;
            while (bits != 0) : (bits >>= 1) {
                if (bits & 1 != 0) _ = raw6(Sys.rt_sigaction as usize, n, #int_from_ptr(&plain), 0, sigset_bytes, 0, 0);
                n += 1;
            }
        }
    }
    if (job.actions) |fa| {
        const list = actions(fa);
        for i in [0..fa[1]) {
            const a = list[i];
            switch (a.kind) {
                act_dup2 => {
                    const r = if (a.fd == a.newfd) raw(.fcntl, s(a.fd), 2, 0) else raw(.dup3, s(a.fd), s(a.newfd), 0); // 同一个：去掉 FD_CLOEXEC
                    if (r < 0) return #trunc(i32, -r);
                },
                act_open => {
                    const fd = raw6(
                        Sys.openat as usize, s(-100), #int_from_ptr(a.path.!), s(a.flags | abi.o_largefile), a.mode, 0,
                        0
                    );
                    if (fd < 0) return #trunc(i32, -fd);
                    if (fd != a.fd) {
                        const d = raw(.dup3, #bit_cast(usize, fd), s(a.fd), 0);
                        _ = raw(.close, #bit_cast(usize, fd), 0, 0);
                        if (d < 0) return #trunc(i32, -d);
                    }
                },
                act_chdir => {
                    const r = raw(.chdir, #int_from_ptr(a.path.!), 0, 0);
                    if (r < 0) return #trunc(i32, -r);
                },
                else => {},
            }
        }
    }
    _ = raw6(Sys.rt_sigprocmask as usize, sig_setmask, #int_from_ptr(&job.old_mask), 0, sigset_bytes, 0, 0);
    if (!job.search) return exec_raw(job.file, job);
    // 按 PATH 找（没设时同 glibc 的默认）：ENOENT、ENOTDIR 接着找，EACCES 记下来，最后没找到时报它
    const path = find_env(job.envp, "PATH") ?? "/usr/local/bin:/bin:/usr/bin";
    var buf: [4096]u8 = undefined;
    var flen: usize = 0;
    while (job.file[flen] != 0) flen += 1;
    var seen_eacces = false;
    var at: usize = 0;
    while (true) {
        var end = at;
        while (path[end] != 0 and path[end] != ':') end += 1;
        const dir_len = end - at;
        if (dir_len + flen + 2 <= buf.len) {
            var n: usize = 0;
            for i in [at..end) {
                buf[n] = path[i];
                n += 1;
            }
            if (n == 0) {
                buf[0] = '.';
                n = 1;
            }
            buf[n] = '/';
            n += 1;
            for i in [0..flen) { buf[n + i] = job.file[i]; }
            buf[n + flen] = 0;
            const e = exec_raw(#ptr_from_int([*:0]const u8, #int_from_ptr(&buf)), job);
            if (e == 13) seen_eacces = true else if (e != 2 and e != 20) return e;
        }
        if (path[end] == 0) break;
        at = end + 1;
    }
    return if (seen_eacces) 13 else 2;
}

fn exec_raw(file: [*:0]const u8, job: *Spawn) i32 {
    return #trunc(i32, -raw(.execve, #int_from_ptr(file), #int_from_ptr(job.argv), job.envp));
}

fn find_env(env: usize, name: [*:0]const u8) ?[*:0]const u8 {
    if (env == 0) return null;
    const e: [*]?[*:0]const u8 = #ptr_from_int([*]?[*:0]const u8, env);
    var i: usize = 0;
    while (e[i]) |entry| : (i += 1) {
        if (env_matches(entry, name)) {
            var n: usize = 0;
            while (name[n] != 0) n += 1;
            return #ptr_from_int([*:0]const u8, #int_from_ptr(entry) + n + 1);
        }
    }
    return null;
}

fn has_slash(file: [*:0]const u8) bool {
    var i: usize = 0;
    while (file[i] != 0) : (i += 1) {
        if (file[i] == '/') return true;
    }
    return false;
}

export fn posix_spawn(
    pid: *i32, file: [*:0]const u8, fa: ?*[10]usize, attr: ?*[42]usize, argv: [*]?[*:0]const u8,
    envp: ?[*]?[*:0]const u8
) i32 {
    return spawn(pid, file, false, fa, attr, argv, envp);
}

export fn posix_spawnp(
    pid: *i32, file: [*:0]const u8, fa: ?*[10]usize, attr: ?*[42]usize, argv: [*]?[*:0]const u8,
    envp: ?[*]?[*:0]const u8
) i32 {
    return spawn(pid, file, !has_slash(file), fa, attr, argv, envp);
}

// ---------------------------------------------------------------- dl_*（静态的程序：只有自己，加载不了别的）

const DlInfo = struct { addr: usize, name: [*:0]const u8, phdr: usize, count: u16, adds: u64, subs: u64 };

export fn dl_iterate_phdr(cb: *fn (*DlInfo, usize, ?*anyopaque) i32, data: ?*anyopaque) i32 {
    var info = DlInfo{
        .addr = load_bias,
        .name = "",
        .phdr = phdrs,
        .count = #trunc(u16, phdr_count),
        .adds = 1,
        .subs = 0
    };
    return cb(&info, #size_of(DlInfo), data);
}

export fn dlopen(name: ?[*:0]const u8, flags: i32) ?*anyopaque {
    _ = name;
    _ = flags;
    return null;
}

export fn dlsym(h: ?*anyopaque, name: [*:0]const u8) ?*anyopaque {
    _ = h;
    _ = name;
    return null;
}

export fn dlclose(h: ?*anyopaque) i32 {
    _ = h;
    return 0;
}

export fn dlerror() ?[*:0]const u8 {
    return "dynamic loading is not supported (static program without a C library)";
}
