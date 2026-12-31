// 照着猜写的小程序里撞上的（2026-12-26）：说得出这里怎么写
import std.io;
import std.io.process;
import std.core.json;
import std.core.mem;
import std.core.text;
import std.core.collections.{List};
import std.thread;

const Lock = struct { lock: thread.Mutex }; // #error(S012): module 'thread' has no 'Mutex': it's in 'std.thread.sync': 'import std.thread.sync;', then 'sync.Mutex'

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.len > 1) return; // #error(S012): Args has no field 'len': its elements are in '.list', write '.list.len'
    _ = args[0]; // #error(S002): can't index Args itself: its elements are in '.list', write '.list[i]'
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.items.sort(|x, y| => x < y); // #error(S010): 'sort' takes 0 arguments, got 1; the one that takes them is 'sort_by'
    io.println(json.pretty(a, xs.items, 2)); // #error(S002): it may be an error, so put 'try' in front
    var ts: [2]thread.Thread(void) = undefined;
    for t in ts { t.join(); } // #error(S009): 'join' changes self (takes *Thread(void)), and 't' is the loop's item (a copy): loop over pointers, 'for *t in …'
    _ = &ts;
    _ = text.Builder.init(a); // #error(S012): module 'text' has no 'Builder': text that grows is a 'List(u8)'
    _ = "42".parse(i32); // #error(S012): write 'fmt.parse_int(i32, "42")' (import std.core.fmt)
    _ = "4.2"[0..].parse(f32); // #error(S012): write 'fmt.parse_float(f32, "4.2"[0..])' (import std.core.fmt)
    _ = "a,b".split(",").collect(a); // #error(S012): Split has no method 'collect'; did you mean 'to_slice'?
    const n = if (xs.items.len == 0) 1 else { io.println("x"); }; // #error(S002): a block has no value of its own
    _ = n;
}
