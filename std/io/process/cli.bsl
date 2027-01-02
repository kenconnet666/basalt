//*
命令行参数读成一个结构体（2026-12-28 自己定的）：字段就是选项，类型管怎么读，默认值管能不能不写，文档注释就是 --help 里的话。

    import std.io.process.cli;

    const Args = struct {
        pub const about = "a small note board";

        /// where to listen
        @cli.Short('p')
        port: u16 = 8080,                 // --port 80、--port=80、-p 80、-p80
        /// say less
        quiet: bool = false,              // --quiet；默认是 true 的写 --no-quiet 关掉
        /// keep only these tags
        tag: []const []const u8 = &.{},   // 能写几次：--tag a --tag b
        out_dir: ?[]const u8,             // --out-dir x；不写是 null
        /// who is asking
        @cli.Short('u')
        user: []const u8,                 // 写了 Short 的一定是选项，没有默认值就是一定要给的：-u lin、--user lin
        /// where to send it
        @cli.Named to: []const u8,        // 同上，不要单个字母的：--to x
        /// the notes file
        file: []const u8,                 // 没有默认值的按位置给，一定要有；能不写的写 @cli.Place file: ?[]const u8 = null
        more: []const []const u8,         // 最后一个是切片的收下剩的，可以一个没有
    };
    const args = cli.parse(Args);         // --help 打出用法；写错了说哪里不对，退出码 2

子命令是 union(enum)：头一个词挑哪一个变体，后面的归它的结构体；整个就是一个联合，或者当最后一个按位置的字段都行。

    const Args = struct { file: []const u8, command: union(enum) { get: struct { key: []const u8 }, stat } };

几个命令共用的选项写成一个结构体，当字段放进去就并在一起（组里的每个都要能不写；自己有 parse 的结构体是值，不是组）：

    const Folders = struct { from: []const u8 = "content", to: []const u8 = "public" };
    const Args = union(enum) { build: Folders, serve: struct { folders: Folders, port: u16 = 8000 } }; // serve --from x --port 80

值的类型：整数（0x、0b 也行）、浮点、bool、文本（要交给 C 的写 [:0]const u8）、枚举（写成员的名字）、?T、切片；别的类型自己给 pub fn parse(text: []const u8) !Self。
时长、大小有现成的：time.Duration（--every 200ms）、fmt.Bytes（--cache 64MiB）。
替别人跑程序的工具（time、docker run 这样的）：最后一个写 @cli.Rest args: []const []const u8 = &.{}，轮到它以后的词原样都归它，带 - 的也是
（rec 文件 -- git log 里紧挨着的头一个 -- 只是分开两边，不算）。
一个字母的字段就是短选项：n: u32 = 200 是 -n 200。名字里的 _ 在命令行上写 -（两种都认）。单独的 -- 以后都是按位置的；-5、-0.5 这样的数当值，不当选项。
*//

import std.core.c;
import std.core.collections.{List};
import std.core.fmt;
import std.core.fmt.{why};
import std.core.json;
import std.core.num;
import std.core.mem;
import std.core.testing;
import std.core.text.{Nearest, width};
import .index as process;
import ..index as io;
import ..path;
import ..net.{Address};

/// 选项的单个字母的写法：@cli.Short('p') 是 -p。写了它的就是选项：没有默认值的一定要给（--user <text> is required）
pub const Short = struct { key: u8 };

/// 按名字给的：@cli.Named to: []const u8 是 --to x，一定要给（没有默认值、什么也不标的是按位置给）
@also_called("Long", "Option", "Flag", "Required")
pub const Named = struct {};

/// 按位置给、又能不写的：@cli.Place file: ?[]const u8 = null 是 [file]；@cli.Place steps: []const []const u8 = &.{} 收下按位置的
/// 每一个，中间、后面照样能写选项（web api --dry）
pub const Place = struct {};

/// 轮到它以后的词原样都归它，写着 -x、--y 的也是（那是要跑的程序的选项，不是自己的）：@cli.Rest args: []const []const u8 = &.{}。
/// 前面没有按位置的时，自己的选项写在头一个词以前（time -v make -j8）
pub const Rest = struct {};

/// 哪里不对、是哪个（子）命令：read 出错时看它
pub const Trouble = struct { text: []const u8 = "", program: []const u8 = "" };

// 参数里的文字跟着程序一直在，不还
var kept: mem.Arena = undefined;

/// 这个进程的参数读成 T。--help 打出用法退出，写错了说一句退出（2）
@also_called("parse_args", "argparse", "getopt", "flags", "from_args", "parse_cli")
pub fn parse(T: type) T {
    kept = mem.Arena.init(mem.c_allocator());
    const a = kept.allocator();
    const words = process.args(a) catch |e| #panic($"can't read the command line: {e}");
    var trouble = Trouble{ .program = path.stem(words.list[0]) };
    return read(T, a, words.list[1..], &trouble) catch |e| {
        if (e == error.help) {
            io.print($"{trouble.text}");
            process.exit(0);
        }
        io.eprintln($"{trouble.program}: {trouble.text} (see '{trouble.program} --help')");
        process.exit(2);
    };
}

/// 命令写得不对，自己查出来的（两个选项不能一起写、少了一个目录）：照 parse 写错时的样子说一句，退出（2）。
/// 命令没写错、事没办成的（文件打不开、没有这个客户）用 die
@also_called("usage_error")
pub fn fail(said: fmt.Interp) noreturn {
    const program = said_by();
    io.eprint(said);
    io.eprintln($" (see '{program} --help')");
    process.exit(2);
}

/// 事没办成：说一句 "程序名: 为什么"，退出（1）。写在 catch |e| 里的，那个错误附着的话（哪一行、哪个文件）自己接在后面：
/// toml.parse(…) catch |e| cli.die($"{file}: {e}") 打的是 "jobs: jobs.toml: wrong_type: line 8: …"
@also_called("bail", "error", "quit", "abort", "exit_with", "give_up")
pub fn die(said: fmt.Interp) noreturn {
    const now = why(error.failed); // 先抄下：后面再出别的错就换掉了。这里不知道是哪个错误，只要附着的话
    const more = now.text[0..now.len];
    _ = said_by();
    const text = fmt.alloc_print(mem.c_allocator(), said); // 马上退出，不还
    io.eprintln($"{text}{if (text.contains(more)) "" else ": "}{if (text.contains(more)) "" else more}");
    process.exit(1);
}

// 先把 "程序名: " 打出来，给程序名
fn said_by() []const u8 {
    @allow(.deinit) const words = process.args(mem.c_allocator()) catch process.exit(2); // 马上就退出了
    const program = path.stem(words.list[0]);
    io.eprint($"{program}: ");
    return program;
}

/// words 读成 T（测试、自己的命令行里用）。要的内存从 a 分配，文字指着 words 里的；出错时 trouble.text 是哪里不对，
/// 写了 --help 是 error.help、trouble.text 是用法
pub fn read(T: type, a: mem.Allocator, words: []const []const u8, trouble: *Trouble) !T {
    return if (comptime #type_kind(T) == .union_) read_command(T, a, words, trouble)
        else read_fields(T, a, words, trouble);
}

// ---------------------------------------------------------------- 读

fn read_command(T: type, a: mem.Allocator, words: []const []const u8, trouble: *Trouble) !T {
    if (words.len == 0) {
        trouble.text = fmt.alloc_print(a, $"a command is missing, the commands are {names_of(T, a)}");
        return error.missing_argument;
    }
    const first = words[0];
    if (first == "--help" or first == "-h") return help(T, a, trouble);
    for f in #fields(T) {
        if (!same_name(first, f.name)) continue;
        trouble.program = fmt.alloc_print(a, $"{trouble.program} {first}");
        if (comptime f.type == void) {
            if (words.len > 1) {
                if (words[1] == "--help" or words[1] == "-h") return help(struct {}, a, trouble);
                trouble.text = fmt.alloc_print(a, $"nothing goes after '{first}', found '{words[1]}'");
                return error.too_many_arguments;
            }
            return #union_init(T, f.name);
        } else return #union_init(T, f.name, try read(f.type, a, words[1..], trouble));
    }
    var near = Nearest.to(first);
    for f in #fields(T) { near.offer(f.name); }
    trouble.text = fmt.alloc_print(
        a, $"unknown command '{first}'{did_you_mean(a, near.pick(), "")}, the commands are {names_of(T, a)}"
    );
    return error.unknown_command;
}

// 一个都没写时的样子：默认值、null、空的、false；一定要有的还没有
fn blank(T: type) T {
    var out: T = undefined;
    for f in #fields(T) {
        if (comptime f.type in .{ Place, Rest, Short, Named }) {
            const word = comptime if (f.type == Rest) "Rest"
                else if (f.type == Place) "Place"
                else if (f.type == Named) "Named"
                else "Short('x')";
            #compile_error($"cli: that's an attribute, not a type: write '@cli.{word} {f.name}: {if (f.type == Rest) "[]const []const u8" else "[]const u8"}'");
        }
        if (comptime unsaid(T, f))
            #compile_error($"cli: '{f.name}' has no default, so it's given by its place too, with nothing saying so: write '@cli.Place {f.name}: …' like the other, or '@cli.Named {f.name}: …' for --{f.name}");
        if (comptime is_many(f.type) and f.type == []#elem(f.type))
            #compile_error($"cli: '{f.name}' is a list of words, and those are only read: write its type as '[]const []const u8'");
        if (comptime #has_default(T, f.name)) #field(out, f.name) = f.default
        else if (comptime #type_kind(f.type) == .optional) #field(out, f.name) = null
        else if (comptime is_many(f.type)) #field(out, f.name) = &.{}
        else if (comptime f.type == bool) #field(out, f.name) = false
        else if (comptime is_group(f.type)) {
            for g in #fields(f.type) {
                if (comptime is_placed(f.type, g))
                    #compile_error($"cli: '{f.name}' is a group of options, and each of them can be left out: give '{g.name}' a default (a value of its own kind needs 'pub fn parse(text: []const u8) !Self')");
            }
            #field(out, f.name) = blank(f.type);
        }
    }
    return out;
}

fn read_fields(T: type, a: mem.Allocator, words: []const []const u8, trouble: *Trouble) !T {
    var out = blank(T);
    var seen = List([]const u8).init(a); // 写过了的
    defer seen.deinit();
    var place: usize = 0; // 轮到第几个按位置的
    var options = true; // -- 以后都不是选项
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (comptime rest_of(T)) |r| {
            if (place == r.place and (place > 0 or !options or !(w == "--" or is_option(w)))) {
                // rec x.cast -- git log：紧挨着的 -- 是分开两边的，不归它（要交给它一个 -- 的写两个）
                #field(out, r.name) = mem.dupe(a, []const u8, words[if (options and w == "--") i + 1 else i..]);
                break;
            }
        }
        if (options and w == "--") {
            options = false;
            continue;
        }
        if (options and is_option(w)) {
            i += try read_option(T, a, &out, &seen, words, i, trouble);
            continue;
        }
        var k: usize = 0;
        var taken = false;
        for f in #fields(T) {
            if (comptime !is_placed(T, f)) continue;
            defer k += 1;
            if (taken or k != place) continue;
            taken = true;
            seen.push(f.name);
            if (comptime #type_kind(f.type) == .union_) {
                #field(out, f.name) = try read_command(f.type, a, words[i..], trouble);
                i = words.len;
            } else if (comptime is_many(f.type)) { // 剩下的都归它，place 不动
                #field(out, f.name) = with_one(a, #field(out, f.name), try value(#elem(f.type), a, w, f.name, trouble));
            } else {
                #field(out, f.name) = try value(f.type, a, w, f.name, trouble);
                place += 1;
            }
        }
        if (!taken) {
            trouble.text = fmt.alloc_print(a, $"one too many: '{w}'{meant(T, a, w)}");
            return error.too_many_arguments;
        }
    }
    for f in #fields(T) {
        if (comptime !is_placed(T, f) or is_many(f.type) or can_miss(T, f)) continue;
        if (seen.items.contains(f.name)) continue;
        if (comptime #type_kind(f.type) == .union_) _ = try read_command(f.type, a, &.{}, trouble); // 说少了命令
        trouble.text = fmt.alloc_print(a, $"<{dashed(a, f.name)}> is missing");
        return error.missing_argument;
    }
    if (option_missing(T, a, seen.items)) |left| {
        trouble.text = fmt.alloc_print(a, $"{left} is required");
        return error.missing_argument;
    }
    return out;
}

// 一定要给又没给的选项（连同里面的组），写成 --user <text>
fn option_missing(T: type, a: mem.Allocator, seen: []const []const u8) ?[]const u8 {
    for f in #fields(T) {
        if (comptime is_group(f.type)) {
            if (option_missing(f.type, a, seen)) |left| return left;
        } else if (comptime is_required(T, f)) {
            if (!seen.contains(f.name)) return option_text(a, f.name, f.type);
        }
    }
    return null;
}

// 一个按位置的也没有、多出来一个词：多半是给哪个收文字的选项的（logs server.log，file 有默认值就成了 --file）；收好几个的更像
fn meant(T: type, a: mem.Allocator, w: []const u8) []const u8 {
    var placed = false;
    var option: []const u8 = "";
    var number: []const u8 = ""; // 给的是个数，收数的头一个选项
    for f in #fields(T) {
        if (comptime is_placed(T, f)) { placed = true; continue; }
        if (comptime f.type == []const []const u8) { option = f.name; break; }
        if (comptime f.type == []const u8 or f.type == ?[]const u8) if (option.len == 0) option = f.name;
        if (comptime #type_kind(f.type) == .int or #type_kind(f.type) == .float) {
            if (number.len == 0) { if (fmt.parse_value(f.type, w)) |_| number = f.name else |_| {} }
        }
    }
    if (number.len != 0) option = number;
    if (option.len == 0) return "";
    const name = dashed(a, option);
    return fmt.alloc_print(
        a,
        $" ({if (placed) "the rest don't go by their place" else "nothing goes by its place here"}; to give --{name} write '--{name} {w}')"
    );
}

// words[i] 是一个选项：存好，返回另外用掉了几个词（值写在后面的是 1）
fn read_option(
    T: type, a: mem.Allocator, out: *T, seen: *List([]const u8), words: []const []const u8, i: usize, trouble: *Trouble
) !usize {
    const w = words[i];
    if (w == "--help" or w == "-h") return help(T, a, trouble);
    var more: []const u8 = ""; // -vq：几个开关连着写，后面还有的
    if (try take_option(T, a, out, seen, words, i, &more, trouble)) |used| {
        if (more.len == 0) return used;
        const rest = [_][]const u8{more};
        return read_option(T, a, out, seen, &rest, 0, trouble);
    }
    const long = w.starts_with("--");
    const eq = w.index_of("=");
    const name = if (long) w[2 .. eq ?? w.len] else w[1..2];
    const given: ?[]const u8 = if (eq) |e| w[e + 1 ..] else null;
    if (long) for f in #fields(T) { // --file=x：按位置给的，不写名字
        if (comptime !is_placed(T, f)) continue;
        if (!same_name(name, f.name)) continue;
        const next = if (i + 1 < words.len and !words[i + 1].starts_with("-")) words[i + 1] else "…"; // --file x：值多半是下一个
        trouble.text = fmt.alloc_print(
            a, $"<{dashed(a, f.name)}> is given by its place, without '--{name}': write '{given ?? next}' on its own"
        );
        return error.unknown_option;
    }
    const whole = if (long) name else w[1 .. eq ?? w.len]; // -timeout 5（Go 的写法）：按整个词找
    var near = Nearest.to(whole);
    var known: []const u8 = ""; // 名字写对了，只是少一个 -（写两个 - 的写对了到不了这里）
    offer_options(T, a, whole, &near, &known);
    if (known.len == 0 and (long or whole.len > 1)) known = near.pick();
    trouble.text = fmt.alloc_print(
        a,
        $"unknown option '{if (long or known.len != 0) w[0 .. eq ?? w.len] else w[0..2]}'{did_you_mean(a, known, "--")}"
    );
    return error.unknown_option;
}

fn offer_options(T: type, a: mem.Allocator, whole: []const u8, near: *Nearest, known: *[]const u8) void {
    for f in #fields(T) {
        if (comptime is_group(f.type)) {
            offer_options(f.type, a, whole, near, known);
            continue;
        }
        if (comptime !is_named(T, f) or f.name.len < 2) continue;
        if (same_name(whole, f.name)) known.* = f.name;
        near.offer(dashed(a, f.name));
    }
}

// T 里（连同里面的组）有这个选项就存好，给另外用掉了几个词；没有是 null
fn take_option(
    T: type, a: mem.Allocator, out: *T, seen: *List([]const u8), words: []const []const u8, i: usize,
    more: *[]const u8, trouble: *Trouble
) !?usize {
    const w = words[i];
    const long = w.starts_with("--");
    const eq = w.index_of("=");
    const name = if (long) w[2 .. eq ?? w.len] else w[1..2];
    var given: ?[]const u8 = if (long) (if (eq) |e| w[e + 1 ..] else null)
        else if (w.len == 2) null
        else if (w[2] == '=') w[3..]
        else w[2..];
    for f in #fields(T) {
        if (comptime is_group(f.type)) {
            if (try take_option(f.type, a, &#field(out.*, f.name), seen, words, i, more, trouble)) |used| return used;
            continue;
        }
        if (comptime !is_named(T, f)) continue;
        const key = comptime key_of(f);
        const off = long and name.starts_with("no-") and same_name(name[3..], f.name) and comptime f.type == bool;
        if (!off and !(if (long) same_name(name, f.name) else key != 0 and name[0] == key)) continue;
        const shown = if (long) w[0 .. eq ?? w.len] else w[0..2];
        if (comptime f.type == bool) {
            seen.push(f.name);
            if (long or given == null or w[2] == '=') {
                const on = if (given) |g| try value(bool, a, g, shown, trouble) else true;
                #field(out, f.name) = on != off;
                return 0;
            }
            #field(out, f.name) = true;
            more.* = fmt.alloc_print(a, $"-{given}");
            return 0;
        } else {
            var used: usize = 0;
            if (given == null) {
                if (i + 1 == words.len) {
                    trouble.text = fmt.alloc_print(a, $"{shown} takes a value: {shown} <{kind_of(f.type, a)}>");
                    return error.missing_argument;
                }
                given = words[i + 1];
                used = 1;
            }
            if (comptime is_many(f.type)) {
                const old = if (seen.items.contains(f.name)) #field(out, f.name) else &.{}; // 写了的取代默认的那些
                #field(out, f.name) = with_one(a, old, try value(#elem(f.type), a, given, shown, trouble));
            } else #field(out, f.name) = try value(f.type, a, given, shown, trouble);
            seen.push(f.name);
            return used;
        }
    }
    return null;
}

fn value(V: type, a: mem.Allocator, text: []const u8, name: []const u8, trouble: *Trouble) !V {
    if (comptime #type_kind(V) == .optional) return try value(#elem(V), a, text, name, trouble)
    else if (comptime V == []const u8) return text
    else if (comptime V == [:0]const u8) return c.dupe_z(a, text) // 要交给 C 的
    else if (comptime #has_method(V, "parse")) {
        const got = V.parse(text);
        if (comptime #type_kind(#TypeOf(got)) == .optional) return got ?? { // 只说成不成的（io.Address.parse）
            trouble.text = fmt.alloc_print(a, $"{shown_name(a, name)}: '{text}' isn't {article(a, kind_of(V, a))}");
            return error.bad_value;
        } else return got catch |e| {
            trouble.text = fmt.alloc_print(
                a, $"{shown_name(a, name)}: '{text}' isn't {article(a, kind_of(V, a))} ({e})"
            );
            return error.bad_value;
        };
    } else {
        const got: ?V = switch (comptime #type_kind(V)) {
            .int => fmt.parse_int(V, text, 0) catch null,
            .float => fmt.parse_float(V, text) catch null,
            .decimal => fmt.parse_decimal(V, text) catch null,
            .bool => truth(text),
            .enum_ => member(V, text),
            else => #compile_error(
                $"cli: a {#type_name(V)} can't be read from the command line: give it 'pub fn parse(text: []const u8) !Self'"
            ),
        };
        if (got) |v| return v;
        trouble.text = fmt.alloc_print(a, $"{shown_name(a, name)} takes {range_of(V, a)}, not '{text}'");
        return error.bad_value;
    }
}

// a Port、an Address
fn article(a: mem.Allocator, kind: []const u8) []const u8 {
    const vowel = kind.len != 0 and kind[0] in .{ 'A', 'E', 'I', 'O', 'U', 'a', 'e', 'i', 'o', 'u' };
    return fmt.alloc_print(a, $"{if (vowel) "an" else "a"} {kind}");
}

fn truth(text: []const u8) ?bool {
    if (text in .{ "true", "yes", "on", "1" }) return true;
    return if (text in .{ "false", "no", "off", "0" }) false else null;
}

fn member(E: type, text: []const u8) ?E {
    for f in #fields(E) { if (same_name(text, f.name)) return #field(E, f.name); }
    return null;
}

// ---------------------------------------------------------------- 名字

// 短写法是哪个字母：写了 @Short 的，或者名字就一个字母；没有是 0
fn key_of(comptime f: #StructField) u8 {
    return if (#attr(f, Short)) |s| s.key else if (f.name.len == 1) f.name[0] else 0;
}

const RestField = struct { name: []const u8, place: usize };

// 写着 @cli.Rest 的那个：叫什么、是第几个按位置的
fn rest_of(T: type) ?RestField {
    var place: usize = 0;
    for f in #fields(T) {
        if (comptime #attr(f, Rest) != null) {
            if (comptime f.type != []const []const u8 and f.type != [][]const u8)
                #compile_error($"cli: '{f.name}' takes the words as they are: '@cli.Rest {f.name}: []const []const u8 = &.{{}}'");
            if (comptime #fields(T)[^1].name != f.name) // 后面的选项写在它后面就轮不到了（2027-01-02 自己就这么写错过）
                #compile_error($"cli: '{f.name}' takes every word after it as it is, options too, so it goes last; to gather the plain words and still see the options, write '@cli.Place {f.name}: []const []const u8 = &.{{}}'");
            return .{ .name = f.name, .place };
        }
        if (is_placed(T, f)) place += 1;
    }
    return null;
}

// 不带默认值、又不是 ?T 的按位置给，写了 @Place、@Rest 的也是；别的、写了 @Short 的是选项
fn is_named(T: type, comptime f: #StructField) bool {
    return #attr(f, Place) == null
        and #attr(f, Rest) == null
        and !is_group(f.type)
        and (can_miss(T, f) or f.type == bool or #attr(f, Short) != null or #attr(f, Named) != null);
}

// 一定要给的里头有的标了 @Place、这个什么也没标：多半以为不标的就是 --名字（2027-01-01 自己就这么写错过），问清楚
fn unsaid(T: type, comptime f: #StructField) bool {
    if (!is_placed(T, f) or is_many(f.type) or #attr(f, Place) != null or #attr(f, Rest) != null) return false;
    for g in #fields(T) { if (#attr(g, Place) != null and !can_miss(T, g) and !is_many(g.type)) return true; }
    return false;
}

fn is_required(T: type, comptime f: #StructField) bool {
    return is_named(T, f) and !can_miss(T, f) and f.type != bool and !is_many(f.type);
}

fn is_placed(T: type, comptime f: #StructField) bool {
    return !is_named(T, f) and !is_group(f.type);
}

// 类型是结构体、自己不会从一个词读出来的：一组选项，并进这个命令
fn is_group(F: type) bool {
    return #type_kind(F) == .struct_ and !#has_method(F, "parse");
}

fn can_miss(T: type, comptime f: #StructField) bool {
    return #has_default(T, f.name) or #type_kind(f.type) == .optional;
}

fn is_many(F: type) bool {
    return #type_kind(F) == .slice and F != []const u8 and F != [:0]const u8;
}

fn is_option(w: []const u8) bool {
    return w.len > 1 and w[0] == '-' and !(w[1] >= '0' and w[1] <= '9') and w[1] != '.';
}

// 命令行上的 out-dir、out_dir 都是字段 out_dir
fn same_name(word: []const u8, field0: []const u8) bool {
    const field = json.outer_name(field0);
    if (word.len != field.len) return false;
    for x, y in word, field { if (x != y and !(x == '-' and y == '_')) return false; }
    return true;
}

fn dashed(a: mem.Allocator, name: []const u8) []const u8 {
    const out = mem.dupe(a, u8, json.outer_name(name)); // var_ 是 --var
    for *ch in out { if (ch.* == '_') ch.* = '-'; }
    return out;
}

fn shown_name(a: mem.Allocator, name: []const u8) []const u8 {
    return if (name.starts_with("-")) name else fmt.alloc_print(a, $"<{dashed(a, name)}>");
}

fn did_you_mean(a: mem.Allocator, best: []const u8, lead: []const u8) []const u8 {
    return if (best.len == 0) "" else fmt.alloc_print(a, $" (did you mean '{lead}{dashed(a, best)}'?)");
}

fn names_of(T: type, a: mem.Allocator) []const u8 {
    var out = List(u8).init(a);
    for f, i in #fields(T), [0..) { out.print($"{if (i == 0) "" else ", "}{dashed(a, f.name)}"); }
    return out.to_owned_slice();
}

// 用法里占位的字
fn kind_of(V: type, a: mem.Allocator) []const u8 {
    if (comptime V == []const u8 or V == [:0]const u8) return "text"
    else if (comptime #type_kind(V) == .optional or #type_kind(V) == .slice) return kind_of(#elem(V), a)
    else if (comptime #type_kind(V) in .{ .int, .float, .decimal }) return "number"
    else if (comptime #type_kind(V) == .enum_) {
        var out = List(u8).init(a);
        for f, i in #fields(V), [0..) { out.print($"{if (i == 0) "" else "|"}{dashed(a, f.name)}"); }
        return out.to_owned_slice();
    } else return comptime short_name(#type_name(V));
}

fn short_name(name: []const u8) []const u8 {
    return if (name.last_index_of(".")) |i| name[i + 1 ..] else name;
}

fn range_of(V: type, a: mem.Allocator) []const u8 {
    if (comptime #type_kind(V) == .int)
        return fmt.alloc_print(a, $"a whole number from {num.min_of(V)} to {num.max_of(V)}")
    else if (comptime #type_kind(V) in .{ .float, .decimal }) return "a number"
    else if (comptime V == bool) return "yes or no"
    else return fmt.alloc_print(a, $"one of {names_of(V, a)}");
}

fn with_one(a: mem.Allocator, old: []const $E, one: E) []const E {
    const out = mem.alloc(a, E, old.len + 1);
    mem.copy(out, old);
    out[old.len] = one;
    return out;
}

// ---------------------------------------------------------------- 用法

fn help(T: type, a: mem.Allocator, trouble: *Trouble) anyerror {
    trouble.text = usage(T, a, trouble.program);
    return error.help;
}

const Row = struct { left: []const u8, right: []const u8 };

/// --help 打的那一段
pub fn usage(T: type, a: mem.Allocator, program: []const u8) []const u8 {
    var out = List(u8).init(a);
    var places = List(Row).init(a);
    defer places.deinit();
    var options = List(Row).init(a);
    defer options.deinit();
    out.print($"usage: {program}");
    if (comptime #type_kind(T) == .union_) out.print($" <command> …")
    else {
        option_rows(T, a, &options);
        show_required(T, a, &out);
        for f in #fields(T) {
            if (comptime is_placed(T, f)) places.push(.{
                .left = place_text(f.type, a, f.name, comptime can_miss(T, f)),
                .right = one_line(a, f.doc)
            });
        }
        if (options.len() > 0) out.print($" [options]");
        for p in places.items { out.print($" {p.left}"); }
    }
    out.print($"\n");
    if (comptime #has_decl(T, "about")) out.print($"{T.about}\n");
    if (comptime #type_kind(T) == .union_) commands(T, a, &out)
    else {
        rows(&out, "", places.items);
        for f in #fields(T) { if (comptime #type_kind(f.type) == .union_) commands(f.type, a, &out); }
        options.push(.{ .left = "-h, --help", .right = "show this" });
        rows(&out, "options:", options.items);
    }
    return out.to_owned_slice();
}

// 一定要给的写在用法那一行里
fn show_required(T: type, a: mem.Allocator, out: *List(u8)) void {
    for f in #fields(T) {
        if (comptime is_group(f.type)) show_required(f.type, a, out)
        else if (comptime is_required(T, f)) out.print($" {option_text(a, f.name, f.type)}");
    }
}

fn option_text(a: mem.Allocator, name: []const u8, F: type) []const u8 {
    return fmt.alloc_print(a, $"{if (name.len == 1) "-" else "--"}{dashed(a, name)} <{kind_of(F, a)}>");
}

fn option_rows(T: type, a: mem.Allocator, options: *List(Row)) void {
    for f in #fields(T) {
        if (comptime is_group(f.type)) option_rows(f.type, a, options)
        else if (comptime is_named(T, f)) options.push(option_row(
            T, f.name, f.type, a, f.doc, comptime key_of(f),
            comptime if (#has_default(T, f.name)) (f.default as ?f.type) else null
        ));
    }
}

fn commands(T: type, a: mem.Allocator, out: *List(u8)) void {
    var list = List(Row).init(a);
    defer list.deinit();
    for f in #fields(T) {
        var left = List(u8).init(a);
        left.print($"{dashed(a, f.name)}");
        if (comptime #type_kind(f.type) == .struct_) {
            for g in #fields(f.type) {
                if (comptime is_placed(f.type, g))
                    left.print($" {place_text(g.type, a, g.name, comptime can_miss(f.type, g))}");
            }
        }
        list.push(.{ .left = left.to_owned_slice(), .right = one_line(a, f.doc) });
    }
    rows(out, "commands:", list.items);
}

fn place_text(F: type, a: mem.Allocator, name: []const u8, can_be_left_out: bool) []const u8 {
    if (comptime #type_kind(F) == .union_) return "<command> …"
    else return if (comptime is_many(F)) fmt.alloc_print(a, $"[{dashed(a, name)}…]")
        else if (can_be_left_out) fmt.alloc_print(a, $"[{dashed(a, name)}]")
        else fmt.alloc_print(a, $"<{dashed(a, name)}>");
}

fn option_row(
    T: type, comptime name: []const u8, F: type, a: mem.Allocator, doc: []const u8, key: u8, usual: ?F
) Row {
    var left = List(u8).init(a);
    const short = comptime name.len == 1 and !(F == bool); // -n 不再写一遍 --n；开关还要写 --no-x
    if (key != 0) left.print($"-{key:c}{if (short) " " else ", "}") else left.print($"    ");
    var right = List(u8).init(a);
    right.print($"{one_line(a, doc)}");
    if (comptime F == bool) {
        left.print($"--{if (usual ?? false) "no-" else ""}{dashed(a, name)}");
    } else {
        if (!short) left.print($"--{dashed(a, name)} ");
        left.print($"<{kind_of(F, a)}>{if (comptime is_many(F)) " …" else ""}");
        if (comptime is_many(F) or #type_kind(F) == .optional) {}
        else if (usual) |v| {
            const said = shown_default(F, a, v);
            if (said.len != 0) right.print($"{if (doc.len == 0) "" else " "}({said})");
        }
    }
    return .{ .left = left.to_owned_slice(), .right = right.to_owned_slice() };
}

fn shown_default(F: type, a: mem.Allocator, v: F) []const u8 {
    if (comptime F == []const u8) return v
    else if (comptime #type_kind(F) == .enum_) return dashed(a, #tag_name(v))
    else if (comptime #type_kind(F) in .{ .int, .float, .decimal }
        or #has_method(F, "parse") and #has_method(F, "format")) return fmt.alloc_print(a, $"{v}") // 时长、日期这种
    else return "";
}

fn one_line(a: mem.Allocator, doc: []const u8) []const u8 {
    const out = mem.dupe(a, u8, doc.trim());
    for *ch in out { if (ch.* == '\n') ch.* = ' '; }
    return out;
}

// 两栏：左边对齐到最宽的那个（太宽的另起一行）
fn rows(out: *List(u8), title: []const u8, list: []const Row) void {
    if (list.len == 0) return;
    out.print($"\n");
    if (title.len != 0) out.print($"{title}\n");
    var wide: usize = 0;
    for r in list { if (width(r.left) <= 32) wide = #max(wide, width(r.left)); }
    for r in list {
        out.print($"  {r.left}");
        if (r.right.len != 0) {
            if (width(r.left) > wide) out.print($"\n  {fmt.repeated(" ", wide)}")
            else out.print($"{fmt.repeated(" ", wide - width(r.left))}");
            out.print($"   {r.right}");
        }
        out.print($"\n");
    }
}

// ---------------------------------------------------------------- 测试

const Level = enum { low, very_high };

const Demo = struct {
    pub const about = "reads notes";

    /// where to listen
    @Short(.{ .key = 'p' })
    port: u16 = 8080,
    @Short(.{ .key = 'v' })
    verbose: bool = false,
    @Short(.{ .key = 'q' })
    quiet: bool = false,
    color: bool = true,
    /// how hard to try
    level: Level = .low,
    ratio: f32 = 0.5,
    tag: []const []const u8 = &.{},
    out_dir: ?[]const u8,
    /// the notes file
    file: []const u8,
    more: []const i32,
};

test "命令行：选项的几种写法、按位置的、剩下的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var t = Trouble{ .program = "demo" };
    const x = try read(
        Demo,
        a,
        &.{
            "-p", "80", "notes.txt", "--level=very-high", "--no-color", "--tag", "a", "--tag=b", "-vq", "-5",
            "--out-dir", "x", "--", "7"
        },
        &t
    );
    try #expect(x.port == 80 and x.level == .very_high and !x.color and x.verbose and x.quiet);
    try #expect(x.tag.len == 2 and x.tag[1] == "b" and x.out_dir.! == "x" and x.file == "notes.txt");
    try #expect(x.more.len == 2 and x.more[0] == -5 and x.more[1] == 7 and x.ratio == 0.5);
    const y = try read(Demo, a, &.{ "-p9000", "f" }, &t);
    try #expect(y.port == 9000 and y.out_dir == null and y.color and y.more.len == 0);
}

test "命令行：按位置给、能不写的（@Place）；一个按位置的也没有时说写成哪个选项" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var t = Trouble{ .program = "logs" };
    const Logs = struct { @Place file: ?[]const u8 = null, @Place rows: u32 = 20, find: []const u8 = "" };
    const x = try read(Logs, a, &.{ "a.log", "--find", "x" }, &t);
    try #expect(x.file.! == "a.log" and x.rows == 20 and x.find == "x");
    try #expect((try read(Logs, a, &.{}, &t)).file == null and (try read(Logs, a, &.{ "a", "7" }, &t)).rows == 7);
    try #expect(usage(Logs, a, "logs").starts_with("usage: logs [options] [file] [rows]\n"));
    const Only = struct { stats: bool = false, file: ?[]const u8 = null };
    try #expect_error(error.too_many_arguments, read(Only, a, &.{"a.log"}, &t));
    try #expect(t.text == "one too many: 'a.log' (nothing goes by its place here; to give --file write '--file a.log')");
    const Bills = struct { file: []const u8, out: []const u8 = "out" }; // out 有默认值，要写名字
    try #expect_error(error.too_many_arguments, read(Bills, a, &.{ "a.csv", "here" }, &t));
    try #expect(t.text == "one too many: 'here' (the rest don't go by their place; to give --out write '--out here')");
    const Bench = struct { count: u32 = 100, out: []const u8 = "-" };
    try #expect_error(error.too_many_arguments, read(Bench, a, &.{"5000"}, &t));
    try #expect(t.text == "one too many: '5000' (nothing goes by its place here; to give --count write '--count 5000')");
    const Make = struct { file: []const u8 = "mk.txt", targets: []const []const u8 = &.{} };
    try #expect_error(error.too_many_arguments, read(Make, a, &.{"app"}, &t));
    try #expect(t.text.ends_with("write '--targets app')"));
}

test "命令行：撞关键字加了 _ 的字段，选项里没有那个 _" {
    const T = struct { type_: []const u8 = "x", var_: []const []const u8 = &.{} };
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var t = Trouble{ .program = "demo" };
    const x = try read(T, arena.allocator(), &.{ "--type=a", "--var", "k=v" }, &t);
    try #expect(x.type_ == "a" and x.var_.len == 1 and x.var_[0] == "k=v");
    try #expect(usage(T, arena.allocator(), "demo").contains("--var <text>"));
}

test "命令行：写错了说清楚" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var t = Trouble{ .program = "demo" };
    try #expect_error(error.unknown_option, read(Demo, a, &.{ "--prot", "80" }, &t));
    try #expect(t.text == "unknown option '--prot' (did you mean '--port'?)");
    try #expect_error(error.unknown_option, read(Demo, a, &.{"--file=notes.txt"}, &t));
    try #expect(t.text == "<file> is given by its place, without '--file': write 'notes.txt' on its own");
    try #expect_error(error.unknown_option, read(Demo, a, &.{ "--file", "notes.txt" }, &t));
    try #expect(t.text == "<file> is given by its place, without '--file': write 'notes.txt' on its own");
    try #expect_error(error.bad_value, read(Demo, a, &.{ "--port", "99999", "f" }, &t));
    try #expect(t.text == "--port takes a whole number from 0 to 65535, not '99999'");
    try #expect_error(error.missing_argument, read(Demo, a, &.{"--quiet"}, &t));
    try #expect(t.text == "<file> is missing");
    try #expect_error(error.missing_argument, read(Demo, a, &.{ "f", "--port" }, &t));
    try #expect(t.text == "--port takes a value: --port <number>");
    try #expect_error(error.bad_value, read(Demo, a, &.{ "f", "seven" }, &t));
    try #expect_error(error.help, read(Demo, a, &.{"--help"}, &t));
    try #expect(t.text.contains("usage: demo [options] <file> [more…]\nreads notes\n"));
    try #expect(t.text.contains("  -p, --port <number>"));
    try #expect(t.text.contains("where to listen (8080)"));
    try #expect(t.text.contains("--no-color"));
}

const Get = struct { key: []const u8 };

const Tool = struct {
    file: []const u8,
    command: union(enum) {
        /// print one value
        get: Get,
        put: struct { key: []const u8, value: []const u8, force: bool = false },
        stat,
    },
};

test "命令行：子命令" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var t = Trouble{ .program = "kv" };
    const x = try read(Tool, a, &.{ "a.db", "put", "k", "--force", "v" }, &t);
    try #expect(x.command.put.key == "k" and x.command.put.value == "v" and x.command.put.force);
    try #expect((try read(Tool, a, &.{ "a.db", "stat" }, &t)).command is .stat);
    t = .{ .program = "kv" };
    try #expect_error(error.unknown_command, read(Tool, a, &.{ "a.db", "gte" }, &t));
    try #expect(t.text == "unknown command 'gte' (did you mean 'get'?), the commands are get, put, stat");
    try #expect_error(error.missing_argument, read(Tool, a, &.{ "a.db", "get" }, &t));
    try #expect(t.program == "kv get" and t.text == "<key> is missing");
    t = .{ .program = "kv" };
    try #expect_error(error.missing_argument, read(Tool, a, &.{"a.db"}, &t));
    try #expect_error(error.help, read(Tool, a, &.{"--help"}, &t));
    try #expect(t.text.contains("  get <key>") and t.text.contains("print one value"));
}

test "cli：一个字母的字段就是短选项；单横杠写整个名字的，说该写哪个" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Load = struct { url: []const u8, n: u32 = 200, timeout: u32 = 10, k: bool = false };
    var t = Trouble{};
    const x = try read(Load, a, &.{ "u", "-n", "5", "-k", "--n=6", "-n7" }, &t);
    try #expect(x.n == 7 and x.k and x.url == "u");
    try #expect_error(error.unknown_option, read(Load, a, &.{ "-timeout", "5", "u" }, &t));
    try #expect(t.text == "unknown option '-timeout' (did you mean '--timeout'?)");
    const said = usage(Load, a, "load");
    try #expect(said.contains("  -n <number>")
        and !said.contains("--n ")
        and said.contains("      --timeout <number>"));
}

test "cli：几个按位置的（@Place 一个切片）中间照样能写选项；属性和字段同一行时，说明不串到下一个字段" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Deploy = struct {
        /// only these steps
        @Place only: []const []const u8 = &.{},
        file: []const u8 = "deploy.toml",
        dry: bool = false,
    };
    var t = Trouble{};
    const got = try read(Deploy, a, &.{ "web", "--file", "x.toml", "api", "--dry" }, &t);
    try #expect(got.only.len == 2 and got.only[1] == "api" and got.dry and got.file == "x.toml");
    const said = usage(Deploy, a, "deploy");
    try #expect(said.count("only these steps") == 1 and said.contains("--file <text>   (deploy.toml)"));
}

test "cli：@cli.Rest 收下后面所有的词，带 - 的也是" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var t = Trouble{};
    const Run = struct { file: []const u8, info: bool = false, @Rest args: []const []const u8 = &.{} };
    const x = try read(Run, a, &.{ "--info", "a.wasm", "--info", "-n", "5", "--", "b" }, &t);
    try #expect(x.info and x.file == "a.wasm" and x.args.len == 5 and x.args[0] == "--info" and x.args[3] == "--");
    const split = try read(Run, a, &.{ "a.wasm", "--", "-n", "--" }, &t); // 紧挨着的 -- 只是分开
    try #expect(split.args.len == 2 and split.args[0] == "-n" and split.args[1] == "--");
    const y = try read(Run, a, &.{"a.wasm"}, &t);
    try #expect(!y.info and y.args.len == 0);
    const Timed = struct { v: bool = false, @Rest command: []const []const u8 };
    const z = try read(Timed, a, &.{ "-v", "make", "-j8", "-v" }, &t);
    try #expect(z.v and z.command.len == 3 and z.command[0] == "make" and z.command[2] == "-v");
    const w = try read(Timed, a, &.{ "--", "-x" }, &t);
    try #expect(!w.v and w.command.len == 1 and w.command[0] == "-x");
    try #expect(usage(Run, a, "wasm").starts_with("usage: wasm [options] <file> [args…]\n"));
}

test "cli：几个命令共用的一组选项，当字段放进去就并在一起；没写默认值的开关是 false" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Folders = struct {
        /// where they come from
        from: []const u8 = "content",
        @Short(.{ .key = 'x' })
        skip: []const []const u8 = &.{"tmp"},
        dry: bool,
    };
    const Site = union(enum) {
        build: Folders,
        serve: struct { folders: Folders, @Short(.{ .key = 'p' }) port: u16 = 8000, quiet: bool }
    };
    var t = Trouble{ .program = "site" };
    const one = try read(Site, a, &.{ "serve", "--from", "docs", "-x", "a", "-xb", "-p", "80", "--dry" }, &t);
    try #expect(one.serve.folders.from == "docs"
        and one.serve.port == 80
        and one.serve.folders.dry
        and !one.serve.quiet);
    try #expect(one.serve.folders.skip.len == 2 and one.serve.folders.skip[1] == "b");
    const two = try read(Site, a, &.{"build"}, &t);
    try #expect(two.build.from == "content" and two.build.skip[0] == "tmp" and !two.build.dry);
    try #expect_error(error.help, read(Site, a, &.{ "serve", "--help" }, &t));
    try #expect(t.text.contains("--from <text>")
        and t.text.contains("where they come from (content)")
        and t.text.contains("-p, --port"));
    try #expect_error(error.unknown_option, read(Site, a, &.{ "serve", "--form", "x" }, &t));
    try #expect(t.text.contains("did you mean '--from'?"));
}

test "cli：值自己的 parse 给可空值的也读（io.Address）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Args = struct { listen: Address = comptime .localhost(80), peers: []const Address = &.{} };
    var t = Trouble{ .program = "node" };
    const got = try read(Args, a, &.{ "--listen", "0.0.0.0:9000", "--peers", "[::1]:1", "--peers=10.0.0.2:2" }, &t);
    try #expect(got.listen.port == 9000 and got.peers.len == 2 and got.peers[0].v6 and got.peers[1].port == 2);
    try #expect_error(error.bad_value, read(Args, a, &.{ "--listen", "here" }, &t));
    try #expect(t.text == "--listen: 'here' isn't an Address");
}

test "cli：@Named 是一定要给的选项，不用单个字母" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Args = struct { @Place file: []const u8, @Named tracker: []const u8, @Named parts: u32, piece: u32 = 256 };
    var t = Trouble{ .program = "make" };
    const got = try read(Args, a, &.{ "a.bin", "--tracker", "http://x", "--parts=3" }, &t);
    try #expect(got.file == "a.bin" and got.tracker == "http://x" and got.parts == 3);
    try #expect_error(error.missing_argument, read(Args, a, &.{ "a.bin", "--parts", "3" }, &t));
    try #expect(t.text == "--tracker <text> is required");
    try #expect(usage(Args, a, "make").starts_with("usage: make --tracker <text> --parts <number> [options] <file>\n"));
}

test "cli：写了 @Short、没有默认值的是一定要给的选项（组里的也是）；十进制的金额" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const Login = struct { @Short(.{ .key = 'u' }) user: []const u8, realm: []const u8 = "home" };
    const Args = struct { site: []const u8, login: Login, @Short(.{ .key = 'm' }) most: d128, dry: bool };
    var t = Trouble{ .program = "orders" };
    const got = try read(Args, a, &.{ "http://x", "-u", "lin", "--most=12.50" }, &t);
    try #expect(got.site == "http://x" and got.login.user == "lin" and got.most == 12.50);
    try #expect_error(error.missing_argument, read(Args, a, &.{ "http://x", "-m", "3" }, &t));
    try #expect(t.text == "--user <text> is required");
    try #expect_error(error.missing_argument, read(Args, a, &.{ "-u", "lin", "-m", "3" }, &t));
    try #expect(t.text == "<site> is missing");
    try #expect_error(error.bad_value, read(Args, a, &.{ "x", "-u", "lin", "-m", "¥3" }, &t));
    try #expect(t.text == "-m takes a number, not '¥3'");
    try #expect(usage(Args, a, "orders").starts_with("usage: orders --user <text> --most <number> [options] <site>\n"));
}
