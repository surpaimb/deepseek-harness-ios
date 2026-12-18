#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DSHPythonRunControl : NSObject
- (void)cancel;
@property (atomic, readonly, getter=isCancelled) BOOL cancelled;
@end

/// Synchronous native boundary. Invoke only from a background worker.
NSData *DSHRunBundledPython(NSString *module, NSString *input, NSArray<NSString *> *arguments,
                           NSTimeInterval timeLimit, DSHPythonRunControl *control);

/// Runs one fixed app-bundled package operation in the scoped private App Support directory.
NSData *DSHManageOfflinePythonPackages(NSString *operation, NSString *scope, NSString *input,
                                       NSTimeInterval timeLimit, DSHPythonRunControl *control);

/// Selects one reviewed package by identifier. The package runner validates it against the embedded lock.
NSData *DSHManageOfflinePythonPackage(NSString *operation, NSString *scope, NSString *packageID, NSString *input,
                                    NSTimeInterval timeLimit, DSHPythonRunControl *control);

NS_ASSUME_NONNULL_END
