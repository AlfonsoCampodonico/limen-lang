// The command line of an app on macOS or iOS, for limen_ui_mac.m and
// limen_ui_ios.m. Nobody starts an app with arguments, so its grants are in
// its Info.plist (LimenGrants, which selfhost/bundle.lmn writes and its
// signature covers), and the runtime takes them here as it does `--grant`
// elsewhere. What the app was started with is the program's own, which can
// grant nothing.
//
// A relative path is in `home`, the app's directory, from here on. It and the
// directories that are granted are made when they are not there.
static NSArray *ui_app_grants(void) {
  NSArray *grants = [NSBundle.mainBundle objectForInfoDictionaryKey:@"LimenGrants"];
  return [grants isKindOfClass:NSArray.class] ? grants : nil;
}
static char **ui_app_args(NSArray *grants, NSString *home, int *argc, char **argv) {
  NSFileManager *files = NSFileManager.defaultManager;
  [files createDirectoryAtPath:home withIntermediateDirectories:YES attributes:nil error:nil];
  if (!home || chdir(home.fileSystemRepresentation) != 0) fprintf(stderr, "limen: the app has no directory of its own\n");
  char **to = calloc(grants.count * 2 + (size_t)*argc + 3, sizeof *to);
  if (!to) abort();
  int n = 0;
  to[n++] = *argc > 0 ? argv[0] : "limen";
  for (NSString *g in grants) {
    if (![g isKindOfClass:NSString.class]) continue;
    NSArray *parts = [g componentsSeparatedByString:@"="];
    NSUInteger skip = [parts[0] isEqual:@"fs"] ? 1 : [parts[0] isEqual:@"folder"] ? 2 : 0;
    if (skip && parts.count > skip) {
      NSString *dir = [[parts subarrayWithRange:NSMakeRange(skip, parts.count - skip)] componentsJoinedByString:@"="];
      if ([dir hasSuffix:@":ro"]) dir = [dir substringToIndex:dir.length - 3];
      [files createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    to[n++] = "--grant";
    to[n++] = strdup(g.UTF8String);
  }
  to[n++] = "--";
  for (int i = 1; i < *argc; i++) to[n++] = argv[i];
  *argc = n;
  return to;
}
