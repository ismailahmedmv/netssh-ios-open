import SwiftUI
import Citadel
import NIOCore
import UniformTypeIdentifiers

struct SFTPItem: Identifiable, Hashable {
    var id: String { name }
    let name: String; let isDir: Bool; var isLink = false; let size: UInt64?; let modified: Date?
}

@MainActor final class SFTPModel: ObservableObject {
    @Published var path = "."
    @Published var items: [SFTPItem] = []
    @Published private(set) var busy = false
    /// How many things are running. Several can overlap, and the last one to end decides.
    private var running = 0
    private func starts() { running += 1; busy = true }
    private func ends() { running -= 1; if running == 0 { busy = false; if closing { close() } } }
    @Published var error: String?
    @Published var shareURL: URL?
    private var sftp: SFTPClient?
    private var closing = false
    let client: SSHClient
    init(client: SSHClient, closed: @escaping () -> Void) { self.client = client; self.closed = closed }
    /// Files fetched earlier have been shared by now. Without this they would stay on the device.
    static func removeOldDownloads() { try? FileManager.default.removeItem(at: downloads) }

    func join(_ name: String) -> String { path == "/" ? "/" + name : path + "/" + name }

    func load(_ newPath: String? = nil) async {
        starts(); defer { ends() }
        do {
            if sftp == nil { sftp = try await client.openSFTP() }
            guard let sftp else { return }
            let target = try await sftp.getRealPath(atPath: newPath ?? path)
            let names = try await sftp.listDirectory(atPath: target)
            var out: [SFTPItem] = []
            for n in names { for c in n.components where SFTPTransfer.isPlain(c.filename) {
                let perms = c.attributes.permissions ?? 0
                let isDir = (perms & 0o170000) == 0o040000 || c.longname.hasPrefix("d")
                out.append(SFTPItem(name: c.filename, isDir: isDir, isLink: (perms & 0o170000) == 0o120000, size: c.attributes.size, modified: c.attributes.accessModificationTime?.modificationTime))
            } }
            let found = out
            items = await Task.detached { found.map { ($0, $0.name.lowercased()) }.sorted { ($0.0.isDir ? 0 : 1, $0.1) < ($1.0.isDir ? 0 : 1, $1.1) }.map(\.0) }.value
            path = target; error = nil
        } catch { self.error = "Could not open the folder. \(SFTPTransfer.reason(error))" }
    }

    func up() async { await load(path == "/" ? "/" : (path as NSString).deletingLastPathComponent.isEmpty ? "/" : (path as NSString).deletingLastPathComponent) }

    /// Opens a folder, or a link to one. Fetches anything else.
    func open(_ item: SFTPItem) async {
        if item.isDir { await load(join(item.name)); return }
        if item.isLink {
            starts(); defer { ends() }
            if let mode = try? await sftp?.getAttributes(at: join(item.name)).permissions, mode & 0o170000 == 0o040000 { await load(join(item.name)); return }
        }
        await download(item)
    }

    /// Each download gets its own folder, so the file keeps its name.
    private static let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("sftp")

    func download(_ item: SFTPItem) async {
        starts(); defer { ends() }
        do {
            guard let sftp, SFTPTransfer.isPlain(item.name) else { return }
            let dir = Self.downloads.appendingPathComponent(UUID().uuidString)
            // The file gets the same protection: no other start of a reading while the device is locked.
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
            let url = dir.appendingPathComponent(item.name)
            try await SFTPTransfer.download(sftp, join(item.name), to: url)
            shareURL = url
        } catch { self.error = "Could not download \(item.name). \(SFTPTransfer.reason(error))" }
    }

    func upload(_ url: URL) async {
        starts(); defer { ends() }
        let name = url.lastPathComponent
        do {
            guard let sftp else { return }
            let ok = url.startAccessingSecurityScopedResource(); defer { if ok { url.stopAccessingSecurityScopedResource() } }
            try await SFTPTransfer.upload(sftp, url, to: join(name), isNew: !items.contains { $0.name == name })
            await load()
        } catch { self.error = "Could not upload \(name). \(SFTPTransfer.reason(error))" }
    }

    func mkdir(_ name: String) async { do { guard SFTPTransfer.isPlain(name) else { self.error = "\"\(name)\" is not a valid name."; return }; try await sftp?.createDirectory(atPath: join(name)); await load() } catch { self.error = "Could not create the folder. \(SFTPTransfer.reason(error))" } }
    func rename(_ item: SFTPItem, to new: String) async { do { guard SFTPTransfer.isPlain(new) else { self.error = "\"\(new)\" is not a valid name."; return }; try await sftp?.rename(at: join(item.name), to: join(new)); await load() } catch { self.error = "Could not rename \(item.name). \(SFTPTransfer.reason(error))" } }
    func delete(_ item: SFTPItem, at file: String) async {
        do { if item.isDir { try await sftp?.rmdir(at: file) } else { try await sftp?.remove(at: file) }; await load() }
        catch { self.error = "Could not delete \(item.name). " + (item.isDir ? "Only empty folders can be deleted. " : "") + SFTPTransfer.reason(error) }
    }
    func close() { Task { try? await sftp?.close(); closed() } }
    /// Called when nothing uses the connection any more. May come twice.
    private let closed: () -> Void
    /// Lets an upload or download that is still running finish first.
    func closeWhenIdle() { if busy { closing = true } else { close() } }
}

struct SFTPView: View {
    @StateObject var m: SFTPModel
    @Environment(\.dismiss) var dismiss
    @State var importing = false
    @State var newFolder = false
    @State var folderName = ""
    @State var renaming: SFTPItem?
    @State var renameTo = ""
    @State var deleting: PendingDelete?
    @State var replacing: URL?
    let server: String

    init(client: SSHClient, server: String, closed: @escaping () -> Void = {}) { _m = StateObject(wrappedValue: SFTPModel(client: client, closed: closed)); self.server = server }

    var body: some View {
        NavigationStack {
            List {
                if m.path != "/" {
                    Button { Task { await m.up() } } label: { Label("..", systemImage: "arrow.turn.left.up") }
                }
                ForEach(m.items) { row($0) }
            }
            .overlay { if m.busy { ProgressView().controlSize(.large) } }
            .refreshable { await m.load() }
            .netBG().navigationTitle((m.path as NSString).lastPathComponent.isEmpty ? "/" : (m.path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top) {
                Text(m.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 4)
                    .background(.bar)   // the list scrolls behind it
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { m.closeWhenIdle(); dismiss() }   // an upload that is still running finishes first
                 }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Upload file", systemImage: "square.and.arrow.up") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { importing = true } }
                        Button("New folder", systemImage: "folder.badge.plus") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { folderName = ""; newFolder = true } }
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await m.load() } }
                    } label: { Image(systemName: "plus") }.accessibilityLabel("Add")
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { r in
                guard case .success(let url) = r else { return }
                if m.items.contains(where: { $0.name == url.lastPathComponent }) { replacing = url } else { Task { await m.upload(url) } }
            }
            .alert("Replace “\(replacing?.lastPathComponent ?? "")”?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }), presenting: replacing) { url in
                Button("Cancel", role: .cancel) {}
                Button("Replace", role: .destructive) { Task { await m.upload(url) } }
            } message: { _ in Text("There is already a file with this name in this folder on \(server). This can't be undone.") }
            .alert("New folder", isPresented: $newFolder) {
                TextField("Name", text: $folderName)
                Button("Create") { Task { await m.mkdir(folderName) } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("New name", text: $renameTo)
                Button("Rename") { if let r = renaming { Task { await m.rename(r, to: renameTo) } } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("SFTP", isPresented: Binding(get: { m.error != nil }, set: { if !$0 { m.error = nil } })) { Button("OK") {} } message: { Text(m.error ?? "") }
            .deleteQuestion($deleting)
            .sheet(item: Binding(get: { m.shareURL.map { ShareItem(url: $0) } }, set: { _ in m.shareURL = nil })) { s in ShareSheet(url: s.url) }
            .task { SFTPModel.removeOldDownloads(); await m.load() }
        }
        .onDisappear { m.closeWhenIdle() }     // swiped down, or closed by the session lock (closing twice is harmless)
        .interactiveDismissDisabled(m.busy)    // but a swipe can't cut off an upload halfway
    }
    // On its own, because older compilers give up on the whole list as one expression.
    func row(_ it: SFTPItem) -> some View {
        Button {
            Task { await m.open(it) }
        } label: {
            HStack {
                Image(systemName: it.isDir ? "folder.fill" : "doc").foregroundStyle(it.isDir ? NetTheme.accent : SwiftUI.Color.secondary).frame(width: 26)
                VStack(alignment: .leading) {
                    Text(it.name).foregroundStyle(.primary)
                    if !it.isDir, let s = it.size { Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: s), countStyle: .file)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if it.isDir { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
            }
        }
        .tint(.primary)
        .accessibilityLabel(it.isDir ? "Folder \(it.name)" : "File \(it.name)")
        .swipeActions {
            Button("Delete") { askDelete(it) }.tint(.red)
            Button("Rename") { renameTo = it.name; renaming = it }.tint(.orange)
        }
        .contextMenu {
            if !it.isDir { Button("Download / Share", systemImage: "square.and.arrow.down") { Task { await m.download(it) } } }
            Button("Rename", systemImage: "pencil") { renameTo = it.name; renaming = it }
            Button("Delete", systemImage: "trash", role: .destructive) { askDelete(it) }
        }
    }
    func askDelete(_ it: SFTPItem) {
        // The full path as it is now: a folder that is still opening may change the current folder before the answer.
        let path = m.join(it.name)
        deleting = PendingDelete(title: "Delete “\(it.name)” from \(server)?",
                                 message: "The \(it.isDir ? "folder" : "file") is deleted on the server right away. This can't be undone.") { Task { await m.delete(it, at: path) } }
    }
}

struct ShareItem: Identifiable { let url: URL; var id: String { url.path } }
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Files of a host from the Hosts list, without a terminal.
struct HostFilesView: View {
    @Environment(\.dismiss) var dismiss
    @State private var connection: SideConnection
    @State private var client: SSHClient?
    @State private var problem: String?
    init(host: Host) { _connection = State(wrappedValue: SideConnection(host: host)) }
    var body: some View {
        Group {
            if let client { SFTPView(client: client, server: connection.host.title, closed: connection.end) } else {
                NavigationStack {
                    Group {
                        if let problem {
                            ContentUnavailableView { Label("Couldn't connect", systemImage: "exclamationmark.triangle") } description: { Text(problem) } actions: {
                                Button("Try Again") { self.problem = nil }.buttonStyle(.borderedProminent)
                            }
                        } else {
                            ProgressView("Connecting to \(connection.host.title)…").task { await connect() }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(connection.host.title).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                }
            }
        }
        .connectQuestions(connection.questions) { dismiss() }
        .onDisappear { if client == nil { connection.end() } }   // otherwise SFTPView ends it, after an upload that is still running
    }
    private func connect() async {
        do { client = try await connection.open() } catch { problem = SSHError.friendly(error) }
    }
}
