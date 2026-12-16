// 本机调试子进程用的 LLDB 远程协议。macOS 走 Xcode 的 debugserver；Linux 测试用 LLVM 的 lldb-server gdbserver。
// 只给自己起的进程传一个已连接的本地套接字。没有监听端口、外部连接和附加到其他进程的入口。
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.collections.{List};
import std.io;
import std.io.process;
import std.sys.posix;
import builtin;

extern fn socketpair(domain: i32, kind: i32, protocol: i32, pair: *[2]i32) i32;

pub const ProtocolError = error{ out_of_memory, launch_failed, disconnected, protocol, unsupported };

pub fn field(data: []const u8, key: []const u8) ?[]const u8 {
    var rest = data;
    while (rest.len != 0) {
        const end = rest.index_of_byte(';') orelse rest.len;
        const item = rest[0..end];
        if (item.len > key.len and item[key.len] == ':' and item.starts_with(key)) return item[key.len + 1 ..];
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
    }
    return null;
}

fn digit(ch: u8) ProtocolError!u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    const low = ch | 32;
    if (low >= 'a' and low <= 'f') return low - 'a' + 10;
    return error.protocol;
}

fn byte(hi: u8, lo: u8) ProtocolError!u8 {
    return (digit(hi) catch |err| return err) * 16 + (digit(lo) catch |err| return err);
}

pub fn decode(data: []const u8, dst: []u8) ProtocolError!void {
    if (data.len != dst.len * 2) return error.protocol;
    for (dst, 0..) |*v, i| v.* = byte(data[2 * i], data[2 * i + 1]) catch |err| return err;
}

// debugserver 的 jGetLoadedDynamicLibrariesInfos。主程序、动态库和 bundle 不依赖返回顺序。
const Header = struct { filetype: u32 };
pub const LoadedImage = struct {
    load_address: u64,
    mach_header: ?Header = null,
    pathname: []const u8 = "",
    uuid: []const u8 = "",

    pub fn library(self: *const LoadedImage) bool {
        const h = self.mach_header orelse return false;
        return (h.filetype == 6 or h.filetype == 8) and self.pathname.starts_with("/") and self.load_address != 0;
    }

    // Darwin 以 8-4-4-4-12 的十六进制串报告 UUID。映像与符号文件的 LC_UUID 都必须相同。
    pub fn matches(self: *const LoadedImage, id: *const [16]u8) bool {
        if (self.uuid.len != 36) return false;
        var at: usize = 0;
        for (0..16) |i| {
            if (i == 4 or i == 6 or i == 8 or i == 10) {
                if (self.uuid[at] != '-') return false;
                at += 1;
            }
            const value = byte(self.uuid[at], self.uuid[at + 1]) catch return false;
            if (value != id[i]) return false;
            at += 2;
        }
        return true;
    }
};

const ImageList = struct { images: []const LoadedImage };

// 返回值借用本次停顿的临时分配器。
pub fn images(a: mem.Allocator, raw: []const u8) ProtocolError![]const LoadedImage {
    const result = json.parse(ImageList, a, raw, .{}) catch return error.protocol;
    return result.images;
}

pub fn executable(loaded: []const LoadedImage) ?*const LoadedImage {
    for (loaded) |*image| {
        if (image.mach_header) |h| {
            if (h.filetype == 2) return image;
        }
    }
    return null;
}

pub fn number(data: []const u8) ProtocolError!u64 {
    return fmt.parse_int(u64, data, 16) catch return error.protocol;
}

fn encode(a: mem.Allocator, body: []const u8) ProtocolError![]u8 {
    const hex = "0123456789abcdef";
    var buf: List(u8) = .{};
    const outcome: ProtocolError![]u8 = finish: {
        buf.push(a, '$') catch |err| break :finish err;
        var sum: u8 = 0;
        for (body) |ch| {
            const escape = ch == '$' or ch == '#' or ch == '}' or ch == '*';
            if (escape) {
                buf.push(a, '}') catch |err| break :finish err;
                sum +%= '}';
            }
            const b = if (escape) ch ^ 32 else ch;
            buf.push(a, b) catch |err| break :finish err;
            sum +%= b;
        }
        buf.push(a, '#') catch |err| break :finish err;
        buf.push(a, hex[sum >> 4]) catch |err| break :finish err;
        buf.push(a, hex[sum & 15]) catch |err| break :finish err;
        break :finish buf.to_owned_slice(a);
    };
    buf.deinit(a);
    return outcome;
}

pub const Session = struct {
    socket: io.LocalStream,
    child: io.Child,
    input: [4096]u8 = undefined,
    at: usize = 0,
    end: usize = 0,
    output: ?io.File = null, // DAP 独占标准输出，目标的输出交给它的读线程
    exited: bool = false,

    pub fn launch(a: mem.Allocator, server: []const u8, exe: []const u8, args: []const []const u8) ProtocolError!Session {
        if (builtin.os != .linux and !posix.darwin) return error.unsupported;
        var fds: [2]i32 = undefined;
        if (socketpair(1, posix.sock_stream, 0, &fds) != 0) return error.launch_failed;
        const local = io.LocalStream{ .sock = .{ .handle = fds[0] as i64 } };
        const peer = io.LocalStream{ .sock = .{ .handle = fds[1] as i64 } };
        posix.set_cloexec(fds[0]);
        posix.after_socket(fds[0]);
        var argv: List([]const u8) = .{};
        const fd = fmt.alloc_print(a, $"{fds[1]}") catch |err| { argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return err; };
        argv.push(a, server) catch |err| { mem.free(a, fd); argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return err; };
        if (!posix.darwin) (argv.push(a, "gdbserver") catch |err| { mem.free(a, fd); argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return err; });
        argv.append_slice(a, &.{ "--fd", fd, "--", exe }) catch |err| { mem.free(a, fd); argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return err; };
        argv.append_slice(a, args) catch |err| { mem.free(a, fd); argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return err; };
        var child = process.spawn(io.blocking(), .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore }) catch { mem.free(a, fd); argv.deinit(a); peer.close(io.blocking()); local.close(io.blocking()); return error.launch_failed; };
        const rollback: Fn() void = || => {
            child.kill(io.blocking());
            _ = child.wait(io.blocking());
        };
        const outcome: ProtocolError!Session = finish: {
            local.write_all(io.blocking(), "+") catch break :finish error.disconnected; // LLDB 连上时的第一个确认字节
            break :finish .{ .socket = local, .child };
        };
        if (outcome) |_| {} else |_| { rollback(); }
        mem.free(a, fd);
        argv.deinit(a);
        peer.close(io.blocking());
        if (outcome) |_| {} else |_| { local.close(io.blocking()); }
        return outcome;
    }

    pub fn deinit(self: *Session) void {
        const fs = io.blocking();
        if (self.output) |f| f.close(fs);
        self.socket.close(fs);
        if (self.child.try_wait() == null) {
            self.child.kill(fs);
            _ = self.child.wait(fs);
        }
    }

    pub fn interrupt(self: *Session) bool {
        self.socket.write_all(io.blocking(), "\x03") catch return false;
        return true;
    }

    fn get(self: *Session) ProtocolError!u8 {
        if (self.at == self.end) {
            self.at = 0;
            self.end = self.socket.read(io.blocking(), &self.input) catch return error.disconnected;
            if (self.end == 0) return error.disconnected;
        }
        self.at += 1;
        return self.input[self.at - 1];
    }

    // 校验按传输的字节算，解转义和游程压缩之后再交给上层。
    fn packet(self: *Session, a: mem.Allocator, buf: *List(u8)) ProtocolError!void {
        buf.clear();
        var sum: u8 = 0;
        while (true) {
            if (buf.items.len > 16 * 1024 * 1024) return error.protocol;
            const ch = self.get() catch |err| return err;
            if (ch == '#') break;
            sum +%= ch;
            if (ch == '}') {
                const escaped = self.get() catch |err| return err;
                sum +%= escaped;
                buf.push(a, escaped ^ 32) catch |err| return err;
            } else if (ch == '*') {
                const n = self.get() catch |err| return err;
                sum +%= n;
                if (n < 32 or n > 126 or buf.items.len == 0) return error.protocol;
                const last = buf.items[^1];
                for (0 .. n - 29) |_| (buf.push(a, last) catch |err| return err);
            } else buf.push(a, ch) catch |err| return err;
        }
        const first = self.get() catch |err| return err;
        const expected = byte(first, self.get() catch |err| return err) catch |err| return err;
        if (sum != expected) return error.protocol;
        self.socket.write_all(io.blocking(), "+") catch return error.disconnected;
    }

    pub fn request(self: *Session, a: mem.Allocator, body: []const u8) ProtocolError![]u8 {
        const frame = encode(a, body) catch |err| return err;
        self.socket.write_all(io.blocking(), frame) catch { mem.free(a, frame); return error.disconnected; };
        var reply: List(u8) = .{};
        const outcome: ProtocolError![]u8 = finish: {
            var retries: usize = 0;
            while (true) {
                const ch = self.get() catch |err| break :finish err;
                if (ch == '+') continue;
                if (ch == '-' and retries < 2) {
                    retries += 1;
                    self.socket.write_all(io.blocking(), frame) catch break :finish error.disconnected;
                    continue;
                }
                if (ch != '$') break :finish error.protocol;
                self.packet(a, &reply) catch |err| break :finish err;
                const msg = reply.items;
                if (msg.len > 0 and msg[0] == 'O' and msg != "OK") {
                    const n = (msg.len - 1) / 2;
                    decode(msg[1..], msg[0..n]) catch |err| break :finish err;
                    if (self.output) |f| {
                        f.write_all(io.blocking(), msg[0..n]) catch break :finish error.disconnected;
                    } else {
                        io.print(msg[0..n]);
                        io.stdout().flush() catch break :finish error.disconnected;
                    }
                    continue;
                }
                if (msg.len >= 3 and (msg[0] == 'W' or msg[0] == 'X')) self.exited = true;
                break :finish reply.to_owned_slice(a);
            }
        };
        reply.deinit(a);
        mem.free(a, frame);
        return outcome;
    }

    // x86_64 和 Apple ARM64 都用小端。寄存器编号按整数写，值按目标内存字节顺序写。
    pub fn write_pc(self: *Session, a: mem.Allocator, index: u32, pc: u64) ProtocolError!void {
        const le = #byte_swap(pc);
        const packet = fmt.alloc_print(a, $"P{index:x}={le:016x}") catch |err| return err;
        self.ok(a, packet) catch |err| { mem.free(a, packet); return err; };
        mem.free(a, packet);
    }

    pub fn ok(self: *Session, a: mem.Allocator, body: []const u8) ProtocolError!void {
        const reply = self.request(a, body) catch |err| return err;
        if (reply != "OK") { mem.free(a, reply); return error.unsupported; };
        mem.free(a, reply);
    }
};

import std.core.testing;

test "调试协议：特殊字节转义和十六进制字段" {
    const a = testing.allocator();
    const packet = encode(a, "qSupported:") catch |err| return err;
    #expect(packet == "$qSupported:#71") catch |err| { mem.free(a, packet); return err; };
    const escaped = encode(a, "}$#*") catch |err| { mem.free(a, packet); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(escaped.len == 12) catch |err| break :finish err;
        #expect((number(field("pid:2a;ppid:1;", "pid").?) catch |err| break :finish err) == 42) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, escaped);
    mem.free(a, packet);
    if (failed_with) |failure| return failure;
}

test "调试服务子程序 rsp_fixture" {
    #expect(7 * 6 == 42) catch |err| return err;
}

test "调试协议：与真实的调试服务握手、读取线程、继续并收退出码" {
    if (builtin.os != .linux and !posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const server = (process.env_var(a, "BASALT_TEST_DEBUGSERVER") catch |err| { arena.deinit(); return err; }) orelse { arena.deinit(); return; };
    const path = (process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var s = Session.launch(a, server, path, &.{"rsp_fixture"}) catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        if (posix.darwin) (s.ok(a, "qLaunchSuccess") catch |err| break :finish err);
        _ = s.request(a, "qSupported:") catch |err| break :finish err;
        const info = s.request(a, "qProcessInfo") catch |err| break :finish err;
        #expect((number(field(info, "pid").?) catch |err| break :finish err) > 0) catch |err| break :finish err;
        const stop = s.request(a, "?") catch |err| break :finish err;
        #expect(stop.starts_with("T") or stop.starts_with("S")) catch |err| break :finish err;
        const ids = s.request(a, "qfThreadInfo") catch |err| break :finish err;
        #expect(ids.starts_with("m") and ids.len > 1) catch |err| break :finish err;
        // 读调试服务返回的 PC 和指向的指令。区分寄存器编号，不能假定协议的字节串就是十六进制整数。
        if (builtin.arch == "x86_64" or builtin.arch == "aarch64") {
            const pc_index: u32 = if (builtin.arch == "aarch64") 32 else 16;
            const descriptor = s.request(a, fmt.alloc_print(a, $"qRegisterInfo{pc_index:x}") catch |err| break :finish err) catch |err| break :finish err;
            #expect(field(descriptor, "generic").? == "pc") catch |err| break :finish err;
            var buf: [8]u8 = undefined;
            decode(s.request(a, fmt.alloc_print(a, $"p{pc_index:x}") catch |err| break :finish err) catch |err| break :finish err, &buf) catch |err| break :finish err;
            const pc = mem.read(u64, &buf, .little);
            #expect(pc != 0) catch |err| break :finish err;
            // 写回原值后再读一次，确认编号、字节序和前导零。子程序仍需正常运行至退出。
            s.write_pc(a, pc_index, pc) catch |err| break :finish err;
            decode(s.request(a, fmt.alloc_print(a, $"p{pc_index:x}") catch |err| break :finish err) catch |err| break :finish err, &buf) catch |err| break :finish err;
            #expect(mem.read(u64, &buf, .little) == pc) catch |err| break :finish err;
            const memory = s.request(a, fmt.alloc_print(a, $"m{pc:x},4") catch |err| break :finish err) catch |err| break :finish err;
            decode(memory, buf[0..4]) catch |err| break :finish err;
        }
        const end = s.request(a, "c") catch |err| break :finish err;
        #expect(end.starts_with("W00")) catch |err| break :finish err;
        break :finish null;
    };
    s.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}
