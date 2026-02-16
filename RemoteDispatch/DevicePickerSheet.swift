//
//  DevicePickerSheet.swift
//  Ari
//
//  Sheet for selecting device and sending prompt to queue
//

import SwiftUI

struct DevicePickerSheet: View {
    let prompt: String
    @Binding var selectedDeviceID: String?
    let onSend: (String?, String) -> Void
    let onCancel: () -> Void

    // Use iCloudKVSManager for fast device sync
    @State private var selectedType: QueuedPromptType = .single

    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                // Prompt preview
                VStack(alignment: .leading, spacing: 8) {
                    Text("Prompt")
                        .font(.headline)

                    ScrollView {
                        Text(prompt)
                            .font(.body)
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.gray.opacity(0.1))
                            .cornerRadius(8)
                    }
                    .frame(height: 100)
                }
                .padding(.horizontal)

                // Execution type picker
                VStack(alignment: .leading, spacing: 8) {
                    Text("Execution Type")
                        .font(.headline)

                    Picker("Type", selection: $selectedType) {
                        Text("Single").tag(QueuedPromptType.single)
                        Text("Retry").tag(QueuedPromptType.retry)
                        Text("Repeat").tag(QueuedPromptType.repeated)
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal)

                // Device picker
                DevicePickerView(
                    selectedDeviceID: $selectedDeviceID,
                    showThisDevice: true,
                    showAnyDevice: false
                )
                .padding(.horizontal)

                Spacer()

                // Action buttons
                HStack(spacing: 12) {
                    Button("Cancel") {
                        onCancel()
                    }
                    .buttonStyle(.bordered)

                    Button("Send") {
                        onSend(selectedDeviceID, prompt)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedDeviceID == nil)
                }
                .padding()
            }
            .navigationTitle("Send to Remote Ari")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }
}
