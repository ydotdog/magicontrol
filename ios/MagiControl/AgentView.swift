import SwiftUI
import UserNotifications
import Combine

// MARK: - Model

struct AgentModel: Identifiable, Equatable {
    let id: String
    let name: String
    let note: String

    static let all: [AgentModel] = [
        AgentModel(id: "claude-fable-5-2", name: "Fable 5.2", note: "最强，适合复杂任务"),
        AgentModel(id: "claude-opus-5-5", name: "Opus 5.5", note: "稳，步骤多也不容易跑偏"),
        AgentModel(id: "claude-sonnet-5-5", name: "Sonnet 5.5", note: "均衡"),
        AgentModel(id: "claude-haiku-5-5", name: "Haiku 5.5", note: "最快，适合简单任务"),
    ]
    static let fallback = all[2]
}

struct AgentMessage: Identifiable, Equatable {
    enum Role: String, Codable { case user, agent, step, notice }
    let id = UUID()
    var role: Role
    var text: String
}

/// A past conversation, kept on this phone.
struct AgentRecord: Identifiable, Codable, Equatable {
    struct Line: Codable, Equatable {
        var role: AgentMessage.Role
        var text: String
    }
    var id: String
    var title: String
    var device: String
    var model: String
    var date: Date
    var lines: [Line]

    /// The last thing the agent said: the result, most of the time.
    var summary: String { lines.last { $0.role == .agent || $0.role == .notice }?.text ?? "" }
}

enum AgentHistory {
    private static let queue = DispatchQueue(label: "agent-history", qos: .utility)
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("agent-history.json")
    }

    static func load() -> [AgentRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([AgentRecord].self, from: data)) ?? []
    }

    static func save(_ records: [AgentRecord]) {
        queue.async {
            guard let data = try? JSONEncoder().encode(records) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// The agent stopped and is waiting for a person.
struct AgentRequest: Identifiable, Equatable {
    enum Kind {
        /// Allow or refuse the next action (paying, deleting, sending…).
        case confirm
        /// Only a person can do this step (password, captcha, Face ID…).
        case takeover
    }
    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String
    var target: RemoteTarget?
}

/// One conversation with the agent. The screen only talks to this; whatever runs the agent
/// drives `messages`, `running` and `request`.
struct AgentOutcome: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var detail: String
}

@MainActor
final class AgentSession: ObservableObject {
    @Published var messages: [AgentMessage] = []
    @Published var running = false
    /// Sent while the task was still working: the agent takes them one by one when it is done.
    @Published private(set) var queued: [String] = []
    /// How this conversation is filed in the history.
    private(set) var recordId = UUID().uuidString
    private(set) var device = ""
    private(set) var modelName = ""

    init(record r: AgentRecord) {
        recordId = r.id
        device = r.device
        modelName = r.model
        messages = r.lines.map { AgentMessage(role: $0.role, text: $0.text) }
        listen()
    }

    /// Would a message for this device and model carry on the running task (rather than start another)?
    func continues(_ target: RemoteTarget, _ model: AgentModel, _ conn: HostConnection?) -> Bool {
        taskId != nil && self.target?.id == target.id && modelId == model.id && self.conn === conn
    }
    @Published var runningOn: String?
    @Published var request: AgentRequest?
    /// The person took a step over and the agent is waiting to get the device back.
    @Published var handedOver = false
    /// What the agent is doing this very moment ("查看屏幕", "正在想下一步"…).
    @Published var activity: String?
    /// The task just ended: shown once as a popup.
    @Published var outcome: AgentOutcome?
    private var lastSaid = ""

    // The task as the host knows it. One conversation = one task on one device with one model.
    private var taskId: String?
    private var target: RemoteTarget?
    private var modelId: String?
    private weak var conn: HostConnection?
    private var lastEvent = 0
    private var requestId: String?
    private var observers: [NSObjectProtocol] = []

    init() { listen() }

    private func listen() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .agentEvent, object: nil, queue: .main) { [weak self] n in
            let from = n.object as AnyObject?
            let event = n.userInfo as? [String: Any] ?? [:]
            MainActor.assumeIsolated { self?.handle(event, from: from) }
        })
        observers.append(nc.addObserver(forName: .hostConnected, object: nil, queue: .main) { [weak self] n in
            let from = n.object as AnyObject?
            MainActor.assumeIsolated { self?.resync(from) }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func send(_ text: String, model: AgentModel, target: RemoteTarget, via conn: HostConnection?) {
        if running, continues(target, model, conn) {
            if conn?.agent(["op": "start", "id": taskId ?? "", "target": target.info.id, "model": model.id, "text": text]) == true {
                queued.append(text)
            }
            return
        }
        device = target.info.name
        modelName = model.name
        // An old conversation opened from history: the host no longer has its train of thought.
        if taskId == nil, !messages.isEmpty {
            messages.append(AgentMessage(role: .step, text: "从这里开始是新任务，Agent 不记得上面的内容"))
        }
        messages.append(AgentMessage(role: .user, text: text))
        // Another device or model is another task: the host keeps one train of thought per task.
        if taskId == nil || self.target?.id != target.id || modelId != model.id || self.conn !== conn {
            if taskId != nil, !messages.dropLast().isEmpty {
                messages.insert(AgentMessage(role: .step, text: "换了设备或模型，从这里重新开始"), at: messages.count - 1)
            }
            taskId = UUID().uuidString
            lastEvent = 0
            self.target = target
            self.modelId = model.id
            self.conn = conn
        }
        let sent = conn?.agent(["op": "start", "id": taskId ?? "", "target": target.info.id, "model": model.id, "text": text, "after": lastEvent]) ?? false
        guard sent else {
            messages.append(AgentMessage(role: .notice, text: "连不上「\(target.hostName)」，这条任务没有发出去。"))
            return
        }
        running = true
        runningOn = target.info.name
        activity = nil
        lastSaid = ""
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// The app is not in front: say it with a notification as well, for as long as iOS keeps the app alive.
    private func notify(_ title: String, _ body: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func stop() {
        guard running else { return }
        conn?.agent(["op": "stop", "id": taskId ?? ""])
        finish()
        messages.append(AgentMessage(role: .step, text: "已停止"))
    }

    /// The person answered a `confirm` request.
    func answer(allow: Bool) {
        guard request != nil, let req = requestId else { return }
        request = nil
        requestId = nil
        conn?.agent(["op": "answer", "id": taskId ?? "", "req": req, "reply": allow ? "allow" : "deny"])
        messages.append(AgentMessage(role: .step, text: allow ? "你允许了这一步" : "你拒绝了这一步，任务已停下"))
        if !allow { finish() }
    }

    /// The person is going to do the step by hand; the agent stays paused until `handBack`.
    func takenOver() {
        guard request != nil else { return }
        request = nil
        handedOver = true
        messages.append(AgentMessage(role: .step, text: "你接手了操作"))
    }

    /// The step is done by hand; the agent carries on from what is on screen now.
    func handBack() {
        guard handedOver, let req = requestId else { return }
        handedOver = false
        requestId = nil
        conn?.agent(["op": "answer", "id": taskId ?? "", "req": req, "reply": "done"])
        messages.append(AgentMessage(role: .step, text: "已交还给 Agent"))
    }

    private func finish() {
        running = false
        runningOn = nil
        request = nil
        requestId = nil
        handedOver = false
        activity = nil
        queued = []
    }

    // MARK: from the host

    private func handle(_ e: [String: Any], from: AnyObject?) {
        guard let id = e["id"] as? String, id == taskId, from === conn, let ev = e["ev"] as? String else { return }
        if let n = e["n"] as? Int {
            guard n > lastEvent else { return }
            lastEvent = n
        }
        let text = e["text"] as? String ?? ""
        switch ev {
        case "step":
            if running { messages.append(AgentMessage(role: .step, text: text)) }
        case "now":
            if running { activity = text }
        case "user":
            // The agent picked up a queued follow-up.
            if let i = queued.firstIndex(of: text) { queued.remove(at: i) }
            messages.append(AgentMessage(role: .user, text: text))
        case "say":
            lastSaid = text
            messages.append(AgentMessage(role: .agent, text: text))
        case "ask":
            guard running, let req = e["req"] as? String else { return }
            requestId = req
            handedOver = false
            request = AgentRequest(kind: e["kind"] as? String == "takeover" ? .takeover : .confirm,
                                   title: e["title"] as? String ?? "需要你确认",
                                   detail: e["detail"] as? String ?? "", target: target)
            notify(request?.title ?? "Agent 需要你", request?.detail ?? "")
        case "answered":
            // Answered elsewhere (another phone), or the task moved on.
            if let req = e["req"] as? String, req == requestId {
                request = nil
                requestId = nil
                handedOver = false
            }
        case "done":
            guard running else { return }
            let device = runningOn ?? "设备"
            let dropped = queued.count
            finish()
            if dropped > 0 {
                messages.append(AgentMessage(role: .notice, text: "排队的 \(dropped) 条没有执行。"))
            }
            switch e["status"] as? String {
            case "failed":
                let why = text.isEmpty ? "任务出错了。" : text
                messages.append(AgentMessage(role: .notice, text: why))
                outcome = AgentOutcome(title: "任务没有完成", detail: why)
            case "finished":
                outcome = AgentOutcome(title: "「\(device)」上的任务结束了", detail: lastSaid.isEmpty ? "Agent 已经停下。" : lastSaid)
            default:
                break
            }
            if let o = outcome { notify(o.title, o.detail) }
        case "gone":
            taskId = nil
            lastEvent = 0
            guard running else { return }
            finish()
            messages.append(AgentMessage(role: .notice, text: "Mac 上的任务记录已失效，请重新发送消息开始新任务。"))
        default:
            break
        }
    }

    /// The connection came back: ask for whatever happened while it was down.
    private func resync(_ from: AnyObject?) {
        guard running, from === conn, let taskId else { return }
        conn?.agent(["op": "sync", "id": taskId, "after": lastEvent])
    }
}

/// Every conversation: the one on screen, the ones still working in the background, and the history.
@MainActor
final class AgentCenter: ObservableObject {
    @Published private(set) var current = AgentSession()
    /// Past conversations, newest first. Kept until the person deletes them.
    @Published private(set) var history: [AgentRecord] = AgentHistory.load()
    /// Conversations that are alive: on screen, running, or with a result not yet seen.
    private var live: [AgentSession] = []
    private var watchers: [ObjectIdentifier: AnyCancellable] = [:]

    init() { adopt(current) }

    private func adopt(_ s: AgentSession) {
        guard !live.contains(where: { $0 === s }) else { return }
        live.append(s)
        watchers[ObjectIdentifier(s)] = s.objectWillChange.sink { [weak self, weak s] _ in
            // The change lands after this call returns.
            DispatchQueue.main.async {
                guard let self, let s else { return }
                self.file(s)
                self.objectWillChange.send()
            }
        }
    }

    private func prune() {
        live.removeAll { s in
            let drop = s !== current && !s.running && s.outcome == nil
            if drop { watchers[ObjectIdentifier(s)] = nil }
            return drop
        }
    }

    /// The one that needs a person right now, if any.
    var asking: AgentSession? { live.first { $0.request != nil } }
    /// The one that just ended and has not been looked at.
    var ended: AgentSession? { live.first { $0.outcome != nil } }
    var runningCount: Int { live.filter(\.running).count }
    func running(_ r: AgentRecord) -> Bool { live.contains { $0.recordId == r.id && $0.running } }

    /// A blank conversation; whatever is running carries on in the background.
    func newTask() {
        current = AgentSession()
        adopt(current)
        prune()
    }

    func show(_ s: AgentSession) {
        current = s
        adopt(s)
        prune()
    }

    func open(_ r: AgentRecord) {
        show(live.first { $0.recordId == r.id } ?? AgentSession(record: r))
    }

    func forget(_ r: AgentRecord) {
        guard !running(r) else { return }
        history.removeAll { $0.id == r.id }
        AgentHistory.save(history)
        if r.id == current.recordId { newTask() }
    }

    /// The person closed the remote screen: whoever handed a step over gets the device back.
    func handBack() { live.forEach { $0.handBack() } }

    /// Send from the composer. A different device or model while this one is busy starts another conversation.
    func send(_ text: String, model: AgentModel, target: RemoteTarget, via conn: HostConnection?) {
        if current.running, !current.continues(target, model, conn) { newTask() }
        current.send(text, model: model, target: target, via: conn)
    }

    private func file(_ s: AgentSession) {
        guard let first = s.messages.first(where: { $0.role == .user }) else { return }
        let lines = s.messages.map { AgentRecord.Line(role: $0.role, text: $0.text) }
        if let i = history.firstIndex(where: { $0.id == s.recordId }) {
            guard history[i].lines != lines else { return }
            history[i].lines = lines
            history[i].date = Date()
            if !s.device.isEmpty { history[i].device = s.device; history[i].model = s.modelName }
            if i != 0 { history.insert(history.remove(at: i), at: 0) }
        } else {
            history.insert(AgentRecord(id: s.recordId, title: first.text, device: s.device, model: s.modelName,
                                       date: Date(), lines: lines), at: 0)
        }
        AgentHistory.save(history)
    }
}

extension AppStore {
    /// Is this the phone you're holding? Matched by LAN address (exact), else by model when
    /// only one phone of this model is listed.
    func isSelf(_ t: RemoteTarget) -> Bool {
        guard !t.info.isMac else { return false }
        guard let pt = t.info.productType, pt == DeviceIdentity.productType else { return false }
        if let ip = t.info.lanIP, ip == DeviceIdentity.wifiAddress { return true }
        return allTargets.filter { $0.info.productType == pt }.count == 1
    }
}

// MARK: - Screen

struct AgentView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var center: AgentCenter
    @ObservedObject var session: AgentSession
    /// Open the remote screen so the person can do a step by hand.
    var takeOver: (RemoteTarget) -> Void

    @AppStorage("agentModel") private var modelId = AgentModel.fallback.id
    @AppStorage("agentTarget") private var targetId = ""
    @State private var draft = ""
    @State private var showHistory = false
    @FocusState private var focused: Bool

    private var model: AgentModel { AgentModel.all.first { $0.id == modelId } ?? .fallback }

    private var candidates: [RemoteTarget] {
        #if DEBUG
        if AgentDemo.on { return AgentDemo.targets }
        #endif
        return store.allTargets.filter { !store.isSelf($0) }
    }

    private func usable(_ t: RemoteTarget) -> Bool {
        #if DEBUG
        if AgentDemo.on { return t.info.status == "idle" }
        #endif
        return store.connection(for: t)?.state == .connected && t.info.status == "idle"
    }

    /// The chosen device, or the first one that can take a task.
    private var target: RemoteTarget? {
        candidates.first { $0.id == targetId } ?? candidates.first(where: usable) ?? candidates.first
    }

    private var canSend: Bool {
        guard let target else { return false }
        return usable(target) && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if session.messages.isEmpty {
                Spacer()
                greeting
                Spacer()
            } else {
                conversation
            }
            composer
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = false }
        #if DEBUG
        .onAppear { AgentDemo.fill(session) }
        #endif
    }

    // MARK: top

    private var topBar: some View {
        ZStack {
            Text("Agent").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            HStack {
                if !center.history.isEmpty {
                    Button { focused = false; showHistory = true } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .glass(in: Circle(), interactive: true)
                            .overlay(alignment: .topTrailing) {
                                if center.runningCount > 0 {
                                    Text("\(center.runningCount)").font(.system(size: 11, weight: .bold))
                                        .frame(minWidth: 18, minHeight: 18)
                                        .background(Color.purple, in: Capsule())
                                }
                            }
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel("历史记录")
                }
                Spacer()
                if !session.messages.isEmpty {
                    Button { center.newTask() } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .glass(in: Circle(), interactive: true)
                    }
                    .foregroundStyle(.white)
                    .accessibilityLabel("新任务")
                }
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .sheet(isPresented: $showHistory) { AgentHistoryView(center: center) }
    }

    private var greeting: some View {
        VStack(spacing: 8) {
            Text("要让哪台设备做点什么？")
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
            Text(candidates.isEmpty ? "先配对一台 Mac，设备会出现在下面的选择里。" : "在下面选好设备，说一句话就行。")
                .font(.system(size: 15)).foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32)
    }

    // MARK: conversation

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(session.messages) { m in MessageRow(message: m).id(m.id) }
                    if session.handedOver {
                        Button { session.handBack() } label: {
                            Label("我操作完了，交还给 Agent", systemImage: "arrow.uturn.backward")
                                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 16).frame(height: 44)
                                .glass(in: Capsule(), interactive: true)
                        }
                        .id("running")
                    } else if session.running {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small).tint(.white)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.request != nil ? "在等你确认…" : (session.activity ?? "正在执行") + "…")
                                    .font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                                    .lineLimit(1)
                                    .contentTransition(.opacity)
                                if let d = session.runningOn {
                                    Text("Agent 正在操作 \(d)")
                                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                                }
                            }
                            .animation(.easeOut(duration: 0.2), value: session.activity)
                        }
                        .id("running")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: session.messages.count) { _, _ in
                withAnimation { proxy.scrollTo(session.messages.last?.id, anchor: .bottom) }
            }
        }
    }

    // MARK: composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(session.queued.enumerated()), id: \.offset) { _, q in
                HStack(spacing: 6) {
                    Image(systemName: "clock").font(.system(size: 12))
                    Text("排队中：\(q)").lineLimit(1)
                }
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 6)
            }
            TextField(session.running ? "再布置一个任务，会排在后面" : "交给 Agent 一个任务", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .font(.system(size: 17))
                .foregroundStyle(.white)
                .tint(.white)
                .focused($focused)
                .padding(.horizontal, 6)
            HStack(spacing: 14) {
                deviceMenu
                modelMenu
                Spacer(minLength: 0)
                sendButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var deviceMenu: some View {
        Menu {
            Section("目标设备") {
                ForEach(candidates) { t in
                    Button { targetId = t.id } label: {
                        Label(usable(t) ? t.info.name : "\(t.info.name)（不可用）",
                              systemImage: t.id == target?.id ? "checkmark" : icon(t))
                    }
                    .disabled(!usable(t))
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: target.map(icon) ?? "questionmark.circle").font(.system(size: 14, weight: .medium))
                Text(target?.info.name ?? "没有设备").lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).opacity(0.5)
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white.opacity(target.map(usable) == true ? 0.9 : 0.45))
            .frame(height: 36)
            .padding(.leading, 6)
            .contentShape(Rectangle())
        }
        .disabled(candidates.isEmpty)
    }

    private var modelMenu: some View {
        Menu {
            Section("模型") {
                ForEach(AgentModel.all) { m in
                    Toggle(isOn: Binding(get: { m.id == model.id }, set: { if $0 { modelId = m.id } })) {
                        Text(m.name)
                        Text(m.note)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.name).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).opacity(0.5)
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white.opacity(0.6))
            .frame(height: 36)
            .contentShape(Rectangle())
        }
    }

    private var sendButton: some View {
        Button {
            if stops { session.stop() } else { submit() }
        } label: {
            Image(systemName: stops ? "stop.fill" : "arrow.up")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(stops || canSend ? .black : .white.opacity(0.35))
                .frame(width: 36, height: 36)
                .background(stops || canSend ? Color.white : Color.white.opacity(0.12), in: Circle())
        }
        .disabled(!stops && !canSend)
        .accessibilityLabel(stops ? "停止" : "发送")
    }

    /// Running with nothing typed: the button stops the task. With text, it queues the next one.
    private var stops: Bool { session.running && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard canSend, let target else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        center.send(text, model: model, target: target, via: store.connection(for: target))
    }

    private func icon(_ t: RemoteTarget) -> String {
        t.info.isMac ? "laptopcomputer" : "iphone"
    }
}

private struct MessageRow: View {
    let message: AgentMessage
    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(message.text)
                    .font(.system(size: 16)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        case .agent:
            Text(message.text)
                .font(.system(size: 16)).foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .step:
            Label(message.text, systemImage: "checkmark.circle")
                .font(.system(size: 14)).foregroundStyle(.white.opacity(0.55))
        case .notice:
            Label(message.text, systemImage: "exclamationmark.triangle")
                .font(.system(size: 14)).foregroundStyle(.orange)
        }
    }
}

// MARK: - Sample state for checking the layout (launch with -agentDemo)

#if DEBUG
enum AgentDemo {
    static let on = ProcessInfo.processInfo.arguments.contains("-agentDemo")
    static let showRequest = ProcessInfo.processInfo.arguments.contains("-agentDemoRequest")

    static let targets: [RemoteTarget] = {
        func t(_ id: String, _ kind: String, _ name: String, _ status: String) -> RemoteTarget {
            RemoteTarget(info: TargetInfo(id: id, kind: kind, name: name, model: "", status: status, detail: "",
                                          width: 0, height: 0, connection: ""),
                         hostId: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, hostName: "Mac")
        }
        return [t("mac", "mac", "MacBook Air", "idle"), t("p1", "iphone", "iPhone 17", "idle"), t("p2", "android", "Pixel 9", "offline")]
    }()

    @MainActor static func fill(_ s: AgentSession) {
        guard showRequest, s.messages.isEmpty else { return }
        s.messages = [
            AgentMessage(role: .user, text: "把桌面上的发票 PDF 发给财务"),
            AgentMessage(role: .step, text: "打开访达，找到「发票-11月.pdf」"),
            AgentMessage(role: .step, text: "打开邮件，新建一封写给财务的邮件"),
            AgentMessage(role: .agent, text: "邮件已经写好，附件是「发票-11月.pdf」。"),
        ]
        s.running = true
        s.runningOn = "MacBook Air"
        s.request = AgentRequest(kind: .confirm, title: "要发送这封邮件吗？",
                                 detail: "Agent 准备在 MacBook Air 上点「发送」，收件人是财务，附件 1 个。", target: targets[0])
    }
}
#endif

// MARK: - History

struct AgentHistoryView: View {
    @ObservedObject var center: AgentCenter
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(center.history) { r in
                    let running = center.running(r)
                    Button {
                        center.open(r)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(r.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                if running {
                                    Text("进行中").font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.3), in: Capsule())
                                }
                            }
                            if !r.summary.isEmpty {
                                Text(r.summary).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Text([r.device, r.model, r.date.formatted(.relative(presentation: .named))]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 12)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                    .foregroundStyle(.primary)
                    .listRowBackground(r.id == center.current.recordId ? Color.white.opacity(0.08) : nil)
                    .swipeActions {
                        if !running {
                            Button("删除", role: .destructive) { center.forget(r) }
                        }
                    }
                }
            }
            .navigationTitle("历史记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}
