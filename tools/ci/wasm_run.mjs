// 裸的 wasm（wasm64-none，std.wasm）的宿主：在 Node 里载 .wasm、给模块 env 的两个导入（basalt_write、basalt_exit，std/wasm/host.bsl）、
// 调 _start。test-cases 跑 wasm64-none 的用例时经它跑（selfhost/driver/commands/cases.bsl 的 bare_runner），同 tools/ci/android_run.sh。
// 用法：node tools/ci/wasm_run.mjs 程序.wasm
import { readFileSync, writeSync } from 'node:fs';

const path = process.argv[2];
if (!path) {
  console.error('usage: node wasm_run.mjs program.wasm');
  process.exit(2);
}

// basalt_exit 抛它，从 wasm 里一路退回来（宿主不再回到程序里）
class Exit {
  constructor(code) { this.code = code; }
}

let memory = null;
const env = {
  // 指针、长度在 wasm64 上是 i64（BigInt），wasm32 上是 i32（Number）
  basalt_write(fd, ptr, len) {
    const bytes = new Uint8Array(memory.buffer, Number(ptr), Number(len));
    let done = 0;
    while (done < bytes.length) done += writeSync(fd === 2 ? 2 : 1, bytes, done, bytes.length - done);
  },
  // libm（裸的 wasm 没有 C 库：LLVM 把 sin / exp 这些降成对它们的调用，宿主用 JS 的 Math 给；f 结尾的是单精度，结果舍入到 float）
  ...Object.fromEntries(
    [['sin', Math.sin], ['cos', Math.cos], ['tan', Math.tan], ['asin', Math.asin], ['acos', Math.acos], ['atan', Math.atan],
     ['sinh', Math.sinh], ['cosh', Math.cosh], ['tanh', Math.tanh], ['exp', Math.exp], ['expm1', Math.expm1], ['log', Math.log],
     ['log2', Math.log2], ['log10', Math.log10], ['log1p', Math.log1p], ['cbrt', Math.cbrt], ['exp2', (x) => 2 ** x],
     ['atan2', Math.atan2], ['pow', Math.pow], ['hypot', Math.hypot], ['fmod', (x, y) => x % y]]
      .flatMap(([name, fn]) => [[name, fn], [name + 'f', (...a) => Math.fround(fn(...a))]]),
  ),
  basalt_exit(code) {
    throw new Exit(code);
  },
  // 命令行参数（node wasm_run.mjs 程序.wasm 参数…里 .wasm 后面的）：参数之间 NUL 隔开（每个后面都有）写进 buf，返回写了多少字节
  basalt_args(buf, cap) {
    const bytes = Buffer.concat(process.argv.slice(3).map((a) => Buffer.concat([Buffer.from(a, 'utf8'), Buffer.from([0])])));
    const n = Math.min(bytes.length, Number(cap));
    new Uint8Array(memory.buffer, Number(buf), n).set(bytes.subarray(0, n));
    return typeof buf === 'bigint' ? BigInt(n) : n;
  },
};

const { instance } = await WebAssembly.instantiate(readFileSync(path), { env });
memory = instance.exports.memory;
let code = 0;
try {
  instance.exports._start();
} catch (e) {
  if (e instanceof Exit) code = e.code;
  else {
    console.error(`trap: ${e.message}`); // 越界、unreachable 这些：同 wasmtime 的退出码
    code = 134;
  }
}
process.exitCode = code;
