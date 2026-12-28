import SwiftUI
#if canImport(UIKit)
import LinkPresentation
import UniformTypeIdentifiers
#endif

/// Send Project… (docs/projects.md): a readable summary and the project's files, through the iPhone's share sheet.
enum ProjectSharing {
    /// The summary, in plain words that read well in a mail or a note. Chats go by their titles only (never
    /// by their last message), and files that couldn't be fetched (`missing`) aren't listed.
    static func summary(of detail: ProjectDetail, without missing: Set<String> = [], agentName: (String) -> String) -> String {
        let project = detail.project
        var lines = [project.icon + " " + project.name]
        if !project.goal.isEmpty { lines.append(project.goal) }
        if !detail.tasks.isEmpty {
            lines.append("")
            lines.append("Tasks (\(project.tasks_done) of \(project.tasks_total) done)")
            for task in detail.tasks {
                let who = task.profile_id.map { " (" + agentName($0) + ")" } ?? ""
                lines.append("- \(word(for: task.status)): \(task.title)\(who)")
            }
        }
        if !detail.chats.isEmpty {
            lines.append("")
            lines.append("Chats")
            for chat in detail.chats {
                let who = chat.profile_id.map { " (" + agentName($0) + ")" } ?? ""
                let title = chat.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled chat"
                lines.append("- \(title)\(who)")
            }
        }
        let files = detail.files.filter { !missing.contains($0.file_id) }
        if !files.isEmpty {
            lines.append("")
            lines.append("Files")
            lines += files.map { "- " + $0.name }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func word(for status: String) -> String {
        switch status {
        case "done": return "Done"
        case "working": return "Working"
        case "blocked": return "Needs you"
        default: return "Up next"
        }
    }

    /// The summary as a file for the apps that only take files, named after the project.
    static func summaryFile(_ text: String, named name: String,
                            in folder: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let into = folder.appendingPathComponent("SentProjects", isDirectory: true)
        try? FileManager.default.removeItem(at: into)  // only the one being sent is kept
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        let url = into.appendingPathComponent((safe.isEmpty ? "Project" : safe) + ".txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }
}

/// What's ready to be shared.
struct ProjectPackage: Identifiable {
    let id = UUID()
    let name: String
    let text: String
    let summaryFile: URL
    let files: [URL]
}

#if canImport(UIKit)
/// Mail, Messages, Notes and Copy get the summary as words; everything else (Files, Drive…) as a text file.
final class ProjectSummaryItem: NSObject, UIActivityItemSource {
    let title: String
    let text: String
    let file: URL

    init(title: String, text: String, file: URL) {
        self.title = title
        self.text = text
        self.file = file
    }

    static func wantsWords(_ type: UIActivity.ActivityType?) -> Bool {
        guard let type else { return false }
        return [.mail, .message, .copyToPasteboard, UIActivity.ActivityType("com.apple.mobilenotes.SharingExtension")]
            .contains(type)
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { file }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        Self.wantsWords(activityType) ? text : file
    }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String { title }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = title
        return metadata
    }
}

struct ProjectShareSheet: UIViewControllerRepresentable {
    let package: ProjectPackage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let summary = ProjectSummaryItem(title: package.name, text: package.text, file: package.summaryFile)
        return UIActivityViewController(activityItems: [summary] + package.files, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
