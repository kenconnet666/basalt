; 锁的钩子不能标内存效果（docs/llvm.md 第 6 节）：加锁前、加锁后各读一次共享变量，中间别的线程可能改过，两次读不能合成一次。
; 期望：默认的（什么都不标）两次都读；标了 memory(argmem, inaccessiblemem) 的（不管带不带 nosync）被 LLVM 合成一次——锁就白加了。
target triple = "x86_64-unknown-linux-gnu"

@shared = global i32 0
@mtx = global [40 x i8] zeroinitializer

declare void @lock_default(ptr)
declare void @lock_narrow(ptr) memory(argmem: readwrite, inaccessiblemem: readwrite)
declare void @lock_nosync(ptr) nosync memory(argmem: readwrite, inaccessiblemem: readwrite)

; CHECK-LABEL: define i32 @t_default(
; CHECK:         load i32, ptr @shared
; CHECK:         call void @lock_default(
; CHECK:         load i32, ptr @shared
define i32 @t_default() {
  %a = load i32, ptr @shared
  call void @lock_default(ptr @mtx)
  %b = load i32, ptr @shared
  %s = add i32 %a, %b
  ret i32 %s
}

; CHECK-LABEL: define {{.*}}@t_narrow(
; CHECK:         load i32, ptr @shared
; CHECK-NOT:     load i32
; CHECK:         shl i32
define i32 @t_narrow() {
  %a = load i32, ptr @shared
  call void @lock_narrow(ptr @mtx)
  %b = load i32, ptr @shared
  %s = add i32 %a, %b
  ret i32 %s
}

; CHECK-LABEL: define {{.*}}@t_nosync(
; CHECK:         load i32, ptr @shared
; CHECK-NOT:     load i32
; CHECK:         shl i32
define i32 @t_nosync() {
  %a = load i32, ptr @shared
  call void @lock_nosync(ptr @mtx)
  %b = load i32, ptr @shared
  %s = add i32 %a, %b
  ret i32 %s
}
