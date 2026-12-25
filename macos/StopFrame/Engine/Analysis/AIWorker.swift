import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision
import Darwin

struct AIFrameInput: Codable, Sendable {
    let id: String
    let file: String
    let hints: [[Double]]
}
struct AIFrameRecord: Codable, Sendable {
    let id: String
    let embedding: [Float]?
    let face_state: String?
    let subject_sharpness: Double?
    let status: String?
    let blur: Double?
}
private struct AIRequest: Codable, Sendable {
    let request_id: String
    let op: String
    let frames: [AIFrameInput]
}
private struct AIResponse: Codable, Sendable {
    let request_id: String?
    let ok: Bool
    let records: [AIFrameRecord]?
    let `protocol`: Int?
    let device: String?
    let models: [String]?
    let error: String?
}
enum AIWorkerError: Error { case unavailable, launch, malformed, rejected, timeout, invalidFrame }

/// The worker receives only app-owned ephemeral JPEGs and runs with inherited
/// app sandbox, no network entitlement and no user's environment or accounts.
final class AIWorker: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let session: URL
    private let ioLock = NSLock()
    private var buffer = Data()
    private var stopped = false
    private let stateLock = NSLock()
    static var resources: URL? {
        let bundle = Bundle.main
        if bundle.bundleURL.pathExtension != "app", let override = ProcessInfo.processInfo.environment["STOPFRAME_AI_ROOT"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        guard let root=bundle.resourceURL?.appendingPathComponent("AI",isDirectory: true),
              FileManager.default.fileExists(atPath:root.appendingPathComponent("worker.py").path) else { return nil }
        return root
    }
    init(root: URL) throws {
        let fm=FileManager.default
        session = fm.temporaryDirectory.appendingPathComponent("stopframe-ai-\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:session,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let executable=root.appendingPathComponent("runtime/bin/python3.12")
        guard fm.isExecutableFile(atPath:executable.path) else {try? fm.removeItem(at:session);throw AIWorkerError.unavailable}
        process.executableURL=executable
        process.arguments=["-I","-B","-u",root.appendingPathComponent("worker.py").path,session.path]
        process.currentDirectoryURL=session
        process.environment=["PATH":"/usr/bin:/bin","HOME":session.path,"TMPDIR":session.path,
            "XDG_CACHE_HOME":session.path,"HF_HOME":session.path,"HF_HUB_OFFLINE":"1","TRANSFORMERS_OFFLINE":"1",
            "PYTHONNOUSERSITE":"1","PYTHONDONTWRITEBYTECODE":"1","TOKENIZERS_PARALLELISM":"false",
            "OMP_NUM_THREADS":"4","PYTORCH_ENABLE_MPS_FALLBACK":"1","LANG":"en_US.UTF-8"]
        process.standardInput=input;process.standardOutput=output
        process.standardError = (Bundle.main.bundleURL.pathExtension != "app" && ProcessInfo.processInfo.environment["STOPFRAME_AI_DEBUG"]=="1") ? FileHandle.standardError : FileHandle.nullDevice
        do {try process.run()} catch {try? fm.removeItem(at:session);throw AIWorkerError.launch}
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }
    deinit {stop(); try? FileManager.default.removeItem(at:session)}
    func stop() {
        stateLock.lock();defer{stateLock.unlock()}
        if stopped{return};stopped=true
        if process.isRunning {process.terminate()}
        // Closing the writing pipe unblocks Python even if it was waiting on stdin.
        try? input.fileHandleForWriting.close()
    }
    func stage(_ image: CGImage, id: String) throws -> AIFrameInput {
        let name=UUID().uuidString+".jpg";let url=session.appendingPathComponent(name)
        guard let destination=CGImageDestinationCreateWithURL(url as CFURL,UTType.jpeg.identifier as CFString,1,nil) else {throw AIWorkerError.invalidFrame}
        CGImageDestinationAddImage(destination,image,[kCGImageDestinationLossyCompressionQuality:0.94] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {throw AIWorkerError.invalidFrame}
        // Vision rectangles are a second detector only: a prominent person must
        // not be treated as a no-face landscape if MediaPipe misses them.
        let request=VNDetectFaceRectanglesRequest();let handler=VNImageRequestHandler(cgImage:image,options:[:]);try? handler.perform([request])
        let hints=(request.results ?? []).filter{$0.boundingBox.width*$0.boundingBox.height>=0.004}.map{b in
            let x=b.boundingBox;return [Double(x.minX),Double(1-x.maxY),Double(x.width),Double(x.height)]
        }
        return AIFrameInput(id:id,file:name,hints:hints)
    }
    func discard(_ inputs:[AIFrameInput]) {for item in inputs {try? FileManager.default.removeItem(at:session.appendingPathComponent(item.file))}}
    private func transact(_ request: AIRequest) throws -> AIResponse {
        ioLock.lock(); defer{ioLock.unlock()}
        guard process.isRunning else {throw AIWorkerError.unavailable}
        var payload=try JSONEncoder().encode(request);payload.append(10)
        try input.fileHandleForWriting.write(contentsOf:payload)
        while true {
            if let end=buffer.firstIndex(of:10){
                let line=Data(buffer[..<end]);buffer.removeSubrange(...end)
                guard let response=try? JSONDecoder().decode(AIResponse.self,from:line),response.request_id==request.request_id else{throw AIWorkerError.malformed}
                guard response.ok else {throw AIWorkerError.rejected};return response
            }
            // Foundation's read(upToCount:) may wait for the full count on a pipe;
            // a single POSIX read returns as soon as the worker sends its JSON line.
            var bytes=[UInt8](repeating:0,count:65536)
            let n=bytes.withUnsafeMutableBytes{Darwin.read(output.fileHandleForReading.fileDescriptor,$0.baseAddress,$0.count)}
            if n<0 && errno==EINTR {continue}
            guard n>0 else {throw AIWorkerError.unavailable}
            buffer.append(contentsOf:bytes.prefix(n));if buffer.count>4*1024*1024 {throw AIWorkerError.malformed}
        }
    }
    private func call(_ op:String,frames:[AIFrameInput]=[]) async throws -> AIResponse {
        let req=AIRequest(request_id:UUID().uuidString,op:op,frames:frames)
        let timer=DispatchWorkItem{[weak self] in self?.stop()}
        DispatchQueue.global().asyncAfter(deadline:.now()+180,execute:timer)
        defer{timer.cancel()}
        return try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            let response=try await Task.detached(priority:.userInitiated){try self.transact(req)}.value
            try Task.checkCancellation();return response
        },onCancel:{self.stop()})
    }
    func hello() async throws {
        let response=try await call("hello")
        guard response.protocol==1,Set(response.models ?? [])==Set(["mediapipe","clip","siglip2","qwen4"]) else{throw AIWorkerError.malformed}
    }
    func scan(_ batch:[AIFrameInput]) async throws -> [AIFrameRecord] {
        defer{discard(batch)}
        let response=try await call("scan",frames:batch)
        guard let records=response.records,records.map(\.id)==batch.map(\.id),records.allSatisfy({r in
            guard let embedding=r.embedding,embedding.count==512,embedding.allSatisfy({$0.isFinite}),let sharp=r.subject_sharpness,sharp.isFinite,sharp>=0 else{return false}
            return ["none","candidate","bad"].contains(r.face_state ?? "")
        }) else{throw AIWorkerError.malformed};return records
    }
    func verify(_ batch:[AIFrameInput]) async throws -> [AIFrameRecord] {
        defer{discard(batch)}
        let response=try await call("verify",frames:batch)
        guard let records=response.records,records.map(\.id)==batch.map(\.id),records.allSatisfy({["good","bad","unknown"].contains($0.status ?? "") && ($0.blur?.isFinite ?? false)}) else{throw AIWorkerError.malformed};return records
    }
}
