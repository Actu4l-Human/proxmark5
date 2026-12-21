import Foundation

public enum DesktopFixtures {
    static func data(_ name: String, _ type: String) throws -> Data {
        let bundle = Bundle.main.url(forResource: "PM5Desktop_PM5DesktopCore", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
        guard let url = bundle.url(forResource: name, withExtension: type, subdirectory: "Fixtures") else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try Data(contentsOf: url)
    }

    public static func status() throws -> BuildStatus { try JSONDecoder().decode(BuildStatus.self, from: data("status", "json")) }
    public static func device() throws -> DeviceSnapshot { try JSONDecoder().decode(DeviceSnapshot.self, from: data("device", "json")) }
    public static func preview() throws -> String { String(decoding: try data("preview", "txt"), as: UTF8.self) }
    public static func memory(_ name: String) throws -> MemoryFile { try MemoryFile.decode(data(name, "json")) }
}
