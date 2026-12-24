// Run swift scripts/make-icon.swift from the repository.
import AppKit
let fm = FileManager.default
let support = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("apple/Support")
let dir = support.appendingPathComponent("Hop")
let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

// Traced from the chosen design sketch, in its own coordinates.
func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    CGPoint(x: 512 + (x-443)*1.03, y: 512 + (y-444)*1.01)
}
let body = CGMutablePath()
func curve(_ a:CGFloat,_ b:CGFloat,_ c:CGFloat,_ d:CGFloat,_ x:CGFloat,_ y:CGFloat) {
    body.addCurve(to:pt(x,y),control1:pt(a,b),control2:pt(c,d))
}
body.move(to:pt(135,751))
curve(260,634,236,399,398,353)
curve(464,333,514,370,564,268)
curve(520,251,482,208,465,166)
curve(461,155,466,151,477,156)
curve(516,173,556,207,582,238)
curve(567,201,549,168,547,142)
curve(546,133,552,131,560,136)
curve(589,156,617,194,629,244)
curve(653,256,675,279,699,300)
curve(714,313,699,330,675,328)
curve(629,325,616,319,597,360)
body.addLine(to:pt(575,405))
// The original curled paw overlaps the left edge of the page.
curve(617,430,600,469,578,480)
curve(564,486,555,476,562,461)
curve(575,439,549,439,497,421)
curve(552,483,512,526,458,619)
curve(534,572,622,532,685,545)
curve(714,551,711,564,680,572)
curve(583,597,524,630,454,669)
curve(418,689,393,659,408,620)
body.addLine(to:pt(431,564))
curve(452,507,393,531,363,558)
curve(288,621,248,725,148,761)
curve(131,767,126,759,135,751)
body.closeSubpath()

let page = CGMutablePath()
page.move(to:pt(596,378))
page.addQuadCurve(to:pt(618,372), control:pt(604,364))
page.addLine(to:pt(664,397))
page.addQuadCurve(to:pt(674,409), control:pt(672,401))
page.addLine(to:pt(683,441))
page.addQuadCurve(to:pt(681,456), control:pt(686,449))
page.addLine(to:pt(643,524))
page.addQuadCurve(to:pt(621,530), control:pt(635,537))
page.addLine(to:pt(554,492))
page.addQuadCurve(to:pt(547,469), control:pt(540,484))
page.closeSubpath()

let fold = CGMutablePath()
fold.move(to:pt(657,410))
fold.addQuadCurve(to:pt(665,411), control:pt(663,403))
fold.addLine(to:pt(672,443))
fold.addQuadCurve(to:pt(665,449), control:pt(674,452))
fold.addLine(to:pt(646,439))
fold.addQuadCurve(to:pt(644,431), control:pt(640,436))
fold.closeSubpath()

func eye(_ size: Int) -> CGPath {
    let r: CGFloat = size <= 32 ? 23 : 20
    let center = pt(623,282)
    var t = CGAffineTransform(translationX:center.x,y:center.y).rotated(by:0.44)
    return CGPath(ellipseIn:CGRect(x:-r,y:-r*0.47,width:2*r,height:r*0.94),transform:&t)
}
let accent = eye(1024)
func svg(_ path: CGPath, _ color: String) -> String {
    var d = ""
    path.applyWithBlock { ptr in
        let e = ptr.pointee, i = Int(e.type.rawValue)
        d += ["M","L","Q","C","Z"][i]
        for j in 0..<[1,1,2,3,0][i] {
            let p = e.points[j]
            d += String(format:"%.2f %.2f ",Double(p.x),Double(p.y))
        }
    }
    return "<path fill='#\(color)' d='\(d)'/>"
}
func save(_ name:String, _ paths:String) throws {
    try "<svg xmlns='http://www.w3.org/2000/svg' width='1024' height='1024' viewBox='0 0 1024 1024'>\(paths)</svg>".write(to:dir.appendingPathComponent(name+".svg"),atomically:true,encoding:.utf8)
}
let orange = "F47A2A"
let paper = "FFF4E1"
let document = svg(page,orange) + svg(fold,paper)
let glassPage = page.subtracting(fold, using:.winding)
// A knockout keeps the eye legible when the mark is monochrome.
let cutout = CGMutablePath()
cutout.addPath(body)
cutout.addPath(accent)
func knockout(_ hex:String) -> String {
    svg(cutout,hex).replacingOccurrences(of:"<path ",with:"<path fill-rule='evenodd' ")
}
try save("Hop-Glass","<g opacity='0.58'>" + svg(glassPage,"FFFFFF") + "</g>" + knockout("FFFFFF"))
try save("AppIcon.icon/Assets/Document",svg(page,orange))
try save("AppIcon.icon/Assets/Fold",svg(fold,paper))
try save("AppIcon.icon/Assets/Profile",knockout("111114"))
try save("AppIcon.icon/Assets/Eye",svg(accent,orange))

func color(_ hex:String, _ alpha: CGFloat = 1) -> CGColor {
    let v = Int(hex,radix:16)!
    return CGColor(srgbRed:CGFloat(v>>16)/255,green:CGFloat(v>>8 & 255)/255,blue:CGFloat(v & 255)/255,alpha:alpha)
}
func draw(_ size:Int, _ mode:String, _ ink:String) -> Data {
    let space = CGColorSpace(name:CGColorSpace.sRGB)!
    let c = CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(size)/1024
    c.translateBy(x:0,y:CGFloat(size))
    c.scaleBy(x:s,y:-s)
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
    let glass = mode == "Glass-preview"
    let colors = glass ? ["B9C9F0","625A9D","24233E","837FB5"] : (mode == "Dark" ? ["212124","070709"] : ["FFF4DF","F6E5CD"])
    c.saveGState()
    c.setShadow(offset:CGSize(width:0,height:-10*s),blur:16*s,color:color("000000",0.25))
    c.addPath(tile)
    c.setFillColor(color(colors.last!))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    let gradient = CGGradient(colorsSpace:space,colors:colors.map { color($0) } as CFArray,locations:nil)!
    c.drawLinearGradient(gradient,start:CGPoint(x:410,y:100),end:CGPoint(x:614,y:924),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    c.addPath(tile)
    c.setStrokeColor(color("FFFFFF",glass ? 0.68 : 0.24))
    c.setLineWidth(glass ? 12 : 7)
    c.strokePath()
    if glass { c.setShadow(offset:CGSize(width:0,height:-6*s),blur:12*s,color:color("161432",0.5)) }
    if glass {
        c.setFillColor(color("FFFFFF",0.58))
        c.addPath(glassPage)
        c.fillPath()
    } else {
        c.setFillColor(color(orange))
        c.addPath(page)
        c.fillPath()
        c.setFillColor(color(paper))
        c.addPath(fold)
        c.fillPath()
    }
    c.setFillColor(color(ink))
    c.addPath(body)
    if glass {
        c.addPath(accent)
        c.drawPath(using:.eoFill)
    } else {
        c.fillPath()
        c.setFillColor(color(orange))
        c.addPath(eye(size))
        c.fillPath()
    }
    return NSBitmapImageRep(cgImage:c.makeImage()!).representation(using:.png,properties:[:])!
}
for mode in ["Light","Dark","Glass-preview"] {
    let ink = mode == "Light" ? "111114" : "FFFFFF"
    try draw(1024,mode,ink).write(to:dir.appendingPathComponent(mode+".png"))
    if mode == "Glass-preview" { continue }
    try save("Hop-"+mode,document+svg(body,ink)+svg(accent,orange))
    for base in [16,32,128,256,512] {
        for scale in [1,2] {
            let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x.png" : ".png")
            try draw(base*scale,mode,ink).write(to:tmp.appendingPathComponent(name))
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath:"/usr/bin/iconutil")
    process.arguments = ["-c","icns",tmp.path,"-o",dir.appendingPathComponent(mode+".icns").path]
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
}
for (source,target) in [("Light.png","AppIcon-1024.png"),("Light.icns","AppIcon.icns")] {
    try Data(contentsOf:dir.appendingPathComponent(source)).write(to:support.appendingPathComponent(target),options:.atomic)
}
