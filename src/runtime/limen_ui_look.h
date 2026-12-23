/* The std `ui` module: the measures every backend goes by, in points, so that
   a window looks as one thing on each platform and alike on all of them. The
   widgets, fonts and colours are the platform's own; what is here is what lies
   between them. Pasted into the backends (selfhost/sources.lmn), and written
   down for programs in SPEC.md, `ui`, "How it looks".

   Colours are asked for by what they are for, never by value: the platform's
   label for text, its secondary label for a Note, an icon and a count, its
   accent for what is chosen and for the button Enter presses, and nothing
   else in colour. */
#if defined(__APPLE__) && TARGET_OS_IPHONE
enum {
  UI_ROOM = 16,        /* around the page */
  UI_GAP = 16,         /* between the nodes of a Column */
  UI_NEAR = 8,         /* between those of a Row, and a title and its Group */
  UI_CARD_SIDE = 16,   /* in a Group, beside a line, and in a list and a text */
  UI_CARD_LINE = 4,    /* and above and below it */
  UI_LINE = 44,        /* a line, a field and a button: what a finger needs */
  UI_ROUND = 22,       /* the corners of a ground: a field's are its half circles */
};
#else
enum {
  UI_ROOM = 20,
  UI_GAP = 12,
  UI_NEAR = 8,
  UI_CARD_SIDE = 12,
  UI_CARD_LINE = 8,
  UI_LINE = 30,
  UI_ROUND = 10,
};
#endif
