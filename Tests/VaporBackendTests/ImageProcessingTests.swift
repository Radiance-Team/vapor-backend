@testable import VaporBackend
import Foundation
import Testing
import Vapor

@Suite("Image processing", .serialized)
struct ImageProcessingTests {
    @Test("Default and explicit policies strip metadata and retain image pixels")
    func imagePolicies() throws {
        let name = "IMAGE_PROCESSING_DEFAULT_POLICY"
        let previous = Environment.get(name)
        defer {
            if let previous { setenv(name, previous, 1) } else { unsetenv(name) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.ppm")
        let output = directory.appendingPathComponent("output.ppm")
        try Data("P3\n# private metadata\n2 1\n255\n255 0 0 0 255 0\n".utf8).write(to: input)
        let expected = Data("P6\n2 1\n255\n".utf8) + Data([255, 0, 0, 0, 255, 0])
        for (value, policy): (String?, ImageProcessing.Policy?) in [
            (nil, nil), ("standard", nil), ("preserveColorSpace", nil), ("unknown", nil),
            ("preserveColorSpace", .standard), ("standard", .preserveColorSpace)
        ] {
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
            try ImageProcessing.process(inputPath: input.path, outputPath: output.path, policy: policy)
            #expect(try Data(contentsOf: output) == expected)
        }
    }
}
