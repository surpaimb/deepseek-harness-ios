#import "DSHQuickJS.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^DSHQuickJSBindingReply)(NSData *_Nullable resultJSON, NSString *_Nullable error);
typedef void (^DSHQuickJSBindingRequest)(NSString *name, NSData *argumentJSON, DSHQuickJSBindingReply reply);

/// Runs a strict async function body. The callback must enqueue work and return without blocking.
NSData *DSHRunQuickJSBound(NSString *body, NSArray<NSString *> *toolNames, NSTimeInterval timeout,
                           BOOL discardCompletion, DSHQuickJSRunControl *control, DSHQuickJSBindingRequest request);

/// A single owner of a lazy, bounded JS context. The request callback must never block.
@interface DSHQuickJSBoundSession : NSObject
- (NSData *)runBody:(NSString *)body
          toolNames:(NSArray<NSString *> *)toolNames
            timeout:(NSTimeInterval)timeout
  discardCompletion:(BOOL)discardCompletion
            control:(DSHQuickJSRunControl *)control
            request:(DSHQuickJSBindingRequest)request NS_SWIFT_NAME(run(body:toolNames:timeout:discardCompletion:control:request:));
/// Executes a trusted scoped-REPL transform, with carry indices into its last successful run.
- (NSData *)runScopedBody:(NSString *)body
                toolNames:(NSArray<NSString *> *)toolNames
                  timeout:(NSTimeInterval)timeout
        discardCompletion:(BOOL)discardCompletion
             carryIndices:(NSArray<NSNumber *> *)carryIndices
             bindingCount:(NSUInteger)bindingCount
                  control:(DSHQuickJSRunControl *)control
                  request:(DSHQuickJSBindingRequest)request
    NS_SWIFT_NAME(runScoped(body:toolNames:timeout:discardCompletion:carryIndices:bindingCount:control:request:));
- (void)reset;
@end

NS_ASSUME_NONNULL_END
