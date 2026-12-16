//
//  DevicePickerView.swift
//  Ari
//
//  Reusable device selector for remote dispatch
//

import SwiftUI

struct DevicePickerView: View {
    @ObservedObject var registry = AriHelpersRegistry.shared
    @Binding var selectedDeviceID: String?
    var showAnyDevice: Bool = true
    var showThisDevice: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showAnyDevice {
                deviceRow(
                    name: "Any Available Device",
                    icon: "antenna.radiowaves.left.and.right",
                    isSelected: selectedDeviceID == nil,
                    isOnline: true
                ) {
                    selectedDeviceID = nil
                }
            }

            if showThisDevice {
                deviceRow(
                    name: "\(DeviceIdentification.deviceName) (This Device)",
                    icon: DeviceIdentification.platform.icon,
                    isSelected: selectedDeviceID == DeviceIdentification.deviceID,
                    isOnline: true
                ) {
                    selectedDeviceID = DeviceIdentification.deviceID
                }
            }

            if !registry.onlineDevices.isEmpty {
                Divider()

                ForEach(registry.onlineDevices) { device in
                    deviceRow(
                        name: device.name,
                        icon: device.platform.icon,
                        isSelected: selectedDeviceID == device.id,
                        isOnline: device.isOnline,
                        subtitle: device.capabilities.localModelName
                    ) {
                        selectedDeviceID = device.id
                    }
                }
            }

            if registry.onlineDevices.isEmpty && !showThisDevice {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.purple)
                    Text("No remote devices found")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func deviceRow(
        name: String,
        icon: String,
        isSelected: Bool,
        isOnline: Bool,
        subtitle: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(isOnline ? .accentColor : .gray)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .foregroundColor(isOnline ? .primary : .secondary)
                    if let subtitle = subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.accentColor)
                }

                Circle()
                    .fill(isOnline ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }
}
