// Renders the Apple TV's icon and top shelf images into apps/client/icons/tvos.xcassets, from the same layers as
// the other icons (README.md). From the repo's root: swift art/tvos-icons.swift
// tvOS takes a wide (5:3) stack of flat layers, which it moves apart as the icon is focused, and a still image
// for the top of the home screen while the app is in the top row. AppKit draws the SVGs, so it needs no
// rsvg-convert.
import AppKit

let catalog = URL(fileURLWithPath: "apps/client/icons/tvos.xcassets")
let assets = URL(fileURLWithPath: "apps/client/icons/AppIcon.icon/Assets")
let ground = NSColor(srgbRed: 0x10 / 255, green: 0x19 / 255, blue: 0x16 / 255, alpha: 1)
let info = #""info" : { "author" : "xcode", "version" : 1 }"#

func svg(_ name: String) -> NSImage {
    guard let image = NSImage(contentsOf: assets.appending(path: name)) else { fatalError("can't read \(name)") }
    return image
}
let medallion = svg("medallion.svg"), letter = svg("S.svg")

func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

// `layers`, each square, `art` of the image's height, centered. Opaque with the ground; tvOS refuses alpha in a
// back layer and a top shelf image, so those are written without it.
func render(_ width: Int, _ height: Int, _ layers: [NSImage], opaque: Bool, art: Double, to url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: alpha.rawValue)!
    let bounds = CGRect(x: 0, y: 0, width: width, height: height), side = Double(height) * art
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    if opaque { ground.setFill(); bounds.fill() }
    for layer in layers {
        layer.draw(in: CGRect(x: (Double(width) - side) / 2, y: (Double(height) - side) / 2, width: side, height: side))
    }
    NSGraphicsContext.current = nil
    let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try png.write(to: url)
}

func imageset(_ dir: URL, _ width: Int, _ height: Int, scales: [Int], _ layers: [NSImage], opaque: Bool, art: Double) throws {
    var images: [String] = []
    for scale in scales {
        try render(width * scale, height * scale, layers, opaque: opaque, art: art, to: dir.appending(path: "\(scale)x.png"))
        images.append(#"{ "filename" : "\#(scale)x.png", "idiom" : "tv", "scale" : "\#(scale)x" }"#)
    }
    try write("{\n  \"images\" : [ \(images.joined(separator: ", ")) ],\n  \(info)\n}\n", dir.appending(path: "Contents.json"))
}

func stack(_ name: String, _ width: Int, _ height: Int, scales: [Int]) throws {
    let dir = catalog.appending(path: "Brand Assets.brandassets/\(name).imagestack")
    let layers: [(String, [NSImage])] = [("Front", [letter]), ("Middle", [medallion]), ("Back", [])]
    for (layer, art) in layers {
        let folder = dir.appending(path: "\(layer).imagestacklayer")
        try write("{\n  \(info)\n}\n", folder.appending(path: "Contents.json"))
        try imageset(folder.appending(path: "Content.imageset"), width, height, scales: scales, art, opaque: art.isEmpty, art: 1)
    }
    let names = layers.map { #"{ "filename" : "\#($0.0).imagestacklayer" }"# }.joined(separator: ", ")
    try write("{\n  \(info),\n  \"layers\" : [ \(names) ]\n}\n", dir.appending(path: "Contents.json"))
}

try? FileManager.default.removeItem(at: catalog)
try write("{\n  \(info)\n}\n", catalog.appending(path: "Contents.json"))
try stack("App Icon", 400, 240, scales: [1, 2])
try stack("App Icon - App Store", 1280, 768, scales: [1])
let brand = catalog.appending(path: "Brand Assets.brandassets")
for (name, width) in [("Top Shelf Image", 1920), ("Top Shelf Image Wide", 2320)] {
    try imageset(brand.appending(path: "\(name).imageset"), width, 720, scales: [1, 2], [medallion, letter], opaque: true, art: 0.8)
}
try write("""
{
  "assets" : [
    { "filename" : "App Icon - App Store.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "1280x768" },
    { "filename" : "App Icon.imagestack", "idiom" : "tv", "role" : "primary-app-icon", "size" : "400x240" },
    { "filename" : "Top Shelf Image Wide.imageset", "idiom" : "tv", "role" : "top-shelf-image-wide", "size" : "2320x720" },
    { "filename" : "Top Shelf Image.imageset", "idiom" : "tv", "role" : "top-shelf-image", "size" : "1920x720" }
  ],
  \(info)
}

""", brand.appending(path: "Contents.json"))
