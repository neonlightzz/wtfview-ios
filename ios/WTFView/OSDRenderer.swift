import CoreGraphics
import Foundation
import ImageIO

/// Glyph atlas for MSP DisplayPort fonts (wtfos / msp-osd PNG layout: 256 glyph rows,
/// 1-4 page columns), normalised to 32x48 glyphs like WTFView-Android.
final class FontAtlas {
    static let glyphW = 32
    static let glyphH = 48
    static let chars = 256

    let name: String
    let pages: Int
    let width: Int
    let height: Int
    let pixels: [UInt32]   // RGBA premultiplied, row 0 = top

    init?(image: CGImage, name: String) {
        let rawW = image.width, rawH = image.height
        let rawGlyphH = rawH / Self.chars
        let rawGlyphW = rawGlyphH == 54 ? 36 : (rawGlyphH == 36 ? 24 : max(1, rawW / 4))
        let pages = min(4, max(1, rawW / rawGlyphW))
        let w = pages * Self.glyphW, h = Self.chars * Self.glyphH
        var buf = [UInt32](repeating: 0, count: w * h)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            // the source may hold more pages than we use: draw so that page columns line up
            let drawW = CGFloat(rawW) * CGFloat(Self.glyphW) / CGFloat(rawGlyphW)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: drawW, height: CGFloat(h)))
            return true
        }
        guard ok else { return nil }
        self.name = name
        self.pages = pages
        self.width = w
        self.height = h
        self.pixels = buf
    }

    static func load(named name: String) -> FontAtlas? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "OSD"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return FontAtlas(image: img, name: name)
    }

    /// Bundled font for a flight controller variant (msp-osd fc_variant).
    static func bundled(forFC fc: String, hd: Bool) -> FontAtlas? {
        let base: String
        switch fc.uppercased() {
        case "INAV": base = "font_inav"
        case "ARDU": base = "font_ardu"
        case "QUIC": base = "font_quic"
        case "ULTR": base = "font_ultr"
        default: base = "font_btfl"
        }
        return hd ? (load(named: base + "_hd") ?? load(named: base))
                  : (load(named: base) ?? load(named: base + "_hd"))
    }
}

/// Decompresses msp-osd's LZ4 OSD packets and renders the 60x22 character grid
/// onto a transparent 1920x1080 canvas (same geometry as WTFView-Android).
final class OSDRenderer {
    static let cols = 60, rows = 22
    static let canvasW = 1920, canvasH = 1080, topPad = 12
    static let gridBytes = cols * rows * 2

    private let dictionary: [UInt8]
    private var grid = [UInt8](repeating: 0, count: gridBytes)
    private var lastGrid = [UInt8](repeating: 0xFF, count: gridBytes)
    private var canvas = [UInt32](repeating: 0, count: canvasW * canvasH)
    var font: FontAtlas? { didSet { lastGrid[0] ^= 0xFF } }   // force redraw

    init?() {
        guard let url = Bundle.main.url(forResource: "dictionary_1", withExtension: "bin", subdirectory: "OSD"),
              let data = try? Data(contentsOf: url) else { return nil }
        dictionary = [UInt8](data)
    }

    /// Returns a new OSD image when the grid changed, nil when unchanged or invalid.
    func render(packet: ArraySlice<UInt8>) -> CGImage? {
        guard packet.count > 4, let font = font else { return nil }
        let compressed = packet.dropFirst(4)
        let produced: Int32 = compressed.withUnsafeBytes { src in
            dictionary.withUnsafeBytes { dict in
                grid.withUnsafeMutableBytes { dst in
                    LZ4_decompress_safe_usingDict(
                        src.baseAddress!.assumingMemoryBound(to: CChar.self),
                        dst.baseAddress!.assumingMemoryBound(to: CChar.self),
                        Int32(compressed.count), Int32(Self.gridBytes),
                        dict.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(dictionary.count))
                }
            }
        }
        guard produced == Int32(Self.gridBytes) else { return nil }
        if grid == lastGrid { return nil }
        lastGrid = grid
        draw(font: font)
        return makeImage()
    }

    /// The OSD as plain text (22 lines of 60 chars), for GPS extraction.
    func text() -> String {
        var s = ""
        s.reserveCapacity(Self.rows * (Self.cols + 1))
        for y in 0..<Self.rows {
            for x in 0..<Self.cols {
                let ch = grid[(x * Self.rows + y) * 2]
                s.unicodeScalars.append(Unicode.Scalar((32...126).contains(ch) ? ch : 32))
            }
            s.append("\n")
        }
        return s
    }

    private func draw(font: FontAtlas) {
        let gw = FontAtlas.glyphW, gh = FontAtlas.glyphH, cw = Self.canvasW
        grid.withUnsafeBytes { g in
            let codes = g.bindMemory(to: UInt16.self)
            font.pixels.withUnsafeBufferPointer { src in
                canvas.withUnsafeMutableBufferPointer { dst in
                    for x in 0..<Self.cols {
                        for y in 0..<Self.rows {
                            let c = Int(UInt16(littleEndian: codes[x * Self.rows + y]))
                            let dx = x * gw, dy = Self.topPad + y * gh
                            var page = (c & 0x300) >> 8
                            if page >= font.pages { page = 0 }
                            let sx = page * gw, sy = (c & 0xFF) * gh
                            for r in 0..<gh {
                                let d = dst.baseAddress! + (dy + r) * cw + dx
                                if c == 0 || sy + gh > font.height {
                                    d.initialize(repeating: 0, count: gw)
                                } else {
                                    d.update(from: src.baseAddress! + (sy + r) * font.width + sx, count: gw)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func makeImage() -> CGImage? {
        let data = canvas.withUnsafeBytes { Data($0) } as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: Self.canvasW, height: Self.canvasH, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.canvasW * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
