import SwiftUI
import UIKit
import AVFoundation

/// Systémový fotoaparát pre chat — odfotí a vráti JPEG uložený v dočasnom súbore,
/// aby sa dal poslať rovnakou cestou ako fotka z galérie (vm.sendFile).
struct CameraPicker: UIViewControllerRepresentable {
    /// Volá sa s URL hotovej fotky; pri zrušení sa nezavolá.
    let onCapture: (URL) -> Void

    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: { dismiss() })
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onCapture: (URL) -> Void
        private let dismiss: () -> Void

        init(onCapture: @escaping (URL) -> Void, dismiss: @escaping () -> Void) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            defer { dismiss() }

            guard let image = info[.originalImage] as? UIImage,
                  let jpeg = image.jpegData(compressionQuality: 0.85) else { return }

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("IMG_\(Int(Date().timeIntervalSince1970)).jpg")
            do {
                try jpeg.write(to: url)
                onCapture(url)
            } catch {
                print("❌ [CameraPicker] Uloženie fotky zlyhalo:", error)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

extension CameraPicker {
    /// Fotoaparát nie je dostupný napr. v simulátore.
    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }
}
