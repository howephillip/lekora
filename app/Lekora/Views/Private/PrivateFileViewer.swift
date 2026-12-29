import SwiftUI
import PDFKit

// A private file, shown from memory. The ordinary file viewer keeps copies on the phone, so it is never used
// here: pictures, PDFs and text only, and nothing is written anywhere.

struct PrivateFileViewer: View {
    @ObservedObject var client: PrivateClient
    let file: PrivateFile

    @Environment(\.dismiss) private var dismiss
    @State private var data: Data?
    @State private var failure: String?

    private var isText: Bool {
        file.isChatCopy || file.mime.hasPrefix("text/") || file.mime == "application/json"
            || ["txt", "md", "csv", "json", "log"].contains((file.name as NSString).pathExtension.lowercased())
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LK.Canvas.page.ignoresSafeArea())
                .navigationTitle(file.name)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let data {
            if file.isImage, let image = picture(data) {
                image.resizable().scaledToFit().padding(LK.Spacing.md)
                    .accessibilityLabel(file.name)
            } else if file.mime == "application/pdf", let document = PDFDocument(data: data) {
                PrivatePDF(document: document)
            } else if isText, let text = String(data: data, encoding: .utf8) {
                reading(text)
            } else {
                LKEmpty("Can’t Show This Here", "Private shows pictures, PDFs and text. Your agent can still be asked about it.",
                        symbol: "doc")
            }
        } else if let failure {
            LKEmpty.failed("Couldn’t Open It", failure) { Task { await load() } }
        } else {
            LKLoading("Opening…")
        }
    }

    private func reading(_ text: String) -> some View {
        let paragraphs = text.components(separatedBy: "\n\n")
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: LK.Spacing.md) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    Text(paragraphs[index])
                        .font(LK.Typography.body)
                        .textSelection(.disabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(LK.Spacing.lg)
        }
    }

    private func picture(_ data: Data) -> Image? {
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #else
        return NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }

    private func load() async {
        failure = nil
        do {
            data = try await client.data(for: file)
        } catch {
            guard !Task.isCancelled else { return }
            failure = PrivateWords.reason(error)
        }
    }
}

#if canImport(UIKit)
/// A PDF to read, scroll and zoom, with nothing to select, copy, drag or open: the pages take no touches.
final class PrivatePDFView: PDFView, PDFViewDelegate {
    override var document: PDFDocument? {
        didSet { seal() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        seal()
    }

    /// PDFKit puts selection and links on the pages' own view, and dragging and the edit menu on this one. The
    /// scroll view between them keeps the scrolling and the pinch.
    private func seal() {
        documentView?.isUserInteractionEnabled = false
        gestureRecognizers?.forEach { $0.isEnabled = false }
        interactions.forEach(removeInteraction)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    /// Should a link be reached some other way (VoiceOver, a keyboard), it asks like any other.
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        PrivateLinks.ask(url)
    }
}

private struct PrivatePDF: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PrivatePDFView {
        let view = PrivatePDFView(frame: .zero)
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateUIView(_ view: PrivatePDFView, context: Context) {}
}
#else
private struct PrivatePDF: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}
}
#endif
