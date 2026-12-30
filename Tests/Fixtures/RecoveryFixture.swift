import Darwin
import Foundation

@main struct RecoveryFixture {
    static func main() throws {
        let path = CommandLine.arguments[1]
        let directory = URL(fileURLWithPath: path)
        var snapshot = SessionSnapshot(sessionID: "verification", recoveryPath: path)
        snapshot.state = .recording
        let store = try RecoveryStore(directory: directory, keepRaw: true, snapshot: snapshot)
        func append(at frame: Int64) throws {
            var stereo: [Float] = []
            var microphone: [Float] = []
            for index in 0..<48_000 {
                let time = Double(index) / 48_000
                stereo.append(Float(0.15 * sin(2 * .pi * 440 * time)))
                stereo.append(Float(0.12 * sin(2 * .pi * 880 * time)))
                microphone.append(Float(0.2 * sin(2 * .pi * 330 * time)))
            }
            try store.append(stereo: stereo, rawMicrophone: microphone, at: frame)
        }
        try append(at: 0)
        snapshot.elapsedSeconds = 2
        try store.checkpoint(snapshot)
        let partial = directory.appendingPathComponent("verification.partial.m4a")
        let microphone = directory.appendingPathComponent("verification.partial.caf")
        let deadline = DispatchTime.now() + .seconds(5)
        func liveInode(_ url: URL) -> ino_t {
            var info = stat()
            while lstat(url.path, &info) != 0 || info.st_size == 0 {
                guard DispatchTime.now() < deadline else { fatalError("live encoding did not start") }
                usleep(10_000)
            }
            return info.st_ino
        }
        let audioInode = liveInode(partial)
        let microphoneInode = liveInode(microphone)
        if CommandLine.arguments.count == 3 {
            let mode = CommandLine.arguments[2]
            let out = directory.deletingLastPathComponent()
            if mode == "discard" { try FileManager.default.removeItem(at: partial) }
            if mode == "discard-raw" { try FileManager.default.removeItem(at: microphone) }
            try append(at: mode == "gap" ? 144_000 : 48_000)
            snapshot.elapsedSeconds = mode == "gap" ? 5 : 2.046875
            snapshot.state = .stopping
            try store.checkpoint(snapshot)
            for name in ["audio.caf", "microphone.caf", "manifest.json"] {
                try FileManager.default.copyItem(at: directory.appendingPathComponent(name), to: out.appendingPathComponent(name))
            }
            snapshot.state = .finalizing
            let saved = try store.finalize(snapshot, outputDirectory: out)
            var output = stat(), raw = stat()
            guard let path = saved.outputPath, lstat(path, &output) == 0,
                  let rawPath = saved.rawOutputPath, lstat(rawPath, &raw) == 0,
                  (output.st_ino == audioInode) == (mode != "discard"),
                  (raw.st_ino == microphoneInode) == (mode != "discard-raw") else {
                fatalError("unexpected source of the published recording")
            }
            FileHandle.standardOutput.write(try JSONEncoder().encode(saved))
            return
        }
        try append(at: 144_000)
        snapshot.elapsedSeconds = 5
        try store.checkpoint(snapshot)
        try append(at: 240_000)
        let descriptor = open(directory.appendingPathComponent("audio.caf").path, O_RDONLY)
        guard descriptor >= 0, fsync(descriptor) == 0 else { fatalError("fixture synchronization failed") }
        close(descriptor)
        FileHandle.standardOutput.write(Data("READY\n".utf8))
        while true { sleep(1) }
    }
}
