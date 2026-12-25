import Cocoa
import Quartz
import QuickLookThumbnailing
import UniformTypeIdentifiers

// The File Drawer holds files dropped on the menu bar icon until the user sends,
// drags out or removes them. Saved files are remembered by location. Content that
// has no lasting file, such as a browser image, is kept as a copy.

struct DrawerItem: Codable, Equatable {
    let id: UUID
    var path: String
    var bookmark: Data?
    let isCopy: Bool
    let isDirectory: Bool

    var name: String { (path as NSString).lastPathComponent }
    var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }

    // A saved absolute path can belong to an older installation of the drawer.
    func copyURL(in copies: URL) -> URL? {
        guard isCopy, !name.isEmpty, name != ".", name != "..", !name.contains("\0") else { return nil }
        let folder = copies.appendingPathComponent(id.uuidString, isDirectory: true)
        let local = folder.appendingPathComponent(name, isDirectory: isDirectory)
        return local.path == path ? local : nil
    }
}

final class DrawerBatch: NSObject {
    // Everything in this drop, including files that were already in the drawer.
    let ids: [UUID]
    // Only these leave the drawer again after a direct send.
    let newIDs: Set<UUID>
    let problems: [String]
    // The content arrived too long after the drop to open a menu for it.
    let late: Bool

    init(ids: [UUID], newIDs: Set<UUID>, problems: [String], late: Bool) {
        self.ids = ids
        self.newIDs = newIDs
        self.problems = problems
        self.late = late
    }
}

// What a drag offers, in order of preference: a file, a promise to write a file,
// then raw image data.
struct DrawerIntake {
    var files: [URL] = []
    var promises: [NSFilePromiseReceiver] = []
    var images: [Data] = []
    var problems: [String] = []

    static let types: [NSPasteboard.PasteboardType] = [.fileURL]
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) } + [.png, .tiff, .URL]

    static func accepts(_ pasteboard: NSPasteboard) -> Bool { pasteboard.availableType(from: types) != nil }

    init(_ pasteboard: NSPasteboard) {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self, NSFilePromiseReceiver.self, NSImage.self], options: options) ?? []
        var absent: [URL] = []
        for object in objects {
            if let url = object as? URL {
                if FileManager.default.fileExists(atPath: url.path) { files.append(url) } else { absent.append(url) }
            } else if let promise = object as? NSFilePromiseReceiver {
                promises.append(promise)
            } else if let image = object as? NSImage {
                let direct = objects.count == 1 ? pasteboard.data(forType: .png) : nil
                if let png = direct ?? Self.png(from: image) { images.append(png) }
            }
        }
        // Some apps announce the final path together with a promise to create it.
        if !absent.isEmpty, files.isEmpty, promises.isEmpty {
            promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        }
        if promises.isEmpty { problems += absent.map { "\($0.lastPathComponent): The file no longer exists." } }
        if files.isEmpty, promises.isEmpty, images.isEmpty, problems.isEmpty {
            problems.append("This item has only a web address. Save it as a file, then add it.")
        }
    }

    private static func png(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    }
}

@MainActor
final class FileDrawer {
    enum Disposal { case delete, trash }

    let directory: URL
    private(set) var items: [DrawerItem] = []
    private(set) var missing: Set<UUID> = []
    private(set) var copyBytes: Int64 = 0
    // Files added in this run. The drop gave the app access to them, so reading a
    // thumbnail cannot make macOS ask for folder access again after an update.
    private(set) var addedThisRun: Set<UUID> = []
    private var inUse: [UUID: Int] = [:]
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?

    private let io = DispatchQueue(label: "local.trayscale.drawer", qos: .userInitiated)
    private let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private var indexURL: URL { directory.appendingPathComponent("drawer.json") }
    private var copiesURL: URL { directory.appendingPathComponent("Copies", isDirectory: true) }

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Trayscale/File Drawer", isDirectory: true)
    }

    init(directory: URL) { self.directory = directory }

    var countLabel: String {
        let noun = items.contains(where: \.isDirectory) ? "item" : "file"
        return "\(items.count) \(noun)\(items.count == 1 ? "" : "s")"
    }

    func item(_ id: UUID) -> DrawerItem? { items.first { $0.id == id } }
    func isInUse(_ id: UUID) -> Bool { inUse[id] != nil }

    // MARK: Loading and saving

    func load() {
        let files = FileManager.default
        if let data = try? Data(contentsOf: indexURL) {
            if let saved = try? JSONDecoder().decode([DrawerItem].self, from: data) {
                items = saved.filter { !$0.isCopy || $0.copyURL(in: copiesURL) != nil }
            } else {
                // Keep the unreadable list for inspection. Copies are recovered below.
                try? files.moveItem(at: indexURL, to: directory.appendingPathComponent("drawer.unreadable-\(UUID().uuidString).json"))
            }
        }
        // A copy may be the only one that exists, so an unlisted copy returns to the
        // drawer instead of being deleted.
        var known = Set(items.map(\.id))
        let folders = Self.isRealDirectory(copiesURL)
            ? (try? files.contentsOfDirectory(at: copiesURL, includingPropertiesForKeys: nil)) : nil
        for folder in folders ?? [] {
            guard let id = UUID(uuidString: folder.lastPathComponent), !known.contains(id),
                  Self.isRealDirectory(folder),
                  let contents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]),
                  let file = contents.first(where: { $0.lastPathComponent != ".DS_Store" }) else { continue }
            known.insert(id)
            let isDirectory = (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            items.append(DrawerItem(id: id, path: file.path, bookmark: nil, isCopy: true, isDirectory: isDirectory))
        }
        refresh()
        onChange?()
    }

    nonisolated private static func isRealDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.type] as? FileAttributeType) == .typeDirectory
    }

    private func save() {
        do {
            try Self.makePrivateDirectory(directory)
            try JSONEncoder().encode(items).write(to: indexURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
        } catch {
            onError?("The File Drawer list could not be saved. \(error.localizedDescription)")
        }
    }

    nonisolated private static func makePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // Check files away from the main thread; an offline network volume can block.
    func refresh() {
        let snapshot = items
        io.async { [weak self] in
            var moved: [UUID: String] = [:]
            var absent: Set<UUID> = []
            var bytes: Int64 = 0
            for item in snapshot {
                if FileManager.default.fileExists(atPath: item.path) {
                    if item.isCopy { bytes += Self.size(of: item.url) }
                    continue
                }
                var stale = false
                if !item.isCopy, let bookmark = item.bookmark,
                   let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
                   FileManager.default.fileExists(atPath: url.path), !url.path.contains("/.Trash") {
                    moved[item.id] = url.path
                } else {
                    absent.insert(item.id)
                }
            }
            let (movedPaths, absentIDs, total) = (moved, absent, bytes)
            DispatchQueue.main.async {
                guard let self else { return }
                for index in self.items.indices {
                    if let path = movedPaths[self.items[index].id] { self.items[index].path = path }
                }
                if !movedPaths.isEmpty { self.save() }
                guard self.missing != absentIDs || self.copyBytes != total || !movedPaths.isEmpty else { return }
                self.missing = absentIDs
                self.copyBytes = total
                self.onChange?()
            }
        }
    }

    nonisolated private static func size(of url: URL) -> Int64 {
        func bytes(_ url: URL) -> Int64 {
            Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        guard let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return bytes(url) }
        return walk.reduce(bytes(url)) { $0 + (($1 as? URL).map(bytes) ?? 0) }
    }

    // MARK: Adding

    // The app that owns a file in a temporary location may delete it at any time.
    nonisolated static func isTemporary(_ url: URL) -> Bool {
        guard let resolved = realpath(url.path, nil) else { return false }
        defer { free(resolved) }
        let path = String(cString: resolved)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/private/tmp/", "/private/var/tmp/", "/private/var/folders/", home + "/Library/Caches/"].contains { path.hasPrefix($0) }
            || path.contains("/TemporaryItems/")
            || (path.hasPrefix(home + "/Library/Containers/") && path.contains("/Data/tmp/"))
    }

    func add(_ intake: DrawerIntake, completion: @escaping (DrawerBatch) -> Void) {
        let started = ProcessInfo.processInfo.systemUptime
        var ids: [UUID] = []
        var newIDs: Set<UUID> = []
        var problems = intake.problems
        var pending = 1
        func finishOne() {
            pending -= 1
            guard pending == 0 else { return }
            refresh()
            completion(DrawerBatch(ids: ids, newIDs: newIDs, problems: problems,
                                   late: ProcessInfo.processInfo.systemUptime - started > 3))
        }
        func insert(_ result: Result<DrawerItem, Error>, name: String) {
            switch result {
            case .success(let item):
                if let existing = items.first(where: { $0.path == item.path }) {
                    if !ids.contains(existing.id) { ids.append(existing.id) }
                    return
                }
                items.append(item)
                ids.append(item.id)
                newIDs.insert(item.id)
                addedThisRun.insert(item.id)
                save()
                onChange?()
            case .failure(let error): problems.append("\(name): \(error.localizedDescription)")
            }
        }

        let copies = copiesURL
        for url in intake.files {
            // Copy temporary files before returning: they can vanish when the drag ends.
            let ours = items.contains { $0.path == url.standardizedFileURL.path }
            insert(Result { ours || !Self.isTemporary(url) ? try Self.reference(to: url) : try Self.store(url, in: copies, moving: false) },
                   name: url.lastPathComponent)
        }
        for data in intake.images {
            insert(Result { try Self.store(data, in: copies) }, name: "Image")
        }
        for promise in intake.promises {
            let incoming = copies.appendingPathComponent("incoming-\(UUID().uuidString)", isDirectory: true)
            do { try Self.makePrivateDirectory(incoming) } catch {
                problems.append(error.localizedDescription)
                continue
            }
            var remaining = max(1, promise.fileTypes.count)
            pending += remaining
            promise.receivePromisedFiles(atDestination: incoming, options: [:], operationQueue: promiseQueue) { url, error in
                let result = Result { () throws -> DrawerItem in
                    if let error { throw error }
                    // Give every file its own folder, so equal names never collide.
                    return try Self.store(url, in: copies, moving: true)
                }
                DispatchQueue.main.async {
                    insert(result, name: url.lastPathComponent)
                    guard remaining > 0 else { return }
                    remaining -= 1
                    if remaining == 0 { try? FileManager.default.removeItem(at: incoming) }
                    finishOne()
                }
            }
        }
        finishOne()
    }

    nonisolated private static func reference(to original: URL) throws -> DrawerItem {
        var url = original.standardizedFileURL
        if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            url = url.resolvingSymlinksInPath()
        }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        guard values.isDirectory == true || values.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        return DrawerItem(id: UUID(), path: url.path, bookmark: try? url.bookmarkData(options: .minimalBookmark),
                          isCopy: false, isDirectory: values.isDirectory == true)
    }

    nonisolated private static func store(_ url: URL, in copies: URL, moving: Bool) throws -> DrawerItem {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        // A promised link could point outside the drawer.
        guard values.isDirectory == true || values.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        let id = UUID()
        let folder = copies.appendingPathComponent(id.uuidString, isDirectory: true)
        try makePrivateDirectory(folder)
        let target = folder.appendingPathComponent(url.lastPathComponent)
        do {
            if moving { try FileManager.default.moveItem(at: url, to: target) }
            else { try FileManager.default.copyItem(at: url, to: target) }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return DrawerItem(id: id, path: target.path, bookmark: nil, isCopy: true, isDirectory: values.isDirectory == true)
    }

    nonisolated private static func store(_ png: Data, in copies: URL) throws -> DrawerItem {
        let id = UUID()
        let folder = copies.appendingPathComponent(id.uuidString, isDirectory: true)
        try makePrivateDirectory(folder)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let target = folder.appendingPathComponent("Image \(formatter.string(from: Date())).png")
        do { try png.write(to: target) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return DrawerItem(id: id, path: target.path, bookmark: nil, isCopy: true, isDirectory: false)
    }

    // MARK: Removing

    // Originals are never touched. Returns false if an active transfer still needs a file.
    @discardableResult
    func remove(_ ids: Set<UUID>, copies disposal: Disposal) -> Bool {
        let removable = items.filter { ids.contains($0.id) && inUse[$0.id] == nil }
        guard !removable.isEmpty else { return ids.allSatisfy { inUse[$0] == nil } }
        let gone = Set(removable.map(\.id))
        items.removeAll { gone.contains($0.id) }
        missing.subtract(gone)
        save()
        onChange?()
        let root = copiesURL
        let copies = removable.compactMap { $0.copyURL(in: root) }
        io.async { [weak self] in
            for copy in copies {
                let folder = copy.deletingLastPathComponent()
                guard Self.isRealDirectory(root), Self.isRealDirectory(folder) else { continue }
                if disposal == .trash {
                    _ = try? FileManager.default.trashItem(at: copy, resultingItemURL: nil)
                } else {
                    try? FileManager.default.removeItem(at: copy)
                }
                // Never remove siblings or a copy that could not be moved to the Trash.
                _ = rmdir(folder.path)
            }
            DispatchQueue.main.async { self?.refresh() }
        }
        return gone.count == ids.count
    }

    func beginUse(_ ids: [UUID]) { ids.forEach { inUse[$0, default: 0] += 1 }; onChange?() }
    func endUse(_ ids: [UUID]) {
        for id in ids { inUse[id] = inUse[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
        onChange?()
    }

    // Taildrop sends files only, so each folder is sent as a ZIP archive.
    nonisolated static func pathsForSending(_ items: [DrawerItem], workspace: URL,
                                            run: (String, [String]) -> CommandResult) throws -> [String] {
        try items.map { item in
            guard FileManager.default.fileExists(atPath: item.path) else {
                throw TailscaleClientError.invalidResponse("\(item.name) could not be found.")
            }
            guard item.isDirectory else { return item.path }
            let folder = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try makePrivateDirectory(folder)
            let archive = folder.appendingPathComponent(item.name + ".zip").path
            let result = run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", item.path, archive])
            if result.cancelled { throw TailscaleClientError.cancelled }
            guard result.succeeded else { throw TailscaleClientError.invalidResponse("\(item.name) could not be compressed. \(result.failureMessage)") }
            return archive
        }
    }
}

// MARK: - Drag and drop views

// Accepts new content anywhere in the window, but not files dragged from it.
private final class DrawerDropView: NSView {
    var onDrop: ((NSPasteboard) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(DrawerIntake.types)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if let source = sender.draggingSource as? NSView, source.window === window { return [] }
        return sender.draggingSourceOperationMask.contains(.copy) && DrawerIntake.accepts(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDrop?(sender.draggingPasteboard)
        return true
    }
}

// Drags every available file at once.
private final class DrawerDragAllView: NSTextField, NSDraggingSource {
    var urls: () -> [URL] = { [] }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    override func mouseDown(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDragged(with event: NSEvent) {
        let origin = convert(event.locationInWindow, from: nil)
        let items = urls().enumerated().map { index, url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let offset = CGFloat(min(index, 4)) * 4
            item.setDraggingFrame(NSRect(x: origin.x - 16 + offset, y: origin.y - 16 - offset, width: 32, height: 32),
                                  contents: DrawerWindow.genericIcon(name: url.lastPathComponent, isDirectory: url.hasDirectoryPath))
            return item
        }
        if !items.isEmpty { beginDraggingSession(with: items, event: event, source: self) }
    }
}

private final class DrawerTable: NSTableView {
    var onPreview: (() -> Void)?
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: onPreview?()
        case 51, 117: onDelete?()
        default: super.keyDown(with: event)
        }
    }
}

private final class DrawerPanel: NSPanel {
    weak var preview: (QLPreviewPanelDataSource & QLPreviewPanelDelegate)?

    override var canBecomeKey: Bool { true }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = preview; panel.delegate = preview }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
}

// MARK: - Window

@MainActor
final class DrawerWindow: NSObject {
    private let drawer: FileDrawer
    private let panel: DrawerPanel
    private let table = DrawerTable()
    private let dragAll = DrawerDragAllView(labelWithString: "")
    private let summary = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "Drop files here")
    private let sendButton = NSButton(title: "Send All…", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private var shown: [DrawerItem] = []
    private var thumbnails: [UUID: NSImage] = [:]
    private var thumbnailRequests: Set<UUID> = []

    var makeSendMenu: (([UUID]) -> NSMenu)?
    var onDrop: ((NSPasteboard) -> Void)?
    var onBlocked: (() -> Void)?

    init(drawer: FileDrawer) {
        self.drawer = drawer
        panel = DrawerPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 360),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        super.init()
        panel.title = "File Drawer"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        // Stay visible while the user collects files in other apps.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentMinSize = NSSize(width: 300, height: 220)
        panel.preview = self
        panel.setFrameAutosaveName("FileDrawer")

        let content = DrawerDropView(frame: NSRect(x: 0, y: 0, width: 340, height: 360))
        content.onDrop = { [weak self] in self?.onDrop?($0) }
        panel.contentView = content

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 44
        table.style = .inset
        table.allowsMultipleSelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(togglePreview)
        table.onPreview = { [weak self] in self?.togglePreview() }
        table.onDelete = { [weak self] in self?.removeSelected() }
        // Copy only: dragging out must never move the original.
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.setAccessibilityLabel("Files in the drawer")
        let rowMenu = NSMenu()
        rowMenu.autoenablesItems = false
        rowMenu.delegate = self
        table.menu = rowMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        table.backgroundColor = .clear

        dragAll.urls = { [weak self] in self?.availableItems.map(\.url) ?? [] }
        dragAll.alignment = .center
        dragAll.textColor = .secondaryLabelColor
        dragAll.toolTip = "Drag from here to copy every file at once."
        summary.textColor = .secondaryLabelColor
        summary.font = .systemFont(ofSize: 11)
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        empty.textColor = .tertiaryLabelColor
        empty.font = .systemFont(ofSize: 15)
        sendButton.target = self
        sendButton.action = #selector(showSendMenu)
        sendButton.bezelStyle = .rounded
        clearButton.target = self
        clearButton.action = #selector(clearAll)
        clearButton.bezelStyle = .rounded
        clearButton.toolTip = "Empties the drawer. Original files stay where they are, and copies move to the Trash."

        for view in [dragAll, scroll, empty, summary, clearButton, sendButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            dragAll.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            dragAll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            dragAll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: dragAll.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: sendButton.topAnchor, constant: -8),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            sendButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            sendButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            clearButton.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -6),
            clearButton.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor, constant: -8),
            summary.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor)
        ])
        reload()
    }

    var isVisible: Bool { panel.isVisible }
    private var availableItems: [DrawerItem] { shown.filter { !drawer.missing.contains($0.id) } }
    private var selectedIDs: [UUID] { table.selectedRowIndexes.filter { $0 < shown.count }.map { shown[$0].id } }

    func show(near button: NSView?) {
        drawer.refresh()
        reload()
        if !panel.isVisible, let button, let window = button.window, let screen = window.screen {
            let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
            let area = screen.visibleFrame
            let x = min(max(anchor.midX - panel.frame.width / 2, area.minX + 8), area.maxX - panel.frame.width - 8)
            panel.setFrameTopLeftPoint(NSPoint(x: x, y: min(anchor.minY - 6, area.maxY)))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(table)
    }

    func reload() {
        let selected = Set(selectedIDs)
        shown = drawer.items
        let live = Set(shown.map(\.id))
        thumbnails = thumbnails.filter { live.contains($0.key) }
        thumbnailRequests.formIntersection(live)
        table.reloadData()
        table.selectRowIndexes(IndexSet(shown.indices.filter { selected.contains(shown[$0].id) }), byExtendingSelection: false)
        let available = availableItems.count
        empty.isHidden = !shown.isEmpty
        dragAll.stringValue = available > 1 ? "⠿ Drag all \(available)" : ""
        dragAll.isHidden = available < 2
        sendButton.isEnabled = available > 0
        clearButton.isEnabled = !shown.isEmpty
        summary.stringValue = shown.isEmpty ? "" : drawer.countLabel
            + (drawer.copyBytes > 0 ? " · Copies use \(ByteCountFormatter.string(fromByteCount: drawer.copyBytes, countStyle: .file))" : "")
        summary.toolTip = summary.stringValue
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible, QLPreviewPanel.shared().dataSource === self {
            QLPreviewPanel.shared().reloadData()
        }
    }

    // Icons come from the file type, so drawing never waits for a slow volume.
    nonisolated static func genericIcon(name: String, isDirectory: Bool) -> NSImage {
        let type = isDirectory ? UTType.folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    private func icon(for item: DrawerItem) -> NSImage {
        if let ready = thumbnails[item.id] { return ready }
        let type = UTType(filenameExtension: (item.name as NSString).pathExtension)
        let visual = [UTType.image, .movie, .pdf].contains { type?.conforms(to: $0) == true }
        if visual, !item.isDirectory, !drawer.missing.contains(item.id), item.isCopy || drawer.addedThisRun.contains(item.id),
           thumbnailRequests.insert(item.id).inserted {
            let request = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 32, height: 32),
                                                       scale: panel.backingScaleFactor, representationTypes: .thumbnail)
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] result, _ in
                guard let image = result?.nsImage else { return }
                DispatchQueue.main.async {
                    guard let self, let row = self.shown.firstIndex(where: { $0.id == item.id }) else { return }
                    self.thumbnails[item.id] = image
                    self.table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
        return Self.genericIcon(name: item.name, isDirectory: item.isDirectory)
    }

    @objc private func showSendMenu() {
        guard let menu = makeSendMenu?(availableItems.map(\.id)) else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sendButton.bounds.maxY + 4), in: sendButton)
    }

    @objc private func clearAll() { remove(Set(shown.map(\.id))) }
    @objc private func removeSelected() { remove(Set(selectedIDs)) }

    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if !drawer.remove(ids, copies: .trash) { onBlocked?() }
    }

    @objc private func togglePreview() {
        guard let preview = QLPreviewPanel.shared() else { return }
        if preview.isVisible { preview.orderOut(nil) }
        else if !previewItems.isEmpty { panel.makeKeyAndOrderFront(nil); preview.makeKeyAndOrderFront(nil) }
    }

    @objc private func revealSelected() {
        let urls = availableItems.filter { selectedIDs.contains($0.id) }.map(\.url)
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    private var previewItems: [DrawerItem] {
        let ids = selectedIDs
        return availableItems.filter { ids.isEmpty || ids.contains($0.id) }
    }
}

extension DrawerWindow: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row < shown.count, !drawer.missing.contains(shown[row].id) else { return nil }
        return shown[row].url as NSURL
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < shown.count else { return nil }
        let item = shown[row]
        let absent = drawer.missing.contains(item.id)
        let icon = NSImageView(image: icon(for: item))
        icon.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: item.name.components(separatedBy: .newlines).joined(separator: " "))
        name.lineBreakMode = .byTruncatingMiddle
        let folder = ((item.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
        let detail = NSTextField(labelWithString: absent ? "File not found" : (drawer.isInUse(item.id) ? "Sending…" : (item.isCopy ? "Copy kept in the drawer" : folder)))
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        for label in [name, detail] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let labels = NSStackView(views: [name, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        let cell = NSTableCellView()
        cell.alphaValue = absent ? 0.45 : 1
        cell.toolTip = absent ? "The original was deleted or its disk is not connected.\n\(item.path)" : item.path
        for view in [icon, labels] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalToConstant: 32),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            labels.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}

extension DrawerWindow: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // A right-click outside the selection acts on the row under the pointer.
        let clicked = table.clickedRow
        if clicked >= 0, !table.selectedRowIndexes.contains(clicked) {
            table.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        }
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        let usable = availableItems.filter { ids.contains($0.id) }.map(\.id)
        func add(_ title: String, _ action: Selector, enabled: Bool) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = enabled
            menu.addItem(entry)
        }
        add("Quick Look", #selector(togglePreview), enabled: !usable.isEmpty)
        add("Show in Finder", #selector(revealSelected), enabled: !usable.isEmpty)
        let send = NSMenuItem(title: "Send to", action: nil, keyEquivalent: "")
        send.submenu = makeSendMenu?(usable)
        send.isEnabled = !usable.isEmpty
        menu.addItem(send)
        menu.addItem(.separator())
        add("Remove From Drawer", #selector(removeSelected), enabled: true)
    }
}

extension DrawerWindow: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewItems.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        index < previewItems.count ? previewItems[index].url as NSURL : nil
    }
}
