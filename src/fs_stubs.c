/* The file operations the OCaml compiler makes through the native
   runtime's own code (runtime/limen_sandbox.h), so it reaches files as a
   Limen program does: Caps.fs_op, Caps.fs_stat and Caps.mtime_ms. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <caml/address_class.h>
#include <caml/alloc.h>
#include <caml/bigarray.h>
#include <caml/callback.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>

#include <caml/fail.h>
#include "runtime/limen_sandbox.h"
#include "runtime/limen_core_inline.h"
#include "runtime/limen_core.h"
/* A file's modification time in whole milliseconds, as the native runtime's
   Fs.info gives it: OCaml's Unix.stat has it only as a float, which cannot
   always give the same millisecond back (lc_mtime_ms). Follows links; -1
   when the file cannot be read.
   limen_mtime_ms : string -> int */
value limen_mtime_ms(value path) {
  CAMLparam1(path);
  struct stat st;
  if (stat(String_val(path), &st) != 0) CAMLreturn(Val_long(-1));
  CAMLreturn(Val_long(lc_mtime_ms(&st)));
}

/* Fs for the compiler itself (Caps: the build cache, the package index):
   the same walk through directory descriptors as the native runtime
   (w_fs_at and the functions after it in limen_sandbox.h), so both reach
   the same files and say the same things. `top` is the granted directory, `root` the capability's.
   limen_fs_op : int -> string -> string -> string -> string -> int * string
   op: 0 read, 1 write, 2 append, 3 list (names separated by NUL bytes),
   4 remove, 5 make_dir, 6 rename (a to b), 7 full_path, 8 under (kind 0
   and the new root, or kind 1: not inside), 9 read_at, 10 copy (a to b),
   11 touch, 12 set_executable (b is "1" to set, "0" to clear), 13
   read_link. b is the data for write and append. The int is 0 for Ok (the string is the result), 1 for Denied and
   2 for Failed (the string is the message). */
#include <dirent.h>
static value limen_fs_pair(int kind, const char *s, size_t n) {
  CAMLparam0();
  CAMLlocal2(r, str);
  str = caml_alloc_initialized_string(n, s);
  r = caml_alloc_tuple(2);
  Store_field(r, 0, Val_int(kind));
  Store_field(r, 1, str);
  CAMLreturn(r);
}
value limen_fs_op(value op, value top, value root, value a, value b) {
  CAMLparam5(op, top, root, a, b);
  CAMLlocal1(r);
  const char *t = String_val(top), *ro = String_val(root);
  const char *ap = String_val(a);
  size_t an = caml_string_length(a);
  WFsErr e;
  e.kind = 2; e.msg[0] = 0;
  switch (Int_val(op)) {
    case 0: {
      int fd = w_fs_open(t, ro, ap, an, W_FS_READ, &e);
      if (fd < 0) break;
      size_t cap = 65536, n = 0;
      char *buf = (char *)w_sb_alloc(cap);
      for (;;) {
        if (n == cap) { cap *= 2; buf = (char *)realloc(buf, cap); if (!buf) w_sb_oom(); }
        ssize_t k = read(fd, buf + n, cap - n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) break;
        n += (size_t)k;
      }
      close(fd);
      r = limen_fs_pair(0, buf, n);
      free(buf);
      CAMLreturn(r);
    }
    case 1: case 2: {
      int fd = w_fs_open(t, ro, ap, an, Int_val(op) == 1 ? W_FS_WRITE : W_FS_APPEND, &e);
      if (fd < 0) break;
      /* the data is copied: the OCaml string may move while write waits */
      size_t n = caml_string_length(b);
      char *d = (char *)w_sb_alloc(n);
      memcpy(d, String_val(b), n);
      int err = w_fs_write_all(fd, d, n);
      free(d);
      close(fd);
      if (err) { e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: `%.*s`: %s", (int)an, ap, strerror(err)); break; }
      CAMLreturn(limen_fs_pair(0, "", 0));
    }
    case 3: {
      DIR *d = w_fs_opendir(t, ro, ap, an, &e);
      if (!d) break;
      size_t cap = 256, n = 0;
      char *buf = (char *)w_sb_alloc(cap);
      struct dirent *de;
      while ((de = readdir(d))) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        size_t l = strlen(de->d_name);
        while (n + l + 1 > cap) { cap *= 2; buf = (char *)realloc(buf, cap); if (!buf) w_sb_oom(); }
        memcpy(buf + n, de->d_name, l + 1);
        n += l + 1;
      }
      closedir(d);
      r = limen_fs_pair(0, buf, n);
      free(buf);
      CAMLreturn(r);
    }
    case 9: {
      /* read_at: b is "OFFSET COUNT" */
      long long off = -1, cnt = -1;
      if (sscanf(String_val(b), "%lld %lld", &off, &cnt) != 2 || off < 0 || cnt < 0) {
        e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: read_at needs an offset and a count of at least 0"); break;
      }
      if (cnt > (64LL << 20)) { e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: read_at reads at most 64 MB at a time"); break; }
      int fd = w_fs_open(t, ro, ap, an, W_FS_READ, &e);
      if (fd < 0) break;
      char *buf = (char *)w_sb_alloc(cnt > 0 ? (size_t)cnt : 1);
      long long got = 0;
      int err = 0;
      while (got < cnt) {
        ssize_t k = pread(fd, buf + got, (size_t)(cnt - got), (off_t)(off + got));
        if (k < 0 && errno == EINTR) continue;
        if (k < 0) { err = errno; break; }
        if (k == 0) break;
        got += k;
      }
      close(fd);
      if (err) { free(buf); e.kind = 2; snprintf(e.msg, sizeof e.msg, "fs: `%.*s`: %s", (int)an, ap, strerror(err)); break; }
      r = limen_fs_pair(0, buf, (size_t)got);
      free(buf);
      CAMLreturn(r);
    }
    case 4: if (w_fs_remove(t, ro, ap, an, &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0)); break;
    case 5: if (w_fs_mkdir(t, ro, ap, an, &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0)); break;
    case 6:
      if (w_fs_rename(t, ro, ap, an, String_val(b), caml_string_length(b), &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0));
      break;
    case 7: {
      char *p = w_fs_full_path(t, ro, ap, an, &e);
      if (!p) break;
      r = limen_fs_pair(0, p, strlen(p));
      free(p);
      CAMLreturn(r);
    }
    case 10:
      if (w_fs_copy(t, ro, ap, an, String_val(b), caml_string_length(b), &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0));
      break;
    case 11: if (w_fs_touch(t, ro, ap, an, &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0)); break;
    case 12:
      if (w_fs_set_executable(t, ro, ap, an, String_val(b)[0] == '1', &e) == 0) CAMLreturn(limen_fs_pair(0, "", 0));
      break;
    case 13: {
      size_t n;
      char *p = w_fs_read_link(t, ro, ap, an, &n, &e);
      if (!p) break;
      r = limen_fs_pair(0, p, n);
      free(p);
      CAMLreturn(r);
    }
    case 8: {
      char *p = w_fs_under(t, ro, ap, an);
      if (!p) CAMLreturn(limen_fs_pair(1, "", 0));
      r = limen_fs_pair(0, p, strlen(p));
      free(p);
      CAMLreturn(r);
    }
  }
  CAMLreturn(limen_fs_pair(e.kind, e.msg, strlen(e.msg)));
}

/* What a path names, following links, as Fs.info, exists and is_dir see it.
   limen_fs_stat : string -> string -> string -> int * string * int * int * bool * bool
   (kind and message as limen_fs_op, size, modification time in
   milliseconds, is a file, is a directory) */
value limen_fs_stat(value top, value root, value rel) {
  CAMLparam3(top, root, rel);
  CAMLlocal2(r, m);
  WFsErr e;
  struct stat st;
  int rc = w_fs_stat(String_val(top), String_val(root), String_val(rel), caml_string_length(rel), &st, &e);
  r = caml_alloc_tuple(6);
  if (rc != 0) {
    m = caml_copy_string(e.msg);
    Store_field(r, 0, Val_int(e.kind)); Store_field(r, 1, m);
    Store_field(r, 2, Val_long(0)); Store_field(r, 3, Val_long(0)); Store_field(r, 4, Val_false); Store_field(r, 5, Val_false);
    CAMLreturn(r);
  }
  int64_t ms = lc_mtime_ms(&st);
  m = caml_copy_string("");
  Store_field(r, 0, Val_int(0)); Store_field(r, 1, m);
  Store_field(r, 2, Val_long((intnat)st.st_size)); Store_field(r, 3, Val_long((intnat)ms));
  Store_field(r, 4, Val_bool(S_ISREG(st.st_mode))); Store_field(r, 5, Val_bool(S_ISDIR(st.st_mode)));
  CAMLreturn(r);
}

