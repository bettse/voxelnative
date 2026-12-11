import Foundation
import Metal
import LuantiKit

/// Thread-safe drop-box for the streamed world mesh. The background mesher posts
/// raw vertex/index arrays; this builds the Metal buffers ON THAT background
/// thread (MTLDevice is thread-safe) so the render thread only swaps pointers.
/// Building buffers inside the render loop used to hitch frames.
///
/// The world is kept PER MAPBLOCK: a dig/place re-meshes only the handful
/// of touched blocks and posts them as a delta, instead of re-concatenating and
/// re-uploading every loaded block's geometry into one giant buffer on every
/// edit. The renderer keeps its own block->buffers dict and draws one indexed
/// call per block per pass.
final class MeshHandoff {
    typealias IndexRange = (buffer: MTLBuffer, offset: Int, count: Int, type: MTLIndexType)
    /// The liquid stream: its vertices start `vertexOffset` bytes into the
    /// block's one buffer, its indices are an IndexRange in the same buffer.
    typealias LiquidRange = (vertexOffset: Int, range: IndexRange, bytes: Int)
    // One block's GPU geometry: the opaque vertices with the solid and cutout
    // index streams packed after them in the SAME buffer, plus an optional
    // liquid mesh. Any field may be nil (an all-air or all-solid-interior block
    // has no faces of that kind). One buffer per block instead of three: a
    // headset trace showed ~2,600 small Metal buffers holding 87 MB of driver
    // memory for 46 MB of meshes.
    struct BlockGPU {
        let opaqueVerts: MTLBuffer?
        // 16-bit indices when the block has <= 65536 vertices (nearly always):
        // half the index bytes the GPU reads every frame.
        let solid: IndexRange?
        let cutout: IndexRange?
        // Liquid vertices and indices live in the SAME buffer after the cutout
        // indices: a separate pair of MTLBuffers cost two 16 KB pages per
        // puddle (10-15 MB of rounding on the headset).
        let liquid: LiquidRange?
    }
    // One block's raw geometry as the mesher produced it (CPU side); built into
    // a BlockGPU here on the background queue.
    struct BlockRaw {
        var ov: [Float]; var solid: [UInt32]; var cutout: [UInt32]
        var lv: [Float]; var li: [UInt32]
    }
    // A batch of changes for the renderer to fold into its block dict. `reset`
    // means "drop every block first" (the atlas grew, so every block was
    // re-meshed against new layer indices). `atlas` non-nil only when it grew,
    // so mesh + atlas swap in the same frame.
    struct Delta {
        var changed: [SIMD3<Int>: BlockGPU] = [:]
        var removed: Set<SIMD3<Int>> = []
        var reset = false
        var atlas: MTLTexture? = nil      // 16px layers (TextureAtlas.layers)
        var atlasBig: MTLTexture? = nil   // 64px layers (TextureAtlas.bigLayers)
        var animated: [TextureAtlas.AnimLayer] = []
        var hasOpaque = false   // any changed block carries solid/cutout geometry (world-ready gate)
    }

    /// Set once by the renderer at init; the mesher needs it to build buffers.
    private let deviceLock = NSLock()
    private var _device: MTLDevice?
    var device: MTLDevice? {
        get { deviceLock.lock(); defer { deviceLock.unlock() }; return _device }
        set { deviceLock.lock(); _device = newValue; deviceLock.unlock() }
    }

    private let lock = NSLock()
    private var pending = Delta()
    private var hasPending = false

    /// Bytes per world vertex on the GPU (WorldVertex in Shaders.metal).
    static let worldVertexStride = 20
    /// Block-local positions quantised to 1/512 node with a 16-node offset
    /// (range -16..112), so a nodebox or mesh node that pokes past its block
    /// still fits and every node-aligned coordinate is exact (no cracks
    /// between neighbouring blocks).
    static let positionScale: Float = 512, positionOffset: Float = 16

    /// The mesher's 9-float vertices (x,y,z, u,v, layer, shade, light, tint)
    /// packed to 20 bytes each: position as three UInt16 fixed-point
    /// block-local coordinates, uv half2, layer UInt16, shade half, then the
    /// day and night light in 1/16-bank steps (a byte each) and the tint as
    /// RGB565. The world meshes are the biggest thing in memory, so every
    /// byte of the vertex counts. The light needs both bytes:
    /// smooth light is a 16-bit value (WorldMesher.packSmoothLight), and
    /// clamping it to one byte read as full daylight, so caves never got dark.
    static func packWorld(_ f: [Float]) -> [UInt8] {
        let n = f.count / 9
        var out = [UInt8](repeating: 0, count: n * worldVertexStride)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            @inline(__always) func q(_ v: Float) -> UInt16 { UInt16(clamping: Int(((v + positionOffset) * positionScale).rounded())) }
            for i in 0..<n {
                let s = i * 9, d = base + i * worldVertexStride
                d.storeBytes(of: q(f[s]), toByteOffset: 0, as: UInt16.self)
                d.storeBytes(of: q(f[s + 1]), toByteOffset: 2, as: UInt16.self)
                d.storeBytes(of: q(f[s + 2]), toByteOffset: 4, as: UInt16.self)
                d.storeBytes(of: Float16(f[s + 3]), toByteOffset: 6, as: Float16.self)
                d.storeBytes(of: Float16(f[s + 4]), toByteOffset: 8, as: Float16.self)
                d.storeBytes(of: UInt16(clamping: Int(f[s + 5].rounded())), toByteOffset: 10, as: UInt16.self)
                d.storeBytes(of: Float16(f[s + 6]), toByteOffset: 12, as: Float16.self)
                let (day, night) = lightBytes(f[s + 7])
                d.storeBytes(of: day, toByteOffset: 14, as: UInt8.self)
                d.storeBytes(of: night, toByteOffset: 15, as: UInt8.self)
                d.storeBytes(of: tint565(f[s + 8]), toByteOffset: 16, as: UInt16.self)
            }
        }
        return out
    }

    /// A vertex light value as day and night banks of curved brightness
    /// (0...255, WorldMesher.packSmoothLight). Two formats come in: a node's
    /// param1 byte (day + night*16, whole light levels), run through the light
    /// curve here, or, from 1024, smooth light (day + night*256) already curved.
    static func lightBytes(_ v: Float) -> (UInt8, UInt8) {
        let p = max(0, Int(v.rounded()))
        if p >= 1024 {
            let q = p - 1024
            return (UInt8(clamping: q & 0xFF), UInt8(clamping: q >> 8))
        }
        let t = WorldMesher.lightCurveTable
        return (UInt8(clamping: Int((t[p & 0x0F] * 255).rounded())), UInt8(clamping: Int((t[(p >> 4) & 0x0F] * 255).rounded())))
    }

    /// A packed tint (r + g*256 + b*65536) as RGB565: white stays exact.
    static func tint565(_ v: Float) -> UInt16 {
        let t = max(0, min(16777215, Int(v.rounded())))
        let r = t & 0xFF, g = (t >> 8) & 0xFF, b = (t >> 16) & 0xFF
        return UInt16((r * 31 + 127) / 255) | UInt16((g * 63 + 127) / 255) << 5 | UInt16((b * 31 + 127) / 255) << 11
    }

    // The node texture array is kept and grown in place: the atlas is
    // append-only, so a rebuild usually just adds layers, and re-creating a
    // ~1400-slice array and re-uploading every slice (~23 MB) per generation
    // stalled the mesher queue behind it. Existing slices are re-uploaded only
    // when their pixels changed, detected by buffer identity: the atlas seeds
    // each build from the previous layer arrays (copy-on-write shares storage),
    // and `uploadedLayers` retains those arrays, so an unchanged layer still has
    // the same base address and a changed one had to be copied to a new one.
    // A changed slice is patched while the renderer may still be sampling the
    // old bytes; that's a one-frame tear on a tile that just got its real
    // texture, which beats a full re-upload every generation.
    // One per atlas array: the 16px pixel-art layers and the 64px ones.
    private final class AtlasArray {
        let edge: Int, name: String
        var tex: MTLTexture?
        var uploadedLayers: [[UInt8]] = []
        init(edge: Int, name: String) { self.edge = edge; self.name = name }
    }
    private let smallAtlas = AtlasArray(edge: TextureAtlas.smallTile, name: "node atlas")
    private let bigAtlas = AtlasArray(edge: TextureAtlas.tile, name: "big atlas")
    private static let atlasHeadroom = 64

    /// Build (or grow) one node texture array from raw layers (sRGB), on the
    /// mesher thread. Returns the texture to post; nil if nothing to draw.
    private func makeAtlas(_ device: MTLDevice, _ layersIn: [[UInt8]], _ arr: AtlasArray) -> MTLTexture? {
        guard !layersIn.isEmpty else { return nil }
        // 2048 slices is the hard cap; a longer array aborts inside Metal.
        // Truncate (later tiles draw as whatever slice the sampler clamps to)
        // rather than take the whole app down.
        var layers = layersIn
        if layers.count > WorldSession.maxTextureLayers {
            print("[tex] node atlas has \(layers.count) layers, truncating to \(WorldSession.maxTextureLayers)"); fflush(stdout)
            layers.removeLast(layers.count - WorldSession.maxTextureLayers)
        }
        let edge = arr.edge, need = edge * edge * 4
        var tex: MTLTexture
        var reused = false
        if let t = arr.tex, t.arrayLength >= layers.count {
            tex = t; reused = true
        } else {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = .rgba8Unorm_srgb
            d.width = edge; d.height = edge
            d.arrayLength = min(WorldSession.maxTextureLayers,
                                (layers.count + Self.atlasHeadroom - 1) / Self.atlasHeadroom * Self.atlasHeadroom + Self.atlasHeadroom)
            d.mipmapLevelCount = TileMips.levelCount(edge: edge)   // trilinear minification (see worldSampler)
            d.usage = .shaderRead
            guard let t = device.makeTexture(descriptor: d) else { return nil }
            tex = t
            arr.uploadedLayers.removeAll(keepingCapacity: true)
        }
        @inline(__always) func sameStorage(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            a.count == b.count && a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in pa.baseAddress == pb.baseAddress } }
        }
        var uploaded = 0
        for (i, px) in layers.enumerated() where px.count == need {
            if reused, i < arr.uploadedLayers.count, sameStorage(arr.uploadedLayers[i], px) { continue }
            TileMips.upload(tex, slice: i, px: px, edge: edge)
            uploaded += 1
        }
        print("[tex] \(arr.name) \(reused ? "grown" : "created") \(layers.count)/\(tex.arrayLength) slices, uploaded \(uploaded)"); fflush(stdout)
        arr.tex = tex
        arr.uploadedLayers = layers
        return tex
    }

    /// Called on the mesher's background queue. Builds one GPU buffer set per
    /// changed block and coalesces into the pending delta (so two remeshes
    /// between two renders don't lose the first's changes). `atlasLayers` non-nil
    /// only when the atlas grew. Returns false if no device yet (keep dirty).
    @discardableResult
    func postDelta(changed: [SIMD3<Int>: BlockRaw], removed: [SIMD3<Int>], reset: Bool,
                   atlasLayers: (small: [[UInt8]], big: [[UInt8]])? = nil, animated: [TextureAtlas.AnimLayer] = []) -> Bool {
        guard let device = device else { return false }
        var built: [SIMD3<Int>: BlockGPU] = [:]
        built.reserveCapacity(changed.count)
        var anyOpaque = false
        for (bp, r) in changed {
            let hasLiquid = !r.lv.isEmpty && !r.li.isEmpty
            guard !r.ov.isEmpty || hasLiquid else {
                built[bp] = BlockGPU(opaqueVerts: nil, solid: nil, cutout: nil, liquid: nil); continue
            }
            // One buffer: [opaque verts][solid idx][cutout idx][liquid verts][liquid idx].
            let packed = Self.packWorld(r.ov)
            let wide = r.ov.count / 9 > 65536
            let isz = wide ? 4 : 2
            let lpacked = hasLiquid ? Self.packWorld(r.lv) : []
            let lwide = r.lv.count / 9 > 65536
            let lisz = lwide ? 4 : 2
            // Index offsets 4-byte aligned (Metal's rule for index buffer offsets).
            let solidAt = (packed.count + 3) & ~3
            let cutoutAt = (solidAt + r.solid.count * isz + 3) & ~3
            let lvertsAt = (cutoutAt + r.cutout.count * isz + 3) & ~3
            let lidxAt = (lvertsAt + lpacked.count + 3) & ~3
            let total = hasLiquid ? lidxAt + r.li.count * lisz : cutoutAt + r.cutout.count * isz
            guard let buf = device.makeBuffer(length: max(total, 4), options: [.storageModeShared]) else { continue }
            let base = buf.contents()
            packed.withUnsafeBytes { if $0.count > 0 { _ = memcpy(base, $0.baseAddress!, $0.count) } }
            func put(_ a: [UInt32], at off: Int, wide: Bool) -> IndexRange? {
                guard !a.isEmpty else { return nil }
                if wide {
                    a.withUnsafeBytes { _ = memcpy(base + off, $0.baseAddress!, $0.count) }
                } else {
                    let p = (base + off).bindMemory(to: UInt16.self, capacity: a.count)
                    for (i, v) in a.enumerated() { p[i] = UInt16(truncatingIfNeeded: v) }
                }
                return (buf, off, a.count, wide ? .uint32 : .uint16)
            }
            let solid = put(r.solid, at: solidAt, wide: wide), cutout = put(r.cutout, at: cutoutAt, wide: wide)
            if solid != nil || cutout != nil { anyOpaque = true }
            var liquid: LiquidRange? = nil
            if hasLiquid {
                lpacked.withUnsafeBytes { _ = memcpy(base + lvertsAt, $0.baseAddress!, $0.count) }
                if let lr = put(r.li, at: lidxAt, wide: lwide) { liquid = (lvertsAt, lr, total - lvertsAt) }
            }
            built[bp] = BlockGPU(opaqueVerts: buf, solid: solid, cutout: cutout, liquid: liquid)
        }
        let a = atlasLayers.flatMap { makeAtlas(device, $0.small, smallAtlas) }
        let ab = atlasLayers.flatMap { makeAtlas(device, $0.big, bigAtlas) }
        lock.lock()
        if reset { pending = Delta(); pending.reset = true }
        for bp in removed { pending.changed[bp] = nil; if !pending.reset { pending.removed.insert(bp) } }
        for (bp, g) in built { pending.changed[bp] = g; pending.removed.remove(bp) }
        if anyOpaque { pending.hasOpaque = true }
        if let a = a { pending.atlas = a; pending.animated = animated }
        if let ab = ab { pending.atlasBig = ab }
        hasPending = true
        lock.unlock()
        return true
    }

    func take() -> Delta? {
        lock.lock(); defer { lock.unlock() }
        guard hasPending else { return nil }
        let p = pending; pending = Delta(); hasPending = false; return p
    }

    /// The renderer is gone (the immersive space closed): forget the device so
    /// postDelta stops building GPU buffers nobody will take (the session keeps
    /// streaming and remeshing in the launcher, and a whole second world mesh
    /// piled up here, ~50-70 MB, exactly while the headset was short of
    /// memory), and drop what was already waiting. A new renderer sets the
    /// device again and the session reposts everything for it.
    func rendererGone() {
        device = nil
        lock.lock(); pending = Delta(); hasPending = false; lock.unlock()
    }
}

/// Mip chain for one premultiplied RGBA node tile (64 -> 32 -> ... -> 1),
/// built on the CPU so a slice can be uploaded level by level and the atlas
/// keeps its append-only, grow-in-place upload path (no blit encoder, no
/// generateMipmaps over the whole array each time it grows).
enum TileMips {
    static func levelCount(edge: Int) -> Int { Int(log2(Double(edge))) + 1 }

    /// The top-left `to` x `to` corner of a `from` x `from` RGBA image when
    /// everything outside it is clear (a small icon placed at its own size),
    /// else nil.
    static func corner(_ px: [UInt8], from: Int, to: Int) -> [UInt8]? {
        guard to <= from, px.count == from * from * 4 else { return nil }
        return px.withUnsafeBytes { raw -> [UInt8]? in
            let w = raw.bindMemory(to: UInt32.self)
            for y in 0..<from { for x in (y < to ? to : 0)..<from where w[y * from + x] != 0 { return nil } }
            var out = [UInt32](repeating: 0, count: to * to)
            for y in 0..<to { for x in 0..<to { out[y * to + x] = w[y * from + x] } }
            return out.withUnsafeBytes { Array($0) }
        }
    }

    /// The `to` x `to` image a `from` x `from` RGBA image is a nearest blow-up
    /// of (every k x k cell one colour), or nil when it has finer detail.
    static func compact(_ px: [UInt8], from: Int, to: Int) -> [UInt8]? {
        let k = from / to
        guard k >= 1, px.count == from * from * 4 else { return nil }
        return px.withUnsafeBytes { raw -> [UInt8]? in
            let w = raw.bindMemory(to: UInt32.self)
            var out = [UInt32](repeating: 0, count: to * to)
            for sy in 0..<to { for sx in 0..<to {
                let c = w[(sy * k) * from + sx * k]
                for dy in 0..<k {
                    let row = (sy * k + dy) * from + sx * k
                    for dx in 0..<k where w[row + dx] != c { return nil }
                }
                out[sy * to + sx] = c
            } }
            return out.withUnsafeBytes { Array($0) }
        }
    }

    /// Levels 1..n for a `edge` x `edge` tile (level 0 is `px` itself).
    /// Premultiplied colour averages correctly with a plain box filter. For
    /// cutout tiles (leaves, plants: some texels above the 0.5 alpha test,
    /// some below) each level is rescaled so the same FRACTION of texels
    /// passes the test as at level 0, or foliage thins to nothing a few
    /// nodes out. rgb scales with alpha so the un-premultiplied colour the
    /// shader sees is unchanged.
    static func chain(_ px: [UInt8], edge: Int) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var cur = px, e = edge
        var cover0 = 0
        for i in stride(from: 3, to: px.count, by: 4) where px[i] >= 128 { cover0 += 1 }
        let coverage = Double(cover0) / Double(edge * edge)
        let preserve = coverage > 0 && coverage < 1
        while e > 1 {
            let ne = e / 2
            var next = [UInt8](repeating: 0, count: ne * ne * 4)
            for y in 0..<ne {
                for x in 0..<ne {
                    let a = ((2 * y) * e + 2 * x) * 4, b = a + 4, c = a + e * 4, d = c + 4
                    let o = (y * ne + x) * 4
                    for k in 0..<4 {
                        next[o + k] = UInt8((Int(cur[a + k]) + Int(cur[b + k]) + Int(cur[c + k]) + Int(cur[d + k]) + 2) / 4)
                    }
                }
            }
            if preserve {
                // Smallest scale in [1, 4] that restores the level-0 coverage
                // (bisection over 6 steps: the tile is at most 32x32 here).
                let want = Int((coverage * Double(ne * ne)).rounded())
                func passing(_ scale: Double) -> Int {
                    var n = 0
                    for i in stride(from: 3, to: next.count, by: 4) where Double(next[i]) * scale >= 128 { n += 1 }
                    return n
                }
                if passing(1) < want {
                    var lo = 1.0, hi = 4.0
                    for _ in 0..<6 {
                        let mid = (lo + hi) / 2
                        if passing(mid) >= want { hi = mid } else { lo = mid }
                    }
                    for i in 0..<next.count { next[i] = UInt8(min(255, Double(next[i]) * hi)) }
                }
            }
            out.append(next)
            cur = next; e = ne
        }
        return out
    }

    /// Upload level 0 plus its chain into one slice of a 2D array texture.
    static func upload(_ tex: MTLTexture, slice: Int, px: [UInt8], edge: Int) {
        var e = edge
        px.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, e, e), mipmapLevel: 0, slice: slice, withBytes: base,
                        bytesPerRow: e * 4, bytesPerImage: e * e * 4)
        }
        guard tex.mipmapLevelCount > 1 else { return }
        for (l, mip) in chain(px, edge: edge).enumerated() {
            e /= 2
            mip.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.replace(region: MTLRegionMake2D(0, 0, e, e), mipmapLevel: l + 1, slice: slice, withBytes: base,
                            bytesPerRow: e * 4, bytesPerImage: e * e * 4)
            }
        }
    }
}
