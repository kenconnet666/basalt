// #release
// #output: 1
// #output: 2
// #output: 1
// #output: 6765
// #output: ababababab
// #output: 2
// #output: 1
// #output: true
// #output: outside
// #output: changed
// #output: 0.30000000000000004
// #output: 42
// #output: <fn fib>
// #output: Operands must be two numbers or two strings.
// #output: [line 1] in f
// #output: [line 2] in g
// #output: [line 3] in script
// #output: run: runtime_error
// #output: [line 1] Error at '=': Expect variable name.
// #output: compile: compile_error
// 一个完整的小程序当用例（2026-12-30）：Lox（Crafting Interpreters 的那门小语言）的扫描、编译成字节码、栈式虚拟机。
// 带函数、闭包、字符串，没有类。联合、[*]T 的加减、指来指去的结构体、深的递归都用得满
import std.core.collections.{HashMap, List};
import std.core.fmt;
import std.core.mem;
import std.core.text.{ascii};
import std.heap;
import std.io;

// ---------------------------------------------------------------- 扫描

const Kind = enum {
    left_paren, right_paren, left_brace, right_brace, comma, minus, plus, semicolon, slash, star, percent,
    bang, bang_equal, equal, equal_equal, greater, greater_equal, less, less_equal,
    identifier, string, number,
    and_, else_, false_, fun, for_, if_, nil, or_, print, return_, true_, var_, while_,
    eof
};

const Token = struct { kind: Kind, text: []const u8, line: u32 };

const keywords = [_].{ []const u8, Kind }{
    .{ "and", .and_ }, .{ "else", .else_ }, .{ "false", .false_ }, .{ "fun", .fun }, .{ "for", .for_ }, .{ "if", .if_ },
    .{ "nil", .nil }, .{ "or", .or_ }, .{ "print", .print }, .{ "return", .return_ }, .{ "true", .true_ }, .{ "var", .var_ },
    .{ "while", .while_ }
};

const Scanner = struct {
    source: []const u8,
    start: usize = 0,
    at: usize = 0,
    line: u32 = 1,

    fn peek(self: *const Scanner) u8 { return if (self.at < self.source.len) self.source[self.at] else 0; }

    fn take(self: *Scanner, c: u8) bool {
        if (self.peek() != c) return false;
        self.at += 1;
        return true;
    }

    fn token(self: *const Scanner, kind: Kind) Token {
        return .{ .kind, .text = self.source[self.start..self.at], .line = self.line };
    }

    fn next(self: *Scanner) !Token {
        while (true) {
            switch (self.peek()) {
                ' ', '\t', '\r' => self.at += 1,
                '\n' => { self.line += 1; self.at += 1; },
                '/' => {
                    if (!self.source[self.at..].starts_with("//")) break;
                    while (self.at < self.source.len and self.peek() != '\n') self.at += 1;
                },
                else => break
            }
        }
        self.start = self.at;
        if (self.at == self.source.len) return self.token(.eof);
        const c = self.source[self.at];
        self.at += 1;
        return switch (c) {
            '(' => self.token(.left_paren), ')' => self.token(.right_paren), '{' => self.token(.left_brace), '}' => self.token(.right_brace),
            ',' => self.token(.comma), '-' => self.token(.minus), '+' => self.token(.plus), ';' => self.token(.semicolon),
            '/' => self.token(.slash), '*' => self.token(.star), '%' => self.token(.percent),
            '!' => self.token(if (self.take('=')) .bang_equal else .bang),
            '=' => self.token(if (self.take('=')) .equal_equal else .equal),
            '<' => self.token(if (self.take('=')) .less_equal else .less),
            '>' => self.token(if (self.take('=')) .greater_equal else .greater),
            '"' => {
                while (self.at < self.source.len and self.peek() != '"') {
                    if (self.peek() == '\n') self.line += 1;
                    self.at += 1;
                }
                if (!self.take('"')) return error.unterminated_string;
                return self.token(.string);
            },
            in ['0'..'9'] => {
                while (ascii.is_digit(self.peek())) self.at += 1;
                if (self.peek() == '.' and self.at + 1 < self.source.len and ascii.is_digit(self.source[self.at + 1])) {
                    self.at += 1;
                    while (ascii.is_digit(self.peek())) self.at += 1;
                }
                return self.token(.number);
            },
            in ['a'..'z'], in ['A'..'Z'], '_' => {
                while (ascii.is_alnum(self.peek()) or self.peek() == '_') self.at += 1;
                const t = self.token(.identifier);
                for k in keywords { if (k.0 == t.text) return self.token(k.1); }
                return t;
            },
            else => error.unexpected_character
        };
    }
};

// ---------------------------------------------------------------- 值和字节码

const Value = union(enum) {
    nil,
    boolean: bool,
    number: f64,
    string: []const u8,
    function: *Function,
    closure: *Closure,
    native: *const fn ([]Value) Value,

    fn truthy(self: Value) bool {
        return switch (self) { .nil => false, .boolean => |b| b, else => true };
    }

    fn equals(a: Value, b: Value) bool {
        return switch (a) {
            .nil => b == .nil,
            .boolean => |x| b is .boolean y and x == y,
            .number => |x| b is .number y and x == y,
            .string => |x| b is .string y and x == y,
            .closure => |x| b is .closure y and x == y,
            else => false
        };
    }

    pub fn format(self: Value, w: io.Writer) !void {
        switch (self) {
            .nil => try w.write("nil"),
            .boolean => |b| try w.print($"{b}"),
            .number => |n| try w.print($"{n}"),
            .string => |s| try w.write(s),
            .function => |f| try w.print($"<fn {f.name}>"),
            .closure => |c| try w.print($"<fn {c.function.name}>"),
            .native => try w.write("<native fn>")
        }
    }
};

const Op = enum(u8) {
    constant, nil, true_, false_, pop, get_local, set_local, get_global, define_global, set_global, get_upvalue, set_upvalue,
    equal, greater, less, add, subtract, multiply, divide, remainder, not, negate, print, jump, jump_if_false, loop, call, closure,
    close_upvalue, return_
};

const Function = struct {
    name: []const u8, arity: u8 = 0, upvalues: u32 = 0,
    code: List(u8), lines: List(u32), constants: List(Value)
};

const Upvalue = struct { location: *Value, closed: Value = .nil, next: ?*Upvalue = null };
const Closure = struct { function: *Function, upvalues: []*Upvalue };

// ---------------------------------------------------------------- 编译

const Precedence = enum(u8) { none, assignment, or_, and_, equality, comparison, term, factor, unary, call };
const Local = struct { name: []const u8, depth: i32, captured: bool = false };
const Capture = struct { index: u8, local: bool };

const Frame = struct { // 正在编译的一个函数
    enclosing: ?*Frame, function: *Function, locals: List(Local), captures: List(Capture), depth: i32 = 0
};

const Compiler = struct {
    @arena a: mem.Allocator,
    scanner: Scanner,
    current: Token = undefined,
    previous: Token = undefined,
    frame: *Frame = undefined,

    fn begin(self: *Compiler, name: []const u8, enclosing: ?*Frame) void {
        const f = mem.new(self.a, Function{ .name, .code = .init(self.a), .lines = .init(self.a), .constants = .init(self.a) });
        self.frame = mem.new(self.a, Frame{ .enclosing, .function = f, .locals = .init(self.a), .captures = .init(self.a) });
        self.frame.locals.push(.{ .name = "", .depth = 0 }); // 第 0 格是函数自己
    }

    fn fail(self: *Compiler, at: Token, message: []const u8) anyerror {
        io.println($"[line {at.line}] Error at '{at.text}': {message}");
        return error.compile_error;
    }

    fn advance(self: *Compiler) !void {
        self.previous = self.current;
        self.current = try self.scanner.next();
    }

    fn consume(self: *Compiler, kind: Kind, message: []const u8) !void {
        if (self.current.kind != kind) return self.fail(self.current, message);
        try self.advance();
    }

    fn match(self: *Compiler, kind: Kind) !bool {
        if (self.current.kind != kind) return false;
        try self.advance();
        return true;
    }

    fn emit(self: *Compiler, op: Op) void { self.byte(op as u8); }

    fn byte(self: *Compiler, b: u8) void {
        self.frame.function.code.push(b);
        self.frame.function.lines.push(self.previous.line);
    }

    fn emit_with(self: *Compiler, op: Op, arg: u8) void {
        self.emit(op);
        self.byte(arg);
    }

    fn constant(self: *Compiler, v: Value) !u8 {
        const xs = &self.frame.function.constants;
        if (xs.items.len == 256) return self.fail(self.previous, "Too many constants in one chunk.");
        xs.push(v);
        return (xs.items.len - 1) as u8;
    }

    fn jump(self: *Compiler, op: Op) usize {
        self.emit(op);
        self.byte(0xff);
        self.byte(0xff);
        return self.frame.function.code.items.len - 2;
    }

    fn patch(self: *Compiler, at: usize) void {
        const code = self.frame.function.code.items;
        const far = code.len - at - 2;
        code[at] = (far >> 8) as u8;
        code[at + 1] = #trunc(u8, far);
    }

    fn loop(self: *Compiler, start: usize) void {
        self.emit(.loop);
        const far = self.frame.function.code.items.len - start + 2;
        self.byte((far >> 8) as u8);
        self.byte(#trunc(u8, far));
    }

    // ---- 名字

    fn find_local(f: *Frame, name: []const u8) ?u8 {
        var i = f.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (f.locals.items[i].name == name) return i as u8;
        }
        return null;
    }

    fn find_upvalue(f: *Frame, name: []const u8) ?u8 {
        const outer = f.enclosing ?? return null;
        if (find_local(outer, name)) |i| {
            outer.locals.items[i].captured = true;
            return capture(f, i, true);
        }
        if (find_upvalue(outer, name)) |i| return capture(f, i, false);
        return null;
    }

    fn capture(f: *Frame, index: u8, local: bool) u8 {
        for c, i in f.captures.items, [0..) { if (c.index == index and c.local == local) return i as u8; }
        f.captures.push(.{ .index, .local });
        f.function.upvalues += 1;
        return (f.captures.items.len - 1) as u8;
    }

    fn begin_scope(self: *Compiler) void { self.frame.depth += 1; }

    fn end_scope(self: *Compiler) void {
        const f = self.frame;
        f.depth -= 1;
        while (f.locals.items.len > 0 and f.locals.last().!.depth > f.depth) {
            self.emit(if (f.locals.last().!.captured) .close_upvalue else .pop);
            _ = f.locals.pop();
        }
    }

    // 声明一个变量：局部的占一格，全局的给名字在常量表的第几个
    fn declare(self: *Compiler, name: Token) !u8 {
        if (self.frame.depth == 0) return self.constant(.{ .string = name.text });
        self.frame.locals.push(.{ .name = name.text, .depth = self.frame.depth });
        return 0;
    }

    fn define(self: *Compiler, global: u8) void {
        if (self.frame.depth == 0) self.emit_with(.define_global, global);
    }

    // ---- 语句

    fn declaration(self: *Compiler) !void {
        if (try self.match(.fun)) {
            try self.consume(.identifier, "Expect function name.");
            const global = try self.declare(self.previous);
            try self.function(self.previous.text);
            self.define(global);
        } else if (try self.match(.var_)) {
            try self.variable_declaration();
        } else {
            try self.statement();
        }
    }

    fn variable_declaration(self: *Compiler) !void {
        try self.consume(.identifier, "Expect variable name.");
        const name = self.previous;
        if (try self.match(.equal)) try self.expression() else self.emit(.nil);
        const global = try self.declare(name);
        self.define(global);
        try self.consume(.semicolon, "Expect ';' after variable declaration.");
    }

    fn function(self: *Compiler, name: []const u8) !void {
        self.begin(name, self.frame);
        self.begin_scope();
        try self.consume(.left_paren, "Expect '(' after function name.");
        if (self.current.kind != .right_paren) {
            while (true) {
                self.frame.function.arity += 1;
                try self.consume(.identifier, "Expect parameter name.");
                _ = try self.declare(self.previous);
                if (!try self.match(.comma)) break;
            }
        }
        try self.consume(.right_paren, "Expect ')' after parameters.");
        try self.consume(.left_brace, "Expect '{' before function body.");
        try self.block();
        self.emit(.nil);
        self.emit(.return_);
        const done = self.frame;
        self.frame = done.enclosing.!;
        self.emit_with(.closure, try self.constant(.{ .function = done.function }));
        for c in done.captures.items {
            self.byte(if (c.local) 1 else 0);
            self.byte(c.index);
        }
    }

    fn block(self: *Compiler) !void {
        while (self.current.kind != .right_brace and self.current.kind != .eof) try self.declaration();
        try self.consume(.right_brace, "Expect '}' after block.");
    }

    fn statement(self: *Compiler) !void {
        if (try self.match(.print)) {
            try self.expression();
            try self.consume(.semicolon, "Expect ';' after value.");
            self.emit(.print);
        } else if (try self.match(.left_brace)) {
            self.begin_scope();
            try self.block();
            self.end_scope();
        } else if (try self.match(.if_)) {
            try self.consume(.left_paren, "Expect '(' after 'if'.");
            try self.expression();
            try self.consume(.right_paren, "Expect ')' after condition.");
            const other = self.jump(.jump_if_false);
            self.emit(.pop);
            try self.statement();
            const end = self.jump(.jump);
            self.patch(other);
            self.emit(.pop);
            if (try self.match(.else_)) try self.statement();
            self.patch(end);
        } else if (try self.match(.while_)) {
            const start = self.frame.function.code.items.len;
            try self.consume(.left_paren, "Expect '(' after 'while'.");
            try self.expression();
            try self.consume(.right_paren, "Expect ')' after condition.");
            const exit = self.jump(.jump_if_false);
            self.emit(.pop);
            try self.statement();
            self.loop(start);
            self.patch(exit);
            self.emit(.pop);
        } else if (try self.match(.for_)) {
            try self.for_statement();
        } else if (try self.match(.return_)) {
            if (try self.match(.semicolon)) {
                self.emit(.nil);
            } else {
                try self.expression();
                try self.consume(.semicolon, "Expect ';' after return value.");
            }
            self.emit(.return_);
        } else {
            try self.expression_statement();
        }
    }

    fn expression_statement(self: *Compiler) !void {
        try self.expression();
        try self.consume(.semicolon, "Expect ';' after expression.");
        self.emit(.pop);
    }

    fn for_statement(self: *Compiler) !void {
        self.begin_scope();
        defer self.end_scope();
        try self.consume(.left_paren, "Expect '(' after 'for'.");
        if (try self.match(.semicolon)) {} else if (try self.match(.var_)) try self.variable_declaration() else try self.expression_statement();
        var start = self.frame.function.code.items.len;
        var exit: ?usize = null;
        if (!try self.match(.semicolon)) {
            try self.expression();
            try self.consume(.semicolon, "Expect ';' after loop condition.");
            exit = self.jump(.jump_if_false);
            self.emit(.pop);
        }
        if (!try self.match(.right_paren)) {
            const body = self.jump(.jump);
            const step = self.frame.function.code.items.len;
            try self.expression();
            self.emit(.pop);
            try self.consume(.right_paren, "Expect ')' after for clauses.");
            self.loop(start);
            start = step;
            self.patch(body);
        }
        try self.statement();
        self.loop(start);
        if (exit) |x| {
            self.patch(x);
            self.emit(.pop);
        }
    }

    // ---- 表达式（Pratt）

    fn expression(self: *Compiler) !void { try self.parse(.assignment); }

    fn precedence_of(kind: Kind) Precedence {
        return switch (kind) {
            .left_paren => .call, .slash, .star, .percent => .factor, .minus, .plus => .term,
            .greater, .greater_equal, .less, .less_equal => .comparison, .bang_equal, .equal_equal => .equality,
            .and_ => .and_, .or_ => .or_, else => .none
        };
    }

    fn parse(self: *Compiler, least: Precedence) !void {
        try self.advance();
        const assignable = least as u8 <= Precedence.assignment as u8;
        try self.prefix(assignable);
        while (precedence_of(self.current.kind) as u8 >= least as u8 and precedence_of(self.current.kind) != .none) {
            try self.advance();
            try self.infix();
        }
        if (assignable and self.current.kind == .equal) return self.fail(self.current, "Invalid assignment target.");
    }

    fn prefix(self: *Compiler, assignable: bool) !void {
        const t = self.previous;
        switch (t.kind) {
            .number => self.emit_with(.constant, try self.constant(.{ .number = try fmt.parse_float(f64, t.text) })),
            .string => self.emit_with(.constant, try self.constant(.{ .string = t.text[1 .. t.text.len - 1] })),
            .nil => self.emit(.nil),
            .true_ => self.emit(.true_),
            .false_ => self.emit(.false_),
            .identifier => try self.variable(t, assignable),
            .left_paren => {
                try self.expression();
                try self.consume(.right_paren, "Expect ')' after expression.");
            },
            .minus => { try self.parse(.unary); self.emit(.negate); },
            .bang => { try self.parse(.unary); self.emit(.not); },
            else => return self.fail(t, "Expect expression.")
        }
    }

    fn variable(self: *Compiler, name: Token, assignable: bool) !void {
        var get: Op = .get_global;
        var set: Op = .set_global;
        var arg: u8 = undefined;
        if (find_local(self.frame, name.text)) |i| {
            get = .get_local;
            set = .set_local;
            arg = i;
        } else if (find_upvalue(self.frame, name.text)) |i| {
            get = .get_upvalue;
            set = .set_upvalue;
            arg = i;
        } else {
            arg = try self.constant(.{ .string = name.text });
        }
        if (assignable and try self.match(.equal)) {
            try self.expression();
            self.emit_with(set, arg);
        } else {
            self.emit_with(get, arg);
        }
    }

    fn infix(self: *Compiler) !void {
        const kind = self.previous.kind;
        switch (kind) {
            .left_paren => {
                var count: u8 = 0;
                if (self.current.kind != .right_paren) {
                    while (true) {
                        try self.expression();
                        count += 1;
                        if (!try self.match(.comma)) break;
                    }
                }
                try self.consume(.right_paren, "Expect ')' after arguments.");
                self.emit_with(.call, count);
                return;
            },
            .and_ => {
                const end = self.jump(.jump_if_false);
                self.emit(.pop);
                try self.parse(.and_);
                return self.patch(end);
            },
            .or_ => {
                const other = self.jump(.jump_if_false);
                const end = self.jump(.jump);
                self.patch(other);
                self.emit(.pop);
                try self.parse(.or_);
                return self.patch(end);
            },
            else => {}
        }
        try self.parse((precedence_of(kind) as u8 + 1) as Precedence);
        switch (kind) {
            .plus => self.emit(.add), .minus => self.emit(.subtract), .star => self.emit(.multiply), .slash => self.emit(.divide),
            .percent => self.emit(.remainder), .equal_equal => self.emit(.equal), .greater => self.emit(.greater), .less => self.emit(.less),
            .bang_equal => { self.emit(.equal); self.emit(.not); },
            .greater_equal => { self.emit(.less); self.emit(.not); },
            .less_equal => { self.emit(.greater); self.emit(.not); },
            else => unreachable
        }
    }
};

fn compile(a: mem.Allocator, source: []const u8) !*Function {
    var c = Compiler{ .a, .scanner = .{ .source } };
    c.begin("script", null);
    try c.advance();
    while (!try c.match(.eof)) try c.declaration();
    c.emit(.nil);
    c.emit(.return_);
    return c.frame.function;
}

// ---------------------------------------------------------------- 虚拟机

const CallFrame = struct { closure: *Closure, ip: [*]const u8, slots: [*]Value };

const Vm = struct {
    @arena a: mem.Allocator,
    out: io.Writer,
    stack: [16384]Value = undefined,
    frames: [256]CallFrame = undefined,
    depth: usize = 0,
    globals: HashMap([]const u8, Value) = .{},
    open: ?*Upvalue = null,

    fn fail(self: *Vm, message: []const u8) anyerror {
        io.println(message);
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            const f = &self.frames[i];
            const at = f.ip - f.closure.function.code.items.ptr - 1;
            io.println($"[line {f.closure.function.lines.items[at]}] in {f.closure.function.name}");
        }
        return error.runtime_error;
    }

    fn run(self: *Vm, script: *Function) !void {
        const top = mem.new(self.a, Closure{ .function = script, .upvalues = &.{} });
        self.stack[0] = .{ .closure = top };
        self.frames[0] = .{ .closure = top, .ip = script.code.items.ptr, .slots = &self.stack };
        self.depth = 1;
        var frame = &self.frames[0];
        var sp: [*]Value = self.stack[1..].ptr; // 指着下一个空格
        while (true) {
            const op = frame.ip[0] as Op;
            frame.ip += 1;
            switch (op) {
                .constant => { sp[0] = frame.closure.function.constants.items[read(frame)]; sp += 1; },
                .nil => { sp[0] = .nil; sp += 1; },
                .true_ => { sp[0] = .{ .boolean = true }; sp += 1; },
                .false_ => { sp[0] = .{ .boolean = false }; sp += 1; },
                .pop => sp -= 1,
                .get_local => { sp[0] = frame.slots[read(frame)]; sp += 1; },
                .set_local => frame.slots[read(frame)] = (sp - 1)[0],
                .get_global => {
                    const name = frame.closure.function.constants.items[read(frame)].string;
                    sp[0] = self.globals.get(name) ?? return self.fail(fmt.alloc_print(self.a, $"Undefined variable '{name}'."));
                    sp += 1;
                },
                .define_global => {
                    self.globals.put(self.a, frame.closure.function.constants.items[read(frame)].string, (sp - 1)[0]);
                    sp -= 1;
                },
                .set_global => {
                    const name = frame.closure.function.constants.items[read(frame)].string;
                    const p = self.globals.get_ptr(name) ?? return self.fail(fmt.alloc_print(self.a, $"Undefined variable '{name}'."));
                    p.* = (sp - 1)[0];
                },
                .get_upvalue => { sp[0] = frame.closure.upvalues[read(frame)].location.*; sp += 1; },
                .set_upvalue => frame.closure.upvalues[read(frame)].location.* = (sp - 1)[0],
                .equal => { sp -= 1; (sp - 1)[0] = .{ .boolean = Value.equals((sp - 1)[0], sp[0]) }; },
                .greater, .less, .subtract, .multiply, .divide, .remainder => {
                    sp -= 1;
                    const a = if ((sp - 1)[0] is .number x) x else return self.fail("Operands must be numbers.");
                    const b = if (sp[0] is .number x) x else return self.fail("Operands must be numbers.");
                    (sp - 1)[0] = switch (op) {
                        .greater => .{ .boolean = a > b }, .less => .{ .boolean = a < b }, .subtract => .{ .number = a - b },
                        .multiply => .{ .number = a * b }, .divide => .{ .number = a / b }, else => .{ .number = a.wrap(b) }
                    };
                },
                .add => {
                    sp -= 1;
                    const left = (sp - 1)[0];
                    const right = sp[0];
                    if (left is .number x and right is .number y) (sp - 1)[0] = .{ .number = x + y }
                    else if (left is .string x and right is .string y) (sp - 1)[0] = .{ .string = fmt.alloc_print(self.a, $"{x}{y}") }
                    else return self.fail("Operands must be two numbers or two strings.");
                },
                .not => (sp - 1)[0] = .{ .boolean = !(sp - 1)[0].truthy() },
                .negate => (sp - 1)[0] = .{ .number = -(if ((sp - 1)[0] is .number x) x else return self.fail("Operand must be a number.")) },
                .print => { sp -= 1; try self.out.print($"{sp[0]}\n"); },
                .jump => { const far = read_wide(frame); frame.ip += far; },
                .jump_if_false => { const far = read_wide(frame); if (!(sp - 1)[0].truthy()) frame.ip += far; },
                .loop => { const far = read_wide(frame); frame.ip -= far; },
                .call => {
                    const count = read(frame) as usize;
                    const callee = sp - count - 1;
                    switch (callee[0]) {
                        .closure => |c| {
                            if (c.function.arity != count)
                                return self.fail(fmt.alloc_print(self.a, $"Expected {c.function.arity} arguments but got {count}."));
                            if (self.depth == self.frames.len) return self.fail("Stack overflow.");
                            self.frames[self.depth] = .{ .closure = c, .ip = c.function.code.items.ptr, .slots = callee };
                            frame = &self.frames[self.depth];
                            self.depth += 1;
                        },
                        .native => |f| {
                            callee[0] = f((sp - count)[0..count]);
                            sp -= count;
                        },
                        else => return self.fail("Can only call functions and classes.")
                    }
                },
                .closure => {
                    const f = frame.closure.function.constants.items[read(frame)].function;
                    const c = mem.new(self.a, Closure{ .function = f, .upvalues = mem.alloc(self.a, *Upvalue, f.upvalues) });
                    for *u in c.upvalues {
                        const local = read(frame) == 1;
                        const index = read(frame);
                        u.* = if (local) self.capture(&frame.slots[index]) else frame.closure.upvalues[index];
                    }
                    sp[0] = .{ .closure = c };
                    sp += 1;
                },
                .close_upvalue => { self.close(sp - 1); sp -= 1; },
                .return_ => {
                    const result = (sp - 1)[0];
                    self.close(frame.slots);
                    self.depth -= 1;
                    if (self.depth == 0) return;
                    sp = frame.slots;
                    sp[0] = result;
                    sp += 1;
                    frame = &self.frames[self.depth - 1];
                }
            }
        }
    }

    fn capture(self: *Vm, at: *Value) *Upvalue {
        var before: ?*Upvalue = null;
        var u = self.open;
        while (u != null and #int_from_ptr(u.location) > #int_from_ptr(at)) {
            before = u;
            u = u.next;
        }
        if (u) |x| if (x.location == at) return x;
        const made = mem.new(self.a, Upvalue{ .location = at, .next = u });
        if (before) |b| b.next = made else self.open = made;
        return made;
    }

    fn close(self: *Vm, from: [*]Value) void {
        while (self.open) |u| {
            if (#int_from_ptr(u.location) < #int_from_ptr(from)) return;
            u.closed = u.location.*;
            u.location = &u.closed;
            self.open = u.next;
        }
    }
};

fn read(f: *CallFrame) u8 {
    f.ip += 1;
    return (f.ip - 1)[0];
}

fn read_wide(f: *CallFrame) usize {
    f.ip += 2;
    return (f.ip - 2)[0] as usize << 8 | (f.ip - 1)[0];
}

fn twice(xs: []Value) Value { return .{ .number = xs[0].number * 2 }; }

fn play(source: []const u8) void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const f = compile(a, source) catch |e| return io.println($"compile: {e}");
    const vm = mem.create(a, Vm);
    vm.* = .{ .a, .out = io.stdout() };
    vm.globals.put(a, "twice", .{ .native = twice });
    vm.run(f) catch |e| io.println($"run: {e}");
}

const program =
    \\fun make() { var i = 0; fun next() { i = i + 1; return i; } return next; }
    \\var a = make(); var b = make();
    \\print a(); print a(); print b();
    \\fun fib(n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
    \\print fib(20);
    \\var s = "";
    \\for (var i = 0; i < 5; i = i + 1) { s = s + "ab"; }
    \\print s;
    \\{ var x = 1; { var x = 2; print x; } print x; }
    \\print 7 % 3 == 1 and !(1 > 2) or nil;
    \\fun outer() { var x = "outside"; fun inner() { print x; } inner(); x = "changed"; return inner; }
    \\outer()();
    \\print 0.1 + 0.2; print twice(21); print fib;
;

pub fn main() void {
    play(program);
    play("fun f(x) { return x + \"a\"; }\nfun g() { return f(3); }\ng();");
    play("var = 3;");
}
