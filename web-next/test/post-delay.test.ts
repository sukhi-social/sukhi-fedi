// SPDX-License-Identifier: AGPL-3.0-or-later
// 預かりの分が、gateway の「5 分より近い予約は断る」に当たらないこと。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { MIN_POST_DELAY, postDelay } from '../server/config.ts';

test('postDelay: 1〜5 分は、gateway に断られない分まで上がる', () => {
  for (const raw of ['1', '4', '5', '5.5']) assert.equal(postDelay(raw), MIN_POST_DELAY);
  assert.ok(MIN_POST_DELAY > 5);
});

test('postDelay: 0 は預からない。長い分はそのまま', () => {
  assert.equal(postDelay('0'), 0);
  assert.equal(postDelay('15'), 15);
  assert.equal(postDelay('60'), 60);
});

test('postDelay: 無いとき、数でないとき、負のときは既定の 15', () => {
  assert.equal(postDelay(undefined), 15);
  assert.equal(postDelay('abc'), 15);
  assert.equal(postDelay('-3'), 15);
});
