//*
没人实例化的泛型、走不到的分支里报的错，哪些留下（LSP、basalt check）；还有试着解析时退掉、以后不会再报的那种。

泛型的体只在实例里查；没人用的按占位的类型参数查一遍（code_index.bsl 的 instantiate_unused），那里面的错大多是猜错了 T 的样子，
不能报。但有的错跟 T 是什么没关系：不认识的名字，两个写死的类型对不上，写死的类型没有这个成员——以前要等到有人用它才报出来，
写一个新的泛型组件时编辑器里一直是干净的（2026-12-25，自己定的）。留下的是：
  看写法就知道的（lexical）：不认识的名字、重名、break 不在循环里——换什么 T 都一样；
  看类型的（typed）：类型对不上、没有这个成员、实参个数不对、改了 const、不是 pub……这个函数的编译期参数全是占位的类型（没有猜的数、布尔、
  枚举，那些会让人走进不该走的分支），报错里又没提到占位的类型。“[]const T 没有 leng”算数：切片、Box(T) 有哪些成员跟 T 是什么无关，
  只有 T 自己（和指着它的）有什么才不知道。
宁可少报：拿不准的都丢掉，用它的时候照样报。
*//
import std.core.text.ascii;
import .checker;
import .checker.{World};
import .code_index;
import .hir;

const lexical = [_][]const u8{ "S001", "S003", "S013" };
const typed = [_][]const u8{ "S002", "S008", "S009", "S010", "S012", "S017" };

/// 刚查完 func（占位的那几轮里）：first 以后报的、看类型的错挑出来留着
pub fn keep(w: *World, func: *const hir.Function, first: usize) void {
    if (!only_guessed_types(func)) return;
    for d in w.diags.items[first..] {
        if (!one_of(&typed, d.code)) continue;
        // 重载的运算符收不收得下，看的是 T 那一份（Complex(T) * 0.5 的字面量落在 T 上）：整句都看
        const said = if (d.code == "S012" and !d.message.contains("'operator")) holder(d.message) else d.message;
        if (!mentions_guess(w, said)) hold(w, &d);
    }
}

// “X has no field 'x'” 里要看的那一段：X 是 T、*const T 时就是它；是装着 T 的（[]const T、Box(T)）时没有要看的
fn holder(message: []const u8) []const u8 {
    const end = message.index_of(" has no ") ?? return message;
    var t = message[0..end];
    while (t.strip_prefix("*")) |inner| t = inner.strip_prefix("const ") ?? inner;
    for ch in t { if (!ascii.is_ident(ch) and ch != '?' and ch != '.') return ""; }
    return t;
}

/// 几轮都查完了：first 以后看写法就知道的错留着（签名里的也要，所以不在上面收）
pub fn keep_names(w: *World, first: usize) void {
    for d in w.diags.items[first..] { if (one_of(&lexical, d.code)) hold(w, &d); }
}

/// 类型函数造出了类型、体里却报过错（first 以后的）：头一次可能是在试着解析（推断泛型参数的类型），报的错会被退掉，
/// 而实例缓存着、以后不再重造——另留一份，最后没报出来的补上（2026-12-25：fn at(xs: []const $T, comptime key: Field(T)) 时
/// Field 体里写错了一直不报）
pub fn keep_made(w: *World, first: usize) void {
    if (w.guessing or w.shadowing != 0) return; // 类型参数是猜的、走不到的分支里的：本来就不算
    for d in w.diags.items[first..] { if (d.severity == .error_) w.sure.push(w.a, d); }
}

fn one_of(codes: []const []const u8, code: []const u8) bool {
    for c in codes { if (c == code) return true; }
    return false;
}

/// 留着的报出来（占位实例自己报的那些已经丢掉了）；同一处报过的不重复
pub fn report(w: *World) void {
    w.sure.items.sort_by(|x, y| => if (x.span.unit == y.span.unit) x.span.begin < y.span.begin
        else x.span.unit < y.span.unit);
    for d in w.sure.items {
        var seen = false;
        for x in w.diags.items {
            seen = seen or (x.span.unit == d.span.unit and x.span.begin == d.span.begin and x.code == d.code);
        }
        if (seen) continue;
        w.diags.push(w.a, d);
        w.errors += 1;
    }
    w.sure.clear();
}

fn hold(w: *World, d: *const checker.Diag) void {
    if (d.severity != .error_ or d.span.unit == checker.no_unit) return;
    if (w.prog.units.items[d.span.unit as usize].lazy) return; // 依赖包里的不是这里要改的
    var x = d.*;
    x.notes = .{}; // “在哪个实例里”：实例是造的，说了没用
    w.sure.push(w.a, x);
}

// 单独一个问号（“不知道”的那个类型）：不是 ?u32 的那个，也不是句子末尾的（did you mean 'x'?）
fn lone(s: []const u8, i: usize) bool {
    const next = if (i + 1 < s.len) s[i + 1] else ' ';
    if (ascii.is_ident(next) or next == '*' or next == '[') return false;
    return i == 0 or s[i - 1] != '\'' or next == '\'';
}

// 编译期参数都是占位的类型：没有一个是真的类型（那是某个实例的事）、猜出来的数
fn only_guessed_types(func: *const hir.Function) bool {
    const env = func.env ?? return false;
    for *x in env.items {
        if (x.value is .ty t and code_index.placeholder_named(t)) continue;
        return false;
    }
    return env.items.len != 0;
}

// 说法里提到占位的类型：一个词就是它的名字（[]const T），或者“不知道”的那个问号
fn mentions_guess(w: *const World, s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (!ascii.is_ident(s[i])) {
            if (s[i] == '?' and lone(s, i)) return true;
            i += 1;
            continue;
        }
        const from = i;
        while (i < s.len and ascii.is_ident(s[i])) i += 1;
        if (w.guess_names.contains(s[from..i])) return true;
    }
    return false;
}
