import AppKit
import SwiftUI
import Foundation

// Launch-only controls for the isolated Mac QA app. Normal launches retain the
// complete Studio and its existing playback, sizing, and persistence behavior.
enum StudioLayoutExperiment {
    private static let arguments = ProcessInfo.processInfo.arguments
    private static let sectionArgument = "--studio-probe-sections="
    private static let sections: Set<String>? = arguments.first {
        $0.hasPrefix(sectionArgument)
    }.map { Set($0.dropFirst(sectionArgument.count).split(separator: ",").map(String.init)) }

    static let nativeControl = arguments.contains("--studio-probe-native-control")
    static let lazyStack = arguments.contains("--studio-probe-lazy")
    static let compactEQ = arguments.contains("--studio-probe-compact-eq")
    static let hideSidebar = arguments.contains("--studio-probe-no-sidebar")
    static let muteDisplay = arguments.contains("--studio-probe-no-telemetry")

    static func includes(_ section: String) -> Bool {
        sections?.contains(section) ?? true
    }
}

// Same app window and split-view host, with a small AppKit-only scroll
// document in place of the Studio. It doesn't open audio or use the model.
@MainActor
struct LayoutControlScroll: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let document = ControlDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        for index in 1...16 {
            stack.addArrangedSubview(ControlSection(title: "Native control group \(index)"))
        }
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -22)
        ])
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    private final class ControlDocument: NSView {
        override var isFlipped: Bool { true }
    }

    private final class ControlSection: NSStackView {
        private let controls = NSStackView()

        init(title: String) {
            super.init(frame: .zero)
            orientation = .vertical
            alignment = .leading
            spacing = 6
            let disclosure = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggle(_:)))
            disclosure.state = .off
            addArrangedSubview(disclosure)
            let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
            slider.widthAnchor.constraint(equalToConstant: 160).isActive = true
            controls.orientation = .horizontal
            controls.addArrangedSubview(slider)
            controls.addArrangedSubview(NSButton(title: "Apply", target: nil, action: nil))
            addArrangedSubview(controls)
            controls.isHidden = true
        }

        required init?(coder: NSCoder) { return nil }

        @objc private func toggle(_ sender: NSButton) { controls.isHidden = sender.state == .off }
    }
}
