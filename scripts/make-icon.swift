// Run swift scripts/make-icon.swift from the repository.
import AppKit
let fm = FileManager.default
let support = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("apple/Support")
let dir = support.appendingPathComponent("Hop")
let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

// "Midnight", exactly as designed, on a 1024 px canvas. The eye is a hole that shows the background.
let kangaroo = "F0F8FF"
let background = ["142D69", "03113D"]
let bodyData = """
    M217.16 819.58 C344.56 714.02 315.44 539.30 426.46 439.20 C512.00 362.76 584.80 421.00 635.76 360.94 \
    C646.68 348.20 652.14 330.00 661.24 315.44 C621.20 299.06 588.44 259.02 579.34 217.16 \
    C577.52 208.06 582.98 206.24 592.08 211.70 C632.12 233.54 659.42 255.38 679.44 286.32 \
    C664.88 253.56 648.50 228.08 646.68 198.96 C646.68 189.86 652.14 189.86 659.42 195.32 \
    C699.46 226.26 715.84 259.02 723.12 293.60 C755.88 302.70 766.80 326.36 795.92 348.20 \
    C810.48 360.94 799.56 373.68 775.90 373.68 C734.04 375.50 717.66 368.22 703.10 397.34 L675.80 448.30 \
    C728.58 459.22 699.46 513.82 673.98 524.74 C659.42 530.20 652.14 519.28 663.06 504.72 \
    C684.90 473.78 641.22 484.70 584.80 466.50 C657.60 519.28 592.08 593.90 552.04 661.24 \
    C633.94 613.92 723.12 581.16 768.62 593.90 C790.46 599.36 786.82 612.10 766.80 617.56 \
    C679.44 639.40 584.80 683.08 532.02 712.20 C506.54 726.76 484.70 708.56 495.62 675.80 L524.74 613.92 \
    C542.94 566.60 491.98 573.88 462.86 592.08 C386.42 639.40 366.40 772.26 224.44 828.68 \
    C213.52 832.32 208.06 826.86 217.16 819.58 Z
    """
let eyeData = """
    M737.58 338.52 C735.36 343.22 725.47 343.21 715.48 338.50 C705.48 333.80 699.17 326.18 701.38 321.48 \
    C703.60 316.78 713.49 316.79 723.48 321.50 C733.48 326.20 739.79 333.82 737.58 338.52 Z
    """
let markData = bodyData + " " + eyeData

/// Reads the four commands the artwork uses: M, L, C and Z, all absolute.
func path(_ data: String) -> CGPath {
    let path = CGMutablePath()
    var words = data.split(whereSeparator: \.isWhitespace)[...]
    func point() -> CGPoint { CGPoint(x: Double(words.removeFirst())!, y: Double(words.removeFirst())!) }
    while let word = words.popFirst() {
        // "M217.16" or "M 217.16"; Z stands alone.
        let rest = word.dropFirst()
        if !rest.isEmpty { words = [rest] + words }
        switch word.first! {
        case "M": path.move(to: point())
        case "L": path.addLine(to: point())
        case "C":
            let a = point(), b = point()
            path.addCurve(to: point(), control1: a, control2: b)
        case "Z": path.closeSubpath()
        default: fatalError("unknown path command: \(word)")
        }
    }
    return path
}
let mark = path(markData)

func save(_ name: String, _ hex: String) throws {
    let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='1024' height='1024' viewBox='0 0 1024 1024'><path fill-rule='evenodd' fill='#\(hex)' d='\(markData)'/></svg>\n"
    try svg.write(to: dir.appendingPathComponent(name + ".svg"), atomically: true, encoding: .utf8)
}
try save("Hop", kangaroo)
try save("Hop-Glass", "FFFFFF")
try save("AppIcon.icon/Assets/Kangaroo", kangaroo)

func color(_ hex: String, _ alpha: CGFloat = 1) -> CGColor {
    let v = Int(hex, radix: 16)!
    return CGColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: alpha)
}
func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func png(_ c: CGContext) -> Data { NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])! }

func draw(_ size: Int, glass: Bool = false) -> CGContext {
    let c = canvas(size, size)
    let s = CGFloat(size) / 1024
    c.translateBy(x: 0, y: CGFloat(size))
    c.scaleBy(x: s, y: -s)
    let tile = CGMutablePath()
    tile.move(to:CGPoint(x:512,y:100))
    for i in 0..<4 {
        let t = CGAffineTransform(translationX:512,y:512).rotated(by:CGFloat(i) * .pi/2)
        func p(_ x:CGFloat,_ y:CGFloat)->CGPoint { CGPoint(x:x,y:y).applying(t) }
        tile.addLine(to:p(161,-412))
        tile.addCurve(to:p(412,-161),control1:p(350,-412),control2:p(412,-350))
        tile.addLine(to:p(412,0))
    }
    tile.closeSubpath()
    let colors = glass ? ["B9C9F0", "625A9D", "24233E", "837FB5"] : background
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 16 * s, color: color("000000", 0.25))
    c.addPath(tile)
    c.setFillColor(color(colors.last!))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    let gradient = CGGradient(colorsSpace: c.colorSpace, colors: colors.map { color($0) } as CFArray, locations: nil)!
    c.drawLinearGradient(gradient, start: CGPoint(x: 410, y: 100), end: CGPoint(x: 614, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.addPath(tile)
    c.setStrokeColor(color("FFFFFF", glass ? 0.68 : 0.24))
    c.setLineWidth(glass ? 12 : 7)
    c.strokePath()
    if glass { c.setShadow(offset: CGSize(width: 0, height: -6 * s), blur: 12 * s, color: color("161432", 0.5)) }
    c.setFillColor(color(glass ? "FFFFFF" : kangaroo))
    c.addPath(mark)
    c.fillPath(using: .evenOdd)
    return c
}

try png(draw(1024)).write(to: support.appendingPathComponent("AppIcon-1024.png"))
try png(draw(1024, glass: true)).write(to: dir.appendingPathComponent("Glass-preview.png"))
// Both next to each other.
let preview = canvas(760, 380)
preview.setFillColor(color("47474F"))
preview.fill(CGRect(x: 0, y: 0, width: 760, height: 380))
preview.interpolationQuality = .high
for (i, glass) in [false, true].enumerated() {
    preview.draw(draw(1024, glass: glass).makeImage()!, in: CGRect(x: 380 * i, y: 0, width: 380, height: 380))
}
try png(preview).write(to: dir.appendingPathComponent("Preview.png"))

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x.png" : ".png")
        try png(draw(base * scale)).write(to: tmp.appendingPathComponent(name))
    }
}
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", tmp.path, "-o", support.appendingPathComponent("AppIcon.icns").path]
try process.run()
process.waitUntilExit()
precondition(process.terminationStatus == 0)
