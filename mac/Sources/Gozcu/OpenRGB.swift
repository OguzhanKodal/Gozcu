import AppKit
import Foundation
import Network
import SwiftUI

// OpenRGB SDK istemcisi. Makinedeki OpenRGB hizmetiyle (port 6742) doğrudan konuşur;
// Gözcü ajanına gerek yoktur. OpenRGB'nin parolası olmadığı için o makinede yalnız
// Tailscale ağına açılmalıdır. Windows hizmeti yalnız 127.0.0.1:6742'yi dinlediğinden
// kurulumda 6743 → 127.0.0.1:6742 yönlendirmesi (netsh portproxy) yapılır; önce o denenir.

enum ORGBError: LocalizedError {
    case closed, timeout, bad(String)
    var errorDescription: String? {
        switch self {
        case .closed: return "OpenRGB bağlantısı kapandı"
        case .timeout: return "OpenRGB yanıt vermedi"
        case .bad(let s): return s
        }
    }
}

private enum Pkt {
    static let count: UInt32 = 0
    static let data: UInt32 = 1
    static let protocolVersion: UInt32 = 40
    static let ack: UInt32 = 10
    static let clientName: UInt32 = 50
    static let clientFlags: UInt32 = 52
    static let listUpdated: UInt32 = 100
    static let saveProfile: UInt32 = 151
    static let modifySettings: UInt32 = 252
    static let saveSettings: UInt32 = 254
    static let resizeZone: UInt32 = 1000
    static let updateLeds: UInt32 = 1050
    static let updateMode: UInt32 = 1101
}

private let flagPerLed: UInt32 = 1 << 5
private let flagModeSpecific: UInt32 = 1 << 6
private let colorModePerLed: UInt32 = 1
private let colorModeSpecific: UInt32 = 2

/// Gözcü efektleri ve OpenRGB'deki karşılık gelen mod adları (öncelik sırasıyla).
let rgbEffects: [(key: String, label: String, modes: [String])] = [
    ("off", "Kapalı", ["off"]),
    ("static", "Sabit", ["static", "direct"]),
    ("breathing", "Nefes", ["breathing"]),
    ("rainbow", "Renk döngüsü", ["spectrum cycle", "rainbow", "cycle", "rainbow wave", "wave"]),
]

struct ORGBMode {
    var name: String
    var value: Int32
    var flags: UInt32
    var speedMin: UInt32, speedMax: UInt32
    var brightnessMin: UInt32 = 0, brightnessMax: UInt32 = 0
    var colorsMin: UInt32, colorsMax: UInt32
    var speed: UInt32
    var brightness: UInt32 = 0
    var direction: UInt32
    var colorMode: UInt32
    var colors: [UInt32]
}

struct ORGBZone {
    var kind: Int32
    var ledsMin: UInt32, ledsMax: UInt32, ledsCount: UInt32
}

struct ORGBDevice {
    var index: Int
    var kind: Int32
    var name: String
    var active: Int
    var modes: [ORGBMode]
    var zones: [ORGBZone]
    var colors: [UInt32]

    func mode(for effect: String) -> Int? {
        guard let names = rgbEffects.first(where: { $0.key == effect })?.modes else { return nil }
        for want in names {
            if let i = modes.firstIndex(where: { $0.name.lowercased() == want }) { return i }
        }
        return nil
    }

    var effect: String? {
        guard active < modes.count else { return nil }
        let n = modes[active].name.lowercased()
        if n == "direct", !colors.isEmpty, colors.allSatisfy({ $0 == 0 }) { return "off" }
        return rgbEffects.first { $0.modes.contains(n) }?.key
    }

    var color: String? {
        guard active < modes.count else { return nil }
        let m = modes[active]
        switch m.colorMode {
        case colorModePerLed: return (colors.first { $0 != 0 } ?? colors.first).map(ORGB.hex)
        case colorModeSpecific: return m.colors.first.map(ORGB.hex)
        default: return nil
        }
    }

    var view: RgbDevice {
        RgbDevice(index: index, name: name, kind: Int(kind),
                  effects: rgbEffects.map(\.key).filter { $0 == "off" || mode(for: $0) != nil },
                  mode: active < modes.count ? modes[active].name : "",
                  effect: effect, color: color, leds: colors.count)
    }
}

private struct Reader {
    let d: Data
    var p = 0
    init(_ d: Data) { self.d = d }
    mutating func take(_ n: Int) throws -> Data {
        guard p + n <= d.count else { throw ORGBError.bad("OpenRGB yanıtı eksik") }
        defer { p += n }
        return d.subdata(in: d.startIndex + p ..< d.startIndex + p + n)
    }
    mutating func u16() throws -> UInt16 { let b = try take(2); return UInt16(b[b.startIndex]) | UInt16(b[b.startIndex + 1]) << 8 }
    mutating func u32() throws -> UInt32 {
        let b = try take(4)
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[b.startIndex + $1]) << (8 * $1) }
    }
    mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }
    mutating func str() throws -> String {
        let n = Int(try u16())
        let b = try take(n)
        return String(decoding: b, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    }
}

private extension Data {
    mutating func u16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
}

/// Tek bir OpenRGB oturumu (bağlan, işini yap, kapat).
final class ORGB {
    static let ports: [UInt16] = [6743, 6742]
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "gozcu.openrgb")
    private(set) var proto: UInt32 = 0

    static func hex(_ c: UInt32) -> String { String(format: "#%02X%02X%02X", c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF) }

    /// "#RRGGBB" → OpenRGB rengi (0x00BBGGRR).
    static func color(_ s: String) -> UInt32? {
        let h = s.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        return ((v >> 16) & 0xFF) | (((v >> 8) & 0xFF) << 8) | ((v & 0xFF) << 16)
    }

    private init(host: String, port: UInt16) {
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    /// Bağlanır, `body`'yi çalıştırır, bağlantıyı kapatır. Tüm iş 8 saniyeyi geçerse iptal edilir.
    /// `version`: istenen protokol. Aygıt okuma 4 ile yapılır; profil ve ayar işleri 6 ister.
    static func session<T>(host: String, version: UInt32 = 4, _ body: @escaping (ORGB) async throws -> T) async throws -> T {
        var opened: ORGB?
        var lastError: Error = ORGBError.closed
        for port in ports {
            let c = ORGB(host: host, port: port)
            do { try await c.start(version); opened = c; break } catch { lastError = error }
        }
        guard let c = opened else { throw lastError }
        defer { c.conn.cancel() }
        return try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask { try await body(c) }
            g.addTask {
                try await Task.sleep(nanoseconds: 8_000_000_000)
                c.conn.cancel()
                throw ORGBError.timeout
            }
            let r = try await g.next()!
            g.cancelAll()
            return r
        }
    }

    private func start(_ version: UInt32) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            conn.stateUpdateHandler = { [conn] st in
                guard !done else { return }
                switch st {
                case .ready: done = true; k.resume()
                case .failed(let e), .waiting(let e): done = true; conn.cancel(); k.resume(throwing: e)
                case .cancelled: done = true; k.resume(throwing: ORGBError.closed)
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { [conn] in
                if !done { done = true; conn.cancel(); k.resume(throwing: ORGBError.timeout) }
            }
        }
        var name = Data("Gozcu".utf8); name.append(0)
        try await send(0, Pkt.clientName, name)
        var v = Data(); v.u32(version)
        try await send(0, Pkt.protocolVersion, v)
        var r = Reader(try await recv(Pkt.protocolVersion))
        proto = min(version, (try? r.u32()) ?? 0)
    }

    /// Sunucunun ACK yanıtını bekler; durum 0 değilse hata verir (3: izin yok).
    func expectAck(_ id: UInt32) async throws {
        while true {
            var r = Reader(try await recv(Pkt.ack))
            guard try r.u32() == id else { continue }
            let status = try r.u32()
            if status != 0 { throw ORGBError.bad("OpenRGB isteği reddetti (kod \(status))") }
            return
        }
    }

    func send(_ dev: Int, _ id: UInt32, _ data: Data = Data()) async throws {
        var p = Data("ORGB".utf8)
        p.u32(UInt32(dev)); p.u32(id); p.u32(UInt32(data.count)); p.append(data)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            conn.send(content: p, completion: .contentProcessed { e in e.map { k.resume(throwing: $0) } ?? k.resume() })
        }
    }

    private func read(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        return try await withCheckedThrowingContinuation { (k: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                if let e { k.resume(throwing: e) } else if let d, d.count == n { k.resume(returning: d) } else { k.resume(throwing: ORGBError.closed) }
            }
        }
    }

    /// İstenen yanıtı bekler; arada gelen "aygıt listesi değişti" bildirimlerini atlar.
    func recv(_ want: UInt32) async throws -> Data {
        while true {
            var h = Reader(try await read(16))
            guard try h.take(4) == Data("ORGB".utf8) else { throw ORGBError.bad("OpenRGB yanıtı bozuk") }
            _ = try h.u32()
            let id = try h.u32()
            let size = Int(try h.u32())
            guard size < 8 << 20 else { throw ORGBError.bad("OpenRGB yanıtı çok büyük") }
            let body = try await read(size)
            if id == want { return body }
        }
    }

    func devices() async throws -> [ORGBDevice] {
        try await send(0, Pkt.count)
        var r = Reader(try await recv(Pkt.count))
        let n = min(Int(try r.u32()), 64)
        var out: [ORGBDevice] = []
        for i in 0..<n {
            var v = Data(); v.u32(proto)
            try await send(i, Pkt.data, proto > 0 ? v : Data())
            out.append(try parse(i, try await recv(Pkt.data)))
        }
        return out
    }

    private func parse(_ index: Int, _ d: Data) throws -> ORGBDevice {
        var r = Reader(d)
        _ = try r.u32()
        let kind = try r.i32()
        let name = try r.str()
        if proto >= 1 { _ = try r.str() } // üretici
        for _ in 0..<4 { _ = try r.str() } // açıklama, sürüm, seri, konum
        let nModes = Int(try r.u16())
        let active = Int(max(0, try r.i32()))
        var modes: [ORGBMode] = []
        for _ in 0..<nModes {
            let mName = try r.str()
            let value = try r.i32()
            let flags = try r.u32()
            let sMin = try r.u32(), sMax = try r.u32()
            var bMin: UInt32 = 0, bMax: UInt32 = 0
            if proto >= 3 { bMin = try r.u32(); bMax = try r.u32() }
            let cMin = try r.u32(), cMax = try r.u32()
            let speed = try r.u32()
            var bright: UInt32 = 0
            if proto >= 3 { bright = try r.u32() }
            let dir = try r.u32()
            let cm = try r.u32()
            let nc = Int(try r.u16())
            var cols: [UInt32] = []
            for _ in 0..<nc { cols.append(try r.u32()) }
            modes.append(ORGBMode(name: mName, value: value, flags: flags, speedMin: sMin, speedMax: sMax, brightnessMin: bMin, brightnessMax: bMax,
                                  colorsMin: cMin, colorsMax: cMax, speed: speed, brightness: bright, direction: dir, colorMode: cm, colors: cols))
        }
        let nZones = Int(try r.u16())
        var zones: [ORGBZone] = []
        for _ in 0..<nZones {
            _ = try r.str()
            let zk = try r.i32()
            let lMin = try r.u32(), lMax = try r.u32(), lCount = try r.u32()
            _ = try r.take(Int(try r.u16())) // matris
            if proto >= 4 {
                let ns = Int(try r.u16())
                for _ in 0..<ns { _ = try r.str(); _ = try r.i32(); _ = try r.u32(); _ = try r.u32() }
            }
            zones.append(ORGBZone(kind: zk, ledsMin: lMin, ledsMax: lMax, ledsCount: lCount))
        }
        let nLeds = Int(try r.u16())
        for _ in 0..<nLeds { _ = try r.str(); _ = try r.u32() }
        let nc = Int(try r.u16())
        var colors: [UInt32] = []
        for _ in 0..<nc { colors.append(try r.u32()) }
        return ORGBDevice(index: index, kind: kind, name: name, active: active, modes: modes, zones: zones, colors: colors)
    }

    private func modeData(_ idx: Int, _ m: ORGBMode) -> Data {
        var d = Data()
        d.i32(Int32(idx))
        let n = Data((m.name + "\0").utf8)
        d.u16(UInt16(n.count)); d.append(n)
        d.i32(m.value); d.u32(m.flags); d.u32(m.speedMin); d.u32(m.speedMax)
        if proto >= 3 { d.u32(m.brightnessMin); d.u32(m.brightnessMax) }
        d.u32(m.colorsMin); d.u32(m.colorsMax); d.u32(m.speed)
        if proto >= 3 { d.u32(m.brightness) }
        d.u32(m.direction); d.u32(m.colorMode)
        d.u16(UInt16(m.colors.count)); m.colors.forEach { d.u32($0) }
        var out = Data(); out.u32(UInt32(d.count + 4)); out.append(d)
        return out
    }

    /// OpenRGB ASUS ARGB girişlerini 0 LED'le başlatır; bu durumda hiçbir komut fanlara ulaşmaz.
    /// Böyle girişleri kullanılabilir boya getirir. OpenRGB boyu kendi ayarına kaydeder.
    @discardableResult
    func fixZones(_ devs: [ORGBDevice], leds: UInt32 = 60) async throws -> Bool {
        var changed = false
        for d in devs {
            for (z, zone) in d.zones.enumerated() where zone.kind == 1 && zone.ledsCount == 0 && zone.ledsMax > zone.ledsMin {
                var p = Data(); p.i32(Int32(z)); p.i32(Int32(min(max(leds, max(zone.ledsMin, 1)), zone.ledsMax)))
                try await send(d.index, Pkt.resizeZone, p)
                changed = true
            }
        }
        if changed { try await Task.sleep(nanoseconds: 400_000_000) }
        return changed
    }

    func apply(_ d: ORGBDevice, effect: String, color: UInt32) async throws {
        var effect = effect, color = color
        if d.mode(for: effect) == nil, effect == "off" { effect = "static"; color = 0 }
        guard let mi = d.mode(for: effect) else { throw ORGBError.bad("\(d.name): bu efekt yok") }
        var m = d.modes[mi]
        var perLed = false
        if effect != "off", effect != "rainbow" {
            if m.flags & flagPerLed != 0 {
                m.colorMode = colorModePerLed; perLed = true
            } else if m.flags & flagModeSpecific != 0 {
                m.colorMode = colorModeSpecific
                m.colors = Array(repeating: color, count: max(m.colors.count, Int(m.colorsMin), 1))
            }
        }
        try await send(d.index, Pkt.updateMode, modeData(mi, m))
        if perLed {
            let n = max(d.zones.reduce(0) { $0 + Int($1.ledsCount) }, d.colors.count)
            if n > 0 {
                var p = Data(); p.u32(UInt32(6 + n * 4)); p.u16(UInt16(n))
                for _ in 0..<n { p.u32(color) }
                try await send(d.index, Pkt.updateLeds, p)
            }
        }
    }

    /// Mevcut ışık durumunu profil olarak kaydeder ve OpenRGB'yi açılışta ve uykudan dönüşte bu
    /// profili yükleyecek şekilde ayarlar. OpenRGB 1.1 bunu yalnız "yerel istemci" bayrağıyla
    /// bağlanan istemciye izin verir (protokol 6). Windows'ta 6743 yönlendirmesi bağlantıyı
    /// 127.0.0.1'den geçirdiği için sunucu bunu yerel sayar.
    static func saveProfile(host: String, name: String) async throws {
        try await session(host: host, version: 6) { c in
            guard c.proto >= 6 else { return }
            var f = Data(); f.u32(1 << 16 | 0x7F) // yerel istemci + profil/ayar yöneticisi desteği
            try await c.send(0, Pkt.clientFlags, f)
            try await c.expectAck(Pkt.clientFlags)
            var p = Data(name.utf8); p.append(0)
            try await c.send(0, Pkt.saveProfile, p)
            try await c.expectAck(Pkt.saveProfile)
            let off = ["enabled": false, "name": ""] as [String: Any]
            let on = ["enabled": true, "name": name] as [String: Any]
            let pm: [String: Any] = ["ProfileManager": [
                "exit_profile": off, "open_profile": off, "suspend_profile": off, "service_shutdown_profile": off,
                "service_startup_profile": on, "resume_profile": on,
            ]]
            var j = try JSONSerialization.data(withJSONObject: pm); j.append(0)
            try await c.send(0, Pkt.modifySettings, j)
            try await c.expectAck(Pkt.modifySettings)
            try await c.send(0, Pkt.saveSettings)
            try await c.expectAck(Pkt.saveSettings)
        }
    }
}

/// Bir makinenin ışık durumu; kart açıkken yoklanır.
@MainActor
final class LightsModel: ObservableObject {
    static let profile = "gozcu"

    @Published var devices: [RgbDevice] = []
    /// nil: henüz denenmedi; false: bu makinede OpenRGB'ye ulaşılamıyor
    @Published var reachable: Bool?
    @Published var message: String?
    @Published var busy = false

    let host: String

    init(url: String) {
        host = URL(string: url)?.host ?? ""
    }

    func refresh() async {
        guard !host.isEmpty else { reachable = false; return }
        do {
            let devs = try await ORGB.session(host: host) { c -> [ORGBDevice] in
                var d = try await c.devices()
                if try await c.fixZones(d) { d = try await c.devices() }
                return d
            }
            devices = devs.map(\.view)
            reachable = true
        } catch {
            if reachable == true { message = error.localizedDescription }
            if reachable == nil { reachable = false }
        }
    }

    /// `device` boşsa tüm aygıtlara uygular, sonra profili kaydeder.
    func apply(device: String, effect: String, color: String) async {
        let col = ORGB.color(color) ?? 0xFFFFFF
        busy = true
        defer { busy = false }
        do {
            let (done, errors) = try await ORGB.session(host: host) { c -> ([String], [String]) in
                var devs = try await c.devices()
                if try await c.fixZones(devs) { devs = try await c.devices() }
                var done: [String] = [], errors: [String] = []
                for d in devs where device.isEmpty || d.name == device {
                    do { try await c.apply(d, effect: effect, color: col); done.append(d.name) } catch { errors.append(error.localizedDescription) }
                }
                return (done, errors)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            var saved = true
            do { try await ORGB.saveProfile(host: host, name: LightsModel.profile) } catch { saved = false }
            let what: String = {
                switch effect {
                case "off": return "kapatıldı"
                case "rainbow": return "renk döngüsüne alındı"
                case "breathing": return "\(ORGB.hex(col)) nefes efektine alındı"
                default: return "\(ORGB.hex(col)) yapıldı"
                }
            }()
            message = done.isEmpty ? (errors.first ?? "Işık aygıtı bulunamadı")
                : "Işıklar \(what): \(done.joined(separator: ", "))" + (errors.isEmpty ? "" : ". Olmayanlar: \(errors.joined(separator: "; "))")
                    + (saved ? "" : ". Uyarı: ayar kalıcı kaydedilemedi, yeniden başlatınca dönebilir.")
        } catch {
            message = "Hata: \(error.localizedDescription)"
        }
        await refresh()
    }
}

/// OpenRGB ışıkları: kapat, renk, efekt. OpenRGB'ye ulaşılamayan makinelerde görünmez.
struct LightsCard: View {
    @ObservedObject var m: MachineState
    @StateObject private var model: LightsModel
    /// Boş: tüm aygıtlar
    @State private var target = ""
    @State private var effect = "static"
    @State private var picked = Color.red

    init(m: MachineState) {
        self.m = m
        _model = StateObject(wrappedValue: LightsModel(url: m.config.url))
    }

    static let swatches: [(String, String)] = [
        ("Kırmızı", "#FF0000"), ("Turuncu", "#FF6A00"), ("Sarı", "#FFD000"), ("Yeşil", "#00FF40"),
        ("Camgöbeği", "#00E5FF"), ("Mavi", "#0040FF"), ("Mor", "#9000FF"), ("Pembe", "#FF00A0"), ("Beyaz", "#FFFFFF"),
    ]

    var body: some View {
        Group {
            if model.reachable == true {
                Card { content }
            } else {
                // Boş bir Group ekrana gelmez ve .task hiç çalışmaz; bağlantı kurulana kadar yer tutucu.
                Color.clear.frame(height: 0)
            }
        }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Işıklar", icon: "lightbulb.led")
            ForEach(model.devices) { d in
                HStack(spacing: 10) {
                    Image(systemName: d.icon).frame(width: 22).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(d.name).lineLimit(1)
                        Text(d.kindName).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text(stateText(d)).font(.caption).foregroundStyle(.secondary)
                    Circle().fill(dotColor(d)).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Color.white.opacity(0.25)))
                    Button { send(d.name, "off") } label: { Image(systemName: "power") }
                        .buttonStyle(.borderless).help("\(d.name) ışığını kapat")
                }
                .font(.callout)
            }
            Divider().opacity(0.3)
            HStack {
                Picker("Aygıt", selection: $target) {
                    Text("Tümü").tag("")
                    ForEach(model.devices) { Text($0.name).tag($0.name) }
                }
                .frame(maxWidth: 260)
                Picker("Efekt", selection: $effect) {
                    ForEach(rgbEffects.filter { $0.key != "off" }, id: \.key) { Text($0.label).tag($0.key) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 300)
            }
            HStack(spacing: 8) {
                if effect == "rainbow" {
                    Button("Uygula") { send(target, effect) }
                } else {
                    ForEach(Self.swatches, id: \.1) { s in
                        Button { send(target, effect, s.1) } label: {
                            Circle().fill(Color(hex: s.1)).frame(width: 22, height: 22)
                                .overlay(Circle().stroke(Color.white.opacity(0.3)))
                        }
                        .buttonStyle(.plain).help(s.0)
                    }
                    ColorPicker("", selection: $picked, supportsOpacity: false).labelsHidden()
                    Button("Uygula") { send(target, effect, picked.hexString) }
                }
                Spacer()
                Button(role: .destructive) { send(target, "off") } label: {
                    Label(target.isEmpty ? "Hepsini kapat" : "Kapat", systemImage: "lightbulb.slash")
                }
                .tint(Theme.bad)
            }
            if let msg = model.message { Text(msg).font(.caption).foregroundStyle(.secondary) }
            Text("Seçim OpenRGB'de \"\(LightsModel.profile)\" profili olarak saklanır; bilgisayar yeniden başlayınca da uygulanır.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .disabled(model.busy)
    }

    private func stateText(_ d: RgbDevice) -> String {
        rgbEffects.first { $0.key == d.effect }?.label ?? d.mode
    }

    private func dotColor(_ d: RgbDevice) -> Color {
        if d.effect == "off" { return .black }
        if d.effect == "rainbow" { return .purple }
        return d.color.map { Color(hex: $0) } ?? .gray
    }

    private func send(_ device: String, _ effect: String, _ color: String = "") {
        Task { await model.apply(device: device, effect: effect, color: color) }
    }
}

extension Color {
    init(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let v = UInt32(h, radix: 16) ?? 0
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    var hexString: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}
