; 任务的 await 链（retcon）：每层的帧里放子任务的缓冲（缓冲大小固定 64），子任务挂起时自己也挂起（把控制交回上一层）；
; 调度器每次从最外层的续体进去，一层层调到叶子
declare token @llvm.coro.id.retcon(i32, i32, ptr, ptr, ptr, ptr)
declare ptr @llvm.coro.begin(token, ptr)
declare i1 @llvm.coro.suspend.retcon.i1(...)
declare void @llvm.coro.end(ptr, i1, token)
declare ptr @llvm.coro.prepare.retcon(ptr)
declare ptr @rc_alloc(i64)
declare void @rc_free(ptr)
declare ptr @tproto(ptr, i1 zeroext)

define internal ptr @task(ptr %buf, i64 %d, i64 %steps, ptr %out) presplitcoroutine {
entry:
  %child = alloca [64 x i8], align 16
  %res = alloca i64, align 8
  %id = call token @llvm.coro.id.retcon(i32 64, i32 16, ptr %buf, ptr @tproto, ptr @rc_alloc, ptr @rc_free)
  %hdl = call ptr @llvm.coro.begin(token %id, ptr null)
  %leaf = icmp eq i64 %d, 0
  br i1 %leaf, label %lloop, label %call
lloop:
  %k = phi i64 [ 0, %entry ], [ %k1, %lres ]
  %more = icmp ult i64 %k, %steps
  br i1 %more, label %lsusp, label %ldone
lsusp:
  %u = call i1 (...) @llvm.coro.suspend.retcon.i1()
  br i1 %u, label %end, label %lres
lres:
  %k1 = add i64 %k, 1
  br label %lloop
ldone:
  store i64 1, ptr %out, align 8
  br label %end
call:
  %d1 = sub i64 %d, 1
  %f = call ptr @llvm.coro.prepare.retcon(ptr @task)
  %c0 = call ptr %f(ptr %child, i64 %d1, i64 %steps, ptr %res)
  br label %aw
aw:
  %c = phi ptr [ %c0, %call ], [ %cn, %resume ]
  %cdone = icmp eq ptr %c, null
  br i1 %cdone, label %finish, label %susp
susp:
  %u2 = call i1 (...) @llvm.coro.suspend.retcon.i1()
  br i1 %u2, label %unwind, label %resume
resume:
  %cn = call ptr %c(ptr %child, i1 zeroext false)
  br label %aw
unwind:
  %x = call ptr %c(ptr %child, i1 zeroext true)
  br label %end
finish:
  %rv = load i64, ptr %res, align 8
  %rv1 = add i64 %rv, 1
  store i64 %rv1, ptr %out, align 8
  br label %end
end:
  call void @llvm.coro.end(ptr %hdl, i1 false, token none)
  unreachable
}

define i64 @chain_run(i64 %d, i64 %steps) noinline {
entry:
  %buf = alloca [64 x i8], align 16
  %out = alloca i64, align 8
  %f = call ptr @llvm.coro.prepare.retcon(ptr @task)
  %c0 = call ptr %f(ptr %buf, i64 %d, i64 %steps, ptr %out)
  br label %loop
loop:
  %c = phi ptr [ %c0, %entry ], [ %cn, %go ]
  %dn = icmp eq ptr %c, null
  br i1 %dn, label %done, label %go
go:
  %cn = call ptr %c(ptr %buf, i1 zeroext false)
  br label %loop
done:
  %r = load i64, ptr %out, align 8
  ret i64 %r
}
