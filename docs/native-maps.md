# Apple 地图搜索与路线

`NativeCapabilities` 在 iOS/iPadOS 15 起提供地点搜索和 Apple 地图路线交接。`status(for: .maps)` 用于判断当前平台是否提供接口。搜索区域与路线起终点均由宿主提供，运行时无需定位授权。

## 地点搜索

宿主在用户确认搜索后，将地点名称或街道地址、区域中心和半径交给 `searchMaps(_:)`。MapKit 会将这份查询发往 Apple 地图服务。径向范围为 100 米至 50 公里，单次返回最多 10 条，运行时按实际距离和数量筛选结果，等待上限为 12 秒。请求可随宿主任务取消。 [MapKit 地点搜索](https://developer.apple.com/documentation/mapkit/mklocalsearch/request)

```swift
let center = try NativeMapCoordinate(latitude: 37.79545, longitude: -122.39364)
let request = try NativeMapSearch(query: "San Francisco Ferry Building",
                                  center: center, radiusMeters: 1_000, limit: 3)
let places = try await nativeCapabilities.searchMaps(request)
```

宿主将返回值暂存在视图状态中，同时显示对应的 Apple 地图。最小验证宿主使用 SwiftUI `Map` 和 `Marker` 呈现结果，报告只保存验收状态。 [Apple 地图服务条款第 2.4–2.5 节](https://developer.apple.com/support/downloads/terms/apple-developer-program/Apple-Developer-Program-License-Agreement-English.pdf#page=79)

## 路线交接

宿主在用户按下路线按钮后调用 `openMapsRoute(_:from:)`，并可传入发起交接的窗口场景。类型校验拒绝超出范围和非有限坐标，以及相同的起终点。Apple 地图使用这两个坐标和用户选择的驾车、步行、骑行或公共交通方式来呈现路线。返回值表示系统是否接收交接，请求由 Apple 地图展示。 [Apple 地图启动选项](https://developer.apple.com/documentation/mapkit/mkmapitem/openmaps(with:launchoptions:))

```swift
let start = try NativeMapCoordinate(latitude: 37.79545, longitude: -122.39364)
let end = try NativeMapCoordinate(latitude: 37.80138, longitude: -122.39818)
let route = try NativeMapRoute(origin: start, destination: end, travelMode: .walking)
let opened = try await nativeCapabilities.openMapsRoute(route, from: windowScene)
```

## 模拟器测试

默认运行坐标、搜索参数、路线参数和提前取消的检查。附加参数使用旧金山渡轮大厦搜索，必要时复测北京天安门广场。路线测试会把旧金山渡轮大厦至 15 号码头的步行路线交给 Apple 地图。使用专用模拟器运行包含路线交接的配置。

```sh
bash scripts/smoke-native-maps-ios.sh <simulator-UDID>
bash scripts/smoke-native-maps-ios.sh <simulator-UDID> --public-landmark --route-fixture
```

合成坐标的单元测试覆盖 MapKit 请求中心、区域和类型、距离与数量筛选、起终点顺序及出行方式映射。

```sh
xcodebuild -scheme dsh-ios-runtime-Package \
  -destination 'platform=iOS Simulator,id=<simulator-UDID>' \
  -derivedDataPath .artifacts/native-maps-unit/build \
  -only-testing:DSHRuntimeNativeTests/NativeMapsTests -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO test
```
