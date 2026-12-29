// 写聊天服务器时自己撞上的（2026-12-28）：都给得出能直接换上的写法
import std.core.collections.{List};
import std.core.json;
import std.core.mem;
import std.heap;
import std.io;
import std.thread.sync;

const Packet = sync.Arc([]u8); // #error(S012): a value several places hold on to, freed by the last one, is 'mem.Shared(T)'

const Room = struct { lock: sync.Mutex = .{}, people: List(*u32) };

fn leave(fs: io.Io, r: *Room, who: *u32) void {
    r.lock.lock(); // #error(S113): (unlocking it yourself goes with 'lock_raw()')
    defer r.lock.unlock();
    r.people.remove_item(who); // #error(S012): 'xs.retain(|x| => x != gone)' keeps the others
    _ = fs.spawn(|| => {}); // #error(S010): it's what a group is made of; start one with 'var g = io.Group.init(fs, a);
}

const Count = struct { n: u32 };

fn parse(a: mem.Allocator, text: []const u8) void {
    const c = json.parse(Count, a, text) catch return;
    json.free(a, c); // #error(S010): 'T' is a type, write it first: '(Count, a, c)'
    if (c.n > 1) io.println("many"); else io.println("one"); // #error(P001): no ';' goes before 'else' here
}

pub fn main() void {
    var r = Room{ .people = List(*u32).init(heap.gpa()) };
    defer r.people.deinit();
    var n: u32 = 1;
    leave(io.blocking(), &r, &n);
    parse(heap.gpa(), "{}");
    _ = Packet;
}
