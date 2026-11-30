import AppKit
import QuartzCore

// MARK: - Visit Companion

/// 串门的 App 这一侧，两头都管。小猫自己决定去谁家，主人家不用点同意（「敲门 / 来吧」是两台电脑自动完成的）：
/// - 出门：敲同事的门 → 对方回来吧 → 自家猫走出屏幕边 → 告诉对方「出门了」→ 等对方说「它走了」→ 自家猫从那条边走回来
/// - 来客：有人敲门 → 回来吧（只有在开会、或者屏幕上已经挤了好几只客人时才婉拒）→ 对方出门了 →
///   屏幕边跳进来一只照着名片画的猫，头上顶着名字，先跑去跟自家猫打招呼，溜达一会儿，从屏幕边跳出去 → 告诉对方「它走了」。
///   几位同事的猫可以同时来；自家猫出门在外时也照样接待
///
/// 任何一步断了、超时了，都当作结束：自家猫回家、客人猫走掉
final class VisitCompanion {
    let network = VisitNetwork()
    /// 提示气泡
    var onNotice: ((String) -> Void)?
    /// 同事列表、网络状态变了（刷新菜单、设置）
    var onPeersChanged: (() -> Void)?
    /// 现在不方便接待客人的原因（开会：可能在共享屏幕；小猫藏起来了：客人猫根本画不出来）；nil = 方便
    var busyReason: (() -> VisitBusyReason?)?

    /// 出门：敲门中、往屏幕边走、在同事那边
    /// （以下几项只给 VisitCompanion 和 VisitCompanionFrame 两个文件用）
    enum TripState {
        case knocking
        case going
        case away
    }

    struct Trip {
        var state: TripState
        let link: VisitLink
        let hostName: String
        var since: CFTimeInterval
        /// 送信：带着的那句话
        var letter: String?
        /// 对方看到信了
        var letterRead = false
    }

    var trip: Trip?
    /// 自家猫往哪条屏幕边走出去（给漫游世界的 visitExit）；nil = 不串门 / 回来了
    private(set) var exitEdge: RoamEdge?
    var isOut: Bool { trip != nil }
    /// 自家猫正叼着信往外走（画信封）
    var isCarryingLetter: Bool { trip?.letter != nil && trip?.state != .away }

    /// 来客：已经回了来吧、还没进门（等对方的猫走出它那边的屏幕）
    struct PendingGuest {
        let link: VisitLink
        let profile: CatProfile
        let since: CFTimeInterval
        let letter: String?
    }

    var pendingGuests: [ObjectIdentifier: PendingGuest] = [:]

    /// 正在家里的一只客人猫（每只一个窗口）
    struct Visitor {
        /// 演示（不走网络）时是 nil
        let link: VisitLink?
        let profile: CatProfile
        let edge: RoamEdge
        let arrived: CFTimeInterval
        let window: RoamWindow
        var roam: RoamDirector
        var greetSpot: RoamSignTarget?
        var leaving = false
        /// 水平速度（屏幕点/秒）：自家猫看它跑得快就去追
        var speed: CGFloat = 0
        /// 送信来的：那句话；送完（看到了 / 没人看收进信箱）delivered
        var letter: String?
        var heldSince: CFTimeInterval?
        var delivered = false

        /// 正在送信（还没送完）：不打招呼、不陪玩，直接去举牌
        var isCourier: Bool { letter != nil && !delivered }
    }

    var visitors: [Visitor] = []
    /// 收到的信
    var mailbox = VisitMailbox()
    /// 屏幕上有送信的猫（要算它去哪儿举牌）
    var hasCourier: Bool { visitors.contains { $0.isCourier && !$0.leaving } }
    /// 客人来了，自家猫什么时候去陪它玩、什么时候回座位
    var playdate = PlaydateClock()
    /// 连进来的连接：自己存着，断了才放手（只靠回调里的弱引用，函数一返回连接就被释放，消息全收不到）
    var incoming: [ObjectIdentifier: VisitLink] = [:]
    /// 连进来还没敲门的连接是什么时候连上的：太久不敲门就关掉
    var awaitingKnock: [ObjectIdentifier: CFTimeInterval] = [:]
    /// 超时检查用自己的定时器：小猫藏起来时每帧的循环停了，超时照样要算
    private var ticker: Timer?
    var hasVisitors: Bool { !visitors.isEmpty }

    /// 敲门多久没人应就算了
    static let knockTimeout: CFTimeInterval = 8
    /// 往屏幕边走多久还没走出去（被什么事拦住了）就算了
    static let goingTimeout: CFTimeInterval = 40
    /// 在同事那边最多待多久（对方一直没说「走了」，比如对方睡眠了）。
    /// 比主人家的 maxStay 多留 90 秒：客人到点时可能正在高处睡觉，醒来、爬下来、跑到屏幕边还要一阵
    static let awayTimeout: CFTimeInterval = maxStay + 90
    /// 客人最多待多久：到点了就请它回去（留够和自家猫玩两三轮的时间）
    static let maxStay: CFTimeInterval = 120
    /// 回了来吧之后，等对方的猫走出它那边的屏幕最多等多久
    static let enterTimeout: CFTimeInterval = 60
    /// 屏幕上最多同时几只客人猫（不是限制串门，是免得十几只挤在一块屏幕上）
    static let maxGuests = 4
    /// 举起信几秒之后你一打字才算看到了（你多半正打到一半）
    static let letterGrace: CFTimeInterval = 3
    /// 信最多举多久：没人看就收进信箱
    static let letterMaxHold: CFTimeInterval = 90
    /// 连进来多久还不敲门就关掉（扫描工具、断了没说一声的连接）
    static let knockWait: CFTimeInterval = 10
    /// 最多同时开着几条连进来的连接
    static let maxIncoming = 16

    init() {
        network.onPeersChanged = { [weak self] _ in self?.onPeersChanged?() }
        network.onStatusChanged = { [weak self] _ in self?.onPeersChanged?() }
        network.onIncoming = { [weak self] link in self?.accept(link) }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick(now: CACurrentMediaTime()) }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    deinit {
        ticker?.invalidate()
    }

    var peers: [VisitNetwork.Peer] { network.peers }

    /// 设置里开关「串门」、改了名字
    func setEnabled(_ enabled: Bool, name: String) {
        if enabled {
            network.start(name: name)
        } else {
            recall()
            dismissGuests()
            incoming.values.forEach { $0.close() }
            incoming.removeAll()
            network.stop()
        }
    }

    // MARK: Going Out

    /// 去这位同事家串门（菜单里点的，或者溜达时自己想去）；带着 letter 就是去送信（对方得是第 2 版以上）
    /// - Returns: 出发了没有（已经在外面串门、对方收不了信、信是空的就不去）
    @discardableResult
    func visit(_ peer: VisitNetwork.Peer, letter: String? = nil) -> Bool {
        let text = letter.map(VisitLetter.clean)
        guard trip == nil, text == nil || peer.acceptsLetters, text?.isEmpty != true else { return false }
        let link = network.connect(to: peer)
        trip = Trip(state: .knocking, link: link, hostName: peer.name, since: CACurrentMediaTime(), letter: text)
        link.onMessage = { [weak self] message in self?.handleAsGuest(message) }
        link.onClose = { [weak self] in self?.tripEnded(notice: nil) }
        link.send(.knock(profile: .mine, version: VisitService.protocolVersion, letter: text))
        return true
    }

    /// 自己挑一位同事去串门（溜达时自己想去）
    func visitSomeone() {
        guard let peer = peers.randomElement() else { return }
        visit(peer)
    }

    /// 叫自家猫回来（开会、agent 等你、要踢文件、开番茄钟、关了串门）：告诉对方，让它那边的猫马上走
    func recall() {
        guard let current = trip else { return }
        trip = nil
        exitEdge = nil
        current.link.onClose = nil
        if current.state == .knocking {
            current.link.close()
        } else {
            current.link.send(.recall, thenClose: true)
        }
    }

    /// 自家猫走出屏幕边了：告诉对方，对方屏幕上跳进来一只
    func catWentAway() {
        guard var current = trip, current.state == .going else { return }
        current.state = .away
        current.since = CACurrentMediaTime()
        trip = current
        current.link.send(.enter)
    }

    private func handleAsGuest(_ message: VisitMessage) {
        guard var current = trip else { return }
        switch message {
        case .welcome where current.state == .knocking:
            current.state = .going
            current.since = CACurrentMediaTime()
            trip = current
            exitEdge = Bool.random() ? .left : .right
            onNotice?(current.letter == nil ? "🏠 去「\(current.hostName)」家串门啦" : "✉️ 叼着信去「\(current.hostName)」家啦")
        case .busy(let reason):
            tripEnded(notice: VisitBusyReason.notice(reason, host: current.hostName))
        case .read:
            current.letterRead = true
            trip = current
            onNotice?("✉️ 「\(current.hostName)」看到你的信啦")
        case .bye:
            let notice: String
            if current.letter == nil {
                notice = "🏠 从「\(current.hostName)」家串门回来啦"
            } else if current.letterRead {
                notice = "🏠 送完信回来啦"
            } else {
                notice = "✉️ 「\(current.hostName)」好像不在电脑前，信放进他的信箱了"
            }
            tripEnded(notice: notice)
        default:
            break
        }
    }

    /// 这趟串门结束了（对方说走了、断了、超时了）：自家猫从屏幕边走回来
    func tripEnded(notice: String?) {
        guard let current = trip else { return }
        trip = nil
        exitEdge = nil
        current.link.onClose = nil
        current.link.close()
        if let notice { onNotice?(notice) }
    }

    // MARK: Guests

    /// 有同事连进来：存住这条连接，等它敲门（连进来的太多了就不接）
    private func accept(_ link: VisitLink) {
        guard incoming.count < Self.maxIncoming else {
            link.connection.cancel()
            return
        }
        let key = ObjectIdentifier(link)
        incoming[key] = link
        awaitingKnock[key] = CACurrentMediaTime()
        link.onMessage = { [weak self, weak link] message in
            guard let self, let link else { return }
            self.handleAsHost(message, from: link)
        }
        link.onClose = { [weak self, weak link] in
            guard let self else { return }
            self.incoming[key] = nil
            self.awaitingKnock[key] = nil
            self.pendingGuests[key] = nil
            if let link { self.markLeaving(link) }
        }
        link.start()
    }

    private func handleAsHost(_ message: VisitMessage, from link: VisitLink) {
        let key = ObjectIdentifier(link)
        switch message {
        case .knock(let profile, _, let letter):
            awaitingKnock[key] = nil
            // 不用谁点同意：只有关了串门、小猫藏起来了、在开会（可能在共享屏幕）、屏幕上已经挤满客人时才婉拒
            let crowded = visitors.count + pendingGuests.count >= Self.maxGuests
            let reason: VisitBusyReason? = !CatSettings.shared.visits ? .off
                : (busyReason?() ?? (crowded ? .full : nil))
            if let reason {
                link.send(.busy(reason: reason.rawValue), thenClose: true)
                return
            }
            let text = letter.map(VisitLetter.clean).flatMap { $0.isEmpty ? nil : $0 }
            pendingGuests[key] = PendingGuest(link: link, profile: profile, since: CACurrentMediaTime(), letter: text)
            link.send(.welcome)
        case .enter:
            guard let pending = pendingGuests.removeValue(forKey: key) else { return }
            admit(pending.profile, link: link, letter: pending.letter)
        case .recall:
            pendingGuests[key] = nil
            markLeaving(link)
        default:
            break
        }
    }

    /// 客人猫进门：从左边或右边屏幕外跳进来
    private func admit(_ profile: CatProfile, link: VisitLink?, letter: String? = nil) {
        var roam = RoamDirector()
        roam.goOutNow()
        visitors.append(Visitor(link: link, profile: profile, edge: Bool.random() ? .left : .right,
                                arrived: CACurrentMediaTime(), window: RoamWindow(), roam: roam, letter: letter))
        if letter != nil { onNotice?("✉️ 「\(profile.displayName)」的猫叼着信来啦") }
    }

    /// 这位客人家里有事、或者断了：请它回去
    private func markLeaving(_ link: VisitLink) {
        for index in visitors.indices where visitors[index].link === link {
            visitors[index].leaving = true
        }
    }

    /// 小猫藏起来了：每帧的循环停了，客人猫画不出来也走不动。自家猫叫回来，客人当场送走（告诉对方它走了）
    func sendEveryoneHome() {
        recall()
        pendingGuests.values.forEach { $0.link.close() }
        pendingGuests.removeAll()
        for gone in visitors {
            // 还举着信没送完：收进信箱（对方那边会说「信放进他的信箱了」），别把信丢了
            if gone.isCourier, let letter = gone.letter {
                mailbox.receive(from: gone.profile.displayName, text: letter, at: Date(), read: false)
            }
            gone.link?.onClose = nil
            gone.link?.send(.bye, thenClose: true)
            gone.window.orderOut(nil)
        }
        visitors.removeAll()
    }

    /// 关了串门：客人都请回去
    private func dismissGuests() {
        pendingGuests.values.forEach { $0.link.close() }
        pendingGuests.removeAll()
        for index in visitors.indices { visitors[index].leaving = true }
    }

    /// 演示（`--letter-demo`）：不走网络，假装「阿橘」叼着信来了
    func demoLetter() {
        demoVisitor(letter: "中午一起吃饭吗？楼下新开了家面馆")
    }

    /// 演示（`--visit-demo`、设置里的「客人预览」）：不走网络，假装来了一只叫「阿橘」的大橘
    func demoVisitor(letter: String? = nil) {
        guard visitors.count < Self.maxGuests else { return }
        let pet = PetLibrary.shared.pet(id: "orange-tabby")
        let profile = CatProfile(name: "阿橘", breed: pet?.name ?? "大橘",
                                 coat: (pet?.style.baseCoat ?? .orangeWhite).rawValue,
                                 eye: EyeColorTheme.warmAmber.rawValue, petID: pet?.id,
                                 accessory: CatAccessory.scarf.rawValue)
        admit(profile, link: nil, letter: letter)
    }
}
