import Foundation

enum PNGImage {
    static func solid(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> Data {
        var raw = Data()
        raw.reserveCapacity((width * 3 + 1) * height)
        for _ in 0..<height {
            raw.append(0)
            for _ in 0..<width {
                raw.append(red)
                raw.append(green)
                raw.append(blue)
            }
        }
        let idat = zlibStore(raw)
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        ihdr.append(be32(UInt32(width)))
        ihdr.append(be32(UInt32(height)))
        ihdr.append(contentsOf: [8, 2, 0, 0, 0])
        png.append(chunk("IHDR", ihdr))
        png.append(chunk("IDAT", idat))
        png.append(chunk("IEND", Data()))
        return png
    }

    private static func chunk(_ type: String, _ data: Data) -> Data {
        var out = Data()
        out.append(be32(UInt32(data.count)))
        let tag = Data(type.utf8)
        out.append(tag)
        out.append(data)
        var crcInput = tag
        crcInput.append(data)
        out.append(be32(crc32(crcInput)))
        return out
    }

    private static func be32(_ value: UInt32) -> Data {
        var be = value.bigEndian
        return Data(bytes: &be, count: 4)
    }

    private static func zlibStore(_ raw: Data) -> Data {
        var out = Data([0x78, 0x01])
        var offset = 0
        while offset < raw.count || raw.isEmpty && offset == 0 {
            let remaining = raw.count - offset
            let take = min(65535, remaining)
            let last: UInt8 = (offset + take >= raw.count) ? 1 : 0
            out.append(last)
            let len = UInt16(take)
            out.append(UInt8(len & 0xFF))
            out.append(UInt8(len >> 8))
            let nlen = ~len
            out.append(UInt8(nlen & 0xFF))
            out.append(UInt8(nlen >> 8))
            if take > 0 {
                out.append(raw.subdata(in: offset..<(offset + take)))
            }
            offset += take
            if raw.isEmpty { break }
        }
        let sum = adler32(raw)
        out.append(UInt8((sum >> 24) & 0xFF))
        out.append(UInt8((sum >> 16) & 0xFF))
        out.append(UInt8((sum >> 8) & 0xFF))
        out.append(UInt8(sum & 0xFF))
        return out
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if crc & 1 == 1 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
