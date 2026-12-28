import AppKit

// Draw the mark at each native icon size so small Retina variants stay crisp.
let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let iconset=root.appendingPathComponent("AppIcon.iconset",isDirectory:true)
try FileManager.default.createDirectory(at:iconset,withIntermediateDirectories:true)
func color(_ r:CGFloat,_ g:CGFloat,_ b:CGFloat,_ a:CGFloat=1)->NSColor {NSColor(srgbRed:r,green:g,blue:b,alpha:a)}
func render(_ size:Int)->Data {
    let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:size,pixelsHigh:size,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    let context=NSGraphicsContext(bitmapImageRep:rep)!
    NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=context
    context.imageInterpolation = .high;context.shouldAntialias=true
    let scale=CGFloat(size)/1024
    let transform=NSAffineTransform();transform.scale(by:scale);transform.concat()
    let tile=NSBezierPath(roundedRect:NSRect(x:88,y:88,width:848,height:848),xRadius:192,yRadius:192)
    NSGraphicsContext.saveGraphicsState()
    let shadow=NSShadow();shadow.shadowColor=NSColor.black.withAlphaComponent(0.28);shadow.shadowBlurRadius=24;shadow.shadowOffset=NSSize(width:0,height:-10);shadow.set()
    color(0.025,0.07,0.12).setFill();tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting:color(0.075,0.18,0.24),ending:color(0.015,0.035,0.085))!.draw(in:tile,angle:105)
    NSGraphicsContext.saveGraphicsState();tile.addClip()
    let glow=NSGradient(colors:[color(0.06,0.78,0.69,0.28),color(0.01,0.3,0.42,0)])!
    glow.draw(fromCenter:NSPoint(x:510,y:540),radius:0,toCenter:NSPoint(x:510,y:540),radius:430,options:[])
    NSGraphicsContext.restoreGraphicsState()
    color(0.40,0.90,0.89,0.22).setStroke();tile.lineWidth=3;tile.stroke()
    func orbit(_ angle:CGFloat,_ alpha:CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let t=NSAffineTransform();t.translateX(by:512,yBy:512);t.rotate(byDegrees:angle);t.concat()
        let path=NSBezierPath(ovalIn:NSRect(x:-300,y:-140,width:600,height:280))
        path.lineWidth=20;path.lineCapStyle = .round
        color(0.25,0.88,0.85,alpha).setStroke();path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
    orbit(35,0.75);orbit(-35,0.45)
    let sphere=NSBezierPath(ovalIn:NSRect(x:244,y:244,width:536,height:536));sphere.lineWidth=9
    color(0.30,0.76,0.88,0.24).setStroke();sphere.stroke()
    // One decisive lightning silhouette stays readable at Dock and Finder sizes.
    let bolt=NSBezierPath()
    bolt.move(to:NSPoint(x:555,y:782));bolt.line(to:NSPoint(x:347,y:472));bolt.line(to:NSPoint(x:480,y:472));bolt.line(to:NSPoint(x:441,y:253));bolt.line(to:NSPoint(x:686,y:566));bolt.line(to:NSPoint(x:548,y:566));bolt.close()
    NSGraphicsContext.saveGraphicsState()
    let innerGlow=NSShadow();innerGlow.shadowColor=color(0.17,0.97,0.77,0.45);innerGlow.shadowBlurRadius=32;innerGlow.shadowOffset = .zero;innerGlow.set()
    color(0.65,1,0.88).setFill();bolt.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting:color(0.25,0.91,0.77),ending:color(0.89,1,0.96))!.draw(in:bolt,angle:90)
    let node=NSBezierPath(ovalIn:NSRect(x:724,y:629,width:34,height:34))
    color(0.70,1,0.95).setFill();node.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using:.png,properties:[:])!
}
for points in [16,32,128,256,512] {
    try render(points).write(to:iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try render(points*2).write(to:iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
try render(1024).write(to:root.appendingPathComponent("AppIcon.png"))
print("Rendered macOS icon sizes 16–1024")
