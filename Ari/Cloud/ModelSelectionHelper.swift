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
        "dall-e-3",
        "sora-2",
        "sora-2-pro",
        "gpt-4o",
        "gpt-4o-mini",
        "gpt-4-turbo"
    ]
    
    static let grokModels = [
        "grok-imagine-image",
        "grok-imagine-video",
        "grok-4.20-0309-reasoning",
        "grok-4.20-0309-non-reasoning",
        "grok-4.20-multi-agent-0309",
        "grok-4-1-fast-reasoning",
        "grok-4-1-fast-non-reasoning",
        "grok-4",
        "grok-4-fast",
        "grok-code-fast",
        "grok-3",
        "grok-3-mini"
    ]
    
    static let anthropicModels = [
        "claude-opus-4-6",
        "claude-opus-4-1-20250805",
        "claude-opus-4-20250514",
        "claude-sonnet-4-5-20250929",
        "claude-sonnet-4-20250514",
        "claude-3-5-sonnet-20241022",
        "claude-3-5-haiku-20241022",
        "claude-3-opus-20240229"
    ]

    static let geminiModels = [
        "gemini-3.1-pro-preview",
        "gemini-3-flash-preview",
        "gemini-3-pro-image-preview",
        "gemini-2.5-pro",
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.5-flash-image",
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
            // GPT-5.2 is best for complex reasoning and agentic tasks
            if analysis.isReasoning || analysis.isMath {
                return isComplex ? "gpt-5.2" : "gpt-5-mini"
            }
            // GPT-5.2 excels at coding and technical tasks
            else if analysis.isCoding {
                return isComplex ? "gpt-5.2" : "gpt-4o-mini"
            }
            // GPT-5.2 is good for research and analysis
            else if analysis.isResearch || analysis.isAnalysis {
                return "gpt-5.2"
            }
            // Quick responses
            else if analysis.isQuick {
                return "gpt-5-nano"
            }
            // Default to GPT-5.2 for general tasks
            else {
                return "gpt-5.2"
            }
            
        case .grok:
            // Grok 4.20 Reasoning for complex reasoning and math tasks
            if (analysis.isReasoning || analysis.isMath) && isComplex {
                return "grok-4.20-0309-reasoning"
            }
            // Grok 4.1 Fast Reasoning for simpler reasoning
            else if analysis.isReasoning || analysis.isMath {
                return "grok-4-1-fast-reasoning"
            }
            // Grok 4.20 Multi-Agent for agentic coding tasks
            else if analysis.isCoding && isComplex {
                return "grok-4.20-multi-agent-0309"
            }
            // Grok-code-fast for simpler coding
            else if analysis.isCoding {
                return "grok-code-fast"
            }
            // Grok 4.1 Fast Non-Reasoning for quick, straightforward tasks
            else if analysis.isQuick {
                return "grok-4-1-fast-non-reasoning"
            }
            // Grok 4.20 for research and complex analysis
            else if analysis.isResearch && isComplex {
                return "grok-4.20-0309-reasoning"
            }
            // Grok 4.20 Non-Reasoning for general and creative tasks
            else if analysis.isCreative || analysis.isAnalysis {
                return "grok-4.20-0309-non-reasoning"
            }
            // Default to Grok 4.1 Fast Non-Reasoning
            else {
                return wordCount > 30 ? "grok-4-1-fast-non-reasoning" : "grok-3-mini"
            }
            
        case .anthropic:
            // Claude Opus 4.6 is the most capable for complex reasoning and deep analysis
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "claude-opus-4-6"
            }
            // Claude Sonnet 4.5 excels at coding with superior performance
            else if analysis.isCoding {
                return "claude-sonnet-4-5-20250929"
            }
            // Claude Sonnet 4.5 for analysis tasks
            else if analysis.isAnalysis {
                return "claude-sonnet-4-5-20250929"
            }
            // Claude Opus 4 for creative tasks requiring deep analysis
            else if analysis.isCreative || (analysis.isResearch && !isComplex) {
                return "claude-opus-4-20250514"
            }
            // Claude 3.5 Haiku for quick responses and simple tasks
            else if analysis.isQuick || wordCount < 30 {
                return "claude-3-5-haiku-20241022"
            }
            // Default to Claude Sonnet 4.5 for general tasks
            else {
                return "claude-sonnet-4-5-20250929"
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
            // Gemini 2.5 Flash Lite for quick tasks (fastest)
            else if analysis.isQuick || wordCount < 30 {
                return "gemini-2.5-flash-lite"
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
            case "dall-e-3": return "DALL-E 3"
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
            case "grok-imagine-video": return "Grok Imagine Video"
            case "grok-4.20-0309-reasoning": return "Grok 4.20 (Reasoning)"
            case "grok-4.20-0309-non-reasoning": return "Grok 4.20 (Non-Reasoning)"
            case "grok-4.20-multi-agent-0309": return "Grok 4.20 Multi-Agent"
            case "grok-4-1-fast-reasoning": return "Grok 4.1 Fast (Reasoning)"
            case "grok-4-1-fast-non-reasoning": return "Grok 4.1 Fast (Non-Reasoning)"
            case "grok-4": return "Grok 4"
            case "grok-4-fast": return "Grok 4 Fast"
            case "grok-code-fast": return "Grok Code Fast"
            case "grok-3": return "Grok 3"
            case "grok-3-mini": return "Grok 3 Mini"
            default: return model
            }
            
        case .anthropic:
            switch model {
            case "claude-opus-4-6": return "Claude Opus 4.6"
            case "claude-opus-4-1-20250805": return "Claude Opus 4.1"
            case "claude-opus-4-20250514": return "Claude Opus 4"
            case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
            case "claude-sonnet-4-20250514": return "Claude Sonnet 4"
            case "claude-3-5-sonnet-20241022": return "Claude 3.5 Sonnet"
            case "claude-3-5-haiku-20241022": return "Claude 3.5 Haiku"
            case "claude-3-opus-20240229": return "Claude 3 Opus"
            default: return model
            }

        case .gemini:
            switch model {
            case "gemini-3.1-pro-preview": return "Gemini 3.1 Pro (Preview)"
            case "gemini-3-flash-preview": return "Gemini 3 Flash (Preview)"
            case "gemini-3-pro-image-preview": return "Gemini 3 Pro Image (Preview)"
            case "gemini-2.5-pro": return "Gemini 2.5 Pro"
            case "gemini-2.5-flash": return "Gemini 2.5 Flash"
            case "gemini-2.5-flash-lite": return "Gemini 2.5 Flash Lite"
            case "gemini-2.5-flash-image": return "Gemini 2.5 Flash Image"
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
