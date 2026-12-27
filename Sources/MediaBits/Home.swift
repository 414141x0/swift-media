// MediaBits/Home.swift
// A place for what is too large for the stack, of which tasks have half a megabyte.

/// Something large that has its own place.
public final class Home<Value: ~Copyable> {
    public var value: Value
    @inlinable public init(_ v: consuming Value) { value = v }
}
