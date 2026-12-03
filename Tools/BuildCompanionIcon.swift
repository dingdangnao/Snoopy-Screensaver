import AppKit

// Convert the supplied artwork into standard macOS icon sizes. The square crop
// is biased slightly left to retain both Snoopy and Woodstock.
let arguments = CommandLine.arguments
guard arguments.count == 3, let artwork = NSImage(contentsOfFile: arguments[1]) else {
    fatalError("usage: BuildCompanionIcon artwork.png output.iconset")
}
let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, pixels) in sizes {
    let side = CGFloat(pixels)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let bounds = NSRect(x: side * 0.06, y: side * 0.06, width: side * 0.88, height: side * 0.88)
    let shape = NSBezierPath(roundedRect: bounds, xRadius: side * 0.19, yRadius: side * 0.19)
    shape.addClip()
    let cropSide = min(artwork.size.width, artwork.size.height)
    let crop = NSRect(x: (artwork.size.width - cropSide) * 0.35,
                      y: (artwork.size.height - cropSide) / 2,
                      width: cropSide, height: cropSide)
    artwork.draw(in: bounds, from: crop, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
}
