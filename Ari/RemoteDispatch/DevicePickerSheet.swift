//
//  DevicePickerSheet.swift
//  Ari
//
//  Full sheet for selecting a device and configuring dispatch options
//

import SwiftUI

struct DevicePickerSheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var registry = AriHelpersRegistry.shared

    let prompt: String
    let onSend: (String?, QueuedPrompt.ExecutionType, Int) -> Void

    @State private var selectedDeviceID: String? = nil
    @State private var executionType: QueuedPrompt.ExecutionType = .single
    @State private var repeatCount: Int = 1

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                // Prompt preview
                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Prompt")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(prompt)
                            .lineLimit(3)
                            .font(.body)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Device selection
                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Send To")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        DevicePickerView(
                            selectedDeviceID: $selectedDeviceID,
                            showAnyDevice: true,
                            showThisDevice: false
                        )
                    }
                }

                // Execution type
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Execution")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        Picker("Type", selection: $executionType) {
                            Text("Single").tag(QueuedPrompt.ExecutionType.single)
                            Text("Repeat").tag(QueuedPrompt.ExecutionType.repeat)
                            Text("Retry").tag(QueuedPrompt.ExecutionType.retry)
                        }
                        .pickerStyle(.segmented)

                        if executionType == .repeat || executionType == .retry {
                            Stepper("Count: \(repeatCount)", value: $repeatCount, in: 1...100)
                        }
                    }
                }

                Spacer()
            }
            .padding()
            .navigationTitle("Send to Remote Ari")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        onSend(selectedDeviceID, executionType, repeatCount)
                        dismiss()
                    }
                    .disabled(registry.onlineDevices.isEmpty && selectedDeviceID != nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 400)
        #endif
    }
}
