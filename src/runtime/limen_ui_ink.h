/* The colours a program with windows has of its own, for the three backends;
   it is pasted into each (selfhost/sources.lmn). They are given before the
   first window opens, one for light and one for dark, as 0xrrggbb. */
#include <stdint.h>
static uint32_t uk_own[14][2];   /* by the numbers of limen_ui_draw.h, less their sign */
static int uk_has[14];
void limen_ui_ink(int64_t which, int64_t light, int64_t dark) {
  if (which > -1 || which < -13) return;
  uk_own[-which][0] = (uint32_t)light;
  uk_own[-which][1] = (uint32_t)dark;
  __atomic_store_n(&uk_has[-which], 1, __ATOMIC_RELEASE);
}
static int ui_has_ink(int64_t which) { return which <= -1 && which >= -13 && __atomic_load_n(&uk_has[-which], __ATOMIC_ACQUIRE); }
