'use strict';
/**
 * 华为云 FunctionGraph（华东-上海一）：接口式扫源（移植自 media-list/scripts/cloud/scan_sources.ps1）
 * 触发：TIMER 每日 02:30
 *
 * 规则：
 *   1. 从 media-list 读 config/stations.json + config/station_map.json，枚举源站编号
 *   2. 每个编号：取 m3u8（master 最多降 3 层）→ 取首个分片（Range 0-1MB）→ 大小 >= MIN_SEG 判活
 *   3. 按 station_map 认台名：认得出的进 candidates，认不出的进 pending
 *   4. 写回 out/candidates.json + out/pending.m3u（alive=0 时不覆盖，零结果保护）
 *   5. 发 repository_dispatch chain-queue 给 media-maintain，立刻建队，不等 GitHub cron
 *
 * 为什么在华为云跑：source 是国内运营商 EPG 接口，GitHub runner 出口全 0（实测 0/913）
 */
const http = require('http');
const https = require('https');

const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

const CFG = {
  repo: process.env.REPO || '17993040/media-list',
  queueRepo: process.env.QUEUE_REPO || '17993040/media-maintain',
  token: process.env.GH_PAT || '',
  minSeg: parseInt(process.env.MIN_SEG || '8192', 10),
  conc: parseInt(process.env.CONC || '16', 10),
  limit: parseInt(process.env.LIMIT || '0', 10),
  push: (process.env.PUSH || '1') === '1',
  dispatch: (process.env.DISPATCH || '1') === '1',
  m3uTimeout: parseInt(process.env.M3U_TIMEOUT || '7000', 10),
  segTimeout: parseInt(process.env.SEG_TIMEOUT || '8000', 10)
};

// ---------- 基础 HTTP ----------
function rawGet(url, timeout, maxBytes) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (o) => { if (!done) { done = true; resolve(o); } };
    let lib = http;
    if (url.indexOf('https:') === 0) lib = https;
    let req;
    try {
      req = lib.get(url, { headers: { 'User-Agent': UA, 'Accept': '*/*' }, timeout: timeout }, (res) => {
        if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
          res.resume();
          const next = new URL(res.headers.location, url).toString();
          finish({ redirect: next });
          return;
        }
        const chunks = [];
        let n = 0;
        res.on('data', (d) => {
          n += d.length;
          if (chunks.length < 64 && n <= (maxBytes || 262144)) chunks.push(d);
          if (maxBytes && n >= maxBytes) {
            try { req.destroy(); } catch (e) {}
            finish({ code: res.statusCode, size: n, body: Buffer.concat(chunks).toString('utf8') });
          }
        });
        res.on('end', () => finish({ code: res.statusCode, size: n, body: Buffer.concat(chunks).toString('utf8') }));
      });
      req.on('timeout', () => { try { req.destroy(); } catch (e) {} finish({ code: 0, size: 0, timeout: true }); });
      req.on('error', (e) => finish({ code: 0, size: 0, err: String(e.message || e).slice(0, 60) }));
    } catch (e) {
      finish({ code: 0, size: 0, err: 'throw' });
    }
  });
}

async function getFollow(url, timeout, maxBytes, hops) {
  let u = url;
  for (let i = 0; i < (hops || 3); i++) {
    const r = await rawGet(u, timeout, maxBytes);
    if (r.redirect) { u = r.redirect; continue; }
    r.finalUrl = u;
    return r;
  }
  return { code: 0, size: 0, err: 'redirect-loop' };
}

// 分片只数大小，拿够 minSeg 就断
function segSize(url, timeout, minSeg) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (n) => { if (!done) { done = true; resolve(n); } };
    let lib = http;
    if (url.indexOf('https:') === 0) lib = https;
    let req;
    try {
      req = lib.get(url, {
        headers: { 'User-Agent': UA, 'Range': 'bytes=0-1048575', 'Accept': '*/*' },
        timeout: timeout
      }, (res) => {
        if (res.statusCode !== 200 && res.statusCode !== 206) { res.resume(); finish(0); return; }
        let n = 0;
        res.on('data', (d) => {
          n += d.length;
          if (n >= minSeg) { try { req.destroy(); } catch (e) {} finish(n); }
        });
        res.on('end', () => finish(n));
      });
      req.on('timeout', () => { try { req.destroy(); } catch (e) {} finish(0); });
      req.on('error', () => finish(0));
    } catch (e) {
      finish(0);
    }
  });
}

// ---------- GitHub ----------
function gh(method, path, body, accept) {
  return new Promise((resolve, reject) => {
    const data = body ? JSON.stringify(body) : null;
    const req = https.request({
      host: 'api.github.com',
      path: path,
      method: method,
      headers: Object.assign({
        'User-Agent': 'scan-cn',
        'Authorization': 'token ' + CFG.token,
        'Accept': accept || 'application/vnd.github+json'
      }, data ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(data) } : {})
    }, (res) => {
      let buf = '';
      res.on('data', (d) => { buf += d; });
      res.on('end', () => resolve({ status: res.statusCode, body: buf }));
    });
    req.on('error', reject);
    if (data) req.write(data);
    req.end();
  });
}

async function ghJson(path) {
  const r = await gh('GET', path);
  if (r.status !== 200) throw new Error('GET ' + path + ' -> ' + r.status);
  return JSON.parse(r.body);
}

async function ghPut(path, contentBuf, message) {
  let sha = null;
  const head = await gh('GET', path);
  if (head.status === 200) sha = JSON.parse(head.body).sha;
  const body = {
    message: message,
    content: Buffer.from(contentBuf).toString('base64'),
    branch: 'main'
  };
  if (sha) body.sha = sha;
  const r = await gh('PUT', path, body);
  return r.status;
}

// ---------- 单条判活 ----------
async function checkOne(t) {
  let u = t.url;
  let segs = [];
  let mediaUrl = null;
  for (let depth = 0; depth < 3; depth++) {
    const h = await getFollow(u, CFG.m3uTimeout, 131072, 3);
    if (h.code !== 200 && h.code !== 206) return null;
    const txt = h.body || '';
    if (txt.indexOf('#EXTM3U') < 0) return null;
    segs = txt.split(/\r?\n/).map((s) => s.trim()).filter((s) => s && s.charAt(0) !== '#');
    if (!segs.length) return null;
    if (txt.indexOf('#EXT-X-STREAM-INF') >= 0) {
      u = new URL(segs[0], h.finalUrl).toString();
      continue;
    }
    mediaUrl = h.finalUrl;
    break;
  }
  if (!mediaUrl) return null;
  const segUrl = new URL(segs[0], mediaUrl).toString();
  const size = await segSize(segUrl, CFG.segTimeout, CFG.minSeg);
  if (size < CFG.minSeg) return null;
  return { station: t.station, id: t.id, url: t.url, size: size, segs: segs.length };
}

async function runHost(list, sink) {
  for (let i = 0; i < list.length; i++) {
    const r = await checkOne(list[i]);
    if (r) sink.push(r);
  }
  return sink.length;
}

// ---------- 主流程 ----------
exports.handler = async (event, context) => {
  const started = Date.now();
  const log = [];

  const stations = (await ghJson('/repos/' + CFG.repo + '/contents/config/stations.json')).content;
  const mapRaw = (await ghJson('/repos/' + CFG.repo + '/contents/config/station_map.json')).content;
  const stationsObj = JSON.parse(Buffer.from(stations, 'base64').toString('utf8'));
  const mapObj = JSON.parse(Buffer.from(mapRaw, 'base64').toString('utf8')).map || {};

  const targets = [];
  for (const st of (stationsObj.stations || [])) {
    if (st.enabled !== true) continue;
    const from = parseInt(st.from, 10), to = parseInt(st.to, 10);
    const pad = parseInt(st.pad || 4, 10);
    const step = parseInt(st.step || 1, 10);
    for (let i = from; i <= to; i += step) {
      const id = String(i).padStart(pad, '0');
      targets.push({ station: st.key, id: id, url: st.base.replace('{id}', id) });
    }
  }
  log.push('待扫 ' + targets.length + ' 个编号，源站 ' + (stationsObj.stations || []).length + ' 个');

  const work = CFG.limit > 0 ? targets.slice(0, CFG.limit) : targets;

  // 按 host 分组，host 之间并发（上限 CFG.conc），host 内串行
  const groups = {};
  for (const t of work) {
    let h = '?';
    try { h = new URL(t.url).host; } catch (e) {}
    (groups[h] = groups[h] || []).push(t);
  }
  const hostKeys = Object.keys(groups);
  const alive = [];
  let hi = 0;
  async function worker() {
    while (hi < hostKeys.length) {
      const k = hostKeys[hi++];
      const before = alive.length;
      await runHost(groups[k], alive);
      log.push('  ' + k + ' 活 ' + (alive.length - before) + '/' + groups[k].length);
    }
  }
  const workers = [];
  for (let i = 0; i < Math.min(CFG.conc, hostKeys.length); i++) workers.push(worker());
  await Promise.all(workers);

  // 认台
  const cand = [], pend = [];
  for (const a of alive) {
    const m = mapObj[a.station];
    const nm = m && m[a.id] ? m[a.id] : null;
    if (nm) cand.push({ name: nm, url: a.url, station: a.station, id: a.id, size: a.size });
    else pend.push({ station: a.station, id: a.id, url: a.url, size: a.size });
  }

  const now = new Date(Date.now() + 8 * 3600 * 1000);
  const ts = now.toISOString().replace('T', ' ').slice(0, 19);
  log.push('扫描 ' + work.length + '  活 ' + alive.length + '  认出台 ' + cand.length + '  待认台 ' + pend.length);

  let pushed = null;
  if (CFG.push && alive.length > 0) {
    const res = { ts: ts, scanned: work.length, alive: alive.length, candidates: cand, pending: pend };
    const st1 = await ghPut('/repos/' + CFG.repo + '/contents/out/candidates.json',
      JSON.stringify(res, null, 1), 'scan-cn: 候选 ' + alive.length + ' 条 (' + ts + ' +08:00)');
    pushed = { candidates: st1 };
    log.push('candidates.json 提交: ' + st1);
  } else if (alive.length === 0) {
    log.push('零结果保护：不覆盖 candidates.json');
  }

  let dispatched = null;
  if (CFG.dispatch) {
    const r = await gh('POST', '/repos/' + CFG.queueRepo + '/dispatches', { event_type: 'chain-queue' });
    dispatched = r.status;
    log.push('触发 chain-queue: ' + r.status);
  }

  log.push('耗时 ' + Math.round((Date.now() - started) / 1000) + 's');
  return {
    statusCode: 200,
    body: JSON.stringify({
      ts: ts,
      scanned: work.length,
      alive: alive.length,
      candidates: cand.length,
      pending: pend.length,
      pushed: pushed,
      dispatched: dispatched,
      byName: cand.reduce((m, c) => { m[c.name] = (m[c.name] || 0) + 1; return m; }, {}),
      log: log
    })
  };
};