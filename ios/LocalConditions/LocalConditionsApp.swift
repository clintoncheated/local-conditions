import AuthenticationServices
import Charts
import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit

@main
struct LocalConditionsApp: App {
    var body: some Scene {
        WindowGroup { Dashboard() }
    }
}

private let site = URL(string: "https://local-conditions.luxecardinal1026.chatgpt.site")!

private struct Reading: Decodable {
    let timestamp: Double
    let values: [String: Double]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let source = try container.decode([String: Field].self)
        values = source.compactMapValues(\.number)
        timestamp = values["dateutc"] ?? 0
    }

    init(timestamp: Double, values: [String: Double]) {
        self.timestamp = timestamp
        self.values = values
    }

    var date: Date { Date(timeIntervalSince1970: timestamp / 1000) }

    private struct Field: Decodable {
        let number: Double?
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            number = try? value.decode(Double.self)
        }
    }
}

private struct Warning: Decodable {
    let event: String
    let headline: String?
    let area: String?
    let until: String?
    let description: String?
    let instruction: String?
}

private struct AlertFeed: Decodable {
    let state: String
    let items: [Warning]?
}

private struct Weather: Decodable {
    let mode: String
    let latest: Reading?
    let history: [Reading]?
    let historyMessage: String?
    let alerts: AlertFeed?
}

private struct Account: Decodable {
    let connected: Bool
}

private struct Session: Decodable {
    let token: String
}

private enum API {
    struct Failure: LocalizedError {
        let status: Int
        let message: String
        var errorDescription: String? { message }
    }

    private struct ErrorBody: Decodable { let message: String }

    static func request<Result: Decodable>(
        _ path: String, method: String = "GET", token: String? = nil,
        body: [String: String]? = nil
    ) async throws -> Result {
        var request = URLRequest(url: URL(string: path, relativeTo: site)!)
        request.httpMethod = method
        request.timeoutInterval = 25
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data).message)
                ?? "Local Conditions couldn’t complete the request."
            throw Failure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: message)
        }
        return try JSONDecoder().decode(Result.self, from: data)
    }

    struct Acknowledgement: Decodable { let ok: Bool }
}

private enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Local Conditions",
        kSecAttrAccount as String: "Session"
    ]

    static func read() -> String? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) throws {
        let data = Data(token.utf8)
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard updated == errSecItemNotFound, SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw API.Failure(status: 0, message: "The iPhone couldn’t save your sign-in session.")
        }
    }

    static func clear() { SecItemDelete(query as CFDictionary) }
}

@MainActor
private final class Model: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var token = Keychain.read()
    @Published var connected = false
    @Published var weather: Weather?
    @Published var message: String?
    @Published var busy = false
    private var login: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }

    func signIn() {
        guard login == nil else { return }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard result == errSecSuccess else {
            message = "The iPhone couldn’t start a secure sign-in."
            return
        }
        let verifier = bytes.map { String(format: "%02x", $0) }.joined()
        let challenge = SHA256.hash(data: Data(verifier.utf8)).map { String(format: "%02x", $0) }.joined()
        var url = URLComponents(url: site.appendingPathComponent("iphone/link"), resolvingAgainstBaseURL: true)!
        url.queryItems = [URLQueryItem(name: "challenge", value: challenge)]
        let session = ASWebAuthenticationSession(url: url.url!, callbackURLScheme: "localconditions") { [weak self] callback, error in
            Task { @MainActor in
                guard let self else { return }
                self.login = nil
                guard let callback, callback.host == "linked",
                      let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "code" })?.value else {
                    if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                        self.message = "Sign-in couldn’t be completed."
                    }
                    return
                }
                do {
                    let session: Session = try await API.request("/api/iphone/exchange", method: "POST",
                        body: ["code": code, "verifier": verifier])
                    try Keychain.save(session.token)
                    self.token = session.token
                    await self.refresh()
                } catch { self.handle(error) }
            }
        }
        session.presentationContextProvider = self
        login = session
        if !session.start() {
            login = nil
            message = "The iPhone couldn’t open the sign-in screen."
        }
    }

    func refresh() async {
        guard let token, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let account: Account = try await API.request("/api/account", token: token)
            guard self.token == token else { return }
            connected = account.connected
            if account.connected {
                let next: Weather = try await API.request("/api/weather", token: token)
                guard self.token == token else { return }
                weather = next
            } else { weather = nil }
            message = nil
        } catch { if self.token == token { handle(error) } }
    }

    func connect(_ key: String) async {
        guard let token, !busy else { return }
        busy = true
        do {
            let _: API.Acknowledgement = try await API.request("/api/connect", method: "POST",
                token: token, body: ["apiKey": key])
            busy = false
            await refresh()
        } catch {
            busy = false
            handle(error)
        }
    }

    func disconnect() async {
        guard let token, !busy else { return }
        do {
            let _: API.Acknowledgement = try await API.request("/api/disconnect", method: "POST",
                token: token, body: [:])
            await refresh()
        } catch { handle(error) }
    }

    func signOut(delete: Bool) async {
        guard let token else { return }
        do {
            let _: API.Acknowledgement = try await API.request(
                delete ? "/api/iphone/account" : "/api/iphone/signout",
                method: delete ? "DELETE" : "POST", token: token)
            clearSession()
            message = nil
        } catch { handle(error) }
    }

    private func clearSession() {
        Keychain.clear()
        token = nil
        connected = false
        weather = nil
    }

    private func handle(_ error: Error) {
        if (error as? API.Failure)?.status == 401 { clearSession() }
        message = error.localizedDescription
    }
}

private struct Metric: Identifiable, Hashable {
    let id: String
    let title: String
    let kind: Kind

    enum Kind { case temperature, speed, rain, pressure, percent, uv, direction, solar, battery }

    func converted(_ value: Double, metric: Bool) -> Double {
        guard metric else { return value }
        switch kind {
        case .temperature: return (value - 32) * 5 / 9
        case .speed: return value * 1.609344
        case .rain: return value * 25.4
        case .pressure: return value * 33.86389
        default: return value
        }
    }

    func label(_ value: Double?, metric: Bool) -> String {
        guard let value, value.isFinite else { return "—" }
        let adjusted = converted(value, metric: metric)
        switch kind {
        case .temperature: return String(format: "%.0f%@", adjusted, metric ? " °C" : " °F")
        case .speed: return String(format: "%.1f%@", adjusted, metric ? " km/h" : " mph")
        case .rain: return String(format: "%.2f%@", adjusted, metric ? " mm" : " in")
        case .pressure: return String(format: "%.2f%@", adjusted, metric ? " hPa" : " inHg")
        case .percent: return String(format: "%.0f%%", adjusted)
        case .uv: return String(format: "%.0f", adjusted)
        case .direction: return String(format: "%.0f°", adjusted)
        case .solar: return String(format: "%.0f W/m²", adjusted)
        case .battery: return value == 0 ? "OK" : "Low"
        }
    }
}

private struct MetricGroup: Identifiable {
    let title: String
    let metrics: [Metric]
    var id: String { title }
}

private let metricGroups: [MetricGroup] = [
    .init(title: "Temperature", metrics: [
        .init(id: "tempf", title: "Outdoor temperature", kind: .temperature),
        .init(id: "feelsLike", title: "Feels like", kind: .temperature)
    ]),
    .init(title: "Humidity & dew point", metrics: [
        .init(id: "humidity", title: "Outdoor humidity", kind: .percent),
        .init(id: "dewPoint", title: "Dew point", kind: .temperature)
    ]),
    .init(title: "Wind", metrics: [
        .init(id: "windspeedmph", title: "Wind speed", kind: .speed),
        .init(id: "windgustmph", title: "Wind gust", kind: .speed),
        .init(id: "winddir", title: "Wind direction", kind: .direction),
        .init(id: "maxdailygust", title: "Strongest gust today", kind: .speed)
    ]),
    .init(title: "Rainfall", metrics: [
        .init(id: "dailyrainin", title: "Rain today", kind: .rain),
        .init(id: "hourlyrainin", title: "Rain this hour", kind: .rain),
        .init(id: "eventrainin", title: "Rain this event", kind: .rain),
        .init(id: "weeklyrainin", title: "Rain this week", kind: .rain),
        .init(id: "monthlyrainin", title: "Rain this month", kind: .rain),
        .init(id: "yearlyrainin", title: "Rain this year", kind: .rain),
        .init(id: "totalrainin", title: "Total rainfall", kind: .rain)
    ]),
    .init(title: "Pressure", metrics: [
        .init(id: "baromrelin", title: "Relative pressure", kind: .pressure),
        .init(id: "baromabsin", title: "Absolute pressure", kind: .pressure)
    ]),
    .init(title: "Sunlight & UV", metrics: [
        .init(id: "uv", title: "UV index", kind: .uv),
        .init(id: "solarradiation", title: "Solar radiation", kind: .solar)
    ]),
    .init(title: "Indoor conditions", metrics: [
        .init(id: "tempinf", title: "Indoor temperature", kind: .temperature),
        .init(id: "humidityin", title: "Indoor humidity", kind: .percent)
    ]),
    .init(title: "Station status", metrics: [
        .init(id: "battout", title: "Outdoor battery", kind: .battery)
    ])
]

private struct Dashboard: View {
    @StateObject private var model = Model()
    @AppStorage("metricUnits") private var metric = false
    @State private var settings = false
    @State private var apiKey = ""
    @State private var deleteConfirmation = false
    @State private var selected = metricGroups[0].metrics[0]
    @State private var hours = 24
    @Environment(\.scenePhase) private var scenePhase

    private let accent = Color(red: 1, green: 0.80, blue: 0.43)
    private var stationReady: Bool { model.token != nil && model.connected }
    private var demo: [Reading] {
        (0..<48).map { index in
            let temperature = 65.0 + sin(Double(index) / 6) * 8
            return Reading(timestamp: Date().timeIntervalSince1970 * 1000 - Double(47 - index) * 1_800_000,
                values: ["tempf": temperature, "feelsLike": temperature - 2, "humidity": 63, "windspeedmph": 8,
                         "dailyrainin": 0.12, "baromrelin": 30.06, "uv": 2])
        }
    }

    private func titleFont(_ style: Font.TextStyle) -> Font {
        .custom("VT323", size: style == .title ? 34 : 25, relativeTo: style)
    }

    private var values: [String: Double] {
        stationReady ? (model.weather?.latest?.values ?? [:]) : (demo.last?.values ?? [:])
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        brandBadge
                        temperature
                        if let message = model.message {
                            Label(message, systemImage: "exclamationmark.circle")
                                .font(.callout)
                        }
                        alerts
                        readings {
                            reader.scrollTo("station-history", anchor: .top)
                        }
                        history.id("station-history")
                    }
                    .padding()
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                }
            }
            .background {
                LinearGradient(colors: [Color(red: 0.66, green: 0.30, blue: 0.13),
                                        Color(red: 0.38, green: 0.18, blue: 0.30),
                                        Color(red: 0.12, green: 0.10, blue: 0.29)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            .toolbarBackground(Color(red: 0.48, green: 0.20, blue: 0.12), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { settings = true }
                }
            }
            .sheet(isPresented: $settings) { settingsView }
            .refreshable { await model.refresh() }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await model.refresh()
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(accent)
    }

    private var brandBadge: some View {
        HStack(spacing: 5) {
            Rectangle()
                .fill(Color(red: 1, green: 0.55, blue: 0.23))
                .frame(width: 7, height: 54)
            VStack(alignment: .leading, spacing: -2) {
                Text("LOCAL").foregroundStyle(accent)
                Text("CONDITIONS").foregroundStyle(.white)
            }
            .font(.custom("VT323", size: 32, relativeTo: .title2))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(red: 0.15, green: 0.13, blue: 0.38))
        .overlay { Rectangle().strokeBorder(accent, lineWidth: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Local Conditions")
        .accessibilityAddTraits(.isHeader)
    }

    private var temperature: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Outdoor temperature").font(titleFont(.headline))
            Text(metricGroups[0].metrics[0].label(values["tempf"], metric: metric))
                .font(.custom("VT323", size: 66, relativeTo: .largeTitle))
                .accessibilityAddTraits(.isHeader)
            Text("Feels like " + metricGroups[0].metrics[1].label(values["feelsLike"], metric: metric))
            if !stationReady {
                Text("Sample data").font(.caption)
                Button(model.token == nil ? "Sign in to connect" : "Connect station") {
                    if model.token == nil { model.signIn() } else { settings = true }
                }
                .buttonStyle(.borderedProminent)
            } else if let reading = model.weather?.latest, reading.timestamp > 0 {
                Text("Last reading · " + reading.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
            } else {
                Text(model.busy ? "Loading station data…" : "Waiting for a station reading.").font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(
            LinearGradient(colors: [Color(red: 0.58, green: 0.25, blue: 0.14), Color(red: 0.37, green: 0.18, blue: 0.37), .indigo],
                startPoint: .topLeading, endPoint: .bottomTrailing),
            in: Rectangle())
        .overlay { Rectangle().strokeBorder(accent.opacity(0.6), lineWidth: 1) }
        .foregroundStyle(.white)
    }

    private var alerts: some View {
        panel {
            Text("Special Regional Information").font(titleFont(.title2))
            if stationReady, let feed = model.weather?.alerts {
                if feed.state == "active" {
                    ForEach(Array((feed.items ?? []).enumerated()), id: \.offset) { _, alert in
                        DisclosureGroup(alert.event) {
                            Group {
                                if let headline = alert.headline { Text(headline).fontWeight(.semibold) }
                                if let area = alert.area { Text(area) }
                                if let raw = alert.until, let date = ISO8601DateFormatter().date(from: raw) {
                                    Text("Until " + date.formatted(date: .abbreviated, time: .shortened))
                                }
                                if let description = alert.description { Text(description) }
                                if let instruction = alert.instruction { Text(instruction) }
                            }
                            .padding(.top, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else {
                    Text(["clear": "All is clear",
                          "no-location": "Set a station location in AmbientWeather.net to see local alerts.",
                          "unsupported": "This station is outside National Weather Service alert coverage."][feed.state]
                         ?? "National Weather Service alerts are temporarily unavailable.")
                }
            } else {
                Text(stationReady ? "Checking local weather alerts…" : "Connect your station to see local alerts.")
            }
            Link("National Weather Service", destination: URL(string: "https://www.weather.gov/")!)
                .font(.caption)
        }
    }

    private var history: some View {
        let history = stationReady ? (model.weather?.history ?? []) : demo
        let end = stationReady ? (model.weather?.latest?.date ?? Date()) : Date()
        let start = end.addingTimeInterval(-Double(hours) * 3600)
        let points = history.filter { $0.date >= start && $0.date <= end && $0.values[selected.id] != nil }
            .sorted { $0.timestamp < $1.timestamp }
        return panel {
            Text(selected.title).font(titleFont(.title2))
            Picker("History range", selection: $hours) {
                Text("6h").tag(6); Text("12h").tag(12); Text("24h").tag(24)
            }
            .pickerStyle(.segmented)
            if points.isEmpty {
                Text(model.weather?.historyMessage ?? "No readings in this time range.")
            } else {
                Chart(Array(points.enumerated()), id: \.offset) { _, point in
                    LineMark(x: .value("Time", point.date),
                        y: .value(selected.title, selected.converted(point.values[selected.id] ?? 0, metric: metric)))
                    .foregroundStyle(accent)
                }
                .chartXScale(domain: start...end)
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 150)
                .accessibilityLabel("\(selected.title), last \(hours) hours")
            }
        }
    }

    private func readings(showHistory: @escaping () -> Void) -> some View {
        ForEach(metricGroups) { group in
            panel {
                Text(group.title)
                    .font(titleFont(.title2))
                    .foregroundStyle(accent)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.metrics) { item in
                    if item.kind == .battery {
                        readingRow(item)
                    } else {
                        Button {
                            selected = item
                            showHistory()
                        } label: {
                            readingRow(item)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(item == selected ? accent : Color.primary)
                        .accessibilityAddTraits(item == selected ? .isSelected : [])
                    }
                    if item != group.metrics.last { Divider() }
                }
            }
        }
    }

    private func readingRow(_ item: Metric) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(item.title)
            Spacer()
            Text(item.label(values[item.id], metric: metric)).monospacedDigit()
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 0.15, green: 0.17, blue: 0.42), in: Rectangle())
            .overlay { Rectangle().strokeBorder(accent.opacity(0.45), lineWidth: 1) }
    }

    private var settingsView: some View {
        NavigationStack {
            Form {
                Section("Units") {
                    Toggle("Metric units", isOn: $metric)
                }
                Section("Station account") {
                    if let message = model.message { Text(message).foregroundStyle(.secondary) }
                    if model.token != nil {
                        SecureField("Ambient Weather account API key", text: $apiKey)
                            .textContentType(.none)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(model.connected ? "Update API key" : "Connect station") {
                            let submitted = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task {
                                await model.connect(submitted)
                                if model.message == nil { apiKey = "" }
                            }
                        }
                        .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
                        if model.connected {
                            Button("Disconnect station", role: .destructive) { Task { await model.disconnect() } }
                        }
                        Button("Sign out") { Task { await model.signOut(delete: false) } }
                        Button("Delete Local Conditions data", role: .destructive) { deleteConfirmation = true }
                    } else {
                        Button("Sign in to Local Conditions") { model.signIn() }
                    }
                    Link("Ambient Weather account settings", destination: URL(string: "https://ambientweather.net/account")!)
                    Link("Privacy policy", destination: site.appendingPathComponent("privacy"))
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { settings = false } }
            .confirmationDialog("Delete your Local Conditions data?", isPresented: $deleteConfirmation, titleVisibility: .visible) {
                Button("Delete data", role: .destructive) { Task { await model.signOut(delete: true) } }
            } message: {
                Text("This removes your saved station connection and signs out linked iPhones. Your Ambient Weather and ChatGPT accounts are unaffected.")
            }
        }
    }
}
