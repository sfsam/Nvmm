//
//  Nvmm
//  GlyphManager.swift
//
//  Rasterizes glyphs on demand and caches them in GPU texture atlases.
//
//  Ordinary text is cached independently of its display colors in a one-byte
//  coverage atlas. Color glyphs use a separate RGBA atlas; their key retains
//  the foreground because a CoreText grapheme can contain both color and text
//  runs. After committing a frame, call `evict` to cull old cache pages.
//
//  A glyph can be named either by the grapheme CoreText still has to shape or
//  by an identifier the caller shaped already, which is how the substituted
//  glyphs of a ligature reach the atlas.
//

import CoreText
import Metal
import simd

/// A cached glyph and the atlas containing its pixels.
nonisolated struct CachedGlyph {
    let rect: glyph_rect
    let format: GlyphBitmapFormat
}

final class GlyphManager {
    /// What a cached glyph was drawn from: a grapheme CoreText still has to
    /// shape, or a glyph identifier a caller shaped already.
    private enum GlyphSource: Hashable {
        case text(String)
        case glyph(CGGlyph)
    }

    private struct BaseKey: Hashable {
        let font: CTFont
        let source: GlyphSource

        static func == (lhs: BaseKey, rhs: BaseKey) -> Bool {
            lhs.font === rhs.font && lhs.source == rhs.source
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(font))
            hasher.combine(source)
        }
    }

    private struct MaskKey: Hashable {
        let base: BaseKey
        let options: GlyphRasterizationOptions
    }

    private struct ColorKey: Hashable {
        let base: BaseKey
        let foreground: UInt32
        let options: GlyphRasterizationOptions
    }

    /// One face's mask glyphs for one-byte ASCII text, indexed by the byte.
    /// Holding the font keeps the identifier that keys it from being reused.
    private struct ASCIIGlyphs {
        let font: CTFont
        var glyphs = GlyphManager.noASCIIGlyphs
    }

    private static let noASCIIGlyphs = [CachedGlyph?](repeating: nil,
                                                      count: 128)

    private let rasterizer: GlyphRasterizer
    private let maskCache: GlyphTextureCache
    private let colorCache: GlyphTextureCache
    private let evictPreserve: Int
    private var options: GlyphRasterizationOptions
    private var maskMap: [MaskKey: CachedGlyph] = [:]
    private var colorMap: [ColorKey: CachedGlyph] = [:]
    /// Copies of `maskMap` entries for ASCII text, read without hashing.
    /// They hold no options and are not shifted on eviction, so an options
    /// change or an eviction clears them.
    private var asciiMap: [ObjectIdentifier: ASCIIGlyphs] = [:]
    private var maskNeedsEviction = false
    private var colorNeedsEviction = false

    init(rasterizer: GlyphRasterizer, maskCache: GlyphTextureCache,
         colorCache: GlyphTextureCache, evictPreserve: Int,
         options: GlyphRasterizationOptions) {
        self.rasterizer = rasterizer
        self.maskCache = maskCache
        self.colorCache = colorCache
        self.evictPreserve = evictPreserve
        self.options = options
    }

    // Nonisolated so teardown skips the isolated-deinit executor hop that trips
    // a libmalloc double-free under XCTest's post-test memory checker.
    nonisolated deinit {}

    /// The coverage-mask texture for ordinary text.
    var maskTexture: MTLTexture { maskCache.texture }

    /// The premultiplied RGBA texture for intrinsically colored glyphs.
    var colorTexture: MTLTexture { colorCache.texture }

    /// Applies new rasterization settings and discards obsolete cache pages
    /// when replacement textures can be allocated. The options remain in each
    /// key, so a failed reset cannot return pixels made with an old setting.
    func update(options newOptions: GlyphRasterizationOptions) {
        guard newOptions != options else { return }
        options = newOptions
        asciiMap.removeAll()
        if maskCache.reset() {
            maskMap.removeAll(keepingCapacity: true)
            maskNeedsEviction = false
        }
        if colorCache.reset() {
            colorMap.removeAll(keepingCapacity: true)
            colorNeedsEviction = false
        }
    }

    /// A cached glyph for the given font, text, and foreground, rasterizing and
    /// caching it on first use.
    func glyph(font: CTFont, text: String,
               foreground: RGBColor) -> CachedGlyph {
        let base = BaseKey(font: font, source: .text(text))
        let maskKey = MaskKey(base: base, options: options)
        if let cached = maskMap[maskKey] {
            indexASCII(cached, for: maskKey)
            return cached
        }

        let colorKey = ColorKey(base: base, foreground: foreground.opaque,
                                options: options)
        if let cached = colorMap[colorKey] { return cached }

        return store(rasterizer.rasterize(font: font, foreground: foreground,
                                          text: text, options: options),
                     maskKey: maskKey, colorKey: colorKey)
    }

    /// A cached glyph for an already-shaped glyph identifier of `font`, such as
    /// one substituted for a ligature. Never a color glyph, so it needs no
    /// foreground and lives only in the mask atlas.
    func glyph(font: CTFont, glyphID: CGGlyph) -> CachedGlyph {
        let base = BaseKey(font: font, source: .glyph(glyphID))
        let maskKey = MaskKey(base: base, options: options)
        if let cached = maskMap[maskKey] { return cached }

        return store(rasterizer.rasterize(font: font, glyph: glyphID,
                                          options: options),
                     maskKey: maskKey, colorKey: nil)
    }

    /// Adds a freshly rasterized bitmap to the atlas its format requires and
    /// records it under the matching key.
    private func store(_ bitmap: GlyphBitmap, maskKey: MaskKey,
                       colorKey: ColorKey?) -> CachedGlyph {
        let empty = CachedGlyph(
            rect: glyph_rect(size: .zero, position: .zero,
                             texture_origin: .zero),
            format: bitmap.format)

        // An outline-free glyph never reaches the atlas; caching the empty rect
        // keeps it from being rasterized again.
        guard bitmap.width > 0, bitmap.height > 0 else {
            cacheMask(empty, for: maskKey)
            return empty
        }

        let cache = bitmap.format == .mask ? maskCache : colorCache
        guard let position = cache.add(bitmap) else {
            if bitmap.format == .mask {
                maskNeedsEviction = true
            } else {
                colorNeedsEviction = true
            }
            return empty
        }

        let cached = CachedGlyph(
            rect: glyph_rect(
                size: simd_short2(bitmap.width, bitmap.height),
                position: simd_short2(bitmap.leftBearing, -bitmap.ascent),
                texture_origin: position),
            format: bitmap.format)
        if bitmap.format == .mask {
            cacheMask(cached, for: maskKey)
        } else if let colorKey {
            colorMap[colorKey] = cached
        }
        return cached
    }

    private func cacheMask(_ glyph: CachedGlyph, for key: MaskKey) {
        maskMap[key] = glyph
        indexASCII(glyph, for: key)
    }

    private func indexASCII(_ glyph: CachedGlyph, for key: MaskKey) {
        guard case .text(let text) = key.base.source,
              let byte = text.asciiByte else { return }
        let font = key.base.font
        asciiMap[ObjectIdentifier(font), default: ASCIIGlyphs(font: font)]
            .glyphs[Int(byte)] = glyph
    }

    /// The mask glyphs cached so far for one-byte ASCII text in `font`,
    /// indexed by the byte. Glyphs cached later appear only in a later
    /// call, and the array is stale after `evict` or `update(options:)`.
    func asciiGlyphs(for font: CTFont) -> [CachedGlyph?] {
        asciiMap[ObjectIdentifier(font)]?.glyphs ?? Self.noASCIIGlyphs
    }

    /// A cached glyph for a cell, using the cell's own font and foreground.
    func glyph(family: FontFamily, cell: Cell,
               foreground: RGBColor) -> CachedGlyph {
        let font = family.font(cell.fontAttributes, wide: cell.width == 2)
        return glyph(font: font, text: cell.text, foreground: foreground)
    }

    /// Evicts old pages from an atlas that could not fit its last glyph.
    /// Returns true when an atlas did so. The frame that overflowed drew
    /// those glyphs blank, so it is worth drawing again.
    func evict() -> Bool {
        var evicted = false
        if maskNeedsEviction {
            maskNeedsEviction = !performEviction(
                cache: maskCache, map: &maskMap)
            evicted = !maskNeedsEviction
            if evicted { asciiMap.removeAll() }
        }
        if colorNeedsEviction {
            colorNeedsEviction = !performEviction(
                cache: colorCache, map: &colorMap)
            evicted = evicted || !colorNeedsEviction
        }
        return evicted
    }

    private func performEviction<Key: Hashable>(
        cache: GlyphTextureCache, map: inout [Key: CachedGlyph]
    ) -> Bool {
        guard let evicted = cache.evict(preserve: evictPreserve) else {
            return false
        }

        if evicted == 0 {
            if evictPreserve == 0 { map.removeAll() }
            return true
        }

        let shift = Int16(evicted)
        var newMap: [Key: CachedGlyph] = [:]
        newMap.reserveCapacity(map.count)
        for (key, value) in map where value.rect.texture_origin.z >= shift {
            var rect = value.rect
            rect.texture_origin.z -= shift
            newMap[key] = CachedGlyph(rect: rect, format: value.format)
        }
        map = newMap
        return true
    }
}
