#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DSHQuickJSRunControl : NSObject
@property (atomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

/// Executes source in a fresh ECMAScript context with string input and bounded print output.
NSData *DSHRunQuickJS(NSString *source, NSString *input, NSTimeInterval timeout, DSHQuickJSRunControl *control);

NS_ASSUME_NONNULL_END
