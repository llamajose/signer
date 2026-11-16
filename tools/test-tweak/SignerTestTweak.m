// Test tweak for Signer's injection: shows an alert once the first view
// controller appears, hooked through CydiaSubstrate's MSHookMessageEx
// (provided at runtime by the bundled ElleKit).
#import <UIKit/UIKit.h>

extern void MSHookMessageEx(Class cls, SEL message, IMP hook, IMP *old);

static void (*orig_viewDidAppear)(UIViewController *, SEL, BOOL);
static BOOL shown;

static void hook_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    orig_viewDidAppear(self, _cmd, animated);
    if (shown || self.presentedViewController || self.view.window == nil) return;
    shown = YES;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Signer test tweak"
                         message:@"ElleKit injection works."
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

__attribute__((constructor)) static void init(void) {
    NSLog(@"[SignerTestTweak] loaded");
    MSHookMessageEx([UIViewController class], @selector(viewDidAppear:),
                    (IMP)hook_viewDidAppear, (IMP *)&orig_viewDidAppear);
}
