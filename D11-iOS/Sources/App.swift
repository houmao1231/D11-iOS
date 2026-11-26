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
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writer: CBCharacteristic?
    private var queue: [Data] = []
    override init() { super.init(); central = CBCentralManager(delegate: self, queue: nil) }
    func centralManagerDidUpdateState(_ central: CBCentralManager) { status = central.state == .poweredOn ? "蓝牙已开启" : "请开启蓝牙并授权" }
    func scan() { guard central.state == .poweredOn else { return }; devices = []; central.scanForPeripherals(withServices: nil); status = "正在搜索 D11" }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = p.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
        if name.uppercased().contains("D11"), !devices.contains(where: {$0.identifier == p.identifier}) { devices.append(p) }
    }
    func connect(_ p: CBPeripheral) { central.stopScan(); if let old = peripheral { central.cancelPeripheralConnection(old) }; ready = false; writer = nil; peripheral = p; p.delegate = self; central.connect(p); status = "正在连接" }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices(nil); status = "正在识别服务" }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) { status = "连接失败"; ready = false }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) { ready = false; busy = false; queue = []; status = "已断开" }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) { for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) } }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for c in s.characteristics ?? [] where c.uuid == CBUUID(string: "FF02") && c.properties.contains(.write) { writer = c; ready = true; status = "已连接，等待测试打印" }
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
        let max = p.maximumWriteValueLength(for:.withResponse)
        queue = frames.flatMap { frame in stride(from:0,to:frame.count,by:max).map { Data(frame[$0..<min($0+max,frame.count)]) } }
        busy = true; status = "发送测试任务"; sendNext(w)
    }
    private func sendNext(_ w: CBCharacteristic) {
        guard let p = peripheral, busy else { return }
        if queue.isEmpty { busy = false; status = "数据已发送，请检查实际出纸"; return }
        p.writeValue(queue.removeFirst(), for:w,type:.withResponse)
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error = error { busy = false; queue = []; status = "发送失败：\(error.localizedDescription)"; return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.025) { self.sendNext(c) }
    }
}

struct ContentView: View {
    @StateObject private var printer = Printer()
    @StateObject private var store = CodeStore()
    @State private var content = "TEST1234"
    @State private var caption = ""
    @State private var prefix = "SJ"
    @State private var length = 8
    @State private var alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    @State private var paperLength = 40.0
    @State private var paperWidth = 12.0
    @State private var qrOnly = false
    private func labelImage() -> UIImage? {
        let f = CIFilter.qrCodeGenerator(); f.message = Data(content.utf8); f.correctionLevel = "M"
        guard !content.isEmpty, let output = f.outputImage, let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        let w = Int(paperLength*8), h = Int(paperWidth*8), modules = cg.width
        let scale = (h-4)/(modules+8); guard scale >= 2 else { return nil }
        let side = modules*scale, margin = 4*scale
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width:w,height:h),format:format).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(x:0,y:0,width:w,height:h)); ctx.cgContext.interpolationQuality = .none
            let x = qrOnly ? (w-side)/2 : margin+2
            UIImage(cgImage:cg).draw(in:CGRect(x:x,y:(h-side)/2,width:side,height:side))
            if !qrOnly { let start = x+side+margin+3; let rect = CGRect(x:start,y:4,width:max(0,w-start-4),height:h-8)
                ((caption.isEmpty ? content : caption+"\n"+content) as NSString).draw(in:rect,withAttributes:[.font:UIFont.systemFont(ofSize: min(22,CGFloat(h)/4),weight:.semibold),.foregroundColor:UIColor.black]) }
        }
    }
    var body: some View {
        TabView {
            NavigationStack { Form {
                Section("打印机") { Text(printer.status); Button("搜索 D11") { printer.scan() }; ForEach(printer.devices,id:\.identifier) { p in Button(p.name ?? "D11") { printer.connect(p) } } }
                Section("标签预览") { if let image = labelImage() { Image(uiImage:image).interpolation(.none).resizable().scaledToFit().padding(8).background(.white) } else { Text("二维码内容过长或尺寸过小") }; Toggle("仅二维码",isOn:$qrOnly); TextField("二维码内容",text:$content); TextField("附加文字 / 手机型号",text:$caption); Stepper("长度 \(Int(paperLength)) mm",value:$paperLength,in:20...100); Stepper("打印宽度 \(Int(paperWidth)) mm",value:$paperWidth,in:8...12) }
                Section("随机唯一编码") { TextField("前缀",text:$prefix); Stepper("总长度 \(length)",value:$length,in:4...24); Picker("字符类型",selection:$alphabet) { Text("字母数字").tag("23456789ABCDEFGHJKLMNPQRSTUVWXYZ"); Text("纯数字").tag("0123456789"); Text("纯字母").tag("ABCDEFGHJKLMNPQRSTUVWXYZ") }; Button("生成并保存新编码") { if let code = store.generate(prefix:prefix,length:length,alphabet:alphabet) { content = code } }; if !store.error.isEmpty { Text(store.error).foregroundColor(.red) } }
                Section { Button("测试打印当前标签") { if let image = labelImage(), let cg = image.cgImage { let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true; let rotated = UIGraphicsImageRenderer(size:CGSize(width:cg.height,height:cg.width),format:format).image { c in c.cgContext.translateBy(x:CGFloat(cg.height),y:0); c.cgContext.rotate(by:.pi/2); image.draw(at:.zero) }; printer.printLabel(rotated) } }.disabled(!printer.ready || printer.busy || labelImage() == nil) }
            }.navigationTitle("智能标签打印") }.tabItem { Label("打印",systemImage:"printer") }
            NavigationStack { List(store.codes.reversed(),id:\.self) { code in HStack { Text(code); Spacer(); Button("使用") { content = code }; Button { UIPasteboard.general.string = code } label: { Image(systemName:"doc.on.doc") } }.buttonStyle(.borderless) }.navigationTitle("编码历史") }.tabItem { Label("历史",systemImage:"clock") }
        }
    }
}
