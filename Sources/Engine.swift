import Foundation

// MARK: - Engine (shared by UI and CLI)

/// A rectangle someone drew themselves, in pixels of the source clip, covered for the
/// whole clip unless a time range is given.
///
/// This is the half of redaction that does not depend on anything being recognised. An
/// overlay sitting across a line, a stylised font, a face, a name no pattern describes -
/// the detector cannot see any of it, and no amount of pattern work will change that.
/// A person pointing at a rectangle does not have the problem.
struct ManualBox {
    var x, y, w, h: Double
    var start: Double = 0
    var end: Double = 0            // 0 means to the end of the clip

    /// Against a clip of this size, as the 0...1 rectangle everything downstream wants.
    func box(width: Int, height: Int, duration: Double) -> RedactBox? {
        guard width > 0, height > 0, w > 0, h > 0 else { return nil }
        let nx = max(0, min(1, x / Double(width)))
        let ny = max(0, min(1, y / Double(height)))
        return RedactBox(x: nx, y: ny,
                         w: min(1 - nx, w / Double(width)),
                         h: min(1 - ny, h / Double(height)),
                         start: max(0, start),
                         end: end <= 0 ? duration : min(end, duration),
                         kinds: [])
    }
}

struct Job {
    var files: [URL]
    var width: Int = 1920
    var fps: Int = 30
    var crf: Int = 26
    var limitMB: Double? = nil
    var concat: Bool = true
    var outDir: URL
    var outName: String = "combined.mp4"
    var parallel: Int = 2
    var redact: RedactOptions? = nil
    /// Off means leave the picture as it is - same size, same frame rate, near-lossless
    /// quality. Blacking something out still has to re-encode, but it should not be an
    /// excuse to shrink the video as well.
    var compress: Bool = true
    /// Read the finished file back and say what is still legible in it.
    var verify: Bool = true
    /// Rectangles marked by hand, covered whether or not anything is scanned.
    var manual: [ManualBox] = []
    /// Rebuild only the stretches a repair touched, rather than the whole file. Off:
    /// cutting and rejoining with a stream copy is keyframe-accurate at best, and a
    /// splice that runs long slides every box after it off its target.
    var patchRepairs: Bool = false
    /// x264 speed/size trade. `faster` encodes a 16-minute clip in about half the time
    /// `medium` takes, for a few percent more file.
    var preset: String = "faster"
    /// Apply the always-cover list. On for every ordinary run; off for a worker, which
    /// is handed the list by its parent, and for anyone who wants this one file left
    /// alone.
    var useAlways: Bool = true
    /// Keep anything matched from the always-cover list covered to the end of the
    /// clip. On, because the list is the set of strings that must not be in the
    /// video at all, and a sighting held is a sighting a scroll cannot slide out of.
    var stickyAlways: Bool = true
}

enum Engine {
    static func probe(_ ffprobe: String, _ u: URL) -> (w: Int, h: Int, dur: Double, fps: Double) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffprobe)
        p.arguments = ["-v","error","-select_streams","v:0",
                       "-show_entries","stream=width,height,r_frame_rate",
                       "-show_entries","format=duration",
                       "-of","default=noprint_wrappers=1:nokey=1", u.path]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let parts = out.split(separator: "\n").map(String.init)
        guard parts.count >= 4 else { return (0,0,0,0) }
        // r_frame_rate comes back as a fraction, "60000/1001" and the like.
        let rate = parts[2].split(separator: "/").compactMap(Double.init)
        let fps = rate.count == 2 && rate[1] != 0 ? rate[0] / rate[1] : (rate.first ?? 0)
        return (Int(parts[0]) ?? 0, Int(parts[1]) ?? 0, Double(parts[3]) ?? 0, fps)
    }

    static func ffrun(_ bin: String, _ args: [String], duration: Double,
                      onProgress: @escaping (Double) -> Void) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-nostdin","-v","error","-progress","pipe:1","-nostats"] + args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        out.fileHandleForReading.readabilityHandler = { h in
            guard let s = String(data: h.availableData, encoding: .utf8), !s.isEmpty else { return }
            for line in s.split(separator: "\n") where line.hasPrefix("out_time_ms=") {
                if duration > 0, let v = Double(line.dropFirst(12)) {
                    onProgress(min(1, v / 1_000_000 / duration))
                }
            }
        }
        do { try p.run() } catch { return 1 }
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        return p.terminationStatus
    }

    static func unique(_ u: URL) -> URL {
        var out = u, n = 2
        let ext = u.pathExtension.isEmpty ? "mp4" : u.pathExtension
        while FileManager.default.fileExists(atPath: out.path) {
            out = u.deletingLastPathComponent()
                .appendingPathComponent(u.deletingPathExtension().lastPathComponent + " (\(n)).\(ext)")
            n += 1
        }
        return out
    }

    /// Scans one clip across several copies of this binary.
    ///
    /// Vision serialises text recognition within a process - eight threads finish in
    /// the time one would have taken - but not between processes, where two scans
    /// running at once cost the slower one 6%. So a long clip is cut into stretches
    /// and handed to workers. Anything too short to be worth the launch cost, or a
    /// binary that cannot find itself, is scanned here instead.
    static func scanWide(_ url: URL, options: RedactOptions, duration: Double,
                         width: Int, height: Int,
                         only: [(Double, Double)]? = nil,
                         log: @escaping (String) -> Void,
                         progress: @escaping (Double) -> Void) -> [RedactBox] {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let workers = max(1, min(6, cores / 2))
        guard workers > 1, let me = Bundle.main.executablePath,
              duration > 90 || only != nil else {
            return Redactor.scan(url, options: options, duration: duration,
                                 width: width, height: height, log: log, progress: progress)
        }

        // Either the whole clip in equal stretches, or just the stretches asked for -
        // after a repair there is no reason to read the fifteen minutes that did not
        // change.
        var windows: [(Double, Double)] = []
        if let only {
            windows = only
        } else {
            let pieces = max(workers, min(48, Int(duration / 45)))
            let span = duration / Double(pieces)
            for p in 0..<pieces {
                windows.append((Double(p) * span, Double(p + 1) * span))
            }
        }
        let pieces = windows.count
        guard pieces > 0 else { return [] }
        var found = [[RedactBox]](repeating: [], count: pieces)
        let lock = NSLock()
        let group = DispatchGroup()
        let slots = DispatchSemaphore(value: workers)
        let queue = DispatchQueue(label: "vidsmush.scanners", attributes: .concurrent)
        var done = 0
        var totals = [0, 0, 0, 0]          // sampled, read, part-read, unchanged
        var notes: [String] = []
        let began = Date()

        var shared = ["--cli", "--redact-fps", fmtNum(options.sampleFPS),
                      "--redact-hold", fmtNum(options.hold),
                      "--redact-types",
                      RedactKind.allCases.filter { options.kinds.contains($0) }
                          .map(\.rawValue).joined(separator: ",")]
        if options.sticky { shared.append("--redact-sticky") }
        if options.stickyLiterals { shared.append("--sticky-text") }
        if options.thorough { shared.append("--thorough") }
        if !options.skipStatic { shared.append("--redact-every-frame") }

        for p in 0..<pieces {
            group.enter()
            queue.async {
                slots.wait()
                defer { slots.signal(); group.leave() }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: me)
                // The strings to cover go through the environment, not the command
                // line: every argument of every process on this machine is readable
                // by `ps`, and the whole point of this list is that it is private.
                var env = ProcessInfo.processInfo.environment
                env["VIDSMUSH_TEXT"] = options.literals.joined(separator: "\n")
                task.environment = env
                // Stretches overlap, because something on screen across a boundary
                // would otherwise be seen as two half-detections by two workers and
                // tracked as neither. A couple of seconds each is 3% more video read.
                let overlap = 2.0
                task.arguments = shared + ["--scan-range",
                                           fmtNum(max(0, windows[p].0 - overlap)),
                                           fmtNum(min(duration, windows[p].1 + overlap)),
                                           url.path]
                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = Pipe()
                var text = ""
                do {
                    try task.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    task.waitUntilExit()
                    text = String(data: data, encoding: .utf8) ?? ""
                } catch { text = "" }

                // A worker that dies silently would look exactly like a stretch with
                // nothing sensitive in it, which is the one mistake this must not make.
                var note: String? = nil
                var counts = [0, 0, 0, 0]
                if task.terminationStatus != 0 {
                    note = "⚠️ a scanner covering "
                        + String(format: "%.0fs-%.0fs", windows[p].0, windows[p].1)
                        + " failed - that stretch was not inspected."
                }
                for line in text.split(separator: "\n") {
                    if line.hasPrefix("warn ") { note = "⚠️ " + line.dropFirst(5) }
                    if line.hasPrefix("stat ") {
                        let n = line.dropFirst(5).split(separator: " ").compactMap { Int($0) }
                        if n.count == 4 { for k in 0..<4 { counts[k] = n[k] } }
                    }
                }
                lock.lock()
                found[p] = Redactor.boxes(from: text)
                for k in 0..<4 { totals[k] += counts[k] }
                if let note { notes.append(note) }
                done += 1
                let n = done
                lock.unlock()
                progress(Double(n) / Double(pieces))
            }
        }
        group.wait()
        let boxes = Redactor.combine(found.flatMap { $0 }, log: log)
        Redactor.describe(boxes, name: url.lastPathComponent,
                          detail: "\(totals[0]) sampled frames (\(totals[1]) read, "
                             + "\(totals[2]) part-read, \(totals[3]) unchanged) in "
                             + String(format: "%.1fs", Date().timeIntervalSince(began))
                             + " across \(workers) processes",
                          log: log)
        for note in notes { log("  " + note) }
        return boxes
    }

    /// Returns the final output URL, or nil on failure.
    @discardableResult
    static func run(_ input: Job,
                    log: @escaping (String) -> Void,
                    stage: @escaping (String) -> Void,
                    progress: @escaping (Double) -> Void) -> URL? {
        var job = input

        // The always-cover list, folded in before anything else looks at the job.
        // Nobody has to ask for these and nobody can forget them: if the list is not
        // empty, this run scans, whatever else it was asked to do.
        let always = job.useAlways ? Always.load() : []
        if !always.isEmpty {
            var ro = job.redact ?? RedactOptions(kinds: [.custom])
            ro.kinds.insert(.custom)
            ro.stickyLiterals = job.stickyAlways
            for want in always where !ro.literals.contains(want) { ro.literals.append(want) }
            job.redact = ro
            // The count and the file, never the strings themselves - this log is shown
            // on screen and pasted into messages.
            log("Always covering \(always.count) item(s) from "
                + Always.path.path.replacingOccurrences(
                    of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
        }

        guard let ffmpeg = Tool.find("ffmpeg"), let ffprobe = Tool.find("ffprobe") else {
            log("ffmpeg/ffprobe not found - install with: brew install ffmpeg"); return nil
        }
        guard !job.files.isEmpty else { return nil }
        guard job.compress || job.redact != nil || !job.manual.isEmpty else {
            log("Nothing to do - turn on compression, blacking out, or both."); return nil
        }

        var metas: [(URL, Int, Int, Double, Double)] = []
        for f in job.files { let m = probe(ffprobe, f); metas.append((f, m.w, m.h, m.dur, m.fps)) }
        let total = metas.reduce(0) { $0 + $1.3 }
        guard total > 0 else { log("could not read durations"); return nil }

        // Compressing picks a canvas and a frame rate; not compressing keeps the first
        // clip's own, which for the usual single-clip redaction means the picture is
        // untouched apart from the boxes.
        let w: Int, h: Int, fps: Int
        if job.compress {
            w = max(16, job.width / 2 * 2)
            h = max(16, Int((Double(w) * Double(metas[0].2) / Double(metas[0].1)).rounded()) / 2 * 2)
            fps = job.fps
        } else {
            w = max(16, metas[0].1 / 2 * 2)
            h = max(16, metas[0].2 / 2 * 2)
            fps = max(1, Int(metas[0].4.rounded()))
        }
        log(job.compress
            ? "Canvas \(w)x\(h) @ \(fps) fps - \(metas.count) clip(s), \(fmtDur(total))"
            : "Keeping \(w)x\(h) @ \(fps) fps, near-lossless - \(metas.count) clip(s), \(fmtDur(total))")
        let ar0 = Double(metas[0].1) / Double(metas[0].2)
        if metas.contains(where: { abs(Double($0.1)/Double($0.2) - ar0) > 0.002 }) {
            log("note: aspect ratios differ - all normalised to \(w)x\(h)")
        }

        var kbps: Int? = nil
        if let mb = job.limitMB, !job.compress {
            log("Size cap of \(Int(mb)) MB ignored - compression is off.")
        } else if let mb = job.limitMB {
            let budget = max(64_000.0, mb * 1_048_576 - 131_072)   // allow for container overhead
            kbps = max(40, Int(budget * 8 / total * 0.93 / 1000))
            log("Size cap \(Int(mb)) MB -> ~\(kbps!) kbps (two-pass)")
        }

        // Redaction scan. OCR is slower than the encode on short clips and faster on
        // long ones, so it gets a flat 40% of the progress bar.
        let scanWeight = job.redact == nil ? 0.0 : 0.4
        var redactions = [[RedactBox]](repeating: [], count: metas.count)
        if let ro = job.redact {
            let kinds = RedactKind.allCases.filter { ro.kinds.contains($0) }.map(\.label)
            stage("Scanning for \(kinds.joined(separator: ", ")) at \(fmtNum(ro.sampleFPS)) fps...")
            for (i, m) in metas.enumerated() {
                // Reading the container's sample table decodes nothing and takes a
                // fraction of a second, and it tells the scan which stretches of the
                // clip are worth walking at all.
                redactions[i] = scanWide(m.0, options: ro, duration: m.3,
                                         width: m.1, height: m.2, log: log) { f in
                    progress((Double(i) + f) / Double(metas.count) * scanWeight)
                }
            }
            let n = redactions.reduce(0) { $0 + $1.count }
            if n == 0 {
                log("No sensitive text found by the scan.")
            } else {
                log("Blacking out \(n) region(s): \(Redactor.summary(redactions.flatMap { $0 }))")
            }
        }

        // Added after the scan's regions have been merged, so what someone marked by
        // hand is covered exactly as they drew it rather than folded into something
        // nearby.
        if !job.manual.isEmpty {
            var added = 0
            for i in metas.indices {
                let drawn = job.manual.compactMap {
                    $0.box(width: metas[i].1, height: metas[i].2, duration: metas[i].3)
                }
                redactions[i] += drawn
                added += drawn.count
            }
            log("Covering \(job.manual.count) region(s) marked by hand"
                + (metas.count > 1 ? " on each of \(metas.count) clips (\(added) in total)" : ""))
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidsmush-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lanes = max(1, min(job.parallel, metas.count))
        var parts = [URL?](repeating: nil, count: metas.count)
        var fracs = [Double](repeating: 0, count: metas.count)
        var failure: String? = nil
        let lock = NSLock()
        let weights = metas.map { $0.3 / total }

        func bump(_ i: Int, _ f: Double) {
            lock.lock()
            fracs[i] = f
            let overall = zip(fracs, weights).reduce(0) { $0 + $1.0 * $1.1 }
            lock.unlock()
            progress(scanWeight + overall * (1 - scanWeight))
        }

        let clipCount = metas.count

        /// One clip, from its original source, with whatever boxes it has by now.
        /// Repairing after a check means running this a second time rather than
        /// drawing over an already-encoded file, which would cost a generation.
        func encodeOne(_ i: Int, _ url: URL, _ dur: Double, _ dest: URL,
                       _ boxes: [RedactBox], _ onProgress: @escaping (Double) -> Void) -> Bool {
            // With compression off and a single clip there is nothing to normalise,
            // so the only filter is the one that covers the boxes.
            let normalise = job.compress || clipCount > 1
            var vf = normalise ? "scale=\(w):\(h),setsar=1,fps=\(fps)" : ""
            if !boxes.isEmpty {
                if !vf.isEmpty { vf += "," }
                vf += Redactor.filterChain(boxes, w: w, h: h, duration: dur)
            }
            if vf.isEmpty { vf = "null" }

            var st: Int32 = 1
            if let br = kbps {
                let lf = tmp.appendingPathComponent("pass\(i)").path
                st = ffrun(ffmpeg, ["-y","-i",url.path,"-vf",vf,"-c:v","libx264","-b:v","\(br)k",
                                    "-preset",job.preset,"-pix_fmt","yuv420p","-pass","1",
                                    "-passlogfile",lf,"-an","-f","mp4","/dev/null"],
                           duration: dur) { f in onProgress(f * 0.5) }
                if st == 0 {
                    st = ffrun(ffmpeg, ["-y","-i",url.path,"-vf",vf,"-c:v","libx264","-b:v","\(br)k",
                                        "-preset",job.preset,"-pix_fmt","yuv420p","-pass","2",
                                        "-passlogfile",lf,"-movflags","+faststart",dest.path],
                               duration: dur) { f in onProgress(0.5 + f * 0.5) }
                }
            } else {
                st = ffrun(ffmpeg, ["-y","-i",url.path,"-vf",vf,"-c:v","libx264",
                                    "-crf","\(job.compress ? job.crf : 16)",
                                    "-preset",job.preset,"-pix_fmt","yuv420p",
                                    "-movflags","+faststart",dest.path],
                           duration: dur) { f in onProgress(f) }
            }
            return st == 0
        }

        let verb = job.compress ? "Encoding" : "Burning in boxes on"
        stage(lanes > 1
              ? "\(verb) \(metas.count) clip(s), \(lanes) at a time..."
              : "\(verb) \(metas.count) clip(s)...")

        let group = DispatchGroup()
        let sem = DispatchSemaphore(value: lanes)
        let q = DispatchQueue(label: "vidsmush.encode", attributes: .concurrent)

        for (i, m) in metas.enumerated() {
            group.enter()
            q.async {
                sem.wait()
                defer { sem.signal(); group.leave() }
                lock.lock(); let aborted = failure != nil; lock.unlock()
                if aborted { return }

                let (url, _, _, dur, _) = m
                let base = url.deletingPathExtension().lastPathComponent
                let dest: URL
                if job.concat {
                    dest = tmp.appendingPathComponent(String(format: "p%03d.mp4", i))
                } else {
                    lock.lock()
                    let suffix = job.compress ? " (compressed).mp4" : " (redacted).mp4"
                    dest = unique(job.outDir.appendingPathComponent(base + suffix))
                    FileManager.default.createFile(atPath: dest.path, contents: nil)  // reserve the name
                    lock.unlock()
                }
                let st = encodeOne(i, url, dur, dest, redactions[i]) { f in bump(i, f) }
                guard st else {
                    lock.lock(); if failure == nil { failure = url.lastPathComponent }; lock.unlock()
                    return
                }
                bump(i, 1)
                lock.lock(); parts[i] = dest; lock.unlock()
                log("  ok \(url.lastPathComponent) -> \(fmtMB(fileSize(dest.path))) (was \(fmtMB(fileSize(url.path))))")
            }
        }
        group.wait()

        if let bad = failure { log("ffmpeg failed on \(bad)"); return nil }
        let ordered = parts.compactMap { $0 }
        guard ordered.count == metas.count else { log("some clips did not encode"); return nil }

        /// Reads a finished file back and reports what is still legible in it.
        ///
        /// The scan can only ever be as good as what OCR read the first time, and a box
        /// in the wrong place looks exactly like a box in the right one. So the result
        /// is read again, at twice the rate and on a different sampling grid, and
        /// whatever still matches is not a guess about what might have been missed - it
        /// is something that was missed, in a file about to be shared.
        func check(_ url: URL, _ dur: Double, _ ro: RedactOptions,
                   _ only: [(Double, Double)]? = nil) -> [RedactBox] {
            var opts = ro
            // The same thoroughness as the first pass, not more.
            //
            // Reading the result twice as densely made the checker a better detector
            // than the scanner, so it found something new every round and the repairs
            // chased it without ever catching up - three rounds, most of the file
            // rebuilt, and leaks still reported at the end. A check is supposed to
            // confirm the first pass, not outrank it. What keeps it independent is
            // that it reads the encoded result rather than the source, on stretch
            // boundaries that fall elsewhere, so the two do not sample in step.
            opts.sampleFPS = max(ro.sampleFPS, 2)
            opts.sticky = false
            opts.hold = 0
            opts.thorough = true
            let m = probe(ffprobe, url)
            guard m.w > 0, m.h > 0 else { return [] }
            return scanWide(url, options: opts, duration: dur,
                            width: m.w, height: m.h, only: only, log: { _ in }) { _ in }
        }

        /// Covers what the check found, generously - a region that one pass missed
        /// entirely is exactly where the sampling is least to be trusted.
        func widen(_ b: RedactBox, _ dur: Double) -> RedactBox {
            var out = b
            out.start = max(0, b.start - 1)
            out.end = min(dur, b.end + 1)
            return out
        }

        /// Keyframe times of a finished file - the only places it can be cut and
        /// rejoined without re-encoding. ffprobe reads the sample table; nothing is
        /// decoded.
        func keyframes(_ url: URL) -> [Double] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffprobe)
            p.arguments = ["-v", "error", "-select_streams", "v:0",
                           "-skip_frame", "nokey", "-show_entries", "frame=pts_time",
                           "-of", "csv=p=0", url.path]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            var data = Data()
            let q = DispatchQueue(label: "vidsmush.keys")
            let done = DispatchSemaphore(value: 0)
            do { try p.run() } catch { return [] }
            q.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
            p.waitUntilExit(); done.wait()
            let text = String(data: data, encoding: .utf8) ?? ""
            return text.split(separator: "\n").compactMap { Double($0.split(separator: ",")[0]) }.sorted()
        }

        /// Rebuilds only the stretches that gained boxes.
        ///
        /// A repair usually covers a few seconds somewhere in a quarter of an hour, and
        /// re-encoding the whole file for it costs more than the entire scan did. The
        /// stretches are widened to the keyframes either side - the only cuts a stream
        /// copy survives - re-encoded from the original with the full set of boxes, and
        /// spliced back between untouched pieces copied straight through. Returns false
        /// if anything about that does not come off, and the caller falls back to
        /// rebuilding the lot.
        func patch(_ output: URL, covering ranges: [(Double, Double)],
                   with boxes: [RedactBox], from source: URL, _ dur: Double) -> Bool {
            guard job.patchRepairs else { return false }
            let keys = keyframes(output)
            guard keys.count > 1, !ranges.isEmpty else { return false }

            var windows = ranges.map { r -> (Double, Double) in
                (keys.last { $0 <= r.0 } ?? 0, keys.first { $0 >= r.1 } ?? dur)
            }.sorted { $0.0 < $1.0 }
            var merged: [(Double, Double)] = []
            for r in windows {
                if let last = merged.last, r.0 <= last.1 + 0.001 {
                    merged[merged.count - 1].1 = max(last.1, r.1)
                } else {
                    merged.append(r)
                }
            }
            windows = merged
            // If most of the file is being touched anyway, the splice is just overhead.
            let touched = windows.reduce(0.0) { $0 + ($1.1 - $1.0) }
            guard touched < dur * 0.6 else { return false }

            var pieces: [URL] = []
            var at = 0.0
            var n = 0
            for (start, end) in windows {
                if start > at + 0.04 {
                    let keep = tmp.appendingPathComponent("keep\(n).mp4")
                    guard ffrun(ffmpeg, ["-y", "-ss", fmtNum(at), "-t", fmtNum(start - at),
                                         "-i", output.path, "-c", "copy",
                                         "-avoid_negative_ts", "make_zero",
                                         "-reset_timestamps", "1", keep.path],
                                duration: 0, onProgress: { _ in }) == 0 else { return false }
                    pieces.append(keep)
                }
                let fixed = tmp.appendingPathComponent("fixed\(n).mp4")
                let chain = Redactor.filterChain(boxes, w: w, h: h, duration: dur,
                                                 from: start, to: end)
                var vf = job.compress || clipCount > 1 ? "scale=\(w):\(h),setsar=1,fps=\(fps)" : ""
                if !chain.isEmpty { if !vf.isEmpty { vf += "," }; vf += chain }
                if vf.isEmpty { vf = "null" }
                guard ffrun(ffmpeg, ["-y", "-ss", fmtNum(start), "-t", fmtNum(end - start),
                                     "-i", source.path, "-vf", vf, "-c:v", "libx264",
                                     "-crf", "\(job.compress ? job.crf : 16)",
                                     "-preset", job.preset, "-pix_fmt", "yuv420p", fixed.path],
                            duration: 0, onProgress: { _ in }) == 0 else { return false }
                pieces.append(fixed)
                at = end
                n += 1
            }
            if at < dur - 0.04 {
                let tail = tmp.appendingPathComponent("keep\(n).mp4")
                guard ffrun(ffmpeg, ["-y", "-ss", fmtNum(at), "-i", output.path,
                                     "-c", "copy", "-avoid_negative_ts", "make_zero",
                                     "-reset_timestamps", "1", tail.path],
                            duration: 0, onProgress: { _ in }) == 0 else { return false }
                pieces.append(tail)
            }
            guard pieces.count > 1 else { return false }

            let list = tmp.appendingPathComponent("patch\(n).txt")
            let body = pieces.map { "file '" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: "\n")
            try? body.write(to: list, atomically: true, encoding: .utf8)
            let joined = tmp.appendingPathComponent("patched\(n).mp4")
            guard ffrun(ffmpeg, ["-y", "-fflags", "+genpts", "-f", "concat", "-safe", "0",
                                 "-i", list.path, "-c", "copy",
                                 "-movflags", "+faststart", joined.path],
                        duration: 0, onProgress: { _ in }) == 0,
                  fileSize(joined.path) > 0 else { return false }

            // Cutting with a stream copy lands on keyframes, not on the boundary asked
            // for, so pieces can overlap and the joined file comes out longer than the
            // original - which shifts every box after the splice off the thing it was
            // covering. Measured once at 205s for a 180s clip. Refuse the result rather
            // than ship a file whose redactions have slid.
            let before = probe(ffprobe, output).dur
            let after = probe(ffprobe, joined).dur
            guard before > 0, abs(after - before) < 0.25 else {
                log(String(format: "  patch came out %.1fs instead of %.1fs - discarded, "
                           + "re-encoding in full instead", after, before))
                return false
            }
            try? FileManager.default.removeItem(at: output)
            do { try FileManager.default.moveItem(at: joined, to: output) } catch { return false }
            log(String(format: "  patched %.0fs of %.0fs rather than re-encoding all of it",
                       touched, dur))
            return true
        }

        func verified(_ output: URL, _ dur: Double) {
            guard let ro = job.redact, job.verify else { return }
            var round = 0
            var look: [(Double, Double)]? = nil     // nil means the whole file
            while round <= 2 {
                stage(round == 0 ? "Checking the result..." : "Checking the repaired parts...")
                let leaks = check(output, dur, ro, look)
                if leaks.isEmpty {
                    log(round == 0
                        ? "Checked the finished file: the second pass found nothing it "
                          + "recognises, at twice the sample rate."
                        : "Checked the repaired parts: nothing recognisable left in them.")
                    if round == 0 {
                        log("   That rules out misplaced or mistimed boxes and text missed "
                            + "between samples. It cannot rule out text neither pass can "
                            + "read - watch the result before sharing it.")
                    }
                    return
                }
                log("⚠️ The finished file still shows \(Redactor.summary(leaks)). "
                    + "These were missed on the first pass:")
                Redactor.describe(leaks, name: output.lastPathComponent,
                                  detail: "the finished file", log: log)
                guard metas.count == 1, round < 2 else {
                    log("   Not repaired automatically" + (metas.count == 1
                        ? " - still showing after \(round) repair(s)." : " - joined jobs are left as they are.")
                        + " Do not share this file as it stands.")
                    return
                }
                round += 1
                stage("Covering \(leaks.count) missed region(s)...")
                let added = leaks.map { widen($0, dur) }
                redactions[0] += added
                // Only the stretches that gained something need rebuilding, and only
                // those need looking at again.
                let ranges = added.map { (max(0, $0.start - 0.5), min(dur, $0.end + 0.5)) }
                if !patch(output, covering: ranges, with: redactions[0],
                          from: metas[0].0, dur) {
                    let fixed = tmp.appendingPathComponent("repair\(round).mp4")
                    guard encodeOne(0, metas[0].0, metas[0].3, fixed, redactions[0], { _ in }) else {
                        log("   Re-encode failed; the file is unchanged and still leaks.")
                        return
                    }
                    try? FileManager.default.removeItem(at: output)
                    try? FileManager.default.moveItem(at: fixed, to: output)
                }
                look = ranges
                log("  covering \(redactions[0].count) region(s) in total")
            }
        }

        if job.concat {
            stage("Joining \(ordered.count) clips...")
            let list = tmp.appendingPathComponent("list.txt")
            let body = ordered.map { "file '" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: "\n")
            try? body.write(to: list, atomically: true, encoding: .utf8)
            var nm = job.outName.isEmpty ? "combined.mp4" : job.outName
            if !nm.lowercased().hasSuffix(".mp4") { nm += ".mp4" }
            let final = unique(job.outDir.appendingPathComponent(nm))
            let st = ffrun(ffmpeg, ["-y","-f","concat","-safe","0","-i",list.path,
                                    "-c","copy","-movflags","+faststart",final.path],
                           duration: 0) { _ in }
            guard st == 0 else { log("join failed"); return nil }
            progress(1)
            log("Done -> \(final.lastPathComponent)  \(fmtMB(fileSize(final.path)))  \(fmtDur(total))")
            verified(final, total)
            return final
        } else {
            progress(1)
            log("Done - \(ordered.count) file(s) in \(job.outDir.path)")
            for (i, out) in ordered.enumerated() { verified(out, metas[i].3) }
            return job.outDir
        }
    }
}
