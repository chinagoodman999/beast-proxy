#!/usr/bin/env node
// 本地订阅后端：带钥匙鉴权，回传 Clash 配置（Mac / iOS）。
// 仅监听 127.0.0.1，公网入口由 Cloudflare Tunnel 转发。
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const zlib = require('zlib');

const PORT = 8787;
const HOST = '127.0.0.1';
const BASE = __dirname;
const KEYS_FILE = path.join(BASE, 'keys.json');

const FILES = {
  mac: 'mac.yaml',
  ios: 'ios.yaml',
};

function loadKeys() {
  const raw = JSON.parse(fs.readFileSync(KEYS_FILE, 'utf8'));
  return Object.values(raw.keys || {}).filter(Boolean);
}

function safeEqual(a, b) {
  const ba = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  if (ba.length !== bb.length) return false;
  return crypto.timingSafeEqual(ba, bb);
}

// 轻量内存限流：按 IP 统计错误钥匙次数，防枚举
const WINDOW_MS = 60_000;
const MAX_FAIL = 10;
const fails = new Map(); // ip -> { count, resetAt }

function blocked(ip) {
  const rec = fails.get(ip);
  if (!rec) return false;
  if (Date.now() > rec.resetAt) { fails.delete(ip); return false; }
  return rec.count >= MAX_FAIL;
}

function recordFail(ip) {
  const now = Date.now();
  let rec = fails.get(ip);
  if (!rec || now > rec.resetAt) rec = { count: 0, resetAt: now + WINDOW_MS };
  rec.count += 1;
  fails.set(ip, rec);
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, { 'Content-Length': Buffer.byteLength(body), ...headers });
  res.end(body);
}

const server = http.createServer((req, res) => {
  const ip = req.socket.remoteAddress || 'unknown';
  const started = Date.now();
  const url = new URL(req.url, `http://${HOST}`);
  const route = url.pathname.replace(/\/+$/, '');

  function finish(status, bytes, note) {
    console.log(`${new Date().toISOString()} ${req.method} ${route} -> ${status} ${bytes}B ${Date.now()-started}ms ${note||''}`);
  }

  // 健康检查（不带钥匙）
  if (route === '/health') {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('ok'); finish(200, 2, 'health'); return;
  }

  const which = FILES[route.slice(1)];
  if (!which) { finish(404, 0, 'no-route'); return send(res, 404, 'Not Found'); }

  if (blocked(ip)) { finish(403, 0, 'blocked'); return send(res, 403, 'Forbidden'); }

  const key = url.searchParams.get('key') || '';
  const keys = loadKeys();
  const ok = keys.some((k) => safeEqual(k, key));
  if (!ok) { recordFail(ip); finish(403, 0, 'bad-key'); return send(res, 403, 'Forbidden'); }

  const file = path.join(BASE, which);
  fs.readFile(file, (err, data) => {
    if (err) { finish(500, 0, 'read-err'); return send(res, 500, 'Internal Error'); }
    const accept = (req.headers['accept-encoding'] || '').toLowerCase();
    let body = data, encoding = {};
    if (accept.includes('gzip')) {
      body = zlib.gzipSync(data);
      encoding = { 'Content-Encoding': 'gzip' };
    }
    send(res, 200, body, {
      'Content-Type': 'text/yaml; charset=utf-8',
      'Cache-Control': 'no-store',
      ...encoding,
      'Content-Disposition': `inline; filename="${which}"`,
    });
    finish(200, body.length, which + (encoding['Content-Encoding'] ? ' gz' : ''));
  });
});

server.listen(PORT, HOST, () => {
  console.log(`sub-server listening on ${HOST}:${PORT}`);
});
