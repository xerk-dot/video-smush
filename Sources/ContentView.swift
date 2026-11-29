import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - UI
//
// Two panels rather than one long shelf of switches. Everything that changes the
// picture's size or quality sits under Output; everything that takes something out of
// the picture sits under Privacy. The split matters because the two halves are
// independent - blacking out does not require compressing, and the window should say
// so by never putting the two sets of controls in the same row.

struct ContentView: View {
    @StateObject var m = Model()
    @State private var dropping = false
    @State private var marking = false

    var body: some View {
        VStack(spacing: 12) {
            header
            clipList
            clipTools
            HStack(alignment: .top, spacing: 12) {
                outputPanel
                privacyPanel
            }
            destinationBar
            if m.running || m.lastOutput != nil { progressBlock }
            logBlock
        }
        .padding(16)
        .frame(minWidth: 860, minHeight: 720)
        .sheet(isPresented: $marking) { RegionEditor(model: m) }
    }

    // MARK: Header

    var header: some View {
        HStack {
            Text("Video Smush").font(.title2.bold())
            Spacer()
            if m.ffmpeg == nil {
                Label("ffmpeg not found", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            } else if !m.clips.isEmpty {
                Text("\(m.clips.count) clips · \(fmtDur(m.totalDuration)) · \(fmtMB(m.totalBytes))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Clips

    var clipList: some View {
        VStack(spacing: 0) {
            if m.clips.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.secondary)
                    Text("Drag video files here").foregroundStyle(.secondary)
                    Text("order top → bottom is the join order")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List(selection: $m.selection) {
                    ForEach(Array(m.clips.enumerated()), id: \.element.id) { i, c in
                        HStack(spacing: 8) {
                            Text("\(i+1).")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                                .frame(width: 26, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.name).lineLimit(1)
                                Text("\(fmtDur(c.duration)) · \(fmtMB(c.bytes)) · \(c.width)×\(c.height)")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .tag(c.id)
                    }
                    .onMove { src, dst in m.clips.move(fromOffsets: src, toOffset: dst) }
                }
                .frame(minHeight: 180)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(dropping ? Color.accentColor.opacity(0.12)
                           : Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(dropping ? Color.accentColor : Color.secondary.opacity(0.25),
                          lineWidth: dropping ? 2 : 1))
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            Task {
                var urls: [URL] = []
                for p in providers {
                    if let item = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
                       let d = item as? Data, let u = URL(dataRepresentation: d, relativeTo: nil) {
                        urls.append(u)
                    }
                }
                urls.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                m.add(urls)
            }
            return true
        }
    }

    var clipTools: some View {
        HStack(spacing: 6) {
            Button("Add…") { pick() }
            Button("Remove") { m.removeSelected() }.disabled(m.selection.isEmpty)
            Button { m.move(up: true) } label: { Image(systemName: "chevron.up") }
                .help("Move the selected clips earlier")
                .disabled(m.selection.isEmpty)
            Button { m.move(up: false) } label: { Image(systemName: "chevron.down") }
                .help("Move the selected clips later")
                .disabled(m.selection.isEmpty)
            Button("Sort by name") { m.sortByName() }.disabled(m.clips.count < 2)
            Spacer()
            Button("Clear") { m.clips = []; m.selection = [] }.disabled(m.clips.isEmpty)
        }
    }

    // MARK: Output

    var outputPanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: $m.mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()

                Toggle("Compress", isOn: $m.compressOn)
                    .help("Off keeps the original size, frame rate and quality - "
                          + "use it to black things out without shrinking the video")

                VStack(alignment: .leading, spacing: 8) {
                    Field("Width") {
                        TextField("1920", text: $m.widthText).frame(width: 62)
                        Text("px").font(.caption).foregroundStyle(.secondary)
                    }
                    Field("Frames") {
                        TextField("30", text: $m.fpsText).frame(width: 62)
                        Text("per second").font(.caption).foregroundStyle(.secondary)
                    }
                    Field("Quality") {
                        Slider(value: $m.crf, in: 18...32, step: 1).frame(width: 118)
                        Text("CRF \(Int(m.crf))")
                            .font(.caption.monospaced()).frame(width: 52, alignment: .leading)
                    }
                    .disabled(m.limitOn)
                    .help("Lower is better looking and larger. Ignored while a size cap is set")
                    Field("Cap size") {
                        Toggle("", isOn: $m.limitOn).labelsHidden()
                        TextField("20", text: $m.limitMB).frame(width: 52).disabled(!m.limitOn)
                        Text("MB").font(.caption)
                            .foregroundStyle(m.limitOn ? .primary : .secondary)
                    }
                    .help("Two passes, aiming to land the finished file under this size")
                }
                .disabled(!m.compressOn)

                Field("Parallel") {
                    Stepper(value: $m.parallel, in: 1...6, step: 1) {
                        Text("\(Int(m.parallel))").font(.caption.monospaced())
                    }
                    Text("clips at once").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Output", systemImage: "square.resize.down")
        }
    }

    // MARK: Privacy

    var privacyPanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Toggle("Black out", isOn: $m.redactOn)
                    // The always list applies whether this is on or off, so saying so
                    // here is the difference between a surprise and a reassurance.
                    if m.alwaysCount > 0 {
                        Text("+\(m.alwaysCount) always")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .help("Strings in ~/.config/vidsmush/always.txt are covered in "
                                  + "every video, whether or not 'Black out' is on")
                    }
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 8) {
                    Field("Cover") {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                                 count: 2),
                                  alignment: .leading, spacing: 2) {
                            ForEach(RedactKind.allCases) { k in
                                Toggle(k.label, isOn: Binding(
                                    get: { m.redactKinds.contains(k) },
                                    set: { on in
                                        if on { m.redactKinds.insert(k) } else { m.redactKinds.remove(k) }
                                    }))
                                .toggleStyle(.checkbox).font(.caption)
                            }
                        }
                    }
                    Field("Scan") {
                        TextField("4", text: $m.scanFPSText).frame(width: 40)
                        Text("frames per second").font(.caption).foregroundStyle(.secondary)
                    }
                    Field("") {
                        Toggle("Keep covered", isOn: $m.redactSticky)
                            .toggleStyle(.checkbox).font(.caption)
                            .help("Once something is found, keep it blacked out to the end of the clip")
                    }
                    Field("") {
                        Toggle("Check result", isOn: $m.verifyOn)
                            .toggleStyle(.checkbox).font(.caption)
                            .help("Read the finished file back and report anything still legible")
                    }
                }
                .disabled(!m.redactOn)

                Divider()

                // Hand-marked regions are covered whether or not anything is scanned,
                // so this stays live with 'Black out' off.
                Field("Regions") {
                    Button("Mark…") { marking = true }
                        .disabled(m.clips.isEmpty)
                        .help("Black out part of the picture yourself - for anything the scan "
                              + "cannot recognise, like text under an overlay")
                    Text(m.manualBoxes.isEmpty ? "none marked" : "\(m.manualBoxes.count) marked")
                        .font(.caption).foregroundStyle(.secondary)
                    if !m.manualBoxes.isEmpty {
                        Button("Clear") { m.manualBoxes = [] }.font(.caption)
                    }
                }
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Privacy", systemImage: "eye.slash")
        }
    }

    // MARK: Destination and run

    var destinationBar: some View {
        HStack(spacing: 8) {
            Text("Save to").font(.caption).foregroundStyle(.secondary)
            Button(m.outDir.lastPathComponent) { chooseDir() }
                .help(m.outDir.path)
            if m.mode == .concat {
                TextField("output name", text: $m.outName).frame(maxWidth: 280)
            }
            Spacer()
            // With every switch off there is no work to do, so the button stays off
            // rather than producing a copy of the input under a new name.
            Button(m.running ? "Working…" : m.compressOn ? "Smush" : "Black out") { m.run() }
                .keyboardShortcut(.defaultAction)
                .disabled(m.running || m.clips.isEmpty || m.ffmpeg == nil
                          || !(m.compressOn || m.redactOn || !m.manualBoxes.isEmpty))
        }
    }

    var progressBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: m.progress)
            HStack {
                Text(m.stage).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let o = m.lastOutput, !m.running {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([o]) }
                        .font(.caption)
                }
            }
        }
    }

    var logBlock: some View {
        ScrollView {
            Text(m.log).font(.caption.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .frame(height: 110)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
    }

    // MARK: Pickers

    func pick() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        if p.runModal() == .OK {
            var u = p.urls
            u.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            m.add(u)
        }
    }

    func chooseDir() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false
        if p.runModal() == .OK, let u = p.url { m.outDir = u }
    }
}

// MARK: - One labelled control row
//
// Every setting is a name on the left and its controls on the right, lined up down a
// single column. Done by hand rather than with a Form because the rows sit inside
// GroupBoxes two to a window, and a Form would want the whole width to itself.

private struct Field<Content: View>: View {
    private let label: String
    private let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}
