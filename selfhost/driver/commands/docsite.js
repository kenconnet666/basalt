// 搜名字：打几个字，照“整个相同、开头相同、里面有”排；上下键挑，回车去，Esc 收；按 / 到搜索框
const find = document.getElementById("find"), found = document.getElementById("found"), tree = document.getElementById("tree");
let at = 0;

function rank(x, q) {
  const n = x.n.toLowerCase(), last = n.slice(n.lastIndexOf(".") + 1);
  if (n === q || last === q) return 0;
  if (last.startsWith(q)) return 1;
  if (n.startsWith(q)) return 2;
  return n.includes(q) ? 3 : 9;
}

function pick(i) {
  const all = found.querySelectorAll("a");
  if (!all.length) return;
  at = (i + all.length) % all.length;
  all.forEach((a, k) => a.classList.toggle("on", k === at));
  all[at].scrollIntoView({ block: "nearest" });
}

find.addEventListener("input", () => {
  const q = find.value.trim().toLowerCase();
  found.hidden = !q;
  tree.hidden = !!q;
  found.replaceChildren();
  if (!q) return;
  const hits = names.map((x) => [rank(x, q), x]).filter((h) => h[0] < 9);
  hits.sort((a, b) => a[0] - b[0] || a[1].n.length - b[1].n.length || a[1].n.localeCompare(b[1].n));
  for (const [, x] of hits.slice(0, 60)) {
    const li = document.createElement("li"), a = document.createElement("a"), small = document.createElement("small");
    a.href = x.p + ".html" + (x.h ? "#" + encodeURIComponent(x.h) : "");
    a.textContent = x.n;
    small.textContent = x.k === "module" ? "module" : (x.k ? x.k + " · " : "") + x.p;
    a.append(small);
    li.append(a);
    found.append(li);
  }
  pick(0);
});

find.addEventListener("keydown", (e) => {
  if (e.key === "ArrowDown") pick(at + 1);
  else if (e.key === "ArrowUp") pick(at - 1);
  else if (e.key === "Enter") found.querySelectorAll("a")[at]?.click();
  else if (e.key === "Escape") { find.value = ""; find.dispatchEvent(new Event("input")); find.blur(); }
  else return;
  e.preventDefault();
});

document.addEventListener("keydown", (e) => {
  if (e.key === "/" && document.activeElement !== find) { e.preventDefault(); find.focus(); }
});
