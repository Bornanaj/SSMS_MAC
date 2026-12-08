import SwiftUI
import AppKit

/// The Edit > Go To dialog. Small on purpose: it exists to get out of the way.
struct GoToLineSheet: View {
    @Environment(\.dismiss) private var dismiss
    let lineCount: Int
    let currentLine: Int
    var onGo: (Int) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    private var target: Int? { Self.line(from: text, lineCount: lineCount) }

    /// The line `text` names, or nil when it names none in 1...lineCount. Digits typed
    /// with a Persian or Arabic input source (۱۲, ١٢) count too: Int("۱۲") is nil, which
    /// kept Go disabled for anyone typing on those keyboards.
    static func line(from text: String, lineCount: Int) -> Int? {
        let ascii = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0x06F0...0x06F9: return Unicode.Scalar(UInt8(scalar.value - 0x06F0) + 0x30)
            case 0x0660...0x0669: return Unicode.Scalar(UInt8(scalar.value - 0x0660) + 0x30)
            default: return scalar
            }
        }))
        guard let value = Int(ascii.trimmingCharacters(in: .whitespaces)),
              value >= 1, value <= lineCount else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go To Line").font(.headline)
            Text("Line number (1 – \(lineCount))")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { go() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go") { go() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil)
            }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear {
            text = "\(currentLine)"
            focused = true
        }
    }

    private func go() {
        guard let target else { return }
        onGo(target)
        dismiss()
    }
}
