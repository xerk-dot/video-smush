import Foundation

enum CLI {
    static func main(_ args: [String]) -> Never {
        var files: [URL] = []
        var job = Job(files: [], outDir: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop"))
        var redact = RedactOptions()
        var redactOn = false
        var window: (from: Double, to: Double)? = nil
        var stillAt: Double? = nil
        // Managing the always-cover list, rather than processing a video.
        var listAlways = false
        var addAlways: [String] = []
        var dropAlways: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "--width":  i += 1; job.width = Int(args[i]) ?? 1920
            case "--fps":    i += 1; job.fps = Int(args[i]) ?? 30
            case "--crf":    i += 1; job.crf = Int(args[i]) ?? 26
            case "--max-mb": i += 1; job.limitMB = Double(args[i])
            case "--out":    i += 1; job.outName = args[i]
            case "--dir":    i += 1; job.outDir = URL(fileURLWithPath: args[i])
            case "--jobs":   i += 1; job.parallel = max(1, Int(args[i]) ?? 2)
            case "--separate": job.concat = false
            case "--no-compress": job.compress = false
            case "--no-verify": job.verify = false
            case "--patch-repairs": job.patchRepairs = true
            case "--box":
                i += 1
                let n = args[i].split(whereSeparator: { ",x@".contains($0) }).compactMap { Double($0) }
                guard n.count == 4 || n.count == 6 else {
                    print("--box: expected x,y,w,h or x,y,w,h,start,end (pixels and seconds)")
                    exit(2)
                }
                job.manual.append(ManualBox(x: n[0], y: n[1], w: n[2], h: n[3],
                                            start: n.count == 6 ? n[4] : 0,
                                            end: n.count == 6 ? n[5] : 0))
            case "--still":
                i += 1
                stillAt = Double(args[i]) ?? 0
            case "--redact-only": job.compress = false; redactOn = true
            case "--redact": redactOn = true
            case "--redact-types":
                i += 1
                redactOn = true
                let parsed = args[i].split(whereSeparator: { ",+ ".contains($0) })
                    .compactMap { RedactKind.parse(String($0)) }
                if parsed.isEmpty {
                    print("--redact-types: expected any of card,exp,cvv,phone,email,name,address")
                    exit(2)
                }
                redact.kinds = Set(parsed)
            case "--redact-fps":  i += 1; redactOn = true; redact.sampleFPS = max(0.2, Double(args[i]) ?? 2)
            case "--redact-hold": i += 1; redactOn = true; redact.hold = max(0, Double(args[i]) ?? 0.4)
            case "--redact-pad":  i += 1; redactOn = true; redact.pad = min(0.2, max(0, Double(args[i]) ?? 0.008))
            case "--redact-sticky": redactOn = true; redact.sticky = true
            case "--redact-every-frame": redactOn = true; redact.skipStatic = false
            case "--text":
                i += 1
                redactOn = true
                redact.literals.append(args[i])
            // The always-cover list: strings covered in every video without being
            // asked for. See Always.swift.
            case "--no-always": job.useAlways = false
            case "--sticky-text": redactOn = true; redact.stickyLiterals = true
            case "--no-sticky-text": job.stickyAlways = false; redact.stickyLiterals = false
            case "--always": listAlways = true
            case "--always-add":    i += 1; addAlways.append(args[i])
            case "--always-remove": i += 1; dropAlways.append(args[i])
            case "--thorough": redactOn = true; redact.thorough = true
            case "--quick": redactOn = true; redact.thorough = false
            // One worker's share of a long clip. The parent runs several of these and
            // folds what they print back together; not meant to be typed by hand.
            case "--scan-range":
                redactOn = true
                window = (Double(args[i + 1]) ?? 0, Double(args[i + 2]) ?? 0)
                i += 2
            default: files.append(URL(fileURLWithPath: a))
            }
            i += 1
        }
        // A worker is handed its parent's list through the environment rather than
        // on the command line, where `ps` would show it to everyone on the machine.
        if let handed = ProcessInfo.processInfo.environment["VIDSMUSH_TEXT"], !handed.isEmpty {
            for want in handed.split(separator: "\n").map(String.init)
            where !redact.literals.contains(want) {
                redact.literals.append(want)
                redactOn = true
            }
        }

        job.files = files
        job.redact = redactOn ? redact : nil

        if !addAlways.isEmpty || !dropAlways.isEmpty || listAlways {
            for want in addAlways where !Always.add(want) {
                print("could not write \(Always.path.path)")
                exit(1)
            }
            for want in dropAlways where !Always.remove(want) {
                print("not in the list: \(want)")
            }
            let listed = Always.fileItems()
            let fromEnv = Always.envItems()
            if listed.isEmpty && fromEnv.isEmpty {
                print("Nothing is covered automatically. Add something with "
                      + "--always-add \"text\".")
            }
            if !listed.isEmpty {
                print("Covered in every video (\(Always.path.path)):")
                for want in listed { print("  " + want) }
            }
            // Env entries are hand-edited where they live; --always-remove would have
            // nothing to write to, so say where they came from rather than pretend.
            if !fromEnv.isEmpty {
                let fresh = fromEnv.filter { want in
                    !listed.contains { $0.caseInsensitiveCompare(want) == .orderedSame }
                }
                print("Also covered, from \(Always.envSource() ?? "the environment") "
                      + "- edit it there:")
                for want in fresh { print("  " + want) }
                // Saying nothing here reads as a file that is not being picked up.
                if fresh.count != fromEnv.count {
                    print("  (\(fromEnv.count - fresh.count) more, already in the list above)")
                }
            }
            if files.isEmpty { exit(0) }
        }

        // Pull one frame out so there is something to measure rectangles against,
        // because --box in pixels is no use without a picture to read them off.
        if let at = stillAt, let file = files.first {
            guard let ffmpeg = Tool.find("ffmpeg") else { exit(1) }
            let out = job.outDir.appendingPathComponent(
                file.deletingPathExtension().lastPathComponent
                + String(format: " at %.0fs.png", at))
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-y", "-v", "error", "-ss", String(at), "-i", file.path,
                           "-frames:v", "1", out.path]
            try? p.run(); p.waitUntilExit()
            if p.terminationStatus == 0 {
                print("Wrote \(out.path)")
                print("Measure the parts to cover, then pass each as --box x,y,w,h "
                      + "(or x,y,w,h,start,end in seconds).")
            }
            exit(p.terminationStatus == 0 ? 0 : 1)
        }

        if let window, let file = files.first {
            job.verify = false
            guard let ffprobe = Tool.find("ffprobe") else { exit(1) }
            let m = Engine.probe(ffprobe, file)
            let found = Redactor.scan(file, options: redact, duration: m.dur,
                                      width: m.w, height: m.h,
                                      from: window.from, to: window.to, report: false,
                                      log: { print($0) }, progress: { _ in })
            print(Redactor.write(found))
            exit(0)
        }
        let ok = Engine.run(job,
            log:   { print($0) },
            stage: { print("* " + $0) },
            progress: { _ in })
        exit(ok == nil ? 1 : 0)
    }
}
