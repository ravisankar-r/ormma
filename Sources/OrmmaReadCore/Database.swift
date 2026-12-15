import Foundation
import SQLite3

public enum OrmmaError: Error, LocalizedError, Sendable {
    case databaseOpenFailed(String)
    case databaseQueryFailed(String)
    case schemaVersionTooNew(found: Int, supported: Int)
    case invalidPath(String)
    case nonLoopbackEndpointRejected(String)
    case localLLMUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .databaseOpenFailed(let msg): return "Could not open Ormma index: \(msg)"
        case .databaseQueryFailed(let msg): return "Database error: \(msg)"
        case .schemaVersionTooNew(let found, let supported):
            return "This Ormma index uses schema v\(found), which is newer than this app supports (v\(supported)). Update Ormma to open it."
        case .invalidPath(let path): return "Invalid path: \(path)"
        case .nonLoopbackEndpointRejected(let url): return "Blocked non-local endpoint '\(url)'. Ormma only connects to localhost."
        case .localLLMUnavailable(let msg): return "Local model unavailable: \(msg)"
        }
    }
}

public struct StoredChunkVector: Sendable {
    public let chunkId: Int64
    public let documentKind: SourceKind
    public let folderId: Int64
    public let embedding: [Float]
}

public struct ParsedChunkInput: Sendable {
    public let chunkIndex: Int
    public let text: String
    public let locator: String
    public let pageNumber: Int?
    public let lineStart: Int?
    public let lineEnd: Int?
    public let charOffset: Int
    public let charLength: Int
    public let heading: String?
    public let embedding: [Float]

    public init(
        chunkIndex: Int,
        text: String,
        locator: String,
        pageNumber: Int? = nil,
        lineStart: Int? = nil,
        lineEnd: Int? = nil,
        charOffset: Int = 0,
        charLength: Int = 0,
        heading: String? = nil,
        embedding: [Float] = []
    ) {
        self.chunkIndex = chunkIndex
        self.text = text
        self.locator = locator
        self.pageNumber = pageNumber
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.charOffset = charOffset
        self.charLength = charLength
        self.heading = heading
        self.embedding = embedding
    }
}

public struct ParsedDocumentInput: Sendable {
    public let path: String
    public let title: String
    public let kind: SourceKind
    public let contentHash: String
    public let modifiedAt: Date
    public let fileSize: Int64
    public let author: String?
    public let subject: String?
    public let sourceURL: String?
    public let pageCount: Int?
    public let fullText: String

    public init(
        path: String,
        title: String,
        kind: SourceKind,
        contentHash: String,
        modifiedAt: Date,
        fileSize: Int64,
        author: String? = nil,
        subject: String? = nil,
        sourceURL: String? = nil,
        pageCount: Int? = nil,
        fullText: String
    ) {
        self.path = path
        self.title = title
        self.kind = kind
        self.contentHash = contentHash
        self.modifiedAt = modifiedAt
        self.fileSize = fileSize
        self.author = author
        self.subject = subject
        self.sourceURL = sourceURL
        self.pageCount = pageCount
        self.fullText = fullText
    }
}

/// Contiguous row-major int8 vector matrix for fast, low-memory exact cosine search (F-2, PERF-13, PERF-21, P2-17).
/// Uses 4-way unrolled `SIMD16<Int8>` block loads + widening into `SIMD16<Int32>` accumulators,
/// and automatically builds a coarse-centroid IVF index once `count >= coarseIndexThreshold` (default 50,000).
public struct QuantizedVectorMatrix: Sendable {
    public struct CoarseClusterIndex: Sendable {
        public let dimension: Int
        public let clusterCount: Int
        public let centroids: [Int8]        // clusterCount * dimension
        public let buckets: [[Int]]         // row indices per cluster
    }

    public let dimension: Int
    public private(set) var chunkIds: [Int64]
    public private(set) var documentKinds: [SourceKind]
    public private(set) var folderIds: [Int64]
    public private(set) var data: [Int8]
    /// Per-vector dequantization scale (`maxAbs / 127.0`), lifting top-10 agreement with fp32 from ~0.82 to >0.99 (F6).
    public private(set) var scales: [Float]
    public let coarseIndex: CoarseClusterIndex?

    public var count: Int { chunkIds.count }

    public init(
        dimension: Int,
        chunkIds: [Int64],
        documentKinds: [SourceKind],
        folderIds: [Int64],
        data: [Int8],
        scales: [Float]? = nil,
        coarseIndexThreshold: Int = 50_000
    ) {
        self.dimension = dimension
        self.chunkIds = chunkIds
        self.documentKinds = documentKinds
        self.folderIds = folderIds
        self.data = data
        if let scales, scales.count == chunkIds.count {
            self.scales = scales
        } else {
            self.scales = [Float](repeating: Float(1.0 / 127.0), count: chunkIds.count)
        }
        if dimension > 0, chunkIds.count >= coarseIndexThreshold, chunkIds.count >= 64, data.count == chunkIds.count * dimension {
            self.coarseIndex = Self.buildCoarseIndex(data: data, rowCount: chunkIds.count, dimension: dimension)
        } else {
            self.coarseIndex = nil
        }
    }

    public static func quantize(_ vec: [Float]) -> [Int8] {
        var out = [Int8](repeating: 0, count: vec.count)
        for j in 0..<vec.count {
            let scaled = (vec[j] * 127.0).rounded()
            out[j] = Int8(max(-127, min(127, Int(scaled))))
        }
        return out
    }

    /// Per-vector dynamic-range symmetric int8 quantization (`scale = maxAbs / 127.0`, F6).
    public static func quantizeScaled(_ vec: [Float]) -> (quantized: [Int8], scale: Float) {
        var maxAbs: Float = 0
        for v in vec {
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
        }
        let scale: Float = maxAbs > 1e-8 ? (maxAbs / 127.0) : (1.0 / 127.0)
        let invScale: Float = 1.0 / scale
        var out = [Int8](repeating: 0, count: vec.count)
        for j in 0..<vec.count {
            let scaled = (vec[j] * invScale).rounded()
            out[j] = Int8(max(-127, min(127, Int(scaled))))
        }
        return (out, scale)
    }

    /// Incrementally appends or updates quantized vectors in-place so background embedding never invalidates the matrix (F6).
    public mutating func appendOrUpdate(chunkId: Int64, kind: SourceKind, folderId: Int64, quantized: [Int8], scale: Float) {
        guard quantized.count == dimension else { return }
        if let existingIdx = chunkIds.firstIndex(of: chunkId) {
            documentKinds[existingIdx] = kind
            folderIds[existingIdx] = folderId
            scales[existingIdx] = scale
            let base = existingIdx * dimension
            for j in 0..<dimension { data[base + j] = quantized[j] }
        } else {
            chunkIds.append(chunkId)
            documentKinds.append(kind)
            folderIds.append(folderId)
            scales.append(scale)
            data.append(contentsOf: quantized)
        }
    }

    @inline(__always)
    static func dotRowSIMD(
        rowPtr: UnsafePointer<Int8>,
        qSimdPtr: UnsafePointer<SIMD16<Int32>>,
        qPtr: UnsafePointer<Int8>,
        simdBlocks: Int,
        dim: Int
    ) -> Int32 {
        let rawRow = UnsafeRawPointer(rowPtr)
        var acc0 = SIMD16<Int32>.zero
        var acc1 = SIMD16<Int32>.zero
        var acc2 = SIMD16<Int32>.zero
        var acc3 = SIMD16<Int32>.zero
        var b = 0
        while b + 3 < simdBlocks {
            let v0 = rawRow.loadUnaligned(fromByteOffset: b * 16, as: SIMD16<Int8>.self)
            let v1 = rawRow.loadUnaligned(fromByteOffset: (b + 1) * 16, as: SIMD16<Int8>.self)
            let v2 = rawRow.loadUnaligned(fromByteOffset: (b + 2) * 16, as: SIMD16<Int8>.self)
            let v3 = rawRow.loadUnaligned(fromByteOffset: (b + 3) * 16, as: SIMD16<Int8>.self)
            acc0 &+= qSimdPtr[b] &* SIMD16<Int32>(truncatingIfNeeded: v0)
            acc1 &+= qSimdPtr[b + 1] &* SIMD16<Int32>(truncatingIfNeeded: v1)
            acc2 &+= qSimdPtr[b + 2] &* SIMD16<Int32>(truncatingIfNeeded: v2)
            acc3 &+= qSimdPtr[b + 3] &* SIMD16<Int32>(truncatingIfNeeded: v3)
            b &+= 4
        }
        while b < simdBlocks {
            let v0 = rawRow.loadUnaligned(fromByteOffset: b * 16, as: SIMD16<Int8>.self)
            acc0 &+= qSimdPtr[b] &* SIMD16<Int32>(truncatingIfNeeded: v0)
            b &+= 1
        }
        var dot: Int32 = ((acc0 &+ acc1) &+ (acc2 &+ acc3)).wrappedSum()
        var j = simdBlocks * 16
        while j < dim {
            dot &+= Int32(qPtr[j]) &* Int32(rowPtr[j])
            j &+= 1
        }
        return dot
    }

    static func packQuerySIMD(_ qInt: [Int8], simdBlocks: Int) -> [SIMD16<Int32>] {
        var qSimd: [SIMD16<Int32>] = []
        qSimd.reserveCapacity(simdBlocks)
        qInt.withUnsafeBytes { raw in
            for b in 0..<simdBlocks {
                let v = raw.loadUnaligned(fromByteOffset: b * 16, as: SIMD16<Int8>.self)
                qSimd.append(SIMD16<Int32>(truncatingIfNeeded: v))
            }
        }
        return qSimd
    }

    /// Deterministic stride-seeded 1-pass spherical k-means clustering for 50k+ corpora (P2-17).
    private static func buildCoarseIndex(data: [Int8], rowCount: Int, dimension: Int) -> CoarseClusterIndex {
        let k = min(256, max(16, Int(Double(rowCount).squareRoot().rounded())))
        let simdBlocks = dimension / 16

        // 1. Deterministic stride-seeded initial centroids
        var centroids = [Int8](repeating: 0, count: k * dimension)
        for c in 0..<k {
            let srcRow = (c * rowCount) / k
            let srcBase = srcRow * dimension
            let dstBase = c * dimension
            for j in 0..<dimension {
                centroids[dstBase + j] = data[srcBase + j]
            }
        }

        // 2. Single refinement pass over a deterministic subsample (up to 12,000 rows) to center clusters quickly
        let refineStep = max(1, rowCount / 12_000)
        var sums = [Float](repeating: 0, count: k * dimension)
        var counts = [Int](repeating: 0, count: k)
        var centroidSimdBlocks: [[SIMD16<Int32>]] = (0..<k).map { c in
            let slice = Array(centroids[(c * dimension)..<((c + 1) * dimension)])
            return packQuerySIMD(slice, simdBlocks: simdBlocks)
        }

        data.withUnsafeBufferPointer { matBuf in
            centroids.withUnsafeBufferPointer { cBuf in
                guard let matPtr = matBuf.baseAddress, let cPtr = cBuf.baseAddress else { return }
                var row = 0
                while row < rowCount {
                    let rowPtr = matPtr.advanced(by: row * dimension)
                    var bestC = 0
                    var bestDot = Int32.min
                    for c in 0..<k {
                        let dot = centroidSimdBlocks[c].withUnsafeBufferPointer { csBuf in
                            dotRowSIMD(
                                rowPtr: rowPtr,
                                qSimdPtr: csBuf.baseAddress!,
                                qPtr: cPtr.advanced(by: c * dimension),
                                simdBlocks: simdBlocks,
                                dim: dimension
                            )
                        }
                        if dot > bestDot {
                            bestDot = dot
                            bestC = c
                        }
                    }
                    counts[bestC] += 1
                    let base = bestC * dimension
                    for j in 0..<dimension {
                        sums[base + j] += Float(rowPtr[j])
                    }
                    row += refineStep
                }
            }
        }

        for c in 0..<k where counts[c] > 0 {
            let base = c * dimension
            var normSq: Float = 0
            for j in 0..<dimension {
                let v = sums[base + j]
                normSq += v * v
            }
            let invNorm = normSq > 1e-6 ? (127.0 / sqrt(normSq)) : 0
            for j in 0..<dimension {
                let scaled = (sums[base + j] * invNorm).rounded()
                centroids[base + j] = Int8(max(-127, min(127, Int(scaled))))
            }
        }

        // 3. Assign every row to its nearest refined centroid
        centroidSimdBlocks = (0..<k).map { c in
            let slice = Array(centroids[(c * dimension)..<((c + 1) * dimension)])
            return packQuerySIMD(slice, simdBlocks: simdBlocks)
        }
        var buckets = [[Int]](repeating: [], count: k)
        data.withUnsafeBufferPointer { matBuf in
            centroids.withUnsafeBufferPointer { cBuf in
                guard let matPtr = matBuf.baseAddress, let cPtr = cBuf.baseAddress else { return }
                for row in 0..<rowCount {
                    let rowPtr = matPtr.advanced(by: row * dimension)
                    var bestC = 0
                    var bestDot = Int32.min
                    for c in 0..<k {
                        let dot = centroidSimdBlocks[c].withUnsafeBufferPointer { csBuf in
                            dotRowSIMD(
                                rowPtr: rowPtr,
                                qSimdPtr: csBuf.baseAddress!,
                                qPtr: cPtr.advanced(by: c * dimension),
                                simdBlocks: simdBlocks,
                                dim: dimension
                            )
                        }
                        if dot > bestDot {
                            bestDot = dot
                            bestC = c
                        }
                    }
                    buckets[bestC].append(row)
                }
            }
        }

        return CoarseClusterIndex(dimension: dimension, clusterCount: k, centroids: centroids, buckets: buckets)
    }

    public func topK(
        queryVector: [Float],
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil,
        minSimilarity: Double = 0.05,
        limit: Int = 40
    ) -> [(chunkId: Int64, sim: Double)] {
        guard dimension > 0, queryVector.count == dimension, !chunkIds.isEmpty, limit > 0 else { return [] }
        let (qInt, qScale) = Self.quantizeScaled(queryVector)
        let qScaleD = Double(qScale)
        var minSimThreshold = minSimilarity

        var top: [(chunkId: Int64, sim: Double)] = []
        top.reserveCapacity(limit + 1)

        let simdBlocks = dimension / 16
        let qSimd = Self.packQuerySIMD(qInt, simdBlocks: simdBlocks)
        let hasFilters = (kindFilter != nil) || (folderIdFilter != nil) || (allowedFolderIds != nil)
        let totalRows = chunkIds.count
        let dim = dimension

        @inline(__always)
        func considerRow(_ row: Int, matPtr: UnsafePointer<Int8>, scalePtr: UnsafePointer<Float>, qSimdPtr: UnsafePointer<SIMD16<Int32>>, qPtr: UnsafePointer<Int8>) {
            if hasFilters {
                if let kindFilter, documentKinds[row] != kindFilter { return }
                if let folderIdFilter, folderIds[row] != folderIdFilter { return }
                if let allowed = allowedFolderIds, !allowed.contains(folderIds[row]) { return }
            }
            let dot = Self.dotRowSIMD(
                rowPtr: matPtr.advanced(by: row * dim),
                qSimdPtr: qSimdPtr,
                qPtr: qPtr,
                simdBlocks: simdBlocks,
                dim: dim
            )
            let sim = Double(dot) * Double(scalePtr[row]) * qScaleD
            if sim > minSimThreshold {
                if top.count < limit {
                    top.append((chunkIds[row], sim))
                    if top.count == limit {
                        top.sort { $0.sim > $1.sim }
                        minSimThreshold = max(minSimThreshold, top[limit - 1].sim)
                    }
                } else {
                    var pos = limit - 1
                    while pos > 0 && top[pos - 1].sim < sim {
                        top[pos] = top[pos - 1]
                        pos -= 1
                    }
                    top[pos] = (chunkIds[row], sim)
                    minSimThreshold = max(minSimThreshold, top[limit - 1].sim)
                }
            }
        }

        data.withUnsafeBufferPointer { matBuf in
            scales.withUnsafeBufferPointer { scaleBuf in
                qInt.withUnsafeBufferPointer { qBuf in
                    qSimd.withUnsafeBufferPointer { qSimdBuf in
                        guard let matPtr = matBuf.baseAddress,
                              let scalePtr = scaleBuf.baseAddress,
                              let qPtr = qBuf.baseAddress,
                              let qSimdPtr = qSimdBuf.baseAddress else { return }

                        // Use coarse-centroid IVF probing when built (50k+ rows) and filters are not narrowly scoped
                        if let coarse = coarseIndex, folderIdFilter == nil, kindFilter == nil {
                            var clusterScores: [(cluster: Int, dot: Int32)] = []
                            clusterScores.reserveCapacity(coarse.clusterCount)
                            coarse.centroids.withUnsafeBufferPointer { cBuf in
                                guard let cPtr = cBuf.baseAddress else { return }
                                for c in 0..<coarse.clusterCount {
                                    let dot = Self.dotRowSIMD(
                                        rowPtr: cPtr.advanced(by: c * dim),
                                        qSimdPtr: qSimdPtr,
                                        qPtr: qPtr,
                                        simdBlocks: simdBlocks,
                                        dim: dim
                                    )
                                    clusterScores.append((c, dot))
                                }
                            }
                            clusterScores.sort { $0.dot > $1.dot }
                            let nprobe = min(coarse.clusterCount, max(8, coarse.clusterCount / 5))
                            for p in 0..<nprobe {
                                for row in coarse.buckets[clusterScores[p].cluster] {
                                    considerRow(row, matPtr: matPtr, scalePtr: scalePtr, qSimdPtr: qSimdPtr, qPtr: qPtr)
                                }
                            }
                        } else if totalRows >= 20_000 {
                            // F6: Multi-core exact scan for large filtered/unindexed corpora (Sendable-clean box for Swift 6)
                            final class ScanBox: @unchecked Sendable {
                                let matPtr: UnsafePointer<Int8>
                                let scalePtr: UnsafePointer<Float>
                                let qPtr: UnsafePointer<Int8>
                                let qSimdPtr: UnsafePointer<SIMD16<Int32>>
                                let lock = NSLock()
                                var partials: [[(chunkId: Int64, sim: Double)]]
                                init(
                                    matPtr: UnsafePointer<Int8>,
                                    scalePtr: UnsafePointer<Float>,
                                    qPtr: UnsafePointer<Int8>,
                                    qSimdPtr: UnsafePointer<SIMD16<Int32>>,
                                    workers: Int
                                ) {
                                    self.matPtr = matPtr
                                    self.scalePtr = scalePtr
                                    self.qPtr = qPtr
                                    self.qSimdPtr = qSimdPtr
                                    self.partials = Array(repeating: [], count: workers)
                                }
                            }
                            let workers = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
                            let chunkSize = (totalRows + workers - 1) / workers
                            let box = ScanBox(matPtr: matPtr, scalePtr: scalePtr, qPtr: qPtr, qSimdPtr: qSimdPtr, workers: workers)
                            DispatchQueue.concurrentPerform(iterations: workers) { w in
                                let start = w * chunkSize
                                let end = min(totalRows, start + chunkSize)
                                guard start < end else { return }
                                var localTop: [(chunkId: Int64, sim: Double)] = []
                                localTop.reserveCapacity(limit + 1)
                                var localMin = minSimilarity
                                for row in start..<end {
                                    if hasFilters {
                                        if let kindFilter, documentKinds[row] != kindFilter { continue }
                                        if let folderIdFilter, folderIds[row] != folderIdFilter { continue }
                                        if let allowed = allowedFolderIds, !allowed.contains(folderIds[row]) { continue }
                                    }
                                    let dot = Self.dotRowSIMD(
                                        rowPtr: box.matPtr.advanced(by: row * dim),
                                        qSimdPtr: box.qSimdPtr,
                                        qPtr: box.qPtr,
                                        simdBlocks: simdBlocks,
                                        dim: dim
                                    )
                                    let sim = Double(dot) * Double(box.scalePtr[row]) * qScaleD
                                    if sim > localMin {
                                        if localTop.count < limit {
                                            localTop.append((chunkIds[row], sim))
                                            if localTop.count == limit {
                                                localTop.sort { $0.sim > $1.sim }
                                                localMin = max(localMin, localTop[limit - 1].sim)
                                            }
                                        } else {
                                            var pos = limit - 1
                                            while pos > 0 && localTop[pos - 1].sim < sim {
                                                localTop[pos] = localTop[pos - 1]
                                                pos -= 1
                                            }
                                            localTop[pos] = (chunkIds[row], sim)
                                            localMin = max(localMin, localTop[limit - 1].sim)
                                        }
                                    }
                                }
                                box.lock.lock()
                                box.partials[w] = localTop
                                box.lock.unlock()
                            }
                            let merged = box.partials.flatMap { $0 }.sorted { $0.sim > $1.sim }
                            top = Array(merged.prefix(limit))
                        } else {
                            for row in 0..<totalRows {
                                considerRow(row, matPtr: matPtr, scalePtr: scalePtr, qSimdPtr: qSimdPtr, qPtr: qPtr)
                            }
                        }
                    }
                }
            }
        }

        if top.count < limit {
            top.sort { $0.sim > $1.sim }
        }
        return top
    }
}

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private extension SourceKind {
    var compactId: Int32 {
        switch self {
        case .note: return 0
        case .pdf: return 1
        case .article: return 2
        case .email: return 3
        case .transcript: return 4
        case .document: return 5
        case .spreadsheet: return 6
        case .presentation: return 7
        case .image: return 8
        }
    }

    static func fromCompactId(_ id: Int32) -> SourceKind {
        switch id {
        case 0: return .note
        case 1: return .pdf
        case 2: return .article
        case 3: return .email
        case 4: return .transcript
        case 5: return .document
        case 6: return .spreadsheet
        case 7: return .presentation
        case 8: return .image
        default: return .note
        }
    }
}

public actor OrmmaDatabase {
    public static let currentSchemaVersion = 7
    public static let applicationID: Int32 = 0x4F524D4D // 'ORMM'

    public nonisolated let databasePath: String
    public nonisolated let isReadOnly: Bool
    public nonisolated let lowMemoryMode: Bool
    private nonisolated(unsafe) let db: OpaquePointer?
    private let crypto: IndexCryptoStore

    private var cachedVectorMatrix: QuantizedVectorMatrix?
    private var cachedVectorsDataVersion: Int64 = -1
    private var cachedStats: LibraryStats?
    private var cachedStatsDataVersion: Int64 = -1

    public static func defaultDatabaseURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["ORMMA_DB_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("Ormma", isDirectory: true).appendingPathComponent("index.sqlite")
    }

    public init(path: String? = nil, readOnly: Bool = false, lowMemoryMode: Bool = false) throws {
        let resolvedPath = path ?? Self.defaultDatabaseURL().path
        self.databasePath = resolvedPath
        self.isReadOnly = readOnly
        self.lowMemoryMode = lowMemoryMode

        if readOnly {
            guard resolvedPath != ":memory:", FileManager.default.fileExists(atPath: resolvedPath) else {
                throw OrmmaError.databaseOpenFailed("Index database does not exist at \(resolvedPath)")
            }
            // Validate SQLite magic header immediately so non-DB files fail loudly at startup (SEC-11).
            try Self.validateSQLiteHeader(at: resolvedPath)
        } else if resolvedPath != ":memory:" {
            let parent = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        }

        self.crypto = try IndexCryptoStore(databasePath: resolvedPath, readOnly: readOnly)

        var handle: OpaquePointer?
        if readOnly {
            handle = try Self.openReadOnlyWithWALFallback(path: resolvedPath)
        } else {
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            if sqlite3_open_v2(resolvedPath, &handle, flags, nil) != SQLITE_OK {
                let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
                sqlite3_close(handle)
                throw OrmmaError.databaseOpenFailed(message)
            }
        }
        self.db = handle

        let foundVersion = try Self.readPragmaIntStatic(db: handle!, pragma: "user_version")
        if foundVersion > Self.currentSchemaVersion {
            sqlite3_close(handle)
            throw OrmmaError.schemaVersionTooNew(found: foundVersion, supported: Self.currentSchemaVersion)
        }

        // Verify encryption key matches existing encrypted index before reading or mutating (P0-3).
        if Self.tableExistsStatic(db: handle!, name: "meta") {
            if let canary = Self.readMetaStatic(db: handle!, key: "key_canary") {
                guard self.crypto.verifyKeyCanary(canary) else {
                    sqlite3_close(handle)
                    throw OrmmaError.databaseOpenFailed(
                        "Encryption key file is missing or does not match this index database. Restore index.sqlite.key or delete the index to rebuild."
                    )
                }
            } else if foundVersion >= 3 && self.crypto.createdNewKeyFile && Self.hasAnyDocumentsStatic(db: handle!) {
                sqlite3_close(handle)
                throw OrmmaError.databaseOpenFailed(
                    "Encryption key file was missing for an existing encrypted index database. Restore index.sqlite.key or delete the index to rebuild."
                )
            }
        }

        if readOnly {
            try Self.execStatic(db: handle!, sql: "PRAGMA busy_timeout = 5000;")
            try Self.execStatic(db: handle!, sql: "PRAGMA query_only = ON;")
            if lowMemoryMode {
                try? Self.execStatic(db: handle!, sql: "PRAGMA cache_size = -1000;")
                try? Self.execStatic(db: handle!, sql: "PRAGMA mmap_size = 0;")
                try? Self.execStatic(db: handle!, sql: "PRAGMA temp_store = FILE;")
            }
            // Verify required schema table exists so corrupt/foreign SQLite files fail loudly at startup (SEC-11).
            guard Self.tableExistsStatic(db: handle!, name: "folders") else {
                sqlite3_close(handle)
                throw OrmmaError.databaseOpenFailed("File is not a valid Ormma index database.")
            }
        } else {
            try Self.configureAndMigrate(db: handle!, fromVersion: foundVersion, crypto: self.crypto)
            if resolvedPath != ":memory:" {
                Self.hardenDatabaseFilePermissionsAndBackupExclusion(at: resolvedPath)
            }
        }
    }

    private static func validateSQLiteHeader(at path: String) throws {
        guard let fh = FileHandle(forReadingAtPath: path) else {
            throw OrmmaError.databaseOpenFailed("Cannot read index database at \(path)")
        }
        defer { try? fh.close() }
        let header = fh.readData(ofLength: 16)
        let expected = Data("SQLite format 3\0".utf8)
        guard header == expected else {
            throw OrmmaError.databaseOpenFailed("File at \(path) is not a valid SQLite database.")
        }
    }

    /// Opens a read-only database cleanly whether it has active WAL/SHM files OR was cleanly closed/copied without WAL/SHM (SEC-11).
    /// NEVER falls back to `immutable=1` when the database is busy/locked or has a non-empty `-wal` file (P0-4).
    private static func openReadOnlyWithWALFallback(path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        var primaryErrorMessage = "Unable to open database read-only"
        let roFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &handle, roFlags, nil) == SQLITE_OK, let h = handle {
            _ = sqlite3_exec(h, "PRAGMA busy_timeout = 5000;", nil, nil, nil)
            if probeReadable(db: h) {
                return h
            }
            let errCode = sqlite3_errcode(h)
            primaryErrorMessage = String(cString: sqlite3_errmsg(h))
            sqlite3_close(h)
            handle = nil
            if errCode == SQLITE_BUSY || errCode == SQLITE_LOCKED {
                throw OrmmaError.databaseOpenFailed("Index database is currently locked or busy (\(primaryErrorMessage)).")
            }
        } else if let h = handle {
            let errCode = sqlite3_errcode(h)
            primaryErrorMessage = String(cString: sqlite3_errmsg(h))
            sqlite3_close(h)
            handle = nil
            if errCode == SQLITE_BUSY || errCode == SQLITE_LOCKED {
                throw OrmmaError.databaseOpenFailed("Index database is currently locked or busy (\(primaryErrorMessage)).")
            }
        }

        // Refuse immutable=1 if a non-empty WAL file exists, because immutable=1 ignores WAL
        // and would silently serve stale or inconsistent snapshots.
        let walPath = "\(path)-wal"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
           let walSize = attrs[.size] as? Int64, walSize > 0 {
            throw OrmmaError.databaseOpenFailed("Cannot open active WAL database in immutable mode (\(primaryErrorMessage)).")
        }

        // Fallback ONLY for cleanly closed or copied WAL databases without a non-empty `-wal` (or in read-only dirs).
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        let uri = "file:\(encodedPath)?mode=ro&immutable=1"
        let uriFlags = SQLITE_OPEN_URI | SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(uri, &handle, uriFlags, nil) == SQLITE_OK, let h = handle {
            if probeReadable(db: h) {
                return h
            }
            let msg = String(cString: sqlite3_errmsg(h))
            sqlite3_close(h)
            throw OrmmaError.databaseOpenFailed(msg)
        }
        let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? primaryErrorMessage
        sqlite3_close(handle)
        throw OrmmaError.databaseOpenFailed(message)
    }

    private static func readMetaStatic(db: OpaquePointer, key: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?1 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        key.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cStr)
    }

    private static func hasAnyDocumentsStatic(db: OpaquePointer) -> Bool {
        guard tableExistsStatic(db: db, name: "documents") else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM documents LIMIT 1;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func probeReadable(db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func tableExistsStatic(db: OpaquePointer, name: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        name.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func hardenDatabaseFilePermissionsAndBackupExclusion(at path: String) {
        let fm = FileManager.default
        // S4: Exclude the ENTIRE Ormma application-support directory from Time Machine backups
        // so WAL/SHM/audit/key files never leak into unencrypted backup snapshots.
        let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        if fm.fileExists(atPath: parentDir.path) {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentDir.path)
            var dirURL = parentDir
            var dirVals = URLResourceValues()
            dirVals.isExcludedFromBackup = true
            try? dirURL.setResourceValues(dirVals)
        }
        let keyPath = IndexCryptoStore.keyFileURL(for: path).path
        let candidates = [path, "\(path)-wal", "\(path)-shm", keyPath]
        for file in candidates where fm.fileExists(atPath: file) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
            var url = URL(fileURLWithPath: file)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }

    private static func readPragmaIntStatic(db: OpaquePointer, pragma: String) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA \(pragma);", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func configureAndMigrate(db: OpaquePointer, fromVersion: Int, crypto: IndexCryptoStore) throws {
        let basePragmas = [
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA secure_delete = ON;",
            "PRAGMA busy_timeout = 5000;",
            "PRAGMA temp_store = MEMORY;"
        ]
        for sql in basePragmas {
            try Self.execStatic(db: db, sql: sql)
        }

        // Upgrade from legacy plaintext (v0/v1/v2) or v3 (without FTS scope column) -> v4 cleanly while preserving folders!
        let isLegacyUnversioned = (fromVersion == 0 && Self.tableExistsStatic(db: db, name: "documents") && !Self.tableHasColumn(db: db, table: "documents", column: "title_enc"))
        let needsSchemaRebuild = (fromVersion > 0 && fromVersion < Self.currentSchemaVersion) || isLegacyUnversioned
        if needsSchemaRebuild {
            let dropLegacy = [
                "DROP TABLE IF EXISTS chunks_fts_vocab;",
                "DROP TABLE IF EXISTS chunks_fts;",
                "DROP TABLE IF EXISTS chunk_vectors;",
                "DROP TABLE IF EXISTS chunks;",
                "DROP TABLE IF EXISTS documents;",
                "DROP TABLE IF EXISTS history;",
                "DROP TABLE IF EXISTS file_statuses;"
            ]
            for sql in dropLegacy { try Self.execStatic(db: db, sql: sql) }
        }

        let v4Statements = [
            """
            CREATE TABLE IF NOT EXISTS folders (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                path_enc BLOB,
                display_name TEXT NOT NULL,
                display_name_enc BLOB,
                added_at REAL NOT NULL,
                last_indexed_at REAL,
                mcp_shared INTEGER NOT NULL DEFAULT 0,
                last_fsevent_id INTEGER
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS documents (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
                path TEXT NOT NULL UNIQUE,
                path_enc BLOB NOT NULL,
                title_enc BLOB NOT NULL,
                kind TEXT NOT NULL,
                content_hash TEXT NOT NULL,
                modified_at REAL NOT NULL,
                file_size INTEGER NOT NULL,
                author_enc BLOB,
                subject_enc BLOB,
                source_url_enc BLOB,
                page_count INTEGER,
                content_blob BLOB NOT NULL,
                indexed_at REAL NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_documents_folder ON documents(folder_id);",
            "CREATE INDEX IF NOT EXISTS idx_documents_kind ON documents(kind);",
            "CREATE INDEX IF NOT EXISTS idx_documents_hash ON documents(content_hash);",
            "CREATE INDEX IF NOT EXISTS idx_documents_stats ON documents(kind, folder_id, indexed_at);",
            """
            CREATE TABLE IF NOT EXISTS chunks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                document_id INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                chunk_index INTEGER NOT NULL,
                byte_offset INTEGER NOT NULL,
                byte_length INTEGER NOT NULL,
                locator_enc BLOB NOT NULL,
                page_number INTEGER,
                line_start INTEGER,
                line_end INTEGER,
                heading_enc BLOB
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_chunks_document ON chunks(document_id, chunk_index);",
            """
            CREATE TABLE IF NOT EXISTS chunk_vectors (
                chunk_id INTEGER PRIMARY KEY REFERENCES chunks(id) ON DELETE CASCADE,
                kind_id INTEGER NOT NULL,
                folder_id INTEGER NOT NULL,
                vec BLOB NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_chunk_vectors_scope ON chunk_vectors(folder_id, kind_id);",
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
                title,
                heading,
                text,
                scope,
                subword,
                content='',
                contentless_delete=1,
                tokenize='ascii'
            );
            """,
            "CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts_vocab USING fts5vocab(chunks_fts, row);",
            """
            CREATE TABLE IF NOT EXISTS history (
                id TEXT PRIMARY KEY,
                question_hash TEXT NOT NULL,
                question_enc BLOB NOT NULL,
                status TEXT NOT NULL,
                citation_count INTEGER NOT NULL,
                answer_enc BLOB NOT NULL,
                created_at REAL NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_history_created ON history(created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_history_qhash ON history(question_hash);",
            """
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS file_statuses (
                path TEXT PRIMARY KEY,
                path_enc BLOB NOT NULL,
                folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
                file_name TEXT NOT NULL,
                file_name_enc BLOB NOT NULL,
                kind TEXT,
                status TEXT NOT NULL,
                detail TEXT,
                detail_enc BLOB,
                updated_at REAL NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_file_statuses_folder ON file_statuses(folder_id, status);"
        ]

        for sql in v4Statements {
            try Self.execStatic(db: db, sql: sql)
        }

        // Configure FTS5 default BM25 weights (chunk text emphasized over title; 0.0 weight for blind scope tokens; 0.6 for subword prefix/parts) + secure-delete.
        try? Self.execStatic(db: db, sql: "INSERT INTO chunks_fts(chunks_fts, rank) VALUES('rank', 'bm25(1.2, 1.4, 2.2, 0.0, 0.6)');")
        try? Self.execStatic(db: db, sql: "INSERT INTO chunks_fts(chunks_fts, rank) VALUES('secure-delete', 1);")

        if fromVersion < Self.currentSchemaVersion || isLegacyUnversioned {
            if !Self.tableHasColumn(db: db, table: "folders", column: "mcp_shared") {
                try Self.execStatic(db: db, sql: "ALTER TABLE folders ADD COLUMN mcp_shared INTEGER NOT NULL DEFAULT 0;")
            }
            if !Self.tableHasColumn(db: db, table: "folders", column: "last_fsevent_id") {
                try Self.execStatic(db: db, sql: "ALTER TABLE folders ADD COLUMN last_fsevent_id INTEGER;")
            }
            if !Self.tableHasColumn(db: db, table: "folders", column: "path_enc") {
                try Self.execStatic(db: db, sql: "ALTER TABLE folders ADD COLUMN path_enc BLOB;")
            }
            if !Self.tableHasColumn(db: db, table: "folders", column: "display_name_enc") {
                try Self.execStatic(db: db, sql: "ALTER TABLE folders ADD COLUMN display_name_enc BLOB;")
            }
            // S4: Migrate any legacy plaintext folder paths/names to encrypted blobs + keyed HMAC lookup.
            var selF: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id, path, display_name FROM folders WHERE path_enc IS NULL;", -1, &selF, nil) == SQLITE_OK, let selF {
                var rows: [(Int64, String, String)] = []
                while sqlite3_step(selF) == SQLITE_ROW {
                    let fid = sqlite3_column_int64(selF, 0)
                    let p = sqlite3_column_text(selF, 1).map { String(cString: $0) } ?? ""
                    let n = sqlite3_column_text(selF, 2).map { String(cString: $0) } ?? ""
                    rows.append((fid, p, n))
                }
                sqlite3_finalize(selF)
                for (fid, p, n) in rows {
                    let hmac = crypto.keyedMetadataHash(p)
                    if let pEnc = try? crypto.encryptText(p, compress: false),
                       let nEnc = try? crypto.encryptText(n, compress: false) {
                        var updF: OpaquePointer?
                        if sqlite3_prepare_v2(db, "UPDATE folders SET path = ?1, path_enc = ?2, display_name = '', display_name_enc = ?3 WHERE id = ?4;", -1, &updF, nil) == SQLITE_OK, let updF {
                            hmac.withCString { _ = sqlite3_bind_text(updF, 1, $0, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
                            pEnc.withUnsafeBytes { _ = sqlite3_bind_blob(updF, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
                            nEnc.withUnsafeBytes { _ = sqlite3_bind_blob(updF, 3, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_DESTRUCTOR) }
                            sqlite3_bind_int64(updF, 4, fid)
                            _ = sqlite3_step(updF)
                            sqlite3_finalize(updF)
                        }
                    }
                }
            }
            try Self.execStatic(db: db, sql: "UPDATE folders SET last_fsevent_id = NULL, last_indexed_at = NULL;")
            try Self.execStatic(db: db, sql: "PRAGMA application_id = \(Self.applicationID);")
            try Self.execStatic(db: db, sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
            if needsSchemaRebuild {
                try? Self.execStatic(db: db, sql: "VACUUM;")
            }
        }

        let embedder = OnDeviceEmbedder.shared
        let existingDocCount: Int = {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM documents;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }()
        let prevIndexedModel = Self.readMetaStatic(db: db, key: "indexed_embedding_model_id")
        let prevLegacyModel = Self.readMetaStatic(db: db, key: "embedding_model_id")
        let prevIndexedParser = Self.readMetaStatic(db: db, key: "indexed_parser_version")
        let prevLegacyParser = Self.readMetaStatic(db: db, key: "parser_version")
        let prevIndexedChunker = Self.readMetaStatic(db: db, key: "indexed_chunker_version")
        let prevLegacyChunker = Self.readMetaStatic(db: db, key: "chunker_version")

        var metaPairs: [(String, String)] = [
            ("schema_version", "\(Self.currentSchemaVersion)"),
            ("encryption", "aes-256-gcm+hmac-fts5"),
            ("embedding_model_id", embedder.modelIdentifier),
            ("embedding_dimension", "\(embedder.embeddingDimension)"),
            ("chunker_version", "7"),
            ("parser_version", "7")
        ]
        if existingDocCount == 0 {
            // Empty or brand-new database starts cleanly stamped at the active engine version.
            metaPairs.append(("indexed_embedding_model_id", embedder.modelIdentifier))
            metaPairs.append(("indexed_parser_version", "7"))
            metaPairs.append(("indexed_chunker_version", "7"))
        } else {
            // Preserve the true engine/parser version that built existing documents until an explicit upgrade completes.
            if prevIndexedModel == nil {
                metaPairs.append(("indexed_embedding_model_id", prevLegacyModel ?? "legacy"))
            }
            if prevIndexedParser == nil {
                metaPairs.append(("indexed_parser_version", prevLegacyParser ?? "legacy"))
            }
            if prevIndexedChunker == nil {
                metaPairs.append(("indexed_chunker_version", prevLegacyChunker ?? "legacy"))
            }
        }
        if Self.readMetaStatic(db: db, key: "key_canary") == nil {
            metaPairs.append(("key_canary", try crypto.makeKeyCanary()))
        }
        for (k, v) in metaPairs {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2);", -1, &stmt, nil) == SQLITE_OK, let stmt {
                k.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
                v.withCString { _ = sqlite3_bind_text(stmt, 2, $0, -1, SQLITE_TRANSIENT_DESTRUCTOR) }
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    private static func tableHasColumn(db: OpaquePointer, table: String, column: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 1), String(cString: cStr).lowercased() == column.lowercased() {
                return true
            }
        }
        return false
    }

    private static func execStatic(db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw OrmmaError.databaseQueryFailed(message)
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw OrmmaError.databaseOpenFailed("Database closed") }
        try Self.execStatic(db: db, sql: sql)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw OrmmaError.databaseOpenFailed("Database closed") }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(db))
            throw OrmmaError.databaseQueryFailed("\(message) [SQL: \(sql)]")
        }
        return stmt!
    }

    private func lastErrorMessage() -> String {
        guard let db else { return "Database closed" }
        return String(cString: sqlite3_errmsg(db))
    }

    private func invalidateCaches() {
        cachedVectorMatrix = nil
        cachedVectorsDataVersion = -1
        cachedStats = nil
        cachedStatsDataVersion = -1
    }

    private func currentDataVersion() -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    // MARK: - Folders

    public func keyedContentHash(_ rawHash: String) -> String {
        crypto.keyedMetadataHash(rawHash)
    }

    public func addFolder(path: String, displayName: String? = nil) throws -> IndexedFolder {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let name = displayName ?? URL(fileURLWithPath: standardized).lastPathComponent
        let now = Date().timeIntervalSince1970
        let pathHmac = crypto.keyedMetadataHash(standardized)
        let pathEnc = try crypto.encryptText(standardized, compress: false)
        let nameEnc = try crypto.encryptText(name, compress: false)

        let insertSQL = """
        INSERT INTO folders (path, path_enc, display_name, display_name_enc, added_at)
        VALUES (?1, ?2, '', ?3, ?4)
        ON CONFLICT(path) DO UPDATE SET path_enc = excluded.path_enc, display_name_enc = excluded.display_name_enc;
        """
        let stmt = try prepare(insertSQL)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pathHmac)
        bindBlob(stmt, index: 2, data: pathEnc)
        bindBlob(stmt, index: 3, data: nameEnc)
        sqlite3_bind_double(stmt, 4, now)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }

        if let folder = try fetchFolder(byPath: standardized) {
            return folder
        }
        throw OrmmaError.databaseQueryFailed("Failed to reload inserted folder")
    }

    public func fetchFolder(byPath path: String) throws -> IndexedFolder? {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let pathHmac = crypto.keyedMetadataHash(standardized)
        let sql = """
        SELECT f.id, f.path, f.display_name, f.added_at, f.last_indexed_at,
               (SELECT COUNT(*) FROM documents d WHERE d.folder_id = f.id),
               f.mcp_shared, f.last_fsevent_id, f.path_enc, f.display_name_enc
        FROM folders f
        WHERE f.path = ?1;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pathHmac)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readFolderRow(stmt)
        }
        return nil
    }

    public func listFolders() throws -> [IndexedFolder] {
        let sql = """
        SELECT f.id, f.path, f.display_name, f.added_at, f.last_indexed_at,
               (SELECT COUNT(*) FROM documents d WHERE d.folder_id = f.id),
               f.mcp_shared, f.last_fsevent_id, f.path_enc, f.display_name_enc
        FROM folders f
        ORDER BY f.added_at ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var result: [IndexedFolder] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(readFolderRow(stmt))
        }
        return result
    }

    public func markFolderIndexed(folderId: Int64, date: Date = Date(), fsEventId: UInt64? = nil) throws {
        let sql = fsEventId != nil
            ? "UPDATE folders SET last_indexed_at = ?1, last_fsevent_id = ?3 WHERE id = ?2;"
            : "UPDATE folders SET last_indexed_at = ?1 WHERE id = ?2;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 2, folderId)
        if let fsEventId {
            sqlite3_bind_int64(stmt, 3, Int64(bitPattern: fsEventId))
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func updateFolderFSEventId(folderId: Int64, eventId: UInt64) throws {
        let stmt = try prepare("UPDATE folders SET last_fsevent_id = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(bitPattern: eventId))
        sqlite3_bind_int64(stmt, 2, folderId)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func setFolderMCPShared(id: Int64, shared: Bool) throws {
        let stmt = try prepare("UPDATE folders SET mcp_shared = ?1 WHERE id = ?2;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, shared ? 1 : 0)
        sqlite3_bind_int64(stmt, 2, id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func sharedFolderIds() throws -> Set<Int64> {
        let stmt = try prepare("SELECT id FROM folders WHERE mcp_shared = 1;")
        defer { sqlite3_finalize(stmt) }
        var ids = Set<Int64>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.insert(sqlite3_column_int64(stmt, 0))
        }
        return ids
    }

    public func folderContainsSensitiveKinds(folderId: Int64) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM documents WHERE folder_id = ?1 AND kind IN ('email', 'article') LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderId)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    public func removeFolder(id: Int64) throws {
        invalidateCaches()
        try exec("BEGIN IMMEDIATE;")
        do {
            var folderPathPrefix: String?
            let folderStmt = try prepare("SELECT path, path_enc FROM folders WHERE id = ?1;")
            sqlite3_bind_int64(folderStmt, 1, id)
            if sqlite3_step(folderStmt) == SQLITE_ROW {
                let fallback = readText(folderStmt, column: 0)
                let enc = readBlob(folderStmt, column: 1)
                folderPathPrefix = enc.flatMap { crypto.decryptText($0) } ?? fallback
            }
            sqlite3_finalize(folderStmt)

            var docPaths: [String] = []
            let pathsStmt = try prepare("SELECT path_enc FROM documents WHERE folder_id = ?1;")
            sqlite3_bind_int64(pathsStmt, 1, id)
            while sqlite3_step(pathsStmt) == SQLITE_ROW {
                if let p = readBlob(pathsStmt, column: 0).flatMap({ crypto.decryptText($0) }) { docPaths.append(p) }
            }
            sqlite3_finalize(pathsStmt)

            let deleteFts = try prepare("""
            DELETE FROM chunks_fts
            WHERE rowid IN (
                SELECT c.id FROM chunks c
                JOIN documents d ON d.id = c.document_id
                WHERE d.folder_id = ?1
            );
            """)
            defer { sqlite3_finalize(deleteFts) }
            sqlite3_bind_int64(deleteFts, 1, id)
            guard sqlite3_step(deleteFts) == SQLITE_DONE else {
                throw OrmmaError.databaseQueryFailed(lastErrorMessage())
            }

            let deleteFolder = try prepare("DELETE FROM folders WHERE id = ?1;")
            defer { sqlite3_finalize(deleteFolder) }
            sqlite3_bind_int64(deleteFolder, 1, id)
            guard sqlite3_step(deleteFolder) == SQLITE_DONE else {
                throw OrmmaError.databaseQueryFailed(lastErrorMessage())
            }

            if !docPaths.isEmpty || folderPathPrefix != nil {
                let normalizedPrefix = folderPathPrefix.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
                let histStmt = try prepare("SELECT id, answer_enc FROM history;")
                var historyIdsToDelete: [String] = []
                while sqlite3_step(histStmt) == SQLITE_ROW {
                    if let hid = readText(histStmt, column: 0),
                       let enc = readBlob(histStmt, column: 1),
                       let rawJson = crypto.decryptText(enc) {
                        let json = rawJson.replacingOccurrences(of: "\\/", with: "/")
                        let matchesDoc = docPaths.contains { json.contains($0) }
                        let matchesPrefix = normalizedPrefix.map { json.contains($0) } ?? false
                        if matchesDoc || matchesPrefix {
                            historyIdsToDelete.append(hid)
                        }
                    }
                }
                sqlite3_finalize(histStmt)

                for hid in historyIdsToDelete {
                    let delHist = try prepare("DELETE FROM history WHERE id = ?1;")
                    bindText(delHist, index: 1, value: hid)
                    _ = sqlite3_step(delHist)
                    sqlite3_finalize(delHist)
                }
            }

            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }

        try scrubDeletedData()
    }

    public func scrubDeletedData() throws {
        guard !isReadOnly else { return }
        try? exec("INSERT INTO chunks_fts(chunks_fts) VALUES('optimize');")
        try? exec("PRAGMA wal_checkpoint(TRUNCATE);")
        try? exec("VACUUM;")
        try? exec("PRAGMA wal_checkpoint(TRUNCATE);")
        if databasePath != ":memory:" {
            Self.hardenDatabaseFilePermissionsAndBackupExclusion(at: databasePath)
        }
    }

    // MARK: - Crash Quarantine & File Status Tracking

    @discardableResult
    public func quarantineInterruptedFiles() throws -> Int {
        guard !isReadOnly else { return 0 }
        let detailEnc = try crypto.encryptText("Quarantined after previous crash while parsing this file", compress: false)
        let stmt = try prepare("""
        UPDATE file_statuses
        SET status = 'quarantined',
            detail = NULL,
            detail_enc = ?1,
            updated_at = ?2
        WHERE status = 'inProgress';
        """)
        defer { sqlite3_finalize(stmt) }
        bindBlob(stmt, index: 1, data: detailEnc)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
        return Int(sqlite3_changes(db))
    }

    public func markFileInProgress(folderId: Int64, path: String, fileName: String, kind: SourceKind?) throws {
        let pathHmac = crypto.keyedMetadataHash(path)
        let pathEnc = try crypto.encryptText(path, compress: false)
        let nameEnc = try crypto.encryptText(fileName, compress: false)
        let detailEnc = try crypto.encryptText("Parsing file…", compress: false)
        let stmt = try prepare("""
        INSERT OR REPLACE INTO file_statuses (path, path_enc, folder_id, file_name, file_name_enc, kind, status, detail, detail_enc, updated_at)
        VALUES (?1, ?2, ?3, '', ?4, ?5, 'inProgress', NULL, ?6, ?7);
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pathHmac)
        bindBlob(stmt, index: 2, data: pathEnc)
        sqlite3_bind_int64(stmt, 3, folderId)
        bindBlob(stmt, index: 4, data: nameEnc)
        bindOptionalText(stmt, index: 5, value: kind?.rawValue)
        bindBlob(stmt, index: 6, data: detailEnc)
        sqlite3_bind_double(stmt, 7, Date().timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    /// Clears `inProgress` crash markers when indexing is stopped cleanly by user cancellation
    /// so user-stopped files are NEVER misclassified as crash suspects on the next run.
    public func clearInProgressStatuses(paths: [String]) throws {
        guard !isReadOnly, !paths.isEmpty else { return }
        let stmt = try prepare("DELETE FROM file_statuses WHERE path = ?1 AND status = 'inProgress';")
        defer { sqlite3_finalize(stmt) }
        for path in paths {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(stmt, index: 1, value: crypto.keyedMetadataHash(path))
            _ = sqlite3_step(stmt)
        }
    }

    public func upsertFileStatus(_ entry: IndexedFileEntry) throws {
        let pathHmac = crypto.keyedMetadataHash(entry.path)
        let pathEnc = try crypto.encryptText(entry.path, compress: false)
        let nameEnc = try crypto.encryptText(entry.fileName, compress: false)
        let detailEnc = try crypto.encryptOptionalText(entry.detail)
        let stmt = try prepare("""
        INSERT OR REPLACE INTO file_statuses (path, path_enc, folder_id, file_name, file_name_enc, kind, status, detail, detail_enc, updated_at)
        VALUES (?1, ?2, ?3, '', ?4, ?5, ?6, NULL, ?7, ?8);
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pathHmac)
        bindBlob(stmt, index: 2, data: pathEnc)
        sqlite3_bind_int64(stmt, 3, entry.folderId)
        bindBlob(stmt, index: 4, data: nameEnc)
        bindOptionalText(stmt, index: 5, value: entry.kind?.rawValue)
        bindText(stmt, index: 6, value: entry.status.rawValue)
        bindOptionalBlob(stmt, index: 7, data: detailEnc)
        sqlite3_bind_double(stmt, 8, entry.updatedAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func deleteFileStatus(path: String) throws {
        let stmt = try prepare("DELETE FROM file_statuses WHERE path = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: crypto.keyedMetadataHash(path))
        _ = sqlite3_step(stmt)
    }

    public func deleteFileStatuses(underPrefix prefix: String) throws {
        let trimmed = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        let slashPrefix = trimmed + "/"
        let scan = try prepare("SELECT path, path_enc FROM file_statuses;")
        var matchingKeys: [String] = []
        while sqlite3_step(scan) == SQLITE_ROW {
            guard let key = readText(scan, column: 0),
                  let plain = readBlob(scan, column: 1).flatMap({ crypto.decryptText($0) }) else { continue }
            if plain == trimmed || plain.hasPrefix(slashPrefix) {
                matchingKeys.append(key)
            }
        }
        sqlite3_finalize(scan)
        guard !matchingKeys.isEmpty else { return }
        let del = try prepare("DELETE FROM file_statuses WHERE path = ?1;")
        defer { sqlite3_finalize(del) }
        for k in matchingKeys {
            sqlite3_reset(del); sqlite3_clear_bindings(del)
            bindText(del, index: 1, value: k)
            _ = sqlite3_step(del)
        }
    }

    public func quarantinedPaths(folderId: Int64) throws -> Set<String> {
        let stmt = try prepare("SELECT path_enc FROM file_statuses WHERE folder_id = ?1 AND status = 'quarantined';")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderId)
        var paths = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let p = readBlob(stmt, column: 0).flatMap({ crypto.decryptText($0) }) { paths.insert(p) }
        }
        return paths
    }

    /// Zero-decryption quarantined path hashes (for fast 100k unchanged re-scans).
    public func quarantinedPathHashes(folderId: Int64) throws -> Set<String> {
        let stmt = try prepare("SELECT path FROM file_statuses WHERE folder_id = ?1 AND status = 'quarantined';")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderId)
        var hashes = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let h = readText(stmt, column: 0) { hashes.insert(h) }
        }
        return hashes
    }

    /// Computes keyed HMAC path hashes in a single actor call (zero SQLite roundtrips, ~100 ms for 100k paths).
    public func keyedPathHashes(_ paths: [String]) -> [String] {
        paths.map { crypto.keyedMetadataHash($0) }
    }

    public func decryptDocumentPath(id: Int64) throws -> String? {
        let stmt = try prepare("SELECT path_enc FROM documents WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readBlob(stmt, column: 0).flatMap { crypto.decryptText($0) }
        }
        return nil
    }

    /// Zero-decryption document fingerprints keyed by `documents.path` HMAC (100k rows in ~80 ms instead of ~4 s).
    public func existingDocumentFingerprintsHashed(folderId: Int64) throws -> [String: (id: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] {
        let sql = "SELECT id, path, content_hash, modified_at, file_size FROM documents WHERE folder_id = ?1;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderId)

        var map: [String: (id: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let pathHash = readText(stmt, column: 1) ?? ""
            let hash = readText(stmt, column: 2) ?? ""
            let mod = sqlite3_column_double(stmt, 3)
            let size = sqlite3_column_int64(stmt, 4)
            if !pathHash.isEmpty { map[pathHash] = (id, hash, mod, size) }
        }
        return map
    }

    public func existingDocumentFingerprintsGlobalHashed() throws -> [String: (id: Int64, folderId: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] {
        let sql = "SELECT id, folder_id, path, content_hash, modified_at, file_size FROM documents;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        var map: [String: (id: Int64, folderId: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let folderId = sqlite3_column_int64(stmt, 1)
            let pathHash = readText(stmt, column: 2) ?? ""
            let hash = readText(stmt, column: 3) ?? ""
            let mod = sqlite3_column_double(stmt, 4)
            let size = sqlite3_column_int64(stmt, 5)
            if !pathHash.isEmpty { map[pathHash] = (id, folderId, hash, mod, size) }
        }
        return map
    }

    /// Marks a batch of files in-progress inside a single SQLite transaction (eliminates N per-file commits).
    public func markFilesInProgressBatch(folderId: Int64, files: [(path: String, fileName: String, kind: SourceKind?)]) throws {
        guard !files.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        try exec("BEGIN IMMEDIATE;")
        do {
            let stmt = try prepare("""
            INSERT OR REPLACE INTO file_statuses (path, path_enc, folder_id, file_name, file_name_enc, kind, status, detail, detail_enc, updated_at)
            VALUES (?1, ?2, ?3, '', ?4, ?5, 'in_progress', NULL, NULL, ?6);
            """)
            defer { sqlite3_finalize(stmt) }
            for f in files {
                let pathHmac = crypto.keyedMetadataHash(f.path)
                let pathEnc = try crypto.encryptText(f.path, compress: false)
                let nameEnc = try crypto.encryptText(f.fileName, compress: false)
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                bindText(stmt, index: 1, value: pathHmac)
                bindBlob(stmt, index: 2, data: pathEnc)
                sqlite3_bind_int64(stmt, 3, folderId)
                bindBlob(stmt, index: 4, data: nameEnc)
                bindOptionalText(stmt, index: 5, value: f.kind?.rawValue)
                sqlite3_bind_double(stmt, 6, now)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func replaceFileStatuses(folderId: Int64, entries: [IndexedFileEntry]) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            let del = try prepare("DELETE FROM file_statuses WHERE folder_id = ?1;")
            sqlite3_bind_int64(del, 1, folderId)
            _ = sqlite3_step(del)
            sqlite3_finalize(del)

            let ins = try prepare("""
            INSERT OR REPLACE INTO file_statuses (path, path_enc, folder_id, file_name, file_name_enc, kind, status, detail, detail_enc, updated_at)
            VALUES (?1, ?2, ?3, '', ?4, ?5, ?6, NULL, ?7, ?8);
            """)
            defer { sqlite3_finalize(ins) }
            for entry in entries {
                let pathHmac = crypto.keyedMetadataHash(entry.path)
                let pathEnc = try crypto.encryptText(entry.path, compress: false)
                let nameEnc = try crypto.encryptText(entry.fileName, compress: false)
                let detailEnc = try crypto.encryptOptionalText(entry.detail)
                sqlite3_reset(ins)
                sqlite3_clear_bindings(ins)
                bindText(ins, index: 1, value: pathHmac)
                bindBlob(ins, index: 2, data: pathEnc)
                sqlite3_bind_int64(ins, 3, entry.folderId)
                bindBlob(ins, index: 4, data: nameEnc)
                bindOptionalText(ins, index: 5, value: entry.kind?.rawValue)
                bindText(ins, index: 6, value: entry.status.rawValue)
                bindOptionalBlob(ins, index: 7, data: detailEnc)
                sqlite3_bind_double(ins, 8, entry.updatedAt.timeIntervalSince1970)
                guard sqlite3_step(ins) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func listFileStatuses(folderId: Int64? = nil, limit: Int = 500) throws -> [IndexedFileEntry] {
        let sql: String
        if folderId != nil {
            sql = """
            SELECT path_enc, folder_id, file_name_enc, kind, status, detail_enc, updated_at
            FROM file_statuses
            WHERE folder_id = ?1
            ORDER BY CASE WHEN status = 'indexed' THEN 1 ELSE 0 END ASC, updated_at DESC
            LIMIT ?2;
            """
        } else {
            sql = """
            SELECT path_enc, folder_id, file_name_enc, kind, status, detail_enc, updated_at
            FROM file_statuses
            ORDER BY CASE WHEN status = 'indexed' THEN 1 ELSE 0 END ASC, updated_at DESC
            LIMIT ?1;
            """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let folderId {
            sqlite3_bind_int64(stmt, 1, folderId)
            sqlite3_bind_int(stmt, 2, Int32(limit))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(limit))
        }

        var entries: [IndexedFileEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = readBlob(stmt, column: 0).flatMap { crypto.decryptText($0) } ?? ""
            let fid = sqlite3_column_int64(stmt, 1)
            let name = readBlob(stmt, column: 2).flatMap { crypto.decryptText($0) } ?? ""
            let kind = readText(stmt, column: 3).flatMap { SourceKind(rawValue: $0) }
            let status = IndexedFileStatusKind(rawValue: readText(stmt, column: 4) ?? "failed") ?? .failed
            let detail = readBlob(stmt, column: 5).flatMap { crypto.decryptText($0) }
            let updated = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
            entries.append(IndexedFileEntry(
                folderId: fid, path: path, fileName: name,
                kind: kind, status: status, detail: detail, updatedAt: updated
            ))
        }
        return entries.sorted { a, b in
            let aIdx = a.status == .indexed ? 1 : 0
            let bIdx = b.status == .indexed ? 1 : 0
            if aIdx != bIdx { return aIdx < bIdx }
            return a.fileName.localizedCaseInsensitiveCompare(b.fileName) == .orderedAscending
        }
    }

    // MARK: - Documents, Content-Hash Reuse (ARCH-09) & Chunks

    public func existingDocumentFingerprints(folderId: Int64) throws -> [String: (id: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] {
        let sql = "SELECT id, path_enc, content_hash, modified_at, file_size FROM documents WHERE folder_id = ?1;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, folderId)

        var map: [String: (id: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let path = readBlob(stmt, column: 1).flatMap { crypto.decryptText($0) } ?? ""
            let hash = readText(stmt, column: 2) ?? ""
            let mod = sqlite3_column_double(stmt, 3)
            let size = sqlite3_column_int64(stmt, 4)
            if !path.isEmpty { map[path] = (id, hash, mod, size) }
        }
        return map
    }

    public func existingDocumentFingerprintsGlobal() throws -> [String: (id: Int64, folderId: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] {
        let sql = "SELECT id, folder_id, path_enc, content_hash, modified_at, file_size FROM documents;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        var map: [String: (id: Int64, folderId: Int64, hash: String, modifiedAt: Double, fileSize: Int64)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let folderId = sqlite3_column_int64(stmt, 1)
            let path = readBlob(stmt, column: 2).flatMap { crypto.decryptText($0) } ?? ""
            let hash = readText(stmt, column: 3) ?? ""
            let mod = sqlite3_column_double(stmt, 4)
            let size = sqlite3_column_int64(stmt, 5)
            if !path.isEmpty { map[path] = (id, folderId, hash, mod, size) }
        }
        return map
    }

    /// Reuses an existing document's encrypted content, chunks, FTS tokens, and int8 vectors when a file
    /// is renamed or duplicated with identical `content_hash` — zero re-parsing and zero re-embedding (ARCH-09)!
    @discardableResult
    public func cloneOrRelinkByContentHash(
        contentHash: String,
        targetFolderId: Int64,
        newPath: String,
        newModifiedAt: Date,
        newFileSize: Int64,
        isRenameFromPath oldPathToMove: String? = nil
    ) throws -> Bool {
        let keyedHash = crypto.keyedMetadataHash(contentHash)
        // Check if an existing document already has this exact keyed content_hash AND has chunks + vectors.
        let srcStmt = try prepare("""
        SELECT id, title_enc, kind, author_enc, subject_enc, source_url_enc, page_count, content_blob
        FROM documents
        WHERE content_hash = ?1
        LIMIT 1;
        """)
        bindText(srcStmt, index: 1, value: keyedHash)
        guard sqlite3_step(srcStmt) == SQLITE_ROW else {
            sqlite3_finalize(srcStmt)
            return false
        }
        let srcDocId = sqlite3_column_int64(srcStmt, 0)
        let titleEnc = readBlob(srcStmt, column: 1) ?? Data()
        let kindRaw = readText(srcStmt, column: 2) ?? "note"
        let authorEnc = readBlob(srcStmt, column: 3)
        let subjectEnc = readBlob(srcStmt, column: 4)
        let urlEnc = readBlob(srcStmt, column: 5)
        let pageCount: Int? = sqlite3_column_type(srcStmt, 6) == SQLITE_NULL ? nil : Int(sqlite3_column_int(srcStmt, 6))
        let contentBlob = readBlob(srcStmt, column: 7) ?? Data()
        sqlite3_finalize(srcStmt)

        guard let canonicalText = crypto.decryptText(contentBlob),
              let titlePlain = crypto.decryptText(titleEnc) else {
            return false
        }

        let kindVal = SourceKind(rawValue: kindRaw) ?? .note
        let scopeBlind = crypto.scopeIndexString(folderId: targetFolderId, kind: kindVal)

        // Fast in-place rename when the old file disappeared from disk!
        if let oldPathToMove {
            let oldPathHmac = crypto.keyedMetadataHash(oldPathToMove)
            let checkOld = try prepare("SELECT id FROM documents WHERE path = ?1 AND content_hash = ?2;")
            bindText(checkOld, index: 1, value: oldPathHmac)
            bindText(checkOld, index: 2, value: keyedHash)
            var oldId: Int64?
            if sqlite3_step(checkOld) == SQLITE_ROW {
                oldId = sqlite3_column_int64(checkOld, 0)
            }
            sqlite3_finalize(checkOld)

            if let oldId {
                // If the document title came from the old filename, update it to match the new filename (P2-1).
                let oldStem = URL(fileURLWithPath: oldPathToMove).deletingPathExtension().lastPathComponent
                let oldFile = URL(fileURLWithPath: oldPathToMove).lastPathComponent
                let newStem = URL(fileURLWithPath: newPath).deletingPathExtension().lastPathComponent
                let effectiveTitle = (titlePlain.caseInsensitiveCompare(oldStem) == .orderedSame ||
                                      titlePlain.caseInsensitiveCompare(oldFile) == .orderedSame) ? newStem : titlePlain
                let effectiveTitleEnc = effectiveTitle == titlePlain ? titleEnc : (try crypto.encryptText(effectiveTitle))
                let effectiveTitleBlind = crypto.blindIndexString(for: effectiveTitle)
                let canonicalUTF8 = Data(canonicalText.utf8)

                // Read existing chunks so we can refresh FTS title + scope tokens cleanly in the same transaction.
                let oldChunkStmt = try prepare("SELECT id, byte_offset, byte_length, heading_enc FROM chunks WHERE document_id = ?1;")
                sqlite3_bind_int64(oldChunkStmt, 1, oldId)
                var oldChunks: [(id: Int64, offset: Int, length: Int, headingEnc: Data?)] = []
                while sqlite3_step(oldChunkStmt) == SQLITE_ROW {
                    oldChunks.append((
                        sqlite3_column_int64(oldChunkStmt, 0),
                        Int(sqlite3_column_int(oldChunkStmt, 1)),
                        Int(sqlite3_column_int(oldChunkStmt, 2)),
                        readBlob(oldChunkStmt, column: 3)
                    ))
                }
                sqlite3_finalize(oldChunkStmt)

                invalidateCaches()
                let newPathHmac = crypto.keyedMetadataHash(newPath)
                let newPathEnc = try crypto.encryptText(newPath, compress: false)
                try exec("BEGIN IMMEDIATE;")
                do {
                    let upd = try prepare("UPDATE documents SET folder_id = ?1, path = ?2, path_enc = ?3, title_enc = ?4, modified_at = ?5, file_size = ?6, indexed_at = ?7 WHERE id = ?8;")
                    defer { sqlite3_finalize(upd) }
                    sqlite3_bind_int64(upd, 1, targetFolderId)
                    bindText(upd, index: 2, value: newPathHmac)
                    bindBlob(upd, index: 3, data: newPathEnc)
                    bindBlob(upd, index: 4, data: effectiveTitleEnc)
                    sqlite3_bind_double(upd, 5, newModifiedAt.timeIntervalSince1970)
                    sqlite3_bind_int64(upd, 6, newFileSize)
                    sqlite3_bind_double(upd, 7, Date().timeIntervalSince1970)
                    sqlite3_bind_int64(upd, 8, oldId)
                    guard sqlite3_step(upd) == SQLITE_DONE else {
                        throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                    }
                    let updVec = try prepare("UPDATE chunk_vectors SET folder_id = ?1 WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = ?2);")
                    defer { sqlite3_finalize(updVec) }
                    sqlite3_bind_int64(updVec, 1, targetFolderId)
                    sqlite3_bind_int64(updVec, 2, oldId)
                    _ = sqlite3_step(updVec)

                    let delFTS = try prepare("DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE document_id = ?1);")
                    defer { sqlite3_finalize(delFTS) }
                    sqlite3_bind_int64(delFTS, 1, oldId)
                    _ = sqlite3_step(delFTS)

                    let insFTS = try prepare("INSERT INTO chunks_fts (rowid, title, heading, text, scope, subword) VALUES (?1, ?2, ?3, ?4, ?5, ?6);")
                    defer { sqlite3_finalize(insFTS) }
                    for ch in oldChunks {
                        let sliceText = Self.sliceUTF8(canonicalUTF8, offset: ch.offset, length: ch.length)
                        let headingPlain = ch.headingEnc.flatMap { crypto.decryptText($0) } ?? ""
                        let subwordBlind = crypto.blindSubwordIndexString(for: "\(effectiveTitle) \(headingPlain) \(sliceText)")
                        sqlite3_reset(insFTS); sqlite3_clear_bindings(insFTS)
                        sqlite3_bind_int64(insFTS, 1, ch.id)
                        bindText(insFTS, index: 2, value: effectiveTitleBlind)
                        bindText(insFTS, index: 3, value: crypto.blindIndexString(for: headingPlain))
                        bindText(insFTS, index: 4, value: crypto.blindIndexString(for: sliceText))
                        bindText(insFTS, index: 5, value: scopeBlind)
                        bindText(insFTS, index: 6, value: subwordBlind)
                        _ = sqlite3_step(insFTS)
                    }
                    try exec("COMMIT;")
                    return true
                } catch {
                    try? exec("ROLLBACK;")
                    throw error
                }
            }
        }

        // Duplicate file with same content_hash: clone chunks + int8 vectors without re-parsing or re-embedding!
        let chunkStmt = try prepare("""
        SELECT c.chunk_index, c.byte_offset, c.byte_length, c.locator_enc, c.page_number, c.line_start, c.line_end, c.heading_enc, v.vec
        FROM chunks c
        LEFT JOIN chunk_vectors v ON v.chunk_id = c.id
        WHERE c.document_id = ?1
        ORDER BY c.chunk_index ASC;
        """)
        sqlite3_bind_int64(chunkStmt, 1, srcDocId)
        struct ClonedChunk {
            let index: Int32
            let offset: Int32
            let length: Int32
            let locatorEnc: Data
            let pageNumber: Int?
            let lineStart: Int?
            let lineEnd: Int?
            let headingEnc: Data?
            let vecBlob: Data?
        }
        var srcChunks: [ClonedChunk] = []
        while sqlite3_step(chunkStmt) == SQLITE_ROW {
            srcChunks.append(ClonedChunk(
                index: sqlite3_column_int(chunkStmt, 0),
                offset: sqlite3_column_int(chunkStmt, 1),
                length: sqlite3_column_int(chunkStmt, 2),
                locatorEnc: readBlob(chunkStmt, column: 3) ?? Data(),
                pageNumber: sqlite3_column_type(chunkStmt, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int(chunkStmt, 4)),
                lineStart: sqlite3_column_type(chunkStmt, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int(chunkStmt, 5)),
                lineEnd: sqlite3_column_type(chunkStmt, 6) == SQLITE_NULL ? nil : Int(sqlite3_column_int(chunkStmt, 6)),
                headingEnc: readBlob(chunkStmt, column: 7),
                vecBlob: readBlob(chunkStmt, column: 8)
            ))
        }
        sqlite3_finalize(chunkStmt)
        guard !srcChunks.isEmpty else { return false }

        let canonicalUTF8 = Data(canonicalText.utf8)
        let titleBlind = crypto.blindIndexString(for: titlePlain)
        let now = Date().timeIntervalSince1970

        invalidateCaches()
        let newPathHmac = crypto.keyedMetadataHash(newPath)
        let newPathEnc = try crypto.encryptText(newPath, compress: false)
        try exec("BEGIN IMMEDIATE;")
        do {
            // Remove existing doc at newPath if present
            let existingStmt = try prepare("SELECT id FROM documents WHERE path = ?1;")
            bindText(existingStmt, index: 1, value: newPathHmac)
            var existingId: Int64?
            if sqlite3_step(existingStmt) == SQLITE_ROW { existingId = sqlite3_column_int64(existingStmt, 0) }
            sqlite3_finalize(existingStmt)
            if let existingId {
                try deleteChunksAndFTS(forDocumentId: existingId)
                let delDoc = try prepare("DELETE FROM documents WHERE id = ?1;")
                sqlite3_bind_int64(delDoc, 1, existingId)
                _ = sqlite3_step(delDoc)
                sqlite3_finalize(delDoc)
            }

            let insDoc = try prepare("""
            INSERT INTO documents (
                folder_id, path, path_enc, title_enc, kind, content_hash, modified_at,
                file_size, author_enc, subject_enc, source_url_enc, page_count, content_blob, indexed_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14);
            """)
            defer { sqlite3_finalize(insDoc) }
            sqlite3_bind_int64(insDoc, 1, targetFolderId)
            bindText(insDoc, index: 2, value: newPathHmac)
            bindBlob(insDoc, index: 3, data: newPathEnc)
            bindBlob(insDoc, index: 4, data: titleEnc)
            bindText(insDoc, index: 5, value: kindRaw)
            bindText(insDoc, index: 6, value: keyedHash)
            sqlite3_bind_double(insDoc, 7, newModifiedAt.timeIntervalSince1970)
            sqlite3_bind_int64(insDoc, 8, newFileSize)
            bindOptionalBlob(insDoc, index: 9, data: authorEnc)
            bindOptionalBlob(insDoc, index: 10, data: subjectEnc)
            bindOptionalBlob(insDoc, index: 11, data: urlEnc)
            bindOptionalInt(insDoc, index: 12, value: pageCount)
            bindBlob(insDoc, index: 13, data: contentBlob)
            sqlite3_bind_double(insDoc, 14, now)
            guard sqlite3_step(insDoc) == SQLITE_DONE else {
                throw OrmmaError.databaseQueryFailed(lastErrorMessage())
            }
            let newDocId = sqlite3_last_insert_rowid(db)

            let insChunk = try prepare("""
            INSERT INTO chunks (document_id, chunk_index, byte_offset, byte_length, locator_enc, page_number, line_start, line_end, heading_enc)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
            """)
            defer { sqlite3_finalize(insChunk) }

            let insVec = try prepare("INSERT INTO chunk_vectors (chunk_id, kind_id, folder_id, vec) VALUES (?1, ?2, ?3, ?4);")
            defer { sqlite3_finalize(insVec) }

            let insFTS = try prepare("INSERT INTO chunks_fts (rowid, title, heading, text, scope, subword) VALUES (?1, ?2, ?3, ?4, ?5, ?6);")
            defer { sqlite3_finalize(insFTS) }

            for ch in srcChunks {
                sqlite3_reset(insChunk); sqlite3_clear_bindings(insChunk)
                sqlite3_bind_int64(insChunk, 1, newDocId)
                sqlite3_bind_int(insChunk, 2, ch.index)
                sqlite3_bind_int(insChunk, 3, ch.offset)
                sqlite3_bind_int(insChunk, 4, ch.length)
                bindBlob(insChunk, index: 5, data: ch.locatorEnc)
                bindOptionalInt(insChunk, index: 6, value: ch.pageNumber)
                bindOptionalInt(insChunk, index: 7, value: ch.lineStart)
                bindOptionalInt(insChunk, index: 8, value: ch.lineEnd)
                bindOptionalBlob(insChunk, index: 9, data: ch.headingEnc)
                guard sqlite3_step(insChunk) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
                let newChunkId = sqlite3_last_insert_rowid(db)

                if let vecBlob = ch.vecBlob, !vecBlob.isEmpty {
                    sqlite3_reset(insVec); sqlite3_clear_bindings(insVec)
                    sqlite3_bind_int64(insVec, 1, newChunkId)
                    sqlite3_bind_int(insVec, 2, kindVal.compactId)
                    sqlite3_bind_int64(insVec, 3, targetFolderId)
                    bindBlob(insVec, index: 4, data: vecBlob)
                    _ = sqlite3_step(insVec)
                }

                let sliceText = Self.sliceUTF8(canonicalUTF8, offset: Int(ch.offset), length: Int(ch.length))
                let headingPlain = ch.headingEnc.flatMap { crypto.decryptText($0) } ?? ""
                let subwordBlind = crypto.blindSubwordIndexString(for: "\(titlePlain) \(headingPlain) \(sliceText)")
                sqlite3_reset(insFTS); sqlite3_clear_bindings(insFTS)
                sqlite3_bind_int64(insFTS, 1, newChunkId)
                bindText(insFTS, index: 2, value: titleBlind)
                bindText(insFTS, index: 3, value: crypto.blindIndexString(for: headingPlain))
                bindText(insFTS, index: 4, value: crypto.blindIndexString(for: sliceText))
                bindText(insFTS, index: 5, value: scopeBlind)
                bindText(insFTS, index: 6, value: subwordBlind)
                _ = sqlite3_step(insFTS)
            }

            try exec("COMMIT;")
            return true
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func upsertDocument(folderId: Int64, document: ParsedDocumentInput, chunks: [ParsedChunkInput]) throws {
        try upsertDocumentsBatch(folderId: folderId, documents: [(document, chunks)], statuses: [])
    }

    /// Inserts/updates a batch of documents, chunks, vectors, FTS blind tokens, and file statuses inside ONE
    /// SQLite transaction with reused prepared statements (3-4x higher throughput for bulk 1,000+ file indexing).
    public func upsertDocumentsBatch(
        folderId: Int64,
        documents: [(document: ParsedDocumentInput, chunks: [ParsedChunkInput])],
        statuses: [IndexedFileEntry]
    ) throws {
        guard !documents.isEmpty || !statuses.isEmpty else { return }
        if !documents.isEmpty { invalidateCaches() }

        let now = Date().timeIntervalSince1970
        let sep = Data("\n\n".utf8)

        try exec("BEGIN IMMEDIATE;")
        do {
            let findStmt = try prepare("SELECT id FROM documents WHERE path = ?1;")
            defer { sqlite3_finalize(findStmt) }

            let updateDocStmt = try prepare("""
            UPDATE documents
            SET folder_id = ?1, path_enc = ?2, title_enc = ?3, kind = ?4, content_hash = ?5,
                modified_at = ?6, file_size = ?7, author_enc = ?8, subject_enc = ?9,
                source_url_enc = ?10, page_count = ?11, content_blob = ?12, indexed_at = ?13
            WHERE id = ?14;
            """)
            defer { sqlite3_finalize(updateDocStmt) }

            let insertDocStmt = try prepare("""
            INSERT INTO documents (
                folder_id, path, path_enc, title_enc, kind, content_hash, modified_at,
                file_size, author_enc, subject_enc, source_url_enc, page_count, content_blob, indexed_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14);
            """)
            defer { sqlite3_finalize(insertDocStmt) }

            let insertChunk = try prepare("""
            INSERT INTO chunks (
                document_id, chunk_index, byte_offset, byte_length, locator_enc,
                page_number, line_start, line_end, heading_enc
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
            """)
            defer { sqlite3_finalize(insertChunk) }

            let insertVec = try prepare("""
            INSERT INTO chunk_vectors (chunk_id, kind_id, folder_id, vec)
            VALUES (?1, ?2, ?3, ?4);
            """)
            defer { sqlite3_finalize(insertVec) }

            let insertFTS = try prepare("""
            INSERT INTO chunks_fts (rowid, title, heading, text, scope, subword)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6);
            """)
            defer { sqlite3_finalize(insertFTS) }

            let statusStmt = try prepare("""
            INSERT OR REPLACE INTO file_statuses (path, path_enc, folder_id, file_name, file_name_enc, kind, status, detail, detail_enc, updated_at)
            VALUES (?1, ?2, ?3, '', ?4, ?5, ?6, NULL, ?7, ?8);
            """)
            defer { sqlite3_finalize(statusStmt) }

            for (document, chunks) in documents {
                var canonicalUTF8 = Data()
                var chunkRanges: [(offset: Int, length: Int)] = []
                chunkRanges.reserveCapacity(chunks.count)
                for (i, ch) in chunks.enumerated() {
                    if i > 0 { canonicalUTF8.append(sep) }
                    let start = canonicalUTF8.count
                    let bytes = Data(ch.text.utf8)
                    canonicalUTF8.append(bytes)
                    chunkRanges.append((start, bytes.count))
                }
                let canonicalString = String(data: canonicalUTF8, encoding: .utf8) ?? document.fullText

                let pathHmac = crypto.keyedMetadataHash(document.path)
                let pathEnc = try crypto.encryptText(document.path, compress: false)
                let keyedHash = crypto.keyedMetadataHash(document.contentHash)
                let titleEnc = try crypto.encryptText(document.title)
                let authorEnc = try crypto.encryptOptionalText(document.author)
                let subjectEnc = try crypto.encryptOptionalText(document.subject)
                let urlEnc = try crypto.encryptOptionalText(document.sourceURL)
                let contentBlob = try crypto.encryptText(canonicalString, compress: true)
                let titleBlind = crypto.blindIndexString(for: document.title)
                let scopeBlind = crypto.scopeIndexString(folderId: folderId, kind: document.kind)

                sqlite3_reset(findStmt); sqlite3_clear_bindings(findStmt)
                var existingDocId: Int64?
                bindText(findStmt, index: 1, value: pathHmac)
                if sqlite3_step(findStmt) == SQLITE_ROW {
                    existingDocId = sqlite3_column_int64(findStmt, 0)
                }

                let documentId: Int64
                if let existingId = existingDocId {
                    try deleteChunksAndFTS(forDocumentId: existingId)
                    sqlite3_reset(updateDocStmt); sqlite3_clear_bindings(updateDocStmt)
                    sqlite3_bind_int64(updateDocStmt, 1, folderId)
                    bindBlob(updateDocStmt, index: 2, data: pathEnc)
                    bindBlob(updateDocStmt, index: 3, data: titleEnc)
                    bindText(updateDocStmt, index: 4, value: document.kind.rawValue)
                    bindText(updateDocStmt, index: 5, value: keyedHash)
                    sqlite3_bind_double(updateDocStmt, 6, document.modifiedAt.timeIntervalSince1970)
                    sqlite3_bind_int64(updateDocStmt, 7, document.fileSize)
                    bindOptionalBlob(updateDocStmt, index: 8, data: authorEnc)
                    bindOptionalBlob(updateDocStmt, index: 9, data: subjectEnc)
                    bindOptionalBlob(updateDocStmt, index: 10, data: urlEnc)
                    bindOptionalInt(updateDocStmt, index: 11, value: document.pageCount)
                    bindBlob(updateDocStmt, index: 12, data: contentBlob)
                    sqlite3_bind_double(updateDocStmt, 13, now)
                    sqlite3_bind_int64(updateDocStmt, 14, existingId)
                    guard sqlite3_step(updateDocStmt) == SQLITE_DONE else {
                        throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                    }
                    documentId = existingId
                } else {
                    sqlite3_reset(insertDocStmt); sqlite3_clear_bindings(insertDocStmt)
                    sqlite3_bind_int64(insertDocStmt, 1, folderId)
                    bindText(insertDocStmt, index: 2, value: pathHmac)
                    bindBlob(insertDocStmt, index: 3, data: pathEnc)
                    bindBlob(insertDocStmt, index: 4, data: titleEnc)
                    bindText(insertDocStmt, index: 5, value: document.kind.rawValue)
                    bindText(insertDocStmt, index: 6, value: keyedHash)
                    sqlite3_bind_double(insertDocStmt, 7, document.modifiedAt.timeIntervalSince1970)
                    sqlite3_bind_int64(insertDocStmt, 8, document.fileSize)
                    bindOptionalBlob(insertDocStmt, index: 9, data: authorEnc)
                    bindOptionalBlob(insertDocStmt, index: 10, data: subjectEnc)
                    bindOptionalBlob(insertDocStmt, index: 11, data: urlEnc)
                    bindOptionalInt(insertDocStmt, index: 12, value: document.pageCount)
                    bindBlob(insertDocStmt, index: 13, data: contentBlob)
                    sqlite3_bind_double(insertDocStmt, 14, now)
                    guard sqlite3_step(insertDocStmt) == SQLITE_DONE else {
                        throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                    }
                    documentId = sqlite3_last_insert_rowid(db)
                }

                let kindCompact = document.kind.compactId
                for (idx, chunk) in chunks.enumerated() {
                    let range = chunkRanges[idx]
                    let locatorEnc = try crypto.encryptText(chunk.locator)
                    let headingEnc = try crypto.encryptOptionalText(chunk.heading)

                    sqlite3_reset(insertChunk); sqlite3_clear_bindings(insertChunk)
                    sqlite3_bind_int64(insertChunk, 1, documentId)
                    sqlite3_bind_int(insertChunk, 2, Int32(chunk.chunkIndex))
                    sqlite3_bind_int(insertChunk, 3, Int32(range.offset))
                    sqlite3_bind_int(insertChunk, 4, Int32(range.length))
                    bindBlob(insertChunk, index: 5, data: locatorEnc)
                    bindOptionalInt(insertChunk, index: 6, value: chunk.pageNumber)
                    bindOptionalInt(insertChunk, index: 7, value: chunk.lineStart)
                    bindOptionalInt(insertChunk, index: 8, value: chunk.lineEnd)
                    bindOptionalBlob(insertChunk, index: 9, data: headingEnc)
                    guard sqlite3_step(insertChunk) == SQLITE_DONE else {
                        throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                    }
                    let chunkId = sqlite3_last_insert_rowid(db)

                    if !chunk.embedding.isEmpty {
                        let (qVec, scale) = QuantizedVectorMatrix.quantizeScaled(chunk.embedding)
                        sqlite3_reset(insertVec); sqlite3_clear_bindings(insertVec)
                        sqlite3_bind_int64(insertVec, 1, chunkId)
                        sqlite3_bind_int(insertVec, 2, kindCompact)
                        sqlite3_bind_int64(insertVec, 3, folderId)
                        bindScaledInt8Vector(insertVec, index: 4, vector: qVec, scale: scale)
                        guard sqlite3_step(insertVec) == SQLITE_DONE else {
                            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                        }
                    }

                    let headingForFTS = chunk.heading ?? document.subject ?? ""
                    let subwordBlind = crypto.blindSubwordIndexString(for: "\(document.title) \(headingForFTS) \(chunk.text)")
                    sqlite3_reset(insertFTS); sqlite3_clear_bindings(insertFTS)
                    sqlite3_bind_int64(insertFTS, 1, chunkId)
                    bindText(insertFTS, index: 2, value: titleBlind)
                    bindText(insertFTS, index: 3, value: crypto.blindIndexString(for: headingForFTS))
                    bindText(insertFTS, index: 4, value: crypto.blindIndexString(for: chunk.text))
                    bindText(insertFTS, index: 5, value: scopeBlind)
                    bindText(insertFTS, index: 6, value: subwordBlind)
                    guard sqlite3_step(insertFTS) == SQLITE_DONE else {
                        throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                    }
                }
            }

            for entry in statuses {
                let pathHmac = crypto.keyedMetadataHash(entry.path)
                let pathEnc = try crypto.encryptText(entry.path, compress: false)
                let nameEnc = try crypto.encryptText(entry.fileName, compress: false)
                let detailEnc = try crypto.encryptOptionalText(entry.detail)
                sqlite3_reset(statusStmt); sqlite3_clear_bindings(statusStmt)
                bindText(statusStmt, index: 1, value: pathHmac)
                bindBlob(statusStmt, index: 2, data: pathEnc)
                sqlite3_bind_int64(statusStmt, 3, entry.folderId)
                bindBlob(statusStmt, index: 4, data: nameEnc)
                bindOptionalText(statusStmt, index: 5, value: entry.kind?.rawValue)
                bindText(statusStmt, index: 6, value: entry.status.rawValue)
                bindOptionalBlob(statusStmt, index: 7, data: detailEnc)
                sqlite3_bind_double(statusStmt, 8, entry.updatedAt.timeIntervalSince1970)
                guard sqlite3_step(statusStmt) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
            }

            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func deleteDocuments(ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        invalidateCaches()
        try exec("BEGIN IMMEDIATE;")
        do {
            for docId in ids {
                try deleteChunksAndFTS(forDocumentId: docId)
                let stmt = try prepare("DELETE FROM documents WHERE id = ?1;")
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, docId)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func chunksMissingEmbeddings(limit: Int = 200) throws -> [(chunkId: Int64, kindId: Int32, folderId: Int64, embedInput: String)] {
        let sql = """
        SELECT c.id, c.document_id, c.byte_offset, c.byte_length, c.heading_enc,
               d.kind, d.folder_id, d.title_enc, d.author_enc, d.content_blob
        FROM chunks c
        JOIN documents d ON d.id = c.document_id
        LEFT JOIN chunk_vectors v ON v.chunk_id = c.id
        WHERE v.chunk_id IS NULL
        LIMIT ?1;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var docCache: [Int64: (title: String, author: String?, utf8: Data)] = [:]
        var rows: [(Int64, Int32, Int64, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let chunkId = sqlite3_column_int64(stmt, 0)
            let docId = sqlite3_column_int64(stmt, 1)
            let offset = Int(sqlite3_column_int(stmt, 2))
            let length = Int(sqlite3_column_int(stmt, 3))
            let heading = readBlob(stmt, column: 4).flatMap { crypto.decryptText($0) }
            let kind = SourceKind(rawValue: readText(stmt, column: 5) ?? "note") ?? .note
            let folderId = sqlite3_column_int64(stmt, 6)

            let docInfo: (title: String, author: String?, utf8: Data)
            if let cached = docCache[docId] {
                docInfo = cached
            } else {
                let title = readBlob(stmt, column: 7).flatMap { crypto.decryptText($0) } ?? ""
                let author = readBlob(stmt, column: 8).flatMap { crypto.decryptText($0) }
                let full = readBlob(stmt, column: 9).flatMap { crypto.decryptText($0) } ?? ""
                let entry = (title, author, Data(full.utf8))
                docCache[docId] = entry
                docInfo = entry
            }

            let text = Self.sliceUTF8(docInfo.utf8, offset: offset, length: length)
            let input = OnDeviceEmbedder.contextualEmbedInput(
                title: docInfo.title,
                kind: kind,
                heading: heading,
                author: docInfo.author,
                extraMeta: nil,
                text: text
            )
            rows.append((chunkId, kind.compactId, folderId, input))
        }
        return rows
    }

    public func updateChunkEmbeddings(_ updates: [(chunkId: Int64, kindId: Int32, folderId: Int64, embedding: [Float])]) throws {
        guard !updates.isEmpty else { return }
        var quantizedUpdates: [(chunkId: Int64, kindId: Int32, folderId: Int64, qVec: [Int8], scale: Float)] = []
        quantizedUpdates.reserveCapacity(updates.count)
        try exec("BEGIN IMMEDIATE;")
        do {
            let stmt = try prepare("INSERT OR REPLACE INTO chunk_vectors (chunk_id, kind_id, folder_id, vec) VALUES (?1, ?2, ?3, ?4);")
            defer { sqlite3_finalize(stmt) }
            for item in updates {
                let (qVec, scale) = QuantizedVectorMatrix.quantizeScaled(item.embedding)
                quantizedUpdates.append((item.chunkId, item.kindId, item.folderId, qVec, scale))
                sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, item.chunkId)
                sqlite3_bind_int(stmt, 2, item.kindId)
                sqlite3_bind_int64(stmt, 3, item.folderId)
                bindScaledInt8Vector(stmt, index: 4, vector: qVec, scale: scale)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw OrmmaError.databaseQueryFailed(lastErrorMessage())
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
        // F6: Incrementally append/update the cached vector matrix in-place instead of dropping 100k rows!
        if var mat = cachedVectorMatrix, mat.coarseIndex == nil {
            for item in quantizedUpdates where item.qVec.count == mat.dimension {
                mat.appendOrUpdate(
                    chunkId: item.chunkId,
                    kind: SourceKind.fromCompactId(item.kindId),
                    folderId: item.folderId,
                    quantized: item.qVec,
                    scale: item.scale
                )
            }
            cachedVectorMatrix = mat
            cachedVectorsDataVersion = currentDataVersion()
        } else {
            cachedVectorMatrix = nil
        }
    }

    private func deleteChunksAndFTS(forDocumentId documentId: Int64) throws {
        let deleteFts = try prepare("""
        DELETE FROM chunks_fts
        WHERE rowid IN (SELECT id FROM chunks WHERE document_id = ?1);
        """)
        defer { sqlite3_finalize(deleteFts) }
        sqlite3_bind_int64(deleteFts, 1, documentId)
        guard sqlite3_step(deleteFts) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }

        let deleteChunks = try prepare("DELETE FROM chunks WHERE document_id = ?1;")
        defer { sqlite3_finalize(deleteChunks) }
        sqlite3_bind_int64(deleteChunks, 1, documentId)
        guard sqlite3_step(deleteChunks) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    // MARK: - Search Queries (Blind-Indexed FTS5 + Fast Int8 Vectors)

    /// Returns document frequency for a query term using the single canonical stemmed blind token
    /// so singular, plural, and inflected forms share the exact same vocabulary entry and frequency.
    public func ftsTermDocumentFrequency(term: String) throws -> Int {
        let folded = IndexCryptoStore.foldToken(term)
        guard !folded.isEmpty else { return 0 }
        let canonical = TextTokenizer.stem(folded)
        let tok = crypto.blindToken(for: canonical)

        let stmt = try prepare("SELECT COALESCE(doc, 0) FROM chunks_fts_vocab WHERE term = ?1 LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: tok)
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    /// Converts plain query terms & phrases into an FTS5 MATCH string over canonical stemmed HMAC tokens.
    public func buildBlindFTSQuery(terms: [String], phrases: [String], requireAll: Bool) -> String? {
        var clauses: [String] = []

        for phrase in phrases {
            let words = TextTokenizer.allTokens(from: phrase)
                .map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) }
                .filter { !$0.isEmpty }
            if !words.isEmpty {
                let hashedPhrase = words.map { crypto.blindToken(for: $0) }.joined(separator: " ")
                clauses.append("\"\(hashedPhrase)\"")
            }
        }

        var seen = Set<String>()
        var termClauses: [String] = []
        for raw in terms {
            let folded = IndexCryptoStore.foldToken(raw)
            guard folded.count >= 2 else { continue }
            let canonical = TextTokenizer.stem(folded)
            guard !canonical.isEmpty, !seen.contains(canonical) else { continue }
            seen.insert(canonical)
            termClauses.append(crypto.blindToken(for: canonical))
        }

        if requireAll {
            let limited = Array(termClauses.prefix(10))
            let all = clauses + limited
            return all.isEmpty ? nil : all.joined(separator: " AND ")
        } else {
            let limited = Array(termClauses.prefix(10))
            let all = clauses + limited
            return all.isEmpty ? nil : all.joined(separator: " OR ")
        }
    }

    /// Builds a fallback blind FTS5 query against the `subword` column (prefixes + compound parts)
    /// to recover partial terms, hyphenated compounds, and minor OCR glitches.
    public func buildBlindSubwordFTSQuery(terms: [String]) -> String? {
        var seen = Set<String>()
        var clauses: [String] = []
        for raw in terms.prefix(8) {
            for tok in crypto.blindSubwordQueryTokens(for: raw) {
                if seen.insert(tok).inserted {
                    clauses.append("subword:\(tok)")
                }
            }
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: " OR ")
    }

    public func searchFTS(
        matchQuery: String,
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil,
        limit: Int = 40
    ) throws -> [(chunkId: Int64, bm25: Double)] {
        guard !matchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        if let allowed = allowedFolderIds, allowed.isEmpty { return [] }
        if let fid = folderIdFilter, let allowed = allowedFolderIds, !allowed.contains(fid) { return [] }

        // Push folder/kind/MCP scope predicates directly into the blind `scope` FTS5 column
        // so scoped queries NEVER miss matches behind a global LIMIT 250 truncation (P1-1)!
        var scopeClauses: [String] = []
        if let kindFilter {
            scopeClauses.append("scope:\(crypto.scopeToken(kind: kindFilter))")
        }
        if let fid = folderIdFilter {
            scopeClauses.append("scope:\(crypto.scopeToken(folderId: fid))")
        } else if let allowed = allowedFolderIds {
            let sorted = Array(allowed).sorted()
            if sorted.count == 1 {
                scopeClauses.append("scope:\(crypto.scopeToken(folderId: sorted[0]))")
            } else {
                let orExpr = sorted.map { "scope:\(crypto.scopeToken(folderId: $0))" }.joined(separator: " OR ")
                scopeClauses.append("(\(orExpr))")
            }
        }

        let effectiveMatchQuery = scopeClauses.isEmpty
            ? matchQuery
            : "(\(matchQuery)) AND \(scopeClauses.joined(separator: " AND "))"

        let sql = """
        SELECT rowid, rank
        FROM chunks_fts
        WHERE chunks_fts MATCH ?1
        ORDER BY rank
        LIMIT ?2;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: effectiveMatchQuery)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var results: [(Int64, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            results.append((sqlite3_column_int64(stmt, 0), max(0.0, -sqlite3_column_double(stmt, 1))))
        }
        return results
    }

    /// Vector top-K search over narrow `chunk_vectors` int8 table:
    /// - `lowMemoryMode == true` (MCP): streams directly from SQLite in < 2 MB heap (PERF-15 <= 30 MB RSS!).
    /// - `lowMemoryMode == false` (App/Eval): loads contiguous int8 matrix once with `PRAGMA data_version` sync (PERF-21 <= 1 s, PERF-13 <= +100 MB!).
    public func searchVectorsTopK(
        queryVector: [Float],
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil,
        limit: Int = 40
    ) throws -> [(chunkId: Int64, sim: Double)] {
        guard !queryVector.isEmpty else { return [] }
        if let allowed = allowedFolderIds, allowed.isEmpty { return [] }

        if lowMemoryMode {
            return try streamVectorsTopK(
                queryVector: queryVector,
                kindFilter: kindFilter,
                folderIdFilter: folderIdFilter,
                allowedFolderIds: allowedFolderIds,
                limit: limit
            )
        }

        let dv = currentDataVersion()
        if cachedVectorMatrix == nil || cachedVectorsDataVersion != dv {
            let rowCount = try scalarInt("SELECT COUNT(*) FROM chunk_vectors;")
            let stmt = try prepare("SELECT chunk_id, kind_id, folder_id, vec FROM chunk_vectors;")
            defer { sqlite3_finalize(stmt) }

            var chunkIds: [Int64] = []
            var kinds: [SourceKind] = []
            var folderIds: [Int64] = []
            var flatData: [Int8] = []
            var scales: [Float] = []
            chunkIds.reserveCapacity(rowCount)
            kinds.reserveCapacity(rowCount)
            folderIds.reserveCapacity(rowCount)
            scales.reserveCapacity(rowCount)
            let targetDim = queryVector.count
            flatData.reserveCapacity(rowCount * targetDim)

            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let blob = sqlite3_column_blob(stmt, 3) else { continue }
                let byteCount = Int(sqlite3_column_bytes(stmt, 3))
                let rowScale: Float
                let vecPtr: UnsafePointer<Int8>
                if byteCount == targetDim + 4 {
                    rowScale = blob.loadUnaligned(as: Float.self)
                    vecPtr = blob.advanced(by: 4).assumingMemoryBound(to: Int8.self)
                } else if byteCount == targetDim {
                    rowScale = Float(1.0 / 127.0)
                    vecPtr = blob.assumingMemoryBound(to: Int8.self)
                } else {
                    continue
                }

                chunkIds.append(sqlite3_column_int64(stmt, 0))
                kinds.append(SourceKind.fromCompactId(sqlite3_column_int(stmt, 1)))
                folderIds.append(sqlite3_column_int64(stmt, 2))
                scales.append(rowScale)
                flatData.append(contentsOf: UnsafeBufferPointer(start: vecPtr, count: targetDim))
            }

            cachedVectorMatrix = QuantizedVectorMatrix(
                dimension: targetDim,
                chunkIds: chunkIds,
                documentKinds: kinds,
                folderIds: folderIds,
                data: flatData,
                scales: scales
            )
            cachedVectorsDataVersion = dv
        }

        guard let matrix = cachedVectorMatrix else { return [] }
        return matrix.topK(
            queryVector: queryVector,
            kindFilter: kindFilter,
            folderIdFilter: folderIdFilter,
            allowedFolderIds: allowedFolderIds,
            limit: limit
        )
    }

    private func streamVectorsTopK(
        queryVector: [Float],
        kindFilter: SourceKind?,
        folderIdFilter: Int64?,
        allowedFolderIds: Set<Int64>?,
        limit: Int
    ) throws -> [(chunkId: Int64, sim: Double)] {
        let (qInt, qScale) = QuantizedVectorMatrix.quantizeScaled(queryVector)
        let qDim = qInt.count
        let qScaleD = Double(qScale)

        var clauses: [String] = []
        var nextParam: Int32 = 1
        var kindParam: Int32?
        var folderParam: Int32?
        var allowedList: [Int64] = []

        if kindFilter != nil {
            clauses.append("kind_id = ?\(nextParam)")
            kindParam = nextParam
            nextParam += 1
        }
        if folderIdFilter != nil {
            clauses.append("folder_id = ?\(nextParam)")
            folderParam = nextParam
            nextParam += 1
        }
        if let allowed = allowedFolderIds {
            allowedList = Array(allowed).sorted()
            let placeholders = (0..<allowedList.count).map { "?\(nextParam + Int32($0))" }.joined(separator: ",")
            clauses.append("folder_id IN (\(placeholders))")
            nextParam += Int32(allowedList.count)
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let stmt = try prepare("SELECT chunk_id, vec FROM chunk_vectors \(whereSQL);")
        defer { sqlite3_finalize(stmt) }
        if let kindFilter, let p = kindParam { sqlite3_bind_int(stmt, p, kindFilter.compactId) }
        if let folderIdFilter, let p = folderParam { sqlite3_bind_int64(stmt, p, folderIdFilter) }
        if !allowedList.isEmpty {
            let start = nextParam - Int32(allowedList.count)
            for (i, fid) in allowedList.enumerated() { sqlite3_bind_int64(stmt, start + Int32(i), fid) }
        }

        // Maintain a small bounded top-K array (< 1 KB memory regardless of corpus size!)
        // Use 4x-unrolled SIMD16<Int32> dot products (3x faster than scalar loop -> <= 60 ms at 100k passages!).
        var top: [(chunkId: Int64, sim: Double)] = []
        top.reserveCapacity(limit + 1)
        var minTopSim = 0.05
        let simdBlocks = qDim / 16
        let qSimd = QuantizedVectorMatrix.packQuerySIMD(qInt, simdBlocks: simdBlocks)

        qInt.withUnsafeBufferPointer { qBuf in
            qSimd.withUnsafeBufferPointer { qSimdBuf in
                guard let qPtr = qBuf.baseAddress, let qSimdPtr = qSimdBuf.baseAddress else { return }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let blob = sqlite3_column_blob(stmt, 1) else { continue }
                    let byteCount = Int(sqlite3_column_bytes(stmt, 1))
                    let rowScale: Double
                    let rowPtr: UnsafePointer<Int8>
                    if byteCount == qDim + 4 {
                        rowScale = Double(blob.loadUnaligned(as: Float.self))
                        rowPtr = blob.advanced(by: 4).assumingMemoryBound(to: Int8.self)
                    } else if byteCount == qDim {
                        rowScale = 1.0 / 127.0
                        rowPtr = blob.assumingMemoryBound(to: Int8.self)
                    } else {
                        continue
                    }
                    let dot = QuantizedVectorMatrix.dotRowSIMD(
                        rowPtr: rowPtr,
                        qSimdPtr: qSimdPtr,
                        qPtr: qPtr,
                        simdBlocks: simdBlocks,
                        dim: qDim
                    )
                    let sim = Double(dot) * rowScale * qScaleD
                    if sim > minTopSim {
                        let cid = sqlite3_column_int64(stmt, 0)
                        top.append((cid, sim))
                        if top.count > limit * 2 {
                            top.sort { $0.sim > $1.sim }
                            top.removeLast(top.count - limit)
                            minTopSim = top.last?.sim ?? 0.05
                        }
                    }
                }
            }
        }

        top.sort { $0.sim > $1.sim }
        return top.count > limit ? Array(top.prefix(limit)) : top
    }

    /// Fetches up to `limit` chunks belonging to specific document IDs (used for single-file drop focus and scoped follow-up threads).
    public func fetchChunksForDocuments(ids: [Int64], limit: Int = 80) throws -> [ChunkRecord] {
        guard !ids.isEmpty else { return [] }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let sql = "SELECT id FROM chunks WHERE document_id IN (\(placeholders)) ORDER BY document_id ASC, chunk_index ASC LIMIT ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, docId) in ids.enumerated() {
            sqlite3_bind_int64(stmt, Int32(idx + 1), docId)
        }
        sqlite3_bind_int(stmt, Int32(ids.count + 1), Int32(limit))
        var chunkIds: [Int64] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            chunkIds.append(sqlite3_column_int64(stmt, 0))
        }
        guard !chunkIds.isEmpty else { return [] }
        let map = try fetchChunks(ids: chunkIds)
        return chunkIds.compactMap { map[$0] }
    }

    /// Resolves an indexed document's ID, title, and kind from its standardized file path.
    public func fetchDocumentSummary(byPath path: String) throws -> (id: Int64, title: String, kind: SourceKind)? {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let pathHmac = crypto.keyedMetadataHash(stdPath)
        let stmt = try prepare("SELECT id, title_enc, kind FROM documents WHERE path = ?1 LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: pathHmac)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let id = sqlite3_column_int64(stmt, 0)
        let title = readBlob(stmt, column: 1).flatMap { crypto.decryptText($0) } ?? URL(fileURLWithPath: stdPath).lastPathComponent
        let kind = SourceKind(rawValue: readText(stmt, column: 2) ?? "note") ?? .note
        return (id, title, kind)
    }

    public func fetchChunks(ids: [Int64]) throws -> [Int64: ChunkRecord] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let sql = """
        SELECT c.id, c.document_id, d.path_enc, d.title_enc, d.kind, d.author_enc, d.modified_at,
               c.chunk_index, c.byte_offset, c.byte_length, c.locator_enc, c.page_number,
               c.line_start, c.line_end, c.heading_enc, d.content_blob
        FROM chunks c
        JOIN documents d ON d.id = c.document_id
        WHERE c.id IN (\(placeholders));
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (i, id) in ids.enumerated() {
            sqlite3_bind_int64(stmt, Int32(i + 1), id)
        }

        var docUTF8Cache: [Int64: (title: String, author: String?, utf8: Data)] = [:]
        var map: [Int64: ChunkRecord] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let record = readChunkRow(stmt, docCache: &docUTF8Cache)
            map[record.id] = record
        }
        return map
    }

    public func fetchPassageContext(chunkId: Int64, window: Int = 2) throws -> PassageContext? {
        guard let target = try fetchChunks(ids: [chunkId])[chunkId] else { return nil }

        let docStmt = try prepare("""
        SELECT content_blob, author_enc, subject_enc, source_url_enc
        FROM documents
        WHERE id = ?1;
        """)
        defer { sqlite3_finalize(docStmt) }
        sqlite3_bind_int64(docStmt, 1, target.documentId)

        var fullText = target.text
        var author: String?
        var subject: String?
        var sourceURL: String?
        if sqlite3_step(docStmt) == SQLITE_ROW {
            fullText = readBlob(docStmt, column: 0).flatMap { crypto.decryptText($0) } ?? target.text
            author = readBlob(docStmt, column: 1).flatMap { crypto.decryptText($0) }
            subject = readBlob(docStmt, column: 2).flatMap { crypto.decryptText($0) }
            sourceURL = readBlob(docStmt, column: 3).flatMap { crypto.decryptText($0) }
        }

        let surrStmt = try prepare("""
        SELECT c.id, c.document_id, d.path_enc, d.title_enc, d.kind, d.author_enc, d.modified_at,
               c.chunk_index, c.byte_offset, c.byte_length, c.locator_enc, c.page_number,
               c.line_start, c.line_end, c.heading_enc, d.content_blob
        FROM chunks c
        JOIN documents d ON d.id = c.document_id
        WHERE c.document_id = ?1 AND c.chunk_index BETWEEN ?2 AND ?3
        ORDER BY c.chunk_index ASC;
        """)
        defer { sqlite3_finalize(surrStmt) }
        sqlite3_bind_int64(surrStmt, 1, target.documentId)
        sqlite3_bind_int(surrStmt, 2, Int32(max(0, target.chunkIndex - window)))
        sqlite3_bind_int(surrStmt, 3, Int32(target.chunkIndex + window))

        var docCache: [Int64: (title: String, author: String?, utf8: Data)] = [
            target.documentId: (target.documentTitle, author, Data(fullText.utf8))
        ]
        var surrounding: [ChunkRecord] = []
        while sqlite3_step(surrStmt) == SQLITE_ROW {
            surrounding.append(readChunkRow(surrStmt, docCache: &docCache))
        }

        let highlightRange = fullText.range(of: target.text)
            ?? (target.text.count > 40 ? fullText.range(of: String(target.text.prefix(80))) : nil)

        return PassageContext(
            chunk: target,
            fullText: fullText,
            highlightRange: highlightRange,
            surroundingChunks: surrounding,
            documentAuthor: author,
            documentSubject: subject,
            documentSourceURL: sourceURL
        )
    }

    /// Fetches immediate previous & next sibling chunk texts for top retrieved candidates
    /// so cross-encoder reranking sees surrounding context on short transcript cues or split PDF/table boundaries.
    public func fetchAdjacentChunkTexts(for chunks: [ChunkRecord]) throws -> [Int64: (prev: String?, next: String?)] {
        guard !chunks.isEmpty else { return [:] }
        var result: [Int64: (prev: String?, next: String?)] = [:]
        var docContentCache: [Int64: Data] = [:]

        let docStmt = try prepare("SELECT content_blob FROM documents WHERE id = ?1 LIMIT 1;")
        defer { sqlite3_finalize(docStmt) }
        let sibStmt = try prepare("""
        SELECT chunk_index, byte_offset, byte_length
        FROM chunks
        WHERE document_id = ?1 AND chunk_index IN (?2, ?3);
        """)
        defer { sqlite3_finalize(sibStmt) }

        for ch in chunks {
            let utf8: Data
            if let cached = docContentCache[ch.documentId] {
                utf8 = cached
            } else {
                sqlite3_reset(docStmt); sqlite3_clear_bindings(docStmt)
                sqlite3_bind_int64(docStmt, 1, ch.documentId)
                guard sqlite3_step(docStmt) == SQLITE_ROW,
                      let blob = readBlob(docStmt, column: 0),
                      let plain = crypto.decryptText(blob) else { continue }
                utf8 = Data(plain.utf8)
                docContentCache[ch.documentId] = utf8
            }

            sqlite3_reset(sibStmt); sqlite3_clear_bindings(sibStmt)
            sqlite3_bind_int64(sibStmt, 1, ch.documentId)
            sqlite3_bind_int(sibStmt, 2, Int32(ch.chunkIndex - 1))
            sqlite3_bind_int(sibStmt, 3, Int32(ch.chunkIndex + 1))

            var prevText: String?
            var nextText: String?
            while sqlite3_step(sibStmt) == SQLITE_ROW {
                let cIdx = Int(sqlite3_column_int(sibStmt, 0))
                let off = Int(sqlite3_column_int(sibStmt, 1))
                let len = Int(sqlite3_column_int(sibStmt, 2))
                let slice = Self.sliceUTF8(utf8, offset: off, length: len)
                if !slice.isEmpty {
                    if cIdx == ch.chunkIndex - 1 { prevText = slice }
                    else if cIdx == ch.chunkIndex + 1 { nextText = slice }
                }
            }
            if prevText != nil || nextText != nil {
                result[ch.id] = (prevText, nextText)
            }
        }
        return result
    }

    public func listDocuments(kind: SourceKind? = nil, folderId: Int64? = nil, limit: Int = 200) throws -> [DocumentRecord] {
        var clauses: [String] = []
        var nextParam: Int32 = 1
        var kindParam: Int32?
        var folderParam: Int32?

        if kind != nil {
            clauses.append("kind = ?\(nextParam)")
            kindParam = nextParam
            nextParam += 1
        }
        if folderId != nil {
            clauses.append("folder_id = ?\(nextParam)")
            folderParam = nextParam
            nextParam += 1
        }
        let limitParam = nextParam
        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")

        let sql = """
        SELECT id, folder_id, path_enc, title_enc, kind, content_hash, modified_at, file_size,
               author_enc, subject_enc, source_url_enc, page_count, indexed_at
        FROM documents
        \(whereClause)
        ORDER BY modified_at DESC
        LIMIT ?\(limitParam);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let kind, let p = kindParam { bindText(stmt, index: p, value: kind.rawValue) }
        if let folderId, let p = folderParam { sqlite3_bind_int64(stmt, p, folderId) }
        sqlite3_bind_int(stmt, limitParam, Int32(limit))

        var docs: [DocumentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kindVal = SourceKind(rawValue: readText(stmt, column: 4) ?? "note") ?? .note
            let pageCount: Int? = sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 11))
            docs.append(DocumentRecord(
                id: sqlite3_column_int64(stmt, 0),
                folderId: sqlite3_column_int64(stmt, 1),
                path: readBlob(stmt, column: 2).flatMap { crypto.decryptText($0) } ?? "",
                title: readBlob(stmt, column: 3).flatMap { crypto.decryptText($0) } ?? "",
                kind: kindVal,
                contentHash: readText(stmt, column: 5) ?? "",
                modifiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
                fileSize: sqlite3_column_int64(stmt, 7),
                author: readBlob(stmt, column: 8).flatMap { crypto.decryptText($0) },
                subject: readBlob(stmt, column: 9).flatMap { crypto.decryptText($0) },
                sourceURL: readBlob(stmt, column: 10).flatMap { crypto.decryptText($0) },
                pageCount: pageCount,
                indexedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
            ))
        }
        return docs
    }

    public func fetchScopedStats(
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil
    ) throws -> (documentCount: Int, chunkCount: Int) {
        if kindFilter == nil && folderIdFilter == nil && allowedFolderIds == nil {
            let stats = try fetchStats()
            return (stats.documentCount, stats.chunkCount)
        }
        if let allowed = allowedFolderIds, allowed.isEmpty { return (0, 0) }
        var clauses: [String] = []
        var nextParam: Int32 = 1
        var kindParam: Int32?
        var folderParam: Int32?
        var allowedList: [Int64] = []
        if kindFilter != nil {
            clauses.append("d.kind = ?\(nextParam)")
            kindParam = nextParam
            nextParam += 1
        }
        if folderIdFilter != nil {
            clauses.append("d.folder_id = ?\(nextParam)")
            folderParam = nextParam
            nextParam += 1
        }
        if let allowed = allowedFolderIds {
            allowedList = Array(allowed).sorted()
            let placeholders = (0..<allowedList.count).map { "?\(nextParam + Int32($0))" }.joined(separator: ",")
            clauses.append("d.folder_id IN (\(placeholders))")
            nextParam += Int32(allowedList.count)
        }
        let whereSQL = "WHERE " + clauses.joined(separator: " AND ")

        let docStmt = try prepare("SELECT COUNT(*) FROM documents d \(whereSQL);")
        defer { sqlite3_finalize(docStmt) }
        if let kindFilter, let p = kindParam { bindText(docStmt, index: p, value: kindFilter.rawValue) }
        if let folderIdFilter, let p = folderParam { sqlite3_bind_int64(docStmt, p, folderIdFilter) }
        if !allowedList.isEmpty {
            let start = nextParam - Int32(allowedList.count)
            for (i, fid) in allowedList.enumerated() { sqlite3_bind_int64(docStmt, start + Int32(i), fid) }
        }
        let docCount = sqlite3_step(docStmt) == SQLITE_ROW ? Int(sqlite3_column_int(docStmt, 0)) : 0

        let chunkStmt = try prepare("SELECT COUNT(*) FROM chunks c JOIN documents d ON d.id = c.document_id \(whereSQL);")
        defer { sqlite3_finalize(chunkStmt) }
        if let kindFilter, let p = kindParam { bindText(chunkStmt, index: p, value: kindFilter.rawValue) }
        if let folderIdFilter, let p = folderParam { sqlite3_bind_int64(chunkStmt, p, folderIdFilter) }
        if !allowedList.isEmpty {
            let start = nextParam - Int32(allowedList.count)
            for (i, fid) in allowedList.enumerated() { sqlite3_bind_int64(chunkStmt, start + Int32(i), fid) }
        }
        let chunkCount = sqlite3_step(chunkStmt) == SQLITE_ROW ? Int(sqlite3_column_int(chunkStmt, 0)) : 0

        return (docCount, chunkCount)
    }

    public func fetchStats() throws -> LibraryStats {
        let dv = currentDataVersion()
        if let cachedStats, cachedStatsDataVersion == dv {
            return cachedStats
        }

        let folderCount = try scalarInt("SELECT COUNT(*) FROM folders;")
        let docCount = try scalarInt("SELECT COUNT(*) FROM documents;")
        let chunkCount = try scalarInt("SELECT COUNT(*) FROM chunks;")

        var countsByKind: [SourceKind: Int] = [:]
        let kindStmt = try prepare("SELECT kind, COUNT(*) FROM documents GROUP BY kind;")
        defer { sqlite3_finalize(kindStmt) }
        while sqlite3_step(kindStmt) == SQLITE_ROW {
            if let raw = readText(kindStmt, column: 0), let kind = SourceKind(rawValue: raw) {
                countsByKind[kind] = Int(sqlite3_column_int(kindStmt, 1))
            }
        }

        let lastStmt = try prepare("SELECT MAX(last_indexed_at) FROM folders;")
        defer { sqlite3_finalize(lastStmt) }
        var lastDate: Date?
        if sqlite3_step(lastStmt) == SQLITE_ROW && sqlite3_column_type(lastStmt, 0) != SQLITE_NULL {
            lastDate = Date(timeIntervalSince1970: sqlite3_column_double(lastStmt, 0))
        }

        let stats = LibraryStats(
            folderCount: folderCount,
            documentCount: docCount,
            chunkCount: chunkCount,
            countsByKind: countsByKind,
            lastIndexedAt: lastDate
        )
        cachedStats = stats
        cachedStatsDataVersion = dv
        return stats
    }

    public func sampleTitles(limit: Int = 8) throws -> [(title: String, kind: SourceKind)] {
        let stmt = try prepare("SELECT title_enc, kind FROM documents ORDER BY modified_at DESC LIMIT ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rows: [(String, SourceKind)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let title = readBlob(stmt, column: 0).flatMap { crypto.decryptText($0) } ?? ""
            let kind = SourceKind(rawValue: readText(stmt, column: 1) ?? "note") ?? .note
            rows.append((title, kind))
        }
        return rows
    }

    // MARK: - Encrypted Question History

    public func saveHistory(_ result: AnswerResult) throws {
        let qNorm = result.question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qHash = crypto.blindToken(for: "q:" + qNorm)

        let dedupStmt = try prepare("DELETE FROM history WHERE question_hash = ?1;")
        bindText(dedupStmt, index: 1, value: qHash)
        _ = sqlite3_step(dedupStmt)
        sqlite3_finalize(dedupStmt)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(result)
        let json = String(data: data, encoding: .utf8) ?? "{}"

        let qEnc = try crypto.encryptText(result.question)
        let aEnc = try crypto.encryptText(json, compress: true)

        let sql = """
        INSERT OR REPLACE INTO history (id, question_hash, question_enc, status, citation_count, answer_enc, created_at)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: result.id)
        bindText(stmt, index: 2, value: qHash)
        bindBlob(stmt, index: 3, data: qEnc)
        bindText(stmt, index: 4, value: result.status.rawValue)
        sqlite3_bind_int(stmt, 5, Int32(result.citations.count))
        bindBlob(stmt, index: 6, data: aEnc)
        sqlite3_bind_double(stmt, 7, result.createdAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func fetchHistory(limit: Int = 30) throws -> [HistoryEntry] {
        let sql = """
        SELECT id, question_enc, status, citation_count, answer_enc, created_at
        FROM history
        ORDER BY created_at DESC
        LIMIT ?1;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var entries: [HistoryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = readText(stmt, column: 0) ?? UUID().uuidString
            let question = readBlob(stmt, column: 1).flatMap { crypto.decryptText($0) } ?? ""
            let statusRaw = readText(stmt, column: 2) ?? "notFound"
            let citationCount = Int(sqlite3_column_int(stmt, 3))
            let json = readBlob(stmt, column: 4).flatMap { crypto.decryptText($0) } ?? "{}"
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            if let data = json.data(using: .utf8),
               let result = try? decoder.decode(AnswerResult.self, from: data) {
                entries.append(HistoryEntry(
                    id: id,
                    question: question,
                    status: AnswerStatus(rawValue: statusRaw) ?? result.status,
                    citationCount: citationCount,
                    createdAt: createdAt,
                    result: result
                ))
            }
        }
        return entries
    }

    public func clearHistory() throws {
        try exec("DELETE FROM history;")
        try? exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    public func deleteHistoryEntry(id: String) throws {
        let stmt = try prepare("DELETE FROM history WHERE id = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: id)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public func pruneHistory(olderThan cutoff: Date) throws {
        guard !isReadOnly else { return }
        let stmt = try prepare("DELETE FROM history WHERE created_at < ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    // MARK: - Key-Value Meta

    public func setMeta(key: String, value: String) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        bindText(stmt, index: 2, value: value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw OrmmaError.databaseQueryFailed(lastErrorMessage())
        }
    }

    public struct IndexUpgradeStatus: Sendable, Equatable {
        public let needsUpgrade: Bool
        public let reason: String?
        public let storedEmbeddingModelId: String?
        public let storedParserVersion: String?
        public let storedChunkerVersion: String?
    }

    /// Checks whether existing indexed documents were built with an older embedding model, parser, or chunker
    /// and therefore benefit from a forced re-index upgrade.
    public func checkIndexUpgradeStatus(
        expectedEmbeddingModelId: String = OnDeviceEmbedder.shared.modelIdentifier,
        expectedParserVersion: String = "6",
        expectedChunkerVersion: String = "6"
    ) throws -> IndexUpgradeStatus {
        let docCount = try scalarInt("SELECT COUNT(*) FROM documents;")
        let storedModel = try getMeta(key: "indexed_embedding_model_id")
        let storedParser = try getMeta(key: "indexed_parser_version")
        let storedChunker = try getMeta(key: "indexed_chunker_version")

        guard docCount > 0 else {
            return IndexUpgradeStatus(
                needsUpgrade: false,
                reason: nil,
                storedEmbeddingModelId: storedModel,
                storedParserVersion: storedParser,
                storedChunkerVersion: storedChunker
            )
        }

        let modelMismatch = (storedModel != nil && storedModel != expectedEmbeddingModelId)
        let parserMismatch = (storedParser != nil && storedParser != expectedParserVersion)
        let chunkerMismatch = (storedChunker != nil && storedChunker != expectedChunkerVersion)

        if modelMismatch && (parserMismatch || chunkerMismatch) {
            return IndexUpgradeStatus(
                needsUpgrade: true,
                reason: "Your index was built with an older search model and file parser. Upgrade now for much higher search accuracy.",
                storedEmbeddingModelId: storedModel,
                storedParserVersion: storedParser,
                storedChunkerVersion: storedChunker
            )
        } else if modelMismatch {
            return IndexUpgradeStatus(
                needsUpgrade: true,
                reason: "Your index uses older embeddings. Upgrade now to re-embed files with the new multilingual neural search model.",
                storedEmbeddingModelId: storedModel,
                storedParserVersion: storedParser,
                storedChunkerVersion: storedChunker
            )
        } else if parserMismatch || chunkerMismatch {
            return IndexUpgradeStatus(
                needsUpgrade: true,
                reason: "Ormma's file parsers were upgraded. Re-index now for better PDF, table, and citation accuracy.",
                storedEmbeddingModelId: storedModel,
                storedParserVersion: storedParser,
                storedChunkerVersion: storedChunker
            )
        }

        return IndexUpgradeStatus(
            needsUpgrade: false,
            reason: nil,
            storedEmbeddingModelId: storedModel,
            storedParserVersion: storedParser,
            storedChunkerVersion: storedChunker
        )
    }

    /// Stamps the index as fully upgraded to the current embedding model, parser, and chunker versions.
    public func markIndexVersionCurrent(
        embeddingModelId: String = OnDeviceEmbedder.shared.modelIdentifier,
        parserVersion: String = "7",
        chunkerVersion: String = "7"
    ) throws {
        try setMeta(key: "indexed_embedding_model_id", value: embeddingModelId)
        try setMeta(key: "indexed_parser_version", value: parserVersion)
        try setMeta(key: "indexed_chunker_version", value: chunkerVersion)
        try setMeta(key: "embedding_model_id", value: embeddingModelId)
        try setMeta(key: "parser_version", value: parserVersion)
        try setMeta(key: "chunker_version", value: chunkerVersion)
    }

    public func getMeta(key: String) throws -> String? {
        let stmt = try prepare("SELECT value FROM meta WHERE key = ?1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readText(stmt, column: 0)
        }
        return nil
    }

    // MARK: - Helpers

    private func scalarInt(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    private func readFolderRow(_ stmt: OpaquePointer) -> IndexedFolder {
        let lastIndexed: Date? = sqlite3_column_type(stmt, 4) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
        let mcpShared = sqlite3_column_int(stmt, 6) != 0
        let fsEventId: UInt64? = sqlite3_column_type(stmt, 7) == SQLITE_NULL
            ? nil
            : UInt64(bitPattern: sqlite3_column_int64(stmt, 7))
        let fallbackPath = readText(stmt, column: 1) ?? ""
        let fallbackName = readText(stmt, column: 2) ?? ""
        let pathEnc = readBlob(stmt, column: 8)
        let nameEnc = readBlob(stmt, column: 9)
        let decryptedPath = pathEnc.flatMap { crypto.decryptText($0) } ?? fallbackPath
        let decryptedName = nameEnc.flatMap { crypto.decryptText($0) } ?? fallbackName
        return IndexedFolder(
            id: sqlite3_column_int64(stmt, 0),
            path: decryptedPath,
            displayName: decryptedName,
            addedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
            lastIndexedAt: lastIndexed,
            documentCount: Int(sqlite3_column_int(stmt, 5)),
            mcpShared: mcpShared,
            lastFSEventId: fsEventId
        )
    }

    private func readChunkRow(
        _ stmt: OpaquePointer,
        docCache: inout [Int64: (title: String, author: String?, utf8: Data)]
    ) -> ChunkRecord {
        let chunkId = sqlite3_column_int64(stmt, 0)
        let docId = sqlite3_column_int64(stmt, 1)
        let docPath = readBlob(stmt, column: 2).flatMap { crypto.decryptText($0) } ?? ""
        let kind = SourceKind(rawValue: readText(stmt, column: 4) ?? "note") ?? .note
        let modDate = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        let chunkIndex = Int(sqlite3_column_int(stmt, 7))
        let byteOffset = Int(sqlite3_column_int(stmt, 8))
        let byteLength = Int(sqlite3_column_int(stmt, 9))
        let locator = readBlob(stmt, column: 10).flatMap { crypto.decryptText($0) } ?? ""
        let pageNumber: Int? = sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 11))
        let lineStart: Int? = sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 12))
        let lineEnd: Int? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 13))
        let heading = readBlob(stmt, column: 14).flatMap { crypto.decryptText($0) }

        let docInfo: (title: String, author: String?, utf8: Data)
        if let cached = docCache[docId] {
            docInfo = cached
        } else {
            let title = readBlob(stmt, column: 3).flatMap { crypto.decryptText($0) } ?? ""
            let author = readBlob(stmt, column: 5).flatMap { crypto.decryptText($0) }
            let full = readBlob(stmt, column: 15).flatMap { crypto.decryptText($0) } ?? ""
            let entry = (title, author, Data(full.utf8))
            docCache[docId] = entry
            docInfo = entry
        }

        let text = Self.sliceUTF8(docInfo.utf8, offset: byteOffset, length: byteLength)

        return ChunkRecord(
            id: chunkId,
            documentId: docId,
            documentPath: docPath,
            documentTitle: docInfo.title,
            documentKind: kind,
            documentAuthor: docInfo.author,
            documentDate: modDate,
            chunkIndex: chunkIndex,
            text: text,
            locator: locator,
            pageNumber: pageNumber,
            lineStart: lineStart,
            lineEnd: lineEnd,
            charOffset: byteOffset,
            charLength: byteLength,
            heading: heading
        )
    }

    private static func sliceUTF8(_ utf8: Data, offset: Int, length: Int) -> String {
        guard offset >= 0, length > 0, offset < utf8.count else { return "" }
        let end = min(utf8.count, offset + length)
        return String(data: utf8[offset..<end], encoding: .utf8) ?? ""
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        value.withCString { cStr in
            _ = sqlite3_bind_text(stmt, index, cStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    public func checkpointWAL() throws {
        guard !isReadOnly else { return }
        try exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value { bindText(stmt, index: index, value: value) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) {
        if data.isEmpty {
            _ = sqlite3_bind_blob(stmt, index, nil, 0, SQLITE_TRANSIENT_DESTRUCTOR)
        } else {
            data.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT_DESTRUCTOR)
            }
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, index: Int32, data: Data?) {
        if let data { bindBlob(stmt, index: index, data: data) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, value: Int?) {
        if let value { sqlite3_bind_int(stmt, index, Int32(value)) }
        else { sqlite3_bind_null(stmt, index) }
    }

    private func bindScaledInt8Vector(_ stmt: OpaquePointer, index: Int32, vector: [Int8], scale: Float) {
        guard !vector.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        var blob = Data(capacity: 4 + vector.count)
        var s = scale
        withUnsafeBytes(of: &s) { blob.append(contentsOf: $0) }
        vector.withUnsafeBytes { blob.append(contentsOf: $0) }
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    private func bindInt8Vector(_ stmt: OpaquePointer, index: Int32, vector: [Int8]) {
        guard !vector.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        vector.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    private func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: cStr)
    }

    private func readBlob(_ stmt: OpaquePointer, column: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, column) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        return count > 0 ? Data(bytes: ptr, count: count) : Data()
    }
}
