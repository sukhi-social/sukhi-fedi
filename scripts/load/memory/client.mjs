// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The other side of memory.sh, no dependencies:
//
//   node client.mjs stub            every remote server at once: actor documents, inboxes (202)
//   node client.mjs read N          N reads, a fixed mix, 8 at a time
//   node client.mjs inbound N       N signed Creates, each from another actor
//   node client.mjs post N          N posts by load0 (each goes to every follower's host)
//   node client.mjs write N         N posts by the others, 4 at a time; the ids the server
//                                   acknowledged go to $BENCH_DIR/posted
import http from 'node:http';
import { appendFileSync, readFileSync } from 'node:fs';
import { createHash, createSign, randomUUID } from 'node:crypto';

const DIR = process.env.BENCH_DIR ?? '/tmp/bench';
const BASE = 'http://127.0.0.1:4000';
const PORT = Number(process.env.STUB_PORT ?? 8099);
const HOSTS = Number(process.env.SEED_HOSTS ?? 300);
const [cmd, count] = [process.argv[2], Number(process.argv[3] ?? 0)];
const read = (f) => readFileSync(`${DIR}/${f}`, 'utf8');

const CONTEXT = [
  'https://www.w3.org/ns/activitystreams', 'https://w3id.org/security/v1',
  { manuallyApprovesFollowers: 'as:manuallyApprovesFollowers', toot: 'http://joinmastodon.org/ns#', featured: { '@id': 'toot:featured', '@type': '@id' },
    schema: 'http://schema.org#', PropertyValue: 'schema:PropertyValue', value: 'schema:value', discoverable: 'toot:discoverable', Emoji: 'toot:Emoji',
    focalPoint: { '@container': '@list', '@id': 'toot:focalPoint' } }
];
function actor(base, name, pem) {
  const id = `${base}/users/${name}`;
  return {
    '@context': CONTEXT, id, type: 'Person', preferredUsername: name, name: `User ${name}`,
    summary: `<p>${'A person who writes about small things. '.repeat(8)}</p>`,
    following: `${id}/following`, followers: `${id}/followers`, inbox: `${id}/inbox`, outbox: `${id}/outbox`, featured: `${id}/collections/featured`,
    url: `${base}/@${name}`, manuallyApprovesFollowers: false, discoverable: true, published: '2024-01-01T00:00:00Z',
    publicKey: { id: `${id}#main-key`, owner: id, publicKeyPem: pem },
    tag: Array.from({ length: 4 }, (_, i) => ({ id: `${base}/emojis/${i}`, type: 'Emoji', name: `:e${i}:`, updated: '2024-01-01T00:00:00Z', icon: { type: 'Image', mediaType: 'image/png', url: `${base}/files/emoji${i}.png` } })),
    attachment: Array.from({ length: 4 }, (_, i) => ({ type: 'PropertyValue', name: `Link ${i}`, value: `<a href="https://example.com/${name}/${i}" rel="me nofollow noopener noreferrer" target="_blank">example.com/${name}</a>` })),
    endpoints: { sharedInbox: `${base}/inbox` },
    icon: { type: 'Image', mediaType: 'image/png', url: `${base}/files/a/${name}.png` }, image: { type: 'Image', mediaType: 'image/png', url: `${base}/files/b/${name}.png` }
  };
}

const pct = (xs, p) => xs[Math.min(xs.length - 1, Math.floor(xs.length * p))] ?? 0;
async function pool(n, width, one) {
  let next = 0; const ms = []; const codes = {}; const t0 = performance.now();
  await Promise.all(Array.from({ length: width }, async () => {
    for (let i = next++; i < n; i = next++) {
      const t = performance.now(); let s = 0;
      try { s = await one(i); } catch { s = 'err'; }
      ms.push(performance.now() - t); codes[s] = (codes[s] ?? 0) + 1;
    }
  }));
  ms.sort((a, b) => a - b);
  const sec = (performance.now() - t0) / 1000;
  console.log('LOAD ' + JSON.stringify({ cmd, n, seconds: +sec.toFixed(1), per_s: +(n / sec).toFixed(1), p50: +pct(ms, .5).toFixed(0), p95: +pct(ms, .95).toFixed(0), p99: +pct(ms, .99).toFixed(0), codes }));
}
const ip = (i) => `198.${18 + (i >> 14) % 2}.${(i >> 7) & 127}.${i & 127}`;
async function get(path, i, token) {
  const headers = { 'cf-connecting-ip': ip(i), accept: 'application/json', ...(token && { authorization: `Bearer ${token}` }) };
  for (let tries = 0; ; tries++) {
    const r = await fetch(BASE + path, { headers, signal: AbortSignal.timeout(60_000) });
    const body = await r.text();
    if (r.status !== 503 || tries > 20) return { status: r.status, body, link: r.headers.get('link') };
    const q = JSON.parse(body || '{}');
    if (q?.queue?.ticket) headers['x-queue-ticket'] = String(q.queue.ticket);
    await new Promise((f) => setTimeout(f, Math.max(100, q.retry_after_ms ?? 500)));
  }
}

if (cmd === 'stub') {
  const pem = read('actor.pub.pem'); let posts = 0;
  http.createServer((req, res) => {
    if (req.method === 'POST') { posts++; req.resume(); req.on('end', () => { res.writeHead(202); res.end(); }); return; }
    if (req.url === '/count') { res.end(String(posts)); return; }
    const m = /^\/users\/([^/#?]+)$/.exec(req.url);
    if (!m) { res.writeHead(404); res.end(); return; }
    res.writeHead(200, { 'content-type': 'application/activity+json' });
    res.end(JSON.stringify(actor(`http://${req.headers.host}`, m[1], pem)));
  }).listen(PORT, '0.0.0.0');
} else if (cmd === 'read') {
  const tokens = read('tokens').split('\n').filter(Boolean);
  // cursors walk back through the whole store, so the pages read are not the same few
  const cur = { public: null, home: tokens.map(() => null) }; const seen = []; const authors = [];
  const keep = (body) => { const xs = JSON.parse(body); if (!Array.isArray(xs)) return null;
    for (const s of xs) { if (seen.length < 5000) seen.push(s.id); else seen[Math.floor(Math.random() * 5000)] = s.id; if (s.account) { if (authors.length < 1000) authors.push(s.account.id); else authors[Math.floor(Math.random() * 1000)] = s.account.id; } }
    return xs.length ? xs.at(-1).id : null; };
  await pool(count, 8, async (i) => {
    const k = i % 10, t = i % tokens.length; let r;
    if (k < 3) { r = await get(`/api/v1/timelines/public?limit=20${cur.public ? `&max_id=${cur.public}` : ''}`, i); if (r.status === 200) cur.public = keep(r.body); }
    else if (k < 6) { r = await get(`/api/v1/timelines/home?limit=20${cur.home[t] ? `&max_id=${cur.home[t]}` : ''}`, i, tokens[t]); if (r.status === 200) cur.home[t] = keep(r.body); }
    else if (k < 8 && seen.length) r = await get(`/api/v1/statuses/${seen[(i * 31) % seen.length]}`, i, tokens[t]);
    else if (authors.length) r = await get(`/api/v1/accounts/${authors[(i * 17) % authors.length]}/statuses?limit=20`, i, tokens[t]);
    else r = await get('/api/v1/instance', i);
    return r.status;
  });
} else if (cmd === 'inbound') {
  const key = read('actor.key.pem');
  await pool(count, 8, async (i) => {
    const base = `http://r${i % HOSTS}.test:${PORT}`, id = `${base}/users/${i % 2 ? 'u' : 'x'}${i}`;
    const note = `${id}/notes/in-${randomUUID()}`;
    const body = JSON.stringify({ '@context': CONTEXT, id: `${note}/activity`, type: 'Create', actor: id, published: new Date().toISOString(), to: ['https://www.w3.org/ns/activitystreams#Public'], cc: [`${id}/followers`],
      object: { id: note, type: 'Note', attributedTo: id, content: `<p>${'words that came from far away '.repeat(6)}${i}</p>`, published: new Date().toISOString(), to: ['https://www.w3.org/ns/activitystreams#Public'], cc: [`${id}/followers`], url: note } });
    const host = process.env.BENCH_DOMAIN ?? 'bench.test', date = new Date().toUTCString();
    const digest = 'SHA-256=' + createHash('sha256').update(body).digest('base64');
    const base_ = `(request-target): post /inbox\nhost: ${host}\ndate: ${date}\ndigest: ${digest}\ncontent-type: application/activity+json`;
    const sig = createSign('RSA-SHA256').update(base_).sign(key, 'base64');
    return await new Promise((ok, no) => {
      const rq = http.request({ host: '127.0.0.1', port: 4000, path: '/inbox', method: 'POST', timeout: 60000, headers: { host, date, digest, 'content-type': 'application/activity+json', 'content-length': Buffer.byteLength(body), 'cf-connecting-ip': ip(i),
        signature: `keyId="${id}#main-key",algorithm="rsa-sha256",headers="(request-target) host date digest content-type",signature="${sig}"` } }, (res) => { let b = ''; res.on('data', (d) => (b += d)); res.on('end', () => { if (res.statusCode >= 400 && i < 3) console.log(res.statusCode, b); ok(res.statusCode); }); });
      rq.on('error', no); rq.on('timeout', () => rq.destroy(new Error('timeout'))); rq.end(body);
    });
  });
} else if (cmd === 'post') {
  const token = read('tokens').split('\n')[0];
  await pool(count, 2, async (i) => {
    const r = await fetch(`${BASE}/api/v1/statuses`, { method: 'POST', signal: AbortSignal.timeout(60_000), headers: { 'content-type': 'application/json', authorization: `Bearer ${token}`, 'cf-connecting-ip': ip(i) }, body: JSON.stringify({ status: `memory test ${i} ${'a line of an ordinary post. '.repeat(20)}`, visibility: 'public' }) });
    if (!r.ok) console.log(r.status, (await r.text()).slice(0, 300)); else await r.text();
    return r.status;
  });
} else if (cmd === 'write') {
  const tokens = read('tokens').split('\n').filter(Boolean).slice(1);
  await pool(count, 4, async (i) => {
    const r = await fetch(`${BASE}/api/v1/statuses`, { method: 'POST', signal: AbortSignal.timeout(20_000), headers: { 'content-type': 'application/json', authorization: `Bearer ${tokens[i % tokens.length]}`, 'cf-connecting-ip': ip(i) }, body: JSON.stringify({ status: `written before a kill ${i}`, visibility: 'public' }) });
    const body = await r.text();
    if (r.ok) appendFileSync(`${DIR}/posted`, JSON.parse(body).id + '\n');
    return r.status;
  });
}
