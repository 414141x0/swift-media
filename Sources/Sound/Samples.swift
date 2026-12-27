// Sound/Samples.swift
// Sound as numbers.

/// Sound that can be played: for each moment one number for each channel, from -1 to 1.
public struct Samples: Sendable, Equatable {
    /// How many moments there are in a second.
    public var rate: Int
    public var channels: Int
    /// All channels of the first moment, then those of the next.
    public var values: [Float]
    public init(rate: Int, channels: Int, values: [Float] = []) { self.rate = rate; self.channels = channels; self.values = values }

    /// How many moments there are, and how many seconds that takes.
    public var count: Int { channels > 0 ? values.count / channels : 0 }
    public var duration: Double { rate > 0 ? Double(count) / Double(rate) : 0 }
}
