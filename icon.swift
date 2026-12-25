// Cuts square 1024-pixel art to the macOS icon shape, with the margin the Dock expects: swift icon.swift <art.png> <icon.png>
import AppKit
import SwiftUI

let art = NSImage(contentsOfFile: CommandLine.arguments[1])!
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let g = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = g
g.imageInterpolation = .high
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
g.cgContext.addPath(RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: tile).cgPath)
g.cgContext.clip()
art.draw(in: tile)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
