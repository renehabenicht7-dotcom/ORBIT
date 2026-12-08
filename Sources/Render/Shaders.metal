#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; float2 uv; };

// Full-screen triangle.
vertex VOut fullscreen_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

struct YUVParams {
    float3x3 matrix;   // YCbCr -> RGB
    float3 offset;     // subtracted before the matrix
    float3 scale;      // range expansion
    float4 chroma;     // xy: added to the uv of the chroma sample (siting correction), z: 1 = luma-guided
                       // upsampling, w: 1 / luma difference at which a neighbour stops counting
};

// One of the four chroma texels around the pixel, for the luma-guided upsample: its chroma times its weight in
// xy, the weight in z. `texel` is its index, `bilinear` its bilinear weight, `y` the pixel's own luma.
static float3 guided_chroma(texture2d<float> yTex, texture2d<float> uvTex, float2 texel, float2 size,
                            float bilinear, float y, float4 chroma) {
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    // Past the border the texel is the border one, as clamp-to-edge filtering has it.
    float2 centre = (clamp(texel, float2(0.0), size - 1.0) + 0.5) / size;
    // The luma where this chroma sample was taken: its own position with the siting correction undone. For
    // Left siting that is the middle of luma column 2j, halfway between rows 2j and 2j+1, so the bilinear
    // fetch gives the mean of the two luma pixels the sample sits between.
    float d = (yTex.sample(linear, centre - chroma.xy).r - y) * chroma.w;
    // The small constant keeps the sum from vanishing where no neighbour's luma is close (a line one pixel
    // wide): there the weights are all equally tiny and the result is the bilinear one again.
    float w = bilinear * (exp(-d * d) + 1e-3);
    return float3(uvTex.sample(nearest, centre).rg * w, w);
}

// NV12 / 420f / 420v / x420 -> RGB at source resolution.
// Chroma siting: a bilinear fetch assumes chroma texel j sits in the middle of luma columns 2j and 2j+1
// (x = 2j+1 in luma pixels, where luma column i has its centre at i+0.5). H.264's default "Left" siting
// puts it on luma column 2j instead (x = 2j+0.5), so the texture holds the chroma of a point half a luma
// pixel to the left of where the sampler thinks it is. Reading the chroma for position x therefore means
// sampling half a luma pixel (a quarter of a chroma texel) further right: p.chroma.x = +0.25 / chroma width.
// Without it the colour sits half a luma pixel right of its luma. Vertically Left is centred: no offset.
//
// Luma-guided upsampling (p.chroma.z): chroma has half the resolution of luma, and bilinear filtering
// spreads the colour of one side of an edge half a chroma texel into the other: a red letter gets a red
// fringe, a white one a tint of the background. The luma has the edge at full resolution, so each of the
// four chroma texels the bilinear fetch would blend gets its bilinear weight times how close the luma at its
// own position is to this pixel's luma (a joint bilateral filter). Texels from the far side of an edge drop
// out; where the luma is flat the factors are equal and the result is the bilinear one. Same four texels and
// the same siting correction as the plain fetch; four more luma taps and an exp each.
fragment float4 nv12_fragment(VOut in [[stage_in]],
                              texture2d<float> yTex [[texture(0)]],
                              texture2d<float> uvTex [[texture(1)]],
                              constant YUVParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = yTex.sample(s, in.uv).r;
    float2 uv;
    if (p.chroma.z < 0.5) {
        uv = uvTex.sample(s, in.uv + p.chroma.xy).rg;
    } else {
        float2 size = float2(uvTex.get_width(), uvTex.get_height());
        float2 st = (in.uv + p.chroma.xy) * size - 0.5;
        float2 i = floor(st), f = st - i;
        float3 sum = guided_chroma(yTex, uvTex, i, size, (1.0 - f.x) * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 0), size, f.x * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(0, 1), size, (1.0 - f.x) * f.y, y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 1), size, f.x * f.y, y, p.chroma);
        uv = sum.xy / sum.z;
    }
    float3 ycc = (float3(y, uv) - p.offset) * p.scale;
    return float4(saturate(p.matrix * ycc), 1.0);
}

fragment float4 orbit_cleanvision_nv12_fragment(VOut in [[stage_in]],
                              texture2d<float> yTex [[texture(0)]],
                              texture2d<float> uvTex [[texture(1)]],
                              texture2d<float> correction [[texture(2)]],
                              constant YUVParams &p [[buffer(0)]],
                              constant float &strength [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = yTex.sample(s, in.uv).r;
    float2 uv;
    if (p.chroma.z < 0.5) {
        uv = uvTex.sample(s, in.uv + p.chroma.xy).rg;
    } else {
        float2 size = float2(uvTex.get_width(), uvTex.get_height());
        float2 st = (in.uv + p.chroma.xy) * size - 0.5;
        float2 i = floor(st), f = st - i;
        float3 sum = guided_chroma(yTex, uvTex, i, size, (1.0 - f.x) * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 0), size, f.x * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(0, 1), size, (1.0 - f.x) * f.y, y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 1), size, f.x * f.y, y, p.chroma);
        uv = sum.xy / sum.z;
    }
    float3 ycc = (float3(y, uv) - p.offset) * p.scale;
    // Bounded same-frame luma residual, attenuated on high-contrast edges to protect HUD/text.
    float edge = max(abs(dfdx(ycc.x)), abs(dfdy(ycc.x)));
    float gate = 1.0f - smoothstep(0.018f, 0.075f, edge);
    float delta = clamp(correction.sample(s, in.uv).r, -4.0f/255.0f, 4.0f/255.0f);
    ycc.x = saturate(ycc.x + delta * clamp(strength, 0.0f, 0.35f) * gate);
    return float4(saturate(p.matrix * ycc), 1.0);
}

// I420 (three planes) fallback.
fragment float4 i420_fragment(VOut in [[stage_in]],
                              texture2d<float> yTex [[texture(0)]],
                              texture2d<float> uTex [[texture(1)]],
                              texture2d<float> vTex [[texture(2)]],
                              constant YUVParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 ycc = (float3(yTex.sample(s, in.uv).r, uTex.sample(s, in.uv).r, vTex.sample(s, in.uv).r) - p.offset) * p.scale;
    return float4(saturate(p.matrix * ycc), 1.0);
}

// Spatial Fill analysis: the frame's luma at 256 px wide (`SpatialFillEngine.swift`), a box filter over the
// footprint of each output pixel from a 4 × 4 grid of bilinear taps.
fragment float4 spatial_fill_analysis_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 foot = float2(1.0 / 256.0, 1.0 / (256.0 * float(tex.get_height()) / float(tex.get_width())));
    float sum = 0.0;
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 o = (float2(i, j) + 0.5) / 4.0 - 0.5;
            sum += dot(tex.sample(s, in.uv + o * foot).rgb, float3(0.2126, 0.7152, 0.0722));
        }
    }
    return float4(sum / 16.0, 0, 0, 1);
}

// Spatial Fill, alternative analysis (`SpatialFillAltAnalysis.swift`): each analysis pixel is the mean of four
// bilinear taps a quarter of an analysis pixel either side of its centre, into a float target. `p.mode.x`: 0 = the
// source is a luma plane (expanded by `p.mode.y` black level and `p.mode.z` scale), 1 = RGB (Rec. 709 luma,
// compressed with x / (1 + x)). `p.texel.xy`: one analysis pixel in uv.
struct AltDownscaleParams { float4 mode; float4 texel; };

fragment float4 spatial_fill_alt_downscale_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                                                    constant AltDownscaleParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float sum = 0.0;
    for (int k = 0; k < 4; k++) {
        float2 o = float2((k & 1) ? 0.25 : -0.25, (k & 2) ? 0.25 : -0.25) * p.texel.xy;
        float4 c = tex.sample(s, in.uv + o);
        float l;
        if (p.mode.x < 0.5) {
            l = saturate((c.r - p.mode.y) * p.mode.z);
        } else {
            l = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
            l = l / (1.0 + l);
        }
        sum += l;
    }
    return float4(sum * 0.25, 0, 0, 1);
}

// Per 8 × 8 cell of the analysis image, one threadgroup: the mean gradient |dx| + |dy| (each pixel against its
// right and lower neighbours, clamped at the image edge), the change of the cell's mean luma since the last frame
// (`previous`, negative: no last frame, no change), and the mean luma. `previous` is updated for the next frame.
kernel void spatial_fill_cell_features(texture2d<float, access::read> luma [[texture(0)]],
                                       device float4 *cells [[buffer(0)]],
                                       device float *previous [[buffer(1)]],
                                       uint2 tid [[thread_position_in_threadgroup]],
                                       uint2 cell [[threadgroup_position_in_grid]],
                                       uint2 cellsPerGrid [[threadgroups_per_grid]]) {
    threadgroup float grad[64];
    threadgroup float lum[64];
    uint w = luma.get_width(), h = luma.get_height();
    uint2 pos = cell * 8 + tid;
    uint2 right = uint2(min(pos.x + 1, w - 1), pos.y), down = uint2(pos.x, min(pos.y + 1, h - 1));
    float v = luma.read(pos).r;
    uint i = tid.y * 8 + tid.x;
    grad[i] = abs(luma.read(right).r - v) + abs(luma.read(down).r - v);
    lum[i] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 32; stride > 0; stride >>= 1) {   // tree reduction
        if (i < stride) { grad[i] += grad[i + stride]; lum[i] += lum[i + stride]; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (i == 0) {
        uint c = cell.y * cellsPerGrid.x + cell.x;
        float mean = lum[0] / 64.0;
        float prev = previous[c];
        cells[c] = float4(grad[0] / 64.0, prev < 0.0 ? 0.0 : abs(mean - prev), mean, 0.0);
        previous[c] = mean;
    }
}

// Quarter-size box downsample (four bilinear taps cover a 4×4 block). First step of the ambient chain.
fragment float4 downsample_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 t = 1.0 / float2(tex.get_width(), tex.get_height());
    return (tex.sample(s, in.uv + t * float2(-1, -1)) + tex.sample(s, in.uv + t * float2(1, -1)) +
            tex.sample(s, in.uv + t * float2(-1, 1)) + tex.sample(s, in.uv + t * float2(1, 1))) * 0.25;
}

struct AmbientParams {
    float4 blend;      // x: weight of the new frame (1 = replace)
};

// Tiny copy of the frame (trilinear from the mip chain), alpha-blended over the previous one so the
// glow in the bars follows the picture smoothly instead of flickering with it.
fragment float4 ambient_fragment(VOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 constant AmbientParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, p.blend.x);
}

struct PresentParams {
    float4 uv;         // xy: scale, zw: offset — maps drawable uv -> content uv
    float4 deband;     // xy: sampling radius in content uv, z: threshold (0 = off), w: grain amplitude
    float4 edr;        // x: peak (1 = no expansion), y: knee (linear), z: frame seed, w: 1 = linear extended-sRGB output
    float4 ambient;    // x: 1 = fill the bars, y: brightness at the picture edge, z: falloff length in picture heights, w: saturation
    float4 sharpen;    // x: strongest negative lobe (0 = off, 0.2 = maximum), y: 1 = bounded fine-detail luma path, zw: unused
};

static float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// Bicubic B-spline read of one mip level of the ambient texture (four bilinear taps cover the 4×4 texels).
// Plain bilinear magnification of a texture this small shows its texel grid as diamonds; the B-spline is
// smooth everywhere and is itself a blur about one texel wide.
static float3 ambient_sample(texture2d<float> t, float2 uv, float lod) {
    constexpr sampler s(filter::linear, mip_filter::nearest, address::clamp_to_edge);
    float2 size = float2(t.get_width(uint(lod)), t.get_height(uint(lod)));
    float2 st = uv * size - 0.5;
    float2 i = floor(st), f = st - i;
    float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0, w1 = (4.0 - 6.0 * f * f + 3.0 * f * f * f) / 6.0;
    float2 w2 = (1.0 + 3.0 * f + 3.0 * f * f - 3.0 * f * f * f) / 6.0, w3 = f * f * f / 6.0;
    float2 g0 = w0 + w1, g1 = w2 + w3;
    float2 p0 = (i - 0.5 + w1 / g0) / size, p1 = (i + 1.5 + w3 / g1) / size;
    return (t.sample(s, float2(p0.x, p0.y), level(lod)).rgb * g0.x + t.sample(s, float2(p1.x, p0.y), level(lod)).rgb * g1.x) * g0.y +
           (t.sample(s, float2(p0.x, p1.y), level(lod)).rgb * g0.x + t.sample(s, float2(p1.x, p1.y), level(lod)).rgb * g1.x) * g1.y;
}

static float3 srgb_to_linear(float3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(0.04045, c));
}

// Draw the (upscaled) frame into the drawable with letterbox / zoom / stretch, or the Spatial Fill warp.
// The frame comes in with 10 bits a channel; the SDR drawable has 8, and this is the one place it is rounded.
// Optional steps, in order: contrast-adaptive sharpening, debanding (smooths 8-bit steps in flat gradients
// and dithers the result), then SDR→EDR expansion (highlights above the knee are stretched into the display's
// HDR headroom). Sharpening and debanding both read the untouched texture, so neither sees the other's output:
// the deband test compares the unsharpened centre, and where it calls the area a flat gradient the smoothed
// value replaces the sharpened one (a sharpened band edge would be a more visible band, and could push the
// pixel over the threshold). The grain is added last, so it is never sharpened. All of it happens on the
// gamma-encoded picture, before the EDR path converts to linear.
//
// Spatial Fill (experimental, `SpatialFill.swift`): `present_spatial_fill_fragment` is the same pass with the
// picture filling the whole drawable and its horizontal position taken from a lookup table: the screen's x
// (0…1, after the `uv` mapping) is looked up in `warp.nodes`, linearly between nodes, the same way
// `SpatialFillLUT.sourceX` does it. A separate entry point rather than a function constant, so the plain pass
// can still be made with `makeFunction(name:)`.
struct SpatialFillWarp {
    float4 info;          // x: node count (2…257), y: 1 = HUD table in use, z: 1 = vertical (the tables map
                          // screen height to picture height, the row weights go across the width)
    float nodes[257];     // output x → picture x, never decreasing
    float hudNodes[257];  // the same for the HUD rows (`SpatialFillMapping`)
    float rows[64];       // weight of the HUD table per row band, top to bottom
};

static float spatial_fill_lookup(constant float *nodes, float count, float u) {
    float n = count - 1.0;
    float t = saturate(u) * n;
    int i = min(int(t), int(n) - 1);
    return mix(nodes[i], nodes[i + 1], t - float(i));
}

// Picture x for screen x `u` on picture row `v`: the main table, blended with the HUD table in HUD rows.
static float spatial_fill_x(constant SpatialFillWarp &w, float u, float v) {
    float x = spatial_fill_lookup(w.nodes, w.info.x, u);
    if (w.info.y < 0.5) return x;
    float t = clamp(saturate(v) * 64.0 - 0.5, 0.0, 63.0);
    int i = min(int(t), 62);
    float weight = mix(w.rows[i], w.rows[i + 1], t - float(i));
    return weight > 0.0 ? mix(x, spatial_fill_lookup(w.hudNodes, w.info.x, u), weight) : x;
}

// The last step of every present pass: the gamma-encoded colour as the drawable wants it (SDR as it is, or
// linear with the highlights expanded into the display's headroom).
static float4 present_output(float3 c, constant PresentParams &p) {
    if (p.edr.w > 0.5) {
        float3 lin = srgb_to_linear(c);
        if (p.edr.x > 1.0) {
            // Driven by the brightest channel so saturated highlights expand too; t² keeps the onset smooth.
            float m = max(lin.r, max(lin.g, lin.b));
            float t = saturate((m - p.edr.y) / (1.0 - p.edr.y));
            lin *= 1.0 + (p.edr.x - 1.0) * t * t;
        }
        return float4(lin, 1.0);
    }
    return float4(c, 1.0);
}

// BEGIN FINE DETAIL POLICY (scalar portion also exercised by the CPU fixture)
static float fine_detail_delta(float centre, float mean, float lo, float hi, float lobe) {
    // Do not sharpen tiny differences typical of flat gradients and quantization. Clamp to the
    // observed local range rather than using black/white clipping to hide an overshoot.
    float gate = smoothstep(2.0f / 255.0f, 9.0f / 255.0f, hi - lo);
    float gain = min(lobe * 14.0f, 0.70f) * gate;
    float delta = clamp((centre - mean) * gain, -6.0f / 255.0f, 6.0f / 255.0f);
    return clamp(delta, lo - centre, hi - centre);
}
// END FINE DETAIL POLICY

// ORBIT MLP v1: trained on procedural textures/edges with blur, noise and JPEG degradation.
// Five existing luma samples, 5 -> 8 ReLU -> 1 residual; no added texture reads.
static float orbit_neural_delta(float y, float yn, float yd, float yl, float yr, float strength) {
    float lo = min(y, min(min(yn, yd), min(yl, yr)));
    float hi = max(y, max(max(yn, yd), max(yl, yr)));
    float m = (yn + yd + yl + yr) * 0.25f;
    float4 f = float4(y - 0.5f, (m-y)*4.0f, (lo-y)*4.0f, (hi-y)*4.0f);
    float f4 = abs(abs(yn-yd)-abs(yl-yr))*4.0f;
    float v = 0.019526113f;
    v += 0.566785693f * max(0.0f, dot(f, float4(-0.363696218f, -0.339967847f, 0.246698350f, -0.284654737f)) + f4 * 0.085104086f + 0.195267320f);
    v += 0.209523797f * max(0.0f, dot(f, float4(-0.250777602f, -0.161738947f, 0.174366370f, -0.433725148f)) + f4 * -0.148574769f + 0.136439905f);
    v += -0.822839320f * max(0.0f, dot(f, float4(-0.066394135f, 1.016712785f, 0.947396994f, 0.228815675f)) + f4 * 0.055940095f + 0.305975646f);
    v += 0.333691001f * max(0.0f, dot(f, float4(0.302504778f, 0.782743096f, 0.126663849f, 0.175662160f)) + f4 * 0.154405698f + 0.311481208f);
    v += -0.264653832f * max(0.0f, dot(f, float4(-0.422043175f, 0.708032250f, 0.059711091f, 0.471596450f)) + f4 * 0.119077928f + 0.103730984f);
    v += -0.448534399f * max(0.0f, dot(f, float4(-0.372844934f, 1.273596525f, 0.229709402f, 0.350941062f)) + f4 * 0.031677138f + 0.154527783f);
    v += 1.178237438f * max(0.0f, dot(f, float4(-0.089404084f, 1.640522122f, 0.422061056f, 0.758269370f)) + f4 * -0.073063307f + -0.320480108f);
    v += 0.333305269f * max(0.0f, dot(f, float4(-0.082869522f, 0.060800038f, 0.326930732f, -0.173529401f)) + f4 * 0.123612322f + 0.283886284f);
    float delta = clamp(v / 16.0f, -6.0f/255.0f, 6.0f/255.0f) * saturate(strength);
    return clamp(delta, lo-y, hi-y);
}

kernel void orbit_neural_probe(device float *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float y = float(i % 251u) / 250.0f;
    out[i] = orbit_neural_delta(y, saturate(y+0.02f), saturate(y-0.01f), saturate(y+0.04f), saturate(y-0.03f), 1.0f);
}

static float4 present(VOut in, texture2d<float> tex, texture2d<float> ambientTex, constant PresentParams &p,
                      constant SpatialFillWarp *warp) {
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    float2 uv = in.uv * p.uv.xy + p.uv.zw;
    if (warp) {
        if (warp->info.z > 0.5) uv.y = spatial_fill_x(*warp, uv.y, uv.x);
        else uv.x = spatial_fill_x(*warp, uv.x, uv.y);
    }
    bool bar = any(uv < 0.0) || any(uv > 1.0);
    if (bar && p.ambient.x < 0.5) return float4(0, 0, 0, 1);
    float3 c;

    if (bar) {
        // Edge glow: the bar takes the colour of the picture edge next to it, blurred until no shape survives
        // (a HUD at the edge becomes a patch of colour, not a reflection), and fades to black with the distance
        // from the picture, like light spilling from it. The distance is in picture heights, not a share of the
        // bar, so a thin bar, a pillar and one tall bar below a top-anchored picture all fall off the same way.
        float2 d = max(max(-uv, uv - 1.0), 0.0);                   // distance past the edge, content uv
        float dist = length(d * float2(float(tex.get_width()) / float(tex.get_height()), 1.0));
        float2 m = clamp(uv, 0.02, 0.98);                          // nearest point of the picture, just inside it
        // Further out the colour comes from a coarser level, so it spreads along the edge as it travels.
        float coarse = float(min(2u, ambientTex.get_num_mip_levels() - 1u));
        c = mix(ambient_sample(ambientTex, m, 0.0), ambient_sample(ambientTex, m, coarse), saturate(dist / p.ambient.z));
        float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
        c = mix(float3(luma), c, p.ambient.w) * p.ambient.y * exp(-dist / p.ambient.z);
        // Dither: a dim blurred gradient bands badly in an 8-bit drawable.
        c = saturate(c + (hash12(in.pos.xy + p.edr.z + 71.0) - 0.5) * p.deband.w);
    } else {
        c = tex.sample(s, uv).rgb;
    }
    float3 raw = c;

    if (!bar && p.sharpen.x > 0.0) {
        // Cross of neighbours one texel of the sampled texture away (the upscaled one when MetalFX ran).
        // The negative lobe is scaled by how much room the local min/max leave before clipping, relative to
        // the local max: strong edges, which are sharp already and would ring, get little; soft detail gets
        // the most. Outside the picture the sampler returns black, so the outermost pixels are left alone.
        float2 t = 1.0 / float2(tex.get_width(), tex.get_height());
        float3 n = tex.sample(s, uv - float2(0, t.y)).rgb, d = tex.sample(s, uv + float2(0, t.y)).rgb;
        float3 l = tex.sample(s, uv - float2(t.x, 0)).rgb, r = tex.sample(s, uv + float2(t.x, 0)).rgb;
        if (p.sharpen.y > 0.5) {
            // Same five texture samples as the standard filter. Apply one luminance change to RGB
            // rather than sharpening channels independently. Leave the picture border untouched.
            if (all(uv >= t) && all(uv <= 1.0 - t)) {
                const float3 luma = float3(0.2126, 0.7152, 0.0722);
                float y = dot(c, luma), yn = dot(n, luma), yd = dot(d, luma);
                float yl = dot(l, luma), yr = dot(r, luma);
                float lo = min(y, min(min(yn, yd), min(yl, yr)));
                float hi = max(y, max(max(yn, yd), max(yl, yr)));
                // Reuse existing samples: in the fine detail profile, avoid crossing a
                // strong directional edge when estimating the local background. This
                // is a bounded spatial heuristic, not learned texture reconstruction.
                float vertical = abs(yn - yd);
                float horizontal = abs(yl - yr);
                float balance = (horizontal + 2.0f / 255.0f) /
                                (vertical + horizontal + 4.0f / 255.0f);
                float directionalMean = mix((yl + yr) * 0.5f, (yn + yd) * 0.5f, balance);
                float crossMean = (yn + yd + yl + yr) * 0.25f;
                float edgeWeight = smoothstep(4.0f / 255.0f, 20.0f / 255.0f, abs(vertical - horizontal));
                float mean = mix(crossMean, directionalMean, 0.65f * edgeWeight);
                float delta = p.sharpen.y >= 1.5f
                    ? orbit_neural_delta(y, yn, yd, yl, yr, p.sharpen.y >= 2.5f ? 1.0f : 0.5f)
                    : fine_detail_delta(y, mean, lo, hi, p.sharpen.x);
                // Keep channels in gamut without channel-specific clipping that would create colour shifts.
                c += float3(clamp(delta, -min(c.r, min(c.g, c.b)), 1.0 - max(c.r, max(c.g, c.b))));
            }
        } else {
            float3 mn = min(c, min(min(n, d), min(l, r)));
            float3 mx = max(c, max(max(n, d), max(l, r)));
            float3 w = -p.sharpen.x * sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
            c = saturate((c + (n + d + l + r) * w) / (1.0 + 4.0 * w));
        }
    }

    if (!bar && p.deband.z > 0.0) {
        // Four taps on a randomly rotated cross; where they agree with the centre to within the threshold the
        // area is a flat gradient, so use their average. Real edges and texture exceed the threshold and are kept.
        float2 seed = in.pos.xy + p.edr.z;
        float dist = hash12(seed) * 0.75 + 0.25;
        float ang = hash12(seed + 17.0) * 6.2831853;
        float2 o = float2(cos(ang), sin(ang)) * dist * p.deband.xy;
        float2 q = float2(-sin(ang), cos(ang)) * dist * p.deband.xy;
        float3 a = tex.sample(s, uv + o).rgb, b = tex.sample(s, uv - o).rgb;
        float3 e = tex.sample(s, uv + q).rgb, f = tex.sample(s, uv - q).rgb;
        float3 avg = (a + b + e + f) * 0.25;
        if (p.sharpen.y > 0.5) {
            // Do not mistake opposite sides of a detailed edge for a flat gradient
            // merely because their average resembles its centre. No extra samples.
            float3 lo = min(raw, min(min(a, b), min(e, f)));
            float3 hi = max(raw, max(max(a, b), max(e, f)));
            float3 range = hi - lo;
            float maxRange = max(range.r, max(range.g, range.b));
            float3 diff = abs(raw - avg);
            float maxDiff = max(diff.r, max(diff.g, diff.b));
            float flatness = (1.0f - smoothstep(p.deband.z, 3.0f * p.deband.z, maxRange)) *
                             (1.0f - smoothstep(0.5f * p.deband.z, p.deband.z, maxDiff));
            c = mix(c, avg, 0.65f * flatness);
        } else {
            float3 keep = step(float3(p.deband.z), abs(raw - avg));
            c = mix(avg, c, keep);
        }
        c = saturate(c + (hash12(seed + 71.0) - 0.5) * p.deband.w);
    }

    return present_output(c, p);
}

fragment float4 present_fragment(VOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 texture2d<float> ambientTex [[texture(1)]],
                                 constant PresentParams &p [[buffer(0)]]) {
    return present(in, tex, ambientTex, p, nullptr);
}

fragment float4 present_spatial_fill_fragment(VOut in [[stage_in]],
                                              texture2d<float> tex [[texture(0)]],
                                              texture2d<float> ambientTex [[texture(1)]],
                                              constant PresentParams &p [[buffer(0)]],
                                              constant SpatialFillWarp &warp [[buffer(1)]]) {
    return present(in, tex, ambientTex, p, &warp);
}

// Spatial Fill, generated bars (`SpatialFillGenerated.swift`): a network paints the bars beside a picture that
// keeps its true shape. Positions along the filled axis are in the picture's extent along it: 0…1 is the picture.
struct GeneratedBars {
    float4 layout;    // x: length of a bar, y: what a tile covers, z: 1 = bars above and below, w: the picture's aspect
    float4 origins;   // x: where tile 0 starts, y: tile 1, z: number of tiles (1 or 2), w: the tiles' size in pixels
    float4 look;      // x: blur radius per distance from the picture, y: dimming at the outer end, z: coarsest mip level, w: fade length
};

// The HUD boxes kept out of what the network is given (`GeneratedBarsHUDMask`).
struct GeneratedBarsHUD {
    float4 info;      // x: number of boxes, y: 1 = masked in tile 0, z: in tile 1
    float4 boxes[8];  // x0, y0, x1, y1, share of the picture, already grown
};

// What the network is given, the tiles one below the other: each pixel the mean of a 4 × 4 grid of bilinear taps
// over its footprint in the picture, with alpha 1; where its centre is in a bar or in a masked HUD box, zero with
// alpha 0 (the mask). `SpatialFillGeneratedReference.tiles` is the same on the CPU.
fragment float4 spatial_fill_tiles_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                                            constant GeneratedBars &g [[buffer(0)]],
                                            constant GeneratedBarsHUD &hud [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = in.uv.y * g.origins.z;
    int k = min(int(y), int(g.origins.z) - 1);
    float2 t = float2(in.uv.x, y - float(k));
    bool vertical = g.layout.z > 0.5;
    float along = vertical ? t.y : t.x, cross = vertical ? t.x : t.y;
    float pos = (k == 0 ? g.origins.x : g.origins.y) + along * g.layout.y;
    if (pos < 0.0 || pos > 1.0) return float4(0.0);
    if ((k == 0 ? hud.info.y : hud.info.z) > 0.5) {
        float2 at = vertical ? float2(cross, pos) : float2(pos, cross);
        for (int i = 0; i < min(int(hud.info.x), 8); i++) {
            if (all(at >= hud.boxes[i].xy) && all(at <= hud.boxes[i].zw)) return float4(0.0);
        }
    }
    float2 foot = float2(g.layout.y, 1.0) / g.origins.w;
    float3 sum = float3(0.0);
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 o = (float2(i, j) + 0.5) / 4.0 - 0.5;
            float a = pos + o.x * foot.x, c = cross + o.y * foot.y;
            sum += tex.sample(s, vertical ? float2(c, a) : float2(a, c)).rgb;
        }
    }
    return float4(sum / 16.0, 1.0);
}

// The colour of a bar pixel at content position `uv`: the filled tile, read from a coarser mip level the further
// the pixel is from the picture, and dimmed towards the outer end. `GeneratedBarsLook` has the same arithmetic.
static float3 generated_bar(texture2d<float> tex, texture2d_array<float> tiles, constant GeneratedBars &g, float2 uv) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    bool vertical = g.layout.z > 0.5;
    float along = vertical ? uv.y : uv.x, cross = saturate(vertical ? uv.x : uv.y);
    int k = (g.origins.z > 1.5 && along > 0.5) ? 1 : 0;
    float t = (along - (k == 0 ? g.origins.x : g.origins.y)) / g.layout.y;
    float alongHeights = vertical ? 1.0 : g.layout.w, crossHeights = vertical ? g.layout.w : 1.0;
    float dist = max(max(-along, along - 1.0), 0.0) * alongHeights;
    float lod = clamp(log2(max(g.look.x * dist, 1e-9) * g.origins.w / crossHeights), 0.0, g.look.z);
    float3 c = tiles.sample(s, vertical ? float2(cross, t) : float2(t, cross), uint(k), level(lod)).rgb;
    float b = saturate(dist / max(g.layout.x * alongHeights, 1e-9));
    // The way in: from the picture itself, mirrored at its edge, to the network's paint.
    float m = along < 0.0 ? -along : 2.0 - along;
    float3 mirrored = tex.sample(s, vertical ? float2(cross, m) : float2(m, cross), level(0.0)).rgb;
    float w = smoothstep(0.0, max(min(g.look.w, 0.5 * g.layout.x * alongHeights), 1e-9), dist);
    return mix(mirrored, c, w) * (1.0 - g.look.y * b * b * (3.0 - 2.0 * b));
}

fragment float4 present_generated_fragment(VOut in [[stage_in]],
                                           texture2d<float> tex [[texture(0)]],
                                           texture2d<float> ambientTex [[texture(1)]],
                                           texture2d_array<float> tiles [[texture(2)]],
                                           constant PresentParams &p [[buffer(0)]],
                                           constant GeneratedBars &g [[buffer(2)]]) {
    float2 uv = in.uv * p.uv.xy + p.uv.zw;
    if (any(uv < 0.0) || any(uv > 1.0)) {
        float3 c = generated_bar(tex, tiles, g, uv);
        // Dither: a blurred gradient bands in an 8-bit drawable.
        c = saturate(c + (hash12(in.pos.xy + p.edr.z + 71.0) - 0.5) * p.deband.w);
        return present_output(c, p);
    }
    return present(in, tex, ambientTex, p, nullptr);
}

// MARK: Frame generation (FrameGenerator.swift)

struct FrameGenCopyParams {
    float4 rect;       // xy: origin, zw: size of the part of the source to copy, in its uv
};

// One plane of a picture (luma or interleaved chroma), or a part of it, scaled to the target: cuts a tile out
// of a decoded frame. The values are copied as they are, whatever range they are in.
fragment float4 framegen_copy_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                                       constant FrameGenCopyParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return tex.sample(s, p.rect.xy + in.uv * p.rect.zw);
}

struct FrameGenComposeParams {
    float4 rect[4];    // where each tile lies in the output: xy origin, zw size, in uv
    float4 feather;    // xy: per axis, the distance from a tile's inner edge at which its weight starts,
                       // zw: 1 / the distance over which it then rises to 1
    float4 count;      // x: number of tiles
};

static float framegen_weight(float2 uv, float4 rect, float4 feather) {
    float2 local = (uv - rect.xy) / rect.zw;
    if (any(local < 0.0) || any(local > 1.0)) return 0.0;
    // Distance to the nearest edge of the tile, in output uv. Never quite 0, so that where only one tile
    // covers a pixel (the picture's own border included) the weights still normalise to it.
    float2 d = min(local, 1.0 - local) * rect.zw;
    float2 w = clamp((d - feather.xy) * feather.zw, 1e-4, 1.0);
    return w.x * w.y;
}

// The generated picture put back together from its tiles: where two overlap, a cross-fade that leaves out
// the outermost pixels of each, which the interpolator had the least to go on for.
fragment float4 framegen_compose_fragment(VOut in [[stage_in]],
                                          texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],
                                          texture2d<float> t2 [[texture(2)]], texture2d<float> t3 [[texture(3)]],
                                          constant FrameGenComposeParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    int n = int(p.count.x);
    float4 sum = float4(0.0);
    float total = 0.0;
    for (int i = 0; i < n; i++) {
        float w = framegen_weight(in.uv, p.rect[i], p.feather);
        if (w <= 0.0) continue;
        float2 uv = (in.uv - p.rect[i].xy) / p.rect[i].zw;
        float4 c = i == 0 ? t0.sample(s, uv) : i == 1 ? t1.sample(s, uv) : i == 2 ? t2.sample(s, uv) : t3.sample(s, uv);
        sum += c * w;
        total += w;
    }
    return total > 0.0 ? sum / total : t0.sample(s, in.uv);
}

// BEGIN ORBIT MOTION LAB. Offline only; no live renderer resources or resolution changes.
// A vector maps a block in A to its best matching position in B. z is confidence.
kernel void orbit_motion_match(texture2d<float, access::read> a [[texture(0)]],
                               texture2d<float, access::read> b [[texture(1)]],
                               device float4 *vectors [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    uint w=a.get_width(), h=a.get_height(), cols=(w+7)/8, rows=(h+7)/8;
    if(gid.x>=cols || gid.y>=rows) return;
    uint idx=gid.y*cols+gid.x; vectors[idx]=float4(0);
    int2 origin=int2(gid)*8;
    // Exclude edge blocks: all candidates must have the same valid support.
    if(any(origin<6) || origin.x+7+6>=int(w) || origin.y+7+6>=int(h)) return;
    float sample[16]; float lo=1.0f, hi=0.0f;
    for(int y=0;y<4;y++) for(int x=0;x<4;x++) {
        float v=a.read(uint2(origin+int2(x*2+1,y*2+1))).r;
        sample[y*4+x]=v; lo=min(lo,v); hi=max(hi,v);
    }
    if(hi-lo<0.06f) return; // textureless / ambiguous
    float best=1e9f, second=1e9f; int2 delta=int2(0);
    for(int dy=-6;dy<=6;dy++) for(int dx=-6;dx<=6;dx++) {
        float cost=0;
        for(int y=0;y<4;y++) for(int x=0;x<4;x++)
            cost+=abs(sample[y*4+x]-b.read(uint2(origin+int2(x*2+1+dx,y*2+1+dy))).r);
        cost*=0.0625f;
        if(cost<best) { second=best; best=cost; delta=int2(dx,dy); }
        else if(cost<second) second=cost;
    }
    // Reject cuts, poor matches, repeated patterns, and saturated search boundary.
    float margin=second-best;
    if(best>0.065f || margin<0.009f || any(abs(delta)>=6)) return;
    vectors[idx]=float4(float2(delta),min(1.0f,margin/0.04f),best);
}
kernel void orbit_motion_midpoint(texture2d<float, access::sample> a [[texture(0)]],
                                  texture2d<float, access::sample> b [[texture(1)]],
                                  texture2d<float, access::write> out [[texture(2)]],
                                  device const float4 *forward [[buffer(0)]],
                                  device const float4 *backward [[buffer(1)]],
                                  constant uint &protectHUD [[buffer(2)]],
                                  uint2 gid [[thread_position_in_grid]]) {
    uint w=out.get_width(), h=out.get_height(), cols=(w+7)/8, rows=(h+7)/8;
    if(gid.x>=w || gid.y>=h) return;
    constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_edge);
    float2 pos=float2(gid)+0.5f;
    float4 f=forward[(gid.y/8)*cols+gid.x/8];
    int2 other=clamp(int2(floor((pos+f.xy)/8.0f)),int2(0),int2(int(cols)-1,int(rows)-1));
    float4 r=backward[uint(other.y)*cols+uint(other.x)];
    float v=b.sample(s,pos).r;
    // Conservative screen-space exclusion, not semantic HUD detection. Copy B exactly in
    // likely corner-overlay regions; use confidence/photometric gating everywhere else.
    float2 uv=pos/float2(w,h);
    bool hud=protectHUD!=0 && ((uv.x<0.30f && uv.y>0.70f) ||
                              (uv.x>0.70f && uv.y<0.23f) ||
                              (uv.x<0.30f && uv.y<0.20f) ||
                              (uv.x>0.72f && uv.y>0.77f));
    // Consistency and photometric check: no blind blend of occlusions or scene cuts.
    if(!hud && f.z>0 && r.z>0 && length(f.xy+r.xy)<=1.5f) {
        float va=a.sample(s,pos-f.xy*0.5f).r, vb=b.sample(s,pos+f.xy*0.5f).r;
        if(abs(va-vb)<0.075f) v=(va+vb)*0.5f;
    }
    out.write(float4(v,0,0,1),gid);
}
// END ORBIT MOTION LAB
