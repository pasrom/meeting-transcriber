@import Foundation;

@protocol TestBundleGuard
+ (void)install;
@end

/// Installs the guards that have to stand before the first test, in every test
/// process and whichever tests it runs. `+load` runs when the test bundle is
/// loaded; Swift has no such hook, which is all this target is for.
@interface TestBundleLoad : NSObject
@end

@implementation TestBundleLoad

+ (void)load {
    Class<TestBundleGuard> guard = NSClassFromString(@"LiveMicrophoneGuard");
    NSCAssert(guard != Nil, @"The test bundle has no LiveMicrophoneGuard");
    [guard install];
}

@end
