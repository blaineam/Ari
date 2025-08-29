import Foundation
import CoreGraphics
import UniformTypeIdentifiers

/// Decoder for Draw Things image format
public class DrawThingsImageDecoder {
    
    /// Decode Draw Things image data to CGImage
    /// The format is: 68-byte header + compressed or encoded image data
    public static func decode(_ data: Data) -> CGImage? {
        guard data.count > 68 else {
            print("Data too small: \(data.count) bytes")
            return nil
        }
        
        // Parse header (17 uint32 values)
        let header = data.prefix(68)
        let headerInts = header.withUnsafeBytes { buffer in
            Array(buffer.bindMemory(to: UInt32.self))
        }
        
        guard headerInts.count >= 9 else {
            print("Invalid header")
            return nil
        }
        
        let width = Int(headerInts[6])
        let height = Int(headerInts[7])
        let channels = Int(headerInts[8])
        
        print("Draw Things Image: \(width)x\(height), \(channels) channels")
        print("Data size: \(data.count) bytes")
        
        // The data after header might be:
        // 1. Compressed float16 data
        // 2. Already decoded image format (JPEG/PNG)
        // 3. Custom encoded format
        
        let imageData = data.dropFirst(68)
        
        // Check if the data after header is a standard image format
        if let image = checkForStandardImageFormat(imageData) {
            return image
        }
        
        // Try to decode as raw pixel data (if size matches)
        let expectedFloat16Size = width * height * channels * 2
        let expectedUInt8Size = width * height * channels
        
        if imageData.count == expectedFloat16Size {
            // Float16 pixel data
            return decodeFloat16Pixels(imageData, width: width, height: height, channels: channels)
        } else if imageData.count == expectedUInt8Size {
            // Already uint8 pixel data
            return decodeUInt8Pixels(imageData, width: width, height: height, channels: channels)
        } else {
            print("Unknown data format. Size: \(imageData.count), Expected float16: \(expectedFloat16Size), uint8: \(expectedUInt8Size)")
            
            // The data might be compressed - we'd need to know the exact compression method
            // For now, return nil
            return nil
        }
    }
    
    private static func checkForStandardImageFormat(_ data: Data) -> CGImage? {
        // Check for PNG signature
        if data.count > 8 {
            let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            if data.prefix(8).elementsEqual(pngSignature) {
                print("Found PNG image in data")
                return CGImage.create(from: data)
            }
        }
        
        // Check for JPEG signature
        if data.count > 2 {
            if data[0] == 0xFF && data[1] == 0xD8 {
                print("Found JPEG image in data")
                return CGImage.create(from: data)
            }
        }
        
        return nil
    }
    
    private static func decodeFloat16Pixels(_ data: Data, width: Int, height: Int, channels: Int) -> CGImage? {
        print("Decoding float16 pixels...")
        
        // Convert float16 to uint8
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height * channels)
        
        // Process each float16 value
        for i in stride(from: 0, to: data.count, by: 2) {
            guard i + 1 < data.count else { break }
            
            // Read float16 as UInt16
            let uint16 = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
            
            // Convert float16 to float32
            let float32 = float16ToFloat32(uint16)
            
            // Convert from [-1, 1] to [0, 255]
            let uint8 = UInt8(min(255, max(0, Int((float32 + 1.0) * 127.5))))
            pixels.append(uint8)
        }
        
        return createCGImage(from: pixels, width: width, height: height, channels: channels)
    }
    
    private static func decodeUInt8Pixels(_ data: Data, width: Int, height: Int, channels: Int) -> CGImage? {
        print("Decoding uint8 pixels...")
        let pixels = Array(data)
        return createCGImage(from: pixels, width: width, height: height, channels: channels)
    }
    
    private static func float16ToFloat32(_ value: UInt16) -> Float {
        let sign = (value >> 15) & 0x1
        let exponent = (value >> 10) & 0x1F
        let fraction = value & 0x3FF
        
        var result: Float
        
        if exponent == 0 {
            if fraction == 0 {
                result = 0
            } else {
                // Subnormal
                result = Float(fraction) / 1024.0 * pow(2.0, -14.0)
            }
        } else if exponent == 31 {
            if fraction == 0 {
                result = Float.infinity
            } else {
                result = Float.nan
            }
        } else {
            // Normal
            result = (1.0 + Float(fraction) / 1024.0) * pow(2.0, Float(exponent) - 15.0)
        }
        
        return sign == 1 ? -result : result
    }
    
    private static func createCGImage(from pixels: [UInt8], width: Int, height: Int, channels: Int) -> CGImage? {
        let colorSpace: CGColorSpace
        let bitmapInfo: CGBitmapInfo
        
        switch channels {
        case 1:
            colorSpace = CGColorSpaceCreateDeviceGray()
            bitmapInfo = CGBitmapInfo(rawValue: 0)
        case 3:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: 0)
        case 4:
            colorSpace = CGColorSpaceCreateDeviceRGB()
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        default:
            print("Unsupported number of channels: \(channels)")
            return nil
        }
        
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * channels,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            print("Failed to create CGContext")
            return nil
        }
        
        guard let data = context.data else {
            print("Failed to get context data")
            return nil
        }
        
        // Copy pixels to context
        let contextPixels = data.bindMemory(to: UInt8.self, capacity: pixels.count)
        for (index, pixel) in pixels.enumerated() {
            contextPixels[index] = pixel
        }
        
        return context.makeImage()
    }
}

extension CGImage {
    static func create(from data: Data) -> CGImage? {
        guard let dataProvider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        
        // Try as PNG
        if let image = CGImage(
            pngDataProviderSource: dataProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) {
            return image
        }
        
        // Try as JPEG
        if let image = CGImage(
            jpegDataProviderSource: dataProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) {
            return image
        }
        
        return nil
    }
}