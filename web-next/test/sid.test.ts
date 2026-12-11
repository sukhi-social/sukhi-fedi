// SPDX-License-Identifier: AGPL-3.0-or-later
// 住所に見せる id は s1 の形。下書きの例と同じになり、UUIDv7 でないものは触らない。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { postPath, s1 } from '../server/sid.ts';

test("s1 is the draft's example, with an uppercase T for people", () => {
  assert.equal(s1('01a21aec-c46b-7226-b63c-5ab791b7584a'), 's1kon20261127T09z13b24vcf2tpy8vep2a');
});

test('what is not a UUIDv7 stays as it is', () => {
  assert.equal(s1('123456'), '123456');
  assert.equal(postPath('alice', 'x'), '/@alice/x');
});

test('a post path shows the s1 form', () => {
  assert.equal(postPath('alice', '01a21aec-c46b-7226-b63c-5ab791b7584a'), '/@alice/s1kon20261127T09z13b24vcf2tpy8vep2a');
});
