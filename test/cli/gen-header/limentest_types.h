#pragma once
#include <stdarg.h>
#include <stdint.h>

typedef struct { int32_t a, b, c; } T3;
typedef struct { int64_t n; double x; } NX;
typedef struct Big {
  int32_t a;
  int64_t b;
  int32_t on;
  void *h;
  double x;
} Big;
struct vt_bits { unsigned lo : 3, hi : 5; char name[6]; union { int i; double d; } u; };
