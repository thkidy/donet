import AppKit
import SwiftUI

enum UsabilityTarget: Equatable {
    case recommended, imported, cloud, skip, recommendedHeading, importedHeading, back, cloudKey, quickTime, processing
}
private struct UsabilityMarker: NSViewRepresentable {
    let target: UsabilityTarget
    final class Marker: NSView {
        var target = UsabilityTarget.skip
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
    }
    func makeNSView(context:Context) -> Marker { let view=Marker(); view.target=target; return view }
    func updateNSView(_ view:Marker,context:Context){ view.target=target }
}
extension View {
    @ViewBuilder func usabilityMark(_ target:UsabilityTarget) -> some View {
        if UsabilitySmoke.enabled {
            background { UsabilityMarker(target:target).accessibilityHidden(true).allowsHitTesting(false) }
        } else { self }
    }
}
@MainActor enum UsabilitySmoke {
    nonisolated static let enabled:Bool = {
        let args=CommandLine.arguments
        return ["--ui-test","--ui-usability","--ui-fresh"].allSatisfy(args.contains)
            && !args.contains(where:{$0.hasPrefix("--ui-") && $0.contains("live")})
    }()
    private static func locate(_ t:UsabilityTarget,_ v:NSView)->NSView? {
        if let m=v as? UsabilityMarker.Marker,m.target == t,m.window != nil{return m}
        for child in v.subviews { if let found=locate(t,child){return found} }
        return nil
    }
    private static func visible(_ t:UsabilityTarget,_ w:NSWindow?)->NSView?{
        guard let w,w.isVisible,let root=w.contentView,let m=locate(t,root),
              m.bounds.width > 4,m.bounds.height > 4,
              root.bounds.insetBy(dx:-1,dy:-1).contains(m.convert(m.bounds,to:root)),
              m.visibleRect.width+1 >= m.bounds.width,m.visibleRect.height+1 >= m.bounds.height else{return nil}
        return m
    }
    private static func click(_ t:UsabilityTarget,in w:NSWindow?) async -> Bool {
        // The window can become visible before AppKit transfers key status
        // and SwiftUI finishes layout after a resize/sheet transition.
        // Wait for the *same* target's hit point to settle in the test window.
        // A missing/non-key window or an unstable target is a failure, never
        // a retry that could activate the control twice.
        guard let w else{return false}
        var previous: NSPoint?
        var settled = 0
        var target: NSPoint?
        for _ in 0..<120 {
            w.contentView?.layoutSubtreeIfNeeded()
            w.displayIfNeeded(); CATransaction.flush()
            if w.isKeyWindow, let m = visible(t,w) {
                let current = m.convert(.init(x:m.bounds.midX,y:m.bounds.midY),to:nil)
                if let previous, abs(previous.x-current.x)<0.5 && abs(previous.y-current.y)<0.5 {
                    settled += 1
                } else { settled = 0 }
                previous = current
                if settled >= 3 { target = current; break }
            } else { previous = nil; settled = 0 }
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard let p = target else {
            print("UX synthetic click readiness failed:", t, "key:",w.isKeyWindow,"visible:",visible(t,w) != nil)
            return false
        }
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp]{
            guard let e=NSEvent.mouseEvent(with:type,location:p,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)else{return false}
            NSApp.postEvent(e,atStart:false)
        }
        return true
    }
    private static func key(_ k:UInt16,_ s:String,in w:NSWindow) {
        for type in [NSEvent.EventType.keyDown,.keyUp] {
            if let e=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,characters:s,charactersIgnoringModifiers:s,isARepeat:false,keyCode:k){NSApp.postEvent(e,atStart:false)}
        }
    }
    private static func until(_ predicate:()->Bool) async -> Bool {
        for _ in 0..<120 {
            if predicate(){return true}
            try? await Task.sleep(for:.milliseconds(25))
        }
        return predicate()
    }
    /// Only this process's explicitly synthetic NSView bitmap. No screen, clipboard, system AX, mic or network.
    private static func capture(_ window:NSWindow?,_ dst:URL?,_ label:String)throws{
        guard let dst else{return}
        guard let w=window,let v=w.contentView else{throw CocoaError(.fileReadUnknown)}
        v.layoutSubtreeIfNeeded();w.displayIfNeeded();CATransaction.flush()
        guard let rep=v.bitmapImageRepForCachingDisplay(in:v.bounds) else{throw CocoaError(.fileReadUnknown)}
        v.cacheDisplay(in:v.bounds,to:rep)
        guard let src=rep.cgImage,let space=CGColorSpace(name:CGColorSpace.sRGB),
              let ctx=CGContext(data:nil,width:src.width,height:src.height,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)else{throw CocoaError(.fileReadUnknown)}
        let r=CGRect(x:0,y:0,width:src.width,height:src.height)
        w.effectiveAppearance.performAsCurrentDrawingAppearance {ctx.setFillColor(NSColor.windowBackgroundColor.usingColorSpace(.sRGB)?.cgColor ?? CGColor(gray:0.25,alpha:1))}
        ctx.fill(r);ctx.draw(src,in:r)
        guard let cg=ctx.makeImage(),let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:])else{throw CocoaError(.fileWriteUnknown)}
        try png.write(to:dst.appending(path:label+".png"),options:.atomic)
    }
    static func run(window:NSWindow,session:Session,compact:()->NSWindow?) async -> String? {
        guard enabled,!session.onboarded,session.defaults !== UserDefaults.standard,
              !session.busy,!session.privateMode,session.approval == nil,
              session.history.isEmpty,session.turns.isEmpty,!session.webAutoSearchEnabled,
              session.webSearchProvider is WebSearchMockProvider else{return "not-isolated"}
        let captures=CommandLine.arguments.contains("--ui-usability-snapshots") ? FileManager.default.temporaryDirectory.appending(path:"Donet-UX-"+UUID().uuidString) : nil
        do{
            if let captures { try FileManager.default.createDirectory(at:captures,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);print("UX snapshots:",captures.path) }
            window.setContentSize(.init(width:810,height:580))
            guard await until({[.recommended,.imported,.cloud,.skip].allSatisfy({visible($0,window) != nil})}) else{return "first-screen-choices-not-visible"}
            try capture(window,captures,"welcome")
            for (choice,heading,label) in [(UsabilityTarget.recommended,UsabilityTarget.recommendedHeading,"recommended"),(.imported,.importedHeading,"own-folder")] {
                let t=CACurrentMediaTime()
                guard await click(choice,in:window) else { return label+"-click-not-ready" }
                guard await until({visible(heading,window.attachedSheet) != nil && visible(.back,window.attachedSheet) != nil}),
                      let sheet=window.attachedSheet else {
                    print("UX sheet did not open/become visible after one click:",label,"key:",window.isKeyWindow,"attached:",window.attachedSheet != nil)
                    return label+"-open"
                }
                try capture(sheet,captures,label)
                print("UX",label,"one click to visible sheet ms",Int((CACurrentMediaTime()-t)*1000))
                if choice == .recommended {guard await click(.back,in:sheet) else{return label+"-back"}}
                else {key(53,"\u{1b}",in:sheet)}
                guard await until({window.attachedSheet == nil && visible(choice,window) != nil}), !session.onboarded else{return label+"-return"}
            }
            let t=CACurrentMediaTime()
            guard await click(.cloud,in:window),await until({session.onboarded && session.config.mode == .cloud && session.page == .models && visible(.cloudKey,window) != nil}) else{return "cloud-key-offscreen"}
            print("UX cloud key: one click to visible field ms",Int((CACurrentMediaTime()-t)*1000))
            try capture(window,captures,"cloud")
            // Reset only this isolated fixture to start the independent skip task.
            session.selectProcessingMode(.local);session.page = .chats;session.onboarded=false
            guard await until({visible(.skip,window) != nil}),await click(.skip,in:window),await until({session.onboarded && visible(.quickTime,window) != nil})else{return "skip-to-chat"}
            guard await click(.quickTime,in:window),await until({session.request == "который час"}) else{return "discover-local-command"}
            key(36,"\r",in:window)
            guard await until({!session.answer.isEmpty && !session.busy}),session.issue.isEmpty else{return "return-send-offline-command"}
            print("UX skip → time suggestion → Return: actual local reply, no MLX or API key")
            guard visible(.processing,window) != nil,session.processingRouteLabel == "Без сети" else{return "offline-route"}
            try capture(window,captures,"offline-main")
            // Already-consented synthetic fixture. This is a visual layout check,
            // not a demonstration that a user gave consent or that we searched.
            session.webAutoSearchEnabled=true
            try? await Task.sleep(for:.milliseconds(180))
            guard visible(.processing,window) != nil,session.processingRouteLabel == "Интернет + Mac" else{return "auto-route-main"}
            try capture(window,captures,"auto-main")
            guard let panel=compact(),await until({visible(.processing,panel) != nil})else{return "auto-route-compact"}
            try capture(panel,captures,"auto-compact")
            session.selectProcessingMode(.local)
            try? await Task.sleep(for:.milliseconds(180))
            guard !session.webAutoSearchEnabled,visible(.processing,panel) != nil,session.processingRouteLabel == "Без сети" else{return "offline-route-compact"}
            try capture(panel,captures,"offline-compact")
            if let provider=session.webSearchProvider as? WebSearchMockProvider,!(await provider.queries).isEmpty{return "unexpected-provider-call"}
            return nil
        }catch{return "fixture-capture"}
    }
}
