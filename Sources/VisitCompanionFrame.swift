import AppKit
import QuartzCore

// MARK: - Per Frame

extension VisitCompanion {
    /// 每帧：超时检查
    func tick(now: CFTimeInterval) {
        if let current = trip {
            let waited = now - current.since
            switch current.state {
            case .knocking where waited > Self.knockTimeout:
                tripEnded(notice: "「\(current.hostName)」没开门，下次再去")
            case .going where waited > Self.goingTimeout:
                recall()
            // 被拴住了：拴到点再多等 90 秒（松开后还要跑出对方的屏幕）
            case .away where now > max(current.since + Self.awayTimeout, (current.leashedUntil ?? 0) + 90):
                recall(force: true)
            default:
                break
            }
        }
        for (key, pending) in pendingGuests where now - pending.since > Self.enterTimeout {
            pending.link.close()
            pendingGuests[key] = nil
        }
        // 连进来一直不敲门：关掉
        for (key, since) in awaitingKnock where now - since > Self.knockWait {
            awaitingKnock[key] = nil
            incoming[key]?.close()
        }
    }

    /// 每帧推着客人猫走、摆好它们的窗口。走出屏幕了就告诉对方「它走了」
    /// - Parameters:
    ///   - host: 自家座位那块屏幕的漫游世界（地面、窗口顶、窗框、光标……客人猫和自家猫踩同一套）
    ///   - home: 自家猫在哪（客人进门先跑去它旁边打招呼）、是不是正在陪客人玩（客人们也把它当玩伴）
    ///   - onGreet: 打招呼的那一刻（让自家猫冒个气泡）
    func stepVisitors(dt: CGFloat, host: RoamWorld, home: VisitHostCat, time: CGFloat,
                      onGreet: (CatProfile) -> Void) {
        // 你不在时收到的信：回来一打字就提醒；开会时（可能在共享屏幕）不冒，信的内容别给别人看到
        if home.keyIdle < 0.4, busyReason?() == nil, let notice = mailbox.takeUnreadNotice() { onNotice?(notice) }
        var left: [Visitor] = []
        for index in visitors.indices {
            let events = stepVisitor(index, dt: dt, host: host, home: home, time: time)
            if events.contains(.greeted) { onGreet(visitors[index].profile) }
            if events.contains(.arrivedHome) { left.append(visitors[index]) }
        }
        for gone in left {
            // 跳出屏幕了：告诉对方，它那边的猫可以回家了
            gone.link?.onClose = nil
            gone.link?.send(.bye, thenClose: true)
            gone.window.orderOut(nil)
        }
        visitors.removeAll { visitor in left.contains { $0.window === visitor.window } }
    }

    /// 现在要不要让自家猫去陪客人玩（每帧问一次）
    /// - Parameters:
    ///   - canPlay: 现在方便玩（没开会、agent 没在等你、没开番茄钟、没在踢文件、自家猫没出门）
    ///   - userBusy: 你正在打字：玩够最少的时间就回座位
    func updatePlaydate(now: CFTimeInterval, canPlay: Bool, userBusy: Bool) -> Bool {
        let hasGuest = visitors.contains { !$0.leaving && !$0.roam.isHome && !$0.isCourier && $0.leash == nil }
        return playdate.update(now: now, hasGuest: hasGuest, canPlay: canPlay, userBusy: userBusy)
    }

    /// 自家猫的玩伴：离它最近的那只客人猫（正要走的不算）
    func playmateForHost(near cat: CGPoint) -> RoamPlaymate? {
        let guests = visitors.filter { !$0.leaving && !$0.roam.isHome && !$0.isCourier && $0.leash == nil }
        guard let nearest = guests.min(by: { abs($0.roam.pos.x - cat.x) < abs($1.roam.pos.x - cat.x) }) else {
            return nil
        }
        let airborne = nearest.roam.pose == .air
        return RoamPlaymate(pos: nearest.roam.pos, surfaceID: airborne ? nil : nearest.roam.surfaceID,
                            speed: nearest.speed, homeAfter: true)
    }

    /// 推一只客人猫走一帧，交出这一帧的事件（打了招呼、跳出屏幕了）
    private func stepVisitor(_ index: Int, dt: CGFloat, host: RoamWorld, home: VisitHostCat,
                             time: CGFloat) -> [RoamEvent] {
        var current = visitors[index]
        let before = current.roam.pos
        let unit = host.scale
        let floor = host.floor
        let seatX = current.edge == .left ? floor.minX - 220 * unit : floor.maxX + 220 * unit
        if current.greetSpot == nil && !current.isCourier {
            // 好几只一起来：一只挨一只排开，不叠在一起
            let queue = visitors.prefix(index).filter { $0.edge == current.edge }.count
            current.greetSpot = VisitGreeting.spot(host: host, hostCat: home.cat, from: current.edge, queue: queue)
        }
        let now = CACurrentMediaTime()
        // 拴着的不到点不走（绳子松了才走）
        if now - current.arrived > Self.maxStay && current.leash == nil { current.leaving = true }
        var world = host
        world.seat = CGPoint(x: seatX, y: floor.y)
        world.homeRect = CGRect(x: seatX, y: floor.y, width: 1, height: 1)
        world.keyIdle = 1000
        world.userActive = false
        world.mustStayHome = current.leaving
        world.wanderAllowed = true
        world.needsAttention = false
        world.signTarget = nil
        world.focusSpot = nil
        world.kickTarget = nil
        world.visitExit = nil
        world.knockAllowed = false
        world.snowySurfaces = []
        world.greetSpot = current.isCourier ? nil : current.greetSpot
        // 自家猫在陪客人玩：客人也把它当玩伴（正要走的、正在送信的不玩）
        world.playmate = current.leaving || current.isCourier ? nil : home.playmate
        // 送信：去你最前面那扇窗口顶上举牌
        world.signTarget = current.isCourier && !current.leaving ? home.letterSpot : nil
        // 被揍、吃鱼、拴着：漫游先停，画面由互动接管
        let look = stepActions(&current, host: host, now: now, time: time)
        let events = look == nil ? current.roam.update(dt: dt, world: world) : []
        current.speed = dt > 0 && look == nil ? (current.roam.pos.x - before.x) / dt : 0
        checkLetter(&current, keyIdle: home.keyIdle, now: now)
        visitors[index] = current
        let sign = current.isCourier && current.roam.isHoldingSign
            ? VisitLetter.signLines(from: current.profile.displayName, text: current.letter ?? "") : []
        // 叼着信进门；举起来了就不叼了
        let carrying: Trinket? = current.isCourier && !current.roam.isHoldingSign ? .letter : nil
        let tag = current.leash.map { " · 拴着 " + VisitorLeash.countdown($0.remaining(at: now)) } ?? ""
        let decor = VisitorDecor(signLines: sign, trinket: carrying, look: look, base: current.leash?.stake,
                                 tagSuffix: tag, clickable: !current.isCourier && !current.leaving)
        current.window.show(current.roam, as: current.profile, petScale: CatSettings.shared.scale, time: time,
                            decor: decor)
        return events
    }

    /// 送信的猫举着牌：你看到了（举起来几秒后你一打字）就告诉对方；举太久没人看、或者你开会了，信收进信箱。送完就回去
    func checkLetter(_ visitor: inout Visitor, keyIdle: Double, now: CFTimeInterval) {
        guard visitor.isCourier, let letter = visitor.letter else { return }
        if visitor.roam.isHoldingSign, visitor.heldSince == nil { visitor.heldSince = now }
        let held = visitor.heldSince.map { now - $0 } ?? 0
        let seen = held > Self.letterGrace && keyIdle < 0.4
        let giveUp = held > Self.letterMaxHold || busyReason?() != nil || visitor.leaving
        guard seen || giveUp else { return }
        visitor.delivered = true
        visitor.leaving = true
        mailbox.receive(from: visitor.profile.displayName, text: letter, at: Date(), read: seen)
        if seen { visitor.link?.send(.read) }
    }
}
