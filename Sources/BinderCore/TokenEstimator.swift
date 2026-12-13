import Foundation

/// Offline token estimator starting at ~3.0 characters per token (calibrated for Claude Opus 4.7+),
/// with support for refining the ratio as exact API counts are observed.
public struct TokenEstimator: Sendable, Equatable {
    public var charsPerToken: Double

    public init(charsPerToken: Double = 3.0) {
        self.charsPerToken = max(1.0, charsPerToken)
    }

    /// Estimates the token count for a piece of text.
    public func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, Int(ceil(Double(text.count) / charsPerToken)))
    }

    /// Returns a tuned estimator using an exponential moving average against an exact observed count.
    public func tuned(sampleCharCount: Int, exactTokens: Int, weight: Double = 0.25) -> TokenEstimator {
        guard sampleCharCount > 0, exactTokens > 0 else { return self }
        let observedRatio = Double(sampleCharCount) / Double(exactTokens)
        let clamped = min(max(observedRatio, 1.5), 6.0)
        let nextRatio = (1.0 - weight) * charsPerToken + weight * clamped
        return TokenEstimator(charsPerToken: nextRatio)
    }
}
