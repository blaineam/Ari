//
//  ContentView.swift
//  Ari
//
//  Created by Blaine Miller on 3/25/24.
//

import SwiftUI

struct ContentView: View {
    @AppStorage("UseSelectedModel") private var useSelectedModel: Bool = false
    @AppStorage("SelectedLocalModel") private var selectedLocalModel: String = "gemma-3-4b-it-Q4_K_S"
    @State private var bot: Bot? = nil
    @State private var previousLocalModel: String = ""
    @State private var isReloadingModel: Bool = false
    
    private func getModelPath(for modelName: String) -> String {
        // First check if it's the bundled default model
        if modelName == "gemma-3-4b-it-Q4_K_S.gguf" {
            return Bundle.main.path(forResource: "gemma-3-4b-it-Q4_K_S", ofType: "gguf") ?? ""
        }
        
        // Otherwise check in documents directory
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let modelPath = documentsPath.appendingPathComponent(modelName).path
        
        // Verify the file exists
        if FileManager.default.fileExists(atPath: modelPath) {
            return modelPath
        }
        
        // If model not found, return path to default bundled model
        return Bundle.main.path(forResource: "gemma-3-4b-it-Q4_K_S", ofType: "gguf") ?? ""
    }
    
    var body: some View {
        Group {
            if let bot = bot {
                ChatView(bot)
            } else {
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text(isReloadingModel ? "Reloading model..." : "Loading...")
                        .font(.headline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.9))
            }
        }
        .onAppear {
            if bot == nil {
                let modelPath = getModelPath(for: selectedLocalModel)
                bot = Bot(modelPath, false, nil, false)
                previousLocalModel = selectedLocalModel
            }
        }
        .onChange(of: useSelectedModel) { oldValue, newValue in
            // Preserve history
            let history = bot?.history ?? []
            
            if newValue {
                // Switching TO cloud model - need to cleanup local model
                bot?.stop()
                bot?.cleanup()  // Explicitly cleanup local model resources
                
                // Clear existing bot and force deallocation
                isReloadingModel = true
                
                // Force immediate cleanup of local model
                autoreleasepool {
                    bot = nil
                }
                
                // Create new bot without local model
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    bot = Bot(nil, false, nil, false, history: history)
                    isReloadingModel = false
                }
            } else {
                // Switching FROM cloud to local model
                // Stop any ongoing predictions
                bot?.stop()
                
                // Clear existing bot and force deallocation
                isReloadingModel = true
                bot = nil
                
                // Give more time for proper cleanup and memory deallocation
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    // Force a memory cleanup cycle
                    autoreleasepool {
                        let modelPath = getModelPath(for: selectedLocalModel)
                        bot = Bot(modelPath, false, nil, false, history: history)
                        isReloadingModel = false
                    }
                }
            }
        }
        .onChange(of: selectedLocalModel) { oldValue, newValue in
            // Only recreate bot if we're using local models and the model actually changed
            if !useSelectedModel && newValue != oldValue {
                // Preserve history
                let history = bot?.history ?? []
                
                // Stop any ongoing predictions and cleanup
                bot?.stop()
                bot?.cleanup()  // Explicitly cleanup resources
                
                // Clear existing bot and force deallocation
                isReloadingModel = true
                
                // Force immediate cleanup
                autoreleasepool {
                    bot = nil
                }
                
                // Update previousLocalModel immediately
                previousLocalModel = newValue
                
                // Force memory cleanup before loading new model
                #if os(iOS)
                // On iOS, be more aggressive with memory cleanup
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    autoreleasepool {
                        // Force memory warning to trigger cleanup
                        URLCache.shared.removeAllCachedResponses()
                        
                        // Load new model
                        let modelPath = getModelPath(for: newValue)
                        bot = Bot(modelPath, false, nil, false, history: history)
                        isReloadingModel = false
                    }
                }
                #else
                // On macOS, shorter delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    autoreleasepool {
                        let modelPath = getModelPath(for: newValue)
                        bot = Bot(modelPath, false, nil, false, history: history)
                        isReloadingModel = false
                    }
                }
                #endif
            }
        }
    }
}

#Preview {
    ContentView()
}
