// QuickDraw's regions, for core/appkit/quickdraw.mm: the host has no QuickDraw,
// so its RgnHandle calls work on Graphite2D's Region. A region crosses as its
// record (rgnSize, rgnBBox, then the scanlines of one that isn't a rectangle)
// in big-endian bytes; the thunks convert the guest's words to and from that.
//
// A result is written to a buffer from malloc, which the caller frees; the
// return is its length, or -1 for a record that doesn't parse.

import Darwin
import Graphite2D
import GraphiteCore

private func region(_ bytes: UnsafePointer<UInt8>?, _ length: Int) -> Region? {
    guard let bytes, length >= 10 else { return nil }
    return try? Region(record: UnsafeRawBufferPointer(start: bytes, count: length))
}

private func output(_ region: Region, _ out: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>) -> Int {
    let record = region.record
    guard let buffer = malloc(record.count)?.assumingMemoryBound(to: UInt8.self) else { return -1 }
    record.withUnsafeBufferPointer { buffer.update(from: $0.baseAddress!, count: record.count) }
    out.pointee = buffer
    return record.count
}

/// UnionRgn (0), SectRgn (1), DiffRgn (2) and XorRgn (3).
@c(b32_region_combine)
public func regionCombine(
    _ operation: Int32,
    _ a: UnsafePointer<UInt8>?, _ aLength: Int,
    _ b: UnsafePointer<UInt8>?, _ bLength: Int,
    _ out: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
) -> Int {
    guard let a = region(a, aLength), let b = region(b, bLength) else { return -1 }
    switch operation {
    case 0: return output(a.union(b), out)
    case 1: return output(a.intersection(b), out)
    case 2: return output(a.subtracting(b), out)
    case 3: return output(a.symmetricDifference(b), out)
    default: return -1
    }
}

/// OffsetRgn.
@c(b32_region_offset)
public func regionOffset(
    _ a: UnsafePointer<UInt8>?, _ aLength: Int, _ dh: Int16, _ dv: Int16,
    _ out: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
) -> Int {
    guard let a = region(a, aLength) else { return -1 }
    return output(a.offsetBy(dh: dh, dv: dv), out)
}

/// InsetRgn.
@c(b32_region_inset)
public func regionInset(
    _ a: UnsafePointer<UInt8>?, _ aLength: Int, _ dh: Int16, _ dv: Int16,
    _ out: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
) -> Int {
    guard let a = region(a, aLength) else { return -1 }
    return output(a.insetBy(dh: dh, dv: dv), out)
}

/// PtInRgn: 1 or 0, or -1 for a record that doesn't parse.
@c(b32_region_contains_point)
public func regionContainsPoint(_ a: UnsafePointer<UInt8>?, _ aLength: Int, _ h: Int16, _ v: Int16) -> Int32 {
    guard let a = region(a, aLength) else { return -1 }
    return a.contains(Point(v: v, h: h)) ? 1 : 0
}

/// RectInRgn: whether any of the rectangle is in the region.
@c(b32_region_intersects_rect)
public func regionIntersectsRect(
    _ a: UnsafePointer<UInt8>?, _ aLength: Int, _ top: Int16, _ left: Int16, _ bottom: Int16, _ right: Int16
) -> Int32 {
    guard let a = region(a, aLength) else { return -1 }
    return a.intersects(Rect(top: top, left: left, bottom: bottom, right: right)) ? 1 : 0
}

/// EqualRgn.
@c(b32_region_equal)
public func regionEqual(_ a: UnsafePointer<UInt8>?, _ aLength: Int, _ b: UnsafePointer<UInt8>?, _ bLength: Int) -> Int32 {
    guard let a = region(a, aLength), let b = region(b, bLength) else { return -1 }
    return a == b ? 1 : 0
}
