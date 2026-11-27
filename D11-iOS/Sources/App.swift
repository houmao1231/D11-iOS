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
    private var writeType: CBCharacteristicWriteType = .withResponse
    private var queue: [Data] = []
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
        let old = peripheral; peripheral = nil; ready = false; busy = false; writer = nil; queue = []; pending = []; candidates = []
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
            let known = (service == "FFE0" && characteristic == "FFE1") || (service == "FF00" && characteristic == "FF02")
            if known && (c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse)) { candidates.append(c) }
            if (service == "FFE0" || service == "FF00") && (c.properties.contains(.notify) || c.properties.contains(.indicate)) { p.setNotifyValue(true, for: c) }
        }
        pending.remove(s.uuid)
        guard pending.isEmpty else { return }
        timeout?.cancel()
        guard let c = candidates.sorted(by: { short($0.uuid) == "FFE1" && short($1.uuid) != "FFE1" }).first else { report("未找到已知打印接口，请复制日志"); return }
        writer = c; writeType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        ready = true; report("已找到打印接口 \(c.uuid)，等待测试打印（\(writeType == .withResponse ? "有响应" : "无响应")）")
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p else { return }; log("通知 \(c.uuid): \(error?.localizedDescription ?? (c.isNotifying ? "已开启" : "未开启"))")
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p else { return }; if let error = error { log("接收错误：\(error.localizedDescription)"); return }
        if let data = c.value { log("收到 \(c.uuid): " + data.map { String(format:"%02X", Int($0)) }.joined(separator:" ")) }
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
        var frames = [packet(0x21,[3]),packet(0x23,[1]),packet(0x01,[1]),packet(0x03,[1]),packet(0x13,be(rows)+be(cols))]
        for y in 0..<rows {
            var bits = [UInt8](repeating:0,count:(cols+7)/8); var counts = [UInt8](repeating:0,count:3)
            for x in 0..<cols where pixels[y*cols+x] < 128 { bits[x/8] |= UInt8(128 >> (x%8)); counts[min(2,x*3/cols)] += 1 }
            frames.append(packet(0x85,be(y)+counts+[1]+bits))
        }
        frames += [packet(0xE3,[1]),packet(0xF3,[1])]
        let max = p.maximumWriteValueLength(for:writeType)
        guard max > 0 else { report("无效的蓝牙传输长度"); return }
        queue = frames.flatMap { frame in stride(from:0,to:frame.count,by:max).map { Data(frame[$0..<min($0+max,frame.count)]) } }
        busy = true; report("发送测试任务")
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.busy else { return }; self.disconnect(); self.report("发送超时，请检查是否出纸，勿直接重复打印")
        }
        sendTimeout = task; DispatchQueue.main.asyncAfter(deadline:.now()+90, execute:task)
        sendNext(w)
    }
    private func sendNext(_ w: CBCharacteristic) {
        guard let p = peripheral, busy, writer === w else { return }
        if queue.isEmpty { sendTimeout?.cancel(); busy = false; report("数据已发送，请检查实际出纸"); return }
        if writeType == .withoutResponse && !p.canSendWriteWithoutResponse { return }
        p.writeValue(queue.removeFirst(), for:w,type:writeType)
        if writeType == .withoutResponse { DispatchQueue.main.asyncAfter(deadline:.now()+0.04) { self.sendNext(w) } }
    }
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        guard peripheral === p, writeType == .withoutResponse, let w = writer else { return }; sendNext(w)
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p, writer === c, busy else { return }
        if let error = error { sendTimeout?.cancel(); busy = false; queue = []; report("发送失败：\(error.localizedDescription)"); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.025) { self.sendNext(c) }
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
    private func preview() -> some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment:.topLeading) {
                Color.white
                if let img = image() { Image(uiImage:img).interpolation(.none).resizable().frame(width:size.width,height:size.height) }
                else { Text("编码过长或元素太小").foregroundColor(.red).font(.caption) }
                ForEach(design.items) { item in
                    let r = rect(item,size)
                    Rectangle().fill(Color.blue.opacity(selected == item.id ? 0.08 : 0.001))
                        .overlay(Rectangle().stroke(selected == item.id ? Color.blue : Color.gray.opacity(0.4),style:StrokeStyle(lineWidth:1,dash:[4])))
                        .frame(width:r.width,height:r.height).position(x:r.midX,y:r.midY)
                        .onTapGesture { selected = item.id }
                        .gesture(DragGesture().onChanged { g in
                            guard let i = design.items.firstIndex(where:{$0.id == item.id}) else { return }
                            if dragOrigin == nil { dragOrigin = CGPoint(x:design.items[i].x,y:design.items[i].y) }
                            selected = item.id
                            if let origin = dragOrigin { design.items[i].x = origin.x+g.translation.width/size.width; design.items[i].y = origin.y+g.translation.height/size.height; clamp(i) }
                        }.onEnded { _ in dragOrigin = nil })
                }
            }.clipped().border(Color.gray)
        }.aspectRatio(design.length/design.width,contentMode:.fit)
    }
    private func printCurrent() {
        guard let img = image(), let cg = img.cgImage else { return }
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
                    Stepper("长度 \(Int(design.length)) mm",value:$design.length,in:20...100)
                    Stepper("宽度 \(Int(design.width)) mm",value:$design.width,in:8...12)
                    TextField("当前身份编码",text:$content).autocorrectionDisabled()
                }
                Section("元素列表") {
                    ForEach(design.items) { item in Button("\(item.kind) · \(value(item))") { selected = item.id }.foregroundColor(selected == item.id ? .blue : .primary) }
                }
                if let i = design.items.firstIndex(where:{$0.id == selected}) {
                    Section("编辑 \(design.items[i].kind)") {
                        Toggle("使用当前身份编码",isOn:$design.items[i].linked)
                        if !design.items[i].linked { TextField("自定义内容",text:$design.items[i].text) }
                        Text("宽度"); Slider(value:$design.items[i].width,in:0.1...1).onChange(of:design.items[i].width) { _ in clamp(i) }
                        Text("高度"); Slider(value:$design.items[i].height,in:0.1...1).onChange(of:design.items[i].height) { _ in clamp(i) }
                        if design.items[i].kind == "文字" { Stepper("字号 \(Int(design.items[i].font)) 点阵",value:$design.items[i].font,in:8...48); Toggle("粗体",isOn:$design.items[i].bold) }
                        Button("移至最上层") { let item = design.items.remove(at:i); design.items.append(item) }
                        Button("删除元素",role:.destructive) { design.items.remove(at:i); selected = nil }
                    }
                }
                Section("模板") { Button("保存当前模板") { if let data = try? JSONEncoder().encode(design) { saved = data; message = "模板已保存" } }; Button("恢复默认布局") { selected = nil; design = LabelDesign() }; Text(message) }
                Section("随机唯一编码") {
                    TextField("前缀",text:$prefix); Stepper("总长度 \(length)",value:$length,in:4...24)
                    Picker("字符类型",selection:$alphabet) { Text("字母数字").tag("23456789ABCDEFGHJKLMNPQRSTUVWXYZ"); Text("纯数字").tag("0123456789"); Text("纯字母").tag("ABCDEFGHJKLMNPQRSTUVWXYZ") }
                    Button("生成并保存新编码") { if let code = store.generate(prefix:prefix,length:length,alphabet:alphabet) { content = code } }
                    if !store.error.isEmpty { Text(store.error).foregroundColor(.red) }
                }
                Section("打印") { Text(printer.status); Button("打印当前标签") { printCurrent() }.disabled(!printer.ready || printer.busy || image() == nil || design.items.isEmpty); Text("条形码使用 Code 128，仅支持 ASCII；短标签可能需要缩短编码。避免元素重叠，打印后请扫码验证。").font(.caption) }
            }.navigationTitle("标签编辑 V0.3") }.tabItem { Label("编辑",systemImage:"square.and.pencil") }
            NavigationStack { Form {
                Section("打印机") { Text(printer.status); Button("搜索 D11") { printer.scan() }; Button("断开连接") { printer.disconnect() }; Button("重新连接") { printer.reconnect() }; ForEach(printer.devices,id:\.identifier) { p in Button(p.name ?? "D11") { printer.connect(p) } } }
                Section("蓝牙调试日志") { Button("复制完整日志") { UIPasteboard.general.string = printer.logs.joined(separator:"\n") }; Text(printer.logs.suffix(25).joined(separator:"\n")).font(.system(size:11,design:.monospaced)).textSelection(.enabled) }
            }.navigationTitle("蓝牙打印机") }.tabItem { Label("设备",systemImage:"printer") }
            NavigationStack { List(store.codes.reversed(),id:\.self) { code in HStack { Text(code); Spacer(); Button("使用") { content = code }; Button { UIPasteboard.general.string = code } label: { Image(systemName:"doc.on.doc") } }.buttonStyle(.borderless) }.navigationTitle("编码历史") }.tabItem { Label("历史",systemImage:"clock") }
        }.onAppear { if let d = try? JSONDecoder().decode(LabelDesign.self,from:saved) { design = d } }
    }
}
