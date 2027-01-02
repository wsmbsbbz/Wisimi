public enum PlaybackState: Equatable, Sendable {
    case paused, preparing, playing
}

public enum PlaybackRoute: Sendable {
    case unknown, headphones, speaker, other
}

public struct PlaybackMachine: Sendable {
    public enum Output: Sendable { case paused, waiting, playing }
    public enum Session: Equatable, Sendable {
        case inactive, activating(resuming: Bool), active, lost
    }

    public enum Block: Equatable, Sendable {
        case user, interruption, inactive, disconnected, occupied, reset, timer, queueEnd, transport
        case activationFailed, mediaFailed, backgroundLimit, timeout
    }

    public struct Environment: Sendable {
        public let route: PlaybackRoute
        public let occupied: Bool

        public init(route: PlaybackRoute, occupied: Bool) {
            self.route = route
            self.occupied = occupied
        }
    }

    public enum RateReason: Sendable { case background, failed, interrupted, other }

    public enum Event: Sendable {
        case replace(autoPlay: Bool), play(Environment), continuePlaying(Environment), stop(Block)
        case activation(UInt64, success: Bool, Environment)
        case inactive(interruption: Bool), recommendation(Bool?, Environment)
        case route(previous: PlaybackRoute?, current: PlaybackRoute, removed: Bool)
        case lost, reset
        case seek, seekFinished(UInt64, position: Double)
        case sample(item: UInt64, output: Output, position: Double, periodic: Bool)
        case rateZero(RateReason, Environment), stalled(item: UInt64)
        case recovery(UInt64, output: Output, position: Double, expired: Bool, local: Bool, environment: Environment)
        case ended(item: UInt64, mode: PlaybackRepeatMode, sleep: Bool, environment: Environment)
        case narration(Environment)
    }

    public enum Effect: Equatable, Sendable {
        case none, activate(UInt64), play, pause(Block), monitor, advanced
        case retry, reload, repeatTrack, advance, finish, narrate
    }

    public private(set) var session = Session.inactive
    public private(set) var block: Block? = .user
    public private(set) var output = Output.paused
    public private(set) var itemID: UInt64 = 0
    public private(set) var activationID: UInt64 = 0
    public private(set) var seekID: UInt64 = 0
    public private(set) var recoveryID: UInt64 = 0
    public private(set) var seeking = false
    public private(set) var backgroundAttempts = 0
    public private(set) var stallAttempts = 0
    private var route = PlaybackRoute.unknown
    private var baseline: Double?
    private var endHandled = false
    private var pendingRepeatRewind = false
    private var needsProgress = false

    public init() {}

    public var state: PlaybackState {
        guard block == nil else { return .paused }
        return session == .active && output == .playing ? .playing : .preparing
    }

    public var activating: Bool {
        if case .activating = session { return true }
        return false
    }

    public mutating func reduce(_ event: Event, deadlineExpired: Bool = false) -> Effect {
        if deadlineExpired {
            return handleDeadlineExpired(event)
        }
        switch event {
        case .replace(let autoPlay):
            invalidateItem()
            _ = stop(.user)
            if autoPlay, session != .lost { block = nil }
            return .none
        case .lost:
            invalidateItem()
            session = .lost
            return stop(.reset)
        case .reset:
            let alreadyStopped = session == .lost
            invalidateItem()
            session = .inactive
            let effect = stop(.reset)
            return alreadyStopped ? .none : effect
        case .stop(let reason):
            return stop(reason)
        case .play(let environment):
            guard session != .lost, !activating else { return .none }
            if block != nil {
                endHandled = false
                pendingRepeatRewind = false
            }
            route = environment.route
            return activate(resuming: false)
        case .continuePlaying(let environment):
            guard block == nil else { return .none }
            needsProgress = true
            return permit(environment, effect: .play)
        case let .activation(id, success, environment):
            guard id == activationID, case .activating(let resuming) = session else { return .none }
            session = success ? .active : .inactive
            guard success else { return stop(.activationFailed) }
            return permit(environment, effect: .play, checkOccupied: resuming)
        case .inactive(let interruption):
            guard session != .lost else { return .none }
            session = .inactive
            let eligible = interruption && (block == nil || block == .interruption)
            return stop(eligible ? .interruption : .inactive)
        case let .recommendation(allowed, environment):
            guard session != .lost else { return .none }
            if session == .activating(resuming: true), allowed != true { return stop(.inactive) }
            guard block == .interruption else { return .none }
            guard allowed == true else { return stop(.inactive) }
            if let reason = unsafeOutput(environment, checkOccupied: true) { return stop(reason) }
            return activate(resuming: true)
        case let .route(previous, current, removed):
            guard block == nil || block == .interruption else { return .none }
            let externalDisconnected = (removed && (previous == nil || (previous != .speaker && previous != .unknown)))
                || ((previous == .headphones || route == .headphones) && current != .headphones)
                || ((previous == .other || route == .other) && current == .speaker)
            if current == .unknown || externalDisconnected {
                return stop(.disconnected)
            }
            route = current
            return .none
        case .seek:
            guard session != .lost else { return .none }
            if block == .interruption || block == .queueEnd { block = .user }
            seekID &+= 1
            seeking = true
            recoveryID &+= 1
            baseline = nil
            guard block == nil, !activating else { return .none }
            needsProgress = true
            return .monitor
        case let .seekFinished(id, position):
            guard seeking, id == seekID else { return .none }
            seeking = false
            baseline = position.isFinite ? position : nil
            if pendingRepeatRewind {
                pendingRepeatRewind = false
                endHandled = false
            }
            return block == nil && !activating && needsProgress ? .monitor : .none
        case let .sample(item, transport, position, periodic):
            guard item == itemID else { return .none }
            return observe(transport, position: position, periodic: periodic)
        case let .rateZero(reason, environment):
            return handleRateZero(reason, environment: environment)
        case .stalled(let item):
            guard item == itemID, block == nil, !activating else { return .none }
            needsProgress = true
            return .monitor
        case let .recovery(id, transport, position, expired, local, environment):
            return handleRecovery(
                id: id,
                transport: transport,
                position: position,
                expired: expired,
                local: local,
                environment: environment
            )
        case let .ended(item, mode, sleep, environment):
            return handleEnded(item: item, mode: mode, sleep: sleep, environment: environment)
        case .narration(let environment):
            guard state == .playing else { return .none }
            if let reason = unsafeRoute(environment.route) { return stop(reason) }
            guard !environment.occupied else { return .none }
            route = environment.route
            return .narrate
        }
    }

    private mutating func handleDeadlineExpired(_ event: Event) -> Effect {
        switch event {
        case .lost:
            invalidateItem()
            session = .lost
        case .reset:
            invalidateItem()
            session = .inactive
        case .inactive:
            if session != .lost { session = .inactive }
        case let .activation(id, success, _):
            if id == activationID, case .activating = session {
                session = success ? .active : .inactive
            }
        case .rateZero(.interrupted, _):
            if session != .lost, block == nil, !activating {
                session = .inactive
                output = .paused
            }
        default:
            break
        }
        return stop(.timer)
    }

    private mutating func handleRateZero(_ reason: RateReason, environment: Environment) -> Effect {
        guard block == nil, !activating else { return .none }
        if seeking && reason != .interrupted { return .none }
        output = .paused
        switch reason {
        case .interrupted:
            session = .inactive
            needsProgress = true
            return .monitor
        case .failed: return stop(.mediaFailed)
        case .other:
            needsProgress = true
            return .monitor
        case .background:
            guard backgroundAttempts < 2 else { return stop(.backgroundLimit) }
            backgroundAttempts += 1
            baseline = nil
            needsProgress = true
            return permit(environment, effect: .play)
        }
    }

    private mutating func handleRecovery(
        id: UInt64,
        transport: Output,
        position: Double,
        expired: Bool,
        local: Bool,
        environment: Environment
    ) -> Effect {
        guard id == recoveryID, block == nil, !activating else { return .none }
        recoveryID &+= 1
        if observe(transport, position: position, periodic: true) == .advanced { return .advanced }
        if transport == .paused, !seeking { return stop(.transport) }
        guard !expired, stallAttempts < 2 else { return stop(.timeout) }
        stallAttempts += 1
        if stallAttempts == 1 {
            guard !seeking, transport == .waiting else { return .monitor }
            return local ? .monitor : permit(environment, effect: .retry)
        }
        guard seeking || transport == .waiting else { return .monitor }
        let effect = permit(environment, effect: .reload)
        if effect == .reload { invalidateItem() }
        return effect
    }

    private mutating func handleEnded(
        item: UInt64,
        mode: PlaybackRepeatMode,
        sleep: Bool,
        environment: Environment
    ) -> Effect {
        guard item == itemID, !endHandled, block == nil || block == .interruption else { return .none }
        endHandled = true
        if block == .interruption, !sleep { return stop(.inactive) }
        switch PlayerTimelineIndex.trackEndAction(isEndOfTrackSleepTimer: sleep, repeatMode: mode) {
        case .stopAtEndOfTrack:
            _ = stop(.timer)
            return .finish
        case .repeatCurrentTrack:
            if case .activating(resuming: false) = session {
                if let reason = unsafeRoute(environment.route) { return stop(reason) }
                route = environment.route
                pendingRepeatRewind = true
                return .repeatTrack
            }
            let effect = permit(environment, effect: .repeatTrack)
            if effect == .repeatTrack { pendingRepeatRewind = true }
            return effect
        case .advanceToNextTrack:
            if session == .active { return .advance }
            if case .activating(resuming: false) = session { return .advance }
            return stop(.inactive)
        }
    }

    private mutating func observe(_ transport: Output, position: Double, periodic: Bool) -> Effect {
        output = transport
        guard block == nil, !activating else { return .none }
        if !seeking, position.isFinite {
            let advanced = periodic && transport == .playing && position > (baseline ?? position)
            if periodic || transport != .playing || baseline == nil { baseline = position }
            if advanced {
                endHandled = false
                pendingRepeatRewind = false
                clearBudget()
                return .advanced
            }
        }
        if transport != .playing { needsProgress = true }
        return needsProgress ? .monitor : .none
    }

    private func unsafeRoute(_ nextRoute: PlaybackRoute) -> Block? {
        if nextRoute == .unknown
            || (route == .headphones && nextRoute != .headphones)
            || (route == .other && nextRoute == .speaker) {
            return .disconnected
        }
        return nil
    }

    private func unsafeOutput(_ environment: Environment, checkOccupied: Bool = false) -> Block? {
        if let reason = unsafeRoute(environment.route) { return reason }
        return checkOccupied && environment.occupied ? .occupied : nil
    }

    private mutating func permit(_ environment: Environment, effect: Effect, checkOccupied: Bool = false) -> Effect {
        guard session == .active else { return stop(.inactive) }
        if let reason = unsafeOutput(environment, checkOccupied: checkOccupied) { return stop(reason) }
        route = environment.route
        return effect
    }

    private mutating func activate(resuming: Bool) -> Effect {
        block = nil
        output = .paused
        baseline = nil
        needsProgress = true
        activationID &+= 1
        session = .activating(resuming: resuming)
        return .activate(activationID)
    }

    private mutating func invalidateItem() {
        itemID &+= 1
        seekID &+= 1
        seeking = false
        baseline = nil
        endHandled = false
        pendingRepeatRewind = false
        output = .paused
    }

    private mutating func clearBudget() {
        recoveryID &+= 1
        needsProgress = false
        backgroundAttempts = 0
        stallAttempts = 0
    }

    private mutating func stop(_ reason: Block) -> Effect {
        if session == .lost, reason == .interruption { return .none }
        block = reason
        activationID &+= 1
        if activating { session = .inactive }
        baseline = nil
        if reason == .interruption { recoveryID &+= 1 } else { clearBudget() }
        return .pause(reason)
    }
}
