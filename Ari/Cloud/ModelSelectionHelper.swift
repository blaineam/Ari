//
//  ModelSelectionHelper.swift
//  Ari
//
//  Auto-selection logic for AI models based on prompt context
//

import Foundation

struct ModelSelectionHelper {
    // Available models by provider (restricted to latest versions)
    static let openAIModels = [
        "gpt-5.5",
        "gpt-5.4",
        "gpt-5.4-pro",
        "gpt-5.2",
        "gpt-5.2-pro",
        "gpt-5.1",
        "gpt-5",
        "gpt-5-mini",
        "gpt-5-nano",
        "gpt-4.1",
        "gpt-image-1.5",
        "gpt-image-1",
        "gpt-4o",
        "gpt-4o-mini",
        "gpt-4-turbo"
    ]
    
    static let grokModels = [
        "grok-imagine-image",
        "grok-imagine-image-quality",
        "grok-imagine-video",
        "grok-4.3",
        "grok-4.20-0309-reasoning",
        "grok-4.20-0309-non-reasoning",
        "grok-4.20-multi-agent-0309",
        "grok-4"
    ]
    
    static let anthropicModels = [
        "claude-opus-4-7",
        "claude-opus-4-6",
        "claude-sonnet-4-6",
        "claude-sonnet-4-5-20250929",
        "claude-opus-4-5-20251101",
        "claude-opus-4-1-20250805",
        "claude-haiku-4-5-20251001"
    ]

    static let geminiModels = [
        "gemini-3.1-pro-preview",
        "gemini-3-flash-preview",
        "gemini-3.1-flash-lite",
        "gemini-3-pro-image-preview",
        "imagen-4",
        "gemini-2.5-pro",
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "veo-3.1-generate-preview"
    ]

    // Keywords for different task types
    private static let codingKeywords = [
        "code", "function", "implement", "debug", "fix", "bug", "error",
        "class", "method", "variable", "algorithm", "optimize", "refactor",
        "api", "database", "sql", "query", "frontend", "backend", "server",
        "compile", "build", "test", "unit test", "integration", "deployment",
        "git", "commit", "merge", "branch", "pull request", "review code",
        "python", "javascript", "swift", "java", "c++", "rust", "go", "ruby",
        "react", "vue", "angular", "node", "django", "rails", "spring",
        "html", "css", "json", "xml", "yaml", "dockerfile", "kubernetes"
    ]
    
    private static let researchKeywords = [
        "research", "study", "analyze", "investigate", "explore", "examine",
        "data", "statistics", "correlation", "hypothesis", "evidence", "findings",
        "paper", "article", "journal", "publication", "citation", "reference",
        "literature", "review", "survey", "methodology", "experiment", "results",
        "scientific", "academic", "scholarly", "peer-reviewed", "thesis", "dissertation"
    ]
    
    private static let creativeKeywords = [
        "write", "story", "poem", "creative", "narrative", "fiction", "plot",
        "character", "dialogue", "scene", "chapter", "novel", "screenplay",
        "brainstorm", "idea", "concept", "design", "art", "music", "lyrics",
        "marketing", "campaign", "slogan", "brand", "content", "copy", "blog"
    ]
    
    private static let analysisKeywords = [
        "analyze", "explain", "compare", "evaluate", "assess", "review",
        "summarize", "breakdown", "interpret", "understand", "clarify",
        "pros and cons", "advantages", "disadvantages", "benefits", "risks",
        "strategy", "plan", "decision", "recommendation", "conclusion"
    ]
    
    private static let mathKeywords = [
        "calculate", "solve", "equation", "formula", "math", "mathematical",
        "algebra", "calculus", "geometry", "statistics", "probability",
        "derivative", "integral", "matrix", "vector", "proof", "theorem",
        "graph", "plot", "function", "logarithm", "exponential", "trigonometry"
    ]
    
    private static let reasoningKeywords = [
        "reason", "think", "logic", "deduce", "infer", "conclude",
        "step by step", "systematic", "methodical", "proof", "validate",
        "verify", "check", "confirm", "puzzle", "problem-solving", "critical thinking"
    ]
    
    // Analyze prompt for task type
    private static func analyzePromptType(_ prompt: String) -> (isCoding: Bool, isResearch: Bool, isCreative: Bool, isAnalysis: Bool, isMath: Bool, isReasoning: Bool, isQuick: Bool) {
        let lowercased = prompt.lowercased()
        let wordCount = prompt.split(separator: " ").count
        
        // Check for code blocks
        let hasCodeBlock = prompt.contains("```")
        
        // Count keyword matches
        let codingScore = codingKeywords.filter { lowercased.contains($0) }.count + (hasCodeBlock ? 5 : 0)
        let researchScore = researchKeywords.filter { lowercased.contains($0) }.count
        let creativeScore = creativeKeywords.filter { lowercased.contains($0) }.count
        let analysisScore = analysisKeywords.filter { lowercased.contains($0) }.count
        let mathScore = mathKeywords.filter { lowercased.contains($0) }.count
        let reasoningScore = reasoningKeywords.filter { lowercased.contains($0) }.count
        
        return (
            isCoding: codingScore > 0 || hasCodeBlock,
            isResearch: researchScore > 0,
            isCreative: creativeScore > 0,
            isAnalysis: analysisScore > 0,
            isMath: mathScore > 0,
            isReasoning: reasoningScore > 0,
            isQuick: wordCount < 20 && codingScore == 0 && researchScore == 0 && mathScore == 0
        )
    }
    
    // Auto-select model based on prompt complexity and keywords
    static func selectOptimalModel(for prompt: String, provider: ModelProvider) -> String {
        let analysis = analyzePromptType(prompt)
        let wordCount = prompt.split(separator: " ").count
        let isComplex = wordCount > 50
        
        switch provider {
        case .openai:
            // GPT-5.5 for complex reasoning, agentic, and coding tasks
            if analysis.isReasoning || analysis.isMath {
                return isComplex ? "gpt-5.5" : "gpt-5-mini"
            }
            // GPT-5.5 excels at coding and tool-heavy workflows
            else if analysis.isCoding {
                return isComplex ? "gpt-5.5" : "gpt-5-mini"
            }
            // GPT-5.5 for research and analysis
            else if analysis.isResearch || analysis.isAnalysis {
                return "gpt-5.5"
            }
            // Quick responses
            else if analysis.isQuick {
                return "gpt-5-nano"
            }
            // Default to GPT-5.5 for general tasks
            else {
                return "gpt-5.5"
            }
            
        case .grok:
            // Grok 4.20 Reasoning for complex reasoning and math tasks
            if (analysis.isReasoning || analysis.isMath) && isComplex {
                return "grok-4.20-0309-reasoning"
            }
            // Grok 4.3 with reasoning for simpler reasoning
            else if analysis.isReasoning || analysis.isMath {
                return "grok-4.3"
            }
            // Grok 4.20 Multi-Agent for agentic coding tasks
            else if analysis.isCoding && isComplex {
                return "grok-4.20-multi-agent-0309"
            }
            // Grok 4.3 for simpler coding
            else if analysis.isCoding {
                return "grok-4.3"
            }
            // Grok 4.3 for quick, straightforward tasks
            else if analysis.isQuick {
                return "grok-4.3"
            }
            // Grok 4.20 for research and complex analysis
            else if analysis.isResearch && isComplex {
                return "grok-4.20-0309-reasoning"
            }
            // Grok 4.20 Non-Reasoning for general and creative tasks
            else if analysis.isCreative || analysis.isAnalysis {
                return "grok-4.20-0309-non-reasoning"
            }
            // Default to Grok 4.3
            else {
                return "grok-4.3"
            }
            
        case .anthropic:
            // Claude Opus 4.7 is the most capable for complex reasoning and agentic coding
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "claude-opus-4-7"
            }
            // Claude Sonnet 4.6 excels at coding with superior performance
            else if analysis.isCoding {
                return "claude-sonnet-4-6"
            }
            // Claude Sonnet 4.6 for analysis tasks
            else if analysis.isAnalysis {
                return "claude-sonnet-4-6"
            }
            // Claude Opus 4.6 for creative tasks requiring deep analysis
            else if analysis.isCreative || (analysis.isResearch && !isComplex) {
                return "claude-opus-4-6"
            }
            // Claude Haiku 4.5 for quick responses and simple tasks
            else if analysis.isQuick || wordCount < 30 {
                return "claude-haiku-4-5-20251001"
            }
            // Default to Claude Sonnet 4.6 for general tasks
            else {
                return "claude-sonnet-4-6"
            }

        case .gemini:
            // Gemini 3.1 Pro Preview is the most capable for complex reasoning and research
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "gemini-3.1-pro-preview"
            }
            // Gemini 3 Flash Preview for coding tasks (fast and capable)
            else if analysis.isCoding {
                return "gemini-3-flash-preview"
            }
            // Gemini 3.1 Flash Lite for quick tasks (fastest)
            else if analysis.isQuick || wordCount < 30 {
                return "gemini-3.1-flash-lite"
            }
            // Gemini 2.5 Flash for general tasks (stable, good balance)
            else {
                return "gemini-2.5-flash"
            }

        case .ollama, .local, .drawThings, .bedrock:
            return ""  // No auto-selection for local/self-hosted models
        }
    }
    
    // Get display name for model
    static func getDisplayName(for model: String, provider: ModelProvider) -> String {
        switch provider {
        case .openai:
            switch model {
            case "gpt-5.5": return "GPT-5.5"
            case "gpt-5.4": return "GPT-5.4"
            case "gpt-5.4-pro": return "GPT-5.4 Pro"
            case "gpt-5.2": return "GPT-5.2"
            case "gpt-5.2-pro": return "GPT-5.2 Pro"
            case "gpt-5.1": return "GPT-5.1"
            case "gpt-5": return "GPT-5"
            case "gpt-5-mini": return "GPT-5 Mini"
            case "gpt-5-nano": return "GPT-5 Nano"
            case "gpt-4.1": return "GPT-4.1"
            case "gpt-image-1.5": return "GPT Image 1.5"
            case "gpt-image-1": return "GPT Image 1"
            case "sora-2": return "Sora 2 (Fast)"
            case "sora-2-pro": return "Sora 2 Pro (HQ)"
            case "gpt-4o": return "GPT-4o"
            case "gpt-4o-mini": return "GPT-4o Mini"
            case "gpt-4-turbo": return "GPT-4 Turbo"
            default: return model
            }
            
        case .grok:
            switch model {
            case "grok-imagine-image": return "Grok Imagine Image"
            case "grok-imagine-image-quality": return "Grok Imagine Image (Quality)"
            case "grok-imagine-video": return "Grok Imagine Video"
            case "grok-4.3": return "Grok 4.3"
            case "grok-4.20-0309-reasoning": return "Grok 4.20 (Reasoning)"
            case "grok-4.20-0309-non-reasoning": return "Grok 4.20 (Non-Reasoning)"
            case "grok-4.20-multi-agent-0309": return "Grok 4.20 Multi-Agent"
            case "grok-4": return "Grok 4"
            default: return model
            }
            
        case .anthropic:
            switch model {
            case "claude-opus-4-7": return "Claude Opus 4.7"
            case "claude-opus-4-6": return "Claude Opus 4.6"
            case "claude-sonnet-4-6": return "Claude Sonnet 4.6"
            case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
            case "claude-opus-4-5-20251101": return "Claude Opus 4.5"
            case "claude-opus-4-1-20250805": return "Claude Opus 4.1"
            case "claude-haiku-4-5-20251001": return "Claude Haiku 4.5"
            default: return model
            }

        case .gemini:
            switch model {
            case "gemini-3.1-pro-preview": return "Gemini 3.1 Pro (Preview)"
            case "gemini-3-flash-preview": return "Gemini 3 Flash (Preview)"
            case "gemini-3.1-flash-lite": return "Gemini 3.1 Flash Lite"
            case "gemini-3-pro-image-preview": return "Gemini 3 Pro Image (Preview)"
            case "imagen-4": return "Imagen 4"
            case "gemini-2.5-pro": return "Gemini 2.5 Pro"
            case "gemini-2.5-flash": return "Gemini 2.5 Flash"
            case "gemini-2.5-flash-lite": return "Gemini 2.5 Flash Lite"
            case "veo-3.1-generate-preview": return "Veo 3.1 (Video)"
            default: return model
            }

        case .ollama, .local, .drawThings:
            return model

        case .bedrock:
            return BedrockModelInfo.displayName(for: model)
        }
    }
}
