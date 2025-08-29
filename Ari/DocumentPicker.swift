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
                let fileName = url.lastPathComponent
                
                // Try to read the content
                do {
                    let content = try String(contentsOf: url, encoding: .utf8)
                    parent.documentContents.append((name: fileName, content: content))
                } catch {
                    // Try with different encodings
                    if let content = try? String(contentsOf: url, encoding: .utf16) {
                        parent.documentContents.append((name: fileName, content: content))
                    } else if let content = try? String(contentsOf: url, encoding: .ascii) {
                        parent.documentContents.append((name: fileName, content: content))
                    } else if let content = try? String(contentsOf: url, encoding: .isoLatin1) {
                        parent.documentContents.append((name: fileName, content: content))
                    } else {
                        // If all else fails, try to read as data and convert
                        if let data = try? Data(contentsOf: url),
                           let content = String(data: data, encoding: .utf8) {
                            parent.documentContents.append((name: fileName, content: content))
                        } else {
                            parent.documentContents.append((name: fileName, content: "Error: Could not read file content"))
                        }
                    }
                }
            }
            
            parent.presentationMode.wrappedValue.dismiss()
        }
        
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
#endif
