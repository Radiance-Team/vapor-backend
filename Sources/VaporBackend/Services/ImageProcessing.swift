import Foundation
import Vapor

/// Prepares local images for upload.
enum ImageProcessing {
    /// The treatment to apply to an uploaded image.
    enum Policy: String {
        /// Auto-orients the image and removes metadata without an explicit color-space conversion.
        case standard
        /// Auto-orients and removes metadata while explicitly retaining the detected color space.
        case preserveColorSpace
    }

    /// Writes a processed copy of an image to a local file.
    ///
    /// - Parameters:
    ///   - inputPath: The readable source image's filesystem path.
    ///   - outputPath: The destination path, whose extension selects the output format.
    ///   - policy: The image treatment to apply, or `nil` to use `IMAGE_PROCESSING_DEFAULT_POLICY`,
    ///     which falls back to ``Policy/standard`` when the environment value is unset or unrecognized.
    /// - Throws: HTTP 500 if ImageMagick cannot start or process the image.
    /// - Important: This call blocks until processing finishes. The caller must create and remove
    ///   temporary files and provide a distinct, writable output path.
    static func process(inputPath: String, outputPath: String, policy: Policy? = nil) throws {
        let policy = policy ?? Environment.get("IMAGE_PROCESSING_DEFAULT_POLICY").flatMap(Policy.init(rawValue:)) ?? .standard
        var arguments = [inputPath, "-auto-orient"]
        if policy == .preserveColorSpace {
            let colorSpace = try run(arguments: ["-format", "%[colorspace]", inputPath], identify: true)
            arguments += ["-colorspace", colorSpace.isEmpty ? "sRGB" : colorSpace]
        }
        arguments += ["-strip", outputPath]
        _ = try run(arguments: arguments)
    }

    private static func run(arguments: [String], identify: Bool = false) throws -> String {
        let paths = ["/opt/homebrew/bin/magick", "/usr/local/bin/magick", "/usr/bin/magick", "/bin/magick"]
        let process = Process()
        if let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = (identify ? ["identify"] : []) + arguments
        } else {
            let legacyPath = identify ? "/usr/bin/identify" : "/usr/bin/convert"
            if FileManager.default.isExecutableFile(atPath: legacyPath) {
                process.executableURL = URL(fileURLWithPath: legacyPath)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = ["magick"] + (identify ? ["identify"] : []) + arguments
                var environment = ProcessInfo.processInfo.environment
                let searchPath = environment["PATH"] ?? ""
                environment["PATH"] = "/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:/usr/local/bin:/usr/bin:/bin:" + searchPath
                process.environment = environment
            }
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        // Keep identify's stdout limited to the color-space value.
        if !identify { process.standardError = pipe }
        do {
            try process.run()
        } catch {
            Logger(label: "VaporBackend.Images").error("ImageMagick could not start: \(error)")
            throw Abort(.internalServerError, reason: "Image processing is temporarily unavailable")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            Logger(label: "VaporBackend.Images").error("ImageMagick exited with status \(process.terminationStatus): \(output)")
            throw Abort(.internalServerError, reason: "The image could not be processed. Please try another image")
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
