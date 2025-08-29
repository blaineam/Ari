//
//  MinimalFlatBuffer.swift
//  Ari
//
//  Minimal FlatBuffer implementation for Draw Things
//

import Foundation
import FlatBuffers

class MinimalFlatBufferBuilder {
    
    static func createGenerationConfig(
        width: Int = 1024,
        height: Int = 1024,
        seed: Int? = nil,
        steps: Int = 20,
        guidanceScale: Float = 7.0,
        model: String = "",
        clipSkip: Int = 2
    ) -> Data {
        
        let actualSeed = UInt32(seed ?? Int.random(in: 0...Int(UInt32.max)))
        let startWidth = UInt16(width / 64)
        let startHeight = UInt16(height / 64)
        
        // Create a new builder with sufficient size
        var builder = FlatBufferBuilder(initialSize: 256)
        
        // Create model string if not empty
        let modelOffset = model.isEmpty ? Offset() : builder.create(string: model)
        
        // Start building the GenerationConfiguration table
        let configStart = GenerationConfiguration.startGenerationConfiguration(&builder)
        
        // Add fields in the exact order they appear in the schema
        // Field order matters for proper vtable generation
        
        // Don't set id (field 0) - let it be 0
        GenerationConfiguration.add(startWidth: startWidth, &builder)  // field 1
        GenerationConfiguration.add(startHeight: startHeight, &builder)  // field 2  
        GenerationConfiguration.add(seed: actualSeed, &builder)  // field 3
        GenerationConfiguration.add(steps: UInt32(steps), &builder)  // field 4
        GenerationConfiguration.add(guidanceScale: guidanceScale, &builder)  // field 5
        GenerationConfiguration.add(strength: strength, &builder)  // field 6
        
        if !model.isEmpty {
            GenerationConfiguration.add(model: modelOffset, &builder)  // field 7
        }
        
        GenerationConfiguration.add(sampler: .dpmpp2mkarras, &builder)  // field 8
        GenerationConfiguration.add(batchCount: 1, &builder)  // field 9
        GenerationConfiguration.add(batchSize: 1, &builder)  // field 10
        
        // Skip fields 11-20
        GenerationConfiguration.add(seedMode: .scalealike, &builder)  // field 20
        GenerationConfiguration.add(clipSkip: UInt32(clipSkip), &builder)  // field 21
        
        let config = GenerationConfiguration.endGenerationConfiguration(&builder)
        
        // Finish the buffer
        builder.finish(offset: config)
        
        // Get the data
        let data = Data(builder.sizedByteArray)
        
        print("MinimalFlatBuffer: Created config buffer of \(data.count) bytes")
        print("  Size: \(width)x\(height) (\(startWidth)x\(startHeight) units)")
        print("  Steps: \(steps), Seed: \(actualSeed)")
        print("  Model: \(model.isEmpty ? "(default)" : model)")
        
        return data
    }
    
    private static let strength: Float = 1.0
}