import Testing
@testable import WisimiCore

struct PlaybackMachineTests {
    typealias Machine = PlaybackMachine
    let route = Machine.Environment(route: .headphones, occupied: false)
    let speaker = Machine.Environment(route: .speaker, occupied: false)

    func playing() -> Machine {
        var machine = Machine()
        _ = machine.reduce(.replace(autoPlay: true))
        _ = machine.reduce(.play(route))
        _ = machine.reduce(.activation(machine.activationID, success: true, route))
        _ = machine.reduce(.sample(item: machine.itemID, output: .playing, position: 1, periodic: true))
        return machine
    }

    @Test func interruptionOrderAndOneShotConsent() {
        var player = playing()
        #expect(player.reduce(.recommendation(true, route)) == .none)
        _ = player.reduce(.rateZero(.interrupted, route))
        _ = player.reduce(.inactive(interruption: true))
        _ = player.reduce(.inactive(interruption: true))
        #expect(player.state == .paused)
        let effect = player.reduce(.recommendation(true, route))
        #expect(effect == .activate(player.activationID))
        #expect(player.reduce(.recommendation(true, route)) == .none)
        #expect(player.reduce(.activation(player.activationID, success: true, speaker)) == .pause(.disconnected))
        #expect(player.state == .paused)
    }

    @Test func invalidatedRecommendationsStayBlocked() {
        let occupied = Machine.Environment(route: .headphones, occupied: true)
        let barriers: [Machine.Event] = [
            .stop(.user), .stop(.timer), .stop(.queueEnd), .inactive(interruption: false),
            .recommendation(false, route), .recommendation(nil, route), .recommendation(true, occupied),
            .route(previous: .headphones, current: .speaker, removed: false),
            .route(previous: nil, current: .unknown, removed: true), .lost, .reset, .seek, .replace(autoPlay: false)
        ]
        for event in barriers {
            var player = playing()
            _ = player.reduce(.inactive(interruption: true))
            _ = player.reduce(event)
            #expect(player.reduce(.recommendation(true, route)) == .none)
            #expect(player.reduce(.continuePlaying(route)) == .none)
            #expect(player.state == .paused)
        }
    }

    @Test func staleGenerationsCannotPlayOrAdvance() {
        var player = playing()
        _ = player.reduce(.seek)
        _ = player.reduce(.play(route))
        let old = player
        _ = player.reduce(.replace(autoPlay: true))
        _ = player.reduce(.play(route))
        _ = player.reduce(.seek)
        #expect(player.reduce(.activation(old.activationID, success: true, route)) == .none)
        #expect(player.reduce(.seekFinished(old.seekID, position: 50)) == .none)
        #expect(player.seeking && player.activating)
        #expect(player.reduce(.sample(item: old.itemID, output: .playing, position: 50, periodic: true)) == .none)
        #expect(player.reduce(.ended(item: old.itemID, mode: .sequential, sleep: false, environment: route)) == .none)
        #expect(player.reduce(.stalled(item: old.itemID)) == .none)
        #expect(player.state == .preparing)
        let generation = player.activationID
        _ = player.reduce(.stop(.user))
        #expect(player.reduce(.activation(generation, success: true, route)) == .none)
        #expect(player.state == .paused)
    }

    @Test func deadlinesAndDuplicateEnds() {
        for mode in PlaybackRepeatMode.allCases {
            var player = playing()
            let end = Machine.Event.ended(item: player.itemID, mode: mode, sleep: false, environment: route)
            #expect(player.reduce(end) == (mode == .singleTrack ? .repeatTrack : .advance))
            #expect(player.reduce(end) == .none)
            player = playing()
            #expect(player.reduce(end, deadlineExpired: true) == .pause(.timer))
            #expect(player.reduce(end) == .none)
            player = playing()
            #expect(player.reduce(.ended(item: player.itemID, mode: mode, sleep: true, environment: route)) == .finish)
            #expect(player.state == .paused)
        }
    }

    @Test func endTimerWhileInterruptedRevokesRecommendation() {
        var player = playing()
        _ = player.reduce(.inactive(interruption: true))
        let end = Machine.Event.ended(item: player.itemID, mode: .singleTrack, sleep: true, environment: route)
        #expect(player.reduce(end) == .finish)
        #expect(player.reduce(.recommendation(true, route)) == .none)
        #expect(player.block == .timer)
        player = playing()
        _ = player.reduce(.inactive(interruption: true))
        _ = player.reduce(.ended(item: player.itemID, mode: .sequential, sleep: false, environment: route))
        #expect(player.reduce(.recommendation(true, route)) == .none)
        #expect(player.state == .paused)
    }

    @Test func explicitReplayAfterEndStartsANewPass() {
        var player = playing()
        let item = player.itemID
        let end = Machine.Event.ended(item: item, mode: .sequential, sleep: false, environment: route)
        #expect(player.reduce(.ended(item: item, mode: .sequential, sleep: true, environment: route)) == .finish)
        #expect(player.reduce(end) == .none)
        _ = player.reduce(.play(route))
        #expect(player.reduce(end) == .advance)
        #expect(player.reduce(end) == .none)
    }

    @Test func withdrawnConsentAndSeekInvalidatePendingActions() {
        var player = playing()
        _ = player.reduce(.inactive(interruption: true))
        _ = player.reduce(.recommendation(true, route))
        let pending = player.activationID
        #expect(player.reduce(.recommendation(false, route)) == .pause(.inactive))
        #expect(player.reduce(.activation(pending, success: true, route)) == .none)
        player = playing()
        _ = player.reduce(.stalled(item: player.itemID))
        let beforeSeek = player.recoveryID
        #expect(player.reduce(.seek) == .monitor)
        #expect(player.reduce(.recovery(beforeSeek, output: .waiting, position: 20, expired: true, local: true, environment: route)) == .none)
        #expect(player.stallAttempts == 0)
        _ = player.reduce(.rateZero(.interrupted, route))
        #expect(player.session == .inactive)
        #expect(player.reduce(.continuePlaying(route)) == .pause(.inactive))
    }

    @Test func onlyForwardMediaTimeConfirmsRecovery() {
        var player = playing()
        let item = player.itemID
        #expect(player.reduce(.rateZero(.background, route)) == .play)
        #expect(player.reduce(.sample(item: item, output: .paused, position: 2, periodic: true)) == .monitor)
        #expect(player.state == .preparing)
        #expect(player.reduce(.sample(item: item, output: .playing, position: 2, periodic: true)) == .monitor)
        _ = player.reduce(.seek)
        let old = player.seekID
        _ = player.reduce(.seek)
        _ = player.reduce(.seekFinished(old, position: 5))
        _ = player.reduce(.sample(item: item, output: .playing, position: 50, periodic: true))
        _ = player.reduce(.seekFinished(player.seekID, position: 50))
        _ = player.reduce(.sample(item: item, output: .playing, position: 50, periodic: true))
        #expect(player.backgroundAttempts == 1)
        #expect(player.reduce(.sample(item: item, output: .playing, position: 51, periodic: true)) == .advanced)
        #expect(player.backgroundAttempts == 0)
        #expect(player.reduce(.narration(route)) == .narrate)
        #expect(player.reduce(.narration(speaker)) == .pause(.disconnected))
    }

    @Test(arguments: [true, false])
    func boundedRecovery(local: Bool) {
        var player = playing()
        let first = player.recoveryID
        func timeout(_ id: UInt64) -> Machine.Event {
            .recovery(id, output: .waiting, position: 1, expired: false, local: local, environment: route)
        }
        #expect(player.reduce(timeout(first)) == (local ? .monitor : .retry))
        #expect(player.reduce(timeout(first)) == .none)
        #expect(player.reduce(timeout(player.recoveryID)) == .reload)
        #expect(player.reduce(timeout(player.recoveryID)) == .pause(.timeout))
        player = playing()
        let pending = player.recoveryID
        _ = player.reduce(.stop(.user))
        _ = player.reduce(.play(route))
        _ = player.reduce(.activation(player.activationID, success: true, route))
        #expect(player.reduce(timeout(pending)) == .none)
        #expect(player.reduce(timeout(player.recoveryID), deadlineExpired: true) == .pause(.timer))
    }

    @Test func lossAndFailureNeverReactivate() {
        var player = playing()
        _ = player.reduce(.lost)
        #expect(player.reduce(.play(route)) == .none)
        _ = player.reduce(.reset)
        #expect(player.reduce(.rateZero(.background, route)) == .none)
        _ = player.reduce(.play(route))
        #expect(player.reduce(.activation(player.activationID, success: false, route)) == .pause(.activationFailed))
        #expect(player.reduce(.recommendation(true, route)) == .none)
        player = playing()
        _ = player.reduce(.rateZero(.background, route))
        _ = player.reduce(.rateZero(.background, route))
        #expect(player.reduce(.rateZero(.background, route)) == .pause(.backgroundLimit))
    }

    @Test func endHandlingDuringActivationAndInactiveInterruption() {
        // User-initiated activation in flight allows sequential advance & single-track repeat
        var seq = Machine()
        _ = seq.reduce(.replace(autoPlay: true))
        _ = seq.reduce(.play(route))
        #expect(seq.session == .activating(resuming: false))
        #expect(seq.reduce(.ended(item: seq.itemID, mode: .sequential, sleep: false, environment: route)) == .advance)

        var rep = Machine()
        _ = rep.reduce(.replace(autoPlay: true))
        _ = rep.reduce(.play(route))
        #expect(rep.reduce(.ended(item: rep.itemID, mode: .singleTrack, sleep: false, environment: route)) == .repeatTrack)
        #expect(rep.block == nil && rep.activating)
        #expect(rep.reduce(.activation(rep.activationID, success: true, route)) == .play)

        // Inactive session after rateZero(.interrupted) or resuming activation must NOT bypass .inactive
        var interrupted = playing()
        _ = interrupted.reduce(.rateZero(.interrupted, route))
        #expect(interrupted.session == .inactive)
        #expect(interrupted.reduce(.ended(item: interrupted.itemID, mode: .sequential, sleep: false, environment: route)) == .pause(.inactive))

        var singleInterrupted = playing()
        _ = singleInterrupted.reduce(.rateZero(.interrupted, route))
        #expect(singleInterrupted.reduce(.ended(item: singleInterrupted.itemID, mode: .singleTrack, sleep: false, environment: route)) == .pause(.inactive))

        var resuming = playing()
        _ = resuming.reduce(.inactive(interruption: true))
        _ = resuming.reduce(.recommendation(true, route))
        #expect(resuming.session == .activating(resuming: true))
        #expect(resuming.reduce(.ended(item: resuming.itemID, mode: .sequential, sleep: false, environment: route)) == .pause(.inactive))
    }

    @Test func occupiedEnvironmentDoesNotKillActivePlaybackOrLoop() {
        let occupied = Machine.Environment(route: .headphones, occupied: true)
        var player = playing()

        #expect(player.reduce(.narration(occupied)) == .none)
        #expect(player.state == .playing && player.block == nil)

        #expect(player.reduce(.continuePlaying(occupied)) == .play)
        #expect(player.state == .playing && player.block == nil)

        #expect(player.reduce(.ended(item: player.itemID, mode: .singleTrack, sleep: false, environment: occupied)) == .repeatTrack)
        #expect(player.block == nil)

        // Route disconnection circuit breaker still pauses narration on unsafe route
        #expect(player.reduce(.narration(speaker)) == .pause(.disconnected))
        #expect(player.state == .paused)
    }

    @Test func seekDuringStablePlaybackMonitorsAndReloadsWhenHung() {
        var player = playing()
        #expect(player.reduce(.seek) == .monitor)
        #expect(player.seeking)

        let first = player.recoveryID
        #expect(player.reduce(.recovery(first, output: .playing, position: 1, expired: false, local: false, environment: route)) == .monitor)
        #expect(player.stallAttempts == 1 && player.seeking)

        #expect(player.reduce(.recovery(player.recoveryID, output: .waiting, position: 1, expired: false, local: false, environment: route)) == .reload)
        #expect(!player.seeking)
        #expect(player.stallAttempts == 2)

        #expect(player.reduce(.continuePlaying(route)) == .play)
        #expect(player.reduce(.recovery(player.recoveryID, output: .waiting, position: 1, expired: false, local: false, environment: route)) == .pause(.timeout))
        #expect(player.state == .paused)
    }

    @Test func externalOtherRouteDisconnectsToSpeakerAndBlocksResumption() {
        let otherEnv = Machine.Environment(route: .other, occupied: false)
        var player = Machine()
        _ = player.reduce(.replace(autoPlay: true))
        _ = player.reduce(.play(otherEnv))
        _ = player.reduce(.activation(player.activationID, success: true, otherEnv))
        _ = player.reduce(.sample(item: player.itemID, output: .playing, position: 1, periodic: true))

        #expect(player.reduce(.route(previous: .other, current: .speaker, removed: true)) == .pause(.disconnected))

        player = Machine()
        _ = player.reduce(.replace(autoPlay: true))
        _ = player.reduce(.play(otherEnv))
        _ = player.reduce(.activation(player.activationID, success: true, otherEnv))
        #expect(player.reduce(.route(previous: .other, current: .speaker, removed: false)) == .pause(.disconnected))

        player = Machine()
        _ = player.reduce(.replace(autoPlay: true))
        _ = player.reduce(.play(otherEnv))
        _ = player.reduce(.activation(player.activationID, success: true, otherEnv))
        _ = player.reduce(.inactive(interruption: true))
        #expect(player.reduce(.recommendation(true, speaker)) == .pause(.disconnected))
        #expect(player.state == .paused)
    }

    @Test func repeatTrackResetsEndHandledOnSeekFinishedWithoutDoubleFiring() {
        var player = playing()
        let item = player.itemID
        #expect(player.reduce(.ended(item: item, mode: .singleTrack, sleep: false, environment: route)) == .repeatTrack)
        // Duplicate end before rewind completes is ignored
        #expect(player.reduce(.ended(item: item, mode: .singleTrack, sleep: false, environment: route)) == .none)

        _ = player.reduce(.seek)
        // Duplicate end while seeking is still ignored
        #expect(player.reduce(.ended(item: item, mode: .singleTrack, sleep: false, environment: route)) == .none)

        _ = player.reduce(.seekFinished(player.seekID, position: 0))
        // Immediately seek to track duration without periodic forward sample
        _ = player.reduce(.seek)
        _ = player.reduce(.seekFinished(player.seekID, position: 120))
        #expect(player.reduce(.ended(item: item, mode: .singleTrack, sleep: false, environment: route)) == .repeatTrack)

        // End after repeat rewind can also satisfy endOfTrack sleep timer
        _ = player.reduce(.seek)
        _ = player.reduce(.seekFinished(player.seekID, position: 0))
        #expect(player.reduce(.ended(item: item, mode: .singleTrack, sleep: true, environment: route)) == .finish)
    }

    @Test func inactiveSessionNeverReportsPlayingStateAndSyncsDeadlines() {
        var player = playing()
        #expect(player.reduce(.rateZero(.interrupted, route)) == .monitor)
        #expect(player.session == .inactive)
        #expect(player.reduce(.sample(item: player.itemID, output: .playing, position: 2, periodic: true)) == .advanced)
        #expect(player.state == .preparing)

        // rateZero(.other) sets needsProgress so subsequent seek monitors
        var other = playing()
        #expect(other.reduce(.rateZero(.other, route)) == .monitor)
        #expect(other.reduce(.seek) == .monitor)

        // deadlineExpired syncs physical session state before stopping for timer
        var lostExpired = playing()
        #expect(lostExpired.reduce(.lost, deadlineExpired: true) == .pause(.timer))
        #expect(lostExpired.session == .lost)

        #expect(lostExpired.reduce(.recommendation(true, route)) == .none)
        #expect(lostExpired.session == .lost)
        #expect(lostExpired.reduce(.stop(.interruption)) == .none)
        #expect(lostExpired.session == .lost && lostExpired.block != .interruption)

        #expect(lostExpired.reduce(.reset, deadlineExpired: true) == .pause(.timer))
        #expect(lostExpired.session == .inactive)

        var inactiveExpired = playing()
        #expect(inactiveExpired.reduce(.inactive(interruption: true), deadlineExpired: true) == .pause(.timer))
        #expect(inactiveExpired.session == .inactive)
    }

    @Test func seekAndPlayAfterQueueEndTransitionsCleanly() {
        var player = playing()
        #expect(player.reduce(.stop(.queueEnd)) == .pause(.queueEnd))
        #expect(player.block == .queueEnd)
        #expect(player.reduce(.continuePlaying(route)) == .none)

        // Seeking away from queueEnd transitions block to .user while remaining paused
        #expect(player.reduce(.seek) == .none)
        #expect(player.block == .user && player.seeking)
        _ = player.reduce(.seekFinished(player.seekID, position: 10))
        #expect(!player.seeking && player.block == .user)

        let activation = player.reduce(.play(route))
        #expect(activation == .activate(player.activationID))
        #expect(player.block == nil)
    }

    @Test func randomizedStateMachineInvariantsHoldAcrossFiftyThousandSteps() {
        struct SplitMix64 {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
            mutating func pick(_ upperBound: Int) -> Int {
                Int(next() % UInt64(upperBound))
            }
        }

        let routes: [PlaybackRoute] = [.unknown, .headphones, .speaker, .other]
        let blocks: [Machine.Block] = [.user, .interruption, .inactive, .disconnected, .timer, .queueEnd]
        let modes: [PlaybackRepeatMode] = PlaybackRepeatMode.allCases
        let outputs: [Machine.Output] = [.paused, .waiting, .playing]
        let rateReasons: [Machine.RateReason] = [.background, .failed, .interrupted, .other]

        var rng = SplitMix64(state: 0xDEAD_BEEF_CAFE_BABE)
        var machine = Machine()

        for _ in 0..<55_000 {
            let env = Machine.Environment(route: routes[rng.pick(routes.count)], occupied: rng.pick(2) == 1)
            let expired = rng.pick(20) == 0
            let useCurrentID = rng.pick(4) != 0
            let itemID = useCurrentID ? machine.itemID : machine.itemID &+ 1
            let actID = useCurrentID ? machine.activationID : machine.activationID &+ 1
            let sID = useCurrentID ? machine.seekID : machine.seekID &+ 1
            let recID = useCurrentID ? machine.recoveryID : machine.recoveryID &+ 1

            let event: Machine.Event = switch rng.pick(17) {
            case 0: .replace(autoPlay: rng.pick(2) == 1)
            case 1: .play(env)
            case 2: .continuePlaying(env)
            case 3: .stop(blocks[rng.pick(blocks.count)])
            case 4: .activation(actID, success: rng.pick(4) != 0, env)
            case 5: .inactive(interruption: rng.pick(2) == 1)
            case 6:
                .recommendation([true, false, nil][rng.pick(3)], env)
            case 7:
                .route(
                    previous: rng.pick(5) == 4 ? nil : routes[rng.pick(routes.count)],
                    current: routes[rng.pick(routes.count)],
                    removed: rng.pick(2) == 1
                )
            case 8: .lost
            case 9: .reset
            case 10: .seek
            case 11: .seekFinished(sID, position: Double(rng.pick(100)))
            case 12:
                .sample(
                    item: itemID,
                    output: outputs[rng.pick(outputs.count)],
                    position: Double(rng.pick(200)),
                    periodic: rng.pick(2) == 1
                )
            case 13: .rateZero(rateReasons[rng.pick(rateReasons.count)], env)
            case 14: .stalled(item: itemID)
            case 15:
                .recovery(
                    recID,
                    output: outputs[rng.pick(outputs.count)],
                    position: Double(rng.pick(200)),
                    expired: rng.pick(4) == 0,
                    local: rng.pick(2) == 1,
                    environment: env
                )
            default:
                .ended(
                    item: itemID,
                    mode: modes[rng.pick(modes.count)],
                    sleep: rng.pick(3) == 0,
                    environment: env
                )
            }

            let wasLost = machine.session == .lost
            let isReset = if case .reset = event { true } else { false }
            let effect = machine.reduce(event, deadlineExpired: expired)

            // Invariant 1: state matches block / session / output
            if machine.block != nil {
                #expect(machine.state == .paused)
            } else if machine.session == .active && machine.output == .playing {
                #expect(machine.state == .playing)
            } else {
                #expect(machine.state == .preparing)
            }

            // Invariant 2: lost session only exits via reset and never allows interruption/activation
            if wasLost && !isReset {
                #expect(machine.session == .lost)
                #expect(machine.block != .interruption)
            }
            if machine.session == .lost {
                #expect(machine.block != nil && machine.block != .interruption)
                #expect(!machine.activating && !machine.seeking && machine.state == .paused)
            }

            // Invariant 3: bounded retry counters
            #expect((0...2).contains(machine.backgroundAttempts))
            #expect((0...2).contains(machine.stallAttempts))

            // Invariant 4: effect consistency
            switch effect {
            case .activate(let id):
                #expect(machine.activating && machine.activationID == id && machine.block == nil)
            case .play, .narrate:
                #expect(machine.session == .active && machine.block == nil)
            case .repeatTrack, .advance:
                #expect(machine.block == nil && (machine.session == .active || machine.session == .activating(resuming: false)))
            case .pause(let reason):
                #expect(machine.block == reason && machine.state == .paused)
            case .finish:
                #expect(machine.block == .timer && machine.state == .paused)
            case .none, .monitor, .advanced, .retry, .reload:
                break
            }
        }
    }
}
