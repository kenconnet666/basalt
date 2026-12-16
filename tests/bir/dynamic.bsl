// 接口值和普通回调都占两个字，分别保存对象与方法表、函数与上下文。
import std.io;

const Report = struct { before: u32, after: u32, name: []const u8 };

const Readable = interface {
    fn read(self: *const Self) u32;

    fn twice(self: *const Self) u32 {
        return self.read() * 2;
    }
};

const Counter = interface {
    use Readable;
    fn add(self: *Self, delta: u32, name: []const u8) Report;
};

const Up = struct {
    n: u32,

    pub fn read(self: *const Up) u32 {
        return self.n;
    }

    pub fn add(self: *Up, delta: u32, name: []const u8) Report {
        const before = self.n;
        self.n += delta;
        return .{ .before, .after = self.n, .name };
    }
};

const Down = struct {
    n: u32,

    pub fn read(self: *const Down) u32 {
        return self.n;
    }

    pub fn twice(self: *const Down) u32 {
        return self.n * 2 + 1;
    }

    pub fn add(self: *Down, delta: u32, name: []const u8) Report {
        const before = self.n;
        self.n -= delta;
        return .{ .before, .after = self.n, .name };
    }
};

@inline(.never)
fn select_counter(up: *Up, down: *Down, first: bool) Counter {
    return if (first) up as Counter else down as Counter;
}

@inline(.never)
fn apply(counter: Counter, delta: u32, name: []const u8) Report {
    return counter.add(delta, name);
}

@inline(.never)
fn inspect(counter: Counter) u32 {
    return counter.twice();
}

@inline(.never)
fn replace(counter: *Counter, next: Counter) u32 {
    counter.* = next;
    return 4;
}

@inline(.never)
fn ordered(first: Counter, second: Counter) u32 {
    var current = first;
    const report = current.add(replace(&current, second), "ordered");
    return report.after * 100 + current.read();
}

@inline(.never)
fn fold(counters: []const Counter) u32 {
    var sum: u32 = 0;
    for counter in counters { sum += counter.read(); }
    return sum;
}

@inline(.never)
fn increment(x: u32) u32 {
    return x + 1;
}

@inline(.never)
fn call_twice(body: Fn(u32) u32, x: u32) u32 {
    return body(body(x));
}

@inline(.never)
fn dispatch(choose: bool, first: Fn(u32) u32, second: Fn(u32) u32) u32 {
    const body = if (choose) first else second;
    return call_twice(body, 3);
}

@inline(.never)
fn uncaptured(n: u32) u32 {
    return call_twice(|x| => x * 2, n);
}

@inline(.never)
fn captured(choose: bool, initial: u32) u32 {
    var total = initial;
    const result = dispatch(choose, |x| => {
        total += x;
        return total;
    }, increment);
    return result * 100 + total;
}

@inline(.never)
fn transform(report: Report, body: Fn(Report, []const u8) Report) Report {
    return body(report, "converted");
}

@inline(.never)
fn via_lambda(counter: Counter) Report {
    return transform(.{ .before = 0, .after = 3, .name = "" }, |r, name| => counter.add(r.after, name));
}

pub fn main() anyerror!void {
    var up = Up{ .n = 10 };
    var down = Down{ .n = 50 };
    const a = select_counter(&up, &down, true);
    const b = select_counter(&up, &down, false);
    if (inspect(a) != 20 or inspect(b) != 101) return error.default;
    const report = apply(b, 7, "down");
    if (report.before != 50 or report.after != 43 or report.name != "down" or down.n != 43) return error.method;
    if (ordered(a, b) != 1443 or up.n != 14 or down.n != 43) return error.order;
    const counters = [_]Counter{ a, b, a };
    if (fold(&counters) != 71) return error.loop;
    if (uncaptured(7) != 28) return error.uncaptured;
    if (captured(true, 2) != 1010 or captured(false, 2) != 502) return error.closure;
    const updated = via_lambda(a);
    if (updated.before != 14 or updated.after != 17 or updated.name != "converted" or up.n != 17) return error.context;
    io.println("dynamic ok");
}
