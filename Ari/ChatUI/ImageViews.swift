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
import UniformTypeIdentifiers
import SwiftUI

// Modern photo picker using PHPicker
struct PhotoPicker: UIViewControllerRepresentable {
    @Binding var selectedImages: [UIImage]
    @Binding var sourceType: ImageSourceType?
    @Environment(\.dismiss) var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 30  // Support up to 30 images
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
    private func createCGImageFromData(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024 * 2  // Higher res for LLM
        ]
        
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return cgImage
    }
        let parent: PhotoPicker
        
        init(_ parent: PhotoPicker) {
            self.parent = parent
        }
func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    print("DEBUG: PhotoPicker didFinishPicking called with \(results.count) results")
    picker.dismiss(animated: true)

    let dispatchGroup = DispatchGroup()
    var newImages: [UIImage] = []
    let queue = DispatchQueue(label: "imageProcessing", qos: .userInitiated)

    for (index, result) in results.enumerated() {
        dispatchGroup.enter()
        print("DEBUG: Processing result \(index)")

        // Load image data using loadDataRepresentation for broad compatibility including RAW
        result.itemProvider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
            guard let data = data else {
                print("DEBUG: Failed to load image data for result \(index): \(error?.localizedDescription ?? "Unknown error")")
                dispatchGroup.leave()
                return
            }

            print("DEBUG: Loaded \(data.count) bytes of image data for result \(index)")

            queue.async {
                var processedImage: UIImage? = nil

                // Try to create UIImage directly from data
                if let tempImage = UIImage(data: data) {
                    print("DEBUG: Created UIImage directly from data for result \(index)")
                    // Process to JPEG for consistent handling
                    if let jpegData = tempImage.jpegData(compressionQuality: 0.9),
                       let jpegImage = UIImage(data: jpegData) {
                        processedImage = jpegImage
                        print("DEBUG: Compressed to JPEG for result \(index)")
                    } else {
                        processedImage = tempImage
                        print("DEBUG: Using original image for result \(index)")
                    }
                } else {
                    print("DEBUG: Direct UIImage creation failed, trying CGImage fallback for result \(index)")
                    // Fallback for RAW or other formats: use CGImageSource
                    if let cgImage = self.createCGImageFromData(data) {
                        processedImage = UIImage(cgImage: cgImage)
                        print("DEBUG: Created UIImage from CGImage for result \(index)")

                        // If successful, compress to JPEG
                        if let jpegData = processedImage?.jpegData(compressionQuality: 0.9),
                           let jpegImage = UIImage(data: jpegData) {
                            processedImage = jpegImage
                            print("DEBUG: Compressed CGImage to JPEG for result \(index)")
                        }
                    } else {
                        print("DEBUG: CGImage creation failed for result \(index)")
                    }
                }


                DispatchQueue.main.async {
                    if let processedImage = processedImage {
                        newImages.append(processedImage)
                        print("DEBUG: Added processed image to newImages array (now \(newImages.count) images)")
                    } else {
                        print("DEBUG: Failed to create UIImage from image data for result \(index)")
                    }
                    dispatchGroup.leave()
                }
            }
        }
    }

    dispatchGroup.notify(queue: .main) {
        print("DEBUG: All image processing complete. newImages count: \(newImages.count)")
        print("DEBUG: Current selectedImages count before update: \(self.parent.selectedImages.count)")

        // Add new images to existing selection, but limit to 30 total
        let combinedImages = self.parent.selectedImages + newImages
        self.parent.selectedImages = Array(combinedImages.prefix(30))

        print("DEBUG: Updated selectedImages count: \(self.parent.selectedImages.count)")

        // Dismiss the sheet after a brief delay to ensure UI updates
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            print("DEBUG: Dismissing sheet")
            self.parent.dismiss()
        }
    }
}
    }
}

// Camera capture view using a wrapper to fix presentation issues
struct CameraView: View {
    @Binding var selectedImages: [UIImage]
    @Binding var sourceType: ImageSourceType?
    @State private var isPresented = true
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        CameraPickerWrapper(selectedImages: $selectedImages, isPresented: $isPresented)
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
    @Binding var selectedImages: [UIImage]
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
                let processedImage: UIImage
                if let jpegData = image.jpegData(compressionQuality: 0.9),
                   let jpegImage = UIImage(data: jpegData) {
                    processedImage = jpegImage
                } else {
                    processedImage = image
                }

                // Add to array if we haven't reached the limit
                if parent.selectedImages.count < 30 {
                    parent.selectedImages.append(processedImage)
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
    @Binding var selectedImages: [UIImage]
    @Binding var sourceType: ImageSourceType?
    @Environment(\.dismiss) var dismiss

    var body: some View {
        Group {
            switch sourceType {
            case .camera:
                CameraView(selectedImages: $selectedImages, sourceType: $sourceType)
            case .photoLibrary:
                PhotoPicker(selectedImages: $selectedImages, sourceType: $sourceType)
            default:
                // Auto-dismiss when sourceType becomes nil (after successful selection)
                Color.clear
                    .onAppear {
                        dismiss()
                    }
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
