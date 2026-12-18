import DSHMath
import DSHRuntime
import PhotosUI
import SwiftUI

@main
@MainActor
struct VerificationApp: App {
    @StateObject private var harness = Harness()
    @StateObject private var routes = VerificationIntentRouter.shared
    #if DSH_MINI_APP_WIDGET
    @StateObject private var progressRoutes = VerificationProgressRouter.shared
    #endif

    init() { VerificationShortcuts.refreshInstalledMiniApps() }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let runtimeSmoke = DeviceRuntimeSmokeView(arguments: ProcessInfo.processInfo.arguments) {
                runtimeSmoke
            } else {
                debugHome
            }
            #else
            sessionHome
            #endif
        }
    }

    #if DEBUG
    @ViewBuilder
    private var debugHome: some View {
        #if targetEnvironment(simulator)
        if let componentSmoke {
            componentSmoke
        } else if let imageSmoke = ImageGenerationSmokeView(arguments: ProcessInfo.processInfo.arguments) {
            imageSmoke
        } else if let configuration = SimulatorSmoke.Configuration(arguments: ProcessInfo.processInfo.arguments) {
            SimulatorSmokeView(configuration: configuration)
        } else {
            sessionHome.task {
                await VerificationIntentSmoke.runIfRequested()
                await VerificationMathSmoke.runIfRequested()
                #if DSH_MINI_APP_WIDGET
                await VerificationMiniAppWidgetSmoke.runIfRequested()
                #endif
            }
        }
        #else
        sessionHome
        #endif
    }

    #if targetEnvironment(simulator)
    private var componentSmoke: AnyView? {
        #if DSH_NATIVE_MEDIA
        if let media = VerificationNativeMediaSmokeView(arguments: ProcessInfo.processInfo.arguments) {
            return AnyView(media)
        }
        #endif
        #if DSH_NATIVE_GIT
        if let git = NativeGitSmokeView(arguments: ProcessInfo.processInfo.arguments) {
            return AnyView(git)
        }
        if let remoteGit = RemoteGitSmokeView(arguments: ProcessInfo.processInfo.arguments) {
            return AnyView(remoteGit)
        }
        #endif
        return nil
    }
    #endif
    #endif

    private var sessionHome: some View {
        SessionView(harness: harness, routes: routes)
            .modifier(VerificationBotIntentNavigation(harness: harness, routes: routes))
            .sheet(item: $routes.miniApp) { VerificationMiniAppSheet(presentation: $0) }
            #if DSH_MINI_APP_WIDGET
            .onOpenURL { url in
                if let route = DSHSessionProgressLink.routeID(in: url, scheme: VerificationProgressSurface.scheme) {
                    progressRoutes.open(route)
                } else {
                    Task { await routes.openMiniAppWidgetLink(url) }
                }
            }
            .task(id: progressRoutes.request?.id) {
                guard let request = progressRoutes.request, progressRoutes.claim(request) else { return }
                if await harness.openProgressSession(request.route), !Task.isCancelled {
                    routes.openConversations()
                    harness.focusProgressConversation()
                }
            }
            .alert("无法打开 Mini App", isPresented: $routes.miniAppLinkFailed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("此快捷入口已失效或当前不可用。")
            }
            #endif
    }
}

@MainActor
struct SessionView: View {
    @ObservedObject var harness: Harness
    @ObservedObject var routes: VerificationIntentRouter
    @Environment(\.scenePhase) private var scenePhase
    @State private var input = ""
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var visibleSheet: SheetTarget?
    @State private var editPrompt = ""
    @FocusState private var messageFocused: Bool

    private struct CanvasDraftDestination: Hashable {
        let sessionID: String
        let workspaceURL: URL
    }

    private enum SheetTarget: Hashable, Identifiable {
        case gallery(CanvasDraftDestination?)
        case conversationShare(String)
        case math, imageMask, packages, bundledPlugins, sessionTrash, deepSeekHistory, bots, workspaceFiles, workspaceAlarms
        case imageInspiration, imageEditInspiration
        #if DSH_LOCAL_JS_PLUGINS
        case localJavaScriptPlugins
        #endif
        #if DSH_SHARE_INBOX
        case shareInbox
        #endif
        #if canImport(DSHSwiftTermTerminal)
        case terminal, offlinePackages, officialCLI
        #endif
        #if canImport(DSHAEC3)
        case echoTools
        #endif
        #if DSH_NATIVE_MEDIA
        case nativeMedia, workspacePython
        #endif
        #if DSH_NATIVE_GIT
        case remoteGit, gitFileMerge, gitRepositoryMerge
        #endif
        #if DSH_MINI_APP_REACT
        case miniAppStudio
        #endif
        #if DSH_VERIFICATION_WATCH
        case watch
        #endif

        var id: Self { self }
    }

    var body: some View {
        NavigationStack(path: $routes.conversationPath) {
            ScrollViewReader { scroll in
                conversationForm
                    #if DSH_MINI_APP_WIDGET
                    .onChange(of: harness.progressConversationFocus, initial: true) { _, request in
                        if request != nil { scroll.scrollTo("verification-conversation", anchor: .top) }
                    }
                    #endif
                    .onChange(of: harness.approval?.hasDetailedInput == true) { _, showingApproval in
                        if showingApproval {
                            messageFocused = false
                            scroll.scrollTo("verification-tool-approval", anchor: .center)
                        } else {
                            scroll.scrollTo("verification-conversation", anchor: .top)
                        }
                    }
                    .onReceive(harness.photoAlbums.$request.dropFirst()) { request in
                        if request != nil {
                            messageFocused = false
                            scroll.scrollTo(VerificationPhotoAlbumSection.scrollTarget, anchor: .center)
                        } else {
                            scroll.scrollTo("verification-conversation", anchor: .top)
                        }
                    }
            }
                .navigationTitle("DSH 验证")
                .toolbar { primaryToolbar }
                .task { harness.prepareWorkspace() }
                .onChange(of: harness.sessionID) { _, sessionID in
                    selectedPhoto = nil
                    if case .conversationShare(let selected) = visibleSheet, selected != sessionID {
                        visibleSheet = nil
                    }
                }
                .onChange(of: routes.openedBotRequest) { _, request in
                    if request != nil { visibleSheet = nil }
                }
                .sheet(item: $visibleSheet, content: sheetContent)
                .navigationDestination(for: VerificationIntentRouter.ConversationPage.self) { _ in
                    if let client = harness.client { ACPSmokeView(client: client) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        harness.refreshPhotoAlbumAccess()
                        harness.reconnectEvents()
                    }
                    if phase == .background {
                        harness.photoAlbums.cancelRequest()
                        harness.pauseOrderedBotRound()
                    }
                }
        }
    }

    private var conversationForm: some View {
        Form {
            modelSettings
            VerificationBrowserSection(session: harness.browserSession,
                                       locked: harness.connecting || harness.modelConfigured,
                                       toolApproval: harness.approval?.isBrowser == true ? harness.approval : nil,
                                       decideTool: { harness.approve($0, requestID: $1) })
            VerificationPhotoAlbumSection(session: harness.photoAlbums, connecting: harness.connecting,
                                          running: harness.running,
                                          modelService: URL(string: harness.baseURL)?.host ?? harness.provider,
                                          configure: { enabled in
                                              Task { await harness.configurePhotoAlbums(enabled: enabled) }
                                          })
            imageSettings
            imageEditingDraft
            if let confirmation = harness.imageConfirmation {
                imageRequest(confirmation)
            }
            if let sessionID = harness.sessionID {
                conversationSection(sessionID)
                #if DSH_NATIVE_VOICE
                Section {
                    VerificationVoiceSection(canSend: harness.canSendVoice, latestReply: harness.latestAssistantReply,
                                             workspace: harness.workspace, sessionID: sessionID,
                                             onSend: harness.sendVoice)
                        .id(sessionID)
                }
                #endif
            }
            if let round = harness.orderedBotRound {
                Section {
                    HStack {
                        Label("顺序群聊 \(round.completedMembers.count) / \(round.members.count)", systemImage: "person.2")
                        Spacer()
                        Button { harness.stopOrderedBotRound() } label: {
                            Label("停止群聊", systemImage: "stop.circle").labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            if let approval = harness.approval, !approval.isBrowser {
                Section("工具审批") {
                    Text(approval.isPhotos ? "系统相簿请求" : approval.name)
                    if let reason = approval.reason, !approval.isPhotos {
                        if approval.hasDetailedInput {
                            ScrollView {
                                Text(reason).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier(approval.isLocalScript ? "local-js-plugin-approval-input" : "workspace-alarm-approval-input")
                            }
                            .frame(maxHeight: 180)
                        } else { Text(reason) }
                    }
                    Button("仅允许一次") { harness.approve(.allowOnce, requestID: approval.id) }
                        .accessibilityIdentifier(approval.isPhotos ? "photo-albums-agent-approve" : "tool-approve-once")
                    Button("拒绝", role: .destructive) { harness.approve(.reject, requestID: approval.id) }
                    #if DSH_VERIFICATION_WATCH
                    if approval.canHandOffToWatch {
                        VerificationWatchHandoff(watch: harness.watchSession, requestID: approval.id) {
                            harness.handOffApprovalToWatch(approval.id)
                        }
                    }
                    #endif
                }
                .id("verification-tool-approval")
            }
            if let question = harness.question {
                QuestionForm(request: question, submit: harness.answer)
                    .id(question.id)
            }
            #if DSH_NATIVE_GIT
            VerificationNativeGitReview(approval: harness.nativeGit)
            #endif
            if !harness.status.isEmpty {
                Section("运行状态") { Text(harness.status).textSelection(.enabled) }
            }
        }
    }

    private var modelSettings: some View {
        Section("模型") {
            TextField("服务", text: $harness.provider).textInputAutocapitalization(.never)
                .disabled(harness.modelConfigured)
            TextField("模型", text: $harness.model).textInputAutocapitalization(.never)
                .disabled(harness.modelConfigured)
            TextField("自定义服务地址（可选）", text: $harness.baseURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .disabled(harness.modelConfigured)
            SecureField("API Key", text: $harness.apiKey).textInputAutocapitalization(.never)
                .disabled(harness.modelConfigured)
            if harness.provider != "deepseek-official" {
                Toggle("模型支持图片", isOn: $harness.configureImages).disabled(harness.modelConfigured)
            }
            Button(harness.sessionID == nil ? "创建会话" : "恢复会话") { harness.connect() }
                .disabled(harness.connecting || harness.client != nil)
            if harness.sessionID != nil {
                Button("新建会话") { harness.newSession() }
                    .disabled(harness.connecting || harness.running || !harness.eventsConnected || harness.orderedBotRound != nil)
            }
            if harness.client != nil {
                NavigationLink("验证 ACP", value: VerificationIntentRouter.ConversationPage.acp)
            }
        }
    }

    private func conversationSection(_ sessionID: String) -> some View {
        Section("会话") {
            Text(sessionID).font(.caption).textSelection(.enabled)
                .accessibilityIdentifier("verification-session-id")
                .id("verification-conversation")
            if !harness.transcript.isEmpty {
                Text(harness.transcript).textSelection(.enabled)
                if harness.transcript.contains("$") || harness.transcript.contains(#"\("#) || harness.transcript.contains(#"\["#) {
                    Button {
                        visibleSheet = .math
                    } label: {
                        Label("查看公式", systemImage: "function")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("查看公式")
                }
            }
            if !harness.liveText.isEmpty {
                Text(harness.liveText).textSelection(.enabled)
            }
            if !harness.draftImages.isEmpty {
                Label("已添加 \(harness.draftImages.count) 张图片", systemImage: "photo")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("已添加图片")
                    .accessibilityValue(Text("\(harness.draftImages.count)"))
                    .accessibilityIdentifier("verification-draft-images")
            }
            HStack {
                if harness.modelAcceptsImages && !harness.isOfficialHeadlessSession {
                    if !harness.draftImages.isEmpty {
                        Button {
                            selectedPhoto = nil
                            harness.clearDraftImages()
                        } label: {
                            Label("移除图片", systemImage: "xmark.circle")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    if harness.canAddDraftImages {
                        PhotosPicker(selection: $selectedPhoto, matching: .images) {
                            Label("添加图片", systemImage: "photo.badge.plus")
                        }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                }
                TextField("消息", text: $input, axis: .vertical)
                    .focused($messageFocused)
                    .accessibilityIdentifier("verification-message-draft")
                Button {
                    harness.send(input)
                    selectedPhoto = nil
                    input = ""
                } label: {
                    Label(harness.running && !harness.isOfficialHeadlessSession ? "排队发送" : "发送", systemImage: "arrow.up.circle.fill")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44)
                .disabled((input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && harness.draftImages.isEmpty)
                          || !harness.eventsConnected || harness.connecting || harness.orderedBotRound != nil
                          || (harness.running && harness.isOfficialHeadlessSession))
                if harness.running {
                    Menu {
                        if !harness.isOfficialHeadlessSession && harness.orderedBotRound == nil {
                            Button("插话", systemImage: "text.bubble") {
                                harness.steer(input)
                                input = ""
                            }
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        Button("打断", systemImage: "stop.circle", role: .destructive) { harness.cancel() }
                    } label: {
                        Label("运行操作", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
            .task(id: selectedPhoto) {
                guard let selectedPhoto else { return }
                await harness.loadPhoto(selectedPhoto)
                if self.selectedPhoto == selectedPhoto { self.selectedPhoto = nil }
            }
            if harness.client != nil && !harness.eventsConnected {
                Button("重新连接事件流") { harness.reconnectEvents() }
                    .disabled(harness.connecting)
            }
        }
    }

    @ToolbarContentBuilder
    private var primaryToolbar: some ToolbarContent {
        #if DEBUG && targetEnvironment(simulator) && DSH_SHARE_INBOX
        ToolbarItemGroup(placement: .topBarLeading) {
            if let fixture = ProcessInfo.processInfo.environment["DSH_VERIFICATION_SHARE_FIXTURE_URL"].flatMap(URL.init(string:)) {
                ShareLink(item: fixture, preview: SharePreview("分享测试")) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("分享测试链接")
                    .accessibilityIdentifier("verification-share-fixture")
            }
            if let path = ProcessInfo.processInfo.environment["DSH_VERIFICATION_SHARE_FIXTURE_FILE"] {
                ShareLink(item: URL(fileURLWithPath: path), preview: SharePreview("分享测试文件")) { Image(systemName: "doc") }
                    .accessibilityLabel("分享测试文件")
                    .accessibilityIdentifier("verification-share-file-fixture")
            }
        }
        #endif
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Button("分享会话长图", systemImage: "square.and.arrow.up") {
                    guard let sessionID = harness.sessionID else { return }
                    messageFocused = false
                    visibleSheet = .conversationShare(sessionID)
                }
                .disabled(harness.client == nil || harness.sessionID == nil || harness.running || harness.connecting)
                Button("会话回收站", systemImage: "trash") { visibleSheet = .sessionTrash }
                    .disabled(harness.client == nil)
                Button("导入 DeepSeek 历史", systemImage: "tray.and.arrow.down") { visibleSheet = .deepSeekHistory }
                    .disabled(harness.client == nil || harness.running || harness.connecting || harness.orderedBotRound != nil)
                    .accessibilityIdentifier("verification-deepseek-history")
                Button("本机 Bot", systemImage: "person.2") { visibleSheet = .bots }
                    .disabled(harness.botRouter == nil || harness.running || harness.connecting || harness.orderedBotRound != nil)
                Button("随包插件", systemImage: "puzzlepiece.extension") { visibleSheet = .bundledPlugins }
                    .disabled(harness.client == nil)
                Button("工作区文件", systemImage: "folder") { visibleSheet = .workspaceFiles }
                    .disabled(harness.workspace == nil)
                Button("工作区闹钟", systemImage: "alarm") { visibleSheet = .workspaceAlarms }
                    .disabled(harness.workspaceAlarms == nil)
                #if DSH_VERIFICATION_WATCH
                Button("Apple Watch", systemImage: "applewatch") { visibleSheet = .watch }
                #endif
                #if DSH_LOCAL_JS_PLUGINS
                Button("本机 JavaScript 插件", systemImage: "curlybraces") { visibleSheet = .localJavaScriptPlugins }
                    .disabled(harness.localJavaScriptPluginStore == nil)
                    .accessibilityIdentifier("verification-local-js-plugins")
                #endif
                Button("图片灵感", systemImage: "sparkles") { visibleSheet = .imageInspiration }
                    .disabled(harness.client == nil || harness.sessionID == nil)
                #if DSH_SHARE_INBOX
                Button("分享收件箱", systemImage: "tray.and.arrow.down") { visibleSheet = .shareInbox }
                #endif
                #if DSH_MINI_APP_REACT
                Button("小应用", systemImage: "square.grid.2x2") { visibleSheet = .miniAppStudio }
                #endif
                #if DSH_NATIVE_MEDIA
                Button("本机文件与媒体", systemImage: "doc.on.doc") { visibleSheet = .nativeMedia }
                Button("运行 Python 脚本", systemImage: "chevron.left.forwardslash.chevron.right") { visibleSheet = .workspacePython }
                #endif
                #if DSH_NATIVE_GIT
                Button("远程 Git", systemImage: "arrow.down.to.line") { visibleSheet = .remoteGit }
                Button("合并文件版本", systemImage: "arrow.triangle.merge") { visibleSheet = .gitFileMerge }
                Button("合并仓库到新工作区", systemImage: "folder.badge.plus") { visibleSheet = .gitRepositoryMerge }
                #endif
                #if canImport(DSHAEC3)
                Button("回声消除", systemImage: "waveform") { visibleSheet = .echoTools }
                #endif
                #if canImport(DSHSwiftTermTerminal)
                Button("离线依赖包", systemImage: "shippingbox") { visibleSheet = .offlinePackages }
                    .disabled(harness.client == nil)
                Button("DSH 命令行", systemImage: "command") { visibleSheet = .officialCLI }
                    .disabled(harness.client == nil)
                #endif
            } label: {
                Label("本机工具", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(harness.workspace == nil)
            .accessibilityIdentifier("verification-local-tools")
            #if canImport(DSHSwiftTermTerminal)
            Button { visibleSheet = .terminal } label: {
                Label("工作区终端", systemImage: "terminal")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(harness.client == nil || harness.workspace == nil)
            #endif
            Button { visibleSheet = .packages } label: {
                Label("端内包管理", systemImage: "shippingbox")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(harness.client == nil)
            Button {
                messageFocused = false
                let destination: CanvasDraftDestination?
                if let sessionID = harness.sessionID, let workspace = harness.workspace {
                    destination = .init(sessionID: sessionID, workspaceURL: workspace.rootURL)
                } else {
                    destination = nil
                }
                visibleSheet = .gallery(destination)
            } label: {
                Label("工作区图库", systemImage: "photo.on.rectangle.angled")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(harness.workspace == nil)
        }
    }

    private func sheetContent(_ target: SheetTarget) -> AnyView {
        switch target {
        #if DSH_VERIFICATION_WATCH
        case .watch:
            return AnyView(VerificationWatchSettings(watch: harness.watchSession))
        #endif
        case .workspaceAlarms:
            guard let alarms = harness.workspaceAlarms else { return AnyView(EmptyView()) }
            return AnyView(VerificationWorkspaceAlarms(alarms: alarms))
        case .workspaceFiles:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(NavigationStack {
                DSHWorkspaceFilesView(workspace: workspace)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { visibleSheet = nil } label: {
                                Label("关闭", systemImage: "xmark").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                            }
                        }
                    }
            })
        #if DSH_LOCAL_JS_PLUGINS
        case .localJavaScriptPlugins:
            guard let store = harness.localJavaScriptPluginStore else { return AnyView(EmptyView()) }
            return AnyView(VerificationLocalJavaScriptPluginsView(store: store, onChanged: harness.applyLocalJavaScriptPlugins))
        #endif
        #if DSH_SHARE_INBOX
        case .shareInbox:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationShareInboxView(workspace: workspace, router: harness.botRouter, addToConversation: { draft in
                input += input.isEmpty ? draft : "\n\n\(draft)"
                visibleSheet = nil
            }, sendToBot: { draft, destination in
                try await harness.submitSharedDraft(draft, to: destination)
                visibleSheet = nil
            }))
        #endif
        case .packages:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            return AnyView(VerificationPackagesSection(client: client))
        case .bundledPlugins:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            return AnyView(VerificationBundledPluginsView(client: client))
        case .sessionTrash:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            if harness.running || !harness.eventsConnected {
                return AnyView(VerificationSessionTrashView(client: client, openSessionID: harness.sessionID))
            }
            return AnyView(VerificationSessionTrashView(client: client, openSessionID: harness.sessionID, onResume: { id in
                harness.resumeSavedSession(id)
            }))
        case .deepSeekHistory:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            return AnyView(VerificationDeepSeekHistoryView(client: client, onOpenSession: harness.focusSavedSession))
        case .conversationShare(let sessionID):
            guard let client = harness.client, sessionID == harness.sessionID else { return AnyView(EmptyView()) }
            return AnyView(VerificationConversationShareView(client: client, sessionID: sessionID))
        case .bots:
            guard let router = harness.botRouter else { return AnyView(EmptyView()) }
            return AnyView(VerificationBotsView(router: router, onOpenSession: { id in
                harness.resumeSavedSession(id)
            }, onFocusSession: { id in
                try await harness.focusSavedSession(id)
            }, onRunRound: harness.runOrderedBotRound))
        case .gallery(let destination):
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            let receive: (([DSHImageAttachment]) throws -> Void)?
            if let destination, destination.sessionID == harness.sessionID,
               destination.workspaceURL == workspace.rootURL, harness.canAddDraftImages {
                receive = { references in
                    try harness.addDraftImages(references, sessionID: destination.sessionID, workspaceURL: destination.workspaceURL)
                    visibleSheet = nil
                }
            } else {
                receive = nil
            }
            let edit: ((DSHWorkspaceImage) -> Void)? = harness.canEditImages ? { image in
                harness.selectImageForEditing(image)
                visibleSheet = nil
            } : nil
            return AnyView(DSHImageGalleryView(workspace: workspace, studioClient: harness.client,
                                               onCanvasReferences: receive, onEdit: edit))
        case .imageInspiration, .imageEditInspiration:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            let editing = target == .imageEditInspiration
            return AnyView(VerificationImageInspirationView(client: client,
                                                           actionTitle: editing ? "添加到编辑指令" : "添加到消息草稿") { prompt in
                if editing {
                    editPrompt += editPrompt.isEmpty ? prompt : "\n\n\(prompt)"
                } else {
                    input += input.isEmpty ? prompt : "\n\n\(prompt)"
                }
                visibleSheet = nil
            })
        case .imageMask:
            guard let workspace = harness.workspace, let image = harness.selectedImageForEditing else {
                return AnyView(EmptyView())
            }
            return AnyView(DSHImageMaskCanvas(workspace: workspace, sourcePath: image.relativePath, onConfirm: { selection in
                harness.attachPaintedMask(selection)
                visibleSheet = nil
            }))
        case .math:
            return AnyView(mathSheet)
        #if canImport(DSHSwiftTermTerminal)
        case .terminal:
            guard let client = harness.client, let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationTerminalView(client: client, workspace: workspace))
        case .offlinePackages:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            return AnyView(VerificationOfflinePackagesView(client: client))
        case .officialCLI:
            guard let client = harness.client else { return AnyView(EmptyView()) }
            return AnyView(VerificationOfficialCLIView(client: client, canStart: harness.canStartOfficialHeadless,
                                                       lastResult: harness.headlessOutput, run: { task, format in
                harness.beginOfficialHeadless(task, format: format)
                visibleSheet = nil
            }))
        #endif
        #if canImport(DSHAEC3)
        case .echoTools:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationEchoView(workspace: workspace))
        #endif
        #if DSH_NATIVE_MEDIA
        case .nativeMedia:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationNativeMediaSection(workspace: workspace, tools: harness.nativeMedia))
        case .workspacePython:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationPythonWorkspaceSheet(workspace: workspace, tools: harness.nativeMedia) { path in
                harness.showSelectedPythonScript(path)
            })
        #endif
        #if DSH_NATIVE_GIT
        case .remoteGit:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationRemoteGitSheet(workspace: workspace))
        case .gitFileMerge:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationGitFileMergeSheet(workspace: workspace))
        case .gitRepositoryMerge:
            guard let workspace = harness.workspace else { return AnyView(EmptyView()) }
            return AnyView(VerificationGitRepositoryMergeSheet(workspace: workspace))
        #endif
        #if DSH_MINI_APP_REACT
        case .miniAppStudio:
            return AnyView(VerificationMiniAppStudio())
        #endif
        }
    }

    private var mathSheet: some View {
        NavigationStack {
            VerificationMathView(harness.transcript)
                .navigationTitle("公式")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    Button { visibleSheet = nil } label: {
                        Label("关闭公式", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                }
        }
    }

    private var imageSettings: some View {
        DisclosureGroup {
            Toggle("启用生成与编辑", isOn: $harness.generateImages)
            if harness.generateImages {
                TextField("生图服务地址", text: $harness.imageBaseURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                TextField("生图模型", text: $harness.imageModel)
                    .textInputAutocapitalization(.never)
                SecureField("生图 API Key", text: $harness.imageAPIKey)
                    .textInputAutocapitalization(.never)
                Toggle("请求 Base64 返回", isOn: $harness.imageRequestBase64)
            }
        } label: {
            Label("工作区图片服务", systemImage: "photo.badge.plus")
        }
        .disabled(harness.connecting || harness.modelConfigured)
    }

    @ViewBuilder
    private var imageEditingDraft: some View {
        if let source = harness.selectedImageForEditing {
            Section("编辑图片") {
                HStack {
                    Label(source.name, systemImage: "photo")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button { visibleSheet = .imageMask } label: {
                        Label("标记编辑区域", systemImage: "paintbrush.pointed")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(harness.imageEditRunning)
                    Button { harness.clearEditSelection() } label: {
                        Label("清除所选图片", systemImage: "xmark.circle")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                }
                if harness.paintedImageSelection != nil {
                    HStack {
                        Label("已标记编辑区域", systemImage: "square.dashed")
                        Spacer()
                        Button { harness.clearPaintedMask() } label: {
                            Label("移除蒙版", systemImage: "eraser")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("编辑指令", text: $editPrompt, axis: .vertical)
                    Button { visibleSheet = .imageEditInspiration } label: {
                        Label("查找图片编辑灵感", systemImage: "sparkles")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(harness.client == nil || harness.imageEditRunning)
                }
                Button("编辑图片", systemImage: "wand.and.stars") { harness.editSelectedImage(editPrompt) }
                    .disabled(harness.running || harness.imageEditRunning || editPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        if harness.imageEditRunning {
            Button("取消编辑", systemImage: "stop.circle", role: .destructive) { harness.cancelImageEdit() }
        }
    }

    private func imageRequest(_ confirmation: Harness.ImageConfirmation) -> some View {
        Section(confirmation.preview.isEdit ? "确认发送编辑请求" : "确认发送生图请求") {
            LabeledContent("服务", value: confirmation.preview.endpoint.absoluteString)
            LabeledContent("模型", value: confirmation.preview.configuration.model)
            LabeledContent("尺寸", value: confirmation.preview.configuration.size.rawValue)
            Text(confirmation.preview.prompt).textSelection(.enabled)
            if case .edit(let edit) = confirmation.preview {
                imageSnapshot(edit.source, label: "编辑源图")
                if let mask = edit.mask { imageSnapshot(mask, label: "编辑蒙版", showsTransparency: true) }
            }
            Button(confirmation.preview.isEdit ? "发送编辑" : "生成一张",
                   systemImage: confirmation.preview.isEdit ? "wand.and.stars" : "photo.badge.plus") {
                harness.answerImage(confirmation.id, approved: true)
            }
            Button("拒绝", systemImage: "xmark.circle", role: .destructive) {
                harness.answerImage(confirmation.id, approved: false)
            }
        }
    }

    @ViewBuilder
    private func imageSnapshot(_ snapshot: DSHImageEditSnapshot, label: String, showsTransparency: Bool = false) -> some View {
        if let image = UIImage(data: snapshot.data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 220)
                .background(showsTransparency ? Color(uiColor: .systemGray3) : .clear)
                .accessibilityLabel(Text("\(label) \(snapshot.width) × \(snapshot.height)"))
        }
        Text(snapshot.path).font(.footnote).textSelection(.enabled)
    }
}

@MainActor
final class Harness: ObservableObject {
    @Published var provider: String
    @Published var model: String
    @Published var baseURL: String
    @Published var apiKey = ""
    @Published var configureImages: Bool
    @Published var generateImages: Bool
    @Published var imageBaseURL: String
    @Published var imageModel: String
    @Published var imageAPIKey = ""
    @Published var imageRequestBase64: Bool
    @Published private(set) var sessionID: String? {
        didSet {
            #if DSH_VERIFICATION_WATCH
            if oldValue != sessionID { watchSession.clear() }
            #endif
        }
    }
    @Published private(set) var client: DSHClient?
    @Published private(set) var approval: Approval? {
        didSet {
            #if DSH_VERIFICATION_WATCH
            if oldValue?.id != approval?.id { watchSession.revokeApproval() }
            #endif
        }
    }
    @Published private(set) var question: QuestionForm.Request?
    @Published private(set) var status = ""
    @Published private(set) var transcript = ""
    @Published private(set) var latestAssistantReply: String?
    @Published private(set) var liveText = ""
    @Published private(set) var running = false
    @Published private(set) var connecting = false
    @Published private(set) var eventsConnected = false {
        didSet {
            #if DSH_VERIFICATION_WATCH
            if !eventsConnected { watchSession.clear() }
            #endif
        }
    }
    @Published private(set) var modelConfigured = false
    @Published private(set) var modelAcceptsImages = false
    @Published private(set) var draftImages: [DSHImageAttachment] = []
    @Published private(set) var imageConfirmation: ImageConfirmation?
    @Published private(set) var workspace: DSHWorkspace?
    @Published private(set) var workspaceAlarms: DSHWorkspaceAlarms?
    @Published private(set) var botRouter: DSHBots?
    @Published private(set) var orderedBotRound: DSHBotOrderedRound?
    @Published private(set) var selectedImageForEditing: DSHWorkspaceImage?
    @Published private(set) var paintedImageSelection: DSHImageEditSelection?
    @Published private(set) var headlessOutput: DSHHeadlessResult?
    @Published private(set) var imageEditRunning = false
    @Published private(set) var canEditImages = false
    #if DSH_MINI_APP_WIDGET
    @Published private(set) var progressConversationFocus: UUID?
    #endif
    #if DSH_LOCAL_JS_PLUGINS
    @Published private(set) var localJavaScriptPluginStore: DSHQuickJSPluginStore?
    #endif
    let browserSession = VerificationBrowserSession()
    let photoAlbums: VerificationPhotoAlbumSession
    #if DSH_VERIFICATION_WATCH
    let watchSession = VerificationWatchSession()
    private var approvalSubmissionInProgress = false
    #endif
    #if DSH_NATIVE_MEDIA
    let nativeMedia = VerificationNativeMediaTools()
    #endif
    #if DSH_NATIVE_GIT
    let nativeGit = VerificationNativeGitApproval()
    #endif

    private let credentials = DSHCredentials(hostBundleID: Bundle.main.bundleIdentifier ?? "dev.dshruntime.verification")
    private let scope: VerificationHarnessScope
    #if DSH_MINI_APP_WIDGET
    private let sessionProgress: VerificationSessionProgress
    #endif
    private var engine: DSHEmbeddedRuntime?
    private var eventReader: Task<Void, Never>?
    private var tools: DSHHostToolDispatcher?
    private var orderedBotTask: Task<Void, Never>?
    private var openedSession: String?
    private var headlessFormat = DSHHeadlessOutputFormat.text
    private var turn: UUID?
    private var imageConfirmationReply: CheckedContinuation<Bool, Never>?
    private var imageEditor: DSHImageEditor?
    private var directImageEdit: Task<Void, Never>?

    init() {
        let scope = VerificationHarnessScope()
        let preferences = scope.preferences
        self.scope = scope
        photoAlbums = VerificationPhotoAlbumSession(enabled: preferences.bool(forKey: "photoAlbumToolsEnabled"))
        #if DSH_MINI_APP_WIDGET
        sessionProgress = VerificationSessionProgress(scope: scope)
        #endif
        provider = preferences.string(forKey: "modelProvider") ?? (scope.fixtureEndpoint == nil ? "deepseek-official" : "anthropic-compatible")
        model = preferences.string(forKey: "modelName") ?? (scope.fixtureEndpoint == nil ? "deepseek-flash" : "verification-progress-fixture")
        baseURL = preferences.string(forKey: "modelURL") ?? scope.fixtureEndpoint?.absoluteString ?? ""
        configureImages = preferences.bool(forKey: "modelImages")
        generateImages = preferences.bool(forKey: "generateWorkspaceImages")
        imageBaseURL = preferences.string(forKey: "imageProviderURL") ?? ""
        imageModel = preferences.string(forKey: "imageProviderModel") ?? ""
        imageRequestBase64 = preferences.bool(forKey: "imageRequestBase64")
        sessionID = preferences.string(forKey: "sessionID")
    }

    struct Approval {
        let id: DSHValue
        let name: String
        let reason: String?
        var isBrowser: Bool { name.hasPrefix("host_browser_") }
        var isPhotos: Bool { name.hasPrefix("host_photo_") }
        var isLocalScript: Bool { name.hasPrefix("host_javascript_plugin_") }
        var hasDetailedInput: Bool { isPhotos || isLocalScript || name == VerificationAlarmTool.name }
        #if DSH_VERIFICATION_WATCH
        var canHandOffToWatch: Bool { !isBrowser && !hasDetailedInput }
        #endif
    }

    struct ImageConfirmation {
        let id: UUID
        let preview: ImagePreview
    }

    enum ImagePreview {
        case generate(DSHImageGenerationPreview)
        case edit(DSHImageEditPreview)

        var isEdit: Bool {
            if case .edit = self { return true }
            return false
        }
        var configuration: DSHImageGenerationConfiguration {
            switch self {
            case .generate(let item): item.configuration
            case .edit(let item): item.configuration
            }
        }
        var endpoint: URL {
            switch self {
            case .generate(let item): item.configuration.endpoint
            case .edit(let item): item.endpoint
            }
        }
        var prompt: String {
            switch self {
            case .generate(let item): item.prompt
            case .edit(let item): item.prompt
            }
        }
    }

    func prepareWorkspace() {
        guard workspace == nil else { return }
        do {
            workspace = try DSHWorkspace(id: scope.workspaceID)
            try prepareAlarms(root: scope.supportRoot)
        }
        catch { status = error.localizedDescription }
    }

    private func prepareAlarms(root: URL) throws {
        if workspaceAlarms == nil {
            workspaceAlarms = try DSHWorkspaceAlarms(privateDirectory: root.appendingPathComponent("NativeAlarms", isDirectory: true),
                                                     scopeID: scope.workspaceID)
        }
    }

    #if DSH_NATIVE_MEDIA
    func showSelectedPythonScript(_ path: String) { status = "DSH 已选择 Python 脚本 \(path)" }
    #endif

    @discardableResult
    func connect() -> Task<Void, Never>? {
        guard !connecting else { return nil }
        connecting = true
        status = "正在启动内嵌运行时"
        return Task {
            defer { connecting = false }
            do {
                let root = scope.supportRoot
                let project = try self.workspace ?? DSHWorkspace(id: scope.workspaceID)
                self.workspace = project
                try prepareAlarms(root: root)
                let workspace = project.rootURL
                let sample = workspace.appendingPathComponent("welcome.txt")
                if !FileManager.default.fileExists(atPath: sample.path) {
                    try await project.write(Data("这份文件存储在当前 App 的工作区。".utf8), to: "welcome.txt")
                }
                let runtime = engine ?? VerificationRuntimeProfile.makeRuntime(
                    dataDirectory: root.appendingPathComponent("Runtime", isDirectory: true)
                )
                engine = runtime
                let client = try await runtime.start()
                let info = try await client.call("runtime/info")
                guard VerificationRuntimeProfile.matches(info), let version = info["nodeVersion"]?.string else {
                    throw DSHTransportError.unexpectedResponse
                }
                let url = baseURL.isEmpty ? nil : URL(string: baseURL)
                let loopback = url?.host == "127.0.0.1" && url?.scheme == "http"
                if !baseURL.isEmpty && (url?.host == nil || (url?.scheme != "https" && !loopback)) {
                    throw VerificationError.invalidProviderURL
                }
                let account = "\(provider)|\(url?.absoluteString ?? "")"
                let key: String?
                if let fixtureEndpoint = scope.fixtureEndpoint {
                    guard url == fixtureEndpoint, provider == "anthropic-compatible" else { throw VerificationError.invalidProviderURL }
                    key = "dsh-simulator-fixture"
                } else {
                    key = apiKey.isEmpty ? try credentials.get(account: account) : apiKey
                }
                if !modelConfigured {
                    var hostTools = [
                        DSHHostTool(
                            name: "host_workspace_file_count",
                            description: "Count the visible files in the app's workspace using the native host.",
                            parameters: ["type": .string("object"), "additionalProperties": .bool(false)]
                        ) { input in
                            guard input.object?.isEmpty == true else {
                                return DSHHostToolResult(text: "This tool takes no arguments.", isError: true)
                            }
                            let files = try FileManager.default.contentsOfDirectory(
                                at: workspace, includingPropertiesForKeys: [.isRegularFileKey],
                                options: [.skipsHiddenFiles]
                            )
                            let count = try files.filter {
                                try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                            }.count
                            return DSHHostToolResult(text: String(count))
                        }
                    ]
                    if let workspaceAlarms, workspaceAlarms.status != .unsupported {
                        hostTools.append(VerificationAlarmTool.registration(for: workspaceAlarms))
                    }
                    #if DSH_NATIVE_MEDIA
                    hostTools.append(contentsOf: nativeMedia.tools(workspace: project))
                    #endif
                    #if DSH_NATIVE_GIT
                    hostTools.append(contentsOf: nativeGit.tools(workspace: project))
                    #endif
                    hostTools.append(contentsOf: try await browserSession.tools(workspace: project))
                    let media = generateImages ? try imageTools(workspace: project) : nil
                    if let media { hostTools.append(contentsOf: media.tools) }
                    let dispatcher = DSHHostToolDispatcher(tools: hostTools)
                    try await client.initialize(workspace: workspace, model: .init(
                        provider: provider, model: model, baseURL: url, apiKey: key,
                        inputModalities: provider != "deepseek-official" && configureImages ? [.text, .image] : nil
                    ), tools: dispatcher.tools)
                    modelAcceptsImages = (try? await client.modelInputModalities())?.contains(.image) ?? false
                    tools = dispatcher
                    imageEditor = media?.editor
                    canEditImages = media != nil
                    modelConfigured = true
                    if scope.fixtureEndpoint == nil, !apiKey.isEmpty {
                        try credentials.set(apiKey, account: account)
                        apiKey = ""
                    }
                    imageAPIKey = ""
                    scope.preferences.set(generateImages, forKey: "generateWorkspaceImages")
                    scope.preferences.set(imageBaseURL, forKey: "imageProviderURL")
                    scope.preferences.set(imageModel, forKey: "imageProviderModel")
                    scope.preferences.set(imageRequestBase64, forKey: "imageRequestBase64")
                }
                scope.preferences.set(provider, forKey: "modelProvider")
                scope.preferences.set(model, forKey: "modelName")
                scope.preferences.set(baseURL, forKey: "modelURL")
                scope.preferences.set(configureImages, forKey: "modelImages")
                try await listen(client)
                if let sessionID {
                    if openedSession != sessionID {
                        try await client.resume(sessionID: sessionID)
                        openedSession = sessionID
                    }
                    try await refresh(client, id: sessionID)
                } else {
                    setSession(try await client.createSession())
                }
                botRouter = try? DSHBots(client: client, privateDirectory: root, accountID: scope.accountID, workspaceID: scope.workspaceID)
                self.client = client
                status = "已连接 · Node \(version)"
                do {
                    #if DSH_LOCAL_JS_PLUGINS
                    if localJavaScriptPluginStore == nil {
                        localJavaScriptPluginStore = try DSHQuickJSPluginStore(
                            privateAccountDirectory: root.appendingPathComponent("LocalJavaScript/verification", isDirectory: true),
                            workspace: project
                        )
                    }
                    #endif
                    try await refreshManagedWorkspaceTools()
                } catch {
                    photoAlbums.setEnabled(false)
                    status = "已连接 · 本机工具加载失败。\(error.localizedDescription)"
                }
            } catch {
                eventReader?.cancel()
                eventReader = nil
                eventsConnected = false
                status = error.localizedDescription
            }
        }
    }

    func newSession() {
        guard let client, !connecting, orderedBotRound == nil else { return }
        connecting = true
        Task {
            defer { connecting = false }
            do { setSession(try await client.createSession()) }
            catch { status = error.localizedDescription }
        }
    }

    #if DSH_LOCAL_JS_PLUGINS
    func applyLocalJavaScriptPlugins() async throws {
        guard localJavaScriptPluginStore != nil else { throw SavedSessionUnavailable() }
        try await refreshManagedWorkspaceTools()
    }
    #endif

    private func refreshManagedWorkspaceTools(photoAlbumsEnabled: Bool? = nil) async throws {
        guard let client, let tools else { throw SavedSessionUnavailable() }
        var registrations = photoAlbums.registrations(enabled: photoAlbumsEnabled ?? photoAlbums.enabled)
        #if DSH_LOCAL_JS_PLUGINS
        if let store = localJavaScriptPluginStore {
            let age = scope.preferences.integer(forKey: "dshQuickJSPluginViewerAge")
            registrations += try await store.tools(viewerAge: (1...18).contains(age) ? age : nil)
        }
        #endif
        try await tools.replaceManagedTools(registrations, client: client)
    }

    func configurePhotoAlbums(enabled: Bool) async {
        guard !connecting, photoAlbums.enabled != enabled, !enabled || !running else { return }
        connecting = true
        defer { connecting = false }
        if !enabled {
            photoAlbums.setEnabled(false)
            scope.preferences.set(false, forKey: "photoAlbumToolsEnabled")
        }
        do {
            if enabled {
                guard try await photoAlbums.authorize() else { return }
            }
            if client != nil {
                try await refreshManagedWorkspaceTools(photoAlbumsEnabled: enabled)
            }
            photoAlbums.setEnabled(enabled)
            scope.preferences.set(enabled, forKey: "photoAlbumToolsEnabled")
        } catch {
            photoAlbums.setEnabled(false)
            status = "相簿工具更新失败。\(error.localizedDescription)"
        }
    }

    func refreshPhotoAlbumAccess() {
        guard photoAlbums.refreshAuthorization() else { return }
        scope.preferences.set(false, forKey: "photoAlbumToolsEnabled")
        guard client != nil, !connecting else { return }
        Task {
            do { try await refreshManagedWorkspaceTools() }
            catch { status = "相簿权限已撤销。\(error.localizedDescription)" }
        }
    }

    func resumeSavedSession(_ id: String) {
        guard orderedBotRound == nil else { return }
        Task {
            do { try await focusSavedSession(id) }
            catch { status = error.localizedDescription }
        }
    }

    func focusSavedSession(_ id: String) async throws {
        guard let client, eventsConnected, !connecting, !running else { throw SavedSessionUnavailable() }
        connecting = true
        defer { connecting = false }
        if sessionID != id {
            do {
                _ = try await client.call("session/status/get", params: ["sessionId": .string(id)])
            } catch let error as DSHRPCError where error.message == "Root session is not active" {
                try await client.resume(sessionID: id)
            }
            setSession(id)
        }
        try await refresh(client, id: id)
        await updateRunning(client, id: id)
    }

    #if DSH_MINI_APP_WIDGET
    func focusProgressConversation() { progressConversationFocus = UUID() }

    func openProgressSession(_ route: UUID) async -> Bool {
        prepareWorkspace()
        guard let id = sessionID, let workspace, sessionProgress.resolve(route, selectedSessionID: id, workspace: workspace) else {
            status = "此会话入口已失效。"
            return false
        }
        if client == nil {
            guard let connection = connect() else { return false }
            await connection.value
        }
        return client != nil && openedSession == id && sessionID == id &&
            sessionProgress.resolve(route, selectedSessionID: id, workspace: workspace)
    }
    #endif

    #if DSH_VERIFICATION_WATCH
    private var currentWatchScope: VerificationWatchSession.Scope? {
        guard let sessionID, let workspace else { return nil }
        return .init(accountID: scope.accountID, workspacePath: workspace.rootURL.standardizedFileURL.path, sessionID: sessionID)
    }

    func handOffApprovalToWatch(_ requestID: DSHValue) {
        guard let approval, approval.id == requestID, approval.canHandOffToWatch,
              let currentWatchScope, running, eventsConnected, !approvalSubmissionInProgress, client != nil else { return }
        watchSession.handOff(requestID, scope: currentWatchScope) { [weak self] decision, requestID in
            guard let self, self.currentWatchScope == currentWatchScope, self.running,
                  self.approval?.canHandOffToWatch == true else { return false }
            return self.approve(decision, requestID: requestID)
        }
    }
    #endif

    #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
    private func publishProgress(_ phase: DSHSessionProgress.Phase, for id: String) {
        guard sessionID == id else { return }
        #if DSH_MINI_APP_WIDGET
        if let workspace { try? sessionProgress.publish(phase, sessionID: id, workspace: workspace) }
        #endif
        #if DSH_VERIFICATION_WATCH
        if let currentWatchScope { watchSession.publish(phase, scope: currentWatchScope) }
        #endif
    }

    private func approvalProgressResolved() {
        guard running, approval == nil, question == nil else { return }
        #if DSH_MINI_APP_WIDGET
        if let sessionID, let workspace {
            try? sessionProgress.resumeAfterApproval(sessionID: sessionID, workspace: workspace)
        }
        #endif
        #if DSH_VERIFICATION_WATCH
        if let currentWatchScope { watchSession.resumeAfterApproval(scope: currentWatchScope) }
        #endif
    }

    private static func terminalPhase(for event: DSHValue) -> DSHSessionProgress.Phase? {
        guard event["type"]?.string == "turn/end", let outcome = event["data"]?["reason"]?["kind"]?.string else { return nil }
        return outcome == "completed" ? .completed : .interrupted
    }
    #endif

    private struct SavedSessionUnavailable: LocalizedError {
        var errorDescription: String? { "等待当前会话结束并连接后再切换。" }
    }

    #if DSH_SHARE_INBOX
    func submitSharedDraft(_ draft: String, to destination: DSHBotDestination) async throws {
        guard let router = botRouter, eventsConnected, !connecting, !running, orderedBotRound == nil else {
            throw SavedSessionUnavailable()
        }
        let id = try await router.open(destination)
        try await focusSavedSession(id)
        guard botRouter === router, sessionID == id, eventsConnected, !connecting, !running, orderedBotRound == nil else {
            throw SavedSessionUnavailable()
        }
        connecting = true
        defer { connecting = false }
        try Task.checkCancellation()
        try await router.submit(draft, to: destination)
    }
    #endif

    func runOrderedBotRound(_ round: DSHBotOrderedRound) -> Bool {
        guard let botRouter, let client, eventsConnected, !connecting, !running,
              orderedBotTask == nil, !round.completed, !round.stopped else { return false }
        orderedBotRound = round
        orderedBotTask = Task {
            defer {
                orderedBotTask = nil
                orderedBotRound = nil
            }
            do {
                var state = round
                while !state.completed && !state.stopped {
                    try Task.checkCancellation()
                    guard eventsConnected else { throw SavedSessionUnavailable() }
                    if let member = state.pendingMember {
                        let id = try await botRouter.sessionID(for: .group(group: state.groupID, member: member))
                        if id != sessionID { try await focusSavedSession(id) }
                    }
                    state = try await botRouter.advanceOrderedRound(group: state.groupID, roundID: state.id) { [weak self] id in
                        guard let self else { throw CancellationError() }
                        try Task.checkCancellation()
                        try await self.focusSavedSession(id)
                    }
                    orderedBotRound = state
                    if state.pendingMember == nil, let id = sessionID { await updateRunning(client, id: id) }
                }
                if state.completed { status = "顺序群聊已完成。" }
            } catch is CancellationError {
                return
            } catch {
                status = error.localizedDescription
            }
        }
        return true
    }

    func pauseOrderedBotRound() { orderedBotTask?.cancel() }

    func stopOrderedBotRound() {
        guard let round = orderedBotRound, let botRouter else { return }
        let task = orderedBotTask
        Task {
            do {
                let stopped = try await botRouter.stopOrderedRound(group: round.groupID, roundID: round.id)
                task?.cancel()
                if let member = stopped.pendingMember, let client {
                    let id = try await botRouter.sessionID(for: .group(group: stopped.groupID, member: member))
                    try await client.cancel(sessionID: id)
                }
                status = "已停止顺序群聊。"
            } catch { status = error.localizedDescription }
        }
    }

    var canSendVoice: Bool {
        client != nil && sessionID != nil && eventsConnected && !connecting && !running && draftImages.isEmpty && orderedBotRound == nil
    }

    func sendVoice(_ prompt: String) {
        guard canSendVoice else { return }
        send(prompt)
    }

    var isOfficialHeadlessSession: Bool {
        guard let id = sessionID, id.hasPrefix("headless-"),
              let suffix = UUID(uuidString: String(id.dropFirst("headless-".count))) else { return false }
        return id == "headless-" + suffix.uuidString.lowercased()
    }

    var canStartOfficialHeadless: Bool { client != nil && eventsConnected && !connecting && !running && orderedBotRound == nil }

    func beginOfficialHeadless(_ task: String, format: DSHHeadlessOutputFormat) {
        guard let client, canStartOfficialHeadless else { return }
        headlessFormat = format
        if isOfficialHeadlessSession {
            send(task)
            return
        }
        connecting = true
        Task {
            do {
                let id = try await client.prepareOfficialHeadlessSession()
                setSession(id)
                connecting = false
                send(task)
            } catch {
                connecting = false
                status = error.localizedDescription
            }
        }
    }

    func send(_ prompt: String) {
        guard let client, let sessionID, eventsConnected, !connecting, orderedBotRound == nil else { return }
        let headless = isOfficialHeadlessSession
        if headless && running { return }
        let images = draftImages
        draftImages.removeAll()
        if running {
            Task {
                do {
                    try await client.prompt(prompt, images: images, sessionID: sessionID)
                    status = "消息已排队"
                } catch { status = error.localizedDescription }
            }
            return
        }
        liveText = "我　\(prompt)\n"
        running = true
        #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
        publishProgress(.running, for: sessionID)
        #endif
        let turn = UUID()
        self.turn = turn
        let format = headlessFormat
        Task {
            do {
                if headless {
                    headlessOutput = nil
                    let result = try await client.runOfficialHeadless(prompt, sessionID: sessionID, format: format)
                    headlessOutput = result
                    status = "单次任务退出码 \(result.exitCode)"
                    #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                    publishProgress(result.exitCode == 0 ? .completed : .interrupted, for: sessionID)
                    #endif
                } else {
                    if prompt.hasPrefix("/") && images.isEmpty {
                        try await client.call("session/query", params: [
                            "sessionId": .string(sessionID),
                            "contentBlocks": .array([.object(["type": .string("text"), "text": .string(prompt)])])
                        ])
                    } else {
                        try await client.prompt(prompt, images: images, sessionID: sessionID)
                    }
                    try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
                }
                try await refresh(client, id: sessionID)
            }
            catch {
                status = error.localizedDescription
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                if self.turn == turn { publishProgress(.interrupted, for: sessionID) }
                #endif
            }
            if self.turn == turn {
                self.turn = nil
                if eventsConnected { await updateRunning(client, id: sessionID) }
                if !running {
                    liveText = ""
                    approval = nil
                    question = nil
                }
            }
        }
    }

    func loadPhoto(_ item: PhotosPickerItem) async {
        guard let requestedSession = sessionID, let workspaceURL = workspace?.rootURL else { return }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw DSHImageAttachment.ValidationError.unsupportedImage
            }
            let selected = try await Task.detached { try DSHImageAttachment(selectedImage: data) }.value
            guard !Task.isCancelled, sessionID == requestedSession, workspace?.rootURL == workspaceURL else { return }
            try addDraftImages([selected], sessionID: requestedSession, workspaceURL: workspaceURL)
        } catch let error as VerificationError {
            status = error.localizedDescription
        } catch {
            if !Task.isCancelled { status = "无法导入这张图片" }
        }
    }

    var canAddDraftImages: Bool {
        modelAcceptsImages && !isOfficialHeadlessSession && sessionID != nil && client != nil &&
            eventsConnected && !connecting && orderedBotRound == nil &&
            draftImages.count < DSHImageAttachment.maximumPromptCount
    }

    func addDraftImages(_ images: [DSHImageAttachment], sessionID: String, workspaceURL: URL) throws {
        guard self.sessionID == sessionID, workspace?.rootURL == workspaceURL, canAddDraftImages else {
            throw VerificationError.draftImagesUnavailable
        }
        let next = draftImages + images
        do { try DSHImageAttachment.validatePromptBatch(next) }
        catch { throw VerificationError.draftImagesTooLarge }
        draftImages = next
    }

    func clearDraftImages() { draftImages.removeAll() }

    func answerImage(_ id: UUID, approved: Bool) {
        guard imageConfirmation?.id == id else { return }
        let reply = imageConfirmationReply
        imageConfirmationReply = nil
        imageConfirmation = nil
        reply?.resume(returning: approved)
    }

    func selectImageForEditing(_ image: DSHWorkspaceImage) {
        guard canEditImages else { return }
        clearPaintedMask()
        selectedImageForEditing = image
    }

    func attachPaintedMask(_ selection: DSHImageEditSelection) {
        guard selection.hasMask, selection.sourcePath == selectedImageForEditing?.relativePath else { return }
        paintedImageSelection = selection
    }

    func clearPaintedMask() { paintedImageSelection = nil }

    func clearEditSelection() {
        selectedImageForEditing = nil
        clearPaintedMask()
    }

    func editSelectedImage(_ prompt: String) {
        guard directImageEdit == nil, !running, let imageEditor, let selection = takeEditSelection() else { return }
        imageEditRunning = true
        directImageEdit = Task { [weak self] in
            guard let self else { return }
            defer {
                imageEditRunning = false
                directImageEdit = nil
            }
            do {
                let result = try await imageEditor.edit(prompt, selection: selection) { [weak self] preview in
                    guard let self else { return false }
                    return try await self.confirmImage(.edit(preview))
                }
                status = result.map { "已保存编辑结果 · \($0.relativePath)" } ?? "已取消编辑"
            } catch is CancellationError {
                status = "已取消编辑"
            } catch { status = error.localizedDescription }
        }
    }

    func cancelImageEdit() { directImageEdit?.cancel() }

    private func takeEditSelection() -> DSHImageEditSelection? {
        guard let selectedImageForEditing else { return nil }
        let selection = paintedImageSelection ?? DSHImageEditSelection(sourcePath: selectedImageForEditing.relativePath)
        clearEditSelection()
        return selection
    }

    private func imageTools(workspace: DSHWorkspace) throws -> (tools: [DSHHostTool], editor: DSHImageEditor) {
        guard let baseURL = URL(string: imageBaseURL) else {
            throw DSHImageGenerationError.invalidConfiguration
        }
        let configuration = try DSHImageGenerationConfiguration(
            baseURL: baseURL, model: imageModel,
            inlineResponse: imageRequestBase64 ? .requestBase64 : .providerDefault
        )
        let account = "workspace-images|\(configuration.endpoint.absoluteString)"
        if !imageAPIKey.isEmpty {
            guard (1...8192).contains(imageAPIKey.utf8.count),
                  imageAPIKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw DSHImageGenerationError.missingCredential
            }
            try credentials.set(imageAPIKey, account: account)
        } else if try credentials.get(account: account) == nil {
            throw DSHImageGenerationError.missingCredential
        }
        let imageCredentials = DSHImageGenerationCredentials.keychain(credentials, account: account)
        let editor = DSHImageEditor(configuration: configuration, workspace: workspace, credentials: imageCredentials)
        let generate = DSHImageGenerator(configuration: configuration, workspace: workspace,
                                         credentials: imageCredentials).hostTool { [weak self] preview in
            guard let self else { return false }
            return try await self.confirmImage(.generate(preview))
        }
        let edit = editor.hostTool { [weak self] _ in
            guard let self, !self.imageEditRunning else { return nil }
            return self.takeEditSelection()
        } confirm: { [weak self] preview in
            guard let self else { return false }
            return try await self.confirmImage(.edit(preview))
        }
        return ([generate, edit], editor)
    }

    private func confirmImage(_ preview: ImagePreview) async throws -> Bool {
        try Task.checkCancellation()
        guard imageConfirmation == nil else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: false)
                    return
                }
                imageConfirmationReply = reply
                imageConfirmation = ImageConfirmation(id: id, preview: preview)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.answerImage(id, approved: false) }
        }
    }

    func steer(_ text: String) {
        guard let client, let sessionID, running, orderedBotRound == nil else { return }
        Task {
            do {
                try await client.steer(text, sessionID: sessionID)
                status = "已提交插话"
            } catch { status = error.localizedDescription }
        }
    }

    func cancel() {
        guard let client, let sessionID else { return }
        #if DSH_VERIFICATION_WATCH
        watchSession.revokeApproval()
        #endif
        photoAlbums.cancelRequest()
        Task {
            do { try await client.cancel(sessionID: sessionID) }
            catch { status = error.localizedDescription }
        }
    }

    @discardableResult
    func approve(_ decision: DSHApproval, requestID: DSHValue) -> Bool {
        guard let client else { return false }
        #if DSH_VERIFICATION_WATCH
        guard !approvalSubmissionInProgress, eventsConnected, approval?.id == requestID else { return false }
        approvalSubmissionInProgress = true
        watchSession.revokeApproval()
        #endif
        Task {
            #if DSH_VERIFICATION_WATCH
            defer { approvalSubmissionInProgress = false }
            #endif
            do {
                try await client.approve(requestID: requestID, decision: decision)
                if approval?.id == requestID { approval = nil }
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                approvalProgressResolved()
                #endif
            } catch { status = error.localizedDescription }
        }
        return true
    }

    func answer(_ requestID: String, _ result: DSHValue) {
        guard let client else { return }
        Task {
            do {
                try await client.reply(to: .string(requestID), result: result)
                if question?.id == requestID { question = nil }
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                approvalProgressResolved()
                #endif
            } catch { status = error.localizedDescription }
        }
    }

    func reconnectEvents() {
        guard eventReader == nil, !connecting, let client, let sessionID else { return }
        connecting = true
        Task {
            defer { connecting = false }
            do {
                try await listen(client)
                try await refresh(client, id: sessionID)
                await updateRunning(client, id: sessionID)
                status = "已连接"
            } catch { status = error.localizedDescription }
        }
    }

    private func setSession(_ id: String) {
        #if DSH_MINI_APP_WIDGET
        if sessionID != id {
            progressConversationFocus = nil
            sessionProgress.clear()
        }
        #endif
        sessionID = id
        openedSession = id
        transcript = ""
        latestAssistantReply = nil
        headlessOutput = nil
        liveText = ""
        draftImages.removeAll()
        clearEditSelection()
        approval = nil
        question = nil
        photoAlbums.cancelRequest()
        scope.preferences.set(id, forKey: "sessionID")
    }

    private func listen(_ client: DSHClient) async throws {
        let stream = try await client.events()
        eventReader?.cancel()
        eventsConnected = true
        eventReader = Task { [weak self] in
            do {
                for try await message in stream {
                    guard !Task.isCancelled else { return }
                    if self?.tools?.handle(message, client: client) == true { continue }
                    self?.consume(message)
                }
                if !Task.isCancelled { self?.status = "事件流已断开" }
            } catch {
                if !Task.isCancelled { self?.status = error.localizedDescription }
            }
            if !Task.isCancelled {
                self?.eventReader = nil
                self?.eventsConnected = false
                self?.photoAlbums.cancelRequest()
            }
        }
    }

    private func refresh(_ client: DSHClient, id: String) async throws {
        var offset = 0
        var restored: [String] = []
        var latest: String?
        #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
        var restoredPhase: DSHSessionProgress.Phase?
        #endif
        repeat {
            let page = try await client.call("session/history", params: [
                "sessionId": .string(id), "offset": .integer(offset), "limit": .integer(100)
            ])
            guard let events = page["events"]?.array, let next = page["nextOffset"]?.integer else {
                throw DSHTransportError.unexpectedResponse
            }
            restored += events.compactMap { Self.historyText(from: $0) }
            #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
            for event in events {
                if event["type"]?.string == "turn/start" { restoredPhase = nil }
                if let terminal = Self.terminalPhase(for: event) { restoredPhase = terminal }
            }
            #endif
            for event in events where event["type"]?.string == "assistant/message" {
                let text = event["data"]?["message"]?["content"]?.array?.filter { $0["type"]?.string == "text" }
                    .compactMap { $0["text"]?.string }.joined()
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { latest = text }
            }
            if events.count < 100 || next <= offset { break }
            offset = next
        } while true
        if sessionID == id {
            transcript = restored.joined()
            latestAssistantReply = latest
            #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
            if let restoredPhase, !running { publishProgress(restoredPhase, for: id) }
            #endif
        }
    }

    private func updateRunning(_ client: DSHClient, id: String) async {
        do {
            let current = try await client.call("session/status/get", params: ["sessionId": .string(id)])
            if sessionID == id, turn == nil {
                running = current["status"]?.string == "running"
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                if running { publishProgress(approval == nil && question == nil ? .running : .awaitingApproval, for: id) }
                #endif
            }
        } catch { status = error.localizedDescription }
    }

    private func consume(_ message: DSHMessage) {
        guard let sessionID, message.sessionID == sessionID else { return }
        switch message.method {
        #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
        case "session.event":
            if let event = message.params?["event"] {
                if event["type"]?.string == "turn/start" { publishProgress(.running, for: sessionID) }
                if let phase = Self.terminalPhase(for: event) { publishProgress(phase, for: sessionID) }
            }
        #endif
        case "session.status":
            if message.params?["status"]?.string == "running" {
                running = true
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                publishProgress(approval == nil && question == nil ? .running : .awaitingApproval, for: sessionID)
                #endif
            } else if turn == nil {
                running = false
                liveText = ""
                approval = nil
                question = nil
                if let client {
                    Task { try? await refresh(client, id: sessionID) }
                }
            }
        case "session.assistant-stream":
            if let chunk = message.params?["frame"]?["chunk"], chunk["type"]?.string == "text-delta" {
                liveText += chunk["text"]?.string ?? ""
            }
        case "approval/request":
            if let id = message.id {
                approval = Approval(id: id, name: message.params?["toolName"]?.string ?? "本机工具",
                                    reason: message.params?["reason"]?.string)
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                publishProgress(.awaitingApproval, for: sessionID)
                #endif
            }
        case "user-question/ask":
            if let id = message.id?.string,
               let items = message.params?["questions"]?.array?.compactMap(QuestionForm.Item.init),
               !items.isEmpty {
                question = QuestionForm.Request(id: id, cancellationID: message.params?["requestId"]?.string, items: items)
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                publishProgress(.awaitingApproval, for: sessionID)
                #endif
            }
        case "user-question.cancelled":
            if question?.cancellationID == message.params?["requestId"]?.string {
                question = nil
                #if DSH_MINI_APP_WIDGET || DSH_VERIFICATION_WATCH
                approvalProgressResolved()
                #endif
            }
        default: break
        }
    }

    private static func historyText(from event: DSHValue) -> String? {
        let data = event["data"]
        let content: [DSHValue]?
        let prefix: String
        if event["type"]?.string == "assistant/message" {
            content = data?["message"]?["content"]?.array
            prefix = ""
        } else if event["type"]?.string == "user/message" {
            guard data?["source"]?["kind"]?.string != "runtime-context" else { return nil }
            content = data?["content"]?.array
            prefix = "\n\n我　"
        } else {
            return nil
        }
        let text = content?.compactMap { $0["text"]?.string }.joined() ?? ""
        return text.isEmpty ? nil : prefix + text + "\n"
    }
}

private enum VerificationError: Error, LocalizedError {
    case invalidProviderURL
    case draftImagesUnavailable
    case draftImagesTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidProviderURL: return "请输入有效的 HTTPS 服务地址或本机测试地址。"
        case .draftImagesUnavailable: return "当前会话无法添加图片。请返回会话并重新选择。"
        case .draftImagesTooLarge: return "消息附图超过数量或大小限制。"
        }
    }
}

struct QuestionForm: View {
    struct Item: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String?
        let choices: [String]
        let multiple: Bool

        init?(_ value: DSHValue) {
            guard let id = value["id"]?.string, let title = value["question"]?.string else { return nil }
            self.id = id
            self.title = title
            detail = value["detail"]?.string
            choices = value["options"]?.array?.compactMap { $0["label"]?.string } ?? []
            multiple = value["multiSelect"] == .bool(true)
        }
    }

    struct Request {
        let id: String
        let cancellationID: String?
        let items: [Item]
    }

    let request: Request
    let submit: (String, DSHValue) -> Void
    @State private var answers: [String: Set<String>] = [:]
    @State private var freeText: [String: String] = [:]

    var body: some View {
        Section("智能体询问") {
            ForEach(request.items) { item in
                Text(item.title).font(.headline)
                if let detail = item.detail { Text(detail).textSelection(.enabled) }
                ForEach(item.choices, id: \.self) { choice in
                    Button {
                        if item.multiple {
                            if answers[item.id, default: []].contains(choice) {
                                answers[item.id]?.remove(choice)
                            } else {
                                answers[item.id, default: []].insert(choice)
                            }
                        } else {
                            answers[item.id] = [choice]
                        }
                    } label: {
                        Label(choice, systemImage: answers[item.id, default: []].contains(choice)
                              ? "checkmark.circle.fill" : "circle")
                    }
                }
                if item.choices.isEmpty {
                    TextField("回答", text: Binding(
                        get: { freeText[item.id, default: ""] }, set: { freeText[item.id] = $0 }
                    ))
                }
            }
            Button("提交") {
                let result = request.items.map { item in
                    var value: [String: DSHValue] = [
                        "id": .string(item.id),
                        "selected": .array(item.choices.filter { answers[item.id, default: []].contains($0) }.map(DSHValue.string))
                    ]
                    if let custom = freeText[item.id], !custom.isEmpty { value["custom"] = .string(custom) }
                    return DSHValue.object(value)
                }
                submit(request.id, .object(["answers": .array(result)]))
            }
            .disabled(request.items.contains { answers[$0.id, default: []].isEmpty &&
                freeText[$0.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            Button("取消", role: .cancel) { submit(request.id, .object(["cancelled": .bool(true)])) }
        }
        .buttonStyle(.borderless)
    }
}
