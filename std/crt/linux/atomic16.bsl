//! 16 字节的原子操作（libatomic 的 __atomic_*_16）：riscv64、loongarch64 上没有 16 字节的原子指令，LLVM 调这几个。
//! 同 libatomic 的做法：按地址挑一把锁（64 把，按 16 字节对齐的块分），锁里读写。x86_64（cmpxchg16b）、aarch64（ldxp / stxp、
//! casp）上 LLVM 直接出指令，不调这里。内存次序的参数不用看：锁本身就是全屏障

import .sys.{Lock};

var locks: [64]Lock = #zero([64]Lock);

fn lock_of(p: *anyopaque) *Lock {
    return &locks[(#int_from_ptr(p) >> 4) & 63];
}

fn cell(p: *anyopaque) *u128 {
    return #ptr_from_int(*u128, #int_from_ptr(p));
}

export fn __atomic_load_16(p: *anyopaque, order: i32) u128 {
    _ = order;
    const l = lock_of(p);
    l.lock();
    defer l.unlock();
    return cell(p).*;
}

export fn __atomic_store_16(p: *anyopaque, v: u128, order: i32) void {
    _ = order;
    const l = lock_of(p);
    l.lock();
    defer l.unlock();
    cell(p).* = v;
}

export fn __atomic_exchange_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    const l = lock_of(p);
    l.lock();
    defer l.unlock();
    const old = cell(p).*;
    cell(p).* = v;
    return old;
}

// 相等就换成 desired、返回真；不等把现在的值写回 expected、返回假
export fn __atomic_compare_exchange_16(p: *anyopaque, expected: *u128, desired: u128, success: i32, failure: i32) bool {
    _ = success;
    _ = failure;
    const l = lock_of(p);
    l.lock();
    defer l.unlock();
    const cur = cell(p).*;
    if (cur == expected.*) {
        cell(p).* = desired;
        return true;
    }
    expected.* = cur;
    return false;
}

const Op = enum { add, sub, both, either, xor, nand };

fn fetch(p: *anyopaque, v: u128, op: Op) u128 {
    const l = lock_of(p);
    l.lock();
    defer l.unlock();
    const old = cell(p).*;
    cell(p).* = switch (op) {
        .add => old +% v,
        .sub => old -% v,
        .both => old & v,
        .either => old | v,
        .xor => old ^ v,
        .nand => ~(old & v),
    };
    return old;
}

export fn __atomic_fetch_add_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .add);
}

export fn __atomic_fetch_sub_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .sub);
}

export fn __atomic_fetch_and_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .both);
}

export fn __atomic_fetch_or_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .either);
}

export fn __atomic_fetch_xor_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .xor);
}

export fn __atomic_fetch_nand_16(p: *anyopaque, v: u128, order: i32) u128 {
    _ = order;
    return fetch(p, v, .nand);
}
