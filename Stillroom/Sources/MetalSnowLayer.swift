import AppKit
import Metal
import QuartzCore

/// Draws the falling flakes and clumps on the GPU so the CPU does not repaint them.
/// Positions still come from SnowSimulation; only the drawing moves here.
/// Turn off with `defaults write local.stillroom.app stillroom.metalSnow -bool false`.
final class MetalSnowLayer: CAMetalLayer {
    private struct Dot {
        var center: SIMD2<Float>
        var radius: SIMD2<Float>
        var color: SIMD4<Float>
    }

    // Each dot is one instanced quad; the fragment shader rounds it off and softens the edge.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Dot { float2 center; float2 radius; float4 color; };
    struct Out { float4 position [[position]]; float2 local; float4 color; float soft; };
    vertex Out dotVertex(uint v [[vertex_id]], uint i [[instance_id]],
                         const device Dot *dots [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
        const float2 corners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        Dot d = dots[i];
        Out o;
        float2 p = d.center + corners[v] * d.radius;
        o.position = float4(p / size * 2 - 1, 0, 1);
        o.local = corners[v];
        o.color = d.color;
        o.soft = 1 / max(1.0, min(d.radius.x, d.radius.y) * 2);
        return o;
    }
    fragment float4 dotFragment(Out in [[stage_in]]) {
        float alpha = in.color.a * (1 - smoothstep(1 - in.soft, 1.0, length(in.local)));
        return float4(in.color.rgb * alpha, alpha);
    }
    """

    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var dots: [Dot] = []

    override init() {
        super.init()
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "dotVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "dotFragment")
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        self.device = device
        pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        queue = device.makeCommandQueue()
        pixelFormat = .bgra8Unorm
        isOpaque = false
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { nil }

    var isReady: Bool { pipeline != nil && queue != nil }

    func draw(flakes: [SnowSimulation.Flake], clumps: [SnowSimulation.Flake], size: CGSize, scale: CGFloat) {
        guard let pipeline, let queue, size.width > 0, size.height > 0 else { return }
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        if drawableSize != pixels { drawableSize = pixels }

        dots.removeAll(keepingCapacity: true)
        for flake in flakes {
            let radius = Float(flake.radius)
            dots.append(Dot(center: SIMD2(Float(flake.position.x), Float(flake.position.y)),
                            radius: SIMD2(radius, radius), color: SIMD4(1, 1, 1, 0.84)))
        }
        for clump in clumps {
            let radius = Float(clump.radius)
            // Same flattened shape as the CoreGraphics path: y - r up to y + 0.45 r.
            dots.append(Dot(center: SIMD2(Float(clump.position.x), Float(clump.position.y) - radius * 0.275),
                            radius: SIMD2(radius, radius * 0.725), color: SIMD4(0.86, 0.94, 1, 0.94)))
        }

        guard let drawable = nextDrawable(), let commands = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if !dots.isEmpty, let buffer = device?.makeBuffer(bytes: dots, length: MemoryLayout<Dot>.stride * dots.count) {
            var points = SIMD2(Float(size.width), Float(size.height))
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&points, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: dots.count)
        }
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }
}
