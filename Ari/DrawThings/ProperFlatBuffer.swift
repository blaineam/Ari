//
//  ProperFlatBuffer.swift
//  Ari
//
//  Proper FlatBuffer implementation for Draw Things using official FlatBuffers library and generated code
//

import Foundation
import FlatBuffers

/// Proper FlatBuffer builder for Draw Things GenerationConfiguration using generated code
class ProperFlatBufferBuilder {
    
    /// Create a properly formatted GenerationConfiguration FlatBuffer using the object API
    static func createGenerationConfig(
        width: Int = 1024,
        height: Int = 1024,
        seed: Int? = nil,
        steps: Int = 20,
        guidanceScale: Float = 7.0,
        strength: Float = 1.0,
        model: String = "",
        clipSkip: Int = 2
    ) -> Data {
        
        // Use random seed if not provided
        let actualSeed = UInt32(seed ?? Int.random(in: 0...Int(UInt32.max)))
        
        // Calculate dimensions in 64-pixel units
        let startWidth = UInt16(width / 64)
        let startHeight = UInt16(height / 64)
        
        // Build directly using builder API for correct field ordering
        var builder = FlatBufferBuilder(initialSize: 256)
        
        // Create model string if provided
        let modelOffset = model.isEmpty ? Offset() : builder.create(string: model)
        
        // Start the table
        let start = GenerationConfiguration.startGenerationConfiguration(&builder)
        
        // Add fields in schema order (important for proper vtable)
        // id (field 0) - not set, defaults to 0
        GenerationConfiguration.add(startWidth: startWidth, &builder)  // field 1
        GenerationConfiguration.add(startHeight: startHeight, &builder)  // field 2
        GenerationConfiguration.add(seed: actualSeed, &builder)  // field 3
        GenerationConfiguration.add(steps: UInt32(steps), &builder)  // field 4
        GenerationConfiguration.add(guidanceScale: guidanceScale, &builder)  // field 5
        GenerationConfiguration.add(strength: 1.0, &builder)  // field 6
        
        if !model.isEmpty {
            GenerationConfiguration.add(model: modelOffset, &builder)  // field 7
        }
        
        GenerationConfiguration.add(sampler: .dpmpp2mkarras, &builder)  // field 8
        GenerationConfiguration.add(batchCount: 1, &builder)  // field 9
        GenerationConfiguration.add(batchSize: 1, &builder)  // field 10
        
        // Note: hires_fix fields (11-16) are skipped, not set
        // Field 17: seedMode
        GenerationConfiguration.add(seedMode: .scalealike, &builder)
        // Field 18: clipSkip  
        GenerationConfiguration.add(clipSkip: UInt32(clipSkip), &builder)
        
        // End the table
        let config = GenerationConfiguration.endGenerationConfiguration(&builder, start: start)
        
        // Finish the buffer
        builder.finish(offset: config)
        
        let data = Data(builder.sizedByteArray)
        
        print("ProperFlatBuffer: Created config buffer of \(data.count) bytes")
        print("  Size: \(width)x\(height) (\(startWidth)x\(startHeight) units)")
        print("  Steps: \(steps), Seed: \(actualSeed)")
        
        return data
    }
}
