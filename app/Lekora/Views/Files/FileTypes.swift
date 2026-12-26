import Foundation
import simd

/// One file to open, wherever it came from: a task on the Board, a chat, a past chat (docs/file-viewer.md).
struct FileToView: Identifiable, Equatable, Hashable, Sendable {
    /// The same file always has the same id (its picture is kept under it): "chat-<file_id>", "task-<board>-<task>-<id>".
    let id: String
    let name: String
    let mime: String
    let size: Int

    var ext: String { (name as NSString).pathExtension.lowercased() }
}

/// A file being opened, and the ones next to it (the same task, the same message) to step through.
struct FilesToView: Identifiable {
    let files: [FileToView]
    /// The one to show first (`FileToView.id`).
    let first: String
    /// The file on the phone, fetched from the instance if it isn't there yet.
    let load: @MainActor (FileToView) async throws -> URL

    var id: String { first }
}

/// A 3D model, whatever file it came from. Positions are in the file's own numbers; `unit` says what they are.
struct Model3D: Sendable {
    struct Part: Sendable {
        var name: String?
        /// Three indices per triangle, counter-clockwise seen from outside.
        var positions: [SIMD3<Float>]
        var indices: [UInt32]
        /// One per position, unit length. Empty: the scene works them out (flat across sharp edges).
        var normals: [SIMD3<Float>] = []
        /// One colour per position (0…1), if the file has them.
        var colors: [SIMD4<Float>] = []
        /// The whole part's colour, if the file has one.
        var color: SIMD4<Float>?
        /// One per position, with `texture` (PNG or JPEG data).
        var uvs: [SIMD2<Float>] = []
        var texture: Data?
    }

    enum Unit: Sendable { case millimeters, meters, unknown }
    enum Up: Sendable { case y, z }

    var parts: [Part]
    var unit: Unit
    /// Which way is up in the file: z for 3D printing (STL, 3MF), y for most others.
    var up: Up
}

/// What reading a file can end in. The words are shown to the owner as they are.
enum ModelReadError: LocalizedError, Equatable {
    case damaged(String)
    case empty
    case tooBig

    var errorDescription: String? {
        switch self {
        case .damaged(let what): what
        case .empty: "There's nothing to see in this file: it has no shape in it."
        case .tooBig: "This model has more detail than an iPhone can draw."
        }
    }
}
