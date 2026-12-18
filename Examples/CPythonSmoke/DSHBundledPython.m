#import "DSHBundledPython.h"
#import <Python/Python.h>
#include <math.h>

@interface DSHPythonRunControl ()
@property (atomic, readwrite, getter=isCancelled) BOOL cancelled;
@end

@implementation DSHPythonRunControl
- (void)cancel { self.cancelled = YES; }
@end

typedef struct {
    __unsafe_unretained DSHPythonRunControl *control;
    NSTimeInterval deadline;
} RunScope;

static NSData *failure(NSString *status) {
    NSDictionary *result = @{
        @"status": status, @"stdout": @"", @"stderr": @"",
        @"stdoutTruncated": @NO, @"stderrTruncated": @NO,
    };
    return [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
}

static PyStatus appendModulePath(PyConfig *config, NSString *directory) {
    wchar_t *path = Py_DecodeLocale(directory.fileSystemRepresentation, NULL);
    if (path == NULL) return PyStatus_Error("Invalid bundle path");
    PyStatus result = PyWideStringList_Append(&config->module_search_paths, path);
    PyMem_RawFree(path);
    return result;
}

static BOOL startPython(NSString *resources, NSString *modules, BOOL packageManager) {
    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    if (PyStatus_Exception(Py_PreInitialize(&preconfig))) return NO;

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.install_signal_handlers = 0;
    config.write_bytecode = 0;
    config.site_import = 0;
    config.module_search_paths_set = 1;
    PyStatus status = PyConfig_SetBytesString(&config, &config.home, resources.fileSystemRepresentation);
    if (!PyStatus_Exception(status) && packageManager) {
        NSString *executable = NSBundle.mainBundle.executablePath;
        status = executable != nil ? PyConfig_SetBytesString(&config, &config.executable, executable.fileSystemRepresentation)
                                  : PyStatus_Error("The host executable path is unavailable");
    }
    if (!PyStatus_Exception(status)) {
        status = appendModulePath(&config, [resources stringByAppendingPathComponent:@"stdlib"]);
    }
    if (!PyStatus_Exception(status)) status = appendModulePath(&config, modules);
    if (!PyStatus_Exception(status)) {
        status = appendModulePath(&config, [resources stringByAppendingPathComponent:@"packages"]);
    }
    if (!PyStatus_Exception(status) && packageManager) {
        status = appendModulePath(&config, [resources stringByAppendingPathComponent:@"OfflinePip/native"]);
    }
    if (!PyStatus_Exception(status) && packageManager) {
        status = appendModulePath(&config, [resources stringByAppendingPathComponent:@"OfflinePip/lib"]);
    }
    if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    return !PyStatus_Exception(status);
}

static int checkInterruption(PyObject *capsule, PyFrameObject *frame, int event, PyObject *arg) {
    RunScope *scope = PyCapsule_GetPointer(capsule, "DSHBundledPython.RunScope");
    if (scope == NULL) return -1;
    if (scope->control.isCancelled || NSProcessInfo.processInfo.systemUptime >= scope->deadline) {
        PyErr_SetNone(PyExc_TimeoutError);
        return -1;
    }
    return 0;
}

static PyObject *asPythonString(NSString *string) {
    NSData *utf8 = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 == nil) return NULL;
    return PyUnicode_DecodeUTF8(utf8.length ? utf8.bytes : "", (Py_ssize_t)utf8.length, "strict");
}

static NSData *invoke(NSString *moduleFile, NSString *input, NSArray<NSString *> *arguments, RunScope *scope) {
    PyObject *support = PyImport_ImportModule("dsh_python_runner");
    PyObject *function = support != NULL ? PyObject_GetAttrString(support, "run") : NULL;
    PyObject *module = asPythonString(moduleFile);
    PyObject *inputText = asPythonString(input);
    PyObject *args = PyTuple_New((Py_ssize_t)arguments.count);
    PyObject *capsule = PyCapsule_New(scope, "DSHBundledPython.RunScope", NULL);
    NSData *output = nil;

    if (function != NULL && module != NULL && inputText != NULL && args != NULL && capsule != NULL) {
        for (NSUInteger i = 0; i < arguments.count; i++) {
            PyObject *argument = asPythonString(arguments[i]);
            if (argument == NULL) goto cleanup;
            PyTuple_SET_ITEM(args, (Py_ssize_t)i, argument);
        }
        PyEval_SetTrace(checkInterruption, capsule);
        PyObject *result = PyObject_CallFunctionObjArgs(function, module, inputText, args, NULL);
        PyEval_SetTrace(NULL, NULL);
        if (result != NULL && PyUnicode_Check(result)) {
            Py_ssize_t length = 0;
            const char *utf8 = PyUnicode_AsUTF8AndSize(result, &length);
            if (utf8 != NULL && length <= 512 * 1024) {
                output = [NSData dataWithBytes:utf8 length:(NSUInteger)length];
            }
        }
        Py_XDECREF(result);
    }

cleanup:
    PyErr_Clear();
    Py_XDECREF(capsule);
    Py_XDECREF(args);
    Py_XDECREF(inputText);
    Py_XDECREF(module);
    Py_XDECREF(function);
    Py_XDECREF(support);
    return output;
}

static NSData *runBundledPython(NSString *module, NSString *input, NSArray<NSString *> *arguments,
                                NSTimeInterval timeLimit, DSHPythonRunControl *control, BOOL packageManager) {
    static NSLock *owner;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ owner = [NSLock new]; });
    if (![owner tryLock]) return failure(@"busy");

    @try {
        if (control.isCancelled) return failure(@"cancelled");
        if (Py_IsInitialized()) return failure(@"busy");
        BOOL carriesWheel = packageManager &&
            [@[@"inspect-wheel", @"install-wheel"] containsObject:arguments.firstObject ?: @""];
        if (timeLimit < 0.05 || timeLimit > 30 || !isfinite(timeLimit) || arguments.count > 8 ||
            [input lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > (carriesWheel ? 192 : 32) * 1024 ||
            [module rangeOfString:@"^[a-zA-Z_][a-zA-Z_0-9]{0,63}$" options:NSRegularExpressionSearch].length != module.length ||
            module.length == 0) {
            return failure(@"invalidInput");
        }
        for (NSString *argument in arguments) {
            if ([argument lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 2048) return failure(@"invalidInput");
        }

        NSString *resources = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"PythonResources"];
        NSString *modules = [resources stringByAppendingPathComponent:@"app"];
        NSString *moduleFile = [modules stringByAppendingPathComponent:[module stringByAppendingString:@".py"]];
        if ([module isEqualToString:@"dsh_python_runner"] ||
            (!packageManager && [module isEqualToString:@"dsh_pip_offline"]) ||
            ![NSFileManager.defaultManager fileExistsAtPath:moduleFile]) return failure(@"moduleUnavailable");
        if (!startPython(resources, modules, packageManager)) return failure(@"unavailable");

        RunScope scope = { control, NSProcessInfo.processInfo.systemUptime + timeLimit };
        NSData *result = invoke(moduleFile, input, arguments, &scope);
        BOOL timedOut = NSProcessInfo.processInfo.systemUptime >= scope.deadline;
        int finalized = Py_FinalizeEx();
        if (control.isCancelled) return failure(@"cancelled");
        if (timedOut) return failure(@"timedOut");
        if (finalized != 0) return failure(@"unavailable");
        return result ?: failure(@"failed");
    } @finally {
        [owner unlock];
    }
}

NSData *DSHRunBundledPython(NSString *module, NSString *input, NSArray<NSString *> *arguments,
                           NSTimeInterval timeLimit, DSHPythonRunControl *control) {
    return runBundledPython(module, input, arguments, timeLimit, control, NO);
}

NSData *DSHManageOfflinePythonPackages(NSString *operation, NSString *scope, NSString *input,
                                       NSTimeInterval timeLimit, DSHPythonRunControl *control) {
    return DSHManageOfflinePythonPackage(operation, scope, @"idna", input, timeLimit, control);
}

NSData *DSHManageOfflinePythonPackage(NSString *operation, NSString *scope, NSString *packageID, NSString *input,
                                    NSTimeInterval timeLimit, DSHPythonRunControl *control) {
    if (![@[@"catalog", @"install", @"remove", @"encode", @"inspect-wheel", @"install-wheel",
            @"workspace-wheel", @"workspace-wheels"] containsObject:operation] ||
        scope.length != 64 || [scope rangeOfString:@"^[a-f0-9]{64}$" options:NSRegularExpressionSearch].length != scope.length ||
        packageID.length < 1 || packageID.length > 32 ||
        [packageID rangeOfString:@"^[a-z][a-z0-9_-]*$" options:NSRegularExpressionSearch].length != packageID.length) {
        return failure(@"invalidInput");
    }
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                      inDomains:NSUserDomainMask].firstObject;
    if (base == nil) return failure(@"unavailable");
    NSString *root = [[base.path.stringByResolvingSymlinksInPath stringByAppendingPathComponent:@"DSHOfflinePython"]
                      stringByAppendingPathComponent:scope];
    return runBundledPython(@"dsh_pip_offline", input, @[operation, root, packageID], timeLimit, control, YES);
}
