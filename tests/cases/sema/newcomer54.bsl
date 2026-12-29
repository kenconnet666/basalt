// 多行的文字照别的语言写：Python / Swift 的三个引号、C# 的 $"""、JS 的 `…${x}`，都说清楚这里一行一个 \\、有洞的行 $\\；
// 说明写成属性（@doc("…")）、没带标签的 union、字符串的 lower()
import std.io;
import std.core.mem;

const Args = struct {
    @doc("where the posts are") // #error(S025): goes in a '///' comment above it
    posts: []const u8 = "posts",
    command: union { build: u32, serve: u16 } = .{ .build = 1 }, // #error(S005): write 'union(enum) { … }'
};

pub fn main() void {
    const name = "x";
    const page = $""" // #error(L004): '$\\' on a line with a {value} in it
      hello {name}
      """;
    const js = `hello // #error(L004): in front of each one (no quotes)
      ${name}`;
    const args = Args{};
    const low = args.posts.lower(mem.c_allocator()); // #error(S012): 'args.posts.to_lower_ascii(a)' changes A–Z
    io.println($"{page}{js}{low}");
}
