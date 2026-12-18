#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  printf 'Usage: %s <build-directory> <expected-version> [booted-simulator-UDID]\n' "$0" >&2
  exit 2
fi

build="$(cd "$1" && pwd)"
expected="$2"
device="${3:-}"
framework="$build/DSHFFmpeg.xcframework"
out="$build/version-probe"
mkdir -p "$out"

cat > "$out/probe.m" <<'OBJC'
#import <DSHFFmpeg/DSHFFmpeg.h>
#include <stdio.h>

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        const unsigned char wav[] = {
            'R','I','F','F',40,0,0,0,'W','A','V','E',
            'f','m','t',' ',16,0,0,0,1,0,1,0,0x40,0x1f,0,0,0x80,0x3e,0,0,2,0,16,0,
            'd','a','t','a',4,0,0,0,0,0,1,0
        };
        NSString *version = DSHFFmpegProcessor.ffmpegVersion;
        NSData *input = [NSData dataWithBytes:wav length:sizeof(wav)];
        NSString *text = [DSHFFmpegProcessor commandProbe:input sections:DSHFFmpegProbeSectionsStreams
                                                    json:YES cancellation:nil error:NULL];
        NSData *json = [text dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *probe = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] : nil;
        NSArray *streams = probe[@"streams"];
        NSDictionary *stream = streams.firstObject;
        BOOL matches = [version isEqualToString:@(argv[1])];
        BOOL decoded = streams.count == 1 && [stream[@"codec_name"] isEqual:@"pcm_s16le"] &&
            [stream[@"sample_rate"] isEqual:@"8000"];
        printf("{\"version\":\"%s\",\"versionMatches\":%s,\"upstreamWAVProbe\":%s}\n",
               version.UTF8String, matches ? "true" : "false", decoded ? "true" : "false");
        return matches && decoded ? 0 : 1;
    }
}
OBJC

link_probe() {
  local sdk="$1" platform="$2" slice="$3" target="$4" sdk_path
  local parent="$framework/$slice"
  local native="$parent/DSHFFmpeg.framework"
  grep -Fx "FFmpeg $expected" "$native/Licenses/SourceVersion.txt"
  [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$native/Info.plist")" == "$expected" ]]
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  xcrun vtool -arch arm64 -show-build "$native/DSHFFmpeg" | tee "$out/$sdk-framework-platform.txt"
  grep -Eq "platform[[:space:]]+$platform$" "$out/$sdk-framework-platform.txt"
  xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdk_path" -fobjc-arc -Wall -Wextra -Werror \
    -F "$parent" "$out/probe.m" -framework DSHFFmpeg -framework Foundation \
    -Wl,-rpath,"$parent" -o "$out/$sdk-probe"
  xcrun vtool -arch arm64 -show-build "$out/$sdk-probe" | tee "$out/$sdk-probe-platform.txt"
  grep -Eq "platform[[:space:]]+$platform$" "$out/$sdk-probe-platform.txt"
}

link_probe iphonesimulator IOSSIMULATOR ios-arm64-simulator arm64-apple-ios15.0-simulator
link_probe iphoneos IOS ios-arm64 arm64-apple-ios15.0

if [[ -n "$device" ]]; then
  xcrun simctl spawn "$device" "$out/iphonesimulator-probe" "$expected" | tee "$out/simulator-report.json"
fi
