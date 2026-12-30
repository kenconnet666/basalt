// 网页（和 Node）里载 basalt 编的 .wasm：basalt build --target=wasm32-none 放在产物旁边（std/wasm/page.js 的一份，名字换好了）。
//
//   import { load } from "./sim.js";
//   const sim = await load({ now_ms: () => performance.now() });   // 程序里 extern fn 要的那些
//   sim.step(0.016);                                               // 程序里 export fn 的那些
//   sim.view(Uint8ClampedArray, sim.pixels(), 640 * 480 * 4);      // 直接看它的内存（下次分配以后重新取）
//   sim.text(ptr, len)、sim.put("…") → [ptr, len]                  // 字怎么拿出来、放进去（放进去要程序 export fn room(n) 给地方）
//
// 有 main 的先跑一遍 main；标准输出、panic 一行行进 console。
export async function load(imports = {}, source = new URL("./NAME.wasm", import.meta.url)) {
  const decoder = new TextDecoder(), encoder = new TextEncoder();
  let memory;
  const view = (Kind, ptr, count) => new Kind(memory.buffer, Number(ptr), Number(count));
  const text = (ptr, len) => decoder.decode(view(Uint8Array, ptr, len).slice());
  const waiting = { 1: "", 2: "" };
  let trouble = ""; // 标准错误最后说的：panic 时带进异常里
  const said = (fd, more) => {
    const lines = (waiting[fd] + more).split("\n");
    waiting[fd] = lines.pop();
    if (fd === 2) trouble = (trouble + "\n" + lines.join("\n")).split("\n").slice(-4).join("\n").trim();
    for (const line of lines) console[fd === 2 ? (/^(debug|info|warn): /.exec(line)?.[1] ?? "error") : "log"](line); // std.diag.log 的级别照样分
  };
  class Exit extends Error {}
  const env = {
    basalt_write: (fd, ptr, len) => said(fd, text(ptr, len)),
    basalt_exit(code) {
      for (const fd of [1, 2]) if (waiting[fd]) said(fd, "\n");
      throw Object.assign(new Exit(code !== 0 && trouble ? trouble : `the program ended with code ${code}`), { code });
    },
    basalt_args: (ptr) => (typeof ptr === "bigint" ? 0n : 0),
    basalt_clock: (wall) => (wall ? Date.now() : performance.now()),
    basalt_offset: (seconds) => -60 * new Date(seconds * 1000).getTimezoneOffset(),
    basalt_random(ptr, len) { // 一次最多 65536 个字节
      for (let at = Number(ptr), end = at + Number(len); at < end; at += 65536)
        crypto.getRandomValues(view(Uint8Array, at, Math.min(65536, end - at)));
    },
    ...imports,
  };
  const file = typeof source === "object" && source.protocol === "file:"; // Node 里
  const bytes = file ? await (await import("node:fs/promises")).readFile(source) : await (await fetch(source)).arrayBuffer();
  const { instance } = await WebAssembly.instantiate(bytes, { env });
  const program = instance.exports;
  memory = program.memory;
  if (program._start) {
    try { program._start(); } catch (e) { if (!(e instanceof Exit) || e.code !== 0) throw e; } // main 正常走完
  }
  const put = (s) => {
    const b = encoder.encode(s), ptr = program.room(b.length);
    view(Uint8Array, ptr, b.length).set(b);
    return [ptr, b.length];
  };
  return { ...program, memory, view, text, put };
}
