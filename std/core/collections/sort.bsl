//*
排序（docs/std.md 第 5 节）：稳定的归并排序（相等的保持原来的先后），要一块和它一样大的缓冲（从分配器要）；
16 个以内的段用插入排序。比较是 less(a, b)：a 要排在 b 前面时为真；less 是 Fn：函数的名字或者 lambda（可以带捕获：seq 的 order_by 按键比）。查询写法的 orderby 也用它（syntax.md 第 14 节）。

    try sort.sort_by(a, people, by_age);   // fn by_age(x: *const Person, y: *const Person) bool { return x.age < y.age; }
*//

import std.core.mem;

const run: usize = 16;

// 按 less 排好（稳定）
pub fn sort_by(a: mem.Allocator, items: []$T, less: Fn(*const T, *const T) bool) void {
    if (items.len <= run) {
        insertion(items, less);
        return;
    }
    const buf = mem.alloc(a, T, items.len);
    var start: usize = 0;
    while (start < items.len) : (start += run) insertion(items[start..#min(start + run, items.len)], less);
    // 自底向上两两合并：在 items 和 buf 之间来回倒
    var src = items;
    var dst = buf;
    var width = run;
    while (width < items.len) : (width *= 2) {
        var lo: usize = 0;
        while (lo < items.len) : (lo += 2 * width) {
            const mid = #min(lo + width, items.len);
            const hi = #min(lo + 2 * width, items.len);
            merge(src[lo..mid], src[mid..hi], dst[lo..hi], less);
        }
        const t = src;
        src = dst;
        dst = t;
    }
    if (src.ptr != items.ptr) {
        for x, i in src, [0..) { items[i] = x; }
    }
    mem.free(a, buf);
}

fn insertion(items: []$T, less: Fn(*const T, *const T) bool) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and less(&x, &items[j - 1])) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
}

// 两段排好的合成一段：相等时先拿左边的（稳定）
fn merge(left: []$T, right: []T, out: []T, less: Fn(*const T, *const T) bool) void {
    var i: usize = 0;
    var j: usize = 0;
    var k: usize = 0;
    while (i < left.len and j < right.len) : (k += 1) {
        if (less(&right[j], &left[i])) {
            out[k] = right[j];
            j += 1;
        } else {
            out[k] = left[i];
            i += 1;
        }
    }
    while (i < left.len) {
        out[k] = left[i];
        i += 1;
        k += 1;
    }
    while (j < right.len) {
        out[k] = right[j];
        j += 1;
        k += 1;
    }
}
