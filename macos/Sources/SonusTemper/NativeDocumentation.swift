import Foundation
import SwiftUI

struct NativeDocumentationView: View {
    struct Guide: Identifiable, Hashable {
        let id: String
        let title: String
    }

    private let guides = [
        Guide(id: "index", title: "Getting Started"),
        Guide(id: "workflows", title: "Studio Workflows"),
        Guide(id: "mastering", title: "Mastering and Delivery"),
        Guide(id: "compare", title: "Comparing Audio"),
        Guide(id: "eq", title: "EQ"),
        Guide(id: "noise-removal", title: "Noise Removal"),
        Guide(id: "ai-toolkit", title: "Cleanup Recommendations"),
        Guide(id: "tagging", title: "MP3 Tagging"),
        Guide(id: "preset-management", title: "Presets"),
        Guide(id: "library", title: "Library"),
        Guide(id: "troubleshooting", title: "Troubleshooting"),
    ]

    @State private var selection: String? = "index"

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(guides) { guide in Text(guide.title).tag(guide.id) }
            }
            .frame(minWidth: 180, idealWidth: 210, maxWidth: 250)
            if let guide = guides.first(where: { $0.id == selection }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(guide.title).font(.largeTitle.bold())
                        if let document = document(guide) {
                            ForEach(Array(document.enumerated()), id: \.offset) { _, block in
                                render(block)
                            }
                        } else {
                            Text("The selected guide is unavailable in this build.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(24)
                    .frame(maxWidth: 800, alignment: .leading)
                }
                .id(guide.id)
                .frame(minWidth: 480)
            } else {
                Text("Choose a guide.").frame(minWidth: 480)
            }
        }
        .frame(minHeight: 420)
    }

    private func document(_ guide: Guide) -> [String]? {
        guard let url = Bundle.main.resourceURL?
            .appendingPathComponent("Documentation").appendingPathComponent("\(guide.id).md"),
              let body = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return body.components(separatedBy: "\n\n").filter { block in
            let value = block.trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty && !value.hasPrefix("# ") && !value.hasPrefix("![") &&
                !value.hasPrefix("<") && !value.contains("Table of contents")
        }
    }

    private func render(_ block: String) -> some View {
        let isHeading = block.hasPrefix("##")
        let trimmed = isHeading ? String(block.drop(while: { $0 == "#" || $0 == " " })) : block
        let markdown = (try? AttributedString(markdown: trimmed, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        ))) ?? AttributedString(trimmed)
        return Text(markdown).font(isHeading ? .headline : .body)
    }
}
