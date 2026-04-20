import Foundation

enum FileSize {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    static func formatted(bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        let doubleBytes = Double(bytes)
        let exp = min(Int(log2(doubleBytes) / 10), units.count - 1)
        let value = doubleBytes / pow(1024, Double(exp))
        if exp == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[exp])
    }

    static func transferRate(bytesPerSecond: Double) -> String {
        let formatted = Self.formatted(bytes: Int64(bytesPerSecond))
        return "\(formatted)/s"
    }
}
