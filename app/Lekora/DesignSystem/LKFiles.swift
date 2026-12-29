import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Photos and files in the chat, and attachments waiting to be sent (docs/files.md).
public enum LKFileText {
    /// "2.4 MB"
    public static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// For the agents list when a message is only photos or files: "Photo", "3 photos", "report.pdf".
    public static func preview(_ files: [ChatFile]) -> String {
        guard let first = files.first else { return "" }
        if files.allSatisfy(\.isImage) { return files.count == 1 ? "Photo" : "\(files.count) photos" }
        return files.count == 1 ? first.name : "\(files.count) files"
    }

    /// The kinds of image this iPhone can draw.
    private static let drawn = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])

    /// Whether the iPhone can draw it as a picture. Not everything that's called an image is one it can: an SVG or a
    /// CAD drawing is a file like the others. The name's ending decides, else the type it was sent as.
    static func isPhoto(name: String, mime: String) -> Bool {
        let types = [UTType(filenameExtension: (name as NSString).pathExtension.lowercased()), UTType(mimeType: mime)]
        guard let image = types.compactMap({ $0 }).first(where: { $0.conforms(to: .image) }) else { return false }
        return drawn.contains(image.identifier)
    }

    /// 3D models: the ones Lekora or the iPhone shows, and other programs' own.
    static let models: Set<String> = ["stl", "obj", "ply", "3mf", "glb", "gltf", "usdz", "usd", "usda", "usdc", "reality",
                                      "amf", "off", "fbx", "dae", "3ds", "blend", "c4d", "x3d", "wrl"]
    /// Drawings from CAD programs.
    static let cad: Set<String> = ["step", "stp", "iges", "igs", "dwg", "dxf", "f3d", "f3z", "fcstd", "sldprt", "sldasm", "slddrw",
                                   "ipt", "iam", "3dm", "sat", "x_t", "x_b", "brep", "catpart", "catproduct", "skp"]

    /// An SF Symbol for the kind of file.
    public static func symbol(name: String, mime: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        // Before the photos: some of them call themselves an image ("image/vnd.dwg").
        if cad.contains(ext) { return "compass.drawing" }
        if models.contains(ext) || mime.hasPrefix("model/") { return "cube.transparent" }
        if mime.hasPrefix("image/") { return "photo" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime == "application/pdf" || ext == "pdf" { return "doc.richtext" }
        if ["xls", "xlsx", "csv", "tsv", "numbers"].contains(ext) { return "tablecells" }
        if ["zip", "gz", "tar", "tgz", "7z", "rar"].contains(ext) { return "doc.zipper" }
        if ["py", "js", "ts", "swift", "json", "html", "css", "sh", "rb", "go", "rs", "java", "c", "cpp", "yaml", "yml", "sql", "scad"].contains(ext) {
            return "chevron.left.forwardslash.chevron.right"
        }
        if ["ppt", "pptx", "key"].contains(ext) { return "rectangle.on.rectangle" }
        return "doc.text"
    }
}

#if canImport(UIKit)
/// A small picture of an image file, made without loading the whole image.
enum LKThumbnail {
    static func make(from url: URL, maxPixels: CGFloat = 900) -> UIImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { make($0, maxPixels: maxPixels) }
    }

    /// For a picture only in memory (Private's).
    static func make(from data: Data, maxPixels: CGFloat = 900) -> UIImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { make($0, maxPixels: maxPixels) }
    }

    private static func make(_ source: CGImageSource, maxPixels: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
#endif

extension ChatFile {
    /// Shown as a picture in the chat; any other image is a row that opens (`LKFileText.isPhoto`).
    var isPhoto: Bool { isImage && LKFileText.isPhoto(name: name, mime: mime) }
}

/// The photos and files of one message: photos as pictures, everything else as a row with
/// its picture or icon, name, kind and size. Tapping opens it (docs/file-viewer.md).
public struct LKMessageFiles: View {
    private let files: [ChatFile]
    private let fromUser: Bool
    private let instance: String?
    private let ready: Bool
    private let load: (ChatFile) async -> URL?
    private let picture: (ChatFile) async -> URL?
    private let open: (ChatFile) -> Void
    private let opening: String?
    private let data: ((ChatFile) async -> Data?)?

    /// - Parameters:
    ///   - load: the file on the phone (fetched if needed), for photos.
    ///   - picture: the same for the small picture in a file's row (`FilePicture`), with the `instance` it's kept for;
    ///     `ready`: files can be fetched now.
    ///   - opening: the file being fetched to open (`FileToView.id`), shown with a spinner.
    ///   - data: for photos kept only in memory (Private), in place of `load`.
    public init(_ files: [ChatFile], fromUser: Bool, opening: String? = nil, instance: String? = nil, ready: Bool = true,
                load: @escaping (ChatFile) async -> URL?, picture: @escaping (ChatFile) async -> URL? = { _ in nil },
                data: ((ChatFile) async -> Data?)? = nil, open: @escaping (ChatFile) -> Void) {
        self.data = data
        self.files = files
        self.fromUser = fromUser
        self.opening = opening
        self.instance = instance
        self.ready = ready
        self.load = load
        self.picture = picture
        self.open = open
    }

    private var images: [ChatFile] { files.filter(\.isPhoto) }
    private var others: [ChatFile] { files.filter { !$0.isPhoto } }

    public var body: some View {
        HStack {
            if fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
            VStack(alignment: fromUser ? .trailing : .leading, spacing: LK.Spacing.xs) {
                if !images.isEmpty {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: images.count == 1 ? 1 : 2),
                              spacing: 4) {
                        ForEach(images) { file in
                            Button { open(file) } label: {
                                LKImageThumb(file: file, single: images.count == 1, load: load, data: data)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Photo \(file.name)")
                            .accessibilityHint("Opens it")
                        }
                    }
                    .frame(maxWidth: images.count == 1 ? 240 : 260)
                }
                ForEach(others) { file in
                    Button { open(file) } label: {
                        LKFileRow(file: file, fromUser: fromUser, busy: opening == FileToView(file).id, instance: instance,
                                  ready: ready, picture: picture)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens it")
                }
            }
            if !fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
        }
    }
}

/// One file as a row: picture or icon, name, kind and size (like a file in Messages).
struct LKFileRow: View {
    let file: ChatFile
    let fromUser: Bool
    var busy = false
    var instance: String? = nil
    var ready = true
    var picture: (ChatFile) async -> URL? = { _ in nil }
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shown = FileToView(file)
        LKFileRowLayout {
            FilePicture(file: shown, instance: instance, side: 40, tint: fromUser ? LK.Palette.onAccent : LK.Palette.accent,
                        busy: busy, ready: ready) { _ in await picture(file) }
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                    .truncationMode(.middle)
                Text(shown.words())
                    .font(LK.Typography.caption)
                    .opacity(0.75)
            }
            .multilineTextAlignment(.leading)
        }
        .foregroundStyle(fromUser ? LK.Palette.onAccent : .primary)
        .padding(LK.Spacing.sm)
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 260, alignment: .leading)
        .background(fromUser ? LK.Surface.accent : LK.Surface.inset,
                    in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(shown.spoken())
        .accessibilityValue(busy ? "Opening" : "")
    }
}

/// A file's square with its words next to it; at the largest text sizes under it, so the name isn't squeezed into a
/// few letters a line.
struct LKFileRowLayout<Content: View>: View {
    var spacing: CGFloat = LK.Spacing.sm
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) { content }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: spacing) { content }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A photo in a message, loaded from the phone's copy (fetched from the instance first if needed).
struct LKImageThumb: View {
    let file: ChatFile
    let single: Bool
    let load: (ChatFile) async -> URL?
    var data: ((ChatFile) async -> Data?)? = nil
    #if canImport(UIKit)
    @State private var image: UIImage?
    #endif
    @State private var failed = false

    var body: some View {
        // The frame decides the size; the picture only fills it (a filled image's own size
        // would otherwise push the bubble past the screen's edge).
        Rectangle()
            .fill(LK.Surface.inset)
            .frame(height: single ? 220 : 128)
            .frame(maxWidth: .infinity)
            .overlay {
                #if canImport(UIKit)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if failed {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
                #endif
            }
            .clipShape(RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
        .contentShape(Rectangle())
        .task(id: file.file_id) {
            #if canImport(UIKit)
            guard image == nil else { return }
            let made: UIImage?
            if let data {
                guard let bytes = await data(file) else { failed = true; return }
                made = await Task.detached(priority: .userInitiated) { LKThumbnail.make(from: bytes) }.value
            } else {
                guard let url = await load(file) else { failed = true; return }
                made = await Task.detached(priority: .userInitiated) { LKThumbnail.make(from: url) }.value
            }
            if let made { image = made } else { failed = true }
            #endif
        }
    }
}

/// An attachment chosen but not sent yet.
public struct LKPendingAttachment: Identifiable, Equatable {
    public let id = UUID()
    /// A copy in the app's temporary folder.
    public var url: URL
    public var name: String
    public var mime: String
    public var size: Int
    /// 0…1 while uploading.
    public var progress: Double?
    public var failure: String?
    public var uploaded: ChatFile?
    /// The document this is a copy of (From Project): the project doesn't list it a second time.
    public var copyOf: String?

    public init(url: URL, name: String, mime: String, size: Int) {
        self.url = url
        self.name = name
        self.mime = mime
        self.size = size
    }

    public var isImage: Bool { mime.hasPrefix("image/") }
}

/// Attachments above the message bar: small previews with × to remove and upload progress.
public struct LKAttachmentStrip: View {
    private let items: [LKPendingAttachment]
    private let onRemove: (LKPendingAttachment) -> Void

    public init(_ items: [LKPendingAttachment], onRemove: @escaping (LKPendingAttachment) -> Void) {
        self.items = items
        self.onRemove = onRemove
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: LK.Spacing.sm) {
                ForEach(items) { item in
                    LKAttachmentChip(item: item, onRemove: { onRemove(item) })
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.top, LK.Spacing.sm)
        }
    }
}

struct LKAttachmentChip: View {
    let item: LKPendingAttachment
    let onRemove: () -> Void
    #if canImport(UIKit)
    @State private var thumb: UIImage?
    #endif

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LK.Surface.inset)
                #if canImport(UIKit)
                if let thumb {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    VStack(spacing: 2) {
                        Image(systemName: LKFileText.symbol(name: item.name, mime: item.mime)).font(.title3)
                        Text(item.name).font(.caption2).lineLimit(1).truncationMode(.middle)
                            .padding(.horizontal, 4)
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)  // stays inside its square
                    .foregroundStyle(.secondary)
                }
                #endif
                if let progress = item.progress, item.uploaded == nil {
                    Color.black.opacity(0.35)
                    ProgressView(value: progress)
                        .progressViewStyle(.circular)
                        .tint(.white)
                }
                if item.failure != nil {
                    Color.black.opacity(0.35)
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning)
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.6))
                    .frame(width: 44, height: 44, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove \(item.name)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.name)
        .task(id: item.id) {
            #if canImport(UIKit)
            guard item.isImage else { return }
            let url = item.url
            thumb = await Task.detached { LKThumbnail.make(from: url, maxPixels: 200) }.value
            #endif
        }
    }
}

/// An audio file in the chat (not a voice note): plays right here (docs/files.md). Tap the bar to jump.
public struct LKAudioFileBubble: View {
    private let file: ChatFile
    private let fromUser: Bool
    private let isPlaying: Bool
    private let progress: Double
    private let loading: Bool
    private let onToggle: () -> Void
    private let onSeek: (Double) -> Void

    public init(_ file: ChatFile, fromUser: Bool, isPlaying: Bool, progress: Double, loading: Bool,
                onToggle: @escaping () -> Void, onSeek: @escaping (Double) -> Void) {
        self.file = file
        self.fromUser = fromUser
        self.isPlaying = isPlaying
        self.progress = progress
        self.loading = loading
        self.onToggle = onToggle
        self.onSeek = onSeek
    }

    public var body: some View {
        HStack {
            if fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
            HStack(spacing: LK.Spacing.md) {
                Button(action: onToggle) {
                    ZStack {
                        Circle().fill(LK.Palette.accent)
                        if loading {
                            ProgressView().tint(LK.Palette.onAccent)
                        } else {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(LK.Palette.onAccent)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPlaying ? "Pause \(file.name)" : "Play \(file.name)")
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text(file.name)
                        .font(LK.Typography.subheadline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary)
                            Capsule().fill(LK.Palette.accent)
                                .frame(width: max(0, min(1, progress)) * geometry.size.width)
                        }
                        .frame(height: 4)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())  // the bar is thin, the place to tap isn't
                        .onTapGesture { point in
                            onSeek(max(0, min(1, point.x / max(geometry.size.width, 1))))
                        }
                    }
                    .frame(height: 28)
                    .padding(.vertical, -10)
                    .accessibilityHidden(true)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 160)
            }
            .padding(LK.Spacing.md)
            .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
            .frame(maxWidth: 320, alignment: fromUser ? .trailing : .leading)
            if !fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
        }
    }
}

