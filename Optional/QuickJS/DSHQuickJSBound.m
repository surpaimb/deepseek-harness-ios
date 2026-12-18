#import "DSHQuickJSBound.h"
#include "quickjs.h"
#include <math.h>

enum { packetLimit = 32 * 1024, outputLimit = 8 * 1024, maxCalls = 16, maxInFlight = 4, maxScopedBindings = 128 };

@interface DSHQuickJSBoundMailbox : NSObject
- (void)registerCall:(NSNumber *)token;
- (void)replyTo:(NSNumber *)token data:(nullable NSData *)data error:(nullable NSString *)error;
- (NSDictionary<NSNumber *, id> *)drain;
- (void)waitForReply:(NSTimeInterval)remaining;
- (void)close;
@end

@implementation DSHQuickJSBoundMailbox {
    NSLock *_lock;
    NSMutableSet<NSNumber *> *_waiting;
    NSMutableDictionary<NSNumber *, id> *_ready;
    dispatch_semaphore_t _signal;
    BOOL _closed;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [NSLock new];
        _waiting = [NSMutableSet new];
        _ready = [NSMutableDictionary new];
        _signal = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)registerCall:(NSNumber *)token {
    [_lock lock];
    [_waiting addObject:token];
    [_lock unlock];
}

- (void)replyTo:(NSNumber *)token data:(NSData *)data error:(NSString *)error {
    [_lock lock];
    if (!_closed && [_waiting containsObject:token]) {
        [_waiting removeObject:token];
        if (error) {
            _ready[token] = error.length <= 1024 ? [error copy] : @"The tool was rejected.";
        } else if (data.length > 0 && data.length <= packetLimit) {
            _ready[token] = [data copy];
        } else {
            _ready[token] = @"The tool reply was empty or exceeded its size limit.";
        }
        dispatch_semaphore_signal(_signal);
    }
    [_lock unlock];
}

- (NSDictionary<NSNumber *, id> *)drain {
    [_lock lock];
    NSDictionary<NSNumber *, id> *replies = [_ready copy];
    [_ready removeAllObjects];
    [_lock unlock];
    return replies;
}

- (void)waitForReply:(NSTimeInterval)remaining {
    NSTimeInterval delay = MAX(0, MIN(remaining, 0.005));
    dispatch_semaphore_wait(_signal, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)));
}

- (void)close {
    [_lock lock];
    _closed = YES;
    [_waiting removeAllObjects];
    [_ready removeAllObjects];
    [_lock unlock];
}
@end

typedef struct {
    JSValue getters[maxScopedBindings];
    NSUInteger count;
    BOOL registered;
} ScopedBindings;

typedef struct {
    __unsafe_unretained DSHQuickJSRunControl *control;
    __unsafe_unretained NSArray<NSString *> *names;
    __unsafe_unretained DSHQuickJSBindingRequest request;
    __unsafe_unretained DSHQuickJSBoundMailbox *mailbox;
    __unsafe_unretained NSMutableData *output;
    double deadline;
    unsigned int calls;
    unsigned int active;
    uint32_t generation;
    ScopedBindings *scopedBindings;
    BOOL encoding;
    BOOL truncated;
    JSValue errorType;
    JSValue encodeJSON;
    JSClassID objectClass;
    JSClassID arrayClass;
    struct {
        JSValue resolve;
        JSValue reject;
        unsigned int token;
        __unsafe_unretained NSString *name;
    } pending[maxInFlight];
} BoundScope;

static int interrupted(JSRuntime *runtime, void *opaque) {
    BoundScope *scope = opaque;
    return scope->control.isCancelled || NSProcessInfo.processInfo.systemUptime >= scope->deadline;
}

static JSModuleDef *rejectModule(JSContext *ctx, const char *moduleName, void *opaque) {
    JS_ThrowReferenceError(ctx, "Module imports are unavailable");
    return NULL;
}

static void appendText(BoundScope *scope, const char *text, size_t size) {
    if (scope->truncated) return;
    size_t count = MIN(size, outputLimit - scope->output.length);
    if (count < size) {
        scope->truncated = YES;
        while (count > 0 && (((unsigned char)text[count] & 0xc0) == 0x80)) count--;
    }
    if (count > 0) [scope->output appendBytes:text length:count];
}

static JSValue jsonShape(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv) {
    BoundScope *scope = JS_GetContextOpaque(ctx);
    JSClassID type = JS_GetClassID(argv[0]);
    return JS_NewInt32(ctx, type == scope->objectClass ? 1 : type == scope->arrayClass ? 2 : 0);
}

static JSValue buildJSONEncoder(JSContext *ctx, BoundScope *scope) {
    JSValue object = JS_NewObject(ctx);
    JSValue array = JS_NewArray(ctx);
    BOOL configured = !JS_IsException(object) && !JS_IsException(array);
    if (configured) {
        scope->objectClass = JS_GetClassID(object);
        scope->arrayClass = JS_GetClassID(array);
    }
    JS_FreeValue(ctx, object);
    JS_FreeValue(ctx, array);
    if (!configured) return JS_EXCEPTION;

    // Class IDs exclude exotic objects before reflection can invoke guest traps.
    // Snapshot data descriptors into fresh null-prototype containers before encoding.
    const char source[] =
        "(shape => {"
        " const { create, getPrototypeOf, getOwnPropertyDescriptor: descriptor, hasOwn, setPrototypeOf } = Object;"
        " const objectPrototype = Object.prototype, arrayPrototype = Array.prototype;"
        " const { ownKeys, apply } = Reflect;"
        " const { isFinite, isInteger, isSafeInteger } = Number;"
        " const { is: same } = Object;"
        " const codeAt = String.prototype.charCodeAt;"
        " const stringify = JSON.stringify, Invalid = TypeError;"
        " function bad() { throw new Invalid('Expected a bounded, lossless JSON value'); }"
        " function string(s) {"
        "   for (let i = 0; i < s.length; i++) {"
        "     const code = apply(codeAt, s, [i]);"
        "     if (code >= 0xd800 && code <= 0xdbff) {"
        "       const low = apply(codeAt, s, [++i]);"
        "       if (!(low >= 0xdc00 && low <= 0xdfff)) bad();"
        "     } else if (code >= 0xdc00 && code <= 0xdfff) bad();"
        "   }"
        "   return s;"
        " }"
        " return input => {"
        "   let budget = 2048;"
        "   function data(value, key) {"
        "     const prop = descriptor(value, key);"
        "     if (!prop || !prop.enumerable || !hasOwn(prop, 'value')) bad();"
        "     return prop.value;"
        "   }"
        "   function copy(value, depth, ancestors) {"
        "     if (--budget < 0 || depth > 16) bad();"
        "     if (value === null || typeof value === 'boolean') return value;"
        "     if (typeof value === 'string') return string(value);"
        "     if (typeof value === 'number') {"
        "       if (!isFinite(value) || same(value, -0) || (isInteger(value) && !isSafeInteger(value))) bad();"
        "       return value;"
        "     }"
        "     if (typeof value !== 'object') bad();"
        "     const type = shape(value);"
        "     if (!type) bad();"
        "     const proto = getPrototypeOf(value);"
        "     if (proto !== null && proto !== (type === 1 ? objectPrototype : arrayPrototype)) bad();"
        "     for (let parent = ancestors; parent; parent = parent.ancestors) if (parent.value === value) bad();"
        "     const step = { value, ancestors };"
        "     const keys = ownKeys(value);"
        "     if (keys.length > budget + 1) bad();"
        "     if (type === 2) {"
        "       const count = descriptor(value, 'length').value;"
        "       if (keys.length !== count + 1) bad();"
        "       const out = setPrototypeOf([], null);"
        "       for (let i = 0; i < count; i++) out[i] = copy(data(value, i), depth + 1, step);"
        "       return out;"
        "     }"
        "     const out = create(null);"
        "     for (let i = 0; i < keys.length; i++) {"
        "       const key = keys[i];"
        "       if (typeof key !== 'string') bad();"
        "       out[string(key)] = copy(data(value, key), depth + 1, step);"
        "     }"
        "     return out;"
        "   }"
        "   return stringify(copy(input, 0, null));"
        " };"
        "})";
    JSValue factory = JS_Eval(ctx, source, sizeof(source) - 1, "bounded-json.js", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(factory)) return factory;
    JSValue shape = JS_NewCFunction(ctx, jsonShape, "shape", 1);
    JSValue encoder = JS_IsException(shape) ? JS_EXCEPTION : JS_Call(ctx, factory, JS_UNDEFINED, 1, &shape);
    JS_FreeValue(ctx, shape);
    JS_FreeValue(ctx, factory);
    return encoder;
}

static JSValue inspectValues(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv) {
    BoundScope *scope = JS_GetContextOpaque(ctx);
    if (scope->encoding) return JS_ThrowTypeError(ctx, "Cannot inspect values while encoding a tool argument");
    for (int i = 0; i < argc && !scope->truncated; i++) {
        scope->encoding = YES;
        JSValue json = JS_JSONStringify(ctx, argv[i], JS_UNDEFINED, JS_UNDEFINED);
        scope->encoding = NO;
        if (JS_IsException(json)) return JS_EXCEPTION;
        size_t size = 0;
        const char *text = JS_ToCStringLen(ctx, &size, json);
        JS_FreeValue(ctx, json);
        if (!text) return JS_EXCEPTION;
        if (i > 0) appendText(scope, " ", 1);
        appendText(scope, text, size);
        JS_FreeCString(ctx, text);
    }
    appendText(scope, "\n", 1);
    return JS_UNDEFINED;
}

static JSValue startBinding(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv, int index) {
    BoundScope *scope = JS_GetContextOpaque(ctx);
    if (argc != 1 || scope->encoding) return JS_ThrowTypeError(ctx, "Provide one JSON tool argument");
    if (scope->calls == maxCalls || scope->active == maxInFlight) return JS_ThrowRangeError(ctx, "Tool call limit reached");
    if (interrupted(JS_GetRuntime(ctx), scope)) return JS_ThrowInternalError(ctx, "Program stopped");

    scope->encoding = YES;
    JSValue encoded = JS_Call(ctx, scope->encodeJSON, JS_UNDEFINED, 1, argv);
    scope->encoding = NO;
    if (JS_IsException(encoded)) return JS_EXCEPTION;
    if (JS_IsUndefined(encoded)) return JS_ThrowTypeError(ctx, "Tool arguments must be JSON");
    size_t size = 0;
    const char *bytes = JS_ToCStringLen(ctx, &size, encoded);
    JS_FreeValue(ctx, encoded);
    if (!bytes) return JS_EXCEPTION;
    NSData *data = size > 0 && size <= packetLimit ? [NSData dataWithBytes:bytes length:size] : nil;
    JS_FreeCString(ctx, bytes);
    if (!data) return JS_ThrowRangeError(ctx, "Tool argument exceeded its size limit");
    if (interrupted(JS_GetRuntime(ctx), scope)) return JS_ThrowInternalError(ctx, "Program stopped");

    JSValue resolvers[2];
    JSValue promise = JS_NewPromiseCapability(ctx, resolvers);
    if (JS_IsException(promise)) return promise;

    unsigned int slot = 0;
    while (scope->pending[slot].token != 0) slot++;
    unsigned int token = ++scope->calls;
    scope->active++;
    NSString *name = scope->names[(NSUInteger)index];
    scope->pending[slot].resolve = resolvers[0];
    scope->pending[slot].reject = resolvers[1];
    scope->pending[slot].token = token;
    scope->pending[slot].name = name;
    [scope->mailbox registerCall:@(token)];
    __weak DSHQuickJSBoundMailbox *mailbox = scope->mailbox;
    scope->request(name, data, ^(NSData *reply, NSString *error) {
        [mailbox replyTo:@(token) data:reply error:error];
    });
    return promise;
}

static BOOL isCurrentBinding(JSContext *ctx, JSValueConst *data) {
    BoundScope *scope = JS_GetContextOpaque(ctx);
    uint32_t generation = 0;
    return scope && JS_ToUint32(ctx, &generation, data[0]) == 0 && scope->generation == generation;
}

static JSValue startRetainedBinding(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv,
                                    int index, JSValueConst *data) {
    if (!isCurrentBinding(ctx, data)) return JS_ThrowTypeError(ctx, "This tool binding has expired");
    return startBinding(ctx, receiver, argc, argv, index);
}

static JSValue inspectRetainedValues(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv,
                                     int magic, JSValueConst *data) {
    if (!isCurrentBinding(ctx, data)) return JS_ThrowTypeError(ctx, "This inspect binding has expired");
    return inspectValues(ctx, receiver, argc, argv);
}

static JSValue registerScopedBindings(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv,
                                       int magic, JSValueConst *data) {
    if (!isCurrentBinding(ctx, data)) return JS_ThrowTypeError(ctx, "This registration binding has expired");
    BoundScope *scope = JS_GetContextOpaque(ctx);
    ScopedBindings *bindings = scope->scopedBindings;
    if (!bindings || bindings->registered || (NSUInteger)argc != bindings->count) {
        return JS_ThrowTypeError(ctx, "Invalid scoped binding registration");
    }
    if (interrupted(JS_GetRuntime(ctx), scope)) return JS_ThrowInternalError(ctx, "Program stopped");
    for (int i = 0; i < argc; i++) {
        if (!JS_IsFunction(ctx, argv[i])) return JS_ThrowTypeError(ctx, "Invalid scoped binding getter");
    }
    for (int i = 0; i < argc; i++) bindings->getters[i] = JS_DupValue(ctx, argv[i]);
    bindings->registered = YES;
    return JS_UNDEFINED;
}

static JSValue retainedTools(JSContext *ctx, BoundScope *scope, JSValueConst generation) {
    JSValue tools = JS_NewObjectProto(ctx, JS_NULL);
    if (JS_IsException(tools)) return tools;
    for (NSUInteger index = 0; index < scope->names.count; index++) {
        JSValue fn = JS_NewCFunctionData(ctx, startRetainedBinding, 1, (int)index, 1, &generation);
        if (JS_IsException(fn) ||
            JS_DefinePropertyValueStr(ctx, tools, scope->names[index].UTF8String, fn, JS_PROP_ENUMERABLE) < 0) {
            JS_FreeValue(ctx, tools);
            return JS_EXCEPTION;
        }
    }
    if (JS_PreventExtensions(ctx, tools) <= 0) {
        JS_FreeValue(ctx, tools);
        return JS_EXCEPTION;
    }
    return tools;
}

static JSValue createToolErrorType(JSContext *ctx) {
    const char definition[] = "(class ToolCallError extends Error {})";
    return JS_Eval(ctx, definition, sizeof(definition) - 1, "tool-error.js", JS_EVAL_TYPE_GLOBAL);
}

static BOOL configureBindings(JSContext *ctx, BoundScope *scope) {
    scope->encodeJSON = buildJSONEncoder(ctx, scope);
    if (JS_IsException(scope->encodeJSON)) return NO;
    JSValue tools = JS_NewObjectProto(ctx, JS_NULL);
    JSValue global = JS_GetGlobalObject(ctx);
    BOOL succeeded = !JS_IsException(tools) && !JS_IsException(global);
    for (NSUInteger index = 0; succeeded && index < scope->names.count; index++) {
        const char *name = scope->names[index].UTF8String;
        JSValue fn = JS_NewCFunctionMagic(ctx, startBinding, name, 1, JS_CFUNC_generic_magic, (int)index);
        succeeded = !JS_IsException(fn) && JS_DefinePropertyValueStr(ctx, tools, name, fn, JS_PROP_ENUMERABLE) >= 0;
    }
    if (succeeded) {
        succeeded = JS_PreventExtensions(ctx, tools) > 0 &&
            JS_DefinePropertyValueStr(ctx, global, "tools", JS_DupValue(ctx, tools), JS_PROP_ENUMERABLE) >= 0;
    }
    if (succeeded) {
        scope->errorType = createToolErrorType(ctx);
        succeeded = !JS_IsException(scope->errorType) &&
            JS_DefinePropertyValueStr(ctx, global, "ToolCallError", JS_DupValue(ctx, scope->errorType), 0) >= 0;
    }
    if (succeeded) {
        JSValue inspect = JS_NewCFunction(ctx, inspectValues, "inspect", 1);
        succeeded = !JS_IsException(inspect) &&
            JS_DefinePropertyValueStr(ctx, global, "inspect", inspect, JS_PROP_ENUMERABLE) >= 0;
    }
    JS_FreeValue(ctx, tools);
    JS_FreeValue(ctx, global);
    return succeeded;
}

static JSValue propertyString(JSContext *ctx, NSString *str) {
    NSData *bytes = [str dataUsingEncoding:NSUTF8StringEncoding];
    return JS_NewStringLen(ctx, bytes.length ? bytes.bytes : "", bytes.length);
}

static JSValue toolError(JSContext *ctx, BoundScope *scope, NSString *message, NSString *name) {
    JSValue argument = propertyString(ctx, message);
    if (JS_IsException(argument)) return argument;
    JSValue error = JS_CallConstructor(ctx, scope->errorType, 1, &argument);
    JS_FreeValue(ctx, argument);
    if (JS_IsException(error)) return error;
    if (JS_DefinePropertyValueStr(ctx, error, "name", JS_NewString(ctx, "ToolCallError"), JS_PROP_C_W_E) < 0 ||
        JS_DefinePropertyValueStr(ctx, error, "toolName", propertyString(ctx, name), JS_PROP_ENUMERABLE) < 0) {
        JS_FreeValue(ctx, error);
        return JS_EXCEPTION;
    }
    return error;
}

static BOOL completeReplies(JSContext *ctx, BoundScope *scope) {
    NSDictionary<NSNumber *, id> *replies = [scope->mailbox drain];
    for (unsigned int i = 0; i < maxInFlight; i++) {
        if (!scope->pending[i].token) continue;
        id reply = replies[@(scope->pending[i].token)];
        if (!reply) continue;
        JSValue value;
        BOOL rejected = [reply isKindOfClass:NSString.class];
        if (rejected) {
            value = toolError(ctx, scope, reply, scope->pending[i].name);
        } else {
            NSData *data = reply;
            NSMutableData *terminated = [data mutableCopy];
            [terminated appendBytes:"" length:1];
            value = JS_ParseJSON(ctx, terminated.bytes, data.length, "tool-result.json");
            if (JS_IsException(value)) {
                JS_FreeValue(ctx, JS_GetException(ctx));
                rejected = YES;
                value = toolError(ctx, scope, @"The tool returned an invalid JSON reply.", scope->pending[i].name);
            }
        }
        if (JS_IsException(value)) return NO;
        JSValue resolver = rejected ? scope->pending[i].reject : scope->pending[i].resolve;
        JSValue result = JS_Call(ctx, resolver, JS_UNDEFINED, 1, &value);
        JS_FreeValue(ctx, value);
        BOOL ok = !JS_IsException(result);
        JS_FreeValue(ctx, result);
        if (!ok) return NO;
        JS_FreeValue(ctx, scope->pending[i].resolve);
        JS_FreeValue(ctx, scope->pending[i].reject);
        scope->pending[i].token = 0;
        scope->active--;
    }
    return YES;
}

static JSValue createProgramFactory(JSContext *ctx) {
    const char constructor[] = "(async function(){}).constructor";
    return JS_Eval(ctx, constructor, sizeof(constructor) - 1, "async-constructor.js", JS_EVAL_TYPE_GLOBAL);
}

static JSValue scopedCompletionValue(JSContext *ctx, BoundScope *scope, JSValueConst box) {
    if (JS_IsUndefined(box)) return JS_UNDEFINED;
    if (JS_GetClassID(box) != scope->objectClass) return JS_ThrowTypeError(ctx, "Invalid scoped completion");
    JSAtom key = JS_NewAtom(ctx, "value");
    if (key == JS_ATOM_NULL) return JS_EXCEPTION;
    JSPropertyDescriptor descriptor;
    int found = JS_GetOwnProperty(ctx, &descriptor, box, key);
    JS_FreeAtom(ctx, key);
    if (found == -1) return JS_EXCEPTION;
    if (!found) return JS_ThrowTypeError(ctx, "Invalid scoped completion");
    JS_FreeValue(ctx, descriptor.getter);
    JS_FreeValue(ctx, descriptor.setter);
    if ((descriptor.flags & JS_PROP_TMASK) == JS_PROP_NORMAL) return descriptor.value;
    JS_FreeValue(ctx, descriptor.value);
    return JS_ThrowTypeError(ctx, "Invalid scoped completion");
}

static NSString *evaluateProgram(JSContext *ctx, BoundScope *scope, JSValue fn, int argc, JSValueConst *argv,
                                 BOOL discard, id *returned) {
    if (JS_IsException(fn)) return @"failed";
    JSRuntime *runtime = JS_GetRuntime(ctx);
    JSValue main = JS_Call(ctx, fn, JS_UNDEFINED, argc, argv);
    if (JS_IsException(main)) return @"failed";
    BOOL ok = YES;
    // Process queued continuations and native replies until the body settles and every accepted call is drained.
    while (ok && !interrupted(runtime, scope)) {
        if (JS_PromiseState(ctx, main) == JS_PROMISE_REJECTED) break;
        ok = completeReplies(ctx, scope);
        if (!ok) break;
        if (JS_IsJobPending(runtime)) {
            JSContext *jobContext = NULL;
            ok = JS_ExecutePendingJob(runtime, &jobContext) >= 0;
        } else if (scope->active > 0) {
            [scope->mailbox waitForReply:scope->deadline - NSProcessInfo.processInfo.systemUptime];
        } else {
            break;
        }
    }

    NSString *status = @"failed";
    if (ok && JS_PromiseState(ctx, main) == JS_PROMISE_FULFILLED && scope->active == 0 && !interrupted(runtime, scope)) {
        status = @"completed";
        if (!discard) {
            JSValue value = JS_PromiseResult(ctx, main);
            if (scope->scopedBindings) {
                JSValue unboxed = scopedCompletionValue(ctx, scope, value);
                JS_FreeValue(ctx, value);
                value = unboxed;
            }
            scope->encoding = YES;
            JSValue json = value;
            if (!JS_IsException(value) && !JS_IsUndefined(value)) {
                json = JS_Call(ctx, scope->encodeJSON, JS_UNDEFINED, 1, &value);
            }
            scope->encoding = NO;
            if (JS_IsException(json)) status = @"failed";
            else if (!JS_IsUndefined(json)) {
                size_t size = 0;
                const char *bytes = JS_ToCStringLen(ctx, &size, json);
                id result = nil;
                if (bytes && size > 0 && size <= packetLimit) {
                    result = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:size]
                                                              options:NSJSONReadingFragmentsAllowed error:nil];
                }
                if (bytes) JS_FreeCString(ctx, bytes);
                if (result) *returned = result;
                else status = @"failed";
            }
            JS_FreeValue(ctx, json);
            JS_FreeValue(ctx, value);
        }
    }
    JS_FreeValue(ctx, main);
    return status;
}

static NSString *runProgram(JSContext *ctx, BoundScope *scope, NSString *body, BOOL discard, id *returned) {
    if (!configureBindings(ctx, scope)) return @"failed";
    JSValue factory = createProgramFactory(ctx);
    if (JS_IsException(factory)) return @"failed";
    JSValue arg = propertyString(ctx, [@"'use strict';\n" stringByAppendingString:body]);
    JSValue fn = JS_IsException(arg) ? JS_EXCEPTION : JS_CallConstructor(ctx, factory, 1, &arg);
    JS_FreeValue(ctx, arg);
    JS_FreeValue(ctx, factory);
    NSString *status = evaluateProgram(ctx, scope, fn, 0, NULL, discard, returned);
    JS_FreeValue(ctx, fn);
    return status;
}

static NSString *runRetainedProgram(JSContext *ctx, BoundScope *scope, JSValueConst factory, NSString *body,
                                    JSValueConst scopedValues, BOOL discard, id *returned) {
    // Run-specific capabilities are lexical. Old closures cannot resolve the current bindings globally.
    JSValue parameter[6] = {JS_NewString(ctx, "tools"), JS_NewString(ctx, "inspect"), JS_NewString(ctx, "ToolCallError")};
    int argc = 3;
    NSString *source = [@"'use strict';\n" stringByAppendingString:body];
    if (scope->scopedBindings) {
        parameter[argc++] = JS_NewString(ctx, "__$binding_vals");
        parameter[argc++] = JS_NewString(ctx, "__$binding_register");
        // The user's arguments object belongs to the inner call, which receives no native values.
        source = [NSString stringWithFormat:@"'use strict';\nreturn (async function () {\n%@\n})();", body];
    }
    parameter[argc] = propertyString(ctx, source);
    BOOL ready = YES;
    for (int i = 0; i <= argc; i++) ready = ready && !JS_IsException(parameter[i]);
    JSValue fn = ready ? JS_CallConstructor(ctx, factory, argc + 1, parameter) : JS_EXCEPTION;
    for (int i = 0; i <= argc; i++) JS_FreeValue(ctx, parameter[i]);
    if (JS_IsException(fn)) return @"failed";

    JSValue generation = JS_NewUint32(ctx, scope->generation);
    JSValue tools = retainedTools(ctx, scope, generation);
    JSValue inspect = JS_NewCFunctionData(ctx, inspectRetainedValues, 1, 0, 1, &generation);
    JSValue registerBindings = scope->scopedBindings ?
        JS_NewCFunctionData(ctx, registerScopedBindings, 0, 0, 1, &generation) : JS_UNDEFINED;
    JSValue args[] = {tools, inspect, scope->errorType, scopedValues, registerBindings};
    NSString *status = @"failed";
    if (!JS_IsException(tools) && !JS_IsException(inspect) && !JS_IsException(registerBindings)) {
        status = evaluateProgram(ctx, scope, fn, argc, args, discard, returned);
    }
    JS_FreeValue(ctx, registerBindings);
    JS_FreeValue(ctx, inspect);
    JS_FreeValue(ctx, tools);
    JS_FreeValue(ctx, generation);
    JS_FreeValue(ctx, fn);
    return status;
}

static JSValue snapshotScopedBindings(JSContext *ctx, BoundScope *scope, NSArray<NSNumber *> *indices,
                                      const ScopedBindings *prior) {
    JSValue array = JS_NewArray(ctx);
    if (JS_IsException(array)) return array;
    for (NSUInteger i = 0; i < indices.count; i++) {
        if (interrupted(JS_GetRuntime(ctx), scope)) {
            JS_FreeValue(ctx, array);
            return JS_ThrowInternalError(ctx, "Program stopped");
        }
        JSValue fn = prior->getters[indices[i].unsignedIntegerValue];
        JSValue value = JS_Call(ctx, fn, JS_UNDEFINED, 0, NULL);
        if (JS_IsException(value) || JS_DefinePropertyValueUint32(ctx, array, (uint32_t)i, value, 0) < 0) {
            JS_FreeValue(ctx, array);
            return JS_EXCEPTION;
        }
    }
    return array;
}

static NSData *response(NSString *status, NSMutableData *output, BOOL truncated, id value) {
    // JavaScript strings may contain isolated surrogates. Normalize these in display output.
    unsigned char *bytes = output.mutableBytes;
    for (size_t i = 0; i + 2 < output.length; i++) {
        if (bytes[i] == 0xed && bytes[i + 1] >= 0xa0 && bytes[i + 1] <= 0xbf && (bytes[i + 2] & 0xc0) == 0x80) {
            bytes[i] = 0xef;
            bytes[i + 1] = 0xbf;
            bytes[i + 2] = 0xbd;
            i += 2;
        }
    }
    NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableDictionary *fields = [@{@"status": status, @"stdout": text, @"stdoutTruncated": @(truncated)} mutableCopy];
    if (value) fields[@"value"] = value;
    return [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
}

static BOOL validInput(NSString *body, NSArray<NSString *> *toolNames, NSTimeInterval timeout) {
    NSUInteger size = [body lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (size == 0 || size > 64 * 1024 || !isfinite(timeout) || timeout < 0.001 || timeout > 30 ||
        toolNames.count > 64 || [NSSet setWithArray:toolNames].count != toolNames.count) {
        return NO;
    }
    for (NSString *name in toolNames) {
        if (name.length == 0 || name.length > 128 ||
            [name rangeOfString:@"[^A-Za-z0-9_-]" options:NSRegularExpressionSearch].location != NSNotFound) {
            return NO;
        }
    }
    return YES;
}

static BOOL validScopedBindings(NSArray<NSNumber *> *indices, NSUInteger count, NSUInteger priorCount) {
    if (count > maxScopedBindings || indices.count > priorCount || indices.count > count ||
        [NSSet setWithArray:indices].count != indices.count) return NO;
    for (NSNumber *index in indices) {
        if (![index isKindOfClass:NSNumber.class]) return NO;
        double value = index.doubleValue;
        if (!isfinite(value) || value < 0 || value >= priorCount || value != floor(value)) return NO;
    }
    return YES;
}

static dispatch_semaphore_t runAdmissions(void) {
    static dispatch_semaphore_t admissions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ admissions = dispatch_semaphore_create(2); });
    return admissions;
}

static dispatch_semaphore_t retainedAdmissions(void) {
    static dispatch_semaphore_t admissions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ admissions = dispatch_semaphore_create(2); });
    return admissions;
}

static JSRuntime *createRuntime(void) {
    JSRuntime *runtime = JS_NewRuntime();
    if (runtime) {
        JS_SetMemoryLimit(runtime, 16 * 1024 * 1024);
        JS_SetMaxStackSize(runtime, 256 * 1024);
        JS_SetCanBlock(runtime, false);
        JS_SetModuleLoaderFunc(runtime, NULL, rejectModule, NULL);
    }
    return runtime;
}

static void freePending(JSContext *ctx, BoundScope *scope) {
    for (unsigned int i = 0; i < maxInFlight; i++) {
        if (!scope->pending[i].token) continue;
        JS_FreeValue(ctx, scope->pending[i].resolve);
        JS_FreeValue(ctx, scope->pending[i].reject);
    }
}

static void freeScopedBindings(JSContext *ctx, ScopedBindings *bindings) {
    if (bindings->registered) {
        for (NSUInteger i = 0; i < bindings->count; i++) JS_FreeValue(ctx, bindings->getters[i]);
    }
    bindings->registered = NO;
    bindings->count = 0;
}

static NSString *finalStatus(BoundScope *scope, NSString *status) {
    if (scope->control.isCancelled) return @"cancelled";
    if (NSProcessInfo.processInfo.systemUptime >= scope->deadline) return @"timedOut";
    return status;
}

NSData *DSHRunQuickJSBound(NSString *body, NSArray<NSString *> *toolNames, NSTimeInterval timeout,
                           BOOL discardCompletion, DSHQuickJSRunControl *control, DSHQuickJSBindingRequest request) {
    if (!validInput(body, toolNames, timeout)) return response(@"invalidInput", [NSMutableData data], NO, nil);
    dispatch_semaphore_t admissions = runAdmissions();
    if (dispatch_semaphore_wait(admissions, DISPATCH_TIME_NOW) != 0) {
        return response(@"busy", [NSMutableData data], NO, nil);
    }

    DSHQuickJSBoundMailbox *mailbox = [DSHQuickJSBoundMailbox new];
    NSMutableData *output = [NSMutableData data];
    BoundScope scope = { .control = control, .names = toolNames, .request = request, .mailbox = mailbox,
                         .output = output, .deadline = NSProcessInfo.processInfo.systemUptime + timeout,
                         .errorType = JS_UNDEFINED, .encodeJSON = JS_UNDEFINED };
    NSString *status = @"unavailable";
    id value = nil;
    JSRuntime *runtime = createRuntime();
    if (runtime) {
        JS_SetInterruptHandler(runtime, interrupted, &scope);
        JSContext *ctx = JS_NewContext(runtime);
        if (ctx) {
            JS_SetContextOpaque(ctx, &scope);
            if (!interrupted(runtime, &scope)) status = runProgram(ctx, &scope, body, discardCompletion, &value);
            freePending(ctx, &scope);
            JS_FreeValue(ctx, scope.encodeJSON);
            JS_FreeValue(ctx, scope.errorType);
            JS_FreeContext(ctx);
        }
        JS_FreeRuntime(runtime);
    }
    [mailbox close];
    dispatch_semaphore_signal(admissions);
    status = finalStatus(&scope, status);
    return response(status, output, scope.truncated, [status isEqualToString:@"completed"] ? value : nil);
}

@implementation DSHQuickJSBoundSession {
    NSLock *_runLock;
    NSLock *_stateLock;
    DSHQuickJSRunControl *_runningControl;
    NSUInteger _resetRequests;
    BOOL _hasAdmission;
    BOOL _scoped;
    uint32_t _generation;
    JSRuntime *_runtime;
    JSContext *_ctx;
    JSValue _encodeJSON;
    JSValue _errorType;
    JSValue _programFactory;
    JSClassID _objectClass;
    JSClassID _arrayClass;
    ScopedBindings _scopedBindings;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _runLock = [NSLock new];
        _stateLock = [NSLock new];
    }
    return self;
}

// The caller owns the run lock. No guest execution or native reply can retain a context pointer.
- (void)destroyContext {
    if (_runtime) JS_UpdateStackTop(_runtime);
    if (_ctx) {
        freeScopedBindings(_ctx, &_scopedBindings);
        JS_FreeValue(_ctx, _programFactory);
        JS_FreeValue(_ctx, _errorType);
        JS_FreeValue(_ctx, _encodeJSON);
        JS_FreeContext(_ctx);
        _ctx = NULL;
    }
    if (_runtime) {
        JS_FreeRuntime(_runtime);
        _runtime = NULL;
    }
    if (_hasAdmission) {
        dispatch_semaphore_signal(retainedAdmissions());
        _hasAdmission = NO;
    }
    _generation = 0;
    _scoped = NO;
}

- (void)dealloc {
    [self destroyContext];
}

- (void)reset {
    [_stateLock lock];
    _resetRequests++;
    [_runningControl cancel];
    [_stateLock unlock];

    [_runLock lock];
    [self destroyContext];
    [_stateLock lock];
    _resetRequests--;
    [_stateLock unlock];
    [_runLock unlock];
}

- (NSString *)prepareContext:(BoundScope *)scope {
    if (_ctx) return nil;
    if (dispatch_semaphore_wait(retainedAdmissions(), DISPATCH_TIME_NOW) != 0) return @"busy";
    _hasAdmission = YES;
    _runtime = createRuntime();
    if (!_runtime) return @"unavailable";
    _ctx = JS_NewContext(_runtime);
    if (!_ctx) return @"unavailable";

    _encodeJSON = JS_UNDEFINED;
    _errorType = JS_UNDEFINED;
    _programFactory = JS_UNDEFINED;
    JS_SetInterruptHandler(_runtime, interrupted, scope);
    JS_SetContextOpaque(_ctx, scope);
    _encodeJSON = buildJSONEncoder(_ctx, scope);
    if (JS_IsException(_encodeJSON)) return @"failed";
    _errorType = createToolErrorType(_ctx);
    if (JS_IsException(_errorType)) return @"failed";
    _programFactory = createProgramFactory(_ctx);
    if (JS_IsException(_programFactory)) return @"failed";
    _scoped = scope->scopedBindings != NULL;
    if (_scoped) {
        // Direct eval could evaluate a generated internal name from within guest lexical scope.
        JSValue global = JS_GetGlobalObject(_ctx);
        BOOL disabled = !JS_IsException(global) && JS_DefinePropertyValueStr(_ctx, global, "eval", JS_UNDEFINED, 0) > 0;
        JS_FreeValue(_ctx, global);
        if (!disabled) return @"failed";
    }
    _objectClass = scope->objectClass;
    _arrayClass = scope->arrayClass;
    return nil;
}

- (NSData *)runBody:(NSString *)body
          toolNames:(NSArray<NSString *> *)toolNames
            timeout:(NSTimeInterval)timeout
  discardCompletion:(BOOL)discardCompletion
            control:(DSHQuickJSRunControl *)control
            request:(DSHQuickJSBindingRequest)request {
    return [self run:body toolNames:toolNames timeout:timeout discardCompletion:discardCompletion
          carryIndices:nil bindingCount:0 control:control request:request];
}

- (NSData *)runScopedBody:(NSString *)body
                toolNames:(NSArray<NSString *> *)toolNames
                  timeout:(NSTimeInterval)timeout
        discardCompletion:(BOOL)discardCompletion
             carryIndices:(NSArray<NSNumber *> *)carryIndices
             bindingCount:(NSUInteger)bindingCount
                  control:(DSHQuickJSRunControl *)control
                  request:(DSHQuickJSBindingRequest)request {
    return [self run:body toolNames:toolNames timeout:timeout discardCompletion:discardCompletion
          carryIndices:carryIndices bindingCount:bindingCount control:control request:request];
}

- (NSData *)run:(NSString *)body
        toolNames:(NSArray<NSString *> *)toolNames
          timeout:(NSTimeInterval)timeout
discardCompletion:(BOOL)discardCompletion
     carryIndices:(NSArray<NSNumber *> *)carryIndices
     bindingCount:(NSUInteger)bindingCount
          control:(DSHQuickJSRunControl *)control
          request:(DSHQuickJSBindingRequest)request {
    NSMutableData *output = [NSMutableData data];
    if (![_runLock tryLock]) return response(@"busy", output, NO, nil);
    [_stateLock lock];
    BOOL resetting = _resetRequests > 0;
    if (!resetting) _runningControl = control;
    [_stateLock unlock];
    if (resetting) {
        [_runLock unlock];
        return response(@"busy", output, NO, nil);
    }

    NSString *status = @"invalidInput";
    BOOL truncated = NO;
    id value = nil;
    ScopedBindings currentBindings = { .count = bindingCount };
    BOOL scoped = carryIndices != nil;
    if ((_ctx && _scoped != scoped) || _generation == UINT32_MAX) [self destroyContext];
    dispatch_semaphore_t admissions = runAdmissions();
    if (validInput(body, toolNames, timeout) &&
        (!scoped || validScopedBindings(carryIndices, bindingCount, _scopedBindings.count))) {
        if (dispatch_semaphore_wait(admissions, DISPATCH_TIME_NOW) == 0) {
            DSHQuickJSBoundMailbox *mailbox = [DSHQuickJSBoundMailbox new];
            BoundScope scope = { .control = control, .names = toolNames, .request = request, .mailbox = mailbox,
                .output = output, .deadline = NSProcessInfo.processInfo.systemUptime + timeout,
                .scopedBindings = scoped ? &currentBindings : NULL };
            status = interrupted(NULL, &scope) ? @"cancelled" : [self prepareContext:&scope];
            if (!status) {
                // Serialized runs may use different GCD worker threads.
                JS_UpdateStackTop(_runtime);
                JS_SetInterruptHandler(_runtime, interrupted, &scope);
                JS_SetContextOpaque(_ctx, &scope);
                scope.generation = ++_generation;
                scope.encodeJSON = _encodeJSON;
                scope.errorType = _errorType;
                scope.objectClass = _objectClass;
                scope.arrayClass = _arrayClass;
                JSValue carried = scoped ? snapshotScopedBindings(_ctx, &scope, carryIndices, &_scopedBindings) : JS_UNDEFINED;
                status = JS_IsException(carried) ? @"failed" :
                    runRetainedProgram(_ctx, &scope, _programFactory, body, carried, discardCompletion, &value);
                JS_FreeValue(_ctx, carried);
                if (scoped && !currentBindings.registered) status = @"failed";
                if (JS_IsJobPending(_runtime)) status = @"failed";
                freePending(_ctx, &scope);
            }
            [mailbox close];
            if (_ctx) JS_SetContextOpaque(_ctx, NULL);
            if (_runtime) JS_SetInterruptHandler(_runtime, NULL, NULL);
            status = finalStatus(&scope, status);
            truncated = scope.truncated;
            dispatch_semaphore_signal(admissions);
        } else {
            status = @"busy";
        }
    }

    [_stateLock lock];
    if (control.isCancelled) status = @"cancelled";
    _runningControl = nil;
    [_stateLock unlock];
    BOOL completed = [status isEqualToString:@"completed"];
    if (currentBindings.registered) {
        if (completed) {
            freeScopedBindings(_ctx, &_scopedBindings);
            _scopedBindings = currentBindings;
        } else {
            freeScopedBindings(_ctx, &currentBindings);
        }
    }
    if (!completed && ![status isEqualToString:@"busy"]) [self destroyContext];
    [_runLock unlock];
    return response(status, output, truncated, completed ? value : nil);
}
@end
