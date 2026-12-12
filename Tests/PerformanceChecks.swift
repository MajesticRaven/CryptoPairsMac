import Foundation

@main
struct PerformanceChecks {
    private static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        precondition(result == KERN_SUCCESS)
        return Double(info.resident_size) / 1_048_576
    }

    static func main() throws {
        let now = Date()
        let markets = (0..<1336).map { Market(id: "ASSET\($0)/USD", base: "ASSET\($0)", quote: "USD", requestName: "ASSET\($0)USD") }
        let catalog = MarketCatalog(fetchedAt: now, markets: markets)
        let pairs = markets.suffix(100).map { TrackedPair(base: $0.base, quote: $0.quote) }
        let cross = TrackedPair(base: pairs[0].base, quote: pairs[1].base)
        let settings = AppSettings(pairs: pairs)
        let points = (0...288).map { HistoryPoint(date: now.addingTimeInterval(Double($0 - 288) * 300), value: Decimal(1000 + $0) / 123) }
        let history = MarketHistory(points: points, fetchedAt: now)
        let cache = HistoryCache(markets: Dictionary(uniqueKeysWithValues: markets.suffix(100).map { ($0.id, history) }))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("prices-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        try store.saveSettings(settings)
        try store.saveCatalog(catalog)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(cache).write(to: directory.appendingPathComponent("history.json"), options: .atomic)
        let directRoute = catalog.route(for: pairs[0])!
        let crossRoute = catalog.route(for: cross)!
        let quotes = Dictionary(uniqueKeysWithValues: pairs.map { ($0.id.uuidString, Quote(value: 2, receivedAt: now, isCalculated: false)) })
        try store.saveQuotes(quotes, for: pairs, errors: [:], message: nil, attemptedAt: now)
        func measure(_ label: String, _ count: Int, _ run: () throws -> Int) rethrows {
            var samples: [Double] = []
            var checksum = try run()
            for _ in 0..<count {
                let t = DispatchTime.now().uptimeNanoseconds
                checksum += try run()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - t)/1_000_000)
            }
            samples.sort()
            print(label, "median ms", samples[count/2], "p95 ms", samples[Int(Double(count)*0.95)], "checksum", checksum)
        }
        try measure("Cold snapshot", 8) { try SharedStore(directory: directory).readSnapshot().history.markets.count }
        try measure("Cold large widget", 12) { try SharedStore(directory: directory).readSnapshot(widgetSize: .large).history.markets.count }
        try measure("Warm snapshot", 24) { try store.readSnapshot().history.markets.count }
        func refresh() throws -> Int {
            let m = try store.readCatalog()!.uniqueMarketIDs(for: settings.pairs)
            let h = try store.readHistory()
            let t = Date()
            let q = quotes.mapValues { Quote(value: $0.value, receivedAt: t, isCalculated: false) }
            try store.saveQuotes(q, for: pairs, errors: [:], message: nil, attemptedAt: t)
            let s = try store.readSnapshot()
            return s.cache.quotes.count + h.markets.count + m.count + s.history.markets.count
        }
        try measure("Warm refresh disk work", 24, refresh)
        try measure("Save one market history", 10) {
            let update = MarketHistory(points: points, fetchedAt: Date())
            try store.saveHistory(update, for: markets.last!.id)
            return try store.readHistory().markets.count
        }
        let reopened = try SharedStore(directory: directory).readHistory()
        precondition(reopened.markets.count == pairs.count && reopened.markets.values.allSatisfy { $0.points.count == points.count })
        measure("100 routes", 100) { catalog.uniqueMarketIDs(for: pairs).count }
        measure("Direct chart", 250) { directRoute.history(from: cache.markets).count }
        measure("Cross chart", 250) { crossRoute.history(from: cache.markets).count }

        if CommandLine.arguments.contains("--stress") {
            for i in 1...1000 {
                let checksum = try refresh()
                precondition(checksum == 400)
                if i.isMultiple(of: 100) { print("Iteration", i, "resident MiB", residentMB()) }
            }
        }
    }
}
