import CryptoKit
import Foundation

public actor FolderSyncTransport: SyncTransport {
    public nonisolated let identifier: String

    private let rootURL: URL
    private let manifest: FolderSyncManifest
    private let currentDeviceID: String
    private let currentDeviceDirectoryName: String
    private let headAuthenticationKey: SymmetricKey?
    private let publicationCodec: EncryptedEnvelopeCodec?
    private let segmentDataReader: @Sendable (URL, Int) throws -> Data
    private let segmentReadExecutor: FolderSegmentReadExecutor
    private let readParallelism: @Sendable () -> Int
    private var readThrottle = FolderReadThrottle()
    private var segmentInventories: [String: FolderSegmentInventory] = [:]
    private var cachedSegmentFileCount = 0
    /// Conversation identifiers already read from this Mac's own publication
    /// markers, keyed by marker file name. Markers are immutable.
    private var resolvedPublications: [String: String] = [:]
    /// Damaged publications that no file can identify. They are always kept,
    /// and they must not hold back the rest of the maintenance.
    private var unidentifiablePublications = Set<String>()
    /// Until every active Mac is known to read compact segments, publish the
    /// format that all releases understand.
    private var peers = SyncPeerCapabilities(outdatedDeviceNames: [""])
    internal private(set) var inventoryEnumerationCount = 0
    /// What this Mac already published, reused while both folders are
    /// provably unchanged. Listing tens of thousands of files for every batch
    /// used to dominate the time of an upload.
    private var ownPublications: FolderOwnPublications?
    internal private(set) var ownPublicationListingCount = 0

    public init(
        rootURL: URL,
        manifest: FolderSyncManifest,
        currentDeviceID: String,
        keyData: Data? = nil
    ) {
        self.rootURL = rootURL
        self.manifest = manifest
        self.currentDeviceID = currentDeviceID
        currentDeviceDirectoryName = FolderSyncFileSystem.deviceDirectoryName(currentDeviceID)
        headAuthenticationKey = keyData.map(SymmetricKey.init(data:))
        publicationCodec = keyData.flatMap { try? EncryptedEnvelopeCodec(keyData: $0) }
        segmentDataReader = { url, maximumByteCount in
            try FolderSyncFileSystem.readImmutableData(
                at: url,
                maximumByteCount: maximumByteCount
            )
        }
        segmentReadExecutor = FolderSegmentReadExecutor(
            maximumConcurrentReads: FolderSyncLimits.maximumConcurrentSegmentReads,
            timeout: FolderSyncLimits.segmentReadTimeout
        )
        readParallelism = {
            FolderReadPolicy.maximumConcurrentReads(
                thermalState: ProcessInfo.processInfo.thermalState,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                processorCount: ProcessInfo.processInfo.activeProcessorCount
            )
        }
        identifier = Self.identifier(for: manifest)
    }

    init(
        rootURL: URL,
        manifest: FolderSyncManifest,
        currentDeviceID: String,
        keyData: Data? = nil,
        segmentReadTimeout: TimeInterval = FolderSyncLimits.segmentReadTimeout,
        maximumConcurrentReads: Int = 4,
        readParallelism: @escaping @Sendable () -> Int = { 4 },
        segmentDataReader: @escaping @Sendable (URL, Int) throws -> Data
    ) {
        self.rootURL = rootURL
        self.manifest = manifest
        self.currentDeviceID = currentDeviceID
        currentDeviceDirectoryName = FolderSyncFileSystem.deviceDirectoryName(currentDeviceID)
        headAuthenticationKey = keyData.map(SymmetricKey.init(data:))
        publicationCodec = keyData.flatMap { try? EncryptedEnvelopeCodec(keyData: $0) }
        self.segmentDataReader = segmentDataReader
        self.readParallelism = { max(1, min(maximumConcurrentReads, readParallelism())) }
        segmentReadExecutor = FolderSegmentReadExecutor(
            maximumConcurrentReads: maximumConcurrentReads,
            timeout: segmentReadTimeout
        )
        identifier = Self.identifier(for: manifest)
    }

    public static func identifier(for manifest: FolderSyncManifest) -> String {
        "folder-v1:\(manifest.syncSpaceID)"
    }

    public func updatePeerCapabilities(_ capabilities: SyncPeerCapabilities) async {
        peers = capabilities
    }

    private var publishesCompactSegments: Bool {
        peers.supportsCompactStorage && publicationCodec != nil && headAuthenticationKey != nil
    }

    public func push(_ envelopes: [SyncEnvelope]) async throws {
        guard !envelopes.isEmpty else { return }
        try validateConfiguredSpace()

        // Validate the complete logical upload before publishing its first
        // immutable segment. A malformed or foreign-origin envelope must not
        // leave a partially accepted prefix behind.
        for envelope in envelopes {
            try SyncEnvelopeLimits.validate(envelope)
            guard envelope.originDeviceID == currentDeviceID else {
                throw ThreadlineError.invalidPayload(
                    "A device can publish only envelopes created by its own Threadline installation."
                )
            }
        }

        let segmentsURL = try currentSegmentsURL()
        let batches = try SyncEnvelopeBatcher.batches(
            envelopes,
            maximumCount: 100,
            maximumBytes: SyncEnvelopeLimits.maximumTransportBatchBytes
        )
        // One coordinated append avoids re-enumerating a large device
        // namespace once for every logical transport batch.
        try Task.checkCancellation()
        try append(batches.flatMap { $0 }, to: segmentsURL)
        segmentInventories.removeAll()
        cachedSegmentFileCount = 0
    }

    public func pull(since cursor: SyncCursor) async throws -> SyncPullResult {
        try await pull(since: cursor) { _ in }
    }

    public func pull(
        since cursor: SyncCursor,
        onProgress: @escaping @Sendable (SyncTransportProgress) async -> Void
    ) async throws -> SyncPullResult {
        try validateConfiguredSpace()
        var folderCursor = try decodeCursor(cursor.token)
        await onProgress(SyncTransportProgress(activity: .enumerating, completedItemCount: 0))
        let devicesURL = rootURL.appendingPathComponent("devices", isDirectory: true)
        guard FileManager.default.fileExists(atPath: devicesURL.path) else {
            await onProgress(SyncTransportProgress(
                activity: .reading,
                completedItemCount: 0,
                totalItemCount: 0,
                completedByteCount: 0,
                totalByteCount: 0
            ))
            return SyncPullResult(
                envelopes: [],
                cursor: try encodedCursor(folderCursor, updatedAt: Date()),
                remainingItemCount: 0,
                remainingByteCount: 0
            )
        }

        let inventory = try pendingInventory(
            at: devicesURL,
            watermarks: folderCursor.watermarks,
            knownSegmentModificationDates: folderCursor.segmentModificationDates,
            forceFullScan: folderCursor.requiresFullInventory(at: Date())
        )
        folderCursor.segmentModificationDates.merge(inventory.segmentModificationDates) { _, latest in latest }
        if inventory.performedFullScan {
            folderCursor.lastFullInventoryAt = Date()
        }
        await onProgress(SyncTransportProgress(
            activity: .reading,
            completedItemCount: 0,
            totalItemCount: inventory.itemCount,
            completedByteCount: 0,
            totalByteCount: inventory.byteCount
        ))

        var pulled: [SyncEnvelope] = []
        var pulledPayloadBytes = 0
        var completedItemCount = 0
        var completedByteCount: Int64 = 0
        var reachedBatchLimit = false
        var lastProgressAt = ContinuousClock.now

        for device in inventory.devices {
            if reachedBatchLimit { break }
            var deviceBlocked = false
            var chunkStart = 0
            while chunkStart < device.sequences.count, !deviceBlocked, !reachedBatchLimit {
                try Task.checkCancellation()
                let parallelism = readThrottle.parallelism(
                    allowed: max(1, min(FolderSyncLimits.maximumConcurrentSegmentReads, readParallelism()))
                )
                var chunkEnd = chunkStart
                var readBytes: Int64 = 0
                let window = parallelism == 1 ? 1 : min(
                    FolderSyncLimits.maximumReadWindowSequences,
                    // Reading past the batch limits would be thrown away.
                    max(parallelism, FolderSyncLimits.maximumSegmentsPerPull - pulled.count)
                )
                let windowBytes = min(
                    FolderReadPolicy.maximumReadWindowBytes,
                    Int64(SyncEnvelopeLimits.maximumPullBatchBytes - pulledPayloadBytes)
                )
                while chunkEnd < device.sequences.count, chunkEnd - chunkStart < window {
                    let bytes = device.sequences[chunkEnd].byteCount
                    if chunkEnd > chunkStart,
                       bytes > windowBytes - readBytes { break }
                    readBytes += bytes
                    chunkEnd += 1
                }
                let outcomes = await decodeConcurrently(
                    Array(device.sequences[chunkStart..<chunkEnd]),
                    deviceHash: device.deviceHash,
                    parallelism: parallelism
                )
                readThrottle.record(outcomes, parallelism: parallelism)
                for (sequence, outcome) in zip(
                    device.sequences[chunkStart..<chunkEnd],
                    outcomes
                ) {
                    try Task.checkCancellation()
                    switch outcome {
                    case .cancelled:
                        throw CancellationError()
                    case .transientFailure:
                        // File Provider can temporarily withhold placeholder
                        // contents. Never advance this device watermark for an
                        // I/O failure, even if later sequence names are visible.
                        deviceBlocked = true
                    case .decoded(let envelopes, let payloadByteCount):
                        let wouldExceedCount = pulled.count + envelopes.count
                            > FolderSyncLimits.maximumSegmentsPerPull
                        let (prospectivePayloadBytes, byteOverflow) = pulledPayloadBytes
                            .addingReportingOverflow(payloadByteCount)
                        let wouldExceedBytes = byteOverflow
                            || prospectivePayloadBytes > SyncEnvelopeLimits.maximumPullBatchBytes
                        if (wouldExceedCount || wouldExceedBytes), !pulled.isEmpty {
                            reachedBatchLimit = true
                            break
                        }
                        guard !wouldExceedCount, !wouldExceedBytes else {
                            throw ThreadlineError.invalidPayload(
                                "A single folder sync sequence exceeds the safe pull batch limits."
                            )
                        }

                        pulled.append(contentsOf: envelopes)
                        pulledPayloadBytes = prospectivePayloadBytes
                        folderCursor.watermarks[device.deviceHash] = sequence.sequence
                        completedItemCount += sequence.itemCount
                        completedByteCount = try Self.addingExact(
                            completedByteCount,
                            sequence.byteCount,
                            message: "The folder sync progress byte count overflowed."
                        )
                        if completedItemCount.isMultiple(of: 16)
                            || lastProgressAt.duration(to: .now) >= .milliseconds(100) {
                            await onProgress(SyncTransportProgress(
                                activity: .reading,
                                completedItemCount: completedItemCount,
                                totalItemCount: inventory.itemCount,
                                completedByteCount: completedByteCount,
                                totalByteCount: inventory.byteCount
                            ))
                            lastProgressAt = .now
                        }
                    }
                    if deviceBlocked || reachedBatchLimit { break }
                }
                chunkStart = chunkEnd
            }
        }

        await onProgress(SyncTransportProgress(
            activity: .reading,
            completedItemCount: completedItemCount,
            totalItemCount: inventory.itemCount,
            completedByteCount: completedByteCount,
            totalByteCount: inventory.byteCount
        ))
        return SyncPullResult(
            envelopes: pulled,
            cursor: try encodedCursor(folderCursor, updatedAt: Date()),
            remainingItemCount: inventory.itemCount - completedItemCount,
            remainingByteCount: inventory.byteCount - completedByteCount
        )
    }

    public func healthCheck() async -> Bool {
        do {
            try validateConfiguredSpace()
            let values = try rootURL.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey, .isWritableKey,
            ])
            return values.isDirectory == true
                && values.isSymbolicLink != true
                && values.isWritable == true
        } catch {
            return false
        }
    }

    private func validateConfiguredSpace() throws {
        try manifest.validateStructure()
        try FolderSyncFileSystem.validateIdentifier(currentDeviceID, label: "device")
        let diskManifest = try FolderSyncManifest.load(from: rootURL, keyData: nil)
        guard diskManifest == manifest else {
            throw ThreadlineError.encryption(
                "The selected folder no longer matches the configured Threadline sync space."
            )
        }
        try FolderSyncFileSystem.ensureDirectory(rootURL)
    }

    private func currentSegmentsURL() throws -> URL {
        let devicesURL = rootURL.appendingPathComponent("devices", isDirectory: true)
        let deviceURL = devicesURL.appendingPathComponent(
            currentDeviceDirectoryName,
            isDirectory: true
        )
        let segmentsURL = deviceURL.appendingPathComponent("segments", isDirectory: true)
        try FolderSyncFileSystem.ensureDirectory(devicesURL)
        try FolderSyncFileSystem.ensureDirectory(deviceURL)
        try FolderSyncFileSystem.ensureDirectory(segmentsURL)
        return segmentsURL
    }

    private func append(_ envelopes: [SyncEnvelope], to segmentsURL: URL) throws {
        let deviceURL = segmentsURL.deletingLastPathComponent()
        let publicationsURL = deviceURL.appendingPathComponent("published", isDirectory: true)
        try FolderSyncFileSystem.ensureDirectory(publicationsURL)
        var operationError: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: deviceURL,
            options: [.forMerging],
            error: &coordinationError
        ) { coordinatedDeviceURL in
            do {
                let coordinatedURL = coordinatedDeviceURL.appendingPathComponent(
                    "segments",
                    isDirectory: true
                )
                let coordinatedPublicationsURL = coordinatedDeviceURL.appendingPathComponent(
                    "published",
                    isDirectory: true
                )
                var own = try loadOwnPublications(
                    segmentsURL: coordinatedURL,
                    publicationsURL: coordinatedPublicationsURL
                )
                // Kept again only after every write below succeeded.
                ownPublications = nil
                let retired = try retiredSequences(
                    at: coordinatedDeviceURL,
                    deviceHash: currentDeviceDirectoryName
                )
                let container: FolderSegmentContainer = publishesCompactSegments ? .compact : .json
                let format: EncryptedEnvelopeCodec.Format = publishesCompactSegments ? .compressed : .uncompressed
                // Sequences are never reused, including those already removed.
                var sequence = max(retired.ranges.last?.upperBound ?? 0, own.maximumSequence)

                var latestSegmentName: String?
                for envelope in envelopes {
                    let envelopeHash = FolderSyncFileSystem.sha256(Data(envelope.id.utf8))
                    // A retired publication no longer proves that its content
                    // is available, so it must not suppress a new upload.
                    let existingMarkers = (own.markerNamesByEnvelopeHash[envelopeHash] ?? [])
                        .filter { name in Self.publicationSequence(from: name).map { !retired.contains($0) } ?? true }
                        .sorted()
                        .map { coordinatedPublicationsURL.appendingPathComponent($0) }
                    var publications: [(container: FolderSegmentContainer?, marker: FolderPublicationMarker)] = []
                    for url in existingMarkers {
                        let marker = try Self.readPublicationMarker(at: url)
                        try Self.validate(marker, fileName: url.lastPathComponent, envelope: envelope)
                        publications.append((.matching(fileName: marker.segmentFileName), marker))
                    }
                    // Rewriting an old snapshot in the compact container briefly
                    // leaves one publication per container. Two in the same
                    // container still mean competing writers.
                    if Set(publications.map(\.container)).count != publications.count {
                        throw ThreadlineError.invalidPayload(
                            "A folder sync envelope has competing publication markers."
                        )
                    }
                    let published = publications.first { $0.container == .compact }
                        ?? (container == .compact ? nil : publications.first)
                    if let published {
                        try verifyExistingPublication(
                            published.marker,
                            envelope: envelope,
                            segmentsURL: coordinatedURL
                        )
                        continue
                    }

                    let (next, overflow) = sequence.addingReportingOverflow(1)
                    guard !overflow, next > 0 else {
                        throw ThreadlineError.invalidPayload(
                            "The device segment sequence is exhausted."
                        )
                    }
                    sequence = next
                    let segmentData = try container.encode(
                        sequence: sequence,
                        writerDeviceHash: currentDeviceDirectoryName,
                        envelope: try publicationCodec?.transcode(envelope, to: format) ?? envelope
                    )
                    guard segmentData.count <= FolderSyncLimits.maximumSegmentBytes else {
                        throw ThreadlineError.invalidPayload(
                            "A folder sync segment exceeds its safe encoded size limit."
                        )
                    }
                    let segmentHash = FolderSyncFileSystem.sha256(segmentData)
                    let segmentName = Self.segmentFileName(
                        sequence: sequence,
                        contentHash: segmentHash,
                        container: container
                    )
                    let marker = FolderPublicationMarker(
                        version: 1,
                        sequence: sequence,
                        envelopeID: envelope.id,
                        envelopeHash: envelopeHash,
                        segmentFileName: segmentName,
                        segmentHash: segmentHash
                    )
                    let markerData = try FolderSyncFileSystem.encoder.encode(marker)
                    guard markerData.count <= FolderSyncLimits.maximumPublicationMarkerBytes else {
                        throw ThreadlineError.invalidPayload(
                            "A folder sync publication marker exceeds its safe size limit."
                        )
                    }
                    let markerName = Self.publicationFileName(
                        sequence: sequence,
                        envelopeHash: envelopeHash
                    )
                    try FolderSyncFileSystem.publishDataWithoutReplacing(
                        markerData,
                        to: coordinatedPublicationsURL.appendingPathComponent(markerName)
                    )
                    try FolderSyncFileSystem.publishDataWithoutReplacing(
                        segmentData,
                        to: coordinatedURL.appendingPathComponent(segmentName)
                    )
                    latestSegmentName = segmentName
                    own.record(sequence: sequence, envelopeHash: envelopeHash, markerName: markerName)
                }

                // This is an advisory index, not a source of truth. Pull
                // validates immutable segments and falls back to a full scan
                // if the head is absent, malformed, stale, or periodically
                // to cover File Provider ordering delays.
                if let latestSegmentName, let headAuthenticationKey {
                    let unsignedHead = FolderDeviceHead.Unsigned(
                        version: 1,
                        maximumSequence: sequence,
                        latestSegmentFileName: latestSegmentName
                    )
                    let head = FolderDeviceHead(
                        unsigned: unsignedHead,
                        authenticationCode: headAuthenticationCode(
                            for: unsignedHead,
                            deviceHash: currentDeviceDirectoryName,
                            key: headAuthenticationKey
                        )
                    )
                    let headData = try FolderSyncFileSystem.encoder.encode(head)
                    guard headData.count <= FolderSyncLimits.maximumDeviceHeadBytes else {
                        throw ThreadlineError.invalidPayload("A folder sync device head exceeds its safe size limit.")
                    }
                    try FolderSyncFileSystem.writeDataAtomically(
                        headData,
                        to: coordinatedDeviceURL.appendingPathComponent("head.tlhead"),
                        replaceExisting: true
                    )
                }
                ownPublications = own.confirmed(
                    segments: FolderDirectoryStamp(coordinatedURL),
                    publications: FolderDirectoryStamp(coordinatedPublicationsURL)
                )
            } catch {
                operationError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let operationError { throw operationError }
    }

    private func loadOwnPublications(
        segmentsURL: URL,
        publicationsURL: URL
    ) throws -> FolderOwnPublications {
        // Stamps are taken first: a change during the listing then differs
        // from the stamp and forces a new listing next time.
        let segmentsStamp = FolderDirectoryStamp(segmentsURL)
        let publicationsStamp = FolderDirectoryStamp(publicationsURL)
        if let ownPublications,
           segmentsStamp != nil, publicationsStamp != nil,
           ownPublications.segmentsStamp == segmentsStamp,
           ownPublications.publicationsStamp == publicationsStamp {
            return ownPublications
        }
        ownPublicationListingCount += 1
        let segments = try FileManager.default.contentsOfDirectory(
            at: segmentsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        let publications = try FileManager.default.contentsOfDirectory(
            at: publicationsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        var own = FolderOwnPublications(
            segmentsStamp: segmentsStamp,
            publicationsStamp: publicationsStamp,
            segmentCount: segments.count,
            publicationCount: publications.count
        )
        for segment in segments {
            own.maximumSequence = max(own.maximumSequence, Self.sequence(from: segment.lastPathComponent) ?? 0)
        }
        for publication in publications {
            let name = publication.lastPathComponent
            guard let sequence = Self.publicationSequence(from: name),
                  let envelopeHash = Self.publicationEnvelopeHash(from: name) else { continue }
            own.maximumSequence = max(own.maximumSequence, sequence)
            own.markerNamesByEnvelopeHash[envelopeHash, default: []].append(name)
        }
        guard own.segmentCount <= FolderSyncLimits.maximumSegmentFilesPerDevice else {
            throw ThreadlineError.invalidPayload("A device folder exceeds the safe segment-count limit.")
        }
        guard own.publicationCount <= FolderSyncLimits.maximumSegmentFilesPerDevice else {
            throw ThreadlineError.invalidPayload("A device folder exceeds the safe publication-count limit.")
        }
        return own
    }

    private func verifyExistingPublication(
        _ marker: FolderPublicationMarker,
        envelope: SyncEnvelope,
        segmentsURL: URL
    ) throws {
        let segmentURL = segmentsURL.appendingPathComponent(marker.segmentFileName)
        guard FileManager.default.fileExists(atPath: segmentURL.path) else {
            throw ThreadlineError.invalidPayload(
                "A previously published item cannot be verified. Make the original sync file available on this Mac, then retry. Do not delete the sync folder or conversation histories."
            )
        }

        let existingData: Data
        do {
            existingData = try Self.readLocalFile(
                at: segmentURL,
                maximumByteCount: FolderSyncLimits.maximumSegmentBytes
            )
        } catch {
            throw ThreadlineError.invalidPayload(
                "A previously published item cannot be verified. Make the original sync file available on this Mac, then retry. Do not delete the sync folder or conversation histories."
            )
        }
        guard FolderSyncFileSystem.sha256(existingData) == marker.segmentHash else {
            throw ThreadlineError.invalidPayload(
                "The previously published item failed its integrity check. Keep both libraries and restore the original sync file before retrying."
            )
        }

        let publishedSegment: FolderEnvelopeSegment
        do {
            guard let container = FolderSegmentContainer.matching(fileName: marker.segmentFileName) else {
                throw ThreadlineError.invalidPayload("Invalid published segment")
            }
            publishedSegment = try container.decode(existingData)
            guard publishedSegment.sequence == marker.sequence,
                  publishedSegment.writerDeviceHash == currentDeviceDirectoryName,
                  publishedSegment.envelope.id == marker.envelopeID else {
                throw ThreadlineError.invalidPayload("Invalid published segment")
            }
            try SyncEnvelopeLimits.validate(publishedSegment.envelope)
        } catch {
            throw ThreadlineError.invalidPayload(
                "The previously published item failed its integrity check. Keep both libraries and restore the original sync file before retrying."
            )
        }

        if publishedSegment.envelope == envelope { return }
        guard let publicationCodec else {
            throw ThreadlineError.invalidPayload(
                "A previously published item cannot be verified. Make the original sync file available on this Mac, then retry. Do not delete the sync folder or conversation histories."
            )
        }
        do {
            let publishedConversation = try publicationCodec.open(publishedSegment.envelope)
            let candidateConversation = try publicationCodec.open(envelope)
            guard publishedConversation == candidateConversation else {
                throw ThreadlineError.invalidPayload("Different conversation data")
            }
        } catch {
            throw ThreadlineError.invalidPayload(
                "The previously published item contains different conversation data. Keep both libraries and resolve the source-device conflict before retrying."
            )
        }
    }

    private func validatedDeviceDirectories(at devicesURL: URL) throws -> [URL] {
        let entries = try FolderSyncFileSystem.directoryContents(at: devicesURL)
        var devices: [URL] = []
        for entry in entries {
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw ThreadlineError.invalidPayload(
                    "A symbolic link is not allowed in the folder sync device index."
                )
            }
            guard values.isDirectory == true else { continue }
            guard Self.isLowercaseHash(entry.lastPathComponent) else { continue }
            devices.append(entry)
            guard devices.count <= FolderSyncLimits.maximumDeviceNamespaces else {
                throw ThreadlineError.invalidPayload(
                    "The folder sync space exceeds its safe device limit."
                )
            }
        }
        return devices.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func pendingInventory(
        at devicesURL: URL,
        watermarks: [String: Int64],
        knownSegmentModificationDates: [String: Date],
        forceFullScan: Bool
    ) throws -> FolderPendingInventory {
        var devices: [FolderPendingDevice] = []
        var itemCount = 0
        var byteCount: Int64 = 0
        var segmentModificationDates: [String: Date] = [:]

        var performedFullScan = forceFullScan
        for deviceURL in try validatedDeviceDirectories(at: devicesURL) {
            try Task.checkCancellation()
            let deviceHash = deviceURL.lastPathComponent
            let segmentsURL = deviceURL.appendingPathComponent("segments", isDirectory: true)
            guard FileManager.default.fileExists(atPath: segmentsURL.path) else { continue }
            let segmentModificationDate = try segmentsURL.resourceValues(
                forKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
            )
            guard segmentModificationDate.isDirectory == true,
                  segmentModificationDate.isSymbolicLink != true else {
                throw ThreadlineError.invalidPayload("A folder sync segment directory is unsafe.")
            }
            let currentModificationDate = segmentModificationDate.contentModificationDate
            if let date = currentModificationDate {
                segmentModificationDates[deviceHash] = date
            }
            let head = forceFullScan ? nil : try advisoryHead(at: deviceURL, deviceHash: deviceHash)
            if let head,
               (watermarks[deviceHash] ?? 0) >= head.maximumSequence,
               knownSegmentModificationDates[deviceHash] == currentModificationDate {
                // A valid head proves only that there is no *known* later
                // segment. The timed full inventory below handles a delayed
                // head publication safely.
                continue
            } else if !forceFullScan {
                // A legacy, malformed, or behind head is intentionally
                // handled by the established complete inventory path.
                performedFullScan = true
            }
            let grouped: [Int64: [FolderPendingCandidate]]
            if !forceFullScan,
               let cached = segmentInventories[deviceHash],
               cached.modificationDate == currentModificationDate,
               // Cloud providers can add downloaded files without touching the
               // folder's date. A list that lacks the announced segment is old.
               head.map({ cached.sequences[$0.maximumSequence] != nil }) ?? true {
                grouped = cached.sequences
            } else {
                grouped = try segmentFilesBySequence(at: segmentsURL)
                if let previous = segmentInventories.removeValue(forKey: deviceHash) {
                    cachedSegmentFileCount -= previous.fileCount
                }
                let fileCount = grouped.values.reduce(0) { $0 + $1.count }
                if let date = currentModificationDate,
                   fileCount <= FolderReadPolicy.maximumCachedSegmentFiles {
                    if cachedSegmentFileCount + fileCount > FolderReadPolicy.maximumCachedSegmentFiles {
                        segmentInventories.removeAll()
                        cachedSegmentFileCount = 0
                    }
                    segmentInventories[deviceHash] = FolderSegmentInventory(
                        modificationDate: date, sequences: grouped, fileCount: fileCount
                    )
                    cachedSegmentFileCount += fileCount
                }
            }
            // A damaged or not yet authenticated index is treated as absent.
            // The reader then waits at the gap instead of skipping content.
            let retired = (try? retiredSequences(at: deviceURL, deviceHash: deviceHash)) ?? FolderSequenceRanges()
            var sequence = (watermarks[deviceHash] ?? 0) + 1
            var pendingSequences: [FolderPendingSequence] = []
            while true {
                // The newest version of a conversation is never retired, so a
                // retired range is always followed by the live segment that
                // supersedes it and carries the watermark forward.
                if let range = retired.range(containing: sequence) {
                    sequence = range.upperBound + 1
                    continue
                }
                guard let candidates = grouped[sequence] else { break }
                let sorted = candidates.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
                let sequenceByteCount = try sorted.reduce(Int64(0)) { partial, candidate in
                    try Self.addingExact(
                        partial,
                        candidate.byteCount,
                        message: "A folder sync sequence byte count overflowed."
                    )
                }
                let sequenceItemCount = sorted.count
                    > FolderSyncLimits.maximumDuplicateSegmentsPerSequence ? 1 : sorted.count
                pendingSequences.append(FolderPendingSequence(
                    sequence: sequence,
                    candidates: sorted,
                    itemCount: sequenceItemCount,
                    byteCount: sequenceByteCount
                ))
                itemCount = try Self.addingExact(
                    itemCount,
                    sequenceItemCount,
                    message: "The folder sync pending item count overflowed."
                )
                byteCount = try Self.addingExact(
                    byteCount,
                    sequenceByteCount,
                    message: "The folder sync pending byte count overflowed."
                )
                sequence += 1
            }
            if !pendingSequences.isEmpty {
                devices.append(FolderPendingDevice(
                    deviceHash: deviceHash,
                    sequences: pendingSequences
                ))
            }
        }
        return FolderPendingInventory(
            devices: devices,
            itemCount: itemCount,
            byteCount: byteCount,
            performedFullScan: performedFullScan,
            segmentModificationDates: segmentModificationDates
        )
    }

    private func retiredSequences(at deviceURL: URL, deviceHash: String) throws -> FolderSequenceRanges {
        guard let headAuthenticationKey else { return FolderSequenceRanges() }
        return try FolderCompactionIndex.load(
            from: deviceURL,
            deviceHash: deviceHash,
            syncSpaceID: manifest.syncSpaceID,
            key: headAuthenticationKey
        )
    }

    // MARK: - Storage maintenance

    public func storageUsage() async throws -> SyncStorageUsage? {
        try validateConfiguredSpace()
        var usage = SyncStorageUsage()
        let devicesURL = rootURL.appendingPathComponent("devices", isDirectory: true)
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return usage }
        for deviceURL in try validatedDeviceDirectories(at: devicesURL) {
            for folder in ["segments", "published", FolderTranscriptMirror.directoryName] {
                try Task.checkCancellation()
                let url = deviceURL.appendingPathComponent(folder, isDirectory: true)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                for entry in try FolderSyncFileSystem.directoryContents(at: url) {
                    let size = Int64(try entry.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    usage.totalByteCount += size
                    usage.fileCount += 1
                    if FolderSegmentContainer.matching(fileName: entry.lastPathComponent) == .json {
                        usage.uncompressedByteCount += size
                    }
                }
            }
        }
        return usage
    }

    /// Removes versions of this Mac's conversations that a newer published
    /// version already replaces. Work is bounded, resumable, and limited to the
    /// namespace this device owns.
    ///
    /// - Parameter knownPublications: conversation identifiers by envelope
    ///   identifier, taken from local delivery receipts. Anything missing is
    ///   read from the published markers, up to `maximumMarkerReads`.
    public func compactOwnHistory(
        knownPublications: [String: String],
        maximumMarkerReads: Int,
        maximumRemovals: Int
    ) async throws -> SyncStorageCompaction? {
        try validateConfiguredSpace()
        var result = SyncStorageCompaction()
        guard publishesCompactSegments, let key = headAuthenticationKey else {
            result.outdatedDeviceNames = peers.outdatedDeviceNames
            return result
        }
        let segmentsURL = try currentSegmentsURL()
        let deviceURL = segmentsURL.deletingLastPathComponent()
        let publicationsURL = deviceURL.appendingPathComponent("published", isDirectory: true)
        guard FileManager.default.fileExists(atPath: publicationsURL.path) else { return result }

        var retired = try retiredSequences(at: deviceURL, deviceHash: currentDeviceDirectoryName)
        var segments: [Int64: URL] = [:]
        var ambiguousSequences = Set<Int64>()
        for url in try FolderSyncFileSystem.directoryContents(at: segmentsURL) {
            guard let sequence = Self.sequence(from: url.lastPathComponent), !retired.contains(sequence) else { continue }
            if segments.updateValue(url, forKey: sequence) != nil { ambiguousSequences.insert(sequence) }
        }

        // Newest first: a conversation's latest version is identified before
        // any of the older versions it makes redundant.
        let conversationsByEnvelopeHash = Dictionary(knownPublications.map {
            (FolderSyncFileSystem.sha256(Data($0.key.utf8)), $0.value)
        }, uniquingKeysWith: { first, _ in first })
        let markers = try FolderSyncFileSystem.directoryContents(at: publicationsURL)
            .compactMap { url in Self.publicationSequence(from: url.lastPathComponent).map { ($0, url) } }
            .filter { !retired.contains($0.0) }
            .sorted { $0.0 > $1.0 }
        var unresolved: [URL] = []
        for (_, url) in markers where resolvedPublications[url.lastPathComponent] == nil
            && !unidentifiablePublications.contains(url.lastPathComponent) {
            if let hash = Self.publicationEnvelopeHash(from: url.lastPathComponent),
               let conversationID = conversationsByEnvelopeHash[hash] {
                resolvedPublications[url.lastPathComponent] = conversationID
            } else {
                unresolved.append(url)
            }
        }
        let read = try await readPublishedConversationIDs(
            Array(unresolved.prefix(max(0, maximumMarkerReads)))
        )
        resolvedPublications.merge(read.conversationIDs) { _, latest in latest }
        for name in read.damagedNames {
            try Task.checkCancellation()
            switch await identifyPublication(
                named: name,
                segment: Self.publicationSequence(from: name).flatMap { segments[$0] }
            ) {
            case .conversation(let id): resolvedPublications[name] = id
            case .unidentifiable: unidentifiablePublications.insert(name)
            case .unavailable: break
            }
        }

        var newest: [String: Int64] = [:]
        var superseded: [Int64] = []
        for (sequence, url) in markers {
            guard let conversationID = resolvedPublications[url.lastPathComponent] else {
                if !unidentifiablePublications.contains(url.lastPathComponent) {
                    result.unresolvedPublicationCount += 1
                }
                continue
            }
            if newest[conversationID] != nil {
                superseded.append(sequence)
                continue
            }
            // Only a version whose file is really present may replace others.
            guard !ambiguousSequences.contains(sequence),
                  let segment = segments[sequence],
                  let size = try segment.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else { continue }
            newest[conversationID] = sequence
            if FolderSegmentContainer.matching(fileName: segment.lastPathComponent) == .json {
                result.uncompressedConversationIDs.append(conversationID)
            }
        }

        try Task.checkCancellation()
        if !superseded.isEmpty {
            retired.insert(superseded)
            try FolderCompactionIndex.write(
                retired,
                to: deviceURL,
                deviceHash: currentDeviceDirectoryName,
                syncSpaceID: manifest.syncSpaceID,
                key: key
            )
        }
        if !retired.isEmpty {
            try removeRetiredFiles(retired, from: deviceURL, maximumCount: maximumRemovals, result: &result)
        }
        return result
    }

    /// Deletes files the published index already declares retired. The index is
    /// re-read by callers on the next pass, so an interruption at any point only
    /// leaves files that a later pass removes.
    private func removeRetiredFiles(
        _ retired: FolderSequenceRanges,
        from deviceURL: URL,
        maximumCount: Int,
        result: inout SyncStorageCompaction
    ) throws {
        var files: [(url: URL, isSegment: Bool, byteCount: Int64)] = []
        // Markers go first: a marker without its segment would make a retry of
        // that exact version fail verification.
        for (folder, isSegment) in [("published", false), ("segments", true)] {
            for url in try FolderSyncFileSystem.directoryContents(
                at: deviceURL.appendingPathComponent(folder, isDirectory: true)
            ) {
                let name = url.lastPathComponent
                guard let sequence = isSegment ? Self.sequence(from: name) : Self.publicationSequence(from: name),
                      retired.contains(sequence) else { continue }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                files.append((url, isSegment, Int64(values.fileSize ?? 0)))
            }
        }
        let selected = files.prefix(max(0, maximumCount))
        result.pendingRemovalCount = files.count - selected.count
        for start in stride(from: 0, to: selected.count, by: FolderSyncLimits.maximumRemovalsPerCoordination) {
            try Task.checkCancellation()
            let batch = selected[start..<min(start + FolderSyncLimits.maximumRemovalsPerCoordination, selected.count)]
            var operationError: Error?
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: deviceURL, options: [.forMerging], error: &coordinationError
            ) { _ in
                do {
                    for file in batch {
                        do {
                            try FileManager.default.removeItem(at: file.url)
                        } catch CocoaError.fileNoSuchFile {
                            continue
                        }
                        resolvedPublications.removeValue(forKey: file.url.lastPathComponent)
                        result.reclaimedByteCount += file.byteCount
                        if file.isSegment { result.removedVersionCount += 1 }
                    }
                } catch {
                    operationError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let operationError { throw operationError }
        }
        segmentInventories.removeAll()
        cachedSegmentFileCount = 0
    }

    private enum PublicationIdentity {
        case conversation(String)
        case unidentifiable
        /// The provider has not delivered the file; a later pass tries again.
        case unavailable
    }

    /// A marker can reach the folder empty or truncated. Its segment carries the
    /// same envelope identifier and is verified against its own content address.
    private func identifyPublication(named name: String, segment: URL?) async -> PublicationIdentity {
        guard let segment, let sequence = Self.publicationSequence(from: name) else { return .unidentifiable }
        switch await segmentReadExecutor.read(
            at: segment,
            maximumByteCount: FolderSyncLimits.maximumSegmentBytes,
            reader: segmentDataReader
        ) {
        case .data(let data):
            guard let envelope = try? Self.decodeSegment(
                data: data,
                at: segment,
                expectedSequence: sequence,
                expectedDeviceHash: currentDeviceDirectoryName
            ),
                FolderSyncFileSystem.sha256(Data(envelope.id.utf8)) == Self.publicationEnvelopeHash(from: name),
                let conversationID = Self.conversationID(fromEnvelopeID: envelope.id)
            else { return .unidentifiable }
            return .conversation(conversationID)
        case .failure:
            return .unidentifiable
        case .transientFailure, .cancelled:
            return .unavailable
        }
    }

    private func readPublishedConversationIDs(
        _ urls: [URL]
    ) async throws -> (conversationIDs: [String: String], damagedNames: [String]) {
        let executor = segmentReadExecutor
        var output: [String: String] = [:]
        var damaged: [String] = []
        let width = max(1, min(FolderSyncLimits.maximumConcurrentSegmentReads, readParallelism()))
        for start in stride(from: 0, to: urls.count, by: width) {
            try Task.checkCancellation()
            let batch = urls[start..<min(start + width, urls.count)]
            await withTaskGroup(of: (String, String?, Bool).self) { group in
                for url in batch {
                    group.addTask {
                        let read = await executor.read(
                            at: url,
                            maximumByteCount: FolderSyncLimits.maximumPublicationMarkerBytes,
                            reader: FolderSyncFileSystem.readImmutableData
                        )
                        let data: Data
                        switch read {
                        case .data(let value): data = value
                        case .failure: return (url.lastPathComponent, nil, true)
                        case .transientFailure, .cancelled: return (url.lastPathComponent, nil, false)
                        }
                        guard let marker = try? FolderSyncFileSystem.decoder.decode(
                                FolderPublicationMarker.self, from: data
                              ),
                              marker.sequence == Self.publicationSequence(from: url.lastPathComponent),
                              marker.envelopeHash == Self.publicationEnvelopeHash(from: url.lastPathComponent),
                              marker.envelopeHash == FolderSyncFileSystem.sha256(Data(marker.envelopeID.utf8)),
                              let conversationID = Self.conversationID(fromEnvelopeID: marker.envelopeID)
                        else { return (url.lastPathComponent, nil, true) }
                        return (url.lastPathComponent, conversationID, false)
                    }
                }
                for await (name, conversationID, isDamaged) in group {
                    if let conversationID { output[name] = conversationID }
                    if isDamaged { damaged.append(name) }
                }
            }
        }
        return (output, damaged)
    }

    /// Envelope identifiers are `conversation:<conversation id>:<sha256>`, and
    /// the conversation identifier may itself contain colons.
    private static func conversationID(fromEnvelopeID id: String) -> String? {
        let prefix = "conversation:"
        guard id.hasPrefix(prefix), id.count > prefix.count + 65 else { return nil }
        let body = id.dropFirst(prefix.count)
        guard isLowercaseHash(String(body.suffix(64))), body.dropLast(64).last == ":" else { return nil }
        return String(body.dropLast(65))
    }

    private func advisoryHead(at deviceURL: URL, deviceHash: String) throws -> FolderDeviceHead? {
        guard let headAuthenticationKey else { return nil }
        let url = deviceURL.appendingPathComponent("head.tlhead")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Self.readLocalFile(at: url, maximumByteCount: FolderSyncLimits.maximumDeviceHeadBytes)
            let head = try FolderSyncFileSystem.decoder.decode(FolderDeviceHead.self, from: data)
            guard head.version == 1,
                  head.maximumSequence > 0,
                  Self.sequence(from: head.latestSegmentFileName) == head.maximumSequence,
                  Self.fileHash(from: head.latestSegmentFileName) != nil,
                  FolderSyncFileSystem.constantTimeEqual(
                    head.authenticationCode,
                    headAuthenticationCode(
                        for: head.unsigned,
                        deviceHash: deviceHash,
                        key: headAuthenticationKey
                    )
                  ),
                  Self.isLowercaseHash(deviceHash) else { return nil }
            return head
        } catch {
            // Heads are an optimization only. Treat corruption or a File
            // Provider race as a reason to use the safe legacy inventory.
            return nil
        }
    }

    private func segmentFilesBySequence(
        at segmentsURL: URL
    ) throws -> [Int64: [FolderPendingCandidate]] {
        inventoryEnumerationCount += 1
        let entries = try FolderSyncFileSystem.directoryContents(at: segmentsURL)
        guard entries.count <= FolderSyncLimits.maximumSegmentFilesPerDevice else {
            throw ThreadlineError.invalidPayload(
                "A device folder exceeds the safe segment-count limit."
            )
        }
        var output: [Int64: [FolderPendingCandidate]] = [:]
        for entry in entries {
            let values = try entry.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ])
            guard values.isSymbolicLink != true else {
                throw ThreadlineError.invalidPayload(
                    "A symbolic link is not allowed in a folder sync segment directory."
                )
            }
            guard values.isRegularFile == true,
                  let sequence = Self.sequence(from: entry.lastPathComponent) else { continue }
            let byteCount = Int64(max(0, values.fileSize ?? 0))
            output[sequence, default: []].append(FolderPendingCandidate(
                url: entry,
                byteCount: byteCount
            ))
        }
        return output
    }

    private func decodeConcurrently(
        _ sequences: [FolderPendingSequence],
        deviceHash: String,
        parallelism: Int
    ) async -> [FolderSequenceDecodeOutcome] {
        let reader = segmentDataReader
        let executor = segmentReadExecutor
        return await withTaskGroup(
            of: (Int, FolderSequenceDecodeOutcome).self,
            returning: [FolderSequenceDecodeOutcome].self
        ) { group in
            var remaining = sequences.enumerated().makeIterator()
            func addNext() {
                guard let (index, sequence) = remaining.next() else { return }
                group.addTask {
                    let outcome = await Self.decode(
                        sequence,
                        expectedDeviceHash: deviceHash,
                        reader: reader,
                        executor: executor
                    )
                    return (index, outcome)
                }
            }
            var ordered = Array(
                repeating: FolderSequenceDecodeOutcome.transientFailure,
                count: sequences.count
            )
            for _ in 0..<max(1, parallelism) { addNext() }
            while let (index, outcome) = await group.next() {
                ordered[index] = outcome
                // Nothing after an unavailable or cancelled read can be used.
                switch outcome {
                case .decoded: addNext()
                case .transientFailure, .cancelled: break
                }
            }
            return ordered
        }
    }

    private nonisolated static func decode(
        _ sequence: FolderPendingSequence,
        expectedDeviceHash: String,
        reader: @escaping @Sendable (URL, Int) throws -> Data,
        executor: FolderSegmentReadExecutor
    ) async -> FolderSequenceDecodeOutcome {
        if Task.isCancelled { return .cancelled }
        if sequence.candidates.count > FolderSyncLimits.maximumDuplicateSegmentsPerSequence {
            return .decoded(
                envelopes: [quarantineEnvelope(
                    deviceHash: expectedDeviceHash,
                    sequence: sequence.sequence,
                    fileHash: "too-many-candidates",
                    reason: "A folder sync sequence contains too many competing segment files."
                )],
                payloadByteCount: 0
            )
        }

        var envelopes: [SyncEnvelope] = []
        var payloadByteCount = 0
        for candidate in sequence.candidates {
            if Task.isCancelled { return .cancelled }
            do {
                let readResult = await executor.read(
                    at: candidate.url,
                    maximumByteCount: FolderSyncLimits.maximumSegmentBytes,
                    reader: reader
                )
                let data: Data
                switch readResult {
                case .data(let value):
                    data = value
                case .failure(let error):
                    throw error
                case .transientFailure:
                    return .transientFailure
                case .cancelled:
                    return .cancelled
                }
                let envelope = try decodeSegment(
                    data: data,
                    at: candidate.url,
                    expectedSequence: sequence.sequence,
                    expectedDeviceHash: expectedDeviceHash
                )
                let (sum, overflow) = payloadByteCount.addingReportingOverflow(
                    envelope.encryptedPayload.count
                )
                guard !overflow, sum <= SyncEnvelopeLimits.maximumPullBatchBytes else {
                    throw ThreadlineError.invalidPayload(
                        "A folder sync sequence exceeds the safe pull size limit."
                    )
                }
                payloadByteCount = sum
                envelopes.append(envelope)
            } catch is CancellationError {
                return .cancelled
            } catch let error as ThreadlineError {
                switch error {
                case .invalidPayload, .encryption:
                    envelopes.append(quarantineEnvelope(
                        deviceHash: expectedDeviceHash,
                        sequence: sequence.sequence,
                        fileHash: fileHash(from: candidate.url.lastPathComponent) ?? "invalid",
                        reason: error.localizedDescription
                    ))
                case .unavailable, .database, .cloud, .incompatibleProvider:
                    return .transientFailure
                }
            } catch {
                return .transientFailure
            }
        }
        return .decoded(envelopes: envelopes, payloadByteCount: payloadByteCount)
    }

    private nonisolated static func decodeSegment(
        data: Data,
        at url: URL,
        expectedSequence: Int64,
        expectedDeviceHash: String
    ) throws -> SyncEnvelope {
        guard let fileHash = Self.fileHash(from: url.lastPathComponent),
              FolderSyncFileSystem.constantTimeEqual(
                FolderSyncFileSystem.sha256(data),
                fileHash
              ) else {
            throw ThreadlineError.invalidPayload(
                "A folder sync segment failed its content-address check."
            )
        }
        let segment: FolderEnvelopeSegment
        do {
            guard let container = FolderSegmentContainer.matching(fileName: url.lastPathComponent) else {
                throw ThreadlineError.invalidPayload("Unknown segment container")
            }
            segment = try container.decode(data)
        } catch {
            throw ThreadlineError.invalidPayload("A folder sync segment is malformed.")
        }
        guard segment.sequence == expectedSequence,
              segment.writerDeviceHash == expectedDeviceHash,
              FolderSyncFileSystem.deviceDirectoryName(segment.envelope.originDeviceID)
                == expectedDeviceHash else {
            throw ThreadlineError.invalidPayload(
                "A folder sync segment does not match its device namespace."
            )
        }
        try SyncEnvelopeLimits.validate(segment.envelope)
        return segment.envelope
    }

    private nonisolated static func addingExact<T: FixedWidthInteger>(
        _ lhs: T,
        _ rhs: T,
        message: String
    ) throws -> T {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw ThreadlineError.invalidPayload(message) }
        return sum
    }

    private func decodeCursor(_ data: Data?) throws -> FolderTransportCursor {
        guard let data else {
            return FolderTransportCursor(
                version: 1,
                syncSpaceID: manifest.syncSpaceID,
                watermarks: [:],
                lastFullInventoryAt: nil,
                segmentModificationDates: [:]
            )
        }
        guard data.count <= FolderSyncLimits.maximumCursorBytes,
              data.count <= SyncEnvelopeLimits.maximumCursorBytes else {
            throw ThreadlineError.invalidPayload(
                "The folder sync cursor exceeds its safe size limit."
            )
        }
        let decoded: FolderTransportCursor
        do {
            decoded = try FolderSyncFileSystem.decoder.decode(FolderTransportCursor.self, from: data)
        } catch {
            throw ThreadlineError.invalidPayload("The folder sync cursor is malformed.")
        }
        guard decoded.version == 1,
              decoded.syncSpaceID == manifest.syncSpaceID,
              decoded.watermarks.count <= FolderSyncLimits.maximumDeviceNamespaces,
              decoded.watermarks.allSatisfy({ key, value in
                  Self.isLowercaseHash(key) && value >= 0
              }),
              decoded.segmentModificationDates.count <= FolderSyncLimits.maximumDeviceNamespaces,
              decoded.segmentModificationDates.allSatisfy({ key, date in
                  Self.isLowercaseHash(key)
                      && date.timeIntervalSince1970.isFinite
                      && date.timeIntervalSince1970 >= 0
                      // A wildly future timestamp could otherwise suppress
                      // a legitimate inventory after a corrupted cursor.
                      && date <= Date().addingTimeInterval(24 * 60 * 60)
              }) else {
            throw ThreadlineError.invalidPayload("The folder sync cursor is invalid.")
        }
        return decoded
    }

    private func encodedCursor(
        _ folderCursor: FolderTransportCursor,
        updatedAt: Date
    ) throws -> SyncCursor {
        let data = try FolderSyncFileSystem.encoder.encode(folderCursor)
        guard data.count <= FolderSyncLimits.maximumCursorBytes,
              data.count <= SyncEnvelopeLimits.maximumCursorBytes else {
            throw ThreadlineError.invalidPayload(
                "The folder sync cursor exceeds its safe encoded size limit."
            )
        }
        return SyncCursor(token: data, updatedAt: updatedAt)
    }

    private static func sequence(from fileName: String) -> Int64? {
        guard let container = FolderSegmentContainer.matching(fileName: fileName) else { return nil }
        let stem = String(fileName.dropLast(container.fileExtension.count))
        guard stem.count == 20 + 1 + 64 else { return nil }
        let separator = stem.index(stem.startIndex, offsetBy: 20)
        guard stem[separator] == "-" else { return nil }
        let sequenceText = String(stem[..<separator])
        let hashStart = stem.index(after: separator)
        let hash = String(stem[hashStart...])
        guard sequenceText.allSatisfy(\.isNumber),
              isLowercaseHash(hash),
              let sequence = Int64(sequenceText),
              sequence > 0 else { return nil }
        return sequence
    }

    private static func fileHash(from fileName: String) -> String? {
        guard sequence(from: fileName) != nil,
              let container = FolderSegmentContainer.matching(fileName: fileName) else { return nil }
        let stem = String(fileName.dropLast(container.fileExtension.count))
        return String(stem.suffix(64))
    }

    private static func segmentFileName(
        sequence: Int64,
        contentHash: String,
        container: FolderSegmentContainer
    ) -> String {
        String(format: "%020lld-%@", sequence, contentHash) + container.fileExtension
    }

    private static func publicationFileName(sequence: Int64, envelopeHash: String) -> String {
        String(format: "%020lld-%@.tlpublished", sequence, envelopeHash)
    }

    private static func publicationSequence(from fileName: String) -> Int64? {
        guard fileName.hasSuffix(".tlpublished") else { return nil }
        let stem = String(fileName.dropLast(".tlpublished".count))
        guard stem.count == 20 + 1 + 64 else { return nil }
        let separator = stem.index(stem.startIndex, offsetBy: 20)
        guard stem[separator] == "-" else { return nil }
        let sequenceText = String(stem[..<separator])
        let hash = String(stem[stem.index(after: separator)...])
        guard sequenceText.allSatisfy(\.isNumber),
              isLowercaseHash(hash),
              let sequence = Int64(sequenceText),
              sequence > 0 else { return nil }
        return sequence
    }

    private static func publicationEnvelopeHash(from fileName: String) -> String? {
        guard publicationSequence(from: fileName) != nil else { return nil }
        let stem = String(fileName.dropLast(".tlpublished".count))
        return String(stem.suffix(64))
    }

    private static func readPublicationMarker(at url: URL) throws -> FolderPublicationMarker {
        let data = try readLocalFile(
            at: url,
            maximumByteCount: FolderSyncLimits.maximumPublicationMarkerBytes
        )
        do {
            return try FolderSyncFileSystem.decoder.decode(FolderPublicationMarker.self, from: data)
        } catch {
            throw ThreadlineError.invalidPayload(
                "A folder sync publication marker is malformed."
            )
        }
    }

    private static func readLocalFile(at url: URL, maximumByteCount: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let fileSize = values.fileSize,
              fileSize >= 0,
              fileSize <= maximumByteCount else {
            throw ThreadlineError.invalidPayload(
                "A local folder sync publication file is unsafe."
            )
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count == fileSize else {
            throw ThreadlineError.invalidPayload(
                "A local folder sync publication changed while being read."
            )
        }
        return data
    }

    private static func validate(
        _ marker: FolderPublicationMarker,
        fileName: String,
        envelope: SyncEnvelope
    ) throws {
        guard marker.version == 1,
              marker.sequence == publicationSequence(from: fileName),
              marker.envelopeID == envelope.id,
              marker.envelopeHash == publicationEnvelopeHash(from: fileName),
              marker.envelopeHash == FolderSyncFileSystem.sha256(Data(envelope.id.utf8)),
              fileHash(from: marker.segmentFileName) == marker.segmentHash else {
            throw ThreadlineError.invalidPayload(
                "A folder sync publication marker is invalid."
            )
        }
    }

    private static func isLowercaseHash(_ value: String) -> Bool {
        let lowercaseHex = CharacterSet(charactersIn: "0123456789abcdef")
        return value.utf8.count == 64
            && value.unicodeScalars.allSatisfy(lowercaseHex.contains)
    }

    private func headAuthenticationCode(
        for head: FolderDeviceHead.Unsigned,
        deviceHash: String,
        key: SymmetricKey
    ) -> String {
        let data = Data(
            "threadline-folder-head-v1|\(head.version)|\(manifest.syncSpaceID)|\(deviceHash)|\(head.maximumSequence)|\(head.latestSegmentFileName)".utf8
        )
        return HMAC<SHA256>.authenticationCode(for: data, using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func quarantineEnvelope(
        deviceHash: String,
        sequence: Int64,
        fileHash: String,
        reason: String
    ) -> SyncEnvelope {
        SyncEnvelope(
            id: "folder-segment:\(String(deviceHash.prefix(16))):\(sequence):\(String(fileHash.prefix(32)))",
            objectType: "invalid-folder-segment:\(String(reason.prefix(512)))",
            logicalVersion: 0,
            originDeviceID: "folder-device:\(String(deviceHash.prefix(32)))",
            createdAt: Date(),
            encryptedPayload: Data(),
            payloadHash: "unavailable"
        )
    }
}

private struct FolderTransportCursor: Codable {
    let version: Int
    let syncSpaceID: String
    var watermarks: [String: Int64]
    var lastFullInventoryAt: Date?
    var segmentModificationDates: [String: Date]

    private enum CodingKeys: String, CodingKey {
        case version
        case syncSpaceID
        case watermarks
        case lastFullInventoryAt
        case segmentModificationDates
    }

    init(
        version: Int,
        syncSpaceID: String,
        watermarks: [String: Int64],
        lastFullInventoryAt: Date?,
        segmentModificationDates: [String: Date]
    ) {
        self.version = version
        self.syncSpaceID = syncSpaceID
        self.watermarks = watermarks
        self.lastFullInventoryAt = lastFullInventoryAt
        self.segmentModificationDates = segmentModificationDates
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        syncSpaceID = try container.decode(String.self, forKey: .syncSpaceID)
        watermarks = try container.decode([String: Int64].self, forKey: .watermarks)
        lastFullInventoryAt = try container.decodeIfPresent(Date.self, forKey: .lastFullInventoryAt)
        segmentModificationDates = try container.decodeIfPresent(
            [String: Date].self,
            forKey: .segmentModificationDates
        ) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(syncSpaceID, forKey: .syncSpaceID)
        try container.encode(watermarks, forKey: .watermarks)
        try container.encodeIfPresent(lastFullInventoryAt, forKey: .lastFullInventoryAt)
        try container.encode(segmentModificationDates, forKey: .segmentModificationDates)
    }

    func requiresFullInventory(at date: Date) -> Bool {
        guard let lastFullInventoryAt else { return true }
        return date.timeIntervalSince(lastFullInventoryAt) >= 60 * 60
    }
}

private struct FolderDeviceHead: Codable {
    let version: Int
    let maximumSequence: Int64
    let latestSegmentFileName: String
    let authenticationCode: String

    struct Unsigned {
        let version: Int
        let maximumSequence: Int64
        let latestSegmentFileName: String
    }

    init(unsigned: Unsigned, authenticationCode: String) {
        version = unsigned.version
        maximumSequence = unsigned.maximumSequence
        latestSegmentFileName = unsigned.latestSegmentFileName
        self.authenticationCode = authenticationCode
    }

    var unsigned: Unsigned {
        Unsigned(
            version: version,
            maximumSequence: maximumSequence,
            latestSegmentFileName: latestSegmentFileName
        )
    }
}

private struct FolderPublicationMarker: Codable {
    let version: Int
    let sequence: Int64
    let envelopeID: String
    let envelopeHash: String
    let segmentFileName: String
    let segmentHash: String
}

private struct FolderPendingInventory: Sendable {
    let devices: [FolderPendingDevice]
    let itemCount: Int
    let byteCount: Int64
    let performedFullScan: Bool
    let segmentModificationDates: [String: Date]
}

private struct FolderSegmentInventory {
    let modificationDate: Date
    let sequences: [Int64: [FolderPendingCandidate]]
    let fileCount: Int
}

private struct FolderPendingDevice: Sendable {
    let deviceHash: String
    let sequences: [FolderPendingSequence]
}

private struct FolderPendingSequence: Sendable {
    let sequence: Int64
    let candidates: [FolderPendingCandidate]
    let itemCount: Int
    let byteCount: Int64
}

private struct FolderPendingCandidate: Sendable {
    let url: URL
    let byteCount: Int64
}

private enum FolderSequenceDecodeOutcome: Sendable {
    case decoded(envelopes: [SyncEnvelope], payloadByteCount: Int)
    case transientFailure
    case cancelled
}

private enum FolderSegmentReadResult: Sendable {
    case data(Data)
    case failure(ThreadlineError)
    case transientFailure
    case cancelled
}

/// Bounds synchronous File Provider materializations independently of Swift's
/// cooperative executor. A timed-out read may finish late, but it keeps its
/// slot until then and its result cannot resume the caller a second time.
private final class FolderSegmentReadExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumConcurrentReads: Int
    private let timeout: TimeInterval
    private var activeReadCount = 0

    init(maximumConcurrentReads: Int, timeout: TimeInterval) {
        self.maximumConcurrentReads = max(1, maximumConcurrentReads)
        self.timeout = max(0.001, timeout)
    }

    func read(
        at url: URL,
        maximumByteCount: Int,
        reader: @escaping @Sendable (URL, Int) throws -> Data
    ) async -> FolderSegmentReadResult {
        let resolution = FolderSegmentReadResolution()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                resolution.install(continuation)
                guard !Task.isCancelled else {
                    resolution.resolve(.cancelled)
                    return
                }
                guard claimSlot() else {
                    resolution.resolve(.transientFailure)
                    return
                }

                DispatchQueue.global(qos: .utility).async { [self] in
                    let result: FolderSegmentReadResult
                    do {
                        result = .data(try reader(url, maximumByteCount))
                    } catch is CancellationError {
                        result = .cancelled
                    } catch let error as ThreadlineError {
                        result = .failure(error)
                    } catch {
                        result = .transientFailure
                    }
                    releaseSlot()
                    resolution.resolve(result)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeout
                ) {
                    resolution.resolve(.transientFailure)
                }
            }
        } onCancel: {
            resolution.resolve(.cancelled)
        }
    }

    private func claimSlot() -> Bool {
        lock.withLock {
            guard activeReadCount < maximumConcurrentReads else { return false }
            activeReadCount += 1
            return true
        }
    }

    private func releaseSlot() {
        lock.withLock { activeReadCount -= 1 }
    }
}

private final class FolderSegmentReadResolution: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<FolderSegmentReadResult, Never>?
    private var pendingResult: FolderSegmentReadResult?
    private var isResolved = false

    func install(_ continuation: CheckedContinuation<FolderSegmentReadResult, Never>) {
        let result = lock.withLock { () -> FolderSegmentReadResult? in
            if let pendingResult {
                self.pendingResult = nil
                return pendingResult
            }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(returning: result) }
    }

    func resolve(_ result: FolderSegmentReadResult) {
        let continuation = lock.withLock {
            () -> CheckedContinuation<FolderSegmentReadResult, Never>? in
            guard !isResolved else { return nil }
            isResolved = true
            if let continuation = self.continuation {
                self.continuation = nil
                return continuation
            }
            pendingResult = result
            return nil
        }
        continuation?.resume(returning: result)
    }
}

/// Identity of a directory's contents. Adding or removing an entry changes
/// both the modification time and, on APFS, the number of links.
struct FolderDirectoryStamp: Equatable {
    let inode: UInt64
    let seconds: Int
    let nanoseconds: Int
    let linkCount: Int

    init?(_ url: URL) {
        var information = stat()
        guard lstat(url.path, &information) == 0 else { return nil }
        inode = UInt64(information.st_ino)
        seconds = information.st_mtimespec.tv_sec
        nanoseconds = information.st_mtimespec.tv_nsec
        linkCount = Int(information.st_nlink)
    }
}

private struct FolderOwnPublications {
    var segmentsStamp: FolderDirectoryStamp?
    var publicationsStamp: FolderDirectoryStamp?
    var segmentCount: Int
    var publicationCount: Int
    var maximumSequence: Int64 = 0
    var markerNamesByEnvelopeHash: [String: [String]] = [:]
    private var addedFileCount = 0

    init(
        segmentsStamp: FolderDirectoryStamp?,
        publicationsStamp: FolderDirectoryStamp?,
        segmentCount: Int,
        publicationCount: Int
    ) {
        self.segmentsStamp = segmentsStamp
        self.publicationsStamp = publicationsStamp
        self.segmentCount = segmentCount
        self.publicationCount = publicationCount
    }

    mutating func record(sequence: Int64, envelopeHash: String, markerName: String) {
        maximumSequence = max(maximumSequence, sequence)
        markerNamesByEnvelopeHash[envelopeHash, default: []].append(markerName)
        segmentCount += 1
        publicationCount += 1
        addedFileCount += 1
    }

    /// Reusable only when this append explains every new entry. Anything else
    /// means that another writer touched the folder and it must be listed.
    func confirmed(segments: FolderDirectoryStamp?, publications: FolderDirectoryStamp?) -> Self? {
        guard let segments, let publications, let segmentsStamp, let publicationsStamp,
              segmentCount <= FolderReadPolicy.maximumCachedSegmentFiles,
              publicationCount <= FolderReadPolicy.maximumCachedSegmentFiles,
              segments.inode == segmentsStamp.inode, publications.inode == publicationsStamp.inode,
              segments.linkCount == segmentsStamp.linkCount + addedFileCount,
              publications.linkCount == publicationsStamp.linkCount + addedFileCount else { return nil }
        var copy = self
        copy.segmentsStamp = segments
        copy.publicationsStamp = publications
        copy.addedFileCount = 0
        return copy
    }
}

private extension FolderSyncLimits {
    static let maximumDuplicateSegmentsPerSequence = 8
    /// Sequences read ahead as one ordered window. A slow download then holds
    /// back its own slot instead of every read behind it.
    static let maximumReadWindowSequences = 64
    static let maximumConcurrentSegmentReads = 8
    static let segmentReadTimeout: TimeInterval = 45
    static let maximumSegmentFilesPerDevice = 1_000_000
    static let maximumPublicationMarkerBytes = 64 * 1_024
}

/// Cloud providers refuse downloads when too many placeholders are opened at
/// once. Halving the reads after a refusal, and adding them back slowly, keeps a
/// first download moving instead of repeating the same burst.
private struct FolderReadThrottle {
    private static let cleanReadsBeforeIncrease = 64
    private var limit: Int?
    private var cleanReadCount = 0

    func parallelism(allowed: Int) -> Int {
        max(1, min(allowed, limit ?? allowed))
    }

    mutating func record(_ outcomes: [FolderSequenceDecodeOutcome], parallelism: Int) {
        let refused = outcomes.contains {
            if case .transientFailure = $0 { return true }
            return false
        }
        if refused {
            limit = max(1, parallelism / 2)
            cleanReadCount = 0
            return
        }
        guard let current = limit else { return }
        cleanReadCount += outcomes.count
        guard cleanReadCount >= Self.cleanReadsBeforeIncrease else { return }
        cleanReadCount = 0
        limit = current >= FolderSyncLimits.maximumConcurrentSegmentReads ? nil : current + 1
    }
}

enum FolderReadPolicy {
    static let maximumReadWindowBytes: Int64 = 32 * 1_024 * 1_024
    static let maximumCachedSegmentFiles = 65_536

    static func maximumConcurrentReads(
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool,
        processorCount: Int
    ) -> Int {
        let normal = min(8, max(2, processorCount / 2))
        if lowPowerMode { return min(2, normal) }
        switch thermalState {
        case .nominal: return normal
        case .fair: return max(2, normal / 2)
        case .serious: return 2
        case .critical: return 1
        @unknown default: return 2
        }
    }
}
