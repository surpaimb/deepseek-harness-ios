#import "DSHQuickJS.h"

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) return 2;
        NSData *archive = [NSData dataWithContentsOfFile:@(argv[1])];
        if (archive == nil) return 2;
        id object = [NSJSONSerialization JSONObjectWithData:archive options:0 error:NULL];
        if (![object isKindOfClass:NSDictionary.class]) return 2;
        if (![@[@"npm_text_diff", @"npm_semver"] containsObject:object[@"id"] ?: NSNull.null]) return 2;
        NSString *source = object[@"source"];
        NSString *input = [NSString stringWithUTF8String:argv[2]];
        if (![source isKindOfClass:NSString.class] || input == nil) return 2;
        NSData *report = DSHRunQuickJS(source, input, 2.0, [DSHQuickJSRunControl new]);
        return fwrite(report.bytes, 1, report.length, stdout) == report.length ? 0 : 1;
    }
}
