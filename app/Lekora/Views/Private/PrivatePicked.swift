import SwiftUI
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

    private static func make(_ data: Data, name: String, type: UTType?) throws -> PrivatePicked {
        guard data.count <= PrivateClient.maxFileBytes else { throw PrivateError.tooLarge }
        return PrivatePicked(name: name, mime: type?.preferredMIMEType ?? "application/octet-stream", data: data)
    }

    /// From the photo library. HEIC photos become JPEG, which every model and tool reads.
    static func photo(_ item: PhotosPickerItem, index: Int) async throws -> PrivatePicked {
        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw PrivateError(code: "CLIENT", reason: "That item couldn’t be read.")
        }
        let type = item.supportedContentTypes.first
        let isMovie = type?.conforms(to: .movie) ?? false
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
