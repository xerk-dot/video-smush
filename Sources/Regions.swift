import SwiftUI
import AppKit

// MARK: - Marking regions by hand
//
// The detector can only cover what it recognises, and a screen recording is full of
// things it cannot: a chat bubble with an avatar sitting across the line, a name in a
// font Vision reads as something else, a face in a call thumbnail. None of that is a
// pattern problem - no pattern describes them - so this is the other half of the tool:
// a frame of the video, and a rectangle drawn over the part that should not be in it.
//
// What is drawn here is covered for the whole clip. A field that was sensitive at one
// moment is almost always sensitive at every moment it is on screen, and a box that
// only applies for part of the video is a box that can be scrolled out from under.

struct RegionEditor: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss

    @State private var frame: NSImage? = nil
    @State private var at: Double = 0
    @State private var loading = false
    @State private var drag: (from: CGPoint, to: CGPoint)? = nil

    private var clip: Clip? { model.clips.first }
    private var sourceW: Double { Double(clip?.width ?? 0) }
    private var sourceH: Double { Double(clip?.height ?? 0) }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Drag over anything that should be blacked out")
                    .font(.headline)
                Spacer()
                Text(clip?.name ?? "").font(.caption).foregroundStyle(.secondary)
            }

            canvas
                .background(Color.black.opacity(0.25))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            HStack(spacing: 8) {
                Text("Frame").font(.caption)
                Slider(value: $at, in: 0...max(1, clip?.duration ?? 1)) { editing in
                    if !editing { load() }
                }
                Text(fmtDur(at)).font(.caption.monospaced()).frame(width: 52)
                if loading { ProgressView().controlSize(.small) }
            }

            HStack {
                Text(model.manualBoxes.isEmpty
                     ? "Nothing marked yet"
                     : "\(model.manualBoxes.count) region(s) — covered for the whole clip")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Remove last") { if !model.manualBoxes.isEmpty { model.manualBoxes.removeLast() } }
                    .disabled(model.manualBoxes.isEmpty)
                Button("Clear") { model.manualBoxes = [] }
                    .disabled(model.manualBoxes.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 900, height: 700)
        .onAppear { load() }
    }

    private var canvas: some View {
        GeometryReader { geo in
            // The picture is letterboxed into whatever room there is, and every
            // rectangle is stored in pixels of the source, so what is drawn here means
            // the same thing at any window size.
            let scale = sourceW > 0 && sourceH > 0
                ? min(geo.size.width / sourceW, geo.size.height / sourceH) : 1
            let shownW = sourceW * scale, shownH = sourceH * scale
            let ox = (geo.size.width - shownW) / 2, oy = (geo.size.height - shownH) / 2

            ZStack(alignment: .topLeading) {
                if let frame {
                    Image(nsImage: frame)
                        .resizable()
                        .frame(width: shownW, height: shownH)
                        .offset(x: ox, y: oy)
                } else {
                    Text("Add a clip to mark regions on it")
                        .foregroundStyle(.secondary)
                        .frame(width: geo.size.width, height: geo.size.height)
                }

                ForEach(model.manualBoxes.indices, id: \.self) { i in
                    let b = model.manualBoxes[i]
                    Rectangle()
                        .fill(Color.black)
                        .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 1))
                        .frame(width: max(1, b.w * scale), height: max(1, b.h * scale))
                        .offset(x: ox + b.x * scale, y: oy + b.y * scale)
                }

                if let drag {
                    let r = rect(drag.from, drag.to)
                    Rectangle()
                        .fill(Color.black.opacity(0.55))
                        .overlay(Rectangle().stroke(Color.yellow, lineWidth: 1.5))
                        .frame(width: max(1, r.width), height: max(1, r.height))
                        .offset(x: r.minX, y: r.minY)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { drag = (from: $0.startLocation, to: $0.location) }
                    .onEnded { value in
                        defer { drag = nil }
                        guard scale > 0, sourceW > 0 else { return }
                        let r = rect(value.startLocation, value.location)
                        // Back into source pixels, clamped to the picture: a drag that
                        // runs off the edge should cover to the edge, not past it.
                        let x = max(0, (r.minX - ox) / scale)
                        let y = max(0, (r.minY - oy) / scale)
                        let w = min(sourceW - x, r.width / scale)
                        let h = min(sourceH - y, r.height / scale)
                        guard w > 2, h > 2 else { return }
                        model.manualBoxes.append(ManualBox(x: x, y: y, w: w, h: h))
                    }
            )
        }
    }

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func load() {
        guard let clip, let ffmpeg = Tool.find("ffmpeg") else { return }
        loading = true
        let when = at
        DispatchQueue.global(qos: .userInitiated).async {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("vidsmush-frame-\(UUID().uuidString).png")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-y", "-v", "error", "-ss", String(when), "-i", clip.url.path,
                           "-frames:v", "1", tmp.path]
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            let image = NSImage(contentsOf: tmp)
            try? FileManager.default.removeItem(at: tmp)
            DispatchQueue.main.async {
                if let image { frame = image }
                loading = false
            }
        }
    }
}
