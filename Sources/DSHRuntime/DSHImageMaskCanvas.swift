#if os(iOS)
import SwiftUI

/// Marks an edit region on one explicitly selected workspace image.
/// The resulting inline mask is attached to the normal edit confirmation flow.
@MainActor
@available(iOS 17.0, *)
public struct DSHImageMaskCanvas: View {
    private let workspace: DSHWorkspace
    private let sourcePath: String
    private let onConfirm: (DSHImageEditSelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var draft: DSHImageMaskDraft?
    @State private var history = DSHImageMaskHistory()
    @State private var currentStroke: DSHImageMaskStroke?
    @State private var mode = DSHImageMaskStroke.Mode.draw
    @State private var diameter = BrushSize.medium
    @State private var cursor = CGPoint(x: 0.5, y: 0.5)
    @State private var renderTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var loadFailed = false

    private struct Source: Equatable {
        let workspace: URL
        let path: String
    }

    private enum BrushSize: String, CaseIterable, Identifiable {
        case small = "细"
        case medium = "中"
        case large = "粗"
        var id: Self { self }
        var fraction: CGFloat {
            switch self {
            case .small: return 0.045
            case .medium: return 0.10
            case .large: return 0.18
            }
        }
    }

    public init(workspace: DSHWorkspace, sourcePath: String, onConfirm: @escaping (DSHImageEditSelection) -> Void) {
        self.workspace = workspace
        self.sourcePath = sourcePath
        self.onConfirm = onConfirm
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let draft {
                    paintingSurface(draft)
                    Text("\(draft.width) × \(draft.height) 像素").font(.caption).foregroundStyle(.secondary)
                    tools
                    Text(notice ?? "涂抹要编辑的区域。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if loadFailed {
                    ContentUnavailableView("无法打开图片", systemImage: "photo.badge.exclamationmark",
                                           description: Text("请重新选择工作区中的 PNG 或 JPEG。"))
                } else {
                    ProgressView("正在打开图片")
                }
            }
            .padding()
            .navigationTitle("编辑蒙版")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    icon("取消绘制", "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if renderTask != nil {
                        ProgressView().accessibilityLabel("正在生成蒙版")
                    } else {
                        icon("应用蒙版", "checkmark", action: apply)
                            .disabled(draft == nil || currentStroke != nil || !history.strokes.contains { $0.mode == .draw })
                            .accessibilityIdentifier("image-mask-apply")
                    }
                }
            }
        }
        .task(id: Source(workspace: workspace.rootURL, path: sourcePath)) { await loadDraft() }
        .onDisappear { renderTask?.cancel() }
    }

    private func loadDraft() async {
        let previous = renderTask
        previous?.cancel()
        draft = nil
        currentStroke = nil
        history.reset()
        cursor = CGPoint(x: 0.5, y: 0.5)
        notice = nil
        loadFailed = false
        _ = await previous?.value
        do {
            try Task.checkCancellation()
            let loaded = try await DSHImageMaskDraft.load(sourcePath: sourcePath, in: workspace)
            try Task.checkCancellation()
            draft = loaded
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { loadFailed = true }
        }
    }

    private var tools: some View {
        HStack(spacing: 4) {
            icon("绘制编辑区域", "paintbrush.pointed") { mode = .draw }
                .accessibilityIdentifier("image-mask-draw")
                .tint(mode == .draw ? .accentColor : .secondary)
                .accessibilityAddTraits(mode == .draw ? .isSelected : [])
            icon("擦除编辑区域", "eraser") { mode = .erase }
                .accessibilityIdentifier("image-mask-erase")
                .tint(mode == .erase ? .accentColor : .secondary)
                .accessibilityAddTraits(mode == .erase ? .isSelected : [])
            Menu {
                Picker("笔刷粗细", selection: $diameter) {
                    ForEach(BrushSize.allCases) { size in Text(size.rawValue).tag(size) }
                }
            } label: {
                Image(systemName: "circle.dotted").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("笔刷粗细")
            .accessibilityValue(diameter.rawValue)
            icon("撤销笔画", "arrow.uturn.backward") {
                history.undo()
                notice = nil
            }
            .disabled(!history.canUndo || currentStroke != nil)
            .keyboardShortcut("z", modifiers: [.command])
            .accessibilityIdentifier("image-mask-undo")
            icon("重做笔画", "arrow.uturn.forward") {
                history.redo()
                notice = nil
            }
            .disabled(!history.canRedo || currentStroke != nil)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .accessibilityIdentifier("image-mask-redo")
            icon("重置蒙版", "arrow.counterclockwise") {
                currentStroke = nil
                history.reset()
                notice = nil
            }
            .disabled(!history.canUndo && !history.canRedo && currentStroke == nil)
            .accessibilityIdentifier("image-mask-reset")
        }
        .buttonStyle(.borderless)
        .disabled(renderTask != nil)
    }

    private func paintingSurface(_ draft: DSHImageMaskDraft) -> some View {
        GeometryReader { geometry in
            let scale = max(0.001, min(geometry.size.width / CGFloat(draft.width), geometry.size.height / CGFloat(draft.height)))
            let size = CGSize(width: CGFloat(draft.width) * scale, height: CGFloat(draft.height) * scale)
            ZStack {
                Color.secondary.opacity(0.14)
                Image(decorative: draft.preview, scale: 1).resizable().interpolation(.high)
                paintOverlay
                if voiceOver {
                    Image(systemName: "scope")
                        .foregroundStyle(.white)
                        .shadow(color: .black, radius: 2)
                        .position(x: cursor.x * size.width, y: cursor.y * size.height)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(paintGesture(in: size))
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("image-mask-surface")
            .accessibilityLabel("蒙版画布")
            .accessibilityValue("横向 \(Int(cursor.x * 100))%，纵向 \(Int(cursor.y * 100))%")
            .accessibilityAction(named: Text("左移光标")) { moveCursor(x: -0.08, y: 0) }
            .accessibilityAction(named: Text("右移光标")) { moveCursor(x: 0.08, y: 0) }
            .accessibilityAction(named: Text("上移光标")) { moveCursor(x: 0, y: -0.08) }
            .accessibilityAction(named: Text("下移光标")) { moveCursor(x: 0, y: 0.08) }
            .accessibilityAction(named: Text("绘制光标位置")) { paintCursor(.draw) }
            .accessibilityAction(named: Text("擦除光标位置")) { paintCursor(.erase) }
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    private var paintOverlay: some View {
        let strokes = history.strokes
        let visible = currentStroke.map { strokes + [$0] } ?? strokes
        return Canvas { context, size in
            context.opacity = 0.54
            context.drawLayer { layer in
                for stroke in visible {
                    guard let shape = stroke.path(in: size) else { continue }
                    layer.blendMode = stroke.mode == .draw ? .normal : .destinationOut
                    if let dot = shape.dot { layer.fill(Path(ellipseIn: dot), with: .color(.blue)) }
                    else {
                        layer.stroke(Path(shape.path), with: .color(.blue),
                                     style: StrokeStyle(lineWidth: shape.diameter, lineCap: .round, lineJoin: .round))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func paintGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard renderTask == nil, canAddPoints else { return }
                let point = clamp(CGPoint(x: value.location.x / size.width, y: value.location.y / size.height))
                if currentStroke == nil {
                    notice = nil
                    currentStroke = DSHImageMaskStroke(mode: mode, diameter: diameter.fraction, points: [point])
                } else if let last = currentStroke?.points.last, hypot(last.x - point.x, last.y - point.y) > 0.0025 {
                    currentStroke?.points.append(point)
                }
            }
            .onEnded { _ in
                if let currentStroke { history.record(currentStroke) }
                currentStroke = nil
            }
    }

    private var canAddPoints: Bool {
        if history.canStartStroke, (currentStroke?.points.count ?? 0) < history.remainingPoints {
            return true
        }
        notice = "笔画已达上限，可撤销、应用或重置。"
        return false
    }

    private func paintCursor(_ mode: DSHImageMaskStroke.Mode) {
        guard renderTask == nil, currentStroke == nil, canAddPoints else { return }
        history.record(DSHImageMaskStroke(mode: mode, diameter: diameter.fraction, points: [cursor]))
        notice = nil
    }

    private func moveCursor(x: CGFloat, y: CGFloat) {
        cursor = clamp(CGPoint(x: cursor.x + x, y: cursor.y + y))
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(1, point.x)), y: max(0, min(1, point.y)))
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(label)
    }

    private func apply() {
        guard renderTask == nil, currentStroke == nil, let draft else { return }
        let strokes = history.strokes
        renderTask = Task {
            defer { renderTask = nil }
            do {
                let worker = Task.detached(priority: .userInitiated) { try draft.selection(for: strokes) }
                let selection = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                onConfirm(selection)
                dismiss()
            } catch is CancellationError {}
            catch DSHImageMaskDraftError.emptyMask { notice = "请先涂抹要编辑的区域。" }
            catch DSHImageMaskDraftError.tooLarge { notice = "蒙版超出大小限制。请重置后重新绘制。" }
            catch { notice = "无法生成蒙版。" }
        }
    }
}
#endif
