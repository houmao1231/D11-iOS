import SwiftUI
import CoreBluetooth
import CoreImage.CIFilterBuiltins
import UIKit

@main struct SmartLabelApp: App { var body: some Scene { WindowGroup { ContentView() } } }

final class CodeStore: ObservableObject {
    @Published private(set) var codes: [String] = []
    @Published var error = ""
    private let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("codes.json")
    private var valid = true
    init() {
        if FileManager.default.fileExists(atPath: url.path) {
            do { codes = try JSONDecoder().decode([String].self, from: Data(contentsOf: url)) }
            catch { valid = false; self.error = "历史编码无法读取，已停止生成以避免重复" }
        }
    }
    func generate(prefix: String, length: Int, alphabet: String) -> String? {
        let chars = Array(Set(alphabet)); let n = length - prefix.count
        guard valid, n > 0, n <= 32, chars.count > 1 else { error = "编码规则无效或历史文件损坏"; return nil }
        let used = Set(codes)
        for _ in 0..<10000 {
            let s = prefix + String((0..<n).compactMap { _ in chars.randomElement() })
            if used.contains(s) { continue }
            do { let next = codes + [s]; try JSONEncoder().encode(next).write(to: url, options: .atomic); codes = next; error = ""; return s }
            catch { self.error = "保存失败，未分配编码"; return nil }
        }
        error = "编码空间可能不足，请增加位数"; return nil
    }
}

final class Printer: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "等待蓝牙"
    @Published var devices: [CBPeripheral] = []
    @Published var ready = false
    @Published var busy = false
    @Published var logs: [String] = []
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var notifier: CBCharacteristic?
    private var probePending = false
    private var lastRx = ""
    private var repeatedRx = 0
    private var writeType: CBCharacteristicWriteType = .withResponse
    private var queue: [Data] = []
    private var awaiting: UInt8?
    private var rxBuffer = Data()
    private var writing = false
    private var generation = 0
    private var pending = Set<CBUUID>()
    private var candidates: [CBCharacteristic] = []
    private var timeout: DispatchWorkItem?
    private var sendTimeout: DispatchWorkItem?
    private var lastDevice: CBPeripheral?
    override init() { super.init(); central = CBCentralManager(delegate: self, queue: nil) }
    private func log(_ message: String) {
        logs.append(message)
        if logs.count > 200 { logs.removeFirst() }
    }
    private func report(_ message: String) { status = message; log(message) }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { disconnect(); report("请开启蓝牙并授权：状态 \(central.state.rawValue)") }
        else { report("蓝牙已开启") }
    }
    func scan() {
        guard central.state == .poweredOn else { return }
        disconnect(); devices = []; central.scanForPeripherals(withServices: nil); report("正在搜索 D11")
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        if name.uppercased().contains("D11"), !devices.contains(where: {$0.identifier == p.identifier}) { devices.append(p); log("发现 \(name) RSSI \(RSSI)") }
    }
    func disconnect() {
        timeout?.cancel(); sendTimeout?.cancel(); central.stopScan()
        let old = peripheral; peripheral = nil; ready = false; busy = false; writer = nil; notifier = nil; probePending = false; queue = []; awaiting = nil; writing = false; rxBuffer = Data(); generation += 1; pending = []; candidates = []
        if let old = old { central.cancelPeripheralConnection(old) }
        report("已断开")
    }
    func reconnect() { if let p = lastDevice { connect(p) } else { scan() } }
    func connect(_ p: CBPeripheral) {
        guard central.state == .poweredOn else { return }
        if peripheral != nil { disconnect(); report("请等待断开后再次选择设备"); return }
        guard p.state == .disconnected else { report("设备正在断开，请稍后重试"); return }
        central.stopScan(); ready = false; writer = nil; pending = []; candidates = []; peripheral = p; lastDevice = p; p.delegate = self
        report("正在连接 \(p.name ?? "D11")")
        let task = DispatchWorkItem { [weak self, weak p] in
            guard let self = self, let p = p, self.peripheral === p, !self.ready else { return }
            self.disconnect(); self.report("连接或服务识别超时（15秒），请复制日志")
        }
        timeout = task; DispatchQueue.main.asyncAfter(deadline: .now()+15, execute: task)
        central.connect(p)
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard peripheral === p else { return }; report("蓝牙已连接，正在识别服务"); p.discoverServices(nil)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard peripheral === p else { return }; disconnect(); report("连接失败：\(error?.localizedDescription ?? "未知错误")")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard peripheral === p else { return }; disconnect(); report("设备断开：\(error?.localizedDescription ?? "正常断开")")
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === p else { return }
        if let error = error { disconnect(); report("服务识别失败：\(error.localizedDescription)"); return }
        let services = p.services ?? []; pending = Set(services.map { $0.uuid })
        if services.isEmpty { disconnect(); report("未发现蓝牙服务"); return }
        for service in services { log("服务 \(service.uuid.uuidString)"); p.discoverCharacteristics(nil, for: service) }
    }
    private func short(_ uuid: CBUUID) -> String {
        let value = uuid.uuidString.uppercased()
        if value.hasPrefix("0000"), value.hasSuffix("-0000-1000-8000-00805F9B34FB") { return String(value.dropFirst(4).prefix(4)) }
        return value
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard peripheral === p else { return }
        if let error = error { log("特征识别错误 \(s.uuid): \(error.localizedDescription)") }
        for c in s.characteristics ?? [] {
            log("特征 \(s.uuid)/\(c.uuid) 属性 0x\(String(c.properties.rawValue, radix:16))")
            let service = short(s.uuid), characteristic = short(c.uuid)
            let known = service == "18F0" && characteristic == "2AF1"
            if known && (c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse)) { candidates.append(c) }
            if service == "18F0" && characteristic == "2AF0" && (c.properties.contains(.notify) || c.properties.contains(.indicate)) { notifier = c }
        }
        pending.remove(s.uuid)
        guard pending.isEmpty else { return }
        guard let c = candidates.first, let n = notifier else { timeout?.cancel(); report("未找到 18F0 打印接口，请复制日志"); return }
        writer = c; writeType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        report("找到 18F0 / 2AF1，正在订阅 2AF0")
        p.setNotifyValue(true, for: n)
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, notifier === c else { return }
        if let error = error { timeout?.cancel(); report("通知订阅失败：\(error.localizedDescription)"); return }
        guard c.isNotifying, let w = writer else { return }
        timeout?.cancel()
        ready = true
        report("通信接口已订阅，可以测试打印")
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, notifier === c, let data = c.value, error == nil else { return }
        rxBuffer.append(data)
        while rxBuffer.count >= 7 {
            let bytes = Array(rxBuffer)
            if bytes[0] != 0x55 || bytes[1] != 0x55 { rxBuffer.removeFirst(); continue }
            let n = Int(bytes[3]) + 7
            if bytes.count < n { return }
            let frame = Array(bytes.prefix(n))
            if frame.suffix(2) != [0xAA,0xAA] || frame[2..<(n-3)].reduce(UInt8(0), ^) != frame[n-3] { rxBuffer.removeFirst(); continue }
            rxBuffer.removeFirst(n)
            let cmd = frame[2]
            if cmd != 0xDC && cmd != 0xDD { log("收到 " + frame.map { String(format:"%02X", Int($0)) }.joined(separator:" ")) }
            guard busy, awaiting == cmd else { continue }
            guard frame[3] == 1, frame[4] == 1 else { failPrint("设备未确认指令 \(String(cmd,radix:16))"); return }
            awaiting = nil
            if !writing, let w = writer { scheduleNext(w) }
        }
    }
    private func packet(_ command: UInt8, _ payload: [UInt8]) -> Data {
        let body = [command, UInt8(payload.count)] + payload
        return Data([0x55,0x55] + body + [body.reduce(0,^),0xAA,0xAA])
    }
    private func be(_ n: Int) -> [UInt8] { [UInt8((n >> 8) & 255), UInt8(n & 255)] }
    func printLabel(_ image: UIImage) {
        guard ready, !busy, let cg = image.cgImage, let p = peripheral, let w = writer else { return }
        let cols = cg.width, rows = cg.height
        guard cols <= 96, rows <= 800 else { status = "超出测试版打印尺寸"; return }
        var pixels = [UInt8](repeating: 255, count: cols*rows)
        let ok = pixels.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: cols, height: rows, bitsPerComponent: 8, bytesPerRow: cols, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x:0,y:0,width:cols,height:rows)); return true
        }
        guard ok else { return }
        var frames = [packet(0x23,[1]),packet(0x21,[2]),packet(0x01,[1]),packet(0x20,[1]),packet(0x03,[1]),packet(0x13,be(rows)),packet(0x15,[0,1])]
        // Captured D11 uses a fixed 96-dot head, 3 groups of 32 dots.
        var y = 0
        while y < rows {
            var bits = [UInt8](repeating:0,count:12)
            var counts = [UInt8](repeating:0,count:3)
            var positions: [Int] = []
            for x in 0..<cols where pixels[y*cols+x] < 128 {
                bits[x/8] |= UInt8(128 >> (x%8)); counts[x/32] += 1; positions.append(x)
            }
            if positions.isEmpty {
                var run = 1
                while y+run < rows && run < 255 && !pixels[((y+run)*cols)..<((y+run+1)*cols)].contains(where: { $0 < 128 }) { run += 1 }
                frames.append(packet(0x84,be(y)+[UInt8(run)])); y += run; continue
            }
            if positions.count <= 5 {
                frames.append(packet(0x83,be(y)+counts+[1]+positions.flatMap { be($0) }))
            } else { frames.append(packet(0x85,be(y)+counts+[1]+bits)) }
            y += 1
        }
        frames += [packet(0xE3,[1]),packet(0xE0,[0,1]),packet(0xF3,[1])]
        let max = p.maximumWriteValueLength(for:writeType)
        guard frames.allSatisfy({ $0.count <= max }) else { report("蓝牙单包长度不足，未发送任务"); return }
        queue = frames; awaiting = nil; writing = false; generation += 1
        busy = true; report("V0.6.0 发送抓包协议任务 \(cols)×\(rows)")
        sendNext(w)
    }
    private func failPrint(_ message: String) {
        sendTimeout?.cancel(); queue = []; awaiting = nil; writing = false; busy = false; generation += 1
        report(message + "；请检查出纸，重新连接后再试")
        ready = false
    }
    private func scheduleNext(_ w: CBCharacteristic, delay: Double = 0.025) {
        let token = generation
        DispatchQueue.main.asyncAfter(deadline:.now()+delay) { [weak self] in
            guard let self = self, self.generation == token else { return }; self.sendNext(w)
        }
    }
    private func sendNext(_ w: CBCharacteristic) {
        guard let p = peripheral, busy, writer === w, !writing, awaiting == nil else { return }
        if queue.isEmpty { sendTimeout?.cancel(); busy = false; report("打印结束指令已确认，请核对实际出纸"); return }
        if writeType == .withoutResponse && !p.canSendWriteWithoutResponse { return }
        let frame = queue.removeFirst(); let cmd = frame[2]
        let responses: [UInt8:UInt8] = [0x23:0x33,0x21:0x31,0x01:0x02,0x20:0x30,0x03:0x04,0x13:0x14,0x15:0x16,0xE3:0xE4,0xF3:0xF4]
        awaiting = responses[cmd]; writing = true
        sendTimeout?.cancel()
        let token = generation
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.busy, self.generation == token else { return }
            self.failPrint("指令 \(String(cmd,radix:16)) 传输或响应超时")
        }
        sendTimeout = task; DispatchQueue.main.asyncAfter(deadline:.now()+12,execute:task)
        if ![UInt8(0x83),0x84,0x85].contains(cmd) { log("发送 " + frame.map { String(format:"%02X",Int($0)) }.joined(separator:" ")) }
        p.writeValue(frame,for:w,type:writeType)
        if writeType == .withoutResponse { writing = false; if awaiting == nil { scheduleNext(w,delay:cmd == 0xE0 ? 0.5 : 0.025) } }
    }
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        guard peripheral === p, writeType == .withoutResponse, let w = writer else { return }; scheduleNext(w)
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, writer === c, busy else { return }
        writing = false
        if let error = error { failPrint("发送失败：\(error.localizedDescription)"); return }
        if awaiting == nil { scheduleNext(c,delay:queue.first.map { $0[2] == 0xF3 } == true ? 0.5 : 0.025) }
    }

}


struct LabelItem: Identifiable, Codable {
    var id = UUID()
    var kind: String
    var text: String
    var linked = false
    var x: Double = 0.5
    var y: Double = 0.5
    var width: Double = 0.4
    var height: Double = 0.7
    var font: Double = 16
    var bold = false
}
struct LabelDesign: Codable {
    var length = 40.0
    var width = 12.0
    var items = [LabelItem(kind:"二维码",text:"",linked:true,x:0.17,y:0.5,width:0.32,height:0.95),LabelItem(kind:"文字",text:"",linked:true,x:0.66,y:0.5,width:0.6,height:0.8)]
}
struct LabelPreset: Identifiable, Codable {
    var id = UUID()
    var name: String
    var design: LabelDesign
    var content: String
    var prefix: String
    var length: Int
    var alphabet: String
}
struct ContentView: View {
    @StateObject private var printer = Printer()
    @StateObject private var store = CodeStore()
    @State private var content = "TEST1234"
    @State private var prefix = "SJ"
    @State private var length = 8
    @State private var alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    @State private var design = LabelDesign()
    @State private var selected: UUID?
    @State private var dragOrigin: CGPoint?
    @State private var message = ""
    @State private var presets: [LabelPreset] = []
    @State private var presetName = ""
    @State private var activePreset: UUID?
    @State private var loaded = false
    @State private var presetStorageOK = true
    @State private var scaleOrigin: LabelItem?
    @AppStorage("labelPresetsV5") private var presetData = Data()
    @AppStorage("labelContentV5") private var lastContent = "TEST1234"
    @AppStorage("labelDesignV3") private var saved = Data()
    private var dotsW: Int { Int(design.length*8) }
    private var dotsH: Int { Int(design.width*8) }
    private func value(_ item: LabelItem) -> String { item.linked ? content : item.text }
    private func rect(_ item: LabelItem, _ size: CGSize) -> CGRect {
        CGRect(x:(item.x-item.width/2)*size.width,y:(item.y-item.height/2)*size.height,width:item.width*size.width,height:item.height*size.height)
    }
    private func symbol(_ item: LabelItem) -> CGImage? {
        let text = value(item)
        guard !text.isEmpty else { return nil }
        let output: CIImage?
        if item.kind == "二维码" {
            let f = CIFilter.qrCodeGenerator(); f.message = Data(text.utf8); f.correctionLevel = "M"; output = f.outputImage
        } else {
            guard text.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 }) else { return nil }
            let f = CIFilter.code128BarcodeGenerator(); f.message = Data(text.utf8); f.quietSpace = 10; f.barcodeHeight = 32; output = f.outputImage
        }
        guard let output = output else { return nil }; return CIContext().createCGImage(output,from:output.extent)
    }
    private func image() -> UIImage? {
        let size = CGSize(width:dotsW,height:dotsH)
        var symbols: [UUID:CGImage] = [:]
        for item in design.items where item.kind != "文字" {
            guard let cg = symbol(item) else { return nil }
            let r = rect(item,size)
            if item.kind == "二维码" { guard Int(min(r.width,r.height))/(cg.width+8) >= 2 else { return nil } }
            else { guard Int(r.width)/cg.width >= 2, r.height >= 24 else { return nil } }
            symbols[item.id] = cg
        }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size:size,format:format).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin:.zero,size:size)); ctx.cgContext.interpolationQuality = .none
            for item in design.items {
                let r = rect(item,size); ctx.cgContext.saveGState(); ctx.cgContext.clip(to:r)
                if let cg = symbols[item.id] {
                    let qr = item.kind == "二维码"
                    let scale = qr ? Int(min(r.width,r.height))/(cg.width+8) : Int(r.width)/cg.width
                    let w = CGFloat(cg.width*scale), h = qr ? CGFloat(cg.height*scale) : floor(r.height)
                    UIColor.white.setFill(); ctx.fill(r)
                    UIImage(cgImage:cg).draw(in:CGRect(x:floor(r.midX-w/2),y:floor(r.midY-h/2),width:w,height:h))
                } else {
                    (value(item) as NSString).draw(in:r,withAttributes:[.font:UIFont.systemFont(ofSize:item.font,weight:item.bold ? .bold : .regular),.foregroundColor:UIColor.black])
                }
                ctx.cgContext.restoreGState()
            }
        }
    }
    private func clamp(_ i: Int) {
        design.items[i].x = min(1-design.items[i].width/2,max(design.items[i].width/2,design.items[i].x))
        design.items[i].y = min(1-design.items[i].height/2,max(design.items[i].height/2,design.items[i].y))
    }
    private func add(_ kind: String) {
        let item = LabelItem(kind:kind,text:kind == "文字" ? "新文字" : "TEST1234",width:kind == "条形码" ? 0.9 : 0.4,height:0.85)
        design.items.append(item); selected = item.id
    }
    private func persist(_ next: [LabelPreset]) -> Bool {
        guard presetStorageOK else { message = "预设文件无法读取，禁止覆盖"; return false }
        do { presetData = try JSONEncoder().encode(next); presets = next; return true }
        catch { message = "保存预设失败"; return false }
    }
    private func savePreset(overwrite: Bool) {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { message = "请输入预设名称"; return }
        var next = presets
        var p = LabelPreset(name:name,design:design,content:content,prefix:prefix,length:length,alphabet:alphabet)
        if overwrite, let i = next.firstIndex(where: { $0.id == activePreset }) {
            p.id = next[i].id; next[i] = p
        } else { next.append(p) }
        if persist(next) { activePreset = p.id; message = "已保存：" + name }
    }
    private func loadPreset(_ p: LabelPreset) {
        selected = nil; design = p.design; content = p.content; prefix = p.prefix
        length = p.length; alphabet = p.alphabet; activePreset = p.id; presetName = p.name
        message = "已载入：" + p.name
    }
    private func generateNew() {
        guard let code = store.generate(prefix:prefix,length:length,alphabet:alphabet) else { message = store.error; return }
        content = code
        if !design.items.contains(where: { $0.linked }) { message = "已生成编码，请将需要更新的元素绑定当前身份编码" }
        else { message = "新编码已保存，绑定元素已更新" }
    }
    private func deleteSelected() {
        guard let id = selected else { return }
        design.items.removeAll { $0.id == id }; selected = nil
    }
    private func resize(_ id: UUID, from base: LabelItem, factor: Double) {
        guard let i = design.items.firstIndex(where: { $0.id == id }) else { return }
        let f = min(min(1/base.width,1/base.height),max(max(0.08/base.width,0.08/base.height),factor))
        design.items[i].width = base.width*f; design.items[i].height = base.height*f
        if base.kind == "文字" { design.items[i].font = min(48,max(8,base.font*f)) }
        clamp(i)
    }
    private func moveItem(_ id: UUID, translation: CGSize, canvas: CGSize) {
        guard canvas.width > 0, canvas.height > 0,
              let i = design.items.firstIndex(where: { $0.id == id }) else { return }
        if dragOrigin == nil {
            dragOrigin = CGPoint(x: design.items[i].x, y: design.items[i].y)
        }
        selected = id
        guard let origin = dragOrigin else { return }
        design.items[i].x = Double(origin.x + translation.width / canvas.width)
        design.items[i].y = Double(origin.y + translation.height / canvas.height)
        clamp(i)
    }
    private func scaleItem(_ id: UUID, amount: CGFloat) {
        selected = id
        if scaleOrigin == nil { scaleOrigin = design.items.first(where: { $0.id == id }) }
        if let base = scaleOrigin, base.id == id { resize(id, from: base, factor: Double(amount)) }
    }
    private func itemOverlay(_ item: LabelItem, size: CGSize) -> some View {
        let r = rect(item, size)
        return LabelSelectionOverlay(bounds: r, isSelected: selected == item.id,
            onSelect: { selected = item.id },
            onDrag: { moveItem(item.id, translation: $0, canvas: size) },
            onDragEnd: { dragOrigin = nil },
            onScale: { scaleItem(item.id, amount: $0) },
            onScaleEnd: { scaleOrigin = nil })
    }
    @ViewBuilder private func previewImage(size: CGSize) -> some View {
        if let img = image() {
            Image(uiImage: img).interpolation(.none).resizable().frame(width: size.width, height: size.height)
        } else {
            Text("编码过长或元素太小").foregroundColor(.red).font(.caption)
        }
    }
    private func canvas(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.white
            previewImage(size: size)
            ForEach(design.items) { item in itemOverlay(item, size: size) }
        }
        .coordinateSpace(name: "labelCanvas")
        .clipped()
        .border(Color.gray)
    }
    private func preview() -> some View {
        GeometryReader { geo in canvas(size: geo.size) }
            .aspectRatio(CGFloat(design.length / design.width), contentMode: .fit)
    }
    private func printCurrent() {
        guard let img = image(), let cg = img.cgImage, !design.items.isEmpty else { message = "标签为空或编码尺寸不足，请调整"; return }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let rotated = UIGraphicsImageRenderer(size:CGSize(width:cg.height,height:cg.width),format:format).image { c in
            c.cgContext.translateBy(x:CGFloat(cg.height),y:0); c.cgContext.rotate(by:.pi/2); img.draw(at:.zero)
        }; printer.printLabel(rotated)
    }
    var body: some View {
        TabView {
            NavigationStack { Form {
                Section("标签画布 · 拖动元素") {
                    preview()
                    HStack { Button("+ 文字") { add("文字") }; Button("+ 二维码") { add("二维码") }; Button("+ 条形码") { add("条形码") } }.buttonStyle(.borderless)
                    HStack {
                        Button { if let item = design.items.first(where: { $0.id == selected }) { resize(item.id,from:item,factor:0.85) } } label: { Label("缩小",systemImage:"minus.magnifyingglass") }
                        Button { if let item = design.items.first(where: { $0.id == selected }) { resize(item.id,from:item,factor:1.15) } } label: { Label("放大",systemImage:"plus.magnifyingglass") }
                        Button(role:.destructive) { deleteSelected() } label: { Label("删除",systemImage:"trash") }
                    }.buttonStyle(.borderless).disabled(selected == nil)
                    Stepper("长度 \(Int(design.length)) mm",value:$design.length,in:20...100)
                    Stepper("宽度 \(Int(design.width)) mm",value:$design.width,in:8...12)
                    TextField("当前身份编码",text:$content).autocorrectionDisabled()
                }
                Section("元素列表") {
                    ForEach(design.items) { item in Button("\(item.kind) · \(value(item))") { selected = item.id }.foregroundColor(selected == item.id ? .blue : .primary) }
                        .onDelete { offsets in
                            let ids = offsets.map { design.items[$0].id }
                            design.items.removeAll { ids.contains($0.id) }
                            if let id = selected, ids.contains(id) { selected = nil }
                        }
                }
                if let i = design.items.firstIndex(where:{$0.id == selected}) {
                    Section("编辑 \(design.items[i].kind)") {
                        Toggle("使用当前身份编码",isOn:$design.items[i].linked)
                        if !design.items[i].linked { TextField("自定义内容",text:$design.items[i].text) }
                        Text("宽度"); Slider(value:$design.items[i].width,in:0.1...1).onChange(of:design.items[i].width) { _ in clamp(i) }
                        Text("高度"); Slider(value:$design.items[i].height,in:0.1...1).onChange(of:design.items[i].height) { _ in clamp(i) }
                        if design.items[i].kind == "文字" { Stepper("字号 \(Int(design.items[i].font)) 点阵",value:$design.items[i].font,in:8...48); Toggle("粗体",isOn:$design.items[i].bold) }
                        Button("移至最上层") { let item = design.items.remove(at:i); design.items.append(item) }
                        Button("删除元素",role:.destructive) { deleteSelected() }
                    }
                }
                Section("预设管理") {
                    TextField("预设名称",text:$presetName)
                    Button("另存为新预设") { savePreset(overwrite:false) }
                    Button("覆盖当前预设") { savePreset(overwrite:true) }.disabled(activePreset == nil)
                    ForEach(presets) { p in
                        VStack(alignment:.leading,spacing:8) {
                            Text(p.name).font(.headline)
                            Text(p.content).font(.caption).foregroundColor(.secondary)
                            HStack {
                                Button("载入") { loadPreset(p) }
                                Button("重复打印") { loadPreset(p); printCurrent() }.disabled(!printer.ready || printer.busy)
                                Button("生成新码") { loadPreset(p); generateNew() }
                            }.buttonStyle(.borderless)
                        }
                    }.onDelete { offsets in
                        let ids = offsets.map { presets[$0].id }
                        if persist(presets.filter { !ids.contains($0.id) }), let id = activePreset, ids.contains(id) { activePreset = nil }
                    }
                    Button("恢复默认布局") { selected = nil; activePreset = nil; presetName = ""; design = LabelDesign() }
                    Text(message).font(.caption)
                }
                Section("随机唯一编码") {
                    TextField("前缀",text:$prefix); Stepper("总长度 \(length)",value:$length,in:4...24)
                    Picker("字符类型",selection:$alphabet) { Text("字母数字").tag("23456789ABCDEFGHJKLMNPQRSTUVWXYZ"); Text("纯数字").tag("0123456789"); Text("纯字母").tag("ABCDEFGHJKLMNPQRSTUVWXYZ") }
                    Button("一键生成新编码") { generateNew() }
                    if !store.error.isEmpty { Text(store.error).foregroundColor(.red) }
                }
                Section("打印") { Text(printer.status); Button("打印当前标签") { printCurrent() }.disabled(!printer.ready || printer.busy || image() == nil || design.items.isEmpty); Text("条形码使用 Code 128，仅支持 ASCII；短标签可能需要缩短编码。避免元素重叠，打印后请扫码验证。").font(.caption) }
            }.navigationTitle("标签编辑 V0.6.0") }.tabItem { Label("编辑",systemImage:"square.and.pencil") }
            NavigationStack { Form {
                Section("打印机") { Text(printer.status); Button("搜索 D11") { printer.scan() }; Button("断开连接") { printer.disconnect() }; Button("重新连接") { printer.reconnect() }; ForEach(printer.devices,id:\.identifier) { p in Button(p.name ?? "D11") { printer.connect(p) } } }
                Section("蓝牙调试日志") { Button("复制完整日志") { UIPasteboard.general.string = printer.logs.joined(separator:"\n") }; Text(printer.logs.suffix(25).joined(separator:"\n")).font(.system(size:11,design:.monospaced)).textSelection(.enabled) }
            }.navigationTitle("蓝牙打印机") }.tabItem { Label("设备",systemImage:"printer") }
            NavigationStack { List(store.codes.reversed(),id:\.self) { code in HStack { Text(code); Spacer(); Button("使用") { content = code }; Button { UIPasteboard.general.string = code } label: { Image(systemName:"doc.on.doc") } }.buttonStyle(.borderless) }.navigationTitle("编码历史") }.tabItem { Label("历史",systemImage:"clock") }
        }.onAppear {
            guard !loaded else { return }; loaded = true
            if let d = try? JSONDecoder().decode(LabelDesign.self,from:saved) { design = d }
            content = lastContent
            if !presetData.isEmpty {
                do { presets = try JSONDecoder().decode([LabelPreset].self,from:presetData) }
                catch { presetStorageOK = false; message = "预设读取失败，已禁止覆盖" }
            }
        }.onChange(of:content) { newValue in lastContent = newValue }
        .onChange(of: (try? JSONEncoder().encode(design)) ?? Data()) { data in if !data.isEmpty { saved = data } }
    }
}

private struct LabelSelectionOverlay: View {
    let bounds: CGRect
    let isSelected: Bool
    let onSelect: () -> Void
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void
    let onScale: (CGFloat) -> Void
    let onScaleEnd: () -> Void

    private var drag: some Gesture {
        DragGesture(coordinateSpace: .named("labelCanvas"))
            .onChanged { value in onDrag(value.translation) }
            .onEnded { _ in onDragEnd() }
    }
    private var pinch: some Gesture {
        MagnificationGesture()
            .onChanged { value in onScale(value) }
            .onEnded { _ in onScaleEnd() }
    }
    var body: some View {
        Rectangle()
            .fill(Color.blue.opacity(isSelected ? 0.08 : 0.001))
            .overlay {
                Rectangle().stroke(isSelected ? Color.blue : Color.gray.opacity(0.4),
                                   style: StrokeStyle(lineWidth: 1, dash: [4]))
            }
            .frame(width: bounds.width, height: bounds.height)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .gesture(drag)
            .simultaneousGesture(pinch)
            .position(x: bounds.midX, y: bounds.midY)
    }
}
