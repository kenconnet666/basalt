// 照直觉写计算器、有序映射撞到的：只给错误的函数返回什么、算到一半要放弃怎么写、小数的余数、交出去的列表、窄的随机数
import std.core.mem;
import std.core.collections.{List};
import std.core.random.{Random};
import std.core.seq;

const Parser = struct {
    a: mem.Allocator,

    fn fail(_: *Parser) error{ syntax } { // #error(P001): the type of an error is 'anyerror'
        return error.syntax;
    }

    fn all(self: *Parser) []u32 {
        var xs: List(u32) = .init(self.a); // #error(S106): 'xs.to_owned_slice()' hands over what's in it
        xs.push(1);
        return xs.items;
    }
};

fn find(x: ?f64, name: []const u8) !f64 {
    return x ?? if (name == "pi") 3.14 else error.unknown_name; // #error(S002): write 'return error.unknown_name'
}

fn rest(a: f64, b: f64) f64 {
    return a.mod(b); // #error(S012): 'a.wrap(b)' is in [0, b), for floats too
}

fn draw(rng: *Random) u32 {
    const small: u16 = rng.below(7); // #error(S002): a random u16 is 'rng.range(u16, 0, 7)'
    _ = small;
    return rng.next(); // #error(S002): 'as' panics on the ones that don't fit
}

fn gather(a: mem.Allocator, xs: []const u32) void {
    const big = seq.items(xs).filter(|x| => x > 2).collect(a);
    mem.free(a, big); // #error(S002): it gives its memory back itself, 'big.deinit(a)'
}

// 库自己说：这里没有这个名字，是另一种写法
@instead("where", "filter", "db.from(T).where(…).delete()")
fn Delete(T: type) type {
    return struct { rows: []const T = &.{} };
}

@instead("commit", "tx.end(true)")
const Tx = struct { on: bool = true };

fn erase() void {
    const d = Delete(u32){};
    d.where(1); // #error(S012): here it's written 'db.from(T).where(…).delete()'
    const t = Tx{};
    t.commit(); // #error(S012): Tx has no method 'commit': here it's written 'tx.end(true)'
}

const Kind = enum { food, home, fun };
const Align = enum { normal, start, center, end };
const Column = struct { alignment: Align = .normal, width: u32 = 0 };

fn Field(T: type) type {
    comptime { if (#type_kind(T) != .int) #compile_error("an integer"); }
    return struct { x: T = 0 };
}

fn page() void {
    for k in #values(Kind) { _ = k; } // #error(S001): 'for k in enum_values(E) { … }'
    for k in Kind.values() { _ = k; } // #error(S012): its members, in order, are 'enum_values(Kind)'
    const a: Align = .flex_end; // #error(S012): did you mean 'end'?
    const c = Column{ .align = a }; // #error(S012): did you mean 'alignment'?
    const f = Field{ .x = 1 }; // #error(S026): 'Field' is generic: give its parameters, 'Field(T)'
    _ = c;
    _ = f;
}

pub fn main() void {
    page();
    erase();
    var p = Parser{ .a = mem.c_allocator() };
    _ = p.fail();
    _ = p.all();
    _ = find(null, "pi") catch 0;
    _ = rest(1, 2);
    var rng = Random.init(1);
    _ = draw(&rng);
    gather(mem.c_allocator(), &.{ 1, 2, 3 });
}
