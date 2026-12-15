/* SPDX-License-Identifier: AGPL-3.0-or-later */
/*
 * What gen/serve.c takes from C23 that not every libc gives yet. cc.sh
 * includes this before the generated C, so the generated file stays as
 * sara2c wrote it.
 *
 * unreachable(): C23 puts it in <stddef.h>. glibc's toolchains have it; musl
 * (Alpine, where the images build) ships its own <stddef.h> without it.
 */
#ifndef SUKHI_C23_H
#define SUKHI_C23_H
#include <stddef.h>
#ifndef unreachable
#define unreachable() __builtin_unreachable()
#endif
#endif
