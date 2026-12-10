; 分配器钩子在 IR 里怎么标（docs/llvm.md 第 6 节）：调用处标 allockind / allocsize / "alloc-family"，释放的指针参数标 allocptr。
; 期望：没用上的分配连同释放整个删掉——直接调、经参数传进来的接口值调、函数表是常量的都删；不标的、块逃出去的留着。
; 跑：bash spikes/run.sh hooks（opt -passes='default<O2>' 再 FileCheck 这个文件）
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

; Allocator 的函数表：{ alloc, resize, free }
@gpa_vt = internal constant { ptr, ptr, ptr } { ptr @gpa_alloc, ptr null, ptr @gpa_free }

declare ptr @gpa_alloc(ptr, i64, i64) #0
declare void @gpa_free(ptr, ptr allocptr, i64, i64) #1
declare ptr @gpa_alloc_plain(ptr, i64, i64)
declare void @gpa_free_plain(ptr, ptr, i64, i64)
declare void @sink(ptr)

; 直接调、标了分配器属性
; CHECK-LABEL: define void @direct_unused(
; CHECK-NEXT:    ret void
define void @direct_unused(ptr %ctx) {
  %p = call ptr @gpa_alloc(ptr %ctx, i64 64, i64 16)
  store i32 1, ptr %p
  call void @gpa_free(ptr %ctx, ptr %p, i64 64, i64 16)
  ret void
}

; 不标：对照组，留着
; CHECK-LABEL: define void @direct_plain(
; CHECK:         call ptr @gpa_alloc_plain(
define void @direct_plain(ptr %ctx) {
  %p = call ptr @gpa_alloc_plain(ptr %ctx, i64 64, i64 16)
  store i32 1, ptr %p
  call void @gpa_free_plain(ptr %ctx, ptr %p, i64 64, i64 16)
  ret void
}

; 经接口值（参数传进来的函数表）调，属性标在间接调用上
; CHECK-LABEL: define void @indirect_unused(
; CHECK-NEXT:    ret void
define void @indirect_unused(ptr %ctx, ptr %vt) {
  %fa = load ptr, ptr %vt
  %p = call ptr %fa(ptr %ctx, i64 64, i64 16) #0
  store i32 1, ptr %p
  %ffp = getelementptr inbounds ptr, ptr %vt, i64 2
  %ff = load ptr, ptr %ffp
  call void %ff(ptr %ctx, ptr allocptr %p, i64 64, i64 16) #1
  ret void
}

; 函数表是常量（`&gpa as Allocator` 内联以后）
; CHECK-LABEL: define void @known_vt(
; CHECK-NEXT:    ret void
define void @known_vt(ptr %ctx) {
  call void @indirect_unused(ptr %ctx, ptr @gpa_vt)
  ret void
}

; 块逃出去了：留着（还能从 allocsize 推出 dereferenceable_or_null）
; CHECK-LABEL: define void @escapes(
; CHECK:         call dereferenceable_or_null(64) ptr @gpa_alloc(
define void @escapes(ptr %ctx) {
  %p = call ptr @gpa_alloc(ptr %ctx, i64 64, i64 16)
  call void @sink(ptr %p)
  call void @gpa_free(ptr %ctx, ptr %p, i64 64, i64 16)
  ret void
}

attributes #0 = { nounwind allockind("alloc,uninitialized,aligned") allocsize(1) "alloc-family"="bs.Allocator" }
attributes #1 = { nounwind allockind("free") "alloc-family"="bs.Allocator" }
