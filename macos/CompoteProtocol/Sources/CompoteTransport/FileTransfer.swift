import Foundation
import Crypto
import CompoteProtocol

/// Cross-language file-transfer engine (Swift side) — see PROTOCOL.md §8.7. Byte-for-byte
/// interoperable with the JVM `FileTransfer` (proven by the interop rig, Phase D).
///
/// Every transfer is chunked (~64 KiB, bounded memory — never buffers the whole file),
/// SHA-256-verified end-to-end, offset-resumable, and committed via a temp file + atomic rename
/// so a partial file is NEVER observed at the destination. The received name is sanitized to a
/// bare basename to prevent path traversal. Chunks ride the ESTABLISHED encrypted session (MVP).

/// Outcome of one transfer, from either endpoint's perspective.
public enum TransferResult: Equatable, Sendable {
    /// Fully transferred + (receiver) verified + atomically renamed to the destination.
    case completed(bytes: Int64, url: URL?)
    /// Aborted by an explicit FileCancel or a policy decline — temp part deleted.
    case cancelled
    /// Connection dropped mid-transfer — the receiver RETAINS its temp part for a later resume.
    case interrupted
    /// Protocol, verification or local storage failure (e.g. hash mismatch, disk full). The peer is
    /// told with a FileCancel where it could still be waiting; receiver leaves NO partial at dest.
    case failed(reason: String)
}

/// Sanitizes an attacker-controlled `FileOffer.name` down to a safe bare basename (SECURITY, §8.7):
/// strips directory components and both separators, drops control/NUL scalars, and neutralizes
/// empty / dot-only names. The result is never a path — always a single path segment.
public enum FileName {
    public static func sanitize(_ raw: String) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/")
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...]) // basename: drops any dir prefix incl. "../"
        }
        name = String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.value >= 0x20 }))
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name.allSatisfy({ $0 == "." }) { return "file" }
        return capLength(name)
    }

    /// Caps the basename so that `<name>.<sha16>.part` (and the raw name) stays well under
    /// NAME_MAX (255) — otherwise part-creation would throw AFTER we've already sent FileAccept.
    /// Preserves a reasonable extension: truncates the stem to fit within `maxTotal` UTF-8 bytes.
    ///
    /// SF-4: a pathological name like `"a." + <300 chars>` makes `pathExtension` treat the whole
    /// 300-char tail as the extension, collapsing the stem budget to 1 while the extension alone
    /// still blows past NAME_MAX. We therefore cap the EXTENSION too (to `maxExtBytes`) and, as a
    /// belt-and-suspenders final pass, hard-bound the WHOLE result to `maxTotal` bytes.
    static func capLength(_ name: String, maxTotal: Int = 200, maxExtBytes: Int = 16) -> String {
        if name.utf8.count <= maxTotal { return name }
        let ns = name as NSString
        var ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        // A ludicrously long "extension" must not consume the whole budget: truncate it so a
        // reasonable stem always survives (grapheme-wise removeLast keeps UTF-8 boundaries valid).
        while ext.utf8.count > maxExtBytes, !ext.isEmpty { ext.removeLast() }
        // Reserve room for ".<ext>" if present.
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let budget = max(1, maxTotal - suffix.utf8.count)
        var truncated = stem
        while truncated.utf8.count > budget, !truncated.isEmpty {
            truncated.removeLast()
        }
        if truncated.isEmpty { truncated = "file" }
        var result = truncated + suffix
        // Guarantee the WHOLE basename is within the bound regardless of grapheme sizes.
        while result.utf8.count > maxTotal, !result.isEmpty { result.removeLast() }
        return result.isEmpty ? "file" : result
    }
}

private let fileChunkSize = 64 * 1024

private func hexPrefix16(_ data: Data) -> String {
    String(data.map { String(format: "%02x", $0) }.joined().prefix(16))
}

private func sha256OfFile(_ url: URL) throws -> Data {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: fileChunkSize), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return Data(hasher.finalize())
}

private func cancelFrame(_ transferID: String, _ reason: String) -> CompoteEnvelope {
    var env = CompoteEnvelope()
    env.protocolVersion = 1
    var cancel = CompoteFileCancel()
    cancel.transferID = transferID
    cancel.reason = reason
    env.fileCancel = cancel
    return env
}

/// Sends one file: FileOffer -> await FileAccept{resume_offset} -> stream FileChunks -> FileComplete.
public enum FileSender {
    public static let chunkSize = fileChunkSize

    /// Blocks driving the whole send over `transport`. `isCancelled` is polled before each chunk so
    /// a local cancel aborts cleanly (sends FileCancel). A peer decline (FileCancel instead of
    /// FileAccept) yields `.cancelled`.
    public static func send(
        transport: FrameTransport,
        source: URL,
        transferID: String,
        name: String? = nil,
        mime: String = "",
        chunkSize: Int = FileSender.chunkSize,
        isCancelled: () -> Bool = { false },
        progress: (Int64, Int64) -> Void = { _, _ in }
    ) throws -> TransferResult {
        let size = Int64((try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? UInt64) ?? 0)
        let digest = try sha256OfFile(source)
        // Hashing a large file takes a while. Offering it after a cancel would leave the peer waiting.
        if isCancelled() { return .cancelled }

        var offerEnv = CompoteEnvelope()
        offerEnv.protocolVersion = 1
        var offer = CompoteFileOffer()
        offer.transferID = transferID
        offer.name = name ?? source.lastPathComponent
        offer.size = size
        offer.mime = mime
        offer.sha256 = digest
        offerEnv.fileOffer = offer
        try transport.writeFrame(offerEnv)

        guard let reply = try transport.readFrame() else { return .interrupted }
        let start: Int64
        switch reply.body {
        case .fileCancel: return .cancelled
        case .fileAccept(let accept): start = min(max(accept.resumeOffset, 0), size)
        default: return .failed(reason: "expected FileAccept")
        }
        progress(start, size)

        // The source is the user's own file: it can be removed or truncated while it is being sent.
        func failSource() -> TransferResult {
            try? transport.writeFrame(cancelFrame(transferID, "source changed"))
            return .failed(reason: "source changed")
        }
        guard let handle = try? FileHandle(forReadingFrom: source) else { return failSource() }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return failSource() }

        var offset = start
        do {
            while offset < size {
                if isCancelled() {
                    try transport.writeFrame(cancelFrame(transferID, "cancelled by sender"))
                    return .cancelled
                }
                let want = Int(min(Int64(chunkSize), size - offset))
                guard let data = try? handle.read(upToCount: want), !data.isEmpty else { return failSource() }
                var chunkEnv = CompoteEnvelope()
                chunkEnv.protocolVersion = 1
                var chunk = CompoteFileChunk()
                chunk.transferID = transferID
                chunk.offset = offset
                chunk.data = data
                chunkEnv.fileChunk = chunk
                try transport.writeFrame(chunkEnv)
                offset += Int64(data.count)
                progress(offset, size)
            }
            // The peer may have cancelled (or the user may have) during the last chunk.
            if isCancelled() {
                try transport.writeFrame(cancelFrame(transferID, "cancelled by sender"))
                return .cancelled
            }
            var doneEnv = CompoteEnvelope()
            doneEnv.protocolVersion = 1
            var done = CompoteFileComplete()
            done.transferID = transferID
            doneEnv.fileComplete = done
            try transport.writeFrame(doneEnv)
        } catch {
            return .interrupted
        }
        return .completed(bytes: size - start, url: source)
    }
}

/// Receives one file into `destDir` via a temp part + atomic rename; SHA-256 verified end-to-end.
public enum FileReceiver {
    /// Blocks driving the whole receive over `transport`. `accept` gates the incoming offer (return
    /// false to decline -> sends FileCancel). Writes into `tempDir/<name>.<sha[:16]>.part`, resumes
    /// from any matching part, and only ATOMIC-renames onto the destination after the full-file
    /// SHA-256 + size verify. A mid-stream drop leaves the part for resume; cancel/mismatch deletes it.
    /// A local storage error (disk full, unusable folder) deletes it too and cancels the peer.
    public static func receive(
        transport: FrameTransport,
        destDir: URL,
        tempDir: URL? = nil,
        accept: (CompoteFileOffer) -> Bool = { _ in true },
        progress: (Int64, Int64) -> Void = { _, _ in }
    ) throws -> TransferResult {
        let fm = FileManager.default
        let tmpDir = tempDir ?? destDir

        let offerEnv: CompoteEnvelope
        do {
            guard let e = try transport.readFrame() else { return .interrupted }
            offerEnv = e
        } catch { return .interrupted }

        let offer: CompoteFileOffer
        switch offerEnv.body {
        case .fileCancel: return .cancelled
        case .fileOffer(let o): offer = o
        default: return .failed(reason: "expected FileOffer")
        }
        let transferID = offer.transferID

        if !accept(offer) {
            try transport.writeFrame(cancelFrame(transferID, "declined"))
            return .cancelled
        }

        let safeName = FileName.sanitize(offer.name)
        let part = tmpDir.appendingPathComponent("\(safeName).\(hexPrefix16(offer.sha256)).part")
        do {
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            return try receiveBody(transport: transport, offer: offer, name: safeName,
                                   part: part, destDir: destDir, progress: progress)
        } catch {
            // Only local file errors reach here. Without the cancel the peer waits or streams on.
            try? fm.removeItem(at: part)
            try? transport.writeFrame(cancelFrame(transferID, "storage error"))
            return .failed(reason: "storage error")
        }
    }

    /// Everything after the offer is accepted. Connection errors are returned as `.interrupted`;
    /// it throws only for local file errors.
    private static func receiveBody(
        transport: FrameTransport,
        offer: CompoteFileOffer,
        name: String,
        part: URL,
        destDir: URL,
        progress: (Int64, Int64) -> Void
    ) throws -> TransferResult {
        let fm = FileManager.default
        let transferID = offer.transferID

        // Resume offset: the length of a matching part (same name + same sha), 0..size; else fresh.
        var resumeOffset: Int64 = 0
        if fm.fileExists(atPath: part.path) {
            let plen = Int64((try? fm.attributesOfItem(atPath: part.path)[.size] as? UInt64) ?? 0)
            if plen >= 0 && plen <= offer.size { resumeOffset = plen } else { try? fm.removeItem(at: part) }
        }

        var hasher = SHA256()
        if resumeOffset > 0 {
            let rh = try FileHandle(forReadingFrom: part)
            defer { try? rh.close() }
            var remaining = resumeOffset
            while remaining > 0, let data = try rh.read(upToCount: Int(min(Int64(fileChunkSize), remaining))), !data.isEmpty {
                hasher.update(data: data)
                remaining -= Int64(data.count)
            }
        } else if !fm.fileExists(atPath: part.path) {
            fm.createFile(atPath: part.path, contents: nil)
        }

        // Open the part before accepting, so a peer is never told to send into a file we cannot write.
        let writeHandle = try FileHandle(forWritingTo: part)
        var handleOpen = true
        defer { if handleOpen { try? writeHandle.close() } }
        try writeHandle.truncate(atOffset: UInt64(resumeOffset))
        try writeHandle.seek(toOffset: UInt64(resumeOffset))

        var acceptEnv = CompoteEnvelope()
        acceptEnv.protocolVersion = 1
        var acc = CompoteFileAccept()
        acc.transferID = transferID
        acc.resumeOffset = resumeOffset
        acceptEnv.fileAccept = acc
        do { try transport.writeFrame(acceptEnv) } catch { return .interrupted }
        progress(resumeOffset, offer.size)

        var written = resumeOffset
        while true {
            let env: CompoteEnvelope
            do {
                guard let e = try transport.readFrame() else { return .interrupted } // retain part
                env = e
            } catch { return .interrupted }

            switch env.body {
            case .fileChunk(let chunk):
                if chunk.offset != written {
                    try? transport.writeFrame(cancelFrame(transferID, "out-of-order chunk"))
                    try? writeHandle.close(); handleOpen = false
                    try? fm.removeItem(at: part)
                    return .failed(reason: "out-of-order chunk: got \(chunk.offset), expected \(written)")
                }
                // SECURITY: bound the stream to the offered size so a peer cannot write past
                // offer.size and exhaust the temp volume. The part is a size-cap bypass otherwise
                // (size was only re-checked at FileComplete). Overflow => cancel + delete part.
                if written + Int64(chunk.data.count) > offer.size {
                    try? transport.writeFrame(cancelFrame(transferID, "size exceeded"))
                    try? writeHandle.close(); handleOpen = false
                    try? fm.removeItem(at: part)
                    return .failed(reason: "size exceeded: offer \(offer.size), would reach \(written + Int64(chunk.data.count))")
                }
                try writeHandle.write(contentsOf: chunk.data)
                hasher.update(data: chunk.data)
                written += Int64(chunk.data.count)
                progress(written, offer.size)

            case .fileComplete:
                try? writeHandle.synchronize()
                try? writeHandle.close(); handleOpen = false
                let digest = Data(hasher.finalize())
                if written == offer.size && digest == offer.sha256 {
                    return .completed(bytes: written, url: try moveToFreeName(part, in: destDir, name: name))
                }
                try? fm.removeItem(at: part)
                return .failed(reason: "hash/size mismatch")

            case .fileCancel:
                try? writeHandle.close(); handleOpen = false
                try? fm.removeItem(at: part)
                return .cancelled

            default:
                break // ignore unknown bodies (§2 forward-compat)
            }
        }
    }

    /// Moves `src` into `dir` as `name.ext`, or `name (1).ext`, `name (2).ext`, ... if that is taken.
    /// `moveItem` never replaces an existing item, so a file created meanwhile is not overwritten.
    /// On one volume it is rename(2), so the file appears complete; across volumes it copies.
    private static func moveToFreeName(_ src: URL, in dir: URL, name: String) throws -> URL {
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        var i = 0
        while true {
            let numbered = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            let dest = dir.appendingPathComponent(i == 0 ? name : numbered)
            do {
                try FileManager.default.moveItem(at: src, to: dest)
                return dest
            } catch CocoaError.fileWriteFileExists {
                i += 1
            }
        }
    }
}
