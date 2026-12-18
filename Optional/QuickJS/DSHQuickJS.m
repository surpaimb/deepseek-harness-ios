#import "DSHQuickJS.h"
#include "quickjs.h"
#include <math.h>

@interface DSHQuickJSRunControl ()
@property (atomic, readwrite, getter=isCancelled) BOOL cancelled;
@end

@implementation DSHQuickJSRunControl
- (void)cancel { self.cancelled = YES; }
@end

static const size_t outputLimit = 8 * 1024;

typedef struct {
    __unsafe_unretained DSHQuickJSRunControl *control;
    __unsafe_unretained NSMutableData *output;
    NSTimeInterval deadline;
    BOOL truncated;
} RunScope;

static int isInterrupted(JSRuntime *runtime, void *opaque) {
    RunScope *scope = opaque;
    return scope->control.isCancelled || NSProcessInfo.processInfo.systemUptime >= scope->deadline;
}

static void appendOutput(RunScope *scope, const char *text, size_t size) {
    if (scope->truncated) return;
    size_t count = MIN(size, outputLimit - scope->output.length);
    if (count < size) {
        scope->truncated = YES;
        while (count > 0 && (((unsigned char)text[count] & 0xc0) == 0x80)) count--;
    }
    if (count > 0) [scope->output appendBytes:text length:count];
}

static JSValue printText(JSContext *context, JSValueConst receiver, int argc, JSValueConst *argv) {
    if (argc != 1 || !JS_IsString(argv[0])) return JS_ThrowTypeError(context, "print expects a string");
    RunScope *scope = JS_GetContextOpaque(context);
    if (scope->truncated) return JS_UNDEFINED;
    size_t size = 0;
    const char *text = JS_ToCStringLen(context, &size, argv[0]);
    if (text == NULL) return JS_EXCEPTION;
    appendOutput(scope, text, size);
    appendOutput(scope, "\n", 1);
    JS_FreeCString(context, text);
    return JS_UNDEFINED;
}

static JSModuleDef *rejectModule(JSContext *context, const char *moduleName, void *opaque) {
    JS_ThrowReferenceError(context, "Module imports are unavailable");
    return NULL;
}

static NSString *evaluate(NSData *source, NSData *input, RunScope *scope) {
    JSRuntime *runtime = JS_NewRuntime();
    if (runtime == NULL) return @"unavailable";
    JS_SetMemoryLimit(runtime, 16 * 1024 * 1024);
    JS_SetMaxStackSize(runtime, 256 * 1024);
    JS_SetCanBlock(runtime, false);
    JS_SetInterruptHandler(runtime, isInterrupted, scope);
    JS_SetModuleLoaderFunc(runtime, NULL, rejectModule, NULL);

    JSContext *context = JS_NewContext(runtime);
    if (context == NULL) {
        JS_FreeRuntime(runtime);
        return @"unavailable";
    }
    JS_SetContextOpaque(context, scope);
    JSValue global = JS_GetGlobalObject(context);
    JSValue data = JS_NewStringLen(context, input.length ? input.bytes : "", input.length);
    BOOL configured = !JS_IsException(data) &&
        JS_DefinePropertyValueStr(context, global, "input", data, JS_PROP_ENUMERABLE) >= 0;
    if (configured) {
        JSValue function = JS_NewCFunction(context, printText, "print", 1);
        configured = !JS_IsException(function) &&
            JS_DefinePropertyValueStr(context, global, "print", function, JS_PROP_ENUMERABLE) >= 0;
    }
    JS_FreeValue(context, global);
    BOOL succeeded = NO;
    if (configured) {
        NSMutableData *terminatedSource = [source mutableCopy];
        [terminatedSource appendBytes:"" length:1];
        JSValue result = JS_Eval(context, terminatedSource.bytes, source.length,
                                 "selected-script.js", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT);
        succeeded = !JS_IsException(result);
        JS_FreeValue(context, result);
        while (succeeded && !isInterrupted(runtime, scope) && JS_IsJobPending(runtime)) {
            JSContext *jobContext = NULL;
            succeeded = JS_ExecutePendingJob(runtime, &jobContext) >= 0;
        }
    }
    JS_FreeContext(context);
    JS_FreeRuntime(runtime);
    if (scope->control.isCancelled) return @"cancelled";
    if (NSProcessInfo.processInfo.systemUptime >= scope->deadline) return @"timedOut";
    return succeeded ? @"completed" : @"failed";
}

static NSData *report(NSString *status, NSMutableData *output, BOOL truncated) {
    // QuickJS preserves unpaired JavaScript surrogates in its UTF-8 conversion.
    unsigned char *bytes = output.mutableBytes;
    for (size_t i = 0; i + 2 < output.length; i++) {
        if (bytes[i] == 0xed && bytes[i + 1] >= 0xa0 && bytes[i + 1] <= 0xbf &&
            (bytes[i + 2] & 0xc0) == 0x80) {
            bytes[i] = 0xef;
            bytes[i + 1] = 0xbf;
            bytes[i + 2] = 0xbd;
            i += 2;
        }
    }
    NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
    return [NSJSONSerialization dataWithJSONObject:@{
        @"status": status, @"stdout": text ?: @"", @"stdoutTruncated": @(truncated)
    } options:0 error:nil];
}

NSData *DSHRunQuickJS(NSString *source, NSString *input, NSTimeInterval timeout, DSHQuickJSRunControl *control) {
    NSData *script = [source dataUsingEncoding:NSUTF8StringEncoding];
    NSData *standardInput = [input dataUsingEncoding:NSUTF8StringEncoding];
    if (!script || !standardInput || script.length == 0 || script.length > 64 * 1024 ||
        standardInput.length > 32 * 1024 || !isfinite(timeout) || timeout < 0.05 || timeout > 10) {
        return report(@"invalidInput", [NSMutableData data], NO);
    }

    static NSLock *owner;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ owner = [NSLock new]; });
    if (![owner tryLock]) return report(@"busy", [NSMutableData data], NO);
    @try {
        if (control.isCancelled) return report(@"cancelled", [NSMutableData data], NO);
        NSMutableData *output = [NSMutableData data];
        RunScope scope = { control, output, NSProcessInfo.processInfo.systemUptime + timeout, NO };
        NSString *status = evaluate(script, standardInput, &scope);
        return report(status, output, scope.truncated);
    } @finally {
        [owner unlock];
    }
}
