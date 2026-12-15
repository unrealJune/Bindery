import BinderyKit
import SwiftUI

extension HighlightColor {
    /// The colour as a solid swatch. On the page it is laid thinly over the text (reader.css).
    var swatch: Color {
        switch self {
        case .yellow: Color(red: 1, green: 0.82, blue: 0.16)
        case .green: Color(red: 0.35, green: 0.78, blue: 0.43)
        case .blue: Color(red: 0.31, green: 0.65, blue: 1)
        case .pink: Color(red: 1, green: 0.41, blue: 0.63)
        case .purple: Color(red: 0.65, green: 0.45, blue: 0.98)
        }
    }
}

/// Every highlight in the book, in reading order. One whose passage the author has since
/// changed is listed all the same, and says so.
struct HighlightRows: View {
    let reader: ReaderModel
    let done: () -> Void

    var body: some View {
        ForEach(reader.highlights) { highlight in
            Button {
                done()
                if highlight.spineIndex == nil { reader.editing = highlight.id } else { reader.show(highlight) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Capsule().fill(highlight.record.swatch.swatch).frame(width: 4)
                    VStack(alignment: .leading, spacing: 4) {
                        if let place = highlight.spineIndex == nil ? "No longer in the book" : highlight.record.chapter {
                            Text(place).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(highlight.record.text).font(.subheadline).lineLimit(4)
                        if let note = highlight.record.note {
                            Text(note).font(.footnote).foregroundStyle(.tint).lineLimit(4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Edit Highlight", systemImage: "pencil") {
                    done()
                    reader.editing = highlight.id
                }
                Button("Delete Highlight", systemImage: "trash", role: .destructive) { reader.deleteHighlight(highlight.id) }
            }
        }
    }
}

/// One highlight's colour and note. What is typed is kept shortly after the typing stops,
/// and when this closes, so there is nothing to lose by leaving.
struct HighlightEditor: View {
    let reader: ReaderModel
    let record: HighlightRecord

    @State private var color: HighlightColor
    @State private var note: String
    @State private var asking = false
    @Environment(\.dismiss) private var dismiss

    init(reader: ReaderModel, record: HighlightRecord) {
        self.reader = reader
        self.record = record
        _color = State(initialValue: record.swatch)
        _note = State(initialValue: record.note ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 12) {
                        Capsule().fill(color.swatch).frame(width: 4)
                        Text(record.text).font(.subheadline).lineLimit(6)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    HStack {
                        ForEach(HighlightColor.allCases, id: \.self) { each in
                            Button {
                                color = each
                                reader.chooseColor(each)
                                save()
                            } label: {
                                Circle().fill(each.swatch).frame(width: 34, height: 34)
                                    .overlay { if each == color { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.black) } }
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(each.rawValue.capitalized)
                            .accessibilityAddTraits(each == color ? .isSelected : [])
                        }
                    }

                    TextField("Add a note", text: $note, axis: .vertical)
                        .lineLimit(3...12)
                        .textFieldStyle(.plain)
                        .padding(12)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                        .onChange(of: note) { _, typed in if typed.count > 8191 { note = String(typed.prefix(8191)) } }

                    Button("Delete Highlight", systemImage: "trash", role: .destructive) {
                        // A note took thought to write; a highlight alone is a moment to make again.
                        if note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { delete() } else { asking = true }
                    }
                    .confirmationDialog("Delete this highlight and its note?", isPresented: $asking, titleVisibility: .visible) {
                        Button("Delete", role: .destructive, action: delete)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Highlight")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: note) {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { save() }
        }
        .onDisappear(perform: save)
        #if os(macOS)
        .frame(width: 400, height: 380)
        #endif
    }

    /// A colour this version does not know is left alone unless another was chosen.
    private func save() {
        reader.changeHighlight(record.id, color: color == record.swatch ? record.color : color.rawValue, note: note)
    }

    private func delete() {
        reader.deleteHighlight(record.id)
        dismiss()
    }
}
