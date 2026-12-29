// 哈夫曼编码、INI、成绩单、表达式树：第一次写时撞到的——用 ++ 和 + 拼文本、-1 当末尾、拆 split_once、当方法用的 is_empty、
// create 里写了值、一串文字的 join、格式的宽度
import std.core.collections.{List};
import std.core.mem;
import std.core.seq;
import std.heap;
import std.io;

const Node = struct { key: u32, next: ?*Node = null };

pub fn main() void {
    const a = heap.gpa();
    const id: u32 = 3;
    const name: []const u8 = "x";
    io.println("worker " ++ id ++ " done"); // #error(S002): '++' joins strings and arrays known when compiling, found []const u8 and u32: values go inside the text, '$"worker {id} done"' (to keep the result, 'fmt.alloc_print(a, $"…")')
    io.println("n = " + id + " of " + name); // #error(S002): '+' needs numbers, found []const u8: values go inside the text, '$"n = {id} of {name}"'
    io.println(id + " items"); // #error(S002): '+' needs numbers, found []const u8: values go inside the text, '$"{id} items"'
    io.println("-" * 24); // #error(S002): '*' needs numbers, found []const u8: to repeat text write 's.repeat(a, n)' (it allocates); printing it n times needs no memory, $"{fmt.repeated(s, n)}", and a line of dashes is $"{"":-<40}"
    io.println(name[1..-1]); // #error(S007): an index can't be negative: counting from the end is '^1'
    const .{ key, value } = name.split_once("=") ?? return; // #error(S002): '.{ a, b }' destructures a tuple or an array, found Pair: name the fields, '.{ .head = key, .tail = value }'
    if (name.is_empty() or key.len == 0 or value.len == 0) return; // #error(S012): []const u8 has no method 'is_empty': write 'xs.len == 0'
    const n = mem.create(a, Node{ .key = 1 }); // #error(S018): 'create' takes just the type and leaves it unfilled; one that holds this value is 'mem.new(a, Node{ … })'
    _ = n;
    const words = [_][]const u8{ "a", "b" };
    const all = seq.items(&words).filter(|w| => w.len == 1).join(a, ", "); // #error(S010): 'join' takes 4 arguments, got 2; the one that puts texts together is 'join_text'
    _ = all;
    const wide: i32 = 8;
    io.println($"{name:>{wide}}"); // #error(S002): a width can't be negative, and i32 can: 'n as u32'
    var arena = heap.Arena.init(a); // #error(S017): 'Arena' is not pub in module 'heap': an arena is in std.core.mem
    _ = &arena;
    var xs = List(u32).init(a);
    defer xs.deinit();
    const copy = xs.items.copy(a); // #error(S012): []u32 has no method 'copy': a new one with the same items is 'xs.dupe(a)'
    _ = copy;
}
