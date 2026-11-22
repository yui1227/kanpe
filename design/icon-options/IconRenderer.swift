// Kanpe 圖示產生器（CoreGraphics / AppKit 程式繪製，可重現）
//
// 編譯：swiftc -O IconRenderer.swift -o /tmp/icon-renderer
// 用法：
//   icon-renderer render <方案 1|2|3> <像素尺寸> <輸出.png>
//   icon-renderer compare <輸出.png>        # 三方案並排 + 32px / 16px 縮小版
//
// 所有圖形以 1024×1024 座標系（y 軸向上）描述，再依輸出尺寸縮放成向量重繪，
// 所以小尺寸不是點陣縮小，而是直接以該尺寸重新繪製。
// 底板依 macOS Big Sur 圖示格線：824×824 的 squircle 置中（四周留 100px），帶淡淡陰影。

import AppKit
import CoreText

// MARK: - 共用工具

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// 超橢圓（近似 Apple continuous corner 的 squircle）
func squirclePath(_ r: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let p = CGMutablePath()
    let cx = r.midX, cy = r.midY, a = r.width / 2, b = r.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = cy + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

func linearGradient(_ ctx: CGContext, clip: CGPath, colors: [CGColor], from: CGPoint, to: CGPoint) {
    ctx.saveGState()
    ctx.addPath(clip); ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func radialGlow(_ ctx: CGContext, clip: CGPath, center: CGPoint, radius: CGFloat, color: CGColor) {
    ctx.saveGState()
    ctx.addPath(clip); ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                       colors: [color, color.copy(alpha: 0)!] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    ctx.restoreGState()
}

/// 把單一字形轉成路徑，並以「實際字形外框」置中於 center（不是用 font metrics）
func glyphPath(_ s: String, font fontName: String, size: CGFloat, center: CGPoint) -> CGPath {
    let font = CTFontCreateWithName(fontName as CFString, size, nil)
    let attr = NSAttributedString(string: s, attributes: [.init(kCTFontAttributeName as String): font])
    let line = CTLineCreateWithAttributedString(attr)
    let path = CGMutablePath()
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let n = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: n)
        var pos = [CGPoint](repeating: .zero, count: n)
        CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: n), &pos)
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        for i in 0..<n {
            if let gp = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                path.addPath(gp, transform: CGAffineTransform(translationX: pos[i].x, y: pos[i].y))
            }
        }
    }
    let bb = path.boundingBoxOfPath
    var t = CGAffineTransform(translationX: center.x - bb.midX, y: center.y - bb.midY)
    return path.copy(using: &t)!
}

func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) {
    ctx.addPath(path); ctx.setFillColor(color); ctx.fillPath()
}

func withShadow(_ ctx: CGContext, offsetY: CGFloat, blur: CGFloat, color: CGColor, _ body: () -> Void) {
    // 注意：CG 的陰影參數是裝置座標，不受 CTM 影響，所以要依目前縮放比例換算
    let k = ctx.ctm.a
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: offsetY * k), blur: blur * k, color: color)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    body()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
let platePath = squirclePath(plate)

/// macOS 標準底板陰影 + 底板本體 + 頂部微弱高光
func drawPlate(_ ctx: CGContext, colors: [CGColor]) {
    withShadow(ctx, offsetY: -10, blur: 24, color: rgb(0x000000, 0.30)) {
        fill(ctx, platePath, colors[0])
    }
    linearGradient(ctx, clip: platePath, colors: colors, from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))
    // 頂部柔光
    linearGradient(ctx, clip: platePath, colors: [rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0)],
                   from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 560))
    // 內緣細線，增加質感
    ctx.saveGState()
    ctx.addPath(platePath); ctx.clip()
    ctx.addPath(platePath); ctx.setStrokeColor(rgb(0xFFFFFF, 0.12)); ctx.setLineWidth(6); ctx.strokePath()
    ctx.restoreGState()
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// MARK: - 方案 1：取景框（框選 → 讀出文字）

func drawOption1(_ ctx: CGContext) {
    drawPlate(ctx, colors: [rgb(0x2A3A8F), rgb(0x141A45)])
    radialGlow(ctx, clip: platePath, center: CGPoint(x: 512, y: 500), radius: 380, color: rgb(0x4FD8FF, 0.28))

    // 取景框四角
    let box = CGRect(x: 232, y: 232, width: 560, height: 560)
    let arm: CGFloat = 150
    let corners = CGMutablePath()
    // 左上
    corners.move(to: CGPoint(x: box.minX, y: box.maxY - arm)); corners.addLine(to: CGPoint(x: box.minX, y: box.maxY)); corners.addLine(to: CGPoint(x: box.minX + arm, y: box.maxY))
    // 右上
    corners.move(to: CGPoint(x: box.maxX - arm, y: box.maxY)); corners.addLine(to: CGPoint(x: box.maxX, y: box.maxY)); corners.addLine(to: CGPoint(x: box.maxX, y: box.maxY - arm))
    // 右下
    corners.move(to: CGPoint(x: box.maxX, y: box.minY + arm)); corners.addLine(to: CGPoint(x: box.maxX, y: box.minY)); corners.addLine(to: CGPoint(x: box.maxX - arm, y: box.minY))
    // 左下
    corners.move(to: CGPoint(x: box.minX + arm, y: box.minY)); corners.addLine(to: CGPoint(x: box.minX, y: box.minY)); corners.addLine(to: CGPoint(x: box.minX, y: box.minY + arm))
    withShadow(ctx, offsetY: -6, blur: 14, color: rgb(0x000000, 0.35)) {
        ctx.addPath(corners)
        ctx.setStrokeColor(rgb(0xFFC93C)); ctx.setLineWidth(52); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.strokePath()
    }

    // 中央「文」
    let glyph = glyphPath("文", font: "PingFangTC-Semibold", size: 400, center: CGPoint(x: 512, y: 512))
    withShadow(ctx, offsetY: -8, blur: 18, color: rgb(0x000000, 0.35)) {
        fill(ctx, glyph, rgb(0xFFFFFF))
    }

    // 掃描線（青色發光）
    let scanY: CGFloat = 430
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 26 * ctx.ctm.a, color: rgb(0x4FE3FF, 0.95))
    ctx.addPath(roundedRect(CGRect(x: 290, y: scanY - 11, width: 444, height: 22), 11))
    ctx.setFillColor(rgb(0x7FEFFF)); ctx.fillPath()
    ctx.restoreGState()
}

// MARK: - 方案 2：雙對話泡泡（あ → 文）

/// 對話泡泡：圓角矩形 + 下緣尾巴（用 union 合併，避免 winding 相反造成破洞）
/// tailX：尾巴根部的中心 x；tailDX：尾巴尖端相對根部的水平偏移（負值往左）
func bubble(_ body: CGRect, radius: CGFloat, tailX: CGFloat, tailDX: CGFloat) -> CGPath {
    let rect = roundedRect(body, radius)
    let tail = CGMutablePath()
    let rootY = body.minY + 40
    let tip = CGPoint(x: tailX + tailDX, y: body.minY - 80)
    tail.move(to: CGPoint(x: tailX - 60, y: rootY))
    tail.addLine(to: CGPoint(x: tailX + 60, y: rootY))
    tail.addQuadCurve(to: tip, control: CGPoint(x: tailX + 20 + tailDX * 0.2, y: body.minY - 30))
    tail.addQuadCurve(to: CGPoint(x: tailX - 60, y: rootY), control: CGPoint(x: tailX - 20 + tailDX * 0.5, y: body.minY - 20))
    tail.closeSubpath()
    return rect.union(tail)
}

func drawOption2(_ ctx: CGContext) {
    drawPlate(ctx, colors: [rgb(0x22D3B6), rgb(0x0B7A8A)])

    // 後方泡泡：あ（白）
    let back = bubble(CGRect(x: 182, y: 500, width: 400, height: 320), radius: 110, tailX: 290, tailDX: -70)
    withShadow(ctx, offsetY: -10, blur: 22, color: rgb(0x003840, 0.35)) {
        fill(ctx, back, rgb(0xF4FBFA))
    }
    fill(ctx, glyphPath("あ", font: "HiraginoSans-W8", size: 220, center: CGPoint(x: 360, y: 668)), rgb(0x0E8C8F))

    // 前方泡泡：文（珊瑚橘）
    let frontBody = CGRect(x: 412, y: 290, width: 430, height: 360)
    let front = bubble(frontBody, radius: 120, tailX: 650, tailDX: 50)
    withShadow(ctx, offsetY: -14, blur: 28, color: rgb(0x003840, 0.45)) {
        // 與後方泡泡間留一圈底色描邊，層次更清楚
        ctx.addPath(front); ctx.setLineJoin(.round); ctx.setStrokeColor(rgb(0x139C9E)); ctx.setLineWidth(28); ctx.strokePath()
        fill(ctx, front, rgb(0xFF7A52))
    }
    linearGradient(ctx, clip: front, colors: [rgb(0xFF9A6B), rgb(0xFF5E45)],
                   from: CGPoint(x: 0, y: frontBody.maxY), to: CGPoint(x: 0, y: frontBody.minY - 90))
    fill(ctx, glyphPath("文", font: "PingFangTC-Semibold", size: 270, center: CGPoint(x: frontBody.midX, y: frontBody.midY)), rgb(0xFFFFFF))
}

// MARK: - 方案 3：遊戲對話框 + 閃電

func drawOption3(_ ctx: CGContext) {
    drawPlate(ctx, colors: [rgb(0x7B3FE4), rgb(0x2B1466)])
    radialGlow(ctx, clip: platePath, center: CGPoint(x: 700, y: 760), radius: 360, color: rgb(0xFF5FD2, 0.35))

    // RPG 對話框
    let box = CGRect(x: 168, y: 196, width: 688, height: 440)
    let outer = roundedRect(box, 70)
    withShadow(ctx, offsetY: -12, blur: 26, color: rgb(0x000000, 0.45)) {
        fill(ctx, outer, rgb(0xFFFFFF))
    }
    let inner = roundedRect(box.insetBy(dx: 30, dy: 30), 44)
    linearGradient(ctx, clip: inner, colors: [rgb(0x1E2A6B), rgb(0x0E1338)],
                   from: CGPoint(x: 0, y: box.maxY), to: CGPoint(x: 0, y: box.minY))
    // 內框細線（復古 RPG 風）
    ctx.addPath(roundedRect(box.insetBy(dx: 52, dy: 52), 26))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.28)); ctx.setLineWidth(6); ctx.strokePath()

    // 對話文字「文」
    fill(ctx, glyphPath("文", font: "PingFangTC-Semibold", size: 290, center: CGPoint(x: 470, y: box.midY)), rgb(0xFFFFFF))

    // 下一頁游標 ▼
    let tri = CGMutablePath()
    let tc = CGPoint(x: 724, y: 296)
    tri.move(to: CGPoint(x: tc.x - 42, y: tc.y + 30)); tri.addLine(to: CGPoint(x: tc.x + 42, y: tc.y + 30)); tri.addLine(to: CGPoint(x: tc.x, y: tc.y - 30)); tri.closeSubpath()
    fill(ctx, tri, rgb(0xFFD23F))

    // 閃電（速度感），從對話框右上角竄出
    let bolt = CGMutablePath()
    let pts: [CGPoint] = [
        CGPoint(x: 676, y: 880), CGPoint(x: 520, y: 690), CGPoint(x: 618, y: 690),
        CGPoint(x: 556, y: 540), CGPoint(x: 760, y: 748), CGPoint(x: 654, y: 748),
        CGPoint(x: 742, y: 880),
    ]
    bolt.addLines(between: pts); bolt.closeSubpath()
    withShadow(ctx, offsetY: -8, blur: 18, color: rgb(0x2B0B4A, 0.6)) {
        ctx.addPath(bolt); ctx.setLineJoin(.round)
        ctx.setStrokeColor(rgb(0x2B1466)); ctx.setLineWidth(26); ctx.strokePath()
        fill(ctx, bolt, rgb(0xFFD23F))
    }
    linearGradient(ctx, clip: bolt, colors: [rgb(0xFFF07A), rgb(0xFFB020)],
                   from: CGPoint(x: 0, y: 880), to: CGPoint(x: 0, y: 540))
}

// MARK: - 輸出

func makeBitmap(_ px: Int) -> (NSBitmapImageRep, CGContext) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let rep2 = rep.retagging(with: .sRGB)!
    let nsctx = NSGraphicsContext(bitmapImageRep: rep2)!
    let ctx = nsctx.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: px, height: px))
    ctx.setShouldAntialias(true); ctx.interpolationQuality = .high
    return (rep2, ctx)
}

func renderIcon(_ option: Int, _ px: Int) -> NSBitmapImageRep {
    let (rep, ctx) = makeBitmap(px)
    ctx.saveGState()
    ctx.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    switch option {
    case 1: drawOption1(ctx)
    case 2: drawOption2(ctx)
    case 3: drawOption3(ctx)
    default: fatalError("未知方案 \(option)")
    }
    ctx.restoreGState()
    ctx.flush()
    return rep
}

func savePNG(_ rep: NSBitmapImageRep, _ path: String) {
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
}

func drawLabel(_ ctx: CGContext, _ text: String, at p: CGPoint, size: CGFloat, color: CGColor) {
    let font = CTFontCreateWithName("PingFangTC-Semibold" as CFString, size, nil)
    let attr = NSAttributedString(string: text, attributes: [
        .init(kCTFontAttributeName as String): font,
        .init(kCTForegroundColorAttributeName as String): color,
    ])
    let line = CTLineCreateWithAttributedString(attr)
    let w = CTLineGetTypographicBounds(line, nil, nil, nil)
    ctx.textPosition = CGPoint(x: p.x - CGFloat(w) / 2, y: p.y)
    CTLineDraw(line, ctx)
}

/// 比較圖：每欄一個方案。上方大圖（320px），下方 32px / 16px 實際尺寸，
/// 以及 32px / 16px 放大 4 倍（最近鄰）以看清像素。上半淺色底、下半深色底，兩種背景都檢查。
func renderCompare(_ path: String) {
    let colW = 420, W = colW * 3, H = 1000
    let big = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: .sRGB)!
    let c = NSGraphicsContext(bitmapImageRep: big)!.cgContext
    // 背景：上半淺、下半深
    c.setFillColor(rgb(0xF2F2F5)); c.fill(CGRect(x: 0, y: 0, width: W, height: H))
    c.setFillColor(rgb(0x1E1E22)); c.fill(CGRect(x: 0, y: 0, width: W, height: 330))

    for opt in 1...3 {
        let x0 = CGFloat((opt - 1) * colW)
        let cx = x0 + CGFloat(colW) / 2
        drawLabel(c, "方案 \(opt)", at: CGPoint(x: cx, y: CGFloat(H) - 60), size: 34, color: rgb(0x222222))
        if let img = renderIcon(opt, 320).cgImage {
            c.draw(img, in: CGRect(x: cx - 160, y: CGFloat(H) - 410, width: 320, height: 320))
        }
        let i32 = renderIcon(opt, 32).cgImage!, i16 = renderIcon(opt, 16).cgImage!
        // 淺色底：實際尺寸
        c.interpolationQuality = .none
        c.draw(i32, in: CGRect(x: cx - 60, y: 500, width: 32, height: 32))
        c.draw(i16, in: CGRect(x: cx + 30, y: 508, width: 16, height: 16))
        drawLabel(c, "32px", at: CGPoint(x: cx - 44, y: 470), size: 16, color: rgb(0x666666))
        drawLabel(c, "16px", at: CGPoint(x: cx + 38, y: 470), size: 16, color: rgb(0x666666))
        // 淺色底：放大 4 倍
        c.draw(i32, in: CGRect(x: cx - 170, y: 340, width: 128, height: 128).offsetBy(dx: 0, dy: 0))
        c.draw(i16, in: CGRect(x: cx + 10, y: 372, width: 64, height: 64))
        // 深色底：實際尺寸 + 放大
        c.draw(i32, in: CGRect(x: cx - 60, y: 250, width: 32, height: 32))
        c.draw(i16, in: CGRect(x: cx + 30, y: 258, width: 16, height: 16))
        c.draw(i32, in: CGRect(x: cx - 170, y: 40, width: 128, height: 128))
        c.draw(i16, in: CGRect(x: cx + 10, y: 72, width: 64, height: 64))
        drawLabel(c, "×4 放大", at: CGPoint(x: cx + 120, y: 100), size: 16, color: rgb(0x999999))
        drawLabel(c, "×4 放大", at: CGPoint(x: cx + 120, y: 395), size: 16, color: rgb(0x666666))
        c.interpolationQuality = .high
    }
    c.flush()
    savePNG(big, path)
}

let args = CommandLine.arguments
if args.count == 5, args[1] == "render", let opt = Int(args[2]), let px = Int(args[3]) {
    savePNG(renderIcon(opt, px), args[4])
} else if args.count == 3, args[1] == "compare" {
    renderCompare(args[2])
} else {
    FileHandle.standardError.write("用法：\n  \(args[0]) render <1|2|3> <px> <out.png>\n  \(args[0]) compare <out.png>\n".data(using: .utf8)!)
    exit(64)
}
