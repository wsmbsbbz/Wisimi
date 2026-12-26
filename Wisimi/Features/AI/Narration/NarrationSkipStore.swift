import Darwin
import Foundation
import WisimiCore

actor NarrationSkipStore {
    static let shared = NarrationSkipStore()

    private struct InFlightRun {
        let runID: UUID
        let task: Task<NarrationSkipMap?, Never>
        var waiterIDs: Set<UUID>
        var observers: [UUID: @MainActor @Sendable (Set<Int>) -> Void]
        var latestSkipped: Set<Int>
    }

    private let localWorksDirectory: URL
    private let cachesDirectory: URL
    private let classifier: any NarrationSkipClassifying
    private let endpointProvider: @Sendable () async throws -> AIResolvedEndpoint
    private var memoryCache: [String: NarrationSkipMap] = [:]
    private var inFlight: [String: InFlightRun] = [:]

    init(
        localWorksDirectory: URL = URL.applicationSupportDirectory.appendingPathComponent("LocalWorks", isDirectory: true),
        cachesDirectory: URL = URL.cachesDirectory,
        classifier: any NarrationSkipClassifying = CloudNarrationSkipClassifier(),
        endpointProvider: (@Sendable () async throws -> AIResolvedEndpoint)? = nil
    ) {
        self.localWorksDirectory = localWorksDirectory
        self.cachesDirectory = cachesDirectory
        self.classifier = classifier
        self.endpointProvider = endpointProvider ?? {
            try await MainActor.run { try AIProviderAccountStore.shared.resolvedActiveEndpoint() }
        }
    }

    nonisolated func sidecarURL(fingerprint: String, localWorkID: UUID?) -> URL {
        let safeFingerprint = fingerprint.replacingOccurrences(of: "/", with: "_")
        if let localWorkID {
            return localWorksDirectory
                .appendingPathComponent(localWorkID.uuidString, isDirectory: true)
                .appendingPathComponent("narration-skip", isDirectory: true)
                .appendingPathComponent("\(safeFingerprint).json")
        }
        return cachesDirectory
            .appendingPathComponent("narration-skip", isDirectory: true)
            .appendingPathComponent("\(safeFingerprint).json")
    }

    func cachedMap(
        fingerprint: String,
        localWorkID: UUID?,
        modelID: String
    ) -> NarrationSkipMap? {
        let url = sidecarURL(fingerprint: fingerprint, localWorkID: localWorkID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            memoryCache.removeValue(forKey: url.path)
            return nil
        }

        if let cached = memoryCache[url.path],
           cached.isValid(
               for: fingerprint,
               expectedModelID: modelID,
               expectedPromptVersion: NarrationSkipFingerprint.currentPromptVersion
           ),
           cached.isComplete {
            return cached
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(NarrationSkipMap.self, from: data)
            guard decoded.isValid(
                for: fingerprint,
                expectedModelID: modelID,
                expectedPromptVersion: NarrationSkipFingerprint.currentPromptVersion
            ), decoded.isComplete else {
                memoryCache.removeValue(forKey: url.path)
                return nil
            }
            memoryCache[url.path] = decoded
            return decoded
        } catch {
            memoryCache.removeValue(forKey: url.path)
            DiagnosticLogService.shared.record(
                level: .warning,
                category: "NarrationSkip",
                message: "corruptSidecar file=\(DiagnosticRedactor.shortHash(url.lastPathComponent)) error=\(DiagnosticRedactor.redact(error.localizedDescription))"
            )
            return nil
        }
    }

    func classify(
        narrationLines: [String],
        fingerprint: String,
        localWorkID: UUID?,
        modelID: String,
        prioritizedLineIndex: Int?,
        credentialKey: String = "",
        onBatchComplete: (@MainActor @Sendable (Set<Int>) -> Void)? = nil
    ) async -> NarrationSkipMap? {
        guard !Task.isCancelled else { return nil }

        if let cached = cachedMap(fingerprint: fingerprint, localWorkID: localWorkID, modelID: modelID) {
            if !Task.isCancelled, let onBatchComplete {
                await onBatchComplete(cached.skippedIndices)
            }
            return cached
        }

        let targetURL = sidecarURL(fingerprint: fingerprint, localWorkID: localWorkID)
        let inFlightKey = "\(targetURL.path)|\(credentialKey)"
        let callerID = UUID()
        let runID: UUID
        let task: Task<NarrationSkipMap?, Never>

        var observerRegistered = false
        if var existing = inFlight[inFlightKey] {
            existing.waiterIDs.insert(callerID)
            inFlight[inFlightKey] = existing
            runID = existing.runID
            task = existing.task
            if let onBatchComplete {
                observerRegistered = await attachObserverOrdered(
                    callerID: callerID,
                    runID: runID,
                    inFlightKey: inFlightKey,
                    onBatchComplete: onBatchComplete
                )
            }
        } else {
            let createdRunID = UUID()
            let createdTask = Task<NarrationSkipMap?, Never> { [weak self] in
                guard let self else { return nil }
                return await self.executeClassification(
                    runID: createdRunID,
                    inFlightKey: inFlightKey,
                    targetURL: targetURL,
                    narrationLines: narrationLines,
                    fingerprint: fingerprint,
                    modelID: modelID,
                    prioritizedLineIndex: prioritizedLineIndex
                )
            }
            inFlight[inFlightKey] = InFlightRun(
                runID: createdRunID,
                task: createdTask,
                waiterIDs: [callerID],
                observers: onBatchComplete.map { [callerID: $0] } ?? [:],
                latestSkipped: []
            )
            observerRegistered = onBatchComplete != nil
            runID = createdRunID
            task = createdTask
        }

        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await self.detachWaiter(callerID, runID: runID, for: inFlightKey)
            }
        }
        detachWaiter(callerID, runID: runID, for: inFlightKey)
        if !Task.isCancelled, !observerRegistered, let map = result, let onBatchComplete {
            await onBatchComplete(map.skippedIndices)
        }
        return Task.isCancelled ? nil : result
    }

    private func attachObserverOrdered(
        callerID: UUID,
        runID: UUID,
        inFlightKey: String,
        onBatchComplete: @escaping @MainActor @Sendable (Set<Int>) -> Void
    ) async -> Bool {
        var delivered: Set<Int>?
        while !Task.isCancelled {
            guard var entry = inFlight[inFlightKey], entry.runID == runID else { return false }
            let latest = entry.latestSkipped
            if !latest.isEmpty, latest != delivered {
                delivered = latest
                await onBatchComplete(latest)
                continue
            }
            entry.observers[callerID] = onBatchComplete
            inFlight[inFlightKey] = entry
            return true
        }
        return false
    }

    private func detachWaiter(_ callerID: UUID, runID: UUID, for inFlightKey: String) {
        guard var entry = inFlight[inFlightKey], entry.runID == runID else { return }
        entry.waiterIDs.remove(callerID)
        entry.observers.removeValue(forKey: callerID)
        if entry.waiterIDs.isEmpty {
            inFlight.removeValue(forKey: inFlightKey)
            entry.task.cancel()
        } else {
            inFlight[inFlightKey] = entry
        }
    }

    private func finishInFlight(runID: UUID, inFlightKey: String) {
        if inFlight[inFlightKey]?.runID == runID {
            inFlight.removeValue(forKey: inFlightKey)
        }
    }

    private func notifyObservers(runID: UUID, inFlightKey: String, skipped: Set<Int>) async {
        guard var entry = inFlight[inFlightKey], entry.runID == runID else { return }
        entry.latestSkipped = skipped
        inFlight[inFlightKey] = entry
        let observers = Array(entry.observers.values)
        for observer in observers {
            guard !Task.isCancelled else { return }
            await observer(skipped)
        }
    }

    private func executeClassification(
        runID: UUID,
        inFlightKey: String,
        targetURL: URL,
        narrationLines: [String],
        fingerprint: String,
        modelID: String,
        prioritizedLineIndex: Int?
    ) async -> NarrationSkipMap? {
        defer { finishInFlight(runID: runID, inFlightKey: inFlightKey) }
        guard !Task.isCancelled else { return nil }

        let batches = NarrationSkipFingerprint.batchOrder(
            totalCount: narrationLines.count,
            prioritizedLineIndex: prioritizedLineIndex
        )
        guard !batches.isEmpty else { return nil }

        let endpoint: AIResolvedEndpoint
        do {
            endpoint = try await endpointProvider()
        } catch AISubtitleError.cloudCredentialMissing, AIProviderConfigError.emptyAPIKey, is CancellationError {
            return nil
        } catch {
            DiagnosticLogService.shared.record(
                level: .warning,
                category: "NarrationSkip",
                message: "endpointResolveFailed error=\(DiagnosticRedactor.redact(error.localizedDescription))"
            )
            return nil
        }

        var accumulatedSkipped: Set<Int> = []
        var completedBatches = 0

        for range in batches {
            guard !Task.isCancelled else { return nil }
            let batch = Array(narrationLines[range])
            let contextStart = max(0, range.lowerBound - NarrationSkipFingerprint.contextLineCount)
            let contextLines = Array(narrationLines[contextStart..<range.lowerBound])

            do {
                let localSkipped = try await classifier.classifySkipIndices(
                    batch: batch,
                    contextLines: contextLines,
                    modelID: modelID,
                    endpoint: endpoint
                )
                guard !Task.isCancelled else { return nil }
                for localIndex in localSkipped {
                    accumulatedSkipped.insert(range.lowerBound + localIndex)
                }
                completedBatches += 1
                await notifyObservers(runID: runID, inFlightKey: inFlightKey, skipped: accumulatedSkipped)
            } catch NarrationSkipBatchError.batchFailOpen(let reason) {
                DiagnosticLogService.shared.record(
                    level: .warning,
                    category: "NarrationSkip",
                    message: "batchFailOpen range=\(range.lowerBound)..<\(range.upperBound) reason=\(DiagnosticRedactor.redact(reason))"
                )
                completedBatches += 1
            } catch NarrationSkipBatchError.abortTrack(let reason) {
                DiagnosticLogService.shared.record(
                    level: .warning,
                    category: "NarrationSkip",
                    message: "abortTrack range=\(range.lowerBound)..<\(range.upperBound) reason=\(DiagnosticRedactor.redact(reason))"
                )
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                if Task.isCancelled {
                    return nil
                }
                DiagnosticLogService.shared.record(
                    level: .warning,
                    category: "NarrationSkip",
                    message: "abortTrackUnexpected range=\(range.lowerBound)..<\(range.upperBound) error=\(DiagnosticRedactor.redact(error.localizedDescription))"
                )
                return nil
            }
        }

        guard !Task.isCancelled, completedBatches == batches.count else { return nil }

        let map = NarrationSkipMap(
            contentFingerprint: fingerprint,
            modelID: modelID,
            promptVersion: NarrationSkipFingerprint.currentPromptVersion,
            skippedIndices: accumulatedSkipped,
            completedBatches: completedBatches,
            totalBatches: batches.count
        )

        do {
            try persistAtomically(map, to: targetURL)
            memoryCache[targetURL.path] = map
        } catch {
            DiagnosticLogService.shared.record(
                level: .warning,
                category: "NarrationSkip",
                message: "persistFailed file=\(DiagnosticRedactor.shortHash(targetURL.lastPathComponent)) error=\(DiagnosticRedactor.redact(error.localizedDescription))"
            )
        }

        return map
    }

    private func persistAtomically(_ map: NarrationSkipMap, to targetURL: URL) throws {
        let dir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(map)
        try data.write(to: tempURL)

        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
