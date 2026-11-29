import CoreGraphics
import XCTest
@testable import DiscImageStudioKit

/// Runs the app's command building and response decoding against the real engine. Set
/// DISC_IMAGE_STUDIO_CLI to the built CLI to enable these; without it they are skipped.
final class EngineIntegrationTests: XCTestCase {
    private var runner: CLIRunner!
    private var directory: URL!

    override func setUpWithError() throws {
        let path = ProcessInfo.processInfo.environment["DISC_IMAGE_STUDIO_CLI"] ?? ""
        try XCTSkipIf(path.isEmpty, "Set DISC_IMAGE_STUDIO_CLI to run engine tests.")
        runner = CLIRunner(executableURL: URL(fileURLWithPath: path))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("dis-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    /// A black disc on white, off-centre, so a preview that ignored the picture would show.
    private func writePicture() throws -> String {
        let size = 512
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillEllipse(in: CGRect(x: 280, y: 280, width: 200, height: 200))
        let url = directory.appendingPathComponent("picture.png")
        try DesignComposer.writePNG(context.makeImage()!, to: url)
        return url.path
    }

    private func document(_ family: DiscFamily, _ geometry: ProjectGeometry) -> ProjectDocument {
        ProjectDocument(
            name: "Test", discFamily: family, geometry: geometry,
            layers: [ProjectLayer(name: "Layer", imagePath: "/tmp/p.png", translateXMm: 1, rotationDeg: 30, scale: 1.2)],
            outputs: ProjectOutputs(outputPath: "/tmp/out", volumeLabel: "LABEL"),
            createdUtc: "2026-11-03T15:13:00.1234567+00:00",
            modifiedUtc: ISO8601DateFormatter().string(from: Date()),
            tone: .photo,
            bluRay: family == .bd ? ProjectBluRaySettings(invertMapping: true) : nil
        )
    }

    private var geometries: [(DiscFamily, ProjectGeometry)] {
        [
            (.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 24.9, sectors: 2000)),
            (.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.1, sectors: 1600)),
            (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.1, sectors: 6400)),
        ]
    }

    /// True if the PNG shows both dark and light disc area, so it isn't blank.
    private func assertHasContent(_ file: String, line: UInt = #line) throws {
        let image = try XCTUnwrap(DesignComposer.loadImage(path: file), "no image at \(file)", line: line)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        XCTAssertGreaterThan(Set(pixels).count, 1, "\(file) is a single flat colour", line: line)
    }

    // MARK: File compatibility

    func testEngineAcceptsProjectsSavedByTheMacAppForEveryFamily() async throws {
        for (family, geometry) in [
            (DiscFamily.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_849)),
            (.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104)),
            (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392)),
        ] {
            let file = directory.appendingPathComponent("\(family.rawValue).discproj")
            try document(family, geometry).save(to: file)
            _ = try await runner.capture(["gui-project-validate", "--input", file.path])
            XCTAssertEqual(try ProjectDocument.load(from: file).discFamily, family)
        }
    }

    /// Windows can set these, and a project the Mac app saves must not lose them.
    func testWindowsOnlyProjectSettingsSurviveASave() async throws {
        let file = directory.appendingPathComponent("windows.discproj")
        var original = document(.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104, usableSectors: 2_294_000))
        original.outputs.dvdReadCompatibility = true
        original.outputs.outerRingBleed = true
        original.outputs.dvdReadCompatibilityMode = "write-safe-strong-v1"
        try original.save(to: file)
        _ = try await runner.capture(["gui-project-validate", "--input", file.path])
        let loaded = try ProjectDocument.load(from: file)
        XCTAssertEqual(loaded.geometry.usableSectors, 2_294_000)
        XCTAssertEqual(loaded.outputs.dvdReadCompatibility, true)
        XCTAssertEqual(loaded.outputs.outerRingBleed, true)
        XCTAssertEqual(loaded.outputs.dvdReadCompatibilityMode, "write-safe-strong-v1")
    }

    func testEngineRejectsAnInvalidProjectWithItsOwnMessage() async throws {
        let file = directory.appendingPathComponent("bad.discproj")
        try document(.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 33)).save(to: file)
        do {
            _ = try await runner.capture(["gui-project-validate", "--input", file.path])
            XCTFail("A Blu-ray sector count that isn't a multiple of 32 should be rejected.")
        } catch let failure as CLIFailure {
            XCTAssertTrue(failure.message.contains("32"), failure.message)
            XCTAssertFalse(failure.message.hasPrefix("error:"))
        }
    }

    func testPresetsDecodeForEveryFamilyWithPlausibleGeometry() async throws {
        let catalog = try await runner.json(DiscPresetCatalog.self, ["gui-presets", "--user-file", path("missing.json")])
        for family in DiscFamily.allCases {
            let presets = catalog.presets(for: family)
            XCTAssertFalse(presets.isEmpty, family.label)
            for preset in presets {
                XCTAssertGreaterThan(preset.geometry.sectors, 0, preset.id)
                XCTAssertGreaterThan(preset.geometry.outerRadiusMm, preset.geometry.innerRadiusMm, preset.id)
            }
        }
    }

    func testUserPresetRoundTripsAndKeepsPrecision() async throws {
        let file = path("presets.json")
        _ = try await runner.capture(["gui-preset-save", "--user-file", file, "--id", "mine", "--name", "My disc",
                                      "--family", "dvd", "--sectors", "2295104", "--r0", "23.991460627731737", "--r1", "57.9",
                                      "--pitch-linear", "-3.9256854319227684E-05"])
        let catalog = try await runner.json(DiscPresetCatalog.self, ["gui-presets", "--user-file", file])
        let preset = try XCTUnwrap(catalog.presets(for: .dvd).first { $0.id == "mine" })
        XCTAssertEqual(preset.geometry.innerRadiusMm, 23.991460627731737)
        XCTAssertEqual(preset.geometry.pitchLinear, -3.9256854319227684E-05)
    }

    /// These radii only line up on a real disc at full precision, so a rounded value anywhere
    /// between the preset file and the engine's arguments would warp the picture.
    func testFujifilmPresetReachesTheEngineWithExactRadii() async throws {
        let catalog = try await runner.json(DiscPresetCatalog.self, ["gui-presets", "--user-file", path("missing.json")])
        let preset = try XCTUnwrap(catalog.presets(for: .dvd).first { $0.id == "fujifilm-dvd-r-prodisc-f02" })
        XCTAssertEqual(preset.geometry.sectors, 2_295_104)
        XCTAssertEqual(preset.geometry.innerRadiusMm, 23.86333)
        XCTAssertEqual(preset.geometry.outerRadiusMm, 57.931948)

        let settings = DiscJobSettings(family: .dvd, geometry: preset.geometry, tone: .photo, invertMapping: false,
                                       outputs: ProjectOutputs(outputPath: path("disc.iso"), volumeLabel: ""))
        let arguments = CommandBuilder.generate(settings, compositePath: path("art.png"))
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--inner-radius-mm")! + 1], "23.86333")
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--outer-radius-mm")! + 1], "57.931948")
        XCTAssertEqual(arguments[arguments.firstIndex(of: "--total-sectors")! + 1], "2295104")
    }

    // MARK: Generation and previews

    func testGenerateAndPreviewEveryFamilyWithTheAppsArguments() async throws {
        let picture = try writePicture()
        for (family, geometry) in geometries {
            let name = family.rawValue
            let output = path(family == .cd ? "\(name).wav" : "\(name).iso")
            let settings = DiscJobSettings(family: family, geometry: geometry, tone: .photo, invertMapping: false,
                                           outputs: ProjectOutputs(outputPath: output, volumeLabel: ""))
            let measured = MeasuredGeometry(geometry: geometry)

            _ = try await runner.capture(CommandBuilder.generate(settings, compositePath: picture))
            XCTAssertTrue(FileManager.default.fileExists(atPath: output), "\(name) output")

            let tone = path("\(name)-tone.png")
            _ = try await runner.capture(CommandBuilder.tonePreview(settings, sourcePath: picture, outputPath: tone))
            try assertHasContent(tone)

            let projection = path("\(name)-projection.png")
            _ = try await runner.capture(CommandBuilder.projection(settings, measured: measured, sourcePath: picture, outputPath: projection, size: 256, samplesPerSector: 8, drawing: nil))
            try assertHasContent(projection)

            let info = try await runner.json(ArtifactInfo.self, ["gui-artifact-info", "--family", name, "--input", output])
            XCTAssertTrue(info.hasSidecar, "\(name) sidecar")

            let readback = path("\(name)-readback.png")
            _ = try await runner.capture(CommandBuilder.readback(settings, measured: measured, artifactPath: output, outputPath: readback, size: 256, samplesPerSector: 8))
            try assertHasContent(readback)
        }
    }

    func testFilesOnDiscProducePlansAndOverlayForEveryFamily() async throws {
        let picture = try writePicture()
        let files = directory.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try "hello".write(to: files.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        for (family, geometry) in [
            (DiscFamily.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 24.9, sectors: 2000)),
            (.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.1, sectors: 1600)),
            (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.1, sectors: 6400)),
        ] {
            let settings = DiscJobSettings(family: family, geometry: geometry, tone: .photo, invertMapping: false,
                                           outputs: ProjectOutputs(outputPath: path("\(family.rawValue)-files.iso"), dataDirectory: files.path, volumeLabel: "", filesAtOuterRing: false))
            let measured = MeasuredGeometry(geometry: geometry)
            let plan = try await runner.json(DrawingPlan.self, CommandBuilder.drawingPlan(settings))
            XCTAssertGreaterThan(plan.start, 0, "\(family.label) files go before the picture")
            XCTAssertLessThanOrEqual(plan.end, geometry.sectors)

            let preview = path("\(family.rawValue)-files.png")
            _ = try await runner.capture(CommandBuilder.projection(settings, measured: measured, sourcePath: picture, outputPath: preview, size: 256, samplesPerSector: 8, drawing: (plan.start, plan.end)))
            _ = try await runner.capture(CommandBuilder.overlay(settings, measured: measured, path: preview, drawing: (plan.start, plan.end)))
            try assertHasContent(preview)

            _ = try await runner.capture(CommandBuilder.generate(settings, compositePath: picture))
            let info = try await runner.json(ArtifactInfo.self, ["gui-artifact-info", "--family", family.rawValue, "--input", settings.outputs.outputPath])
            XCTAssertTrue(info.hasFileRegion, "\(family.label) file region is recorded")
            XCTAssertEqual(info.drawingStart, plan.start, family.label)
        }
    }

    func testProgressArrivesAsDataDuringGeneration() async throws {
        let picture = try writePicture()
        let settings = DiscJobSettings(family: .cd, geometry: ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 24.9, sectors: 2000), tone: .photo, invertMapping: false,
                                       outputs: ProjectOutputs(outputPath: path("progress.wav"), volumeLabel: ""))
        let job = try runner.start(CommandBuilder.generate(settings, compositePath: picture))
        var fractions: [Double] = []
        for await event in job.events {
            if case .progress(let progress) = event, let fraction = progress.fraction { fractions.append(fraction) }
        }
        let result = await job.wait()
        XCTAssertTrue(result.succeeded)
        XCTAssertFalse(fractions.isEmpty)
        XCTAssertEqual(fractions.last, 1)
    }

    func testCancellingARealJobStopsItSoonAndLeavesNoFinishedOutput() async throws {
        let picture = try writePicture()
        // A full-size Blu-ray takes far longer than this test waits.
        let output = path("cancel.iso")
        let settings = DiscJobSettings(family: .bd, geometry: ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392), tone: .photo, invertMapping: false,
                                       outputs: ProjectOutputs(outputPath: output, volumeLabel: ""))
        let job = try runner.start(CommandBuilder.generate(settings, compositePath: picture))
        for await event in job.events {
            if case .progress = event { break }
        }
        let began = Date()
        job.cancel()
        let result = await job.wait()
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output), "a cancelled job must not leave a file that looks finished")
    }

    // MARK: Calibration

    func testCalibrationResponsesDecodeAcrossTheWholeWorkflow() async throws {
        let session = path("cd.calibration.json")
        let created = try await runner.json(CalibrationSessionInfo.self, [
            "gui-calibration-create", "--session", session, "--family", "cd", "--r0", "24.5", "--r1", "56.8", "--sectors", "359849",
        ])
        XCTAssertEqual(created.parameters.family, .cd)
        XCTAssertEqual(created.parameters.sectors, 359_849)
        XCTAssertNil(created.photo)

        let target = path("target.png")
        _ = try await runner.capture(["gui-calibration-render", "--session", session, "--output", target, "--size", "300"])
        try assertHasContent(target)

        // A real photo goes in, so the session's own validation applies to what the app sends.
        let picture = try writePicture()
        let ring = { (radius: Double) in
            (0..<8).map { i -> CalibrationPoint in
                let a = Double(i) * .pi / 4
                return CalibrationPoint(x: 256 + radius * cos(a), y: 256 + radius * sin(a))
            }
        }
        let rectifyRequest = directory.appendingPathComponent("rectify.json")
        try JSONEncoder().encode(PhotoRectifyRequest(outer: ring(220), hole: ring(28), physicalOuterRadiusMm: 60)).write(to: rectifyRequest)
        let rectified = try await runner.json(PhotoRectifyResult.self, [
            "gui-photo-rectify", "--request", rectifyRequest.path, "--input", picture, "--output", path("rectified.png"),
        ])
        XCTAssertTrue(rectified.succeeded, rectified.message)
        XCTAssertEqual(rectified.canvasRadiusMm, 63)
        try assertHasContent(path("rectified.png"))

        // Too few points: the engine must answer with a decodable failure, not an error.
        let photo = CalibrationPhoto(
            imagePngBase64: try Data(contentsOf: URL(fileURLWithPath: picture)).base64EncodedString(),
            outerBoundary: ring(220), holeBoundary: ring(28), physicalOuterRadiusMm: 60,
            rectificationConfirmed: true,
            traces: [CalibrationCrossTrace(points: [CalibrationPoint(x: 30, y: 1), CalibrationPoint(x: 40, y: 2)])]
        )
        let saveRequest = directory.appendingPathComponent("save.json")
        try JSONEncoder().encode(CalibrationSaveRequest(photo: photo, radiusRangeMm: 0.02, autoRange: true, fitDvdPitch: true)).write(to: saveRequest)
        _ = try await runner.capture(["gui-calibration-save", "--session", session, "--request", saveRequest.path])

        let outcome = try await runner.json(CalibrationFitOutcome.self, ["gui-calibration-fit", "--session", session])
        XCTAssertFalse(outcome.succeeded)
        XCTAssertFalse(outcome.warnings.isEmpty)

        let reopened = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", session])
        XCTAssertEqual(reopened.photo?.traces.first?.points.count, 2)
        XCTAssertEqual(reopened.fitOptions?.autoRange, true)
    }

    func testCalibrationCreateWorksWithTheAppsArgumentsForEveryFamily() async throws {
        for (family, geometry) in [
            (DiscFamily.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_849)),
            (.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104)),
            (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392)),
        ] {
            var arguments = ["gui-calibration-create", "--session", path("\(family.rawValue).calibration.json")]
                + CommandBuilder.helperGeometry(family, geometry)
            if family == .dvd { arguments += ["--sectors", String(geometry.sectors)] }
            if family == .bd { arguments += ["--invert", "false"] }
            let created = try await runner.json(CalibrationSessionInfo.self, arguments)
            XCTAssertEqual(created.parameters.family, family)
            XCTAssertEqual(created.parameters.sectors, geometry.sectors)
        }
    }

    func testCalibrationGeneratePublishesTheImageAndItsRecordTogether() async throws {
        let session = path("small.calibration.json")
        _ = try await runner.capture(["gui-calibration-create", "--session", session, "--family", "cd",
                                      "--r0", "24.5", "--r1", "25.5", "--sectors", "2000"])
        let output = path("small.wav")
        _ = try await runner.capture(["gui-calibration-generate", "--session", session, "--output", output])
        XCTAssertTrue(FileManager.default.fileExists(atPath: output))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("small.calibration.json")))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(".calibration-") }
        XCTAssertEqual(leftovers, [])
    }

    // MARK: Cubic pitch on CD and Blu-ray

    private let pitched = (linear: 0.1234567890123, quadratic: -3.9256854319227684E-02, cubic: 0.0123)

    private func pitchedGeometry(_ family: DiscFamily, pitch: Bool = true) -> ProjectGeometry {
        let g = family == .cd
            ? ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 25.5, sectors: 4000)
            : ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 25, sectors: 32000)
        guard pitch else { return g }
        return ProjectGeometry(innerRadiusMm: g.innerRadiusMm, outerRadiusMm: g.outerRadiusMm, sectors: g.sectors,
                               pitchLinear: pitched.linear, pitchQuadratic: pitched.quadratic, pitchCubic: pitched.cubic)
    }

    private func pixels(_ file: String) throws -> [UInt8] {
        let image = try XCTUnwrap(DesignComposer.loadImage(path: file, maxSize: 8192))
        var data = [UInt8](repeating: 0, count: image.width * image.height)
        let context = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    /// The whole path a project takes: the coefficients have to arrive exactly, be recorded with
    /// the file, and change what the previews show.
    func testPitchedCdAndBluRayProjectsGenerateAndPreviewWithTheirCoefficients() async throws {
        let picture = try writePicture()
        for family in [DiscFamily.cd, .bd] {
            let name = family.rawValue
            let output = path(family == .cd ? "\(name)-pitch.wav" : "\(name)-pitch.iso")
            let geometry = pitchedGeometry(family)
            let settings = DiscJobSettings(family: family, geometry: geometry, tone: .photo, invertMapping: false,
                                           outputs: ProjectOutputs(outputPath: output, volumeLabel: ""))
            let plain = DiscJobSettings(family: family, geometry: pitchedGeometry(family, pitch: false), tone: .photo, invertMapping: false,
                                        outputs: ProjectOutputs(outputPath: path("\(name)-plain.bin"), volumeLabel: ""))

            _ = try await runner.capture(CommandBuilder.generate(settings, compositePath: picture))
            let info = try await runner.json(ArtifactInfo.self, ["gui-artifact-info", "--family", name, "--input", output])
            XCTAssertEqual(info.pitchLinear, pitched.linear, name)
            XCTAssertEqual(info.pitchQuadratic, pitched.quadratic, name)
            XCTAssertEqual(info.pitchCubic, pitched.cubic, name)
            XCTAssertEqual(info.innerRadiusMm, geometry.innerRadiusMm, name)
            XCTAssertEqual(info.sectors, geometry.sectors, name)

            // A generated file reads back the same through its own geometry, and differently
            // through a disc with no pitch shape, which shows the coefficients took effect.
            let readback = path("\(name)-readback.png"), flat = path("\(name)-readback-flat.png")
            _ = try await runner.capture(CommandBuilder.readback(settings, measured: MeasuredGeometry(geometry: geometry), artifactPath: output, outputPath: readback, size: 512, samplesPerSector: 8))
            _ = try await runner.capture(CommandBuilder.readback(plain, measured: MeasuredGeometry(geometry: plain.geometry), artifactPath: output, outputPath: flat, size: 512, samplesPerSector: 8))
            try assertHasContent(readback)
            XCTAssertNotEqual(try pixels(readback), try pixels(flat), "\(name) read-back ignored the measured pitch")

            for (label, arguments) in [
                ("projection", { (o: String) in CommandBuilder.projection(settings, measured: MeasuredGeometry(geometry: geometry), sourcePath: picture, outputPath: o, size: 512, samplesPerSector: 8, drawing: nil) }),
                ("measured projection", { (o: String) in CommandBuilder.projection(plain, measured: MeasuredGeometry(geometry: geometry), sourcePath: picture, outputPath: o, size: 512, samplesPerSector: 8, drawing: nil) }),
            ] {
                let pitchedFile = path("\(name)-\(label)-p.png"), plainFile = path("\(name)-\(label)-z.png")
                _ = try await runner.capture(arguments(pitchedFile))
                _ = try await runner.capture(CommandBuilder.projection(plain, measured: MeasuredGeometry(geometry: plain.geometry), sourcePath: picture, outputPath: plainFile, size: 512, samplesPerSector: 8, drawing: nil))
                XCTAssertNotEqual(try pixels(pitchedFile), try pixels(plainFile), "\(name) \(label) ignored the pitch")
            }

            let tone = path("\(name)-tone-p.png"), toneFlat = path("\(name)-tone-z.png")
            _ = try await runner.capture(CommandBuilder.tonePreview(settings, sourcePath: picture, outputPath: tone))
            _ = try await runner.capture(CommandBuilder.tonePreview(plain, sourcePath: picture, outputPath: toneFlat))
            XCTAssertNotEqual(try pixels(tone), try pixels(toneFlat), "\(name) tone preview ignored the pitch")

            // The engine's own project store accepts what the app saves.
            let file = directory.appendingPathComponent("\(name)-pitch.discproj")
            try document(family, geometry).save(to: file)
            _ = try await runner.capture(["gui-project-validate", "--input", file.path])
            XCTAssertEqual(try ProjectDocument.load(from: file).geometry, geometry)
        }
    }

    func testPitchedDiscsWithFilesKeepTheirCoefficients() async throws {
        let picture = try writePicture()
        let files = directory.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try "hello".write(to: files.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        for family in [DiscFamily.cd, .bd] {
            let output = path("\(family.rawValue)-pitch-files.iso")
            let geometry = pitchedGeometry(family)
            let settings = DiscJobSettings(family: family, geometry: geometry, tone: .photo, invertMapping: false,
                                           outputs: ProjectOutputs(outputPath: output, dataDirectory: files.path, volumeLabel: ""))
            let plan = try await runner.json(DrawingPlan.self, CommandBuilder.drawingPlan(settings))
            let preview = path("\(family.rawValue)-pitch-files.png")
            let measured = MeasuredGeometry(geometry: geometry)
            _ = try await runner.capture(CommandBuilder.projection(settings, measured: measured, sourcePath: picture, outputPath: preview, size: 256, samplesPerSector: 8, drawing: (plan.start, plan.end)))
            _ = try await runner.capture(CommandBuilder.overlay(settings, measured: measured, path: preview, drawing: (plan.start, plan.end)))
            _ = try await runner.capture(CommandBuilder.generate(settings, compositePath: picture))
            let info = try await runner.json(ArtifactInfo.self, ["gui-artifact-info", "--family", family.rawValue, "--input", output])
            XCTAssertEqual(info.pitchCubic, pitched.cubic, family.label)
            XCTAssertTrue(info.hasFileRegion, family.label)
            XCTAssertEqual(info.drawingStart, plan.start, family.label)
        }
    }

    func testPresetsKeepPitchForEveryFamily() async throws {
        let file = path("pitch-presets.json")
        for family in DiscFamily.allCases {
            var arguments = ["gui-preset-save", "--user-file", file, "--id", "mine-\(family.rawValue)", "--name", "Mine",
                             "--family", family.rawValue, "--sectors", family == .cd ? "359849" : family == .dvd ? "2295104" : "12219392",
                             "--r0", "24", "--r1", "57.5",
                             "--pitch-linear", CommandBuilder.number(pitched.linear),
                             "--pitch-quadratic", CommandBuilder.number(pitched.quadratic),
                             "--pitch-cubic", CommandBuilder.number(pitched.cubic)]
            if family == .bd { arguments += ["--invert", "true"] }
            _ = try await runner.capture(arguments)
        }
        let catalog = try await runner.json(DiscPresetCatalog.self, ["gui-presets", "--user-file", file])
        for family in DiscFamily.allCases {
            let preset = try XCTUnwrap(catalog.presets(for: family).first { $0.id == "mine-\(family.rawValue)" }, family.label)
            XCTAssertEqual(preset.geometry.pitchLinear, pitched.linear, family.label)
            XCTAssertEqual(preset.geometry.pitchQuadratic, pitched.quadratic, family.label)
            XCTAssertEqual(preset.geometry.pitchCubic, pitched.cubic, family.label)
        }
    }

    // MARK: Calibration stages

    private let standardDiscs: [(DiscFamily, ProjectGeometry)] = [
        (.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_848, pitchCubic: 0.01)),
        (.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104, pitchCubic: 0.01)),
        (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392, pitchCubic: 0.01)),
    ]

    func testEachStageCreatesItsOwnTargetForEveryFamily() async throws {
        let expected: [CalibrationStage: (artwork: String, version: Int)] = [
            .coarse: ("AngleSweepBands", 13), .boundary: ("WavyBoundary", 16), .fine: ("ReferenceCross", 14),
        ]
        for (family, geometry) in standardDiscs {
            for stage in CalibrationStage.selectable {
                let name = "\(family.rawValue) \(stage.rawValue)"
                let session = path("\(family.rawValue)-\(stage.rawValue).calibration.json")
                let info = try await runner.json(CalibrationSessionInfo.self, CommandBuilder.calibrationCreate(
                    sessionPath: session, stage: stage, family: family, geometry: geometry, interleave: true, invertMapping: false))
                XCTAssertEqual(info.stage, stage, name)
                XCTAssertEqual(info.artwork, expected[stage]?.artwork, name)
                XCTAssertEqual(info.schemaVersion, expected[stage]?.version, name)
                XCTAssertEqual(info.parameters.family, family, name)
                XCTAssertEqual(info.parameters.pitchCubic, 0.01, name)
                XCTAssertEqual(info.hasWideBands, stage == .coarse, name)
                XCTAssertEqual(info.hasBoundaryPattern, stage == .boundary, name)
                XCTAssertEqual(info.bandEdges.count, stage == .coarse ? 6 : 0, name)
                if stage == .coarse {
                    XCTAssertEqual(info.bandEdges.map(\.id), [0, 3, 1, 4, 2, 5], "edges come in radial order")
                    let radii = info.bandEdges.map(\.nominalRadiusMm)
                    XCTAssertEqual(radii, radii.sorted(), name)
                }
                if stage == .boundary {
                    XCTAssertEqual(info.fitOptions?.radiusRangeMm, 0.01, name)
                    XCTAssertEqual(info.fitOptions?.autoRange, false, name)
                }
                // Reopening reaches the same stage.
                let reopened = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", session])
                XCTAssertEqual(reopened.stage, stage, name)
                let picture = path("\(family.rawValue)-\(stage.rawValue).png")
                _ = try await runner.capture(["gui-calibration-render", "--session", session, "--output", picture, "--size", "300"])
                try assertHasContent(picture)
            }
        }
    }

    func testCoarseTargetIsRefusedWhereItCantBeMeasured() async throws {
        do {
            _ = try await runner.capture(["gui-calibration-create", "--session", path("small.calibration.json"), "--stage", "coarse",
                                          "--family", "dvd", "--r0", "24", "--r1", "24.1", "--sectors", "1600"])
            XCTFail("A disc too small for the bands should be refused.")
        } catch let failure as CLIFailure {
            XCTAssertTrue(failure.message.contains("coarse angle calibration"), failure.message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("small.calibration.json")))
    }

    /// Small discs, so the whole file is really written. Each stage's sampling goes through the
    /// engine's own target-aware generators.
    func testEveryStageGeneratesAFileAndItsRecord() async throws {
        let discs: [(CalibrationStage, DiscFamily, ProjectGeometry, Int)] = [
            (.coarse, .dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 32000, pitchCubic: 0.01), 32000 * 2048),
            (.coarse, .bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 64000, pitchCubic: 0.01), 64000 * 2048),
            (.boundary, .cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 25.5, sectors: 2000, pitchCubic: 0.01), 2000 * 2352 + 44),
            (.boundary, .dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.5, sectors: 1600, pitchCubic: 0.01), 1600 * 2048),
            (.boundary, .bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 25, sectors: 6400, pitchCubic: 0.01), 6400 * 2048),
            (.fine, .cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 25.5, sectors: 2000, pitchCubic: 0.01), 2000 * 2352 + 44),
            (.fine, .dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 24.5, sectors: 1600, pitchCubic: 0.01), 1600 * 2048),
            (.fine, .bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 25, sectors: 6400, pitchCubic: 0.01), 6400 * 2048),
        ]
        for (stage, family, geometry, bytes) in discs {
            let name = "\(stage.rawValue)-\(family.rawValue)"
            let session = path("\(name)-source.json")
            _ = try await runner.capture(CommandBuilder.calibrationCreate(sessionPath: session, stage: stage, family: family, geometry: geometry,
                                                                          interleave: true, invertMapping: false))
            let output = path("\(name).\(family == .cd ? "wav" : "iso")")
            _ = try await runner.capture(["gui-calibration-generate", "--session", session, "--output", output])
            let attributes = try FileManager.default.attributesOfItem(atPath: output)
            XCTAssertEqual(attributes[.size] as? Int, bytes, name)
            let record = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", path("\(name).calibration.json")])
            XCTAssertEqual(record.stage, stage, name)
            XCTAssertEqual(record.parameters.pitchCubic, 0.01, name)
            try FileManager.default.removeItem(atPath: output)
        }
    }

    func testExportingAPatternAlsoLeavesItsRecord() async throws {
        let session = path("export-source.json")
        _ = try await runner.capture(CommandBuilder.calibrationCreate(
            sessionPath: session, stage: .boundary, family: .dvd,
            geometry: ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104), interleave: true, invertMapping: false))
        let png = path("export.png")
        _ = try await runner.capture(["gui-calibration-render", "--session", session, "--output", png, "--encoding", "true"])
        let image = try XCTUnwrap(DesignComposer.loadImage(path: png, maxSize: 8192))
        XCTAssertEqual(image.width, 8192, "new targets export at the high-resolution size")
        let record = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", path("export.calibration.json")])
        XCTAssertEqual(record.stage, .boundary)
    }

    /// A record from Windows can hold marks this app has no editor for. Saving must not lose them.
    func testSavingKeepsWindowsOnlyMeasurements() async throws {
        let session = directory.appendingPathComponent("windows.calibration.json")
        _ = try await runner.capture(["gui-calibration-create", "--session", session.path, "--family", "dvd",
                                      "--r0", "24", "--r1", "58", "--sectors", "2295104"])
        let picture = try writePicture()
        let base64 = try Data(contentsOf: URL(fileURLWithPath: picture)).base64EncodedString()
        let ring = { (radius: Double) in
            (0..<8).map { i -> CalibrationPoint in
                CalibrationPoint(x: 256 + radius * cos(Double(i) * .pi / 4), y: 256 + radius * sin(Double(i) * .pi / 4))
            }
        }
        let first = CalibrationPhoto(imagePngBase64: base64, outerBoundary: ring(220), holeBoundary: ring(28),
                                     physicalOuterRadiusMm: 60, rectificationConfirmed: true, traces: [])
        let requestFile = directory.appendingPathComponent("save.json")
        try JSONEncoder().encode(CalibrationSaveRequest(photo: first, radiusRangeMm: 0.02, autoRange: true, fitDvdPitch: true)).write(to: requestFile)
        _ = try await runner.capture(["gui-calibration-save", "--session", session.path, "--request", requestFile.path])

        // What Windows would have added to this record.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: session)) as? [String: Any])
        var photo = try XCTUnwrap(json["photo"] as? [String: Any])
        photo["ringObservations"] = [["ringIndex": 0, "radiusMm": 30.0], ["ringIndex": 2, "radiusMm": 40.0]]
        photo["arcDraft"] = ["ringIndex": 1, "points": [] as [Any]]
        json["photo"] = photo
        try JSONSerialization.data(withJSONObject: json).write(to: session)

        // The app saves new trace points on the same photo and correction.
        let reopened = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", session.path])
        XCTAssertEqual(reopened.stage, .fine)
        var edited = try XCTUnwrap(reopened.photo)
        edited.traces = [CalibrationCrossTrace(points: [CalibrationPoint(x: 30, y: 1), CalibrationPoint(x: 40, y: 2)])]
        edited.ringObservations = nil
        try JSONEncoder().encode(CalibrationSaveRequest(photo: edited, radiusRangeMm: 0.02, autoRange: true, fitDvdPitch: true)).write(to: requestFile)
        _ = try await runner.capture(["gui-calibration-save", "--session", session.path, "--request", requestFile.path])

        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: session)) as? [String: Any])
        let savedPhoto = try XCTUnwrap(saved["photo"] as? [String: Any])
        XCTAssertEqual((savedPhoto["ringObservations"] as? [Any])?.count, 2)
        XCTAssertNotNil(savedPhoto["arcDraft"])
        XCTAssertEqual(((savedPhoto["traces"] as? [[String: Any]])?.first?["points"] as? [Any])?.count, 2)

        // A new photo starts clean.
        edited.imagePngBase64 = try Data(contentsOf: URL(fileURLWithPath: picture)).base64EncodedString() + "=="
        edited.imagePngBase64 = String(edited.imagePngBase64.dropLast(2))
        edited.outerBoundary = ring(210)
        try JSONEncoder().encode(CalibrationSaveRequest(photo: edited, radiusRangeMm: 0.02, autoRange: true, fitDvdPitch: true)).write(to: requestFile)
        _ = try await runner.capture(["gui-calibration-save", "--session", session.path, "--request", requestFile.path])
        let replaced = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: session)) as? [String: Any])
        XCTAssertNil((replaced["photo"] as? [String: Any])?["ringObservations"])
    }

    func testFitAnswersABoundaryRecordWithTwoPredictions() async throws {
        let session = path("boundary-fit.calibration.json")
        _ = try await runner.capture(CommandBuilder.calibrationCreate(
            sessionPath: session, stage: .boundary, family: .dvd,
            geometry: ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104), interleave: true, invertMapping: false))
        // Too few points: a decodable answer, not an error.
        let picture = try writePicture()
        let ring = { (radius: Double) in
            (0..<8).map { i -> CalibrationPoint in
                CalibrationPoint(x: 256 + radius * cos(Double(i) * .pi / 4), y: 256 + radius * sin(Double(i) * .pi / 4))
            }
        }
        let photo = CalibrationPhoto(imagePngBase64: try Data(contentsOf: URL(fileURLWithPath: picture)).base64EncodedString(),
                                     outerBoundary: ring(220), holeBoundary: ring(28), physicalOuterRadiusMm: 60,
                                     rectificationConfirmed: true, traces: [],
                                     boundarySegments: [CalibrationBoundarySegment(id: 0, points: [CalibrationPoint(x: 30, y: 1), CalibrationPoint(x: 40, y: 2)])])
        let requestFile = directory.appendingPathComponent("boundary-save.json")
        try JSONEncoder().encode(CalibrationSaveRequest(photo: photo, radiusRangeMm: 0.01, autoRange: false, fitDvdPitch: true)).write(to: requestFile)
        _ = try await runner.capture(["gui-calibration-save", "--session", session, "--request", requestFile.path])
        let outcome = try await runner.json(CalibrationFitOutcome.self, ["gui-calibration-fit", "--session", session, "--auto", "false", "--range", "0.01"])
        XCTAssertFalse(outcome.succeeded)
        XCTAssertFalse(outcome.warnings.isEmpty)
        let info = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", session])
        XCTAssertEqual(info.fitOptions?.fitDvdPitch, false, "a boundary fit keeps the pitch the target was made with")
        XCTAssertEqual(info.photo?.boundarySegments?.first?.points.count, 2)
    }

    // MARK: Chirp calibration target

    private struct ChirpReading: Decodable {
        struct Guess: Decodable {
            var innerRadiusMm: Double?
            var outerRadiusMm: Double?
        }
        var confident: Bool
        var innerRadiusMm: Double?
        var outerRadiusMm: Double?
        var bestGuess: Guess
    }

    /// The target exists because a wrong answer wastes a disc, so both directions matter: it
    /// must recover a disc it has never been told about, and refuse a photo with no target.
    func testChirpTargetRecoversAnUnknownDisc() async throws {
        let output = path("chirp.png")
        _ = try await runner.capture(["gui-sweep-simulate", "--actual-r0", "23.95", "--actual-r1", "57.85",
                                      "--output", output, "--samples-per-sector", "4", "--rotation", "37"])
        let reading = try await runner.json(ChirpReading.self, ["gui-sweep-read", "--input", output])
        XCTAssertTrue(reading.confident)
        XCTAssertEqual(try XCTUnwrap(reading.innerRadiusMm), 23.95, accuracy: 0.005)
        XCTAssertEqual(try XCTUnwrap(reading.outerRadiusMm), 57.85, accuracy: 0.005)
    }

    func testChirpReaderRefusesAPhotoWithNoTarget() async throws {
        // A real, ordinary calibration target: rings and arms, but no chirp.
        let session = path("plain.calibration.json")
        _ = try await runner.capture(["gui-calibration-create", "--session", session, "--family", "cd",
                                      "--r0", "24.5", "--r1", "56.8", "--sectors", "359849"])
        let plain = path("plain.png")
        _ = try await runner.capture(["gui-calibration-render", "--session", session, "--output", plain, "--size", "1400"])
        let reading = try await runner.json(ChirpReading.self, ["gui-sweep-read", "--input", plain])
        XCTAssertFalse(reading.confident)
        XCTAssertNil(reading.innerRadiusMm)
        XCTAssertNil(reading.outerRadiusMm)
    }

    // MARK: Engine message translation

    func testEngineMessagesTranslateThroughTheRealCatalogs() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let text = EngineText(catalogDirectories: [
            root.appendingPathComponent("DiscImageStudio.App/Localization/Catalogs"),
            root.appendingPathComponent("DiscImageStudio.Mac/Catalogs"),
        ])
        XCTAssertNotEqual(text.translate("标准 80min CD"), "标准 80min CD")
        XCTAssertEqual(text.translate("DVD 的 sectors 必须是 16 的倍数。"), "A DVD's sector count must be a multiple of 16.")
        XCTAssertEqual(text.translate("蓝光 sectors 不能超过单层容量 12,219,392。"),
                       "A Blu-ray's sector count can't exceed the single-layer capacity of 12,219,392.")

        // A real engine failure, from the file through to the sentence the user reads.
        let file = directory.appendingPathComponent("bad.discproj")
        try document(.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 33)).save(to: file)
        do {
            _ = try await runner.capture(["gui-project-validate", "--input", file.path])
            XCTFail("Expected a validation failure.")
        } catch let failure as CLIFailure {
            let translated = text.translate(failure.message)
            XCTAssertNotEqual(translated, failure.message, "the engine's message has a translation")
            XCTAssertTrue(translated.contains("multiple of 32"), translated)
        }
    }
}
