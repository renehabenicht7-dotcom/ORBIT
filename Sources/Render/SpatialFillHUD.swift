import Foundation

// HUD detection for Spatial Fill. A HUD element is drawn in screen space: it stays put, with sharp edges,
// while the game world behind and around it moves. So the evidence for a cell of the screen being HUD only
// builds up on frames where the rest of the picture moves; on a still shot there is no way to tell a HUD from
// static scenery, and the evidence is simply held. Cells need about a second of evidence to count, and lose it
// again in half a second of change; animated parts of a HUD (a blinking marker) are covered by growing each
// confirmed region by one cell.
//
// The result is a set of boxes (share of the picture), and from them what the warp needs: in the rows a box
// covers, how much of the picture from each edge must keep its true shape, anchored to the screen edge.
//
// Foundation only: the harness compiles it too.

struct SpatialFillHUDParams: Equatable {
    var cols = 32, rows = 18
    /// A cell is still when its mean absolute change per frame is below this; the frame moves when its mean
    /// change is above `frameMotion` (above compression noise).
    var cellStill: Float = 0.02
    var frameMotion: Float = 0.018
    /// Mean Sobel magnitude a cell needs to count as having edges (text, icons, outlines).
    var cellEdges: Float = 0.35
    /// Only cells this close to the screen edges count: share of the width / height.
    var borderX: Double = 0.32, borderY: Double = 0.25
    /// Seconds of evidence to confirm a cell, seconds of change to release it, thresholds on that 0…1 confidence.
    var confirmSeconds = 1.0, releaseSeconds = 0.5
    var confirmAt = 0.6, releaseAt = 0.2
    /// More than this share of the border cells confirmed means something else (a menu, a still frame): no HUD.
    var maxCoverage = 0.45
    /// The same tests for the alternative analysis's per-cell features (`SpatialFillAltAnalysis`): mean |dx| + |dy|
    /// for edges, the change of the cell's mean luma for stillness, and the mean of that change over all cells
    /// for "the picture moves".
    var altCellEdges: Float = 0.12
    var altCellStill: Float = 0.004
    var altFrameMotion: Float = 0.0022
}

/// A HUD box, share of the picture (0…1).
struct HUDBox: Equatable { var x0, y0, x1, y1: Double }

final class SpatialFillHUD {
    let params: SpatialFillHUDParams
    private var confidence: [Double]
    private var confirmed: [Bool]
    private var cols: Int, rows: Int
    private var previous: LumaImage?
    private(set) var boxes: [HUDBox] = []

    init(params: SpatialFillHUDParams = SpatialFillHUDParams()) {
        self.params = params
        cols = params.cols; rows = params.rows
        confidence = [Double](repeating: 0, count: params.cols * params.rows)
        confirmed = [Bool](repeating: false, count: params.cols * params.rows)
    }

    /// The alternative analysis: one feature per cell of a `cols` × `rows` grid (it follows the analysis image).
    @discardableResult
    func update(cells: [SpatialFillCellFeature], cols c: Int, rows r: Int, dt: Double) -> [HUDBox] {
        guard c * r == cells.count, dt > 0 else { return boxes }
        if c != cols || r != rows {
            cols = c; rows = r
            confidence = [Double](repeating: 0, count: c * r); confirmed = [Bool](repeating: false, count: c * r)
        }
        let p = params
        let motion = cells.reduce(Float(0)) { $0 + $1.y } / Float(cells.count)
        evidence(still: cells.map { $0.y < p.altCellStill }, edgy: cells.map { $0.x > p.altCellEdges },
                 moving: motion > p.altFrameMotion, dt: dt)
        return boxes
    }

    func reset() {
        confidence = confidence.map { _ in 0 }; confirmed = confirmed.map { _ in false }
        previous = nil; boxes = []
    }

    /// One analysed frame, `dt` seconds after the last. `gradient`: its `sobelMagnitude()` if already computed.
    /// Returns the current boxes.
    @discardableResult
    func update(_ luma: LumaImage, dt: Double, gradient: [Float]? = nil) -> [HUDBox] {
        defer { previous = luma }
        guard let prev = previous, prev.width == luma.width, prev.height == luma.height, dt > 0 else { return boxes }
        let p = params, w = luma.width, h = luma.height
        // A picture on its side (vertical fill) gets the grid on its side too, so cells stay about square.
        let gc = w >= h ? p.cols : p.rows, gr = w >= h ? p.rows : p.cols
        let sobel = gradient ?? luma.sobelMagnitude()
        var change = [Float](repeating: 0, count: gc * gr), edges = change, counts = change
        var frameChange: Float = 0
        let colOf = (0..<w).map { min($0 * gc / w, gc - 1) }
        luma.pixels.withUnsafeBufferPointer { a in prev.pixels.withUnsafeBufferPointer { b in sobel.withUnsafeBufferPointer { g in
            for y in 0..<h {
                let base = min(y * gr / h, gr - 1) * gc, row = y * w
                for x in 0..<w {
                    let c = base + colOf[x], d = abs(a[row + x] - b[row + x])
                    change[c] += d; frameChange += d; counts[c] += 1; edges[c] += g[row + x]
                }
            }
        } } }
        frameChange /= Float(w * h)
        if cols != gc || rows != gr {
            cols = gc; rows = gr
            confidence = [Double](repeating: 0, count: cols * rows); confirmed = [Bool](repeating: false, count: cols * rows)
        }
        evidence(still: (0..<change.count).map { change[$0] / counts[$0] < p.cellStill },
                 edgy: (0..<edges.count).map { edges[$0] / counts[$0] > p.cellEdges },
                 moving: frameChange > p.frameMotion, dt: dt)
        return boxes
    }

    /// Evidence only while the picture moves: border cells that stay still with edges gain it, cells that
    /// change lose it; hysteresis between `confirmAt` and `releaseAt`. Then the boxes.
    private func evidence(still: [Bool], edgy: [Bool], moving: Bool, dt: Double) {
        let p = params
        if moving {
            for c in 0..<confidence.count {
                let ux = (Double(c % cols) + 0.5) / Double(cols), uy = (Double(c / cols) + 0.5) / Double(rows)
                let border = ux < p.borderX || ux > 1 - p.borderX || uy < p.borderY || uy > 1 - p.borderY
                if border && still[c] && edgy[c] { confidence[c] = min(confidence[c] + dt / p.confirmSeconds, 1) }
                else if !still[c] { confidence[c] = max(confidence[c] - dt / p.releaseSeconds, 0) }
                if confidence[c] >= p.confirmAt { confirmed[c] = true }
                if confidence[c] <= p.releaseAt { confirmed[c] = false }
            }
        }
        boxes = Self.boxes(confirmed, cols: cols, rows: rows, maxCoverage: p.maxCoverage, border: (p.borderX, p.borderY))
    }

    /// Connected regions of confirmed cells (8-neighbour), grown by one cell, as boxes. Single cells don't count.
    static func boxes(_ on: [Bool], cols: Int, rows: Int, maxCoverage: Double, border: (Double, Double)) -> [HUDBox] {
        var borderCells = 0, onCells = 0
        for c in 0..<on.count {
            let ux = (Double(c % cols) + 0.5) / Double(cols), uy = (Double(c / cols) + 0.5) / Double(rows)
            if ux < border.0 || ux > 1 - border.0 || uy < border.1 || uy > 1 - border.1 { borderCells += 1; if on[c] { onCells += 1 } }
        }
        guard borderCells > 0, Double(onCells) / Double(borderCells) <= maxCoverage else { return [] }
        var seen = [Bool](repeating: false, count: on.count)
        var out: [HUDBox] = []
        for start in 0..<on.count where on[start] && !seen[start] {
            var stack = [start], cells = 0
            var minX = cols, minY = rows, maxX = -1, maxY = -1
            seen[start] = true
            while let c = stack.popLast() {
                cells += 1
                let x = c % cols, y = c / cols
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for dy in -1...1 { for dx in -1...1 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < cols, ny >= 0, ny < rows else { continue }
                    let n = ny * cols + nx
                    if on[n] && !seen[n] { seen[n] = true; stack.append(n) }
                } }
            }
            guard cells >= 2 else { continue }
            out.append(HUDBox(x0: Double(max(minX - 1, 0)) / Double(cols), y0: Double(max(minY - 1, 0)) / Double(rows),
                              x1: Double(min(maxX + 2, cols)) / Double(cols), y1: Double(min(maxY + 2, rows)) / Double(rows)))
        }
        return Array(out.prefix(8))
    }

    /// What the warp needs from the boxes: how much of the picture's width to keep rigid from the left and the
    /// right edge (boxes in the left / right half), and per row band (`rowCount` bands over the height) whether
    /// it holds HUD. Boxes across the middle are left out: the middle keeps its shape anyway.
    static func protection(_ boxes: [HUDBox], rowCount: Int = 64) -> (left: Double, right: Double, rows: [Float]) {
        var left = 0.0, right = 0.0
        var rows = [Float](repeating: 0, count: rowCount)
        for b in boxes {
            let mid = (b.x0 + b.x1) / 2
            if b.x1 <= 0.5 || mid < 0.35 { left = max(left, b.x1) }
            else if b.x0 >= 0.5 || mid > 0.65 { right = max(right, 1 - b.x0) }
            else { continue }
            let r0 = Int(floor(b.y0 * Double(rowCount))), r1 = Int(ceil(b.y1 * Double(rowCount)))
            for r in max(r0, 0)..<min(r1, rowCount) { rows[r] = 1 }
        }
        // Soft edges: the HUD rows' table differs most from the main one at the sides, and switching between them
        // shears the picture there; spread the switch over about 10 % of the height outside the HUD rows
        // (smoothstep), so the shear is gentle. Inside the HUD rows the weight stays 1.
        let reach = max(1, rowCount / 10)
        var soft = rows
        for r in 0..<rowCount where rows[r] < 1 {
            var m: Float = 0
            for d in 1...reach {
                for k in [r - d, r + d] where k >= 0 && k < rowCount && rows[k] >= 1 {
                    let t = 1 - Float(d) / Float(reach + 1)
                    m = max(m, t * t * (3 - 2 * t))
                }
            }
            soft[r] = m
        }
        return (left, right, soft)
    }
}

/// Extra limits for copying parts of real frames over a synthetic frame. If the detector
/// returns large or numerous regions (menus, or unconfirmed scenery), apply no mask.
enum TurboHUDMask {
    static func select(_ boxes: [HUDBox]) -> [HUDBox] {
        let eligible = boxes.filter { b in
            let w = b.x1 - b.x0, h = b.y1 - b.y0
            let nearEdge = b.x0 <= 0.18 || b.x1 >= 0.82 || b.y0 <= 0.15 || b.y1 >= 0.85
            return b.x0 >= 0 && b.y0 >= 0 && b.x1 <= 1 && b.y1 <= 1 && nearEdge &&
                   w >= 0.02 && h >= 0.02 && w <= 0.32 && h <= 0.35 && w * h <= 0.08
        }
        let area = eligible.reduce(0.0) { $0 + ($1.x1 - $1.x0) * ($1.y1 - $1.y0) }
        guard !eligible.isEmpty, eligible.count == boxes.count, eligible.count <= 3, area <= 0.12 else { return [] }
        return eligible
    }

    static func usesPrevious(at phase: Float) -> Bool { phase < 0.5 }
}
