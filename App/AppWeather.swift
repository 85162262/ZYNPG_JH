import CoreLocation
import Foundation

/// 天气页的渲染快照。
struct WeatherSnapshot {
    struct Day {
        let date: String
        let high: Int
        let low: Int
        let code: Int
    }

    var city = "定位中…"
    var isLocating = false
    var temperature = 0
    var feelsLike = 0
    var humidity = 0
    var wind = 0
    var code = 0
    var isDay = true
    var aqi = 0
    var pm25 = 0.0
    var pm10 = 0.0
    var days: [Day] = []
    var status = "正在获取天气…"
    var updatedAt = ""

    /// WMO 天气码转中文。
    var condition: String {
        switch code {
        case 0: return "晴"
        case 1: return "多云转晴"
        case 2: return "局部多云"
        case 3: return "阴"
        case 45, 48: return "有雾"
        case 51...57: return "毛毛雨"
        case 61...67: return "有雨"
        case 71...77: return "有雪"
        case 80...82: return "阵雨"
        case 85, 86: return "阵雪"
        case 95...99: return "雷阵雨"
        default: return "天气多变"
        }
    }

    var symbol: String {
        switch code {
        case 0: return isDay ? "sun.fill" : "moon.stars.fill"
        case 1, 2: return isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...57, 80...82: return "cloud.drizzle.fill"
        case 61...67: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }

    var aqiText: String {
        switch aqi {
        case ..<51: return "优"
        case ..<101: return "良"
        case ..<151: return "轻度污染"
        case ..<201: return "中度污染"
        case ..<301: return "重度污染"
        default: return "严重污染"
        }
    }

    /// 天气页不沿用车机的红涨绿跌：空气质量按通行 AQI 配色。
    var aqiColor: (r: Double, g: Double, b: Double) {
        switch aqi {
        case ..<51: return (0.36, 0.78, 0.49)
        case ..<101: return (0.95, 0.78, 0.25)
        case ..<151: return (0.98, 0.60, 0.20)
        case ..<201: return (0.95, 0.36, 0.30)
        default: return (0.72, 0.30, 0.55)
        }
    }
}

/// 定位 + Open-Meteo（天气 / 空气质量）的取数与缓存。
/// 权限未授权时退回预设城市，仍可用 ↑↓ 切换，不会卡在“定位中”。
final class AppWeatherService: NSObject, CLLocationManagerDelegate {
    static let shared = AppWeatherService()

    struct City {
        let name: String
        let latitude: Double
        let longitude: Double
    }

    /// 定位不可用时的兜底城市，按 ↑↓ 线性切换。
    static let cities: [City] = [
        City(name: "北京", latitude: 39.9042, longitude: 116.4074),
        City(name: "上海", latitude: 31.2304, longitude: 121.4737),
        City(name: "广州", latitude: 23.1291, longitude: 113.2644),
        City(name: "深圳", latitude: 22.5431, longitude: 114.0579),
        City(name: "杭州", latitude: 30.2741, longitude: 120.1551),
        City(name: "成都", latitude: 30.5728, longitude: 104.0668),
    ]

    private(set) var snapshot = WeatherSnapshot()
    var onUpdate: (() -> Void)?
    var onLog: ((String) -> Void)?

    private let manager = CLLocationManager()
    private var coordinate: (lat: Double, lon: Double)?
    private var usingPreset = false
    private var presetIndex = 1
    private var lastFetch = Date.distantPast
    private var fetching = false

    private struct Cache: Codable {
        let city: String
        let temperature: Int
        let feelsLike: Int
        let humidity: Int
        let wind: Int
        let code: Int
        let isDay: Bool
        let aqi: Int
        let pm25: Double
        let pm10: Double
        let days: [Day]
        let savedAt: TimeInterval
    }

    private struct Day: Codable {
        let date: String
        let high: Int
        let low: Int
        let code: Int
    }

    private struct ForecastResponse: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double
            let relative_humidity_2m: Int
            let apparent_temperature: Double
            let weather_code: Int
            let wind_speed_10m: Double
            let is_day: Int
        }
        struct Daily: Decodable {
            let time: [String]
            let temperature_2m_max: [Double]
            let temperature_2m_min: [Double]
            let weather_code: [Int]
        }
        let current: Current
        let daily: Daily
    }

    private struct AirResponse: Decodable {
        struct Current: Decodable {
            let us_aqi: Int?
            let pm2_5: Double?
            let pm10: Double?
        }
        let current: Current
    }

    private var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("WeatherCache.json", isDirectory: false)
    }

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    // MARK: - 交互

    /// 进入天气页：先显示缓存，再尝试定位刷新（30 分钟内不重复打网络）。
    func activate() {
        restoreCache()
        if Date().timeIntervalSince(lastFetch) > 30 * 60 {
            requestLocationOrFetch()
        }
    }

    /// 上下键切城市；只有当前是预设城市时才有意义。
    func moveCity(_ delta: Int) {
        usingPreset = true
        let count = Self.cities.count
        presetIndex = (presetIndex + delta + count) % count
        let city = Self.cities[presetIndex]
        coordinate = (city.latitude, city.longitude)
        onLog?("天气：切到 \(city.name)")
        refresh(force: true)
    }

    func refresh(force: Bool = true) {
        if force || Date().timeIntervalSince(lastFetch) > 30 * 60 {
            requestLocationOrFetch()
        }
    }

    private func requestLocationOrFetch() {
        if usingPreset, let coordinate {
            fetch(coordinate: coordinate)
            return
        }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .notDetermined:
            // App 原本就会为 Wi-Fi 名称申请定位；这里只在未决定时补一次请求。
            manager.requestWhenInUseAuthorization()
        default:
            usePreset(reason: "定位未授权")
        }
    }

    private func usePreset(reason: String) {
        usingPreset = true
        let city = Self.cities[presetIndex]
        coordinate = (city.latitude, city.longitude)
        snapshot.status = reason == "定位未授权" ? "\(reason) · ↑↓ 切换城市" : "正在获取天气…"
        onLog?("天气：\(reason)，使用预设城市 \(city.name)")
        fetch(coordinate: coordinate!)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if !usingPreset { manager.requestLocation() }
        case .denied, .restricted:
            if !usingPreset { usePreset(reason: "定位未授权") }
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        usingPreset = false
        fetch(coordinate: (location.coordinate.latitude, location.coordinate.longitude),
              location: location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        onLog?("天气：定位失败（\(error.localizedDescription)），改用预设城市")
        usePreset(reason: "定位失败")
    }

    // MARK: - 取数

    private func fetch(coordinate: (lat: Double, lon: Double), location: CLLocation? = nil) {
        guard !fetching else { return }
        fetching = true
        let lat = coordinate.lat
        let lon = coordinate.lon
        Task { [weak self] in
            guard let self else { return }
            defer { self.fetching = false }
            do {
                let weather = try await self.requestForecast(lat: lat, lon: lon)
                let air = try await self.requestAir(lat: lat, lon: lon)
                await MainActor.run {
                    self.apply(weather: weather, air: air, lat: lat, lon: lon, location: location)
                }
            } catch {
                await MainActor.run {
                    self.onLog?("天气：获取失败（\(error.localizedDescription)）")
                    if self.snapshot.days.isEmpty {
                        self.snapshot.status = "天气获取失败 · SET 重试 · ↑↓ 切换城市"
                        self.onUpdate?()
                    }
                }
            }
        }
    }

    private func requestForecast(lat: Double, lon: Double) async throws -> ForecastResponse {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,apparent_temperature,weather_code,wind_speed_10m,is_day"),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,weather_code"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "3"),
        ]
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        return try JSONDecoder().decode(ForecastResponse.self, from: data)
    }

    private func requestAir(lat: Double, lon: Double) async throws -> AirResponse {
        var components = URLComponents(string: "https://air-quality-api.open-meteo.com/v1/air-quality")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "current", value: "us_aqi,pm2_5,pm10"),
            URLQueryItem(name: "timezone", value: "auto"),
        ]
        let (data, _) = try await URLSession.shared.data(from: components.url!)
        return try JSONDecoder().decode(AirResponse.self, from: data)
    }

    @MainActor
    private func apply(weather: ForecastResponse, air: AirResponse,
                       lat: Double, lon: Double, location: CLLocation?) {
        let cityName: String
        if let location {
            cityName = reverseGeoName(for: location)
        } else if usingPreset {
            cityName = Self.cities[presetIndex].name
        } else {
            cityName = "当前位置"
        }

        let daily = weather.daily
        let days = (0..<min(3, daily.time.count)).map { index in
            WeatherSnapshot.Day(date: daily.time[index],
                                high: Int(daily.temperature_2m_max[index].rounded()),
                                low: Int(daily.temperature_2m_min[index].rounded()),
                                code: daily.weather_code[index])
        }

        snapshot.city = cityName
        snapshot.isLocating = false
        snapshot.temperature = Int(weather.current.temperature_2m.rounded())
        snapshot.feelsLike = Int(weather.current.apparent_temperature.rounded())
        snapshot.humidity = weather.current.relative_humidity_2m
        snapshot.wind = Int(weather.current.wind_speed_10m.rounded())
        snapshot.code = weather.current.weather_code
        snapshot.isDay = weather.current.is_day == 1
        snapshot.aqi = air.current.us_aqi ?? 0
        snapshot.pm25 = air.current.pm2_5 ?? 0
        snapshot.pm10 = air.current.pm10 ?? 0
        snapshot.days = days
        snapshot.status = ""
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        snapshot.updatedAt = formatter.string(from: Date())
        lastFetch = Date()

        saveCache(city: cityName, days: days)
        onLog?("天气：\(cityName) \(snapshot.temperature)° \(snapshot.condition)，AQI \(snapshot.aqi)")
        onUpdate?()
    }

    /// 不做反向地理编码请求：用位置管理器拿到的坐标匹配最近预设城市，
    /// 匹配不上就显示“当前位置”，省一次网络。
    private func reverseGeoName(for location: CLLocation) -> String {
        var best: (name: String, distance: CLLocationDistance)?
        for city in Self.cities {
            let target = CLLocation(latitude: city.latitude, longitude: city.longitude)
            let distance = location.distance(from: target)
            if best == nil || distance < best!.distance { best = (city.name, distance) }
        }
        if let best, best.distance < 80_000 { return best.name }
        return "当前位置"
    }

    // MARK: - 缓存

    private func restoreCache() {
        guard let url = cacheURL,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return }
        snapshot.city = cache.city
        snapshot.temperature = cache.temperature
        snapshot.feelsLike = cache.feelsLike
        snapshot.humidity = cache.humidity
        snapshot.wind = cache.wind
        snapshot.code = cache.code
        snapshot.isDay = cache.isDay
        snapshot.aqi = cache.aqi
        snapshot.pm25 = cache.pm25
        snapshot.pm10 = cache.pm10
        snapshot.days = cache.days.map { WeatherSnapshot.Day(date: $0.date, high: $0.high,
                                                             low: $0.low, code: $0.code) }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM月d日 HH:mm"
        snapshot.updatedAt = formatter.string(from: Date(timeIntervalSince1970: cache.savedAt))
        snapshot.status = ""
        lastFetch = Date(timeIntervalSince1970: cache.savedAt)
        onUpdate?()
    }

    private func saveCache(city: String, days: [WeatherSnapshot.Day]) {
        guard let url = cacheURL else { return }
        let cache = Cache(city: city,
                          temperature: snapshot.temperature,
                          feelsLike: snapshot.feelsLike,
                          humidity: snapshot.humidity,
                          wind: snapshot.wind,
                          code: snapshot.code,
                          isDay: snapshot.isDay,
                          aqi: snapshot.aqi,
                          pm25: snapshot.pm25,
                          pm10: snapshot.pm10,
                          days: days.map { Day(date: $0.date, high: $0.high, low: $0.low, code: $0.code) },
                          savedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
