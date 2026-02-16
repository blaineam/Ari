//
//  DevicePickerView.swift
//  Ari
//
//  Reusable device picker for selecting where to execute prompts
//

import SwiftUI

struct DevicePickerView: View {
    @Binding var selectedDeviceID: String?

    var showThisDevice: Bool = true
    var showAnyDevice: Bool = true

    var body: some View {
        let currentDeviceID = DeviceIdentification.currentDeviceID
        let kvsManager = iCloudKVSManager.shared
        let otherDevices = kvsManager.devices.filter { $0.id != currentDeviceID }

        return VStack(alignment: .leading, spacing: 12) {
            Text("Run on Device")
                .font(.headline)

            if showAnyDevice {
                DeviceRow(
                    name: "Any Available Device",
                    platform: "auto",
                    isOnline: true,
                    isSelected: selectedDeviceID == nil
                )
                .onTapGesture {
                    selectedDeviceID = nil
                }
            }

            if showThisDevice {
                DeviceRow(
                    name: "This Device",
                    platform: DeviceIdentification.currentPlatform,
                    isOnline: true,
                    isSelected: selectedDeviceID == currentDeviceID
                )
                .onTapGesture {
                    selectedDeviceID = currentDeviceID
                }
            }

            ForEach(otherDevices) { device in
                DeviceRow(
                    name: device.name,
                    platform: device.platform,
                    isOnline: device.isOnline,
                    isSelected: selectedDeviceID == device.id
                )
                .onTapGesture {
                    if device.isOnline {
                        selectedDeviceID = device.id
                    }
                }
                .opacity(device.isOnline ? 1.0 : 0.5)
            }

            if otherDevices.isEmpty {
                Text("No other devices available")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            }
        }
    }
}

struct DeviceRow: View {
    let name: String
    let platform: String
    let isOnline: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            // Platform icon
            Image(systemName: platformIcon)
                .font(.title3)
                .foregroundColor(platformColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)

                if !isOnline {
                    Text("Offline")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            // Selection indicator
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.accentColor)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(8)
    }

    private var platformIcon: String {
        switch platform.lowercased() {
        case "ios":
            return "iphone"
        case "macos":
            return "laptopcomputer"
        case "auto":
            return "arrow.triangle.branch"
        default:
            return "desktopcomputer"
        }
    }

    private var platformColor: Color {
        switch platform.lowercased() {
        case "ios":
            return .blue
        case "macos":
            return .purple
        case "auto":
            return .green
        default:
            return .gray
        }
    }
}

// MARK: - Simple Picker Variant (for context menus)

struct DevicePickerMenu: View {
    var onSelect: (String?) -> Void

    var body: some View {
        let kvsManager = iCloudKVSManager.shared
        let otherDevices = kvsManager.devices.filter { $0.id != DeviceIdentification.currentDeviceID }

        return Menu {
            Button {
                onSelect(nil)
            } label: {
                Label("Any Available Device", systemImage: "arrow.triangle.branch")
            }

            Button {
                onSelect(DeviceIdentification.currentDeviceID)
            } label: {
                Label("This Device", systemImage: platformIcon(DeviceIdentification.currentPlatform))
            }

            ForEach(otherDevices) { device in
                Button {
                    onSelect(device.id)
                } label: {
                    Label(device.name, systemImage: platformIcon(device.platform))
                }
                .disabled(!device.isOnline)
            }
        } label: {
            Label("Send to Remote Ari", systemImage: "antenna.radiowaves.left.and.right")
        }
    }

    private func platformIcon(_ platform: String) -> String {
        switch platform.lowercased() {
        case "ios":
            return "iphone"
        case "macos":
            return "laptopcomputer"
        default:
            return "desktopcomputer"
        }
    }
}
