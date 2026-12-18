#if os(iOS)
import SwiftUI

@MainActor
struct DSHGalleryCropOverlay: View {
    typealias Crop = DSHWorkspaceImageTransform.Crop

    let image: CGImage
    @Binding var crop: Crop

    private enum Edge: String, CaseIterable, Identifiable {
        case left, top, right, bottom

        var id: Self { self }
        var horizontalCoordinate: Bool { self == .left || self == .right }

        var label: LocalizedStringKey {
            switch self {
            case .left: return "Left crop edge"
            case .top: return "Top crop edge"
            case .right: return "Right crop edge"
            case .bottom: return "Bottom crop edge"
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            if size.width > 0, size.height > 0 {
                let box = CGRect(x: crop.left * size.width, y: crop.top * size.height,
                                 width: (crop.right - crop.left) * size.width, height: (crop.bottom - crop.top) * size.height)
                ZStack(alignment: .topLeading) {
                    Image(image, scale: 1, label: Text("Local edit preview"))
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .accessibilityIdentifier("image-gallery-local-preview")
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: size))
                        path.addRect(box)
                    }
                    .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                    Rectangle()
                        .strokeBorder(.white, lineWidth: 1)
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                        .allowsHitTesting(false)
                    ForEach(Edge.allCases) { edge in
                        handle(edge, box: box, imageSize: size)
                    }
                }
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: "gallery-crop-image")
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
        }
    }

    private func handle(_ edge: Edge, box: CGRect, imageSize: CGSize) -> some View {
        Capsule()
            .fill(.white)
            .shadow(color: .black.opacity(0.75), radius: 1)
            .frame(width: edge.horizontalCoordinate ? 4 : 20, height: edge.horizontalCoordinate ? 20 : 4)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("gallery-crop-image")).onChanged { drag in
                let location = edge.horizontalCoordinate ? drag.location.x / imageSize.width : drag.location.y / imageSize.height
                move(edge, to: location)
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(edge.label))
            .accessibilityValue(Text(value(of: edge).formatted(.percent.precision(.fractionLength(0)))))
            .accessibilityIdentifier("image-gallery-crop-\(edge.rawValue)")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(edge, to: value(of: edge) + 0.01)
                case .decrement: move(edge, to: value(of: edge) - 0.01)
                @unknown default: break
                }
            }
            .position(handleCenter(edge, box: box))
    }

    private func handleCenter(_ edge: Edge, box: CGRect) -> CGPoint {
        switch edge {
        case .left: return CGPoint(x: box.minX, y: box.midY)
        case .top: return CGPoint(x: box.midX, y: box.minY)
        case .right: return CGPoint(x: box.maxX, y: box.midY)
        case .bottom: return CGPoint(x: box.midX, y: box.maxY)
        }
    }

    private func value(of edge: Edge) -> Double {
        switch edge {
        case .left: return crop.left
        case .top: return crop.top
        case .right: return crop.right
        case .bottom: return crop.bottom
        }
    }

    private func move(_ edge: Edge, to value: Double) {
        let minimumSpan = 0.05
        var (left, top, right, bottom) = (crop.left, crop.top, crop.right, crop.bottom)
        switch edge {
        case .left: left = max(0, min(value, right - minimumSpan))
        case .top: top = max(0, min(value, bottom - minimumSpan))
        case .right: right = min(1, max(value, left + minimumSpan))
        case .bottom: bottom = min(1, max(value, top + minimumSpan))
        }
        if let moved = Crop(left: left, top: top, right: right, bottom: bottom) { crop = moved }
    }
}
#endif
