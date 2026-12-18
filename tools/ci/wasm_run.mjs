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
  basalt_exit(code) {
    throw new Exit(code);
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
