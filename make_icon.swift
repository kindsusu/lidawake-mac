// 저장소 루트에서 swift make_icon.swift build/Sunrise.iconset
import Cocoa

guard CommandLine.arguments.count == 2,
      let artwork = NSImage(contentsOfFile: "docs/sunrise.svg") else {
    fatalError("docs/sunrise.svg와 출력할 .iconset 경로를 확인하세요.")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1])
guard output.pathExtension == "iconset" else { fatalError(".iconset 폴더가 필요합니다.") }
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for base in [16,32,128,256,512] {
    for scale in [1,2] {
        let n = base * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        let size = (CGFloat(n)*0.81).rounded(), offset = ((CGFloat(n)-size)/2).rounded(.down)
        artwork.draw(in: NSRect(x: offset, y: offset, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    }
}
