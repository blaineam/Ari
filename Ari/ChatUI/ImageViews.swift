//
//  ImageViews.swift
//  Ari
//
//  Extracted from ChatView.swift
//

import SwiftUI
#if os(iOS)
import UIKit
import QuickLook
import PhotosUI
import SwiftUI

// Modern photo picker using PHPicker
struct PhotoPicker: UIViewControllerRepresentable {
    @Binding var selectedImage: UIImage?
    @Binding var sourceType: ImageSourceType?
    @Environment(\.dismiss) var dismiss
    
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoPicker
        
        init(_ parent: PhotoPicker) {
            self.parent = parent
        }
        
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            parent.sourceType = nil
            guard let result = results.first else { return }
            
            // Load the image
            if result.itemProvider.canLoadObject(ofClass: UIImage.self) {
                result.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] image, error in
                    if let image = image as? UIImage {
                        DispatchQueue.main.async {
                            // Convert to JPEG for consistent handling
                            if let jpegData = image.jpegData(compressionQuality: 0.9),
                               let jpegImage = UIImage(data: jpegData) {
                                self?.parent.selectedImage = jpegImage
                            } else {
                                self?.parent.selectedImage = image
                            }
                        }
                    }
                }
            }
        }
    }
}

// Camera capture view using a wrapper to fix presentation issues
struct CameraView: View {
    @Binding var selectedImage: UIImage?
    @Binding var sourceType: ImageSourceType?
    @State private var isPresented = true
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        CameraPickerWrapper(selectedImage: $selectedImage, isPresented: $isPresented)
            .ignoresSafeArea()
            .onChange(of: isPresented) { _, newValue in
                if !newValue {
                    sourceType = nil
                    dismiss()
                }
            }
    }
}

struct CameraPickerWrapper: UIViewControllerRepresentable {
    @Binding var selectedImage: UIImage?
    @Binding var isPresented: Bool
    
    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        
        // Present camera picker after a brief delay to ensure proper layout
        DispatchQueue.main.async {
            if self.isPresented {
                let picker = UIImagePickerController()
                picker.sourceType = .camera
                picker.delegate = context.coordinator
                picker.allowsEditing = false
                picker.modalPresentationStyle = .fullScreen
                controller.present(picker, animated: false)
            }
        }
        
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPickerWrapper
        
        init(_ parent: CameraPickerWrapper) {
            self.parent = parent
        }
        
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            if let image = info[.originalImage] as? UIImage {
                // Convert to JPEG for consistent handling
                if let jpegData = image.jpegData(compressionQuality: 0.9),
                   let jpegImage = UIImage(data: jpegData) {
                    parent.selectedImage = jpegImage
                } else {
                    parent.selectedImage = image
                }
            }
            
            picker.dismiss(animated: false) {
                self.parent.isPresented = false
            }
        }
        
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: false) {
                self.parent.isPresented = false
            }
        }
    }
}

// Unified image picker that handles both camera and photo library
enum ImageSourceType {
    case camera
    case photoLibrary
}

struct ImagePicker: View {
    @Binding var selectedImage: UIImage?
    @Binding var sourceType: ImageSourceType?
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        Group {
            switch sourceType {
            case .camera:
                CameraView(selectedImage: $selectedImage, sourceType: $sourceType)
            case .photoLibrary:
                PhotoPicker(selectedImage: $selectedImage, sourceType: $sourceType)
            default:
                Text("Media Source Not Specified")
            }
        }
    }
}

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    @Binding var isPresented: Bool
    
    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        let nav = UINavigationController(rootViewController: controller)
        return nav
    }
    
    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let parent: QuickLookView
        
        init(_ parent: QuickLookView) {
            self.parent = parent
        }
        
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }
        
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            parent.url as QLPreviewItem
        }
        
        func previewControllerWillDismiss(_ controller: QLPreviewController) {
            parent.isPresented = false
        }
    }
}
#endif
