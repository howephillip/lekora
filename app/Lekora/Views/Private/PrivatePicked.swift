import SwiftUI
import ImageIO
import PhotosUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// A photo or file chosen for Private, held in memory. Unlike an ordinary attachment (`AttachmentImport`), no
/// copy of it is made anywhere on the phone.
struct PrivatePicked: Identifiable {
    let id = UUID()
    let name: String
    let mime: String
    let data: Data

    var isImage: Bool { mime.hasPrefix("image/") }

    private static func stamp() -> String {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return format.string(from: Date())
    }

    static func make(_ data: Data, name: String, type: UTType?) throws -> PrivatePicked {
        guard data.count <= PrivateClient.maxFileBytes else { throw PrivateError.tooLarge }
        guard let type, type.conforms(to: .image), !type.conforms(to: .svg) else {
            return PrivatePicked(name: name, mime: type?.preferredMIMEType ?? "application/octet-stream", data: data)
        }
        let clean = try withoutDetails(data)
        guard clean.redrawn else { return PrivatePicked(name: name, mime: type.preferredMIMEType ?? "image/jpeg", data: clean.data) }
        return PrivatePicked(name: (name as NSString).deletingPathExtension + ".jpg", mime: "image/jpeg", data: clean.data)
    }

    /// A photo says where and when it was taken, and on what. In Private none of that goes along: only which way
    /// up it is. The picture itself isn't touched, except a kind that can't be copied without them, which is drawn
    /// anew as a JPEG. One whose details can't be taken out isn't sent.
    static func withoutDetails(_ data: Data) throws -> (data: Data, redrawn: Bool) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              CGImageSourceGetCount(source) > 0 else { return (data, false) }   // not a picture after all
        let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let kept = CGImageMetadataCreateMutable()
        if let turned = facts[kCGImagePropertyOrientation] {
            CGImageMetadataSetValueMatchingImageProperty(kept, kCGImagePropertyTIFFDictionary,
                                                         kCGImagePropertyTIFFOrientation, turned as CFTypeRef)
        }
        let out = NSMutableData()
        if let copy = CGImageDestinationCreateWithData(out, type, CGImageSourceGetCount(source), nil),
           CGImageDestinationCopyImageSource(copy, source, [kCGImageDestinationMetadata: kept,
                                                            kCGImageDestinationMergeMetadata: false] as CFDictionary, nil),
           !hasDetails(out as Data), turn(out as Data) == turn(data) {
            return (out as Data, false)
        }
        guard hasDetails(data) else { return (data, false) }
        #if canImport(UIKit)
        if let drawn = UIImage(data: data)?.jpegData(compressionQuality: 0.9), !hasDetails(drawn) { return (drawn, true) }
        #endif
        throw PrivateError(code: "CLIENT", reason: "That picture’s location couldn’t be removed, so it wasn’t added.")
    }

    /// Which way up a picture is (1: as it's stored).
    private static func turn(_ data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return 1 }
        return facts[kCGImagePropertyOrientation] as? Int ?? 1
    }

    /// Whether a picture still says where it was taken, when, or on what.
    static func hasDetails(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        let camera = facts[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let taken = facts[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        return facts[kCGImagePropertyGPSDictionary] != nil || camera[kCGImagePropertyTIFFModel] != nil
            || taken[kCGImagePropertyExifDateTimeOriginal] != nil
    }

    /// From the photo library. HEIC photos become JPEG, which every model and tool reads.
    static func photo(_ item: PhotosPickerItem, index: Int) async throws -> PrivatePicked {
        let type = item.supportedContentTypes.first
        let isMovie = type?.conforms(to: .movie) ?? false
        var loaded: Data?
        if isMovie {
            // Its size is looked at before it's read: a long video read whole into memory could end the app.
            let video = try await item.loadTransferable(type: PrivateVideo.self)
            if video?.tooLarge == true { throw PrivateError.tooLarge }
            loaded = video?.data
        } else {
            loaded = try await item.loadTransferable(type: Data.self)
        }
        guard let data = loaded else {
            throw PrivateError(code: "CLIENT", reason: "That item couldn’t be read.")
        }
        let base = (isMovie ? "Video " : "Photo ") + stamp() + (index > 0 ? " \(index + 1)" : "")
        #if canImport(UIKit)
        if let type, type.conforms(to: .heic) || type.conforms(to: .heif),
           let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) {
            return try make(jpeg, name: base + ".jpg", type: .jpeg)
        }
        #endif
        let ext = type?.preferredFilenameExtension ?? (isMovie ? "mov" : "jpg")
        return try make(data, name: base + "." + ext, type: type)
    }

    /// From Files.
    static func file(_ url: URL) throws -> PrivatePicked {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= PrivateClient.maxFileBytes else { throw PrivateError.tooLarge }
        return try make(Data(contentsOf: url), name: url.lastPathComponent,
                        type: UTType(filenameExtension: url.pathExtension))
    }

    /// From Files, off the main thread and through the file coordinator, which fetches a file that's only in the
    /// cloud. No copy is made: it's read straight into memory.
    static func read(_ url: URL) async throws -> PrivatePicked {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                var result: Result<PrivatePicked, Error> = .failure(CocoaError(.fileReadUnknown))
                var refused: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &refused) { readable in
                    result = Result { try file(readable) }
                }
                done.resume(with: refused.map { .failure($0) } ?? result)
            }
        }
    }

    #if canImport(UIKit)
    /// A picture just taken.
    static func camera(_ image: UIImage) throws -> PrivatePicked {
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else {
            throw PrivateError(code: "CLIENT", reason: "That picture couldn’t be read.")
        }
        return try make(jpeg, name: "Photo \(stamp()).jpg", type: .jpeg)
    }
    #endif

    static func words(_ error: Error) -> String {
        (error as? PrivateError)?.reason ?? "That item couldn’t be read."
    }
}

/// A video from the photo library, read into memory from the picker's handover file, which is then removed.
private struct PrivateVideo: Transferable {
    var data: Data?
    var tooLarge = false

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            defer { if !received.isOriginalFile { try? FileManager.default.removeItem(at: received.file) } }
            let size = (try FileManager.default.attributesOfItem(atPath: received.file.path)[.size] as? NSNumber)?.intValue
            guard (size ?? 0) <= PrivateClient.maxFileBytes else { return PrivateVideo(tooLarge: true) }
            return PrivateVideo(data: try Data(contentsOf: received.file))
        }
    }
}
