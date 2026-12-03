import AppKit
import AVFoundation
import CoreGraphics

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let capture=Capture(), serial=KVMSerial()
    var window:PixelWindow!
    var video:PixelView!
    var transfer: USBTransfer!
    var pixels=CGSize(width:1920,height:1080)
    var zoom: CGFloat = 1
    let controls=NSMenu(title:"控制")
    private let videoStatus = NSTextField(labelWithString: "")
    private let inputStatus = NSTextField(labelWithString: "")
    private let reconnectButton = NSButton(title: "重连键鼠", target: nil, action: nil)
    private var status: NSVisualEffectView!
    private var videoError = ""
    func applicationDidFinishLaunching(_ notification:Notification) {
        let menu=NSMenu()
        let appMenu=NSMenu()
        let appItem=menu.addItem(withTitle:"NanoKVM",action:nil,keyEquivalent:"")
        appItem.submenu=appMenu
        appMenu.addItem(withTitle:"退出 NanoKVM 原生窗口",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let close=appMenu.addItem(withTitle:"关闭窗口",action:#selector(closeWindow),keyEquivalent:"w");close.target=self
        let item=menu.addItem(withTitle:"控制",action:nil,keyEquivalent:"");item.submenu=controls;controls.delegate=self
        NSApp.mainMenu=menu
        let mouse=NSEvent.mouseLocation
        guard let screen=NSScreen.screens.first(where:{$0.frame.contains(mouse)}) ?? NSScreen.main else{return}
        let area=screen.visibleFrame
        let saved=UserDefaults.standard.string(forKey:"frame").map(NSRectFromString)
        let center=saved.flatMap{screen.frame.contains(NSPoint(x:$0.midX,y:$0.midY)) ? NSPoint(x:$0.midX,y:$0.midY) : nil} ?? NSPoint(x:area.midX,y:area.midY)
        window=PixelWindow(contentRect:fittedFrame(pixels:pixels,area:screen.visibleFrame,scale:screen.backingScaleFactor,center:center),styleMask:[.borderless],backing:.buffered,defer:false)
        window.title="NanoKVM 原生窗口";window.isOpaque=true;window.hasShadow=false;window.backgroundColor = .black
        window.isReleasedWhenClosed=false;window.acceptsMouseMovedEvents=true
        video=PixelView(session:capture.session,serial:serial)
        transfer = USBTransfer(window: window)
        video.onPasteText = { [weak self] text in self?.transfer.offerClipboard(text) }
        video.canDropFiles = { [weak self] in self?.transfer.canDrop == true }
        video.onDropFiles = { [weak self] urls in self?.transfer.accept(urls) == true }
        video.onResize = { [weak self] width in
            guard let self else { return }
            self.zoom = width * self.window.backingScaleFactor / self.pixels.width
        }
        video.onRestore = { [weak self] in
            self?.zoom = 1
            self?.fit()
        }
        window.contentView=video;window.delegate=self
        installStatus()
        serial.onChange = { [weak self] in
            guard let self else { return }
            self.video.releaseInput()
            self.updateStatus()
        }
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(menuBegan), name: NSMenu.didBeginTrackingNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuEnded), name: NSMenu.didEndTrackingNotification, object: nil)
        window.makeKeyAndOrderFront(nil);window.makeFirstResponder(video)
        NSApp.activate(ignoringOtherApps:true)
        capture.onSize={ [weak self] size in
            guard let self else {return}; self.pixels=size;self.video.aspect=size.width/size.height;self.video.live=true;self.fit()
            self.serial.connect(); self.updateStatus()
            NSLog("NanoKVM ready; capture %.0fx%.0f, backing %@, serial %@",size.width,size.height,NSStringFromRect(self.video.convertToBacking(self.video.bounds)),self.serial.connected ? "connected":"unavailable")
        }
        capture.onError={ [weak self] message in self?.videoFailed(message) }
        NotificationCenter.default.addObserver(self,selector:#selector(layoutChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(captureLost),name:AVCaptureDevice.wasDisconnectedNotification,object:nil)
        NotificationCenter.default.addObserver(self,selector:#selector(captureStopped),name:AVCaptureSession.runtimeErrorNotification,object:capture.session)
        capture.start()
    }
    func fit() {
        guard let screen=window.screen ?? NSScreen.main else{return}
        let f=window.frame
        let scaledPixels = CGSize(width: pixels.width * zoom, height: pixels.height * zoom)
        let target=fittedFrame(pixels:scaledPixels,area:screen.visibleFrame,scale:screen.backingScaleFactor,center:NSPoint(x:f.midX,y:f.midY))
        if !f.equalTo(target){window.setFrame(target,display:true)}
        video.needsLayout=true
    }
    @objc func captureLost(_ n:Notification) {
        guard let device=n.object as? AVCaptureDevice,device.modelID.contains("VendorID_13407 ProductID_8497") else{return}
        DispatchQueue.main.async { self.videoFailed("请接回 NanoKVM Host USB 线并重新打开窗口。") }
    }
    @objc func captureStopped(_ n:Notification) {
        DispatchQueue.main.async { self.videoFailed("视频采集中断，请检查 USB 连接后重新打开窗口。") }
    }
    @objc func layoutChanged(){fit()}
    func windowDidChangeBackingProperties(_ n:Notification){fit()}
    func windowDidChangeScreen(_ n:Notification){fit()}
    func windowDidMove(_ n:Notification){ UserDefaults.standard.set(NSStringFromRect(window.frame),forKey:"frame") }
    func windowDidBecomeKey(_ n: Notification) {
        video.releaseInput()
        updateStatus()
    }
    func windowDidResignKey(_ n: Notification) { video.releaseInput(); updateStatus() }
    func windowWillBeginSheet(_ n: Notification) { video.releaseInput() }
    func windowDidEndSheet(_ n: Notification) {
        video.releaseInput()
        updateStatus()
    }

    @objc private func menuBegan() {
        video.inputPaused = true
        video.releaseInput()
        updateStatus()
    }

    @objc private func menuEnded() {
        video.releaseInput()
        video.inputPaused = false
        updateStatus()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { transfer?.busy != true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        transfer?.busy == true ? .terminateCancel : .terminateNow
    }
    func windowWillClose(_ n:Notification){NSApp.terminate(nil)}
    func applicationWillTerminate(_ n:Notification){video.releaseInput();serial.closePort()}
    @objc func closeWindow(){if !transfer.busy { window.close() }}
    private func installStatus() {
        status = NSVisualEffectView()
        status.material = .hudWindow
        status.state = .active
        status.wantsLayer = true
        status.layer?.cornerRadius = 8
        status.layer?.masksToBounds = true
        status.translatesAutoresizingMaskIntoConstraints = false
        video.addSubview(status)
        reconnectButton.target = self
        reconnectButton.action = #selector(reconnect)
        videoStatus.lineBreakMode = .byTruncatingTail
        inputStatus.lineBreakMode = .byTruncatingTail
        let labels = NSStackView(views: [videoStatus, inputStatus])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        let row = NSStackView(views: [labels, reconnectButton])
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        status.addSubview(row)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: video.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(lessThanOrEqualTo: video.trailingAnchor, constant: -10),
            status.bottomAnchor.constraint(equalTo: video.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: status.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: status.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: status.topAnchor, constant: 7),
            row.bottomAnchor.constraint(equalTo: status.bottomAnchor, constant: -7)
        ])
        updateStatus()
    }

    private func videoFailed(_ message: String) {
        videoError = message
        video.live = false
        video.releaseInput()
        updateStatus()
    }

    private func updateStatus() {
        guard status != nil else { return }
        videoStatus.stringValue = video.live ? "画面在线" : videoError.isEmpty ? "正在等待画面…" : "画面离线 · " + videoError
        let failure = serial.error.isEmpty ? "等待连接" : serial.error
        inputStatus.stringValue = serial.ready ? "键鼠已连接 · 当前暂停转发" : serial.connected ?
            "正在检查键鼠连接…" : "键鼠离线 · " + failure
        inputStatus.toolTip = inputStatus.stringValue
        reconnectButton.isHidden = serial.connected
        status.isHidden = video.routesInput
        window.invalidateCursorRects(for: video)
    }

    @objc private func reconnect() {
        video.releaseInput()
        serial.closePort()
        serial.connect()
        if window.attachedSheet == nil { window.makeFirstResponder(video) }
        updateStatus()
    }

    func menuNeedsUpdate(_ menu:NSMenu) {
        controls.removeAllItems()
        controls.addItem(withTitle: video.live ? "画面：在线" : "画面：离线", action: nil, keyEquivalent: "")
        let ready = video.live && serial.ready && window.isKeyWindow &&
            window.firstResponder === video && window.attachedSheet == nil
        let inputLabel = ready ? "键鼠：发送到被控机（菜单内暂停）" :
            serial.ready ? "键鼠：已连接，输入暂停" : serial.connected ? "键鼠：正在检查连接" : "键鼠：离线"
        controls.addItem(withTitle: inputLabel, action: nil, keyEquivalent: "")
        controls.addItem(withTitle: "重连键鼠", action: #selector(reconnect), keyEquivalent: "").target = self
        let magnify = controls.addItem(withTitle: video.magnified ? "退出局部放大" : "局部放大 2×",
                                       action: #selector(toggleMagnification), keyEquivalent: "")
        magnify.target = self
        controls.addItem(.separator())
        for path in serial.available(){
            let item=controls.addItem(withTitle:"连接 "+path,action:#selector(portSelected(_:)),keyEquivalent:"")
            item.target=self;item.representedObject=path
            item.state=(serial.connected && path==serial.selectedPath) ? .on:.off
        }
        controls.addItem(.separator())
        let drive = controls.addItem(withTitle: "选择中转 U 盘…", action: #selector(chooseDrive), keyEquivalent: "")
        drive.target = self
    }
    @objc func chooseDrive() { transfer.chooseDrive() }
    @objc func toggleMagnification() { video.toggleMagnification() }
    @objc func portSelected(_ sender:NSMenuItem){
        guard let path=sender.representedObject as? String else{return}
        video.releaseInput()
        serial.select(path)
        if window.attachedSheet == nil { window.makeFirstResponder(video) }
        updateStatus()
    }
}
let app=NSApplication.shared
let controller=Controller()
app.setActivationPolicy(.regular)
app.delegate=controller
app.run()
