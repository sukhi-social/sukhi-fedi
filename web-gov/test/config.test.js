// SPDX-License-Identifier: AGPL-3.0-or-later
import { afterEach, expect, test, vi } from 'vitest';
import { apiBaseOf, clientIdOf, config, loadConfig } from '../src/config.js';
import { applications } from '../src/api.js';

const json = (data, status = 200) => async () => new Response(JSON.stringify(data), { status });

afterEach(async () => {
  vi.unstubAllGlobals();
  await loadConfig(json({}, 404));
});

test('config.json の値で、API の行き先と client_id が決まる', async () => {
  const f = vi.fn(json({ api_base: 'https://sukhi.example/', client_id: ' abc ' }));
  await loadConfig(f);
  expect(f.mock.calls[0][0]).toBe('/config.json');
  expect(config()).toEqual({ apiBase: 'https://sukhi.example', clientId: 'abc' });

  const call = vi.fn(json([]));
  vi.stubGlobal('fetch', call);
  vi.stubGlobal('sessionStorage', { getItem: () => 'tok', setItem() {}, removeItem() {} });
  await applications.list();
  expect(call.mock.calls[0][0]).toBe('https://sukhi.example/api/admin/join_applications');
});

test('config.json が無い・JSON でない・届かないときは、ビルド時の値(既定は同じ origin)', async () => {
  await loadConfig(json({}, 404));
  expect(config()).toEqual({ apiBase: '', clientId: '' });

  await loadConfig(async () => new Response('<!doctype html>', { status: 200 }));
  expect(config()).toEqual({ apiBase: '', clientId: '' });

  await loadConfig(async () => {
    throw new TypeError('offline');
  });
  expect(config()).toEqual({ apiBase: '', clientId: '' });
});

test('形の違う値は使わない。読めた方だけ使う', async () => {
  await loadConfig(json({ api_base: 'javascript:alert(1)', client_id: 'abc' }));
  expect(config()).toEqual({ apiBase: '', clientId: 'abc' });

  await loadConfig(json({ api_base: 'https://sukhi.example', client_id: 42 }));
  expect(config()).toEqual({ apiBase: 'https://sukhi.example', clientId: '' });
});

test('apiBaseOf: http(s) だけ。query・hash・認証情報つきは受けない', () => {
  expect(apiBaseOf('https://sukhi.social')).toBe('https://sukhi.social');
  expect(apiBaseOf('https://sukhi.social/sub/')).toBe('https://sukhi.social/sub');
  expect(apiBaseOf('http://localhost:4000')).toBe('http://localhost:4000');
  expect(apiBaseOf('')).toBe('');
  expect(apiBaseOf('ftp://sukhi.social')).toBe(null);
  expect(apiBaseOf('https://sukhi.social/?x=1')).toBe(null);
  expect(apiBaseOf('https://u:p@sukhi.social')).toBe(null);
  expect(apiBaseOf('sukhi.social')).toBe(null);
  expect(apiBaseOf(undefined)).toBe(null);
  expect(clientIdOf('  ')).toBe(null);
});
