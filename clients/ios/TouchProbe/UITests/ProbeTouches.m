#import "ProbeTouches.h"

// XCUIAutomation's own event classes, which it does not declare. Looked up by name at run time.
@interface ProbePointerEventPath : NSObject
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(double)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(double)offset;
- (void)liftUpAtOffset:(double)offset;
@end

@interface ProbeSynthesizedEventRecord : NSObject
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(long long)orientation;
- (void)addPointerEventPath:(id)path;
- (BOOL)synthesizeWithError:(NSError **)error;
@end

static Class eventClass(NSString *name, NSError **error) {
    Class found = NSClassFromString(name);
    if (found == Nil && error) {
        NSString *reason = [NSString stringWithFormat:@"XCUIAutomation has no class %@", name];
        *error = [NSError errorWithDomain:@"ProbeTouches" code:1 userInfo:@{NSLocalizedDescriptionKey: reason}];
    }
    return found;
}

@implementation ProbeTouch

+ (BOOL)send:(NSArray<ProbeTouch *> *)touches error:(NSError **)error {
    Class pathClass = eventClass(@"XCPointerEventPath", error);
    if (pathClass == Nil) { return NO; }
    Class recordClass = eventClass(@"XCSynthesizedEventRecord", error);
    if (recordClass == Nil) { return NO; }
    // 1 is UIInterfaceOrientationPortrait: the test turns the simulator upright before it takes the points.
    ProbeSynthesizedEventRecord *record = [(ProbeSynthesizedEventRecord *)[recordClass alloc] initWithName:@"probe touches" interfaceOrientation:1];
    double down = 0;
    for (ProbeTouch *touch in touches) {
        double lift = down + touch.hold;
        ProbePointerEventPath *path = [(ProbePointerEventPath *)[pathClass alloc] initForTouchAtPoint:touch.start offset:down];
        if (!CGPointEqualToPoint(touch.start, touch.end)) {
            [path moveToPoint:touch.end atOffset:lift];
        }
        [path liftUpAtOffset:lift];
        [record addPointerEventPath:path];
        // A finger that comes down at the very moment the last one lifts is taken for the same one, moving.
        down = lift + 0.004;
    }
    return [record synthesizeWithError:error];
}

@end
