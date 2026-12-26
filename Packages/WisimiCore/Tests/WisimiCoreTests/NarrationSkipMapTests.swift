import Foundation
import Testing
@testable import WisimiCore

@Suite("NarrationSkipMap Core")
struct NarrationSkipMapTests {
    @Test func fingerprintChangesOnContentBoundaryModelAndPromptVersion() {
        let base = NarrationSkipFingerprint.compute(
            narrationLines: ["早安", "嗯啊"],
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1
        )
        #expect(base.count == 64)
        #expect(base == NarrationSkipFingerprint.compute(
            narrationLines: ["早安", "嗯啊"],
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1
        ))

        let singleCharEdit = NarrationSkipFingerprint.compute(
            narrationLines: ["早安。", "嗯啊"],
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1
        )
        #expect(singleCharEdit != base)

        let combinedLine = NarrationSkipFingerprint.compute(
            narrationLines: ["a\nb"],
            modelID: "m",
            promptVersion: 1
        )
        let splitLines = NarrationSkipFingerprint.compute(
            narrationLines: ["a", "b"],
            modelID: "m",
            promptVersion: 1
        )
        #expect(combinedLine != splitLines)

        let modelBoundaryA = NarrationSkipFingerprint.compute(
            narrationLines: ["x"],
            modelID: "m1",
            promptVersion: 1
        )
        let modelBoundaryB = NarrationSkipFingerprint.compute(
            narrationLines: ["1x"],
            modelID: "m",
            promptVersion: 1
        )
        #expect(modelBoundaryA != modelBoundaryB)

        let differentModel = NarrationSkipFingerprint.compute(
            narrationLines: ["早安", "嗯啊"],
            modelID: "openai/gpt-4o-mini",
            promptVersion: 1
        )
        #expect(differentModel != base)

        let differentPromptVersion = NarrationSkipFingerprint.compute(
            narrationLines: ["早安", "嗯啊"],
            modelID: "deepseek/deepseek-chat",
            promptVersion: 2
        )
        #expect(differentPromptVersion != base)

        let subtitles = [
            SubtitleLine(start: 0, end: 2, originalText: "おはよう", translatedText: "（轻笑）早安"),
            SubtitleLine(start: 2, end: 4, originalText: "んっ", translatedText: "嗯啊")
        ]
        #expect(NarrationSkipFingerprint.narrationLines(for: subtitles) == ["早安", "嗯啊"])
        #expect(NarrationSkipFingerprint.compute(subtitles: subtitles, modelID: "deepseek/deepseek-chat") == base)
    }

    @Test func responseParseHandlesValidFencedOutOfBoundsAndMalformedInput() throws {
        #expect(NarrationSkipResponse(skip: [0, 2]).skip == [0, 2])
        let plain = try NarrationSkipResponse.parse(from: #"{"skip":[0,2,2]}"#, itemCount: 4)
        #expect(plain == Set([0, 2]))

        let fenced = try NarrationSkipResponse.parse(
            from: "Here is the result:\n```json\n{\"skip\": [1, -1, 4, 999, 3]}\n```\n",
            itemCount: 4
        )
        #expect(fenced == Set([1, 3]))

        let emptyBatch = try NarrationSkipResponse.parse(from: #"{"skip":[0]}"#, itemCount: 0)
        #expect(emptyBatch.isEmpty)

        let emptySkip = try NarrationSkipResponse.parse(from: #"{"skip":[]}"#, itemCount: 5)
        #expect(emptySkip.isEmpty)

        for malformed in [
            "not json",
            "[0, 1]",
            "{}",
            #"{"skip": "0"}"#,
            #"{"skip": ["0"]}"#,
            #"{"skip": null}"#,
            #"{"skip": [0, 1"#,
            "} {"
        ] {
            #expect(throws: (any Error).self) {
                _ = try NarrationSkipResponse.parse(from: malformed, itemCount: 5)
            }
        }
    }

    @Test func highSkipRatioThresholdBehavior() {
        #expect(!NarrationSkipResponse.isHighSkipRatio(skippedCount: 0, itemCount: 0))
        #expect(!NarrationSkipResponse.isHighSkipRatio(skippedCount: 1, itemCount: 0))
        #expect(!NarrationSkipResponse.isHighSkipRatio(skippedCount: 85, itemCount: 100))
        #expect(NarrationSkipResponse.isHighSkipRatio(skippedCount: 86, itemCount: 100))
        #expect(!NarrationSkipResponse.isHighSkipRatio(skippedCount: 5, itemCount: 10, threshold: 0.5))
        #expect(NarrationSkipResponse.isHighSkipRatio(skippedCount: 6, itemCount: 10, threshold: 0.5))
    }

    @Test func skipMapValidityCompletionAndCodableRoundTrip() throws {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let complete = NarrationSkipMap(
            contentFingerprint: "abc123",
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1,
            skippedIndices: [1, 4, 9],
            completedBatches: 2,
            totalBatches: 2,
            createdAt: timestamp
        )
        #expect(complete.isComplete)
        #expect(complete.isValid(for: "abc123", expectedModelID: "deepseek/deepseek-chat", expectedPromptVersion: 1))
        #expect(!complete.isValid(for: "other", expectedModelID: "deepseek/deepseek-chat", expectedPromptVersion: 1))
        #expect(!complete.isValid(for: "abc123", expectedModelID: "other-model", expectedPromptVersion: 1))
        #expect(!complete.isValid(for: "abc123", expectedModelID: "deepseek/deepseek-chat", expectedPromptVersion: 2))

        let wrongSchema = NarrationSkipMap(
            schemaVersion: 2,
            contentFingerprint: "abc123",
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1,
            skippedIndices: [1],
            completedBatches: 1,
            totalBatches: 1,
            createdAt: timestamp
        )
        #expect(!wrongSchema.isValid(for: "abc123", expectedModelID: "deepseek/deepseek-chat", expectedPromptVersion: 1))

        let partial = NarrationSkipMap(
            contentFingerprint: "abc123",
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1,
            skippedIndices: [1],
            completedBatches: 1,
            totalBatches: 2,
            createdAt: timestamp
        )
        #expect(!partial.isComplete)

        let zeroBatches = NarrationSkipMap(
            contentFingerprint: "abc123",
            modelID: "deepseek/deepseek-chat",
            promptVersion: 1,
            skippedIndices: [],
            completedBatches: 0,
            totalBatches: 0,
            createdAt: timestamp
        )
        #expect(!zeroBatches.isComplete)

        let encoded = try JSONEncoder().encode(complete)
        let decoded = try JSONDecoder().decode(NarrationSkipMap.self, from: encoded)
        #expect(decoded == complete)
    }

    @Test func batchOrderHandlesEmptySingleMultiAndPrioritizedIndices() {
        #expect(NarrationSkipFingerprint.batchOrder(totalCount: 0, prioritizedLineIndex: nil).isEmpty)
        #expect(NarrationSkipFingerprint.batchOrder(totalCount: 10, batchSize: 0, prioritizedLineIndex: 0).isEmpty)

        #expect(NarrationSkipFingerprint.batchOrder(totalCount: 40, batchSize: 100, prioritizedLineIndex: 20) == [0..<40])

        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: nil)
                == [0..<100, 100..<200, 200..<250]
        )
        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: 50)
                == [0..<100, 100..<200, 200..<250]
        )
        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: 150)
                == [100..<200, 0..<100, 200..<250]
        )
        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: 249)
                == [200..<250, 0..<100, 100..<200]
        )
        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: -1)
                == [0..<100, 100..<200, 200..<250]
        )
        #expect(
            NarrationSkipFingerprint.batchOrder(totalCount: 250, batchSize: 100, prioritizedLineIndex: 250)
                == [0..<100, 100..<200, 200..<250]
        )
    }
}
