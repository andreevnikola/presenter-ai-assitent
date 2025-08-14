import SwiftUI
import UniformTypeIdentifiers

struct DeckLoaderView: UIViewControllerRepresentable {
    typealias UIViewControllerType = UIDocumentPickerViewController
    let onLoad: (Deck) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.json], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onLoad: onLoad) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onLoad: (Deck) -> Void
        init(onLoad: @escaping (Deck) -> Void) { self.onLoad = onLoad }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            do {
                let data = try Data(contentsOf: url)
                let deck = try JSONDecoder().decode(Deck.self, from: data)
                onLoad(deck)
            } catch {
                print("Failed to load deck: \(error)")
            }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
    }
}
