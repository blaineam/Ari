//
//  DocumentPicker.swift
//  Ari
//
//  Document picker for attaching text files to prompts
//

import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers

struct DocumentPicker: UIViewControllerRepresentable {
    @Binding var documentURLs: [URL]
    @Binding var documentContents: [(name: String, content: String)]
    @Environment(\.presentationMode) var presentationMode
    
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Include source code and text file types
        let types: [UTType] = [
            .text, .plainText, .pdf, .json, .xml, .yaml,
            .sourceCode, .swiftSource, .cSource, .cPlusPlusSource, .objectiveCSource,
            .javaScript,
            .html, .css, .shellScript, .appleScript,
            .makefile, .propertyList,
            .data // Fallback for other text files
        ]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true // Enable multiple selection
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    /// What a picked file says, as text.
    ///
    /// UTF-8 first, UTF-16 only when the file announces it with a byte-order
    /// mark, then Latin-1 (which accepts any byte string). UTF-16 used to be
    /// tried blind before Latin-1, but every even-length byte string is "valid"
    /// UTF-16, so a Latin-1 "café au lait" came back as unrelated glyphs and an
    /// odd-length one lost its last byte.
    static func readText(from url: URL) -> String {
        let failure = "Error: Could not read file content"
        guard let data = try? Data(contentsOf: url) else { return failure }
        if let text = String(data: data, encoding: .utf8) { return text }
        let hasByteOrderMark = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if hasByteOrderMark, let text = String(data: data, encoding: .utf16) { return text }
        return String(data: data, encoding: .isoLatin1) ?? failure
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: DocumentPicker
        
        init(_ parent: DocumentPicker) {
            self.parent = parent
        }
        
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.documentURLs = urls
            parent.documentContents = []
            
            // Read content from each file
            for url in urls {
                parent.documentContents.append((name: url.lastPathComponent, content: DocumentPicker.readText(from: url)))
            }
            
            parent.presentationMode.wrappedValue.dismiss()
        }
        
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
#endif
