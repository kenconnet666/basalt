; 接口函数表的槽标 !invariant.load（docs/llvm.md 第 6 节）：表是常量、建好不改。
; 期望：循环里经接口值调时，标了的读槽提到循环外；不标的每次重读（间接调用可能写任何内存）。
target triple = "x86_64-unknown-linux-gnu"

; CHECK-LABEL: define void @loop_plain(
; CHECK:       loop:
; CHECK:         load ptr, ptr %vt
; CHECK:       exit:
define void @loop_plain(ptr %ctx, ptr %vt, i64 %n) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i2, %loop ]
  %f = load ptr, ptr %vt
  call void %f(ptr %ctx, i64 %i)
  %i2 = add nuw i64 %i, 1
  %c = icmp ult i64 %i2, %n
  br i1 %c, label %loop, label %exit
exit:
  ret void
}

; CHECK-LABEL: define void @loop_invariant(
; CHECK:       entry:
; CHECK-NEXT:    load ptr, ptr %vt, align 8, !invariant.load
; CHECK:       loop:
; CHECK-NOT:     load ptr
; CHECK:       exit:
define void @loop_invariant(ptr %ctx, ptr %vt, i64 %n) {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %i2, %loop ]
  %f = load ptr, ptr %vt, !invariant.load !0
  call void %f(ptr %ctx, i64 %i)
  %i2 = add nuw i64 %i, 1
  %c = icmp ult i64 %i2, %n
  br i1 %c, label %loop, label %exit
exit:
  ret void
}

!0 = !{}
