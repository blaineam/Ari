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
        "gpt-5.6-sol",
        "gpt-5.6-terra",
        "gpt-5.6-luna",
        "gpt-5.5",
        "gpt-5.5-pro",
        "gpt-5.4",
        "gpt-5.4-pro",
        "gpt-5.4-mini",
        "gpt-5.4-nano",
        "gpt-5.2",
        "gpt-5.2-pro",
        "gpt-5.1",
        "gpt-image-2"
    ]

    static let grokModels = [
        "grok-imagine-image",
        "grok-imagine-image-quality",
        "grok-imagine-video",
        "grok-imagine-video-1.5",
        "grok-4.5",
        "grok-4.3",
        "grok-4.20-0309-reasoning",
        "grok-4.20-0309-non-reasoning",
        "grok-4.20-multi-agent-0309",
        "grok-build-0.1"
    ]

    /// Chat/vision Grok models that accept image_url content (excludes Imagine media models).
    static let grokVisionChatModels: Set<String> = [
        "grok-4.5",
        "grok-4.3",
        "grok-4.20-0309-reasoning",
        "grok-4.20-0309-non-reasoning",
        "grok-4.20-multi-agent-0309",
        "grok-build-0.1"
    ]

    /// Default chat model when a Grok image/video model is selected for a text turn.
    static let grokDefaultChatModel = "grok-4.5"

    static let anthropicModels = [
        "claude-fable-5",
        "claude-opus-4-8",
        "claude-opus-4-7",
        "claude-opus-4-6",
        "claude-sonnet-5",
        "claude-sonnet-4-6",
        "claude-sonnet-4-5-20250929",
        "claude-opus-4-5-20251101",
        "claude-haiku-4-5-20251001"
    ]

    static let geminiModels = [
        "gemini-3.1-pro-preview",
        "gemini-3.5-flash",
        "gemini-3.1-flash-lite",
        "gemini-3-pro-image",
        "gemini-3.1-flash-image",
        "gemini-3.1-flash-lite-image",
        "veo-3.1-generate-preview",
        "veo-3.1-fast-generate-preview",
        "veo-3.1-lite-generate-preview"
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
            // GPT-5.6 Sol for complex reasoning, agentic, and coding tasks
            if analysis.isReasoning || analysis.isMath {
                return isComplex ? "gpt-5.6-sol" : "gpt-5.4-mini"
            }
            // GPT-5.6 Sol excels at coding and tool-heavy workflows
            else if analysis.isCoding {
                return isComplex ? "gpt-5.6-sol" : "gpt-5.4-mini"
            }
            // GPT-5.6 Sol for research and analysis
            else if analysis.isResearch || analysis.isAnalysis {
                return "gpt-5.6-sol"
            }
            // Quick responses
            else if analysis.isQuick {
                return "gpt-5.4-nano"
            }
            // Default to GPT-5.6 Terra for general tasks
            else {
                return "gpt-5.6-terra"
            }
            
        case .grok:
            // Grok 4.5 is the flagship for coding, agentic tool use, and knowledge work.
            // Keep 4.20 reasoning / multi-agent available for manual selection; auto-select
            // prefers 4.5 for the workflows it was trained for.
            if analysis.isCoding || analysis.isReasoning || analysis.isMath {
                return "grok-4.5"
            }
            // Grok 4.5 for research and analysis as well (agentic search + tool loops)
            else if analysis.isResearch || analysis.isAnalysis {
                return "grok-4.5"
            }
            // Quick chat still benefits from 4.5's lower hallucination rate
            else if analysis.isQuick {
                return "grok-4.5"
            }
            // Creative / general default
            else {
                return "grok-4.5"
            }
            
        case .anthropic:
            // Claude Opus 4.8 is the most capable Opus for complex reasoning and
            // agentic work. (Claude Fable 5 is in the catalog for manual selection
            // but priced above Opus-tier, so auto-select stays on Opus.)
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "claude-opus-4-8"
            }
            // Claude Sonnet 5 reaches near-Opus quality on coding at Sonnet cost
            else if analysis.isCoding {
                return "claude-sonnet-5"
            }
            // Claude Sonnet 5 for analysis tasks
            else if analysis.isAnalysis {
                return "claude-sonnet-5"
            }
            // Claude Opus 4.8 for creative tasks requiring deep analysis
            else if analysis.isCreative || (analysis.isResearch && !isComplex) {
                return "claude-opus-4-8"
            }
            // Claude Haiku 4.5 for quick responses and simple tasks
            else if analysis.isQuick || wordCount < 30 {
                return "claude-haiku-4-5-20251001"
            }
            // Default to Claude Sonnet 5 for general tasks
            else {
                return "claude-sonnet-5"
            }

        case .claudeAgent:
            // Aliases, not model ids — the CLI resolves each to whatever the
            // subscription entitles, so this tier logic survives model releases.
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "opus"
            } else if analysis.isQuick || wordCount < 30 {
                return "haiku"
            } else {
                return "sonnet"
            }

        case .gemini:
            // Gemini 3.1 Pro Preview is the most capable for complex reasoning and research
            if (analysis.isReasoning || analysis.isResearch) && isComplex {
                return "gemini-3.1-pro-preview"
            }
            // Gemini 3.5 Flash for coding tasks (GA workhorse, fast and capable)
            else if analysis.isCoding {
                return "gemini-3.5-flash"
            }
            // Gemini 3.1 Flash Lite for quick tasks (fastest)
            else if analysis.isQuick || wordCount < 30 {
                return "gemini-3.1-flash-lite"
            }
            // Gemini 3.5 Flash for general tasks (stable, good balance)
            else {
                return "gemini-3.5-flash"
            }

        case .ollama, .openAICompatible, .local, .appleIntelligence, .drawThings, .bedrock:
            return ""  // No auto-selection for local/self-hosted/on-device models
        }
    }
    
    // Get display name for model
    static func getDisplayName(for model: String, provider: ModelProvider) -> String {
        switch provider {
        case .openai:
            switch model {
            case "gpt-5.6-sol": return "GPT-5.6 Sol"
            case "gpt-5.6-terra": return "GPT-5.6 Terra"
            case "gpt-5.6-luna": return "GPT-5.6 Luna"
            case "gpt-5.5": return "GPT-5.5"
            case "gpt-5.5-pro": return "GPT-5.5 Pro"
            case "gpt-5.4": return "GPT-5.4"
            case "gpt-5.4-pro": return "GPT-5.4 Pro"
            case "gpt-5.4-mini": return "GPT-5.4 Mini"
            case "gpt-5.4-nano": return "GPT-5.4 Nano"
            case "gpt-5.2": return "GPT-5.2"
            case "gpt-5.2-pro": return "GPT-5.2 Pro"
            case "gpt-5.1": return "GPT-5.1"
            case "gpt-image-2": return "GPT Image 2"
            default: return model
            }

        case .grok:
            switch model {
            case "grok-imagine-image": return "Grok Imagine Image"
            case "grok-imagine-image-quality": return "Grok Imagine Image (Quality)"
            case "grok-imagine-video": return "Grok Imagine Video"
            case "grok-imagine-video-1.5": return "Grok Imagine Video 1.5"
            case "grok-4.5": return "Grok 4.5"
            case "grok-4.3": return "Grok 4.3"
            case "grok-4.20-0309-reasoning": return "Grok 4.20 (Reasoning)"
            case "grok-4.20-0309-non-reasoning": return "Grok 4.20 (Non-Reasoning)"
            case "grok-4.20-multi-agent-0309": return "Grok 4.20 Multi-Agent"
            case "grok-build-0.1": return "Grok Build 0.1 (Coding)"
            default: return model
            }

        case .anthropic:
            switch model {
            case "claude-fable-5": return "Claude Fable 5"
            case "claude-opus-4-8": return "Claude Opus 4.8"
            case "claude-opus-4-7": return "Claude Opus 4.7"
            case "claude-opus-4-6": return "Claude Opus 4.6"
            case "claude-sonnet-5": return "Claude Sonnet 5"
            case "claude-sonnet-4-6": return "Claude Sonnet 4.6"
            case "claude-sonnet-4-5-20250929": return "Claude Sonnet 4.5"
            case "claude-opus-4-5-20251101": return "Claude Opus 4.5"
            case "claude-haiku-4-5-20251001": return "Claude Haiku 4.5"
            default: return model
            }

        case .gemini:
            switch model {
            case "gemini-3.1-pro-preview": return "Gemini 3.1 Pro (Preview)"
            case "gemini-3.5-flash": return "Gemini 3.5 Flash"
            case "gemini-3.1-flash-lite": return "Gemini 3.1 Flash Lite"
            case "gemini-3-pro-image": return "Gemini 3 Pro Image"
            case "gemini-3.1-flash-image": return "Gemini 3.1 Flash Image"
            case "gemini-3.1-flash-lite-image": return "Gemini 3.1 Flash Lite Image"
            case "veo-3.1-generate-preview": return "Veo 3.1 (Video)"
            case "veo-3.1-fast-generate-preview": return "Veo 3.1 Fast (Video)"
            case "veo-3.1-lite-generate-preview": return "Veo 3.1 Lite (Video)"
            default: return model
            }

        case .claudeAgent:
            switch model {
            case "opus": return "Claude Opus (subscription)"
            case "sonnet": return "Claude Sonnet (subscription)"
            case "haiku": return "Claude Haiku (subscription)"
            case "fable": return "Claude Fable (subscription)"
            default: return model
            }

        case .ollama, .openAICompatible, .local, .drawThings:
            return model

        case .appleIntelligence:
            return "Apple Intelligence"

        case .bedrock:
            return BedrockModelInfo.displayName(for: model)
        }
    }
}
