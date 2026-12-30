// 照别的语言写的（CHIP-8 模拟器撞出来的）：报错里说这里怎么写
import std.core.fmt;
import std.core.mem;

fn use(a: mem.Allocator) usize { return fmt.alloc_print(a, $"x").len; }

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    _ = use(&arena); // #error(S002): write 'arena.allocator()'
    const a: u8 = 250;
    const b: u8 = 10;
    _ = #add_overflow(a, b); // #error(S001): write '#checked_add(a, b)'
    _ = a.overflowing_add(b); // #error(S012): write '#checked_add(a, b)'
    const line: []const u8 = "a,b";
    _ = line.contains(b); // #error(S002): (one byte is looked for with 'contains_byte(b)')
    _ = line.contains(0); // #error(S002): (one byte is looked for with 'contains_byte(0)')
}

// 有 text($"…") 的东西在手边：拼一段字用它（http 的请求、界面库的 c）
const Page = struct {
    a: mem.Allocator,

    fn text(self: *Page, s: fmt.Interp) []const u8 { return fmt.alloc_print(self.a, s); }
    fn show(self: *Page, s: []const u8) usize { _ = self; return s.len; }
};

fn render(p: *Page, n: u32) usize {
    return p.show($"{n} items"); // #error(S019): (to build one at run time, write 'p.text($"…")')
}

pub fn draw(p: *Page) usize { return render(p, 3) + p.show(p.text($"ok")); }
