// 写日志查看器、小解释器时写错的几处（2026-12-28）
import std.core.collections.{HashMap, List, Set};
import std.core.time;
import std.io;
import std.io.process.cli;

const Level = enum(u8) { debug, info };

const Args = struct {
    @cli.Short('l') level: u32 = 0, // 只有一个字段的属性：直接写它的值
};

const Vm = struct {
    started: time.Instant = time.Instant.now(), // #error(S019): this can only run in the program: give it where the value is made
};

fn name(l: Level) []const u8 { return #enum_name(l); } // #error(S001): the name of an enum member is '#tag_name(x)'

fn level(x: u8) Level { return #enum_from_int(Level, x); } // #error(S001): 'num.checked_cast(n, Kind)' gives null when no member has that value

fn hit(line: []const u8, word: []const u8) bool {
    return line.contains_ignore_case(word) or line.icontains(word); // #error(S012): 'contains_ignore_case'
}

fn sweep(m: *HashMap(u32, bool), s: *Set(u32), xs: *List(u32), c: u8) bool {
    m.remove_if(|_, on| => !on); // #error(S012): it's 'm.retain(|k, v| => …)' here
    s.remove_if(|x| => x > 3); // #error(S012): it's 's.retain(|x| => …)' here
    m.retain(|_, on| => on);
    xs.retain(|x| => x > 3);
    return c.is_ident(); // #error(S012): write 'ascii.is_ident(c)'
}

pub fn main() void {
    io.println(name(level(cli.parse(Args).level as u8 + kind(0) as u8)));
    _ = hit("a", "A") and sweep(undefined, undefined, undefined, 0);
}

fn kind(c: u8) u32 {
    return switch (c) {
        '0'..'9' => 1, // #error(P001): write a closed interval as 'in [lo..hi]'
        200..210 => 2, // #error(P001): a range in a switch prong is 'in [lo..hi)'
        else => 0,
    };
}
