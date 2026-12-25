#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One finger of a synthesized event: down at `start`, moved to `end` and lifted `hold` seconds later.
/// Points are screen points.
@interface ProbeTouch : NSObject
@property(nonatomic) CGPoint start;
@property(nonatomic) CGPoint end;
@property(nonatomic) double hold;
/// Plays the touches as one event, each coming down as the one before it lifts, and does not wait for the
/// app to be idle first: the test's own `tap()` does, so it cannot keep a pace. The event player runs the
/// fingers of one event one straight after another whatever times they are given, so time between two
/// touches has to be a touch as well.
+ (BOOL)send:(NSArray<ProbeTouch *> *)touches error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
