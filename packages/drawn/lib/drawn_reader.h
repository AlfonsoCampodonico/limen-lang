// Between drawn_linux.c and drawn_reader.c, the process that talks with screen
// readers. Each message to it is its kind and how many bytes follow, both
// UInt32, and those; each one back is a ReaderDid and its text.
#include <stdint.h>

enum {
  READER_NAMES,     // the program's name, a 0, and the window's title
  READER_WINDOW,    // a ReaderWindow; the first one makes the window known
  READER_OUTLINE,   // as window.lmn packs it
  READER_FIELD,     // a ReaderField and the field's text
};
// in pixels, its place that on the screen
typedef struct { double scale; int32_t x, y, w, h, active, pad; } ReaderWindow;
// `from`, `to` and `caret` are bytes, the place is in points
typedef struct { uint32_t id; int32_t on, from, to, caret; float x, y, tall; } ReaderField;

enum { READER_HERE, READER_CLICK, READER_SHOW, READER_SAY, READER_PART, READER_TYPED, READER_ERASE };
typedef struct { int32_t what; uint32_t len; double x, y; } ReaderDid;

// Starts it, before the sandbox and before there is a second thread: this end
// of the line to it, or -1.
int drawn_reader(void);
