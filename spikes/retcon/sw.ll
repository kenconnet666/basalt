; switch 降级（现在的做法，照 selfhost/codegen/coro.bsl）：生成器的句柄放在 Gen { ptr } 里，帧从 frame_alloc 来（spikes/retcon/run.sh）
declare token @llvm.coro.id(i32, ptr, ptr, ptr)
declare i1 @llvm.coro.alloc(token)
declare i64 @llvm.coro.size.i64()
declare ptr @llvm.coro.begin(token, ptr)
declare i8 @llvm.coro.suspend(token, i1)
declare ptr @llvm.coro.free(token, ptr)
declare void @llvm.coro.end(ptr, i1, token)
declare void @llvm.coro.resume(ptr)
declare void @llvm.coro.destroy(ptr)
declare i1 @llvm.coro.done(ptr)
declare ptr @llvm.coro.promise(ptr, i32, i1)
declare void @llvm.trap()
declare ptr @frame_alloc(i64)
declare void @frame_free(ptr, i64)

; async fn count(n: u64) co.Gen(u64) { var i = 0; while (i < n) : (i += 1) yield i; }
define internal void @count(ptr sret({ ptr }) align 8 %out, i64 %n) presplitcoroutine {
entry:
  %promise = alloca i64, align 8
  %id = call token @llvm.coro.id(i32 16, ptr %promise, ptr null, ptr null)
  %need = call i1 @llvm.coro.alloc(token %id)
  br i1 %need, label %alloc, label %begin
alloc:
  %sz = call i64 @llvm.coro.size.i64()
  %mem = call ptr @frame_alloc(i64 %sz)
  br label %begin
begin:
  %frame = phi ptr [ null, %entry ], [ %mem, %alloc ]
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %frame)
  store ptr %hdl, ptr %out, align 8
  %s0 = call i8 @llvm.coro.suspend(token none, i1 false)
  switch i8 %s0, label %ret [ i8 0, label %loop
                              i8 1, label %cleanup ], !prof !0
loop:
  %i = phi i64 [ 0, %begin ], [ %i1, %resumed ]
  %c = icmp ult i64 %i, %n
  br i1 %c, label %body, label %final
body:
  store i64 %i, ptr %promise, align 8
  %s = call i8 @llvm.coro.suspend(token none, i1 false)
  switch i8 %s, label %ret [ i8 0, label %resumed
                             i8 1, label %cleanup ], !prof !0
resumed:
  %i1 = add i64 %i, 1
  br label %loop
final:
  %sf = call i8 @llvm.coro.suspend(token none, i1 true)
  switch i8 %sf, label %ret [ i8 0, label %trap
                              i8 1, label %cleanup ]
trap:
  call void @llvm.trap()
  unreachable
cleanup:
  %fm = call ptr @llvm.coro.free(token %id, ptr %hdl)
  %nn = icmp ne ptr %fm, null
  br i1 %nn, label %dofree, label %ret
dofree:
  %sz2 = call i64 @llvm.coro.size.i64()
  call void @frame_free(ptr %fm, i64 %sz2)
  br label %ret
ret:
  call void @llvm.coro.end(ptr null, i1 false, token none)
  ret void
}

; 帧大一些的生成器：跨让出活着一个 [16]u64
define internal void @big(ptr sret({ ptr }) align 8 %out, i64 %n) presplitcoroutine {
entry:
  %promise = alloca i64, align 8
  %arr = alloca [16 x i64], align 16
  %id = call token @llvm.coro.id(i32 16, ptr %promise, ptr null, ptr null)
  %need = call i1 @llvm.coro.alloc(token %id)
  br i1 %need, label %alloc, label %begin
alloc:
  %sz = call i64 @llvm.coro.size.i64()
  %mem = call ptr @frame_alloc(i64 %sz)
  br label %begin
begin:
  %frame = phi ptr [ null, %entry ], [ %mem, %alloc ]
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %frame)
  store ptr %hdl, ptr %out, align 8
  %s0 = call i8 @llvm.coro.suspend(token none, i1 false)
  switch i8 %s0, label %ret [ i8 0, label %start
                              i8 1, label %cleanup ], !prof !0
start:
  call void @llvm.memset.p0.i64(ptr align 16 %arr, i8 0, i64 128, i1 false)
  br label %loop
loop:
  %i = phi i64 [ 0, %start ], [ %i1, %resumed ]
  %c = icmp ult i64 %i, %n
  br i1 %c, label %body, label %final
body:
  %k = and i64 %i, 15
  %p = getelementptr inbounds [16 x i64], ptr %arr, i64 0, i64 %k
  %old = load i64, ptr %p, align 8
  %new = add i64 %old, %i
  store i64 %new, ptr %p, align 8
  store i64 %new, ptr %promise, align 8
  %s = call i8 @llvm.coro.suspend(token none, i1 false)
  switch i8 %s, label %ret [ i8 0, label %resumed
                             i8 1, label %cleanup ], !prof !0
resumed:
  %i1 = add i64 %i, 1
  br label %loop
final:
  %sf = call i8 @llvm.coro.suspend(token none, i1 true)
  switch i8 %sf, label %ret [ i8 0, label %trap
                              i8 1, label %cleanup ]
trap:
  call void @llvm.trap()
  unreachable
cleanup:
  %fm = call ptr @llvm.coro.free(token %id, ptr %hdl)
  %nn = icmp ne ptr %fm, null
  br i1 %nn, label %dofree, label %ret
dofree:
  %sz2 = call i64 @llvm.coro.size.i64()
  call void @frame_free(ptr %fm, i64 %sz2)
  br label %ret
ret:
  call void @llvm.coro.end(ptr null, i1 false, token none)
  ret void
}
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)

; Gen.next / deinit（同 std 的 co.Gen）
define internal { i1, i64 } @next(ptr %g) alwaysinline {
entry:
  %h = load ptr, ptr %g, align 8
  %d = call i1 @llvm.coro.done(ptr %h)
  br i1 %d, label %none, label %go
go:
  call void @llvm.coro.resume(ptr %h)
  %d2 = call i1 @llvm.coro.done(ptr %h)
  br i1 %d2, label %none, label %some
some:
  %p = call ptr @llvm.coro.promise(ptr %h, i32 8, i1 false)
  %v = load i64, ptr %p, align 8
  %r = insertvalue { i1, i64 } { i1 true, i64 poison }, i64 %v, 1
  ret { i1, i64 } %r
none:
  ret { i1, i64 } { i1 false, i64 poison }
}
define internal void @deinit(ptr %g) alwaysinline {
  %h = load ptr, ptr %g, align 8
  call void @llvm.coro.destroy(ptr %h)
  ret void
}

define i64 @gen_bytes() {
  ret i64 8
}
define void @gen_make(ptr %g, i64 %n) noinline {
  call void @count(ptr sret({ ptr }) align 8 %g, i64 %n)
  ret void
}
define void @big_make(ptr %g, i64 %n) noinline {
  call void @big(ptr sret({ ptr }) align 8 %g, i64 %n)
  ret void
}
; for (g) |x| s += x;（结束时放掉帧）
define i64 @gen_drain(ptr %g) noinline {
entry:
  br label %loop
loop:
  %s = phi i64 [ 0, %entry ], [ %s1, %body ]
  %r = call { i1, i64 } @next(ptr %g)
  %ok = extractvalue { i1, i64 } %r, 0
  br i1 %ok, label %body, label %done
body:
  %v = extractvalue { i1, i64 } %r, 1
  %s1 = add i64 %s, %v
  br label %loop
done:
  call void @deinit(ptr %g)
  ret i64 %s
}
define i32 @gen_step(ptr %g, ptr %acc) noinline {
  %r = call { i1, i64 } @next(ptr %g)
  %ok = extractvalue { i1, i64 } %r, 0
  br i1 %ok, label %some, label %none
some:
  %v = extractvalue { i1, i64 } %r, 1
  %a = load i64, ptr %acc, align 8
  %a1 = add i64 %a, %v
  store i64 %a1, ptr %acc, align 8
  ret i32 1
none:
  ret i32 0
}
define void @gen_deinit(ptr %g) noinline {
  call void @deinit(ptr %g)
  ret void
}
; 当场消费：fn total(n) u64 { var s = 0; for (count(n)) |x| s += x; return s; }
define i64 @gen_total(i64 %n) noinline {
entry:
  %g = alloca { ptr }, align 8
  call void @count(ptr sret({ ptr }) align 8 %g, i64 %n)
  br label %loop
loop:
  %s = phi i64 [ 0, %entry ], [ %s1, %body ]
  %r = call { i1, i64 } @next(ptr %g)
  %ok = extractvalue { i1, i64 } %r, 0
  br i1 %ok, label %body, label %done
body:
  %v = extractvalue { i1, i64 } %r, 1
  %s1 = add i64 %s, %v
  br label %loop
done:
  call void @deinit(ptr %g)
  ret i64 %s
}

!0 = !{!"branch_weights", i32 1, i32 1000, i32 1}
