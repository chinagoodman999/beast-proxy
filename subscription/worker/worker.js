// Cloudflare Worker 订阅后端（边缘常驻，无本地文件系统）。
// CONFIG / KEYS 由 build.js 从本机 keys.json、mac.yaml、ios.yaml 注入，勿手改本文件注入区。

// === 注入区开始 ===
const CONFIG = { mac: "", ios: "" };
const KEYS = [];
// === 注入区结束 ===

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
  const route = url.pathname.replace(/\/+$/, "") || "/";

  // 健康检查（不带钥匙）
  if (route === "/health") return new Response("ok", { status: 200 });

  const which = CONFIG[route.slice(1)];
  if (!which) return new Response("Not Found", { status: 404 });

  const key = url.searchParams.get("key") || "";
  if (!KEYS.some((k) => timingSafeEqual(k, key))) {
    return new Response("Forbidden", { status: 403 });
  }

  return new Response(which, {
    status: 200,
    headers: {
      "Content-Type": "text/yaml; charset=utf-8",
      "Cache-Control": "no-store",
      "Content-Disposition": `inline; filename="${route.slice(1)}.yaml"`,
    },
  });
}

export default { fetch: handle };
