import Foundation

// Newlines in ASCII-compatible text are single bytes. UTF-16/32 use full code
// units; retain an incomplete unit and a trailing CR across read boundaries.
enum TextLines {
    private struct Format {
        let width: Int
        let littleEndian: Bool
        let bom: Int

        init(_ prefix: Data) {
            if prefix.starts(with: [0xff, 0xfe, 0, 0]) { (width, littleEndian, bom) = (4, true, 4) }
            else if prefix.starts(with: [0, 0, 0xfe, 0xff]) { (width, littleEndian, bom) = (4, false, 4) }
            else if prefix.starts(with: [0xff, 0xfe]) { (width, littleEndian, bom) = (2, true, 2) }
            else if prefix.starts(with: [0xfe, 0xff]) { (width, littleEndian, bom) = (2, false, 2) }
            else { (width, littleEndian, bom) = (1, false, prefix.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0) }
        }

        func unit(_ bytes: UnsafeRawBufferPointer, at index: Int) -> UInt32 {
            if width == 1 { return UInt32(bytes[index]) }
            var value: UInt32 = 0
            for byte in 0..<width {
                let shift = (littleEndian ? byte : width - 1 - byte) * 8
                value |= UInt32(bytes[index + byte]) << shift
            }
            return value
        }

        var encoding: String.Encoding {
            if width == 2 { return littleEndian ? .utf16LittleEndian : .utf16BigEndian }
            return littleEndian ? .utf32LittleEndian : .utf32BigEndian
        }

        func header(_ data: Data) -> String {
            let bytes = data.dropFirst(bom)
            if width == 1 { return String(decoding: bytes, as: UTF8.self) }
            return String(data: bytes, encoding: encoding) ?? ""
        }
    }

    struct Measurement {
        let lines: Int
        let gitLineCompatible: Bool
    }

    // Convert the exceptional text formats (bare CR, UTF-16/32) to the same
    // sequence of logical lines used by the counter before comparing content.
    static func normalizedForDiff(_ data: Data) -> Data {
        let format = Format(data)
        var result = Data()
        result.reserveCapacity(data.count)
        func appendLine(_ range: Range<Int>) {
            let line = data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)]
            if format.width == 1 { result.append(line) }
            else if let text = String(data: line, encoding: format.encoding) { result.append(contentsOf: text.utf8) }
            else {
                // Preserve an undecodable line as a distinct token in the comparison.
                result.append(0xff)
                result.append(line.base64EncodedData())
            }
        }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var start = format.bom, index = start
            while index + format.width <= bytes.count {
                let unit = format.unit(bytes, at: index)
                if unit == 10 || unit == 13 {
                    appendLine(start..<index)
                    result.append(10)
                    if unit == 13, index + 2 * format.width <= bytes.count,
                       format.unit(bytes, at: index + format.width) == 10 { index += format.width }
                    start = index + format.width
                }
                index += format.width
            }
            if start < bytes.count { appendLine(start..<bytes.count) }
        }
        return result
    }

    // nil means binary or deliberately excluded. Only a small header is decoded.
    static func count(_ file: FileHandle, includeHeader: ((String) -> Bool)? = nil) throws -> Int? {
        try count(read: { try file.read(upToCount: $0) ?? Data() }, includeHeader: includeHeader)
    }

    static func count(read: (Int) throws -> Data, includeHeader: ((String) -> Bool)? = nil) throws -> Int? {
        try measure(read: read, includeHeader: includeHeader)?.lines
    }

    static func measure(read: (Int) throws -> Data, includeHeader: ((String) -> Bool)? = nil) throws -> Measurement? {
        var chunk = try read(8192)
        let format = Format(chunk)
        if chunk.starts(with: "%PDF-".utf8) || chunk.starts(with: "bplist00".utf8) { return nil }
        if let includeHeader, !includeHeader(format.header(chunk)) { return nil }

        var lines = 0
        var hasTrailingText = false
        var previousCR = false
        var bareCR = false
        var carry = Data()
        var offset = format.bom
        while !chunk.isEmpty {
            if !carry.isEmpty {
                carry.append(chunk)
                chunk = carry
                carry = Data()
            }
            let end = chunk.count - (chunk.count - offset) % format.width
            let isText = chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                var index = offset
                while index < end {
                    let unit = format.unit(bytes, at: index)
                    if previousCR && unit != 10 { bareCR = true }
                    switch unit {
                    case 13: lines += 1
                    case 10: if !previousCR { lines += 1 }
                    case 0..<9, 14..<27, 28..<32: return false
                    default: break
                    }
                    previousCR = unit == 13
                    hasTrailingText = unit != 10 && unit != 13
                    index += format.width
                }
                return true
            }
            guard isText else { return nil }
            if end < chunk.count { carry = Data(chunk[end...]) }
            offset = 0
            chunk = try read(64 * 1024)
        }
        guard carry.isEmpty else { return nil }
        return Measurement(lines: lines + (hasTrailingText ? 1 : 0), gitLineCompatible: format.width == 1 && !bareCR && !previousCR)
    }
}
