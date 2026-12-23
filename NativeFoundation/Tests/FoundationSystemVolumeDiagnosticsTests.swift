#if DEBUG && os(iOS)
    import AVFAudio
    import Foundation
    import XCTest

    @testable import VelacantoFoundation

    final class FoundationSystemVolumeDiagnosticsTests: XCTestCase {
        private typealias Handoff = FoundationVolumeHandoff
        private func transport(_ phase: Handoff.Phase, generation: UInt64 = 1) -> Handoff.Playback {
            .init(
                entry: UUID(uuidString: "D3D8CBE5-DD85-472A-86AA-3428509481DD"),
                generation: generation, phase: phase)
        }

        func testVolumeHandoffPausedTransferWaitsForAdvanceOnlyOnce() throws {
            var state = Handoff()
            state.observe(transport(.paused), airPlay: [], touching: false)
            state.observe(transport(.paused), airPlay: ["a"], touching: false)
            state.observe(transport(.waiting), airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let token = try XCTUnwrap(state.pending)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            XCTAssertEqual(state.pending, token)
            XCTAssertTrue(state.consume(token, permitted: true))
            XCTAssertFalse(state.consume(token, permitted: true))
            for phase in [Handoff.Phase.waiting, .playing, .playing] {
                state.observe(transport(phase), airPlay: ["a"], touching: false)
                XCTAssertNil(state.pending)
            }
        }

        func testVolumeHandoffLiveTransferRefreshesOncePerResume() throws {
            var state = Handoff()
            state.observe(transport(.playing), airPlay: [], touching: false)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let first = try XCTUnwrap(state.pending)
            XCTAssertTrue(state.consume(first, permitted: true))
            state.observe(transport(.waiting), airPlay: ["a"], touching: false)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
            var seen: Set<UUID> = [first]
            for _ in 0..<4 {
                for phase in [Handoff.Phase.paused, .paused, .waiting] {
                    state.observe(transport(phase), airPlay: ["a"], touching: false)
                    XCTAssertNil(state.pending)
                }
                state.observe(transport(.playing), airPlay: ["a"], touching: false)
                let resume = try XCTUnwrap(state.pending)
                XCTAssertTrue(seen.insert(resume).inserted)
                state.observe(transport(.playing), airPlay: ["a"], touching: false)
                XCTAssertEqual(state.pending, resume)
                XCTAssertTrue(state.consume(resume, permitted: true))
                XCTAssertFalse(state.consume(resume, permitted: true))
                for phase in [Handoff.Phase.waiting, .playing, .playing] {
                    state.observe(transport(phase), airPlay: ["a"], touching: false)
                    XCTAssertNil(state.pending)
                }
            }
        }

        func testVolumeHandoffRapidResumeReplacesPendingWorkOnlyOnAirPlay() throws {
            var state = Handoff()
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
            state.observe(transport(.paused), airPlay: ["a"], touching: false)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let stale = try XCTUnwrap(state.pending)
            state.observe(transport(.paused), airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
            state.observe(transport(.playing), airPlay: ["a"], touching: true)
            XCTAssertNil(state.pending)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let current = try XCTUnwrap(state.pending)
            XCTAssertFalse(state.consume(stale, permitted: true))
            XCTAssertTrue(state.consume(current, permitted: true))
            state.observe(transport(.paused), airPlay: ["a"], touching: false)
            for phase in [Handoff.Phase.paused, .playing, .paused, .playing] {
                state.observe(transport(phase), airPlay: [], touching: false)
                XCTAssertNil(state.pending)
            }
        }

        func testVolumeHandoffDestinationSwitchAndLocalReturnRevokeOldWork() throws {
            var state = Handoff()
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
            state.observe(transport(.playing), airPlay: ["b"], touching: false)
            let old = try XCTUnwrap(state.pending)
            state.observe(transport(.playing), airPlay: ["b", "c"], touching: false)
            let current = try XCTUnwrap(state.pending)
            XCTAssertFalse(state.consume(old, permitted: true))
            XCTAssertEqual(state.pending, current)
            state.observe(transport(.playing), airPlay: [], touching: false)
            XCTAssertFalse(state.consume(current, permitted: true))
            XCTAssertNil(state.pending)
        }

        func testVolumeHandoffTouchDelaysAndSourceChangeInvalidates() throws {
            var state = Handoff()
            state.observe(transport(.playing), airPlay: [], touching: false)
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let early = try XCTUnwrap(state.pending)
            state.observe(transport(.playing), airPlay: ["a"], touching: true)
            XCTAssertNil(state.pending)
            XCTAssertFalse(state.consume(early, permitted: true))
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            let later = try XCTUnwrap(state.pending)
            XCTAssertNotEqual(early, later)
            state.observe(transport(.playing, generation: 2), airPlay: ["a"], touching: false)
            XCTAssertFalse(state.consume(later, permitted: true))
            XCTAssertNil(state.pending)
            state.observe(transport(.playing, generation: 2), airPlay: ["b"], touching: false)
            let other = try XCTUnwrap(state.pending)
            state.observe(
                .init(entry: UUID(), generation: 2, phase: .playing), airPlay: ["b"],
                touching: false)
            XCTAssertFalse(state.consume(other, permitted: true))
        }

        func testVolumeHandoffAlreadyConnectedWaitsForFirstPlay() throws {
            for initial in [Handoff.Phase.paused, .waiting] {
                var state = Handoff()
                state.observe(transport(initial), airPlay: ["a"], touching: false)
                XCTAssertNil(state.pending)
                state.observe(transport(.playing), airPlay: ["a"], touching: false)
                let token = try XCTUnwrap(state.pending)
                XCTAssertTrue(state.consume(token, permitted: true))
                state.observe(transport(.paused), airPlay: ["a"], touching: false)
                state.observe(transport(.playing), airPlay: ["a"], touching: false)
                let resume = try XCTUnwrap(state.pending)
                XCTAssertNotEqual(resume, token)
                XCTAssertTrue(state.consume(resume, permitted: true))
                state.observe(transport(.playing), airPlay: ["a"], touching: false)
                XCTAssertNil(state.pending)
            }
        }

        func testVolumeHandoffNoRebindOnLiveMountOrBlockedPresentation() throws {
            var state = Handoff()
            for phase in [Handoff.Phase.playing, .waiting, .playing] {
                state.observe(transport(phase), airPlay: ["a"], touching: false)
                XCTAssertNil(state.pending)
            }
            state.observe(transport(.playing), airPlay: ["b"], touching: false)
            let first = try XCTUnwrap(state.pending)
            XCTAssertFalse(state.consume(first, permitted: false))
            state.observe(transport(.playing), airPlay: ["b"], touching: false)
            XCTAssertNil(state.pending)
            state.observe(transport(.playing), airPlay: ["c"], touching: false)
            let next = try XCTUnwrap(state.pending)
            state.observe(transport(.paused), airPlay: ["c"], touching: false)
            XCTAssertFalse(state.consume(next, permitted: true))
            state.observe(transport(.stopped), airPlay: ["c"], touching: false)
            state.observe(transport(.playing), airPlay: ["c"], touching: false)
            XCTAssertNil(state.pending)
        }

        func testVolumeHandoffFrameRequiresObservedPausedAirPlayBeforePlay() throws {
            var state = Handoff()
            let paused = transport(.paused)
            XCTAssertNil(state.resumeFrame(beforePlay: paused, airPlay: ["a"], permitted: true))
            state.observe(paused, airPlay: [], touching: false)
            XCTAssertNil(state.resumeFrame(beforePlay: paused, airPlay: [], permitted: true))
            state.observe(paused, airPlay: ["a"], touching: false)
            XCTAssertNil(state.resumeFrame(beforePlay: paused, airPlay: ["b"], permitted: true))
            XCTAssertNil(state.resumeFrame(beforePlay: paused, airPlay: ["a"], permitted: false))
            XCTAssertNil(
                state.resumeFrame(
                    beforePlay: transport(.paused, generation: 2), airPlay: ["a"], permitted: true))
            XCTAssertNotNil(state.resumeFrame(beforePlay: paused, airPlay: ["a"], permitted: true))
            state.observe(transport(.playing), airPlay: ["a"], touching: false)
            XCTAssertNil(state.resumeFrame(beforePlay: paused, airPlay: ["a"], permitted: true))
            XCTAssertNil(
                state.resumeFrame(beforePlay: transport(.playing), airPlay: ["a"], permitted: true))
        }

        func testVolumeHandoffFrameEndsOnInterruptionOrDestinationChange() throws {
            var state = Handoff()
            let paused = transport(.paused)
            state.observe(paused, airPlay: ["a"], touching: false)
            let frame = try XCTUnwrap(
                state.resumeFrame(beforePlay: paused, airPlay: ["a"], permitted: true))
            let play = transport(.playing)
            XCTAssertTrue(frame.allows(transport(.waiting), airPlay: ["a"], permitted: true))
            XCTAssertTrue(frame.allows(play, airPlay: ["a"], permitted: true))
            XCTAssertFalse(frame.allows(play, airPlay: ["a"], permitted: false))
            XCTAssertFalse(frame.allows(paused, airPlay: ["a"], permitted: true))
            XCTAssertFalse(frame.allows(transport(.stopped), airPlay: ["a"], permitted: true))
            XCTAssertFalse(frame.allows(play, airPlay: [], permitted: true))
            XCTAssertFalse(frame.allows(play, airPlay: ["b"], permitted: true))
            XCTAssertFalse(
                frame.allows(transport(.playing, generation: 2), airPlay: ["a"], permitted: true))
            XCTAssertFalse(
                frame.allows(
                    .init(entry: UUID(), generation: 1, phase: .playing), airPlay: ["a"],
                    permitted: true))
            state.observe(play, airPlay: ["a"], touching: false)
            let id = try XCTUnwrap(state.pending)
            XCTAssertTrue(state.consume(id, permitted: true))
            state.observe(play, airPlay: ["a"], touching: false)
            XCTAssertNil(state.pending)
        }

        private typealias Capture = FoundationSystemVolumeCapture
        private func sample(_ volume: Float = 0.4, attached: Bool = true, width: CGFloat = 320)
            -> Capture.Sample
        {
            .init(
                volume: volume, ports: [.airPlay], attached: attached,
                bounds: .init(width: width, height: 44))
        }

        func testDiagnosticRequiresExactOptInAndPreservesTrueZero() {
            XCTAssertFalse(Capture.enabled(arguments: []))
            XCTAssertFalse(Capture.enabled(arguments: ["-diagnosticSystemVolumeExtra"]))
            XCTAssertTrue(Capture.enabled(arguments: [Capture.argument]))
            XCTAssertEqual(sample(0).volume, 0)
            XCTAssertNil(sample(.nan).volume)
            XCTAssertNil(sample(.infinity).volume)
            XCTAssertNil(sample(-1).volume)
            XCTAssertNil(sample(1.1).volume)
            XCTAssertNil(sample(width: .infinity).width)
        }

        func testRecordsHaveOnlyBoundedCoarseRouteCategoriesAndPublicGeometry() {
            let value = Capture.Sample(
                volume: 0.65, ports: Array(repeating: .airPlay, count: 30), attached: true,
                bounds: .init(width: 320, height: 44))
            XCTAssertEqual(value.routes, [.airPlay])
            XCTAssertEqual(value.outputCount, 16)
            XCTAssertTrue(value.outputsTruncated)
            XCTAssertEqual(value.width, 320)
            XCTAssertEqual(value.height, 44)
            XCTAssertEqual(Capture.Route.classify(.builtInSpeaker), .local)
            XCTAssertEqual(Capture.Route.classify(.bluetoothA2DP), .bluetooth)
            XCTAssertEqual(Capture.Route.classify(.headphones), .wired)
            XCTAssertEqual(Capture.Route.classify(.HDMI), .digital)
            XCTAssertEqual(Capture.Route.classify(.carAudio), .car)
            XCTAssertEqual(
                Capture.Route.classify(.init(rawValue: "unrecognized-private-route")), .other)
            XCTAssertEqual(Capture.Reason.routeChange(nil), .unknown)
            XCTAssertEqual(Capture.Reason.routeChange(UInt.max), .unknown)
            XCTAssertEqual(
                Capture.Reason.routeChange(
                    AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue), .newDevice)
        }

        func testReplacedAndRetiredViewCallbacksCannotPublishForNewControl() {
            var capture = Capture(started: 10)
            let old = UUID()
            let next = UUID()
            capture.begin(view: old, sample: sample(), now: 10)
            capture.retire(view: old, sample: sample(), now: 11)
            capture.begin(view: next, sample: sample(0.7), now: 12)
            capture.append(view: old, event: .volumeChanged, sample: sample(0), now: 13)
            capture.retire(view: old, sample: sample(0), now: 14)
            XCTAssertEqual(capture.currentView, next)
            XCTAssertEqual(capture.records.count, 3)
            capture.append(
                view: next, event: .routeChanged, reason: .configuration, sample: sample(0.8),
                now: 15)
            XCTAssertEqual(capture.records.last?.sample.volume, 0.8)
            capture.retire(view: next, sample: sample(0.8), now: 16)
            capture.append(view: next, event: .volumeChanged, sample: sample(0), now: 17)
            XCTAssertNil(capture.currentView)
            XCTAssertEqual(capture.records.count, 5)
        }

        func testReopeningDoesNotRestartCaptureDeadlineOrRecordBudget() {
            var capture = Capture(started: 100)
            let first = UUID()
            capture.begin(view: first, sample: sample(), now: 100)
            capture.retire(view: first, sample: sample(), now: 115)
            let second = UUID()
            capture.begin(view: second, sample: sample(), now: 125)
            capture.append(view: second, event: .foreground, sample: sample(), now: 130)
            XCTAssertEqual(capture.end, .deadline)
            XCTAssertEqual(capture.records.count, 3)
            capture.begin(view: UUID(), sample: sample(), now: 131)
            XCTAssertNil(capture.currentView)
            XCTAssertEqual(capture.records.count, 3)
        }

        func testUpdateSamplingDoesNotLogUnchangedLayoutAndBudgetEndsOnce() throws {
            var capture = Capture(started: 0)
            let view = UUID()
            capture.begin(view: view, sample: sample(attached: false), now: 0)
            for _ in 0..<200 {
                capture.append(view: view, event: .updated, sample: sample(attached: false), now: 1)
            }
            XCTAssertEqual(capture.records.count, 1)
            capture.append(view: view, event: .updated, sample: sample(attached: true), now: 2)
            XCTAssertEqual(capture.records.count, 2)
            for _ in 0..<200 {
                capture.append(view: view, event: .volumeChanged, sample: sample(), now: 3)
            }
            XCTAssertEqual(capture.records.count, Capture.maximumRecords)
            XCTAssertEqual(capture.end, .budget)
            capture.finish(.explicit)
            XCTAssertEqual(capture.end, .budget)
            let data = try XCTUnwrap(capture.encoded())
            XCTAssertLessThanOrEqual(data.count, Capture.maximumBytes)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(envelope.keys), ["schema", "capture", "end", "records"])
            let records = try XCTUnwrap(envelope["records"] as? [[String: Any]])
            let value = try XCTUnwrap(records.first?["sample"] as? [String: Any])
            XCTAssertEqual(
                Set(value.keys),
                [
                    "volume", "routes", "outputCount", "outputsTruncated", "attached", "width",
                    "height",
                ])
        }

        func testMaximumTypedRecordPayloadFitsBoundedAggregate() throws {
            var capture = Capture(started: 0)
            let view = UUID()
            let ports: [AVAudioSession.Port] =
                [
                    .airPlay, .bluetoothA2DP, .builtInSpeaker,
                    .headphones, .HDMI, .carAudio, .init(rawValue: "not-an-exported-name"),
                ]
                + Array(repeating: .airPlay, count: 10)
            let value = Capture.Sample(
                volume: 0.123456789, ports: ports,
                attached: true, bounds: .init(width: 16_384, height: 16_384))
            capture.begin(view: view, sample: value, now: 29.999)
            for _ in 0..<Capture.maximumRecords {
                capture.append(
                    view: view, event: .volumeChanged, reason: .configuration,
                    sample: value, now: 29.999)
            }
            XCTAssertEqual(capture.end, .budget)
            let data = try XCTUnwrap(capture.encoded())
            XCTAssertLessThanOrEqual(data.count, Capture.maximumBytes)
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(text.contains("not-an-exported-name"))
            XCTAssertFalse(text.contains("unrecognized-private-route"))
        }

        func testCallbackFloodAdmitsOnly96JobsBeforeAnyActorDrain() {
            let ingress = Capture.CallbackAdmission(started: 0)
            let view = UUID()
            XCTAssertTrue(ingress.activate(view: view, now: 0))
            var scheduled: [Capture.CallbackAdmission.Ticket] = []
            for _ in 0..<10_000 {
                if let ticket = ingress.admit(view: view, now: 1) { scheduled.append(ticket) }
            }
            XCTAssertEqual(scheduled.count, 96)
            XCTAssertEqual(ingress.state.admitted, 96)
            XCTAssertEqual(ingress.state.end, .callbackBudget)
            XCTAssertEqual(scheduled.filter(\.exhaustsBudget).count, 1)
            XCTAssertTrue(scheduled.last?.exhaustsBudget == true)
            XCTAssertFalse(
                ingress.activate(view: UUID(), now: 2),
                "Reopening cannot reset the capture-wide callback allocation budget")
        }

        func testConcurrentCallbackAdmissionCannotExceedFiniteBudget() {
            let ingress = Capture.CallbackAdmission(started: 0)
            let view = UUID()
            XCTAssertTrue(ingress.activate(view: view, now: 0))
            DispatchQueue.concurrentPerform(iterations: 2_000) { _ in
                _ = ingress.admit(view: view, now: 1)
            }
            XCTAssertEqual(ingress.state.admitted, 96)
            XCTAssertEqual(ingress.state.end, .callbackBudget)
        }

        func testRetiredAndExpiredCallbacksAreRejectedBeforeSchedulingAcrossReopen() throws {
            let ingress = Capture.CallbackAdmission(started: 100)
            let old = UUID()
            let next = UUID()
            XCTAssertTrue(ingress.activate(view: old, now: 100))
            XCTAssertNotNil(ingress.admit(view: old, now: 101))
            ingress.retire(view: old)
            for _ in 0..<100 { XCTAssertNil(ingress.admit(view: old, now: 102)) }
            XCTAssertEqual(ingress.state.admitted, 1)
            XCTAssertTrue(ingress.activate(view: next, now: 125))
            XCTAssertNil(ingress.admit(view: old, now: 126))
            XCTAssertNotNil(ingress.admit(view: next, now: 129))
            XCTAssertEqual(ingress.state.admitted, 2)
            XCTAssertNil(ingress.admit(view: next, now: 130))
            XCTAssertEqual(ingress.state.end, .deadline)
            XCTAssertFalse(ingress.activate(view: UUID(), now: 131))
        }

        func testQueuedKVOPayloadKeepsReceivedValueAndSeparateGeometryProcessingTime() throws {
            var capture = Capture(started: 10)
            let ingress = Capture.CallbackAdmission(started: 10)
            let view = UUID()
            XCTAssertTrue(ingress.activate(view: view, now: 10))
            capture.begin(view: view, sample: sample(), now: 10)
            var liveVolume: Float = 0.65
            let ticket = try XCTUnwrap(ingress.admit(view: view, now: 11))
            let payload = Capture.Callback(
                ticket: ticket, event: .volumeChanged, reason: nil,
                audio: .init(volume: liveVolume, ports: [.airPlay]))
            liveVolume = 0.1
            // The actor processes this observation later. Geometry belongs to15s;
            // audio remains the immutable callback value received at11s.
            capture.append(
                view: ticket.view, event: payload.event,
                sample: .init(
                    audio: payload.audio, attached: true, bounds: .init(width: 640, height: 44)),
                now: 15, received: ticket.received)
            let record = try XCTUnwrap(capture.records.last)
            XCTAssertEqual(record.sample.volume, 0.65)
            XCTAssertNotEqual(record.sample.volume, liveVolume)
            XCTAssertEqual(record.sample.width, 640)
            XCTAssertEqual(record.receivedMilliseconds, 1_000)
            XCTAssertEqual(record.geometrySampledMilliseconds, 5_000)
            ingress.retire(view: view)
            capture.retire(view: view, sample: sample(), now: 16)
            let count = capture.records.count
            capture.append(
                view: ticket.view, event: payload.event,
                sample: .init(
                    audio: payload.audio, attached: true, bounds: .init(width: 640, height: 44)),
                now: 17, received: ticket.received)
            XCTAssertEqual(capture.records.count, count)
            XCTAssertNil(ingress.admit(view: view, now: 17))
        }

        func testManualArmRequiresBothFlagsCanonicalAppAndNonfixtureContext() {
            let flags = [Capture.argument, Capture.manualArmArgument]
            let bundle = "com.chameleonenterprise.velacanto"
            XCTAssertEqual(Capture.Mode.select(arguments: flags, bundle: bundle), .manual)
            XCTAssertEqual(
                Capture.Mode.select(arguments: [Capture.manualArmArgument], bundle: bundle),
                .disabled)
            XCTAssertEqual(Capture.Mode.select(arguments: flags, bundle: nil), .disabled)
            for foreign in [bundle + ".uitesting", bundle + ".isolationtesting", "another.app"] {
                XCTAssertEqual(Capture.Mode.select(arguments: flags, bundle: foreign), .disabled)
            }
            for fixture in [
                "-foundationTesting", "-foundationDownloadsUITesting",
                "-foundationRootLyricsRetirement", "-foundationHomePerformance",
            ] {
                XCTAssertEqual(
                    Capture.Mode.select(arguments: flags + [fixture], bundle: bundle), .disabled)
            }
            var disabled = Capture.Arming(mode: .disabled)
            XCTAssertFalse(disabled.begin(now: 100, hasCurrentView: true, explicitlyArmed: true))
            XCTAssertNil(disabled.started)
            XCTAssertNil(disabled.ingress)
        }

        func testManualArmAllocatesNoCallbackAdmissionBeforeExplicitViewRequest() {
            var arming = Capture.Arming(mode: .manual)
            let view = UUID()
            XCTAssertFalse(arming.begin(now: 100, hasCurrentView: true, explicitlyArmed: false))
            XCTAssertFalse(arming.begin(now: 200, hasCurrentView: false, explicitlyArmed: true))
            for clock in [-1, Double.nan, Double.infinity] {
                XCTAssertFalse(
                    arming.begin(now: clock, hasCurrentView: true, explicitlyArmed: true))
            }
            for _ in 0..<10_000 {
                XCTAssertNil(arming.ingress?.admit(view: view, now: 300))
            }
            XCTAssertNil(arming.started)
            XCTAssertNil(
                arming.ingress, "No callback ticket or Task can be allocated before manual arming")
            XCTAssertFalse(arming.finished)
            XCTAssertTrue(arming.begin(now: 1_000, hasCurrentView: true, explicitlyArmed: true))
            XCTAssertEqual(arming.started, 1_000)
            XCTAssertEqual(arming.ingress?.state.admitted, 0)
        }

        func testManualArmDeadlineStartsAtArmAndCannotResetAfterReopening() throws {
            var arming = Capture.Arming(mode: .manual)
            XCTAssertFalse(arming.begin(now: 0, hasCurrentView: true, explicitlyArmed: false))
            XCTAssertTrue(arming.begin(now: 1_000, hasCurrentView: true, explicitlyArmed: true))
            let ingress = try XCTUnwrap(arming.ingress)
            let old = UUID()
            let next = UUID()
            XCTAssertTrue(ingress.activate(view: old, now: 1_000))
            XCTAssertNotNil(ingress.admit(view: old, now: 1_001))
            ingress.retire(view: old)
            XCTAssertTrue(ingress.activate(view: next, now: 1_025))
            XCTAssertNil(ingress.admit(view: old, now: 1_026))
            XCTAssertNotNil(ingress.admit(view: next, now: 1_029.999))
            XCTAssertNil(ingress.admit(view: next, now: 1_030))
            XCTAssertEqual(ingress.state.end, .deadline)
            arming.finish(.deadline)
            XCTAssertFalse(arming.begin(now: 2_000, hasCurrentView: true, explicitlyArmed: true))
            XCTAssertEqual(arming.started, 1_000)
            XCTAssertEqual(arming.ingress?.state.admitted, 2)
        }

        func testManualArmIsOneShotForEveryCaptureCompletion() {
            let reasons: [Capture.End] = [
                .deadline, .budget, .callbackBudget, .explicit, .invalidClock,
            ]
            for reason in reasons {
                var arming = Capture.Arming(mode: .manual)
                XCTAssertTrue(arming.begin(now: 10, hasCurrentView: true, explicitlyArmed: true))
                arming.finish(reason)
                XCTAssertTrue(arming.finished)
                XCTAssertEqual(arming.ingress?.state.end, reason)
                XCTAssertFalse(arming.begin(now: 20, hasCurrentView: true, explicitlyArmed: true))
                XCTAssertFalse(arming.ingress?.activate(view: UUID(), now: 20) == true)
                XCTAssertEqual(arming.started, 10)
            }
        }

        func testAutomaticModeKeepsExistingFirstViewStartWithoutManualArm() {
            XCTAssertEqual(
                Capture.Mode.select(arguments: [Capture.argument], bundle: nil), .automatic)
            XCTAssertEqual(
                Capture.Mode.select(arguments: [], bundle: "com.chameleonenterprise.velacanto"),
                .disabled)
            var arming = Capture.Arming(mode: .automatic)
            XCTAssertFalse(arming.begin(now: 10, hasCurrentView: false, explicitlyArmed: false))
            XCTAssertTrue(arming.begin(now: 11, hasCurrentView: true, explicitlyArmed: false))
            XCTAssertEqual(arming.started, 11)
            XCTAssertFalse(arming.begin(now: 12, hasCurrentView: true, explicitlyArmed: false))
        }

        func testManualArmSeedsCurrentOutputAndRetiresOldViewSamples() throws {
            var arming = Capture.Arming(mode: .manual)
            XCTAssertTrue(arming.begin(now: 1_000, hasCurrentView: true, explicitlyArmed: true))
            var capture = Capture(started: try XCTUnwrap(arming.started))
            let ingress = try XCTUnwrap(arming.ingress)
            let old = UUID()
            let next = UUID()
            XCTAssertTrue(ingress.activate(view: old, now: 1_000))
            capture.begin(view: old, sample: sample(0.65, width: 354), now: 1_000)
            let ticket = try XCTUnwrap(ingress.admit(view: old, now: 1_001))
            XCTAssertEqual(capture.records.first?.sample.volume, 0.65)
            XCTAssertEqual(capture.records.first?.sample.routes, [.airPlay])
            XCTAssertEqual(capture.records.first?.sample.width, 354)
            XCTAssertEqual(capture.records.first?.receivedMilliseconds, 0)
            ingress.retire(view: old)
            capture.retire(view: old, sample: sample(0.65), now: 1_002)
            XCTAssertTrue(ingress.activate(view: next, now: 1_003))
            capture.begin(view: next, sample: sample(0.65), now: 1_003)
            let count = capture.records.count
            capture.append(
                view: ticket.view, event: .volumeChanged, sample: sample(0), now: 1_004,
                received: ticket.received)
            XCTAssertEqual(capture.records.count, count)
            XCTAssertNil(ingress.admit(view: old, now: 1_004))
            XCTAssertEqual(capture.currentView, next)
        }

        func testManualTransportAndPublicSessionMarkersShareTheCaptureClock() {
            var capture = Capture(started: 100)
            let view = UUID()
            capture.begin(view: view, sample: sample(0.65), now: 100)
            let events: [Capture.Event] = [
                .pauseRequested, .playRequested, .sessionActive, .sessionInactive,
            ]
            for (offset, event) in events.enumerated() {
                capture.append(
                    view: view, event: event, sample: sample(0.65), now: 101 + Double(offset))
            }
            XCTAssertEqual(capture.records.dropFirst().map(\.event), events)
            XCTAssertEqual(
                capture.records.dropFirst().map(\.receivedMilliseconds),
                [1_000, 2_000, 3_000, 4_000])
            XCTAssertTrue(
                capture.records.allSatisfy { $0.sample.volume == 0.65 && $0.view == view })
            XCTAssertTrue(
                capture.records.allSatisfy {
                    $0.receivedMilliseconds == $0.geometrySampledMilliseconds
                })
        }

        func testManualArmLongestTypedEventPreservesOriginalAggregateLimit() throws {
            let longest = try XCTUnwrap(
                Capture.Event.allCases.max { $0.rawValue.utf8.count < $1.rawValue.utf8.count })
            let ports: [AVAudioSession.Port] =
                [
                    .airPlay, .bluetoothA2DP, .builtInSpeaker, .headphones, .HDMI, .carAudio,
                    .init(rawValue: "never-export-this-route"),
                ] + Array(repeating: .airPlay, count: 10)
            let value = Capture.Sample(
                volume: 0.123456789, ports: ports, attached: true,
                bounds: .init(width: 16_384, height: 16_384))
            var capture = Capture(started: 0)
            let view = UUID()
            capture.begin(view: view, sample: value, now: 29.999)
            for _ in 0..<Capture.maximumRecords {
                capture.append(
                    view: view, event: longest, reason: .configuration, sample: value, now: 29.999)
            }
            XCTAssertEqual(capture.records.count, 96)
            XCTAssertEqual(capture.end, .budget)
            let data = try XCTUnwrap(capture.encoded())
            XCTAssertLessThanOrEqual(data.count, 32 * 1_024)
            XCTAssertFalse(
                try XCTUnwrap(String(data: data, encoding: .utf8)).contains(
                    "never-export-this-route"))
        }

        func testNonmonotonicOrNonfiniteClockFailsClosed() {
            for now in [-1, Double.nan, Double.infinity] {
                var capture = Capture(started: 0)
                capture.begin(view: UUID(), sample: sample(), now: now)
                XCTAssertEqual(capture.end, .invalidClock)
                XCTAssertTrue(capture.records.isEmpty)
            }
            var capture = Capture(started: 0)
            let view = UUID()
            capture.begin(view: view, sample: sample(), now: 2)
            capture.append(view: view, event: .volumeChanged, sample: sample(), now: 1)
            XCTAssertEqual(capture.end, .invalidClock)
            XCTAssertEqual(capture.records.count, 1)
        }
    }
#endif
