/* SPDX-License-Identifier: AGPL-3.0-or-later */
/* pn_io.h -- sara2c が出した C に、標準入出力をつなぐ runtime (ISO C23)
 *
 * 1 行に 1 つの JSON を読み、sara の Json(matrix/json.sara)にして main の関数に渡し、
 * 答えの Json を JSON にして 1 行で書く。入力が終わるまで続ける(Erlang の Port から呼ぶ形)。
 *
 * つなぎ方は build.sh: sara2c の出力の main で、`main = …` を表示する 3 行を `pn_io_serve(main の値)` に
 * 差しかえ、`int main` の前でこのファイルを #include する。pn_rt.h の関数と pn_sum_names は、その時点で見えている。
 *
 * 約束:
 *   - Json の構成子は、この名前でこの順: JNull JFalse JTrue JNum JStr JArr JObj。和の番号は名前で探す。
 *   - 数は整数だけ(int64)。小数と指数は「読めない」として答える。
 *   - 読めない行には {"error": "..."} を 1 行で答えて、次の行に進む。
 *   - sara の側の実行時エラー(pn_fail)は、標準エラーに書いて終了コード 1 で止まる。呼ぶ側は起動しなおす。
 */
#ifndef PN_IO_H
#define PN_IO_H

enum : uint8_t { PN_J_NULL = 1, PN_J_FALSE, PN_J_TRUE, PN_J_NUM, PN_J_STR, PN_J_ARR, PN_J_OBJ };
static const char *const pn_json_names[] = { nullptr, "JNull", "JFalse", "JTrue", "JNum", "JStr", "JArr", "JObj" };

/* 深すぎる入れ子は C のスタックを使いきるので、ここで止める */
enum : uint32_t { PN_JSON_MAX_DEPTH = 512 };

static uint8_t pn_json_sum;

/* pn_sum_names から Json の和を探す。名前と順が合わなければ止まる */
PN_API void pn_json_find_sum(void) {
  for (unsigned s = 1; s < 256; s++) {
    const char *const *nm = pn_sum_names[s];
    if (nm == nullptr) continue;
    bool same = true;
    for (unsigned t = 1; t <= 7; t++) {
      if (nm[t] == nullptr || strcmp(nm[t], pn_json_names[t]) != 0) { same = false; break; }
    }
    if (same) { pn_json_sum = (uint8_t)s; return; }
  }
  pn_fail("Json の型(JNull JFalse JTrue JNum JStr JArr JObj)が見つかりません。main は Json => Json にしてください");
}

PN_API pn_val pn_str_n(const char *s, size_t len) {
  if (len > UINT32_MAX) pn_fail("文字列が長すぎます");
  pn_val o = pn_alloc(PN_STR, len + 1);
  o->n = (uint32_t)len;
  memcpy((char *)o->f, s, len);
  ((char *)o->f)[len] = '\0';
  return o;
}

/* ---- 伸びる入れ物 ---- */

typedef struct { char *p; size_t n, cap; } pn_bytes;

PN_API void pn_bytes_put(pn_bytes *b, const char *s, size_t len) {
  if (b->n + len + 1 > b->cap) {
    size_t cap = b->cap ? b->cap : 64;
    while (b->n + len + 1 > cap) cap *= 2;
    char *p = realloc(b->p, cap);
    if (p == nullptr) pn_fail("メモリが足りません");
    b->p = p;
    b->cap = cap;
  }
  memcpy(b->p + b->n, s, len);
  b->n += len;
  b->p[b->n] = '\0';
}

PN_API void pn_bytes_putc(pn_bytes *b, char c) { pn_bytes_put(b, &c, 1); }

typedef struct { pn_val *p; uint32_t n, cap; } pn_vals;

PN_API void pn_vals_push(pn_vals *v, pn_val x) {
  if (v->n == v->cap) {
    uint32_t cap = v->cap ? v->cap * 2 : 8;
    pn_val *p = realloc(v->p, cap * sizeof *p);
    if (p == nullptr) pn_fail("メモリが足りません");
    v->p = p;
    v->cap = cap;
  }
  v->p[v->n++] = x;
}

PN_API void pn_vals_drop(pn_vals *v) {
  for (uint32_t i = 0; i < v->n; i++) pn_drop(v->p[i]);
  free(v->p);
  v->p = nullptr;
  v->n = v->cap = 0;
}

/* ---- 読む ---- */

typedef struct {
  const char *s;
  size_t len, pos;
  const char *err; /* 最初の誤り。nullptr なら誤りなし */
} pn_reader;

PN_API void pn_ws(pn_reader *r) {
  while (r->pos < r->len) {
    char c = r->s[r->pos];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r') r->pos++;
    else break;
  }
}

PN_API bool pn_lit(pn_reader *r, const char *w) {
  size_t k = strlen(w);
  if (r->len - r->pos >= k && memcmp(r->s + r->pos, w, k) == 0) { r->pos += k; return true; }
  return false;
}

PN_API pn_val pn_jmake(uint8_t tag, pn_val payload) { return pn_inject(pn_json_sum, tag, payload); }

PN_API void pn_utf8_put(pn_bytes *b, uint32_t c) {
  char u[4];
  if (c < 0x80) { u[0] = (char)c; pn_bytes_put(b, u, 1); }
  else if (c < 0x800) { u[0] = (char)(0xC0 | (c >> 6)); u[1] = (char)(0x80 | (c & 0x3F)); pn_bytes_put(b, u, 2); }
  else if (c < 0x10000) {
    u[0] = (char)(0xE0 | (c >> 12)); u[1] = (char)(0x80 | ((c >> 6) & 0x3F)); u[2] = (char)(0x80 | (c & 0x3F));
    pn_bytes_put(b, u, 3);
  } else {
    u[0] = (char)(0xF0 | (c >> 18)); u[1] = (char)(0x80 | ((c >> 12) & 0x3F));
    u[2] = (char)(0x80 | ((c >> 6) & 0x3F)); u[3] = (char)(0x80 | (c & 0x3F));
    pn_bytes_put(b, u, 4);
  }
}

PN_API int pn_hex4(pn_reader *r) {
  if (r->len - r->pos < 4) return -1;
  int v = 0;
  for (int i = 0; i < 4; i++) {
    char c = r->s[r->pos + i];
    int d = (c >= '0' && c <= '9') ? c - '0' : (c >= 'a' && c <= 'f') ? c - 'a' + 10 : (c >= 'A' && c <= 'F') ? c - 'A' + 10 : -1;
    if (d < 0) return -1;
    v = v * 16 + d;
  }
  r->pos += 4;
  return v;
}

/* 正しい UTF-8 の 1 文字の長さ。正しくなければ 0 */
PN_API size_t pn_utf8_len(const unsigned char *p, size_t left) {
  unsigned char c = p[0];
  size_t k;
  uint32_t cp, min;
  if (c < 0x80) return 1;
  if ((c & 0xE0) == 0xC0) { k = 2; cp = c & 0x1F; min = 0x80; }
  else if ((c & 0xF0) == 0xE0) { k = 3; cp = c & 0x0F; min = 0x800; }
  else if ((c & 0xF8) == 0xF0) { k = 4; cp = c & 0x07; min = 0x10000; }
  else return 0;
  if (left < k) return 0;
  for (size_t i = 1; i < k; i++) {
    if ((p[i] & 0xC0) != 0x80) return 0;
    cp = (cp << 6) | (p[i] & 0x3F);
  }
  if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
  return k;
}

/* 文字列を読む(最初の " は読んだあと)。正しければ out に書いて true */
PN_API bool pn_read_str(pn_reader *r, pn_bytes *out) {
  for (;;) {
    if (r->pos >= r->len) { r->err = "文字列が閉じていない"; return false; }
    unsigned char c = (unsigned char)r->s[r->pos];
    if (c == '"') { r->pos++; return true; }
    if (c < 0x20) { r->err = "文字列に制御文字がある"; return false; }
    if (c == '\\') {
      r->pos++;
      if (r->pos >= r->len) { r->err = "文字列が閉じていない"; return false; }
      char e = r->s[r->pos++];
      switch (e) {
        case '"': pn_bytes_putc(out, '"'); break;
        case '\\': pn_bytes_putc(out, '\\'); break;
        case '/': pn_bytes_putc(out, '/'); break;
        case 'b': pn_bytes_putc(out, '\b'); break;
        case 'f': pn_bytes_putc(out, '\f'); break;
        case 'n': pn_bytes_putc(out, '\n'); break;
        case 'r': pn_bytes_putc(out, '\r'); break;
        case 't': pn_bytes_putc(out, '\t'); break;
        case 'u': {
          int u = pn_hex4(r);
          if (u < 0) { r->err = "\\u のあとが 16 進の 4 桁でない"; return false; }
          uint32_t cp = (uint32_t)u;
          if (cp >= 0xD800 && cp <= 0xDBFF) {
            if (!pn_lit(r, "\\u")) { r->err = "サロゲートの組が欠けている"; return false; }
            int lo = pn_hex4(r);
            if (lo < 0xDC00 || lo > 0xDFFF) { r->err = "サロゲートの組が欠けている"; return false; }
            cp = 0x10000 + ((cp - 0xD800) << 10) + ((uint32_t)lo - 0xDC00);
          } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
            r->err = "サロゲートの組が欠けている";
            return false;
          }
          pn_utf8_put(out, cp);
          break;
        }
        default: r->err = "知らないエスケープ"; return false;
      }
      continue;
    }
    size_t k = pn_utf8_len((const unsigned char *)r->s + r->pos, r->len - r->pos);
    if (k == 0) { r->err = "UTF-8 として正しくない"; return false; }
    pn_bytes_put(out, r->s + r->pos, k);
    r->pos += k;
  }
}

PN_API pn_val pn_read_json(pn_reader *r, uint32_t depth);

PN_API pn_val pn_read_num(pn_reader *r) {
  bool neg = false;
  if (r->s[r->pos] == '-') { neg = true; r->pos++; }
  size_t start = r->pos;
  int64_t v = 0;
  while (r->pos < r->len && r->s[r->pos] >= '0' && r->s[r->pos] <= '9') {
    int64_t d = r->s[r->pos] - '0';
    if (ckd_mul(&v, v, 10) || (neg ? ckd_sub(&v, v, d) : ckd_add(&v, v, d))) { r->err = "整数が大きすぎる"; return nullptr; }
    r->pos++;
  }
  if (r->pos == start) { r->err = "数が読めない"; return nullptr; }
  if (r->pos - start > 1 && r->s[start] == '0') { r->err = "数が 0 で始まっている"; return nullptr; }
  if (r->pos < r->len && (r->s[r->pos] == '.' || r->s[r->pos] == 'e' || r->s[r->pos] == 'E')) {
    r->err = "小数と指数は読めない(整数だけ)";
    return nullptr;
  }
  return pn_jmake(PN_J_NUM, pn_int(v));
}

PN_API pn_val pn_read_arr(pn_reader *r, uint32_t depth) {
  pn_vals xs = {0};
  pn_ws(r);
  if (pn_lit(r, "]")) return pn_jmake(PN_J_ARR, pn_nil);
  for (;;) {
    pn_val x = pn_read_json(r, depth + 1);
    if (x == nullptr) { pn_vals_drop(&xs); return nullptr; }
    pn_vals_push(&xs, x);
    pn_ws(r);
    if (pn_lit(r, ",")) continue;
    if (pn_lit(r, "]")) break;
    r->err = "配列の , か ] がない";
    pn_vals_drop(&xs);
    return nullptr;
  }
  pn_val list = pn_list(xs.n, xs.p); /* 要素の持ち主はリストへ */
  free(xs.p);
  return pn_jmake(PN_J_ARR, list);
}

PN_API pn_val pn_read_obj(pn_reader *r, uint32_t depth) {
  pn_vals ps = {0};
  pn_bytes key = {0};
  pn_ws(r);
  if (pn_lit(r, "}")) return pn_jmake(PN_J_OBJ, pn_nil);
  for (;;) {
    pn_ws(r);
    key.n = 0;
    if (!pn_lit(r, "\"")) { r->err = "オブジェクトの鍵が文字列でない"; goto fail; }
    if (!pn_read_str(r, &key)) goto fail;
    pn_ws(r);
    if (!pn_lit(r, ":")) { r->err = "鍵のあとに : がない"; goto fail; }
    pn_val v = pn_read_json(r, depth + 1);
    if (v == nullptr) goto fail;
    pn_val kv[2] = { pn_str_n(key.p ? key.p : "", key.n), v };
    pn_vals_push(&ps, pn_tuple(2, kv));
    pn_ws(r);
    if (pn_lit(r, ",")) continue;
    if (pn_lit(r, "}")) break;
    r->err = "オブジェクトの , か } がない";
    goto fail;
  }
  free(key.p);
  {
    pn_val list = pn_list(ps.n, ps.p);
    free(ps.p);
    return pn_jmake(PN_J_OBJ, list);
  }
fail:
  free(key.p);
  pn_vals_drop(&ps);
  return nullptr;
}

/* 1 つの JSON の値。誤りなら nullptr で、r->err に理由 */
PN_API pn_val pn_read_json(pn_reader *r, uint32_t depth) {
  if (depth > PN_JSON_MAX_DEPTH) { r->err = "入れ子が深すぎる"; return nullptr; }
  pn_ws(r);
  if (r->pos >= r->len) { r->err = "値がない"; return nullptr; }
  char c = r->s[r->pos];
  if (c == '{') { r->pos++; return pn_read_obj(r, depth); }
  if (c == '[') { r->pos++; return pn_read_arr(r, depth); }
  if (c == '"') {
    r->pos++;
    pn_bytes b = {0};
    if (!pn_read_str(r, &b)) { free(b.p); return nullptr; }
    pn_val s = pn_str_n(b.p ? b.p : "", b.n);
    free(b.p);
    return pn_jmake(PN_J_STR, s);
  }
  if (c == '-' || (c >= '0' && c <= '9')) return pn_read_num(r);
  if (pn_lit(r, "null")) return pn_jmake(PN_J_NULL, pn_unit);
  if (pn_lit(r, "false")) return pn_jmake(PN_J_FALSE, pn_unit);
  if (pn_lit(r, "true")) return pn_jmake(PN_J_TRUE, pn_unit);
  r->err = "JSON として読めない";
  return nullptr;
}

/* ---- 書く ---- */

PN_API void pn_write_str(pn_bytes *b, const char *s, size_t len) {
  pn_bytes_putc(b, '"');
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c == '"') pn_bytes_put(b, "\\\"", 2);
    else if (c == '\\') pn_bytes_put(b, "\\\\", 2);
    else if (c == '\n') pn_bytes_put(b, "\\n", 2);
    else if (c == '\r') pn_bytes_put(b, "\\r", 2);
    else if (c == '\t') pn_bytes_put(b, "\\t", 2);
    else if (c < 0x20) {
      char u[7];
      snprintf(u, sizeof u, "\\u%04x", c);
      pn_bytes_put(b, u, 6);
    } else pn_bytes_putc(b, (char)c);
  }
  pn_bytes_putc(b, '"');
}

PN_API void pn_write_json(pn_bytes *b, pn_val v) {
  if (v->kind != PN_INJECT || v->sum != pn_json_sum) pn_fail("main の答えが Json ではありません");
  pn_val x = v->f[0];
  switch (v->tag) {
    case PN_J_NULL: pn_bytes_put(b, "null", 4); break;
    case PN_J_FALSE: pn_bytes_put(b, "false", 5); break;
    case PN_J_TRUE: pn_bytes_put(b, "true", 4); break;
    case PN_J_NUM: {
      char t[24];
      int k = snprintf(t, sizeof t, "%" PRId64, x->u.i);
      pn_bytes_put(b, t, (size_t)k);
      break;
    }
    case PN_J_STR: pn_write_str(b, pn_str_data(x), x->n); break;
    case PN_J_ARR:
      pn_bytes_putc(b, '[');
      for (uint32_t i = 0; i < x->n; i++) {
        if (i > 0) pn_bytes_putc(b, ',');
        pn_write_json(b, pn_list_at(x, i));
      }
      pn_bytes_putc(b, ']');
      break;
    case PN_J_OBJ:
      pn_bytes_putc(b, '{');
      for (uint32_t i = 0; i < x->n; i++) {
        pn_val kv = pn_list_at(x, i);
        if (i > 0) pn_bytes_putc(b, ',');
        pn_write_str(b, pn_str_data(kv->f[0]), kv->f[0]->n);
        pn_bytes_putc(b, ':');
        pn_write_json(b, kv->f[1]);
      }
      pn_bytes_putc(b, '}');
      break;
    default: pn_fail("main の答えが Json ではありません");
  }
}

/* ---- 受ける ---- */

PN_API void pn_io_error(const char *why) {
  pn_bytes b = {0};
  pn_bytes_put(&b, "{\"error\":", 9);
  pn_write_str(&b, why, strlen(why));
  pn_bytes_put(&b, "}\n", 2);
  fwrite(b.p, 1, b.n, stdout);
  fflush(stdout);
  free(b.p);
}

/* 1 行ずつ読んで、f に渡し、答えを 1 行で書く。f は借用 */
PN_API void pn_io_serve(pn_val f) {
  pn_json_find_sum();
  char *line = nullptr;
  size_t cap = 0;
  ssize_t got;
  while ((got = getline(&line, &cap, stdin)) != -1) {
    size_t len = (size_t)got;
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) len--;
    pn_reader r = { .s = line, .len = len, .pos = 0, .err = nullptr };
    pn_ws(&r);
    if (r.pos == r.len) continue; /* 空の行は読みとばす */
    pn_val q = pn_read_json(&r, 0);
    if (q != nullptr) {
      pn_ws(&r);
      if (r.pos != r.len) { pn_drop(q); q = nullptr; r.err = "値のあとに余りがある"; }
    }
    if (q == nullptr) { pn_io_error(r.err); continue; }
    pn_val a = pn_apply(pn_dup(f), q);
    pn_bytes out = {0};
    pn_write_json(&out, a);
    pn_bytes_putc(&out, '\n');
    fwrite(out.p, 1, out.n, stdout);
    fflush(stdout);
    free(out.p);
    pn_drop(a);
  }
  free(line);
}

#endif /* PN_IO_H */
