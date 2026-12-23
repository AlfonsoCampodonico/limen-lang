#import <UIKit/UIKit.h>
@interface Ed : UITextView
@property NSUndoManager *own;
@end
@implementation Ed
- (NSUndoManager *)undoManager { return self.own ?: super.undoManager; }
@end
static UIWindow *win;
static void later(double s, void (^b)(void)) { dispatch_after(dispatch_time(0, s * 1e9), dispatch_get_main_queue(), b); }
static NSArray *names;
static void trial(int i, BOOL own) {
  if (i >= (int)names.count) { if (own) exit(0); trial(0, YES); return; }
  Ed *t = [[Ed alloc] initWithFrame:CGRectMake(0, 0, 300, 300)];
  if (own) t.own = [[NSUndoManager alloc] init];
  [win.rootViewController.view addSubview:t];
  [t becomeFirstResponder];
  [t insertText:@"one"];
  later(0.15, ^{
    NSUndoManager *m = t.undoManager;
    long l0 = m.groupingLevel;
    NSRange r = t.selectedRange;
    switch (i) {
      case 1: t.selectedRange = NSMakeRange(0, 0); t.selectedRange = r; break;
      case 2: [t resignFirstResponder]; [t becomeFirstResponder]; break;
      case 3: [t.inputDelegate selectionWillChange:t]; [t.inputDelegate selectionDidChange:t]; break;
      case 4: [t unmarkText]; break;
      case 5: [t.inputDelegate textWillChange:t]; [t.inputDelegate textDidChange:t]; break;
      case 6: t.selectedTextRange = [t textRangeFromPosition:t.beginningOfDocument toPosition:t.beginningOfDocument]; t.selectedRange = r; break;
      case 7: { NSString *s = t.text; [m disableUndoRegistration]; t.text = s; [m enableUndoRegistration]; t.selectedRange = r; break; }
      case 8: t.editable = NO; t.editable = YES; break;
      case 9: [t insertText:@"\n"]; [m undo]; break;
      case 10: [m beginUndoGrouping]; [m endUndoGrouping]; break;
      case 11: [m setActionName:@"x"]; [t setMarkedText:@"" selectedRange:NSMakeRange(0,0)]; [t unmarkText]; break;
    }
    long l1 = m.groupingLevel;
    later(0.15, ^{
      long l2 = m.groupingLevel;
      @try {
        [t insertText:@"two"];
        later(0.1, ^{
          @try { [m undo]; } @catch (NSException *e) { fprintf(stderr, "undo raised "); }
          fprintf(stderr, "own %d %-14s levels %ld %ld %ld after one undo [%s] can %d\n", own, [names[i] UTF8String], l0, l1, l2, t.text.UTF8String, m.canUndo);
          [t removeFromSuperview];
          trial(i + 1, own);
        });
      } @catch (NSException *e) { fprintf(stderr, "%s raised\n", [names[i] UTF8String]); trial(i + 1, own); }
    });
  });
}
@interface S : UIResponder <UIWindowSceneDelegate> @end
@implementation S
- (void)scene:(UIScene *)s willConnectToSession:(UISceneSession *)x options:(UISceneConnectionOptions *)o {
  win = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s];
  win.rootViewController = [UIViewController new];
  [win makeKeyAndVisible];
  names = @[@"nothing", @"selectedRange", @"responder", @"selWill", @"unmark", @"textWill", @"selTextRange", @"text", @"editable", @"newline-undo", @"group", @"marked"];
  later(0.5, ^{ trial(0, NO); });
}
@end
@interface A : UIResponder <UIApplicationDelegate> @end
@implementation A
- (UISceneConfiguration *)application:(UIApplication *)a configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
  UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:nil sessionRole:s.role]; c.delegateClass = S.class; return c;
}
@end
int main(int n, char **v) { [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"p"]; return UIApplicationMain(n, v, nil, @"A"); }
