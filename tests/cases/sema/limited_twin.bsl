// 多给了一个时限：有带时限的兄弟就说它；UdpSocket 的地址叫 local
import std.core.time;
import std.io;
import std.io.{Address, UdpSocket};

fn f(s: *const UdpSocket, buf: []u8) !void {
    _ = try s.recv_from(io.blocking(), buf, time.Duration.from_secs(1)); // #error(S010): with a time limit it's 'recv_from_within(…, d)'
    _ = try s.local_address(); // #error(S012): did you mean 'local'?
}

pub fn main() !void { try f(&try UdpSocket.bind(io.blocking(), Address.parse("127.0.0.1:0").!), &.{}); }
