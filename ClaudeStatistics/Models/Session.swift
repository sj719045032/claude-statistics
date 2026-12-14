import Foundation
import ClaudeStatisticsKit

// `Session` lives in `ClaudeStatisticsKit` (SDK). Host code keeps only the
// host-side helpers below that depend on the still-host-side `ProviderKind`.

extension Session {
    static let resumeDisabledMetadataKey = "session.resumeDisabled"

    /// Best-effort mapping back to the legacy `ProviderKind` enum for code
    /// paths that still depend on host-side branching. Returns `nil` when
    /// `provider` is a third-party plugin id outside the builtin trio.
    var providerKind: ProviderKind? {
        ProviderKind(rawValue: provider)
    }

    /// Per-session override for providers whose session source cannot be
    /// resumed by the provider's normal local CLI command.
    var isResumable: Bool {
        !isArchived && metadata[Self.resumeDisabledMetadataKey] != "true"
    }
}

// ModelTokenStats lives in ClaudeStatisticsKit.

// SessionStats lives in ClaudeStatisticsKit (top-level Codable struct).
// Host-side cost helpers (estimatedCost / isCostEstimated /
// asModelUsages) are attached via SessionStats+Pricing.swift.

/// Model pricing (per million tokens, USD)
/// Pricing is loaded from a local JSON config file (~/.claude-statistics/pricing.json).
/// Built-in defaults cover Claude and known OpenAI/Codex models, then user config overrides them.
final class ModelPricing {
    static let shared = ModelPricing()

    /// Legacy alias — the rate struct now lives in `ClaudeStatisticsKit`
    /// as `ModelPricingRates` so plugins emit it directly. Existing host
    /// call sites of the form `ModelPricing.Pricing(...)` keep working
    /// via this typealias.
    typealias Pricing = ModelPricingRates

    static let didChange = Notification.Name("ModelPricing.didChange")
    private let lock = NSRecursiveLock()
    private var storedModels: [String: Pricing] = [:]
    private var storedDefault = Pricing(input: 3.0, output: 15.0, cacheWrite5m: 3.75, cacheWrite1h: 6.0, cacheRead: 0.30)
    var models: [String: Pricing] { lock.lock(); defer { lock.unlock() }; return storedModels }
    var defaultPricing: Pricing { lock.lock(); defer { lock.unlock() }; return storedDefault }

    /// One immutable rate table for an entire background calculation. Updating
    /// prices cannot mix old/new rates within a published aggregate.
    struct Snapshot: Sendable {
        let models: [String: Pricing]
        let defaultPricing: Pricing
        let date: Date

        func isExactMatch(for model: String) -> Bool { models[model] != nil }
        func pricing(for model: String) -> Pricing {
            ModelPricing.resolvePricing(for: model, models: models, defaultPricing: defaultPricing, at: date)
        }
        func estimateCost(model: String, tokens: ModelTokenStats) -> Double {
            let p = pricing(for: model)
            let perM = 1_000_000.0
            var cost = Double(tokens.inputTokens) / perM * p.input
                + Double(tokens.outputTokens) / perM * p.output
                + Double(tokens.cacheReadTokens) / perM * p.cacheRead
            if tokens.cacheCreation5mTokens > 0 || tokens.cacheCreation1hTokens > 0 {
                cost += Double(tokens.cacheCreation5mTokens) / perM * p.cacheWrite5m
                cost += Double(tokens.cacheCreation1hTokens) / perM * p.cacheWrite1h
            } else if tokens.cacheCreationTotalTokens > 0 {
                cost += Double(tokens.cacheCreationTotalTokens) / perM * p.cacheWrite1h
            }
            return cost
        }
        func estimateCost(slice: DaySlice) -> Double {
            slice.modelBreakdown.reduce(0) { $0 + estimateCost(model: $1.key, tokens: $1.value) }
        }
    }

    func snapshot(at date: Date = Date()) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(models: storedModels, defaultPricing: storedDefault, date: date)
    }

    /// Aggregates pricing tables from every known provider. The
    /// `provider(for: kind)` path already prefers the dynamic store
    /// over the hardcoded singleton, so a `ProviderPlugin` (including
    /// the future `.csplugin` versions of Codex / Gemini) overrides
    /// builtin pricing the moment it registers. Plus any plugin-only
    /// pricing surfaced through `ProviderRegistry.extraPluginPricing`
    /// — third-party providers whose descriptor id doesn't map back
    /// to `ProviderKind` get their pricing through that thread-safe
    /// snapshot instead of a `@MainActor`-isolated lookup that would
    /// trap when called from background pricing recomputation.
    private static func builtinModels() -> [String: Pricing] {
        var merged: [String: Pricing] = [:]
        for kind in ProviderRegistry.supportedProviders {
            let provider = ProviderRegistry.provider(for: kind)
            merged.merge(provider.builtinPricingModels) { current, _ in current }
        }
        merged.merge(ProviderRegistry.extraPluginPricing()) { current, _ in current }
        return merged
    }

    private var configDir: String {
        AppRuntimePaths.rootDirectory
    }

    private var pricingFilePath: String {
        (configDir as NSString).appendingPathComponent("pricing.json")
    }

    init() {
        loadPricing()
    }

    private func loadPricing() {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default

        // Try loading from config file
        if let data = fm.contents(atPath: pricingFilePath),
           let loaded = try? JSONDecoder().decode(PricingFile.self, from: data) {
            let repairedModels = Self.repairedClaudePricingModels(loaded.models)
            var merged = Self.builtinModels()
            merged.merge(repairedModels) { _, user in user }
            storedModels = merged
            if let d = loaded.default_pricing { storedDefault = d }
            if repairedModels != loaded.models { savePricing() }
            return
        }

        // Use built-in defaults and write config file for user to edit
        storedModels = Self.builtinModels()
        savePricing()
    }

    /// Repairs values written by older releases of the Claude pricing parser.
    /// Opus 4.8 used to match the broad "opus 4" rule, which both omitted the
    /// new key and overwrote historical Opus 4 pricing. Mythos 5 included its
    /// availability note in the generated ID, while Sonnet 5 included its price
    /// dates. Sonnet 5's official introductory rate expires on September 1, 2026.
    static func repairedClaudePricingModels(
        _ loadedModels: [String: Pricing],
        now: Date = Date()
    ) -> [String: Pricing] {
        var repaired = loadedModels
        let malformedMythosID = "claude-mythos-5-(limited-availability)"
        let malformedSonnet5IDs = repaired.keys.filter {
            $0.hasPrefix("claude-sonnet-5through-") ||
                $0.hasPrefix("claude-sonnet-5starting-")
        }
        let hasParserArtifacts = repaired[malformedMythosID] != nil || !malformedSonnet5IDs.isEmpty
        let legacyOpus4ID = "claude-opus-4-20250514"
        let opus48ID = "claude-opus-4-8"
        let opus48Pricing = ModelPricing.Pricing(
            input: 5.0, output: 25.0,
            cacheWrite5m: 6.25, cacheWrite1h: 10.0, cacheRead: 0.50
        )

        if hasParserArtifacts,
           repaired[opus48ID] == nil,
           repaired[legacyOpus4ID] == opus48Pricing {
            repaired[opus48ID] = opus48Pricing
            repaired.removeValue(forKey: legacyOpus4ID)
        }

        if let mythosPricing = repaired.removeValue(forKey: malformedMythosID),
           repaired["claude-mythos-5"] == nil {
            repaired["claude-mythos-5"] = mythosPricing
        }

        if !malformedSonnet5IDs.isEmpty {
            for id in malformedSonnet5IDs {
                repaired.removeValue(forKey: id)
            }
            if repaired["claude-sonnet-5"] == nil {
                repaired["claude-sonnet-5"] = now < ClaudePricingCatalog.sonnet5StandardPricingStart
                    ? ClaudePricingCatalog.sonnet5IntroPricing
                    : ClaudePricingCatalog.sonnet5StandardPricing
            }
        }

        if let sonnet5Pricing = repaired["claude-sonnet-5"] {
            repaired["claude-sonnet-5"] = Self.effectiveClaudePricing(
                sonnet5Pricing,
                modelID: "claude-sonnet-5",
                at: now
            )
        }

        return repaired
    }

    /// Applies scheduled official pricing changes at lookup time so a long-lived
    /// app does not need to restart at the cutover. Prices that do not exactly
    /// match either official Sonnet 5 rate are treated as user overrides.
    static func effectiveClaudePricing(
        _ pricing: Pricing,
        modelID: String,
        at date: Date = Date()
    ) -> Pricing {
        guard modelID.lowercased().contains("sonnet-5"),
              pricing == ClaudePricingCatalog.sonnet5IntroPricing ||
                pricing == ClaudePricingCatalog.sonnet5StandardPricing else {
            return pricing
        }
        return date < ClaudePricingCatalog.sonnet5StandardPricingStart
            ? ClaudePricingCatalog.sonnet5IntroPricing
            : ClaudePricingCatalog.sonnet5StandardPricing
    }

    /// Merge remotely fetched pricing into the current model set and persist
    func updateModels(_ newModels: [String: Pricing]) {
        lock.lock()
        storedModels.merge(newModels) { _, fetched in fetched }
        savePricing()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Update a single model's pricing and persist
    func updateModel(id: String, pricing: Pricing) {
        lock.lock()
        storedModels[id] = pricing
        savePricing()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Remove a model and persist
    func removeModel(id: String) {
        lock.lock()
        storedModels.removeValue(forKey: id)
        savePricing()
        lock.unlock()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Reload pricing from disk
    func reload() {
        loadPricing()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func savePricing() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configDir) {
            try? fm.createDirectory(atPath: configDir, withIntermediateDirectories: true)
        }

        let file = PricingFile(
            _comment: "Model pricing per million tokens (USD). Edit this file to update pricing. App reads on launch.",
            models: models,
            default_pricing: defaultPricing
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(file) {
            try? data.write(to: URL(fileURLWithPath: pricingFilePath))
        }
    }

    /// Whether we have an exact pricing match for the model
    func isExactMatch(for model: String) -> Bool {
        models[model] != nil
    }

    func pricing(for model: String) -> Pricing {
        snapshot().pricing(for: model)
    }

    private static func resolvePricing(for model: String, models: [String: Pricing], defaultPricing: Pricing, at date: Date) -> Pricing {
        let lower = model.lowercased()
        if let p = models[model] {
            return Self.effectiveClaudePricing(p, modelID: lower, at: date)
        }
        if lower.contains("gemini-4-neon") { return models["gemini-4-neon"] ?? defaultPricing }
        if lower.contains("gemini-4-hydrogen") { return models["gemini-4-hydrogen"] ?? defaultPricing }
        if lower.contains("gemini-3.1-pro") { return models["gemini-3.1-pro-preview"] ?? defaultPricing }
        if lower.contains("gemini-3-pro") { return models["gemini-3-pro-preview"] ?? defaultPricing }
        if lower.contains("gemini-3.1-flash-lite") { return models["gemini-3.1-flash-lite-preview"] ?? defaultPricing }
        if lower.contains("gemini-3-flash") { return models["gemini-3-flash-preview"] ?? defaultPricing }
        if lower.contains("gpt-5.6-sol") { return models["gpt-5.6-sol"] ?? defaultPricing }
        if lower.contains("gpt-5.6-terra") { return models["gpt-5.6-terra"] ?? defaultPricing }
        if lower.contains("gpt-5.6-luna") { return models["gpt-5.6-luna"] ?? defaultPricing }
        if lower.contains("gpt-5.6") { return models["gpt-5.6-sol"] ?? defaultPricing }
        if lower.contains("gpt-5.5-pro") { return models["gpt-5.5-pro"] ?? defaultPricing }
        if lower.contains("gpt-5.5") { return models["gpt-5.5"] ?? defaultPricing }
        if lower.contains("gpt-5.4-pro") { return models["gpt-5.4-pro"] ?? defaultPricing }
        if lower.contains("gpt-5.4-nano") { return models["gpt-5.4-nano"] ?? defaultPricing }
        if lower.contains("gpt-5.4-mini") { return models["gpt-5.4-mini"] ?? defaultPricing }
        if lower.contains("gpt-5.4") { return models["gpt-5.4"] ?? defaultPricing }
        if lower.contains("gpt-5.3-codex") { return models["gpt-5.3-codex"] ?? defaultPricing }
        if lower.contains("gpt-5.2-codex") { return models["gpt-5.2-codex"] ?? defaultPricing }
        if lower.contains("gpt-5.1-codex-mini") { return models["gpt-5.1-codex-mini"] ?? defaultPricing }
        if lower.contains("gpt-5.1-codex-max") { return models["gpt-5.1-codex-max"] ?? defaultPricing }
        if lower.contains("gpt-5.1-codex") { return models["gpt-5.1-codex"] ?? defaultPricing }
        if lower.contains("gpt-5-codex") { return models["gpt-5-codex"] ?? defaultPricing }
        if lower.contains("gpt-5.1") { return models["gpt-5.1"] ?? defaultPricing }
        if lower.contains("gpt-5") { return models["gpt-5"] ?? defaultPricing }
        if lower.contains("gemini") {
            if lower.contains("flash-lite") { return models["gemini-2.5-flash-lite"] ?? defaultPricing }
            if lower.contains("flash") { return models["gemini-2.5-flash"] ?? defaultPricing }
            if lower.contains("pro") { return models["gemini-2.5-pro"] ?? defaultPricing }
        }
        if let fallbackID = Self.claudeFallbackModelID(for: lower) {
            let pricing = models[fallbackID]
                ?? Self.claudeLegacyFallbackPricing(for: fallbackID)
                ?? defaultPricing
            return Self.effectiveClaudePricing(pricing, modelID: fallbackID, at: date)
        }
        return defaultPricing
    }

    /// Resolves Claude aliases and suffixed model IDs without collapsing older
    /// versioned models onto the latest family price.
    static func claudeFallbackModelID(for model: String) -> String? {
        let lower = model.lowercased()
        if lower == "best" || lower.contains("fable") { return "claude-fable-5" }
        if lower.contains("mythos-preview") { return nil }
        if lower.contains("mythos") { return "claude-mythos-5" }
        if lower.contains("opus-4-8") { return "claude-opus-4-8" }
        if lower.contains("opus-4-7") { return "claude-opus-4-7" }
        if lower.contains("opus-4-6") { return "claude-opus-4-6" }
        if lower.contains("opus-4-5") { return "claude-opus-4-5-20251101" }
        if lower.contains("opus-4-1") { return "claude-opus-4-1-20250805" }
        if lower.contains("opus-4") { return "claude-opus-4-20250514" }
        if lower.contains("3-opus") { return "claude-3-opus-20240229" }
        if lower.contains("opus") { return "claude-opus-4-8" }
        if lower.contains("haiku-4-5") { return "claude-haiku-4-5-20251001" }
        if lower.contains("3-5-haiku") { return "claude-3-5-haiku-20241022" }
        if lower.contains("3-haiku") { return "claude-3-haiku-20240307" }
        if lower.contains("haiku") { return "claude-haiku-4-5-20251001" }
        if lower.contains("sonnet-5") { return "claude-sonnet-5" }
        if lower.contains("sonnet-4-6") { return "claude-sonnet-4-6" }
        if lower.contains("sonnet-4-5") { return "claude-sonnet-4-5-20250929" }
        if lower.contains("sonnet-4") { return "claude-sonnet-4-20250514" }
        if lower.contains("3-7-sonnet") { return "claude-3-7-sonnet-20250219" }
        if lower.contains("3-5-sonnet") { return "claude-3-5-sonnet-20241022" }
        if lower.contains("3-sonnet") { return "claude-3-sonnet-20240229" }
        if lower.contains("sonnet") { return "claude-sonnet-5" }
        return nil
    }

    static func claudeLegacyFallbackPricing(for modelID: String) -> Pricing? {
        guard modelID == "claude-3-opus-20240229" else { return nil }
        return ModelPricing.Pricing(
            input: 15.0, output: 75.0,
            cacheWrite5m: 18.75, cacheWrite1h: 30.0, cacheRead: 1.50
        )
    }

    // Keep static convenience methods for compatibility
    static func pricing(for model: String) -> Pricing {
        shared.pricing(for: model)
    }

    static func estimateCost(
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreation5mTokens: Int,
        cacheCreation1hTokens: Int,
        cacheCreationTotalTokens: Int,
        cacheReadTokens: Int
    ) -> Double {
        shared.snapshot().estimateCost(model: model, tokens: ModelTokenStats(
            inputTokens: inputTokens, outputTokens: outputTokens,
            cacheCreation5mTokens: cacheCreation5mTokens, cacheCreation1hTokens: cacheCreation1hTokens,
            cacheCreationTotalTokens: cacheCreationTotalTokens, cacheReadTokens: cacheReadTokens
        ))
    }
}

private struct PricingFile: Codable {
    let _comment: String?
    let models: [String: ModelPricing.Pricing]
    let default_pricing: ModelPricing.Pricing?
}
