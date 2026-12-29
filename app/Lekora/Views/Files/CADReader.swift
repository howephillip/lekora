import Foundation
import Network
import simd
import WebKit
#if canImport(UIKit)
import UIKit
#endif

/// STEP and IGES files: exact CAD shapes, turned into triangles by OpenCascade through occt-import-js 0.0.23
/// (LGPL-2.1; `Resources/CAD`, docs/file-viewer.md). It's WebAssembly, so it runs in a web view of its own: hidden,
/// with only what's bundled in the app and no way out. Bytes go in and triangles come back: nothing is written on the
/// phone (the library's own "files" are in the web view's memory), so Private uses it too.
enum CADReader {
    static let extensions: Set<String> = ["step", "stp", "iges", "igs"]
    /// Bigger ones take more memory to read than an iPhone can spare.
    static let maxBytes = 30_000_000
    /// Fewer than other models: the triangles have to come across from the web view.
    static let maxTriangles = 1_500_000
    static let timeLimit: Duration = .seconds(60)

    static let tooLarge = ModelReadError.damaged("This CAD file is too big to read on an iPhone.")
    static let unreadable = ModelReadError.damaged("This file can't be read as a CAD model. It may be damaged, or not be what its name says.")
    static let tooSlow = ModelReadError.damaged("Reading this CAD file took too long. It may have too much detail for an iPhone.")
    static let outOfMemory = ModelReadError.damaged("This CAD model needs more memory than an iPhone can spare.")
    static let blocked = ModelReadError.damaged("CAD files can't be read while Lockdown Mode is on.")
    static let broken = ModelReadError.damaged("Lekora couldn't start its CAD reader.")

    /// A file on the phone.
    static func read(_ url: URL, ext: String) async throws -> Model3D {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ModelReadError.damaged("Lekora couldn't open this file.")
        }
        return try await read(data, ext: ext)
    }

    /// In millimetres, whatever unit the file is in: its real size.
    static func read(_ data: Data, ext: String, timeLimit: Duration = CADReader.timeLimit) async throws -> Model3D {
        guard !data.isEmpty else { throw ModelReadError.empty }
        guard data.count <= maxBytes else { throw tooLarge }
        let iges = ["iges", "igs"].contains(ext.lowercased())
        let loading = Task.detached(priority: .userInitiated) { () throws -> (String, String, String) in
            guard let script = bundled("occt-import-js.js", "txt"), let wasm = bundled("occt-import-js", "wasm"),
                  let library = String(data: script, encoding: .utf8) else { throw broken }
            return (library, wasm.base64EncodedString(), data.base64EncodedString())
        }
        let (library, wasm, file) = try await loading.value
        let meshes = try await CADPage().run(
            library, ["wasm": wasm, "file": file, "iges": iges, "maxTriangles": maxTriangles], limit: timeLimit)
        let making = Task.detached(priority: .userInitiated) { try model(meshes) }
        return try await making.value
    }

    private static func bundled(_ name: String, _ ending: String) -> Data? {
        let url = Bundle.main.url(forResource: name, withExtension: ending)
            ?? Bundle.main.url(forResource: name, withExtension: ending, subdirectory: "CAD")
        return url.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
    }

    // MARK: What comes back

    /// One mesh as the web view hands it over: numbers as base64, 32 bits each.
    struct Packed: Sendable {
        var name = ""
        /// Red, green and blue (0…1), or nothing.
        var color: [Double] = []
        var positions: String
        var normals = ""
        var indices: String
        /// Faces with a colour of their own: first and last triangle, red, green, blue.
        var faces: [[Double]] = []
    }

    static func model(_ meshes: [Packed]) throws -> Model3D {
        var parts = try meshes.map(part)
        parts.removeAll { $0.indices.count < 3 }
        guard !parts.isEmpty else { throw ModelReadError.empty }
        guard parts.reduce(0, { $0 + $1.indices.count / 3 }) <= ModelReader.maxTriangles else { throw ModelReadError.tooBig }
        // As the other readers: past this the last part takes the rest.
        if parts.count > ModelReader.maxParts {
            var rest = Model3D.Part(positions: [], indices: [])
            for part in parts[(ModelReader.maxParts - 1)...] {
                let before = UInt32(rest.positions.count)
                rest.positions += part.positions
                rest.indices += part.indices.map { $0 + before }
            }
            parts.replaceSubrange((ModelReader.maxParts - 1)..., with: [rest])
        }
        // CAD programs mostly have z up, as 3D printing does.
        return Model3D(parts: parts, unit: .millimeters, up: .z)
    }

    private static func part(_ mesh: Packed) throws -> Model3D.Part {
        guard let points = Data(base64Encoded: mesh.positions), let corners = Data(base64Encoded: mesh.indices),
              let turns = Data(base64Encoded: mesh.normals), points.count % 12 == 0, corners.count % 12 == 0
        else { throw unreadable }
        let positions = triples(points)
        let indices = [UInt32](unsafeUninitializedCapacity: corners.count / 4) { out, count in
            count = corners.copyBytes(to: out) / 4
        }
        var highest: UInt32 = 0
        var i = 0
        while i < indices.count {
            highest = max(highest, indices[i])
            i += 1
        }
        guard indices.isEmpty || Int(highest) < positions.count else { throw unreadable }

        var part = Model3D.Part(name: mesh.name.isEmpty ? nil : mesh.name, positions: positions, indices: indices)
        if turns.count == points.count { part.normals = triples(turns) }
        part.color = color(mesh.color[...])
        guard !mesh.faces.isEmpty else { return part }
        // Each face has corners of its own, so colouring a face's corners colours exactly that face.
        let plain = part.color ?? SIMD4(0.72, 0.74, 0.77, 1)
        var colors = [SIMD4<Float>](repeating: plain, count: positions.count)
        let triangles = indices.count / 3
        for face in mesh.faces where face.count == 5 {
            guard face[0] >= 0, face[1] >= face[0], face[1] < Double(triangles), let own = color(face[2...]) else { continue }
            var corner = Int(face[0]) * 3
            let end = Int(face[1]) * 3 + 3
            while corner < end {
                colors[Int(indices[corner])] = own
                corner += 1
            }
        }
        part.colors = colors
        return part
    }

    private static func color(_ values: ArraySlice<Double>) -> SIMD4<Float>? {
        guard values.count == 3, values.allSatisfy(\.isFinite) else { return nil }
        let c = values.map { Float(min(max($0, 0), 1)) }
        return SIMD4(c[0], c[1], c[2], 1)
    }

    private static func triples(_ data: Data) -> [SIMD3<Float>] {
        let count = data.count / 12
        return data.withUnsafeBytes { raw in
            [SIMD3<Float>](unsafeUninitializedCapacity: count) { out, made in
                var i = 0
                while i < count {
                    let at = i * 12
                    out[i] = SIMD3(raw.loadUnaligned(fromByteOffset: at, as: Float.self),
                                   raw.loadUnaligned(fromByteOffset: at + 4, as: Float.self),
                                   raw.loadUnaligned(fromByteOffset: at + 8, as: Float.self))
                    i += 1
                }
                made = count
            }
        }
    }
}

// MARK: - The web view

/// One reading, in a web view made for it and thrown away after: nothing of one file is there for the next.
@MainActor
private final class CADPage: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var waiting: CheckedContinuation<[CADReader.Packed], Error>?
    private var clock: Task<Void, Never>?
    private var arguments: [String: Any] = [:]

    /// Nothing is ever asked for: the library and the file are handed in. These are the locks on that.
    private static let rules = #"[{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}}]"#
    /// "eval" is for the library's own glue and for WebAssembly. No source of anything is allowed.
    private static let page = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-eval' 'wasm-unsafe-eval'">
    <meta http-equiv="x-dns-prefetch-control" content="off"></head><body></body></html>
    """

    private static let reading = """
    if (typeof WebAssembly !== 'object') return { trouble: 'blocked' };
    try {
      const occt = await occtimportjs({ wasmBinary: Uint8Array.fromBase64(wasm), locateFile: (path) => path,
                                        print: () => {}, printErr: () => {} });
      const options = { linearUnit: 'millimeter', linearDeflectionType: 'bounding_box_ratio',
                        linearDeflection: 0.001, angularDeflection: 0.5 };
      const content = Uint8Array.fromBase64(file);
      const result = iges ? occt.ReadIgesFile(content, options) : occt.ReadStepFile(content, options);
      if (!result || !result.success) return { trouble: 'unreadable' };
      let triangles = 0;
      for (const mesh of result.meshes) triangles += mesh.index.array.length / 3;
      if (triangles > maxTriangles) return { trouble: 'detail' };
      const pack = (Numbers, values) => new Uint8Array(Numbers.from(values).buffer).toBase64();
      // The reader hands colours back as light amounts; the file's own are what a screen is given.
      const screen = (c) => c <= 0.0031308 ? c * 12.92 : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
      return { meshes: result.meshes.map((mesh) => ({
        name: String(mesh.name || ''),
        color: mesh.color ? Array.from(mesh.color, screen) : [],
        positions: pack(Float32Array, mesh.attributes.position.array),
        normals: mesh.attributes.normal ? pack(Float32Array, mesh.attributes.normal.array) : '',
        indices: pack(Uint32Array, mesh.index.array),
        faces: (mesh.brep_faces || []).filter((f) => f.color)
          .map((f) => [f.first, f.last, ...Array.from(f.color, screen)])
      })) };
    } catch (e) {
      return { trouble: /memory|OOM|alloc/i.test(String((e && e.message) || e)) ? 'memory' : 'unreadable' };
    }
    """

    func run(_ library: String, _ arguments: [String: Any], limit: Duration) async throws -> [CADReader.Packed] {
        let list = try? await WKContentRuleListStore.default()
            .compileContentRuleList(forIdentifier: "lekora-cad-sealed", encodedContentRuleList: Self.rules)
        guard let list else { throw CADReader.broken }
        try Task.checkCancellation()

        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        // Should a lock ever miss something, it goes to a port nothing can listen on, its name unlooked-up.
        store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))]
        configuration.websiteDataStore = store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Not Lockdown Mode, unlike a private page: it turns WebAssembly off.
        configuration.userContentController.add(list)
        configuration.userContentController.addUserScript(
            WKUserScript(source: library, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let view = WKWebView(frame: CGRect(x: -10, y: -10, width: 1, height: 1), configuration: configuration)
        view.navigationDelegate = self
        #if canImport(UIKit)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        // In a window, behind everything: iOS doesn't hurry a page that's nowhere.
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first?
            .insertSubview(view, at: 0)
        #endif
        webView = view
        self.arguments = arguments

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    waiting = continuation
                    return finish(.failure(CancellationError()))
                }
                waiting = continuation
                clock = Task {
                    try? await Task.sleep(for: limit)
                    guard !Task.isCancelled else { return }
                    self.finish(.failure(CADReader.tooSlow))
                }
                view.loadHTMLString(Self.page, baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    /// Once; the web view goes with it, and whatever it still runs.
    private func finish(_ result: Result<[CADReader.Packed], Error>) {
        guard let waiting else { return }
        self.waiting = nil
        clock?.cancel()
        clock = nil
        arguments = [:]
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        waiting.resume(with: result)
    }

    private func answered(_ value: Any) {
        guard let reply = value as? [String: Any] else { return finish(.failure(CADReader.unreadable)) }
        if let trouble = reply["trouble"] as? String {
            let why: ModelReadError = switch trouble {
            case "blocked": CADReader.blocked
            case "detail": ModelReadError.tooBig
            case "memory": CADReader.outOfMemory
            default: CADReader.unreadable
            }
            return finish(.failure(why))
        }
        guard let meshes = reply["meshes"] as? [[String: Any]] else { return finish(.failure(CADReader.unreadable)) }
        finish(.success(meshes.map { mesh in
            CADReader.Packed(name: mesh["name"] as? String ?? "", color: mesh["color"] as? [Double] ?? [],
                             positions: mesh["positions"] as? String ?? "", normals: mesh["normals"] as? String ?? "",
                             indices: mesh["indices"] as? String ?? "", faces: mesh["faces"] as? [[Double]] ?? [])
        }))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.callAsyncJavaScript(Self.reading, arguments: arguments, in: nil, in: .page) { [weak self] result in
            switch result {
            case .success(let value): self?.answered(value)
            // The script never ran to its end: the library didn't load, or the page was too big for it.
            case .failure: self?.finish(.failure(CADReader.unreadable))
            }
        }
        arguments = [:]
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(CADReader.broken))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(CADReader.broken))
    }

    /// iOS ends a web view that asks for too much memory; the app goes on.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(CADReader.outOfMemory))
    }

    /// Only the empty page it starts with.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }
}
