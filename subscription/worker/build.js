#!/usr/bin/env node
// 本机构建脚本：把本地钥匙与两份订阅配置内嵌进 Worker 边缘脚本，输出 dist/worker.js。
// 运行：/opt/homebrew/bin/node worker/build.js
const fs = require("fs");
const path = require("path");

const BASE = path.join(__dirname, "..");

// 转义模板字符串：反斜杠、反引号、${ 序列
const esc = (s) =>
  s.replace(/\\/g, "\\\\").replace(/`/g, "\\`").replace(/\$\{/g, "\\${");

const keysRaw = JSON.parse(fs.readFileSync(path.join(BASE, "keys.json"), "utf8"));
const keys = Object.values(keysRaw.keys || {}).filter(Boolean);
const mac = fs.readFileSync(path.join(BASE, "mac.yaml"), "utf8");
const ios = fs.readFileSync(path.join(BASE, "ios.yaml"), "utf8");

const tmpl = fs.readFileSync(path.join(__dirname, "worker.js"), "utf8");

const out = tmpl
  .replace(
    "const CONFIG = { mac: \"\", ios: \"\" };",
    "const CONFIG = { mac: `" + esc(mac) + "`, ios: `" + esc(ios) + "` };",
  )
  .replace("const KEYS = [];", "const KEYS = " + JSON.stringify(keys) + ";");

fs.mkdirSync(path.join(__dirname, "dist"), { recursive: true });
fs.writeFileSync(path.join(__dirname, "dist", "worker.js"), out);

// === Pages Functions 形态（/functions/[[catchall]].js，onRequest 导出）===
const funcBody = `const CONFIG = { mac: \`${esc(mac)}\`, ios: \`${esc(ios)}\` };
const KEYS = ${JSON.stringify(keys)};

function timingSafeEqual(a, b) {
  a = String(a);
  b = String(b);
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function handle(req) {
  const url = new URL(req.url);
  const route = url.pathname.replace(/\\/+$/, "") || "/";
  if (route === "/health") return new Response("ok", { status: 200 });
  const which = CONFIG[route.slice(1)];
  if (!which) return new Response("Not Found", { status: 404 });
  const key = url.searchParams.get("key") || "";
  if (!KEYS.some((k) => timingSafeEqual(k, key))) return new Response("Forbidden", { status: 403 });
  return new Response(which, {
    status: 200,
    headers: {
      "Content-Type": "text/yaml; charset=utf-8",
      "Cache-Control": "no-store",
      "Content-Disposition": \`inline; filename="\${route.slice(1)}.yaml"\`,
    },
  });
}

export async function onRequest(context) {
  return handle(context.request);
}
`;

const pagesDir = path.join(__dirname, "dist", "pages");
const funcDir = path.join(pagesDir, "functions");
fs.mkdirSync(funcDir, { recursive: true });
// 清理根目录可能残留的 advanced mode _worker.js，避免与 /functions 冲突
const oldWorker = path.join(pagesDir, "_worker.js");
if (fs.existsSync(oldWorker)) fs.unlinkSync(oldWorker);
fs.writeFileSync(path.join(funcDir, "[[catchall]].js"), funcBody);

// 只打印体积与路由，不打印钥匙/配置明文
console.log("built dist/worker.js", Buffer.byteLength(out), "bytes; routes: /mac /ios /health; keys:", keys.length);
console.log("built Pages Functions: functions/[[catchall]].js", Buffer.byteLength(funcBody), "bytes");
