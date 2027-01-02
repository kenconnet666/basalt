// 别的语言的方法名，这里是另一种写法的说清怎么写（tools/check/names.py 整表试出来的，2027-01-01）
import std.core.collections.{HashMap, List, Set};
import std.core.mem;
import std.core.time;
import std.core.time.{DateTime};

fn on_text(s: []const u8) void {
    _ = s.capitalize(); // #error(S012): []const u8 has no method 'capitalize': all of it in capitals is 'text.to_upper(a, s)'
    _ = s.isdigit(); // #error(S012): a whole text is asked byte by byte: 's.all(|c| => ascii.is_digit(c))'
    _ = s.removeprefix("a"); // #error(S012): without it, or as it is: 's.strip_prefix(p) ?? s'
    _ = s.ContainsAny("xyz"); // #error(S012): it's 's.index_of_any("abc") != null'
    _ = s.zfill(5); // #error(S012): zeros in front of a number go in the string, '$"{n:05}"'
    _ = s.truncate(5); // #error(S012): at most n bytes, never half a character, is 'text.clip(s, n)'
}

fn on_slice(xs: []u32) void {
    _ = xs.shift(); // #error(S012): a slice has a fixed length; one that grows and shrinks is a 'List(T)'
    _ = xs.toSorted(); // #error(S012): a sorted copy is 'const ys = xs.dupe(a); ys.sort();'
    _ = xs.rotate_left(2); // #error(S012): 'xs[0..k].reverse(); xs[k..].reverse(); xs.reverse();'
    _ = xs.Cast(); // #error(S012): each as another type: 'seq.items(xs).map(|x| => x as u64).to_slice(a)'
    _ = xs.chunk_by(|x| => x); // #error(S012): neighbours that belong together are found by walking
}

fn on_collections(a: mem.Allocator, xs: *List(u32), m: *HashMap(u32, u32), s: *Set(u32), other: *Set(u32)) void {
    xs.assign(&.{ 1, 2 }); // #error(S012): it's 'xs.clear(); xs.append_slice(ys);'
    m.putIfAbsent(a, 1, 2); // #error(S012): only when it isn't there: 'if (!m.contains(k)) m.put(a, k, v);'
    _ = m.containsValue(3); // #error(S012): go over them: 'for _, v in m { if (v == x) … }'
    _ = s.issubset(other); // #error(S012): ask the other one: 'other.contains_all(&s)'
    _ = s.isdisjoint(other); // #error(S012): nothing in common is '!s.contains_any(&other)'
    _ = s.issuperset(other); // #error(S012): did you mean 'contains_all'?
}

fn on_numbers(n: i32, x: f64) void {
    _ = n.is_even(); // #error(S012): it's 'x % 2 == 0'
    _ = n.gcd(4); // #error(S012): it's a function of std.core.math: 'math.gcd(a, b)', 'math.lcm(a, b)'
    _ = n.to_hex(); // #error(S012): it goes in a string: '$"{x:x}"'
    _ = x.rint(); // #error(S012): halves to the even one are '#round_even(x)', away from zero '#round(x)'
    _ = x.is_infinite(); // #error(S012): it's 'x.abs() == math.inf'
}

fn on_time(d: time.Duration, t: time.Instant, now: DateTime) void {
    _ = d.as_nanos(); // #error(S012): the nanoseconds are the field 'd.ns'
    _ = t.stop(); // #error(S012): how long it took is 't.elapsed()', a Duration
    _ = now.isoformat(); // #error(S012): it goes in a string: '$"{d}"' is 2027-01-02T03:04:05Z
    _ = now.isBefore(now); // #error(S012): write 'now < now'
    _ = now.minusDays(3); // #error(S012): go back with a negative number: 'd.add_days(-3)'
}

pub fn main() void {
    var xs = [_]u32{ 1, 2 };
    on_text("a");
    on_slice(xs[0..]);
    const a = mem.c_allocator();
    var l = List(u32).init(a);
    defer l.deinit();
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    var s: Set(u32) = .{};
    defer s.deinit(a);
    var o: Set(u32) = .{};
    defer o.deinit(a);
    on_collections(a, &l, &m, &s, &o);
    on_numbers(1, 2.0);
    on_time(time.Duration.from_ms(1), time.Instant.now(), DateTime.now_utc());
}
