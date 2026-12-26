import SwiftUI
import Citadel
import NIOCore
import UniformTypeIdentifiers

struct SFTPItem: Identifiable, Hashable {
    var id: String { name }
    let name: String; let isDir: Bool; let size: UInt64?; let modified: Date?
}

@MainActor final class SFTPModel: ObservableObject {
    @Published var path = "."
    @Published var items: [SFTPItem] = []
    @Published var busy = false { didSet { if closing && !busy { close() } } }
    @Published var error: String?
    @Published var shareURL: URL?
    private var sftp: SFTPClient?
    private var closing = false
    let client: SSHClient
    init(client: SSHClient) { self.client = client }

    func join(_ name: String) -> String { path == "/" ? "/" + name : path + "/" + name }

    func load(_ newPath: String? = nil) async {
        busy = true; defer { busy = false }
        do {
            if sftp == nil { sftp = try await client.openSFTP() }
            guard let sftp else { return }
            let target = try await sftp.getRealPath(atPath: newPath ?? path)
            let names = try await sftp.listDirectory(atPath: target)
            var out: [SFTPItem] = []
            for n in names { for c in n.components where c.filename != "." && c.filename != ".." {
                let perms = c.attributes.permissions ?? 0
                let isDir = (perms & 0o170000) == 0o040000 || c.longname.hasPrefix("d")
                out.append(SFTPItem(name: c.filename, isDir: isDir, size: c.attributes.size, modified: c.attributes.accessModificationTime?.modificationTime))
            } }
            items = out.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
            path = target; error = nil
        } catch { self.error = "\(error)" }
    }

    func up() async { await load(path == "/" ? "/" : (path as NSString).deletingLastPathComponent.isEmpty ? "/" : (path as NSString).deletingLastPathComponent) }

    func download(_ item: SFTPItem) async {
        busy = true; defer { busy = false }
        do {
            guard let sftp else { return }
            let buf = try await sftp.withFile(filePath: join(item.name), flags: .read) { try await $0.readAll() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(item.name)
            try Data(buffer: buf).write(to: url)
            shareURL = url
        } catch { self.error = "Download failed: \(error)" }
    }

    func upload(_ url: URL) async {
        busy = true; defer { busy = false }
        do {
            guard let sftp else { return }
            let ok = url.startAccessingSecurityScopedResource(); defer { if ok { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            try await sftp.withFile(filePath: join(url.lastPathComponent), flags: [.write, .create, .truncate]) { f in
                var off: UInt64 = 0; let chunk = 32_000
                while off < UInt64(data.count) {
                    let end = min(data.count, Int(off) + chunk)
                    try await f.write(ByteBuffer(bytes: data[Int(off)..<end]), at: off)
                    off = UInt64(end)
                }
            }
            await load()
        } catch { self.error = "Upload failed: \(error)" }
    }

    func mkdir(_ name: String) async { do { try await sftp?.createDirectory(atPath: join(name)); await load() } catch { self.error = "\(error)" } }
    func rename(_ item: SFTPItem, to new: String) async { do { try await sftp?.rename(at: join(item.name), to: join(new)); await load() } catch { self.error = "\(error)" } }
    func delete(_ item: SFTPItem, at file: String) async {
        do { if item.isDir { try await sftp?.rmdir(at: file) } else { try await sftp?.remove(at: file) }; await load() }
        catch { self.error = "Delete failed: \(error)" }
    }
    func close() { Task { try? await sftp?.close() } }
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
    let server: String

    init(client: SSHClient, server: String) { _m = StateObject(wrappedValue: SFTPModel(client: client)); self.server = server }

    var body: some View {
        NavigationStack {
            List {
                if m.path != "/" {
                    Button { Task { await m.up() } } label: { Label("..", systemImage: "arrow.turn.left.up") }
                }
                ForEach(m.items) { it in
                    Button {
                        Task { if it.isDir { await m.load(m.join(it.name)) } else { await m.download(it) } }
                    } label: {
                        HStack {
                            Image(systemName: it.isDir ? "folder.fill" : "doc").foregroundStyle(it.isDir ? NetTheme.accent : .secondary).frame(width: 26)
                            VStack(alignment: .leading) {
                                Text(it.name).foregroundStyle(.primary)
                                if !it.isDir, let s = it.size { Text(ByteCountFormatter.string(fromByteCount: Int64(s), countStyle: .file)).font(.caption).foregroundStyle(.secondary) }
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
            }
            .overlay { if m.busy { ProgressView().controlSize(.large) } }
            .refreshable { await m.load() }
            .netBG().navigationTitle((m.path as NSString).lastPathComponent.isEmpty ? "/" : (m.path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top) {
                Text(m.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom, 4)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { m.close(); dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Upload file", systemImage: "square.and.arrow.up") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { importing = true } }
                        Button("New folder", systemImage: "folder.badge.plus") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { folderName = ""; newFolder = true } }
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await m.load() } }
                    } label: { Image(systemName: "plus") }.accessibilityLabel("Add")
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { r in
                if case .success(let url) = r { Task { await m.upload(url) } }
            }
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
            .task { await m.load() }
        }
        .onDisappear { m.closeWhenIdle() }     // swiped down, or closed by the session lock (closing twice is harmless)
        .interactiveDismissDisabled(m.busy)    // but a swipe can't cut off an upload halfway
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
