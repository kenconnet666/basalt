// 照别的语言的标准库写的调用和值：有一样的给整句写法，要几步的说几步（tools/check/names.py 整表试出来的，2027-01-01）
import std.core.mem;
import std.core.time;

fn numbers(n: i32, f: f64, s: []const u8) void {
    _ = Math.max(n, 2); // #error(S001): unknown function 'Math.max': write '#max(n, 2)'
    _ = Math.PI; // #error(S001): unknown name 'Math': it's 'math.pi' (import std.core.math)
    _ = Integer.parseInt(s); // #error(S001): write 'try fmt.parse_int(i32, s)' (import std.core.fmt)
    _ = Integer.toHexString(n); // #error(S001): write 'fmt.alloc_print(a, $"{n:x}")' (import std.core.fmt)
    _ = Number.isNaN(f); // #error(S001): write 'f.is_nan()'
    _ = f.to_radians(); // #error(S012): math.F64.radians(f)
    _ = u32.BITS; // #error(S012): it's written '#bits(u32)'
    _ = f64.EPSILON; // #error(S012): the gap after 1.0 'num.epsilon(T)'
    _ = static_cast(n); // #error(S001): a number of another type is 'x as T'
}

fn files(s: []const u8) void {
    _ = File.ReadAllText(s); // #error(S001): write 'try io.read_file(io.blocking(), a, s)' (import std.io)
    _ = os.rename(s, "b"); // #error(S001): write 'try io.blocking().rename(s, "b")' (import std.io)
    _ = Path.GetExtension(s); // #error(S001): write 'io.path.extension(s)' (import std.io)
    _ = os.getcwd(); // #error(S001): write 'try process.cwd(a)' (import std.io.process)
    _ = sys.argv; // #error(S001): unknown name 'sys': the words after the program are 'try process.args(a)'
    _ = os.environ; // #error(S001): one variable is 'try process.env_var(a, "HOME")'
    _ = fopen(s, "r"); // #error(S001): a file is opened with 'const f = try io.blocking().open(path, .{});'
}

fn together(xs: []const u32) void {
    _ = random.randint(1, 6); // #error(S001): 'rng.range(i32, 1, 7)' is one of 1 … 6
    _ = Promise.all(xs); // #error(S001): several things at once go in an io.Group
    _ = itertools.chain(xs, xs); // #error(S001): write 'seq.items(xs).chain(xs)' (import std.core.seq)
    _ = datetime.now(); // #error(S001): write 'DateTime.now_local()' (import std.core.time.{DateTime})
    _ = subprocess.run(xs); // #error(S001): 'const out = try process.run(io.blocking(), a, .{ .argv = &.{ "git", "status" } });'
    _ = enumerate(xs); // #error(S001): the place comes along in the loop: 'for x, i in xs, [0..) { … }'
    drop(xs); // #error(S001): nothing is released by itself: 'defer x.deinit();' right after it's made
    _ = process.argv; // #error(S001): the words after the program are 'try process.args(a)'
    _ = time.strftime("%Y"); // #error(S012): dates are 'DateTime'
    setTimeout(xs, 100); // #error(S001): to have it happen beside the rest, a task
}

pub fn main() void {
    numbers(1, 2.0, "3");
    files("a");
    together(&.{ 1, 2 });
}
