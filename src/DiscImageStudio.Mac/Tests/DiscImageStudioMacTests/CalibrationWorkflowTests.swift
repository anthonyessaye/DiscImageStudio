import AppKit
import CoreImage
@testable import DiscImageStudioKit
import XCTest
@testable import DiscImageStudioMac

/// Drives the calibration page's model through every stage against the real engine. Nothing is
/// burned, so a disc with a known geometry stands in: the engine renders what its target would
/// look like on that disc, the render goes through photo correction like a real photo, and the
/// points are read off the corrected picture in the page's own coordinates. Needs
/// DISC_IMAGE_STUDIO_CLI. It proves the workflow and its arithmetic, not how a real disc reflects.
@MainActor
final class CalibrationWorkflowTests: XCTestCase {
    private var work: URL!
    private var app: AppModel!
    private var model: CalibrationModel!

    private static let canvas = 63.0

    override func setUp() async throws {
        let cli = ProcessInfo.processInfo.environment["DISC_IMAGE_STUDIO_CLI"] ?? ""
        try XCTSkipIf(cli.isEmpty, "Set DISC_IMAGE_STUDIO_CLI.")
        work = FileManager.default.temporaryDirectory.appendingPathComponent("calib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        _ = NSApplication.shared
        app = AppModel()
        app.cacheDirectoryOverride = work.appendingPathComponent("cache").path
        model = CalibrationModel()
    }

    override func tearDown() async throws {
        if let work { try? FileManager.default.removeItem(at: work) }
    }

    // MARK: Helpers

    private func openProject(_ family: DiscFamily, _ geometry: ProjectGeometry) async throws {
        let preset = DiscPreset(id: "test", family: family, displayName: "Test", description: "Test", geometry: geometry, invertMapping: false)
        await app.createProject(name: "Calibration \(UUID().uuidString.prefix(6))", preset: preset, directory: work)
        XCTAssertNotNil(app.project, app.alert?.message ?? "no project")
    }

    private func settle(_ what: String = "the step", file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(180)
        await Task.yield()
        while model.isBusy {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(what)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(app.alert, app.alert?.message ?? "", file: file, line: line)
    }

    private func createTarget(_ stage: CalibrationStage, file: StaticString = #filePath, line: UInt = #line) async throws -> CalibrationSessionInfo {
        model.selectStage(stage)
        model.createTarget(at: work.appendingPathComponent("\(stage.rawValue)-\(UUID().uuidString.prefix(6)).calibration.json"), app: app)
        try await settle("the target", file: file, line: line)
        let info = try XCTUnwrap(model.info, model.statusMessage, file: file, line: line)
        XCTAssertEqual(info.stage, stage, file: file, line: line)
        XCTAssertTrue(model.targetMatchesStage, file: file, line: line)
        return info
    }

    /// What the page does with an imported photo, with the outlines dragged onto the disc's edges.
    private func importAndCorrect(_ photo: URL, size: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        model.setPhoto(file: photo, base64: try Data(contentsOf: photo).base64EncodedString())
        func ring(_ radiusMm: Double) -> [CalibrationPoint] {
            let middle = (Double(size) - 1) / 2, scale = Double(size) / (2 * Self.canvas)
            return (0..<8).map { i in
                let a = Double(i) * .pi / 4
                return CalibrationPoint(x: middle + radiusMm * scale * cos(a), y: middle + radiusMm * scale * sin(a))
            }
        }
        model.outerPoints = ring(60)
        model.holePoints = ring(7.5)
        model.rectify(app: app)
        try await settle("the correction", file: file, line: line)
        XCTAssertNotNil(model.rectified, model.statusMessage, file: file, line: line)
        XCTAssertEqual(model.step, .trace, file: file, line: line)
    }

    private func renderDisc(_ info: CalibrationSessionInfo, inner: Double, outer: Double, pitch: (Double, Double, Double)? = nil,
                            rotationDegrees: Double = 0, size: Int) async throws -> URL {
        let output = work.appendingPathComponent("disc-\(UUID().uuidString.prefix(6)).png")
        var arguments = ["gui-calibration-render", "--session", info.sessionPath, "--output", output.path,
                         "--size", String(size), "--canvas", String(Self.canvas),
                         "--actual-r0", CommandBuilder.number(inner), "--actual-r1", CommandBuilder.number(outer),
                         "--rotation", CommandBuilder.number(rotationDegrees)]
        if let pitch {
            arguments += ["--actual-pitch-linear", CommandBuilder.number(pitch.0),
                          "--actual-pitch-quadratic", CommandBuilder.number(pitch.1),
                          "--actual-pitch-cubic", CommandBuilder.number(pitch.2)]
        }
        _ = try await app.requireRunner().capture(arguments)
        return output
    }

    /// A corrected picture, read in the same millimetre coordinates the page's clicks use.
    private struct Corrected {
        let size: Int
        let canvas: Double
        let pixels: [UInt8]

        init(path: String, canvas: Double) throws {
            let image = try XCTUnwrap(DesignComposer.loadImage(path: path, maxSize: 8192))
            size = image.width
            self.canvas = canvas
            var data = [UInt8](repeating: 0, count: image.width * image.height)
            data.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                        bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            pixels = data
        }

        func isDark(radius: Double, degrees: Double) -> Bool {
            let a = degrees * .pi / 180
            let step = 2 * canvas / Double(size)
            let x = Int(((radius * cos(a) + canvas) / step).rounded(.down)), y = Int(((radius * sin(a) + canvas) / step).rounded(.down))
            guard x >= 0, y >= 0, x < size, y < size else { return false }
            return pixels[y * size + x] < 128
        }

        static func point(radius: Double, degrees: Double) -> CalibrationPoint {
            CalibrationPoint(x: radius * cos(degrees * .pi / 180), y: radius * sin(degrees * .pi / 180))
        }
    }

    /// The six band edges along one bearing. Stripes inside a band are narrow, and the blank gaps
    /// between bands are wide.
    private func bandEdges(_ picture: Corrected, degrees: Double) -> [Double] {
        let step = 0.01, gap = 1.5
        var edges: [Double] = []
        var lastDark: Double?
        var radius = 15.0
        while radius < 60 {
            if picture.isDark(radius: radius, degrees: degrees) {
                if lastDark == nil { edges.append(radius) }
                lastDark = radius
            } else if let dark = lastDark, radius - dark >= gap {
                edges.append(dark + step)
                lastDark = nil
            }
            radius += step
        }
        return edges
    }

    /// Follows one transition or thin line outwards from a bearing, keeping to the nearest one
    /// at each radius, the way someone tracing it by eye would.
    private func follow(_ picture: Corrected, radii: [Double], from start: Double, thinLine: Bool) -> [CalibrationPoint] {
        var points: [CalibrationPoint] = []
        var bearing = start
        for radius in radii {
            let step = 0.02
            let count = Int(360 / step)
            var dark = [Bool](repeating: false, count: count)
            for i in 0..<count { dark[i] = picture.isDark(radius: radius, degrees: Double(i) * step) }
            if thinLine, dark.filter({ $0 }).count > count / 2 { continue } // On a ring, not an arm.
            var best: Double?
            var i = 0
            while i < count {
                if thinLine {
                    if dark[i], !dark[(i + count - 1) % count] {
                        var end = i
                        while dark[(end + 1) % count], end - i < count { end += 1 }
                        let width = Double(end - i + 1) * step
                        if width < 5 {
                            let middle = (Double(i) + Double(end - i) / 2) * step
                            if best == nil || abs(remainder(middle - bearing, 360)) < abs(remainder(best! - bearing, 360)) { best = middle }
                        }
                    }
                } else if dark[i], !dark[(i + count - 1) % count] {
                    let edge = Double(i) * step
                    if best == nil || abs(remainder(edge - bearing, 360)) < abs(remainder(best! - bearing, 360)) { best = edge }
                }
                i += 1
            }
            guard let best else { continue }
            bearing = best
            points.append(Corrected.point(radius: radius, degrees: best))
        }
        return points
    }

    private func stride(from: Double, to: Double, count: Int) -> [Double] {
        (0..<count).map { from + (to - from) * Double($0) / Double(count - 1) }
    }

    /// A stand-in for a camera: blurs a fine render the way a soft photo does, so stripes finer
    /// than the camera resolves merge into the slow beats the angle-mark reader looks for.
    private func softPhoto(_ fine: URL, size: Int, blurMm: Double) throws -> URL {
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let input = try XCTUnwrap(CIImage(contentsOf: fine, options: [.colorSpace: NSNull()]))
        let scale = Double(size) / input.extent.width
        let scaled = input.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        let sigma = blurMm * Double(size) / (2 * Self.canvas)
        let blurred = scaled.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        let output = work.appendingPathComponent("soft-\(UUID().uuidString.prefix(6)).png")
        try context.writePNGRepresentation(of: blurred, to: output, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return output
    }

    // MARK: Coarse

    func testCoarseStageRecoversAnUnknownDiscAndSetsUpTheNextTarget() async throws {
        let pitch = (linear: 0.0, quadratic: 0.0, cubic: 0.002)
        try await openProject(.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104,
                                                    pitchLinear: pitch.linear, pitchQuadratic: pitch.quadratic, pitchCubic: pitch.cubic))
        let info = try await createTarget(.coarse)
        let actual = (inner: 23.7, outer: 58.3)
        let size = 4096
        let disc = try await renderDisc(info, inner: actual.inner, outer: actual.outer, size: size)
        try await importAndCorrect(disc, size: size)

        let picture = try Corrected(path: try XCTUnwrap(model.rectifiedFilePath), canvas: model.rectifiedRadiusMm)
        let bearing = 29.0
        let edges = bandEdges(picture, degrees: bearing)
        XCTAssertEqual(edges.count, 6, "\(edges)")
        XCTAssertFalse(model.bandBoard.canEstimate)
        for radius in edges {
            model.markBandEdge(Corrected.point(radius: radius, degrees: bearing))
            XCTAssertNil(model.bandHint)
        }
        XCTAssertTrue(model.bandBoard.isComplete)
        XCTAssertTrue(model.bandBoard.allOnOneRay)

        model.solveBandEdges(app: app)
        try await settle("the band estimate")
        let rings = try XCTUnwrap(model.rings, model.statusMessage)
        XCTAssertTrue(rings.succeeded, rings.warnings.joined(separator: "\n"))
        XCTAssertTrue(rings.accepted)
        XCTAssertTrue(rings.oneRay)
        let estimate = try XCTUnwrap(rings.estimate)
        XCTAssertEqual(estimate.parameters.innerRadiusMm, actual.inner, accuracy: 0.05)
        XCTAssertEqual(estimate.parameters.outerRadiusMm, actual.outer, accuracy: 0.05)
        XCTAssertEqual(rings.segmentWidthsMm.count, 5)
        XCTAssertEqual(rings.innerEdgeSpacingsMm.count, 2)

        let apply = try XCTUnwrap(rings.apply)
        model.applyBandEstimate(app: app)
        let geometry = try XCTUnwrap(app.project?.geometry)
        XCTAssertEqual(geometry.innerRadiusMm, apply.innerRadiusMm)
        XCTAssertEqual(geometry.outerRadiusMm, apply.outerRadiusMm)
        XCTAssertEqual(geometry.pitchCubic, pitch.cubic, "broad bands don't measure pitch, so it stays as it was")
        XCTAssertTrue(app.isDirty)

        // The next stage can't use this record, and its own target starts from the new radii.
        model.selectStage(.boundary)
        XCTAssertTrue(model.needsStageTarget)
        XCTAssertFalse(model.targetMatchesStage)
        XCTAssertEqual(model.step, .target)
        let next = try await createTarget(.boundary)
        XCTAssertEqual(next.parameters.innerRadiusMm, apply.innerRadiusMm)
        XCTAssertEqual(next.parameters.outerRadiusMm, apply.outerRadiusMm)
        XCTAssertEqual(next.parameters.pitchCubic, pitch.cubic)
        XCTAssertNotEqual(next.id, info.id)
    }

    func testBadBandClicksAreExplainedAndReopeningRestoresTheMarks() async throws {
        try await openProject(.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104))
        let info = try await createTarget(.coarse)
        let disc = try await renderDisc(info, inner: 24, outer: 58, size: 1400)
        try await importAndCorrect(disc, size: 1400)

        model.markBandEdge(Corrected.point(radius: 3, degrees: 10))
        XCTAssertNotNil(model.bandHint)
        XCTAssertEqual(model.bandBoard.markedCount, 0)
        model.markBandEdge(Corrected.point(radius: 26, degrees: 10))
        model.markBandEdge(Corrected.point(radius: 33, degrees: 10))
        model.markBandEdge(Corrected.point(radius: 37, degrees: 40))
        XCTAssertNotNil(model.bandHint, "a click off the guide is refused")
        XCTAssertEqual(model.bandBoard.markedCount, 2)

        model.save(app: app)
        try await settle("the save")
        let reopened = CalibrationModel()
        reopened.stage = .fine
        let session = try await app.requireRunner().json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", info.sessionPath])
        try await reopened.install(session, app: app)
        XCTAssertEqual(reopened.stage, .coarse, "a record restores its own stage")
        XCTAssertEqual(reopened.step, .trace, "a corrected photo opens ready to measure")
        XCTAssertEqual(reopened.bandBoard.markedCount, 2)
        XCTAssertEqual(reopened.bandBoard.selectedID, model.bandBoard.selectedID)
        XCTAssertNotNil(reopened.rectified)
    }

    /// Reads the angle marks from a blurred photo. The reader is what refines a coarse estimate
    /// beyond the photo's scale, so the band edges are deliberately read at the wrong scale.
    func testAngleMarksAreReadFromASoftPhoto() async throws {
        try await openProject(.dvd, ProjectGeometry(innerRadiusMm: 24.0378339, outerRadiusMm: 57.6530471, sectors: 2_297_888))
        let info = try await createTarget(.coarse)
        let actual = (inner: 23.99146063, outer: 57.96489366)
        let fine = try await renderDisc(info, inner: actual.inner, outer: actual.outer, size: 8192)
        let size = 1680
        let photo = try softPhoto(fine, size: size, blurMm: 0.22)
        try FileManager.default.removeItem(at: fine)
        try await importAndCorrect(photo, size: size)

        let sharp = try await renderDisc(info, inner: actual.inner, outer: actual.outer, size: 4096)
        let bearing = 29.0
        let edges = bandEdges(try Corrected(path: sharp.path, canvas: Self.canvas), degrees: bearing)
        XCTAssertEqual(edges.count, 6, "\(edges)")
        for radius in edges {
            model.markBandEdge(Corrected.point(radius: 0.12 + 1.002 * radius, degrees: bearing))
        }
        model.solveBandEdges(app: app)
        try await settle("the angle marks")
        let rings = try XCTUnwrap(model.rings, model.statusMessage)
        XCTAssertTrue(rings.accepted, model.statusMessage)
        XCTAssertNotNil(rings.sweepStatus, "the reader should have run")
        let corrected = try XCTUnwrap(rings.corrected, "status \(rings.sweepStatus ?? "none"), stations \(rings.sweepStations)")
        XCTAssertEqual(corrected.innerRadiusMm, actual.inner, accuracy: 0.04)
        XCTAssertEqual(corrected.outerRadiusMm, actual.outer, accuracy: 0.04)
        XCTAssertEqual(rings.sweepStations, 3)
        XCTAssertEqual(rings.apply?.innerRadiusMm, corrected.innerRadiusMm, "the corrected radii win")
    }

    // MARK: Boundary

    func testBoundaryStageRefinesRadiiFromContinuousAndSeparatedSections() async throws {
        let generated = (inner: 24.1, outer: 58.1)
        let pitch = (linear: 0.0, quadratic: 0.0, cubic: 0.001)
        try await openProject(.dvd, ProjectGeometry(innerRadiusMm: generated.inner, outerRadiusMm: generated.outer, sectors: 2_297_888,
                                                    pitchLinear: pitch.linear, pitchQuadratic: pitch.quadratic, pitchCubic: pitch.cubic))
        let info = try await createTarget(.boundary)
        XCTAssertTrue(model.usesSegments)
        XCTAssertEqual(model.radiusRangeMm, 0.01)
        XCTAssertFalse(model.autoRange)

        let actual = (inner: generated.inner + 0.003, outer: generated.outer - 0.007)
        let size = 4096
        let disc = try await renderDisc(info, inner: actual.inner, outer: actual.outer, pitch: pitch, rotationDegrees: 23, size: size)
        try await importAndCorrect(disc, size: size)
        let picture = try Corrected(path: try XCTUnwrap(model.rectifiedFilePath), canvas: model.rectifiedRadiusMm)

        // Long way round: one continuous section spanning most of the recording area.
        let radii = stride(from: 26, to: 56, count: 60)
        let start = try XCTUnwrap((0..<3600).map { Double($0) / 10 }.first { degrees in
            picture.isDark(radius: radii[0], degrees: degrees) && !picture.isDark(radius: radii[0], degrees: degrees - 0.1)
        })
        let curve = follow(picture, radii: radii, from: start, thinLine: false)
        XCTAssertGreaterThan(curve.count, 50)
        for point in curve { model.addTracePoint(point) }
        XCTAssertTrue(model.boundary.hasEnoughPoints)
        XCTAssertTrue(model.canSolve)

        model.solve(app: app)
        try await settle("the boundary fit")
        let outcome = try XCTUnwrap(model.outcome, model.statusMessage)
        XCTAssertTrue(outcome.succeeded, outcome.warnings.joined(separator: "\n"))
        let best = try XCTUnwrap(model.selectedCandidate)
        XCTAssertTrue(best.recommended)
        XCTAssertEqual(best.outlines.count, 2, "both boundaries are predicted")
        XCTAssertEqual(best.parameters.innerRadiusMm, actual.inner, accuracy: 0.005)
        XCTAssertEqual(best.parameters.outerRadiusMm, actual.outer, accuracy: 0.005)
        XCTAssertEqual(best.parameters.pitchCubic, pitch.cubic, "the shape the disc was made with is kept")

        // Applying needs the user's comparison against the photo, as on Windows.
        XCTAssertNotNil(model.applyBlockedReason(app: app))
        model.apply(app: app)
        XCTAssertEqual(app.project?.geometry.innerRadiusMm, generated.inner, "nothing applied before confirming")
        model.contourConfirmed = true
        XCTAssertNil(model.applyBlockedReason(app: app))

        // Short sections that aren't joined: the record reopens with them apart.
        model.clearTrace()
        let reach = Int(curve.count / 4)
        for section in 0..<4 {
            if section > 0 { model.addSegment() }
            for point in curve[(section * reach)..<(section * reach + 4)] { model.addTracePoint(point) }
        }
        XCTAssertEqual(model.boundary.segments.count, 4)
        XCTAssertTrue(model.boundary.hasEnoughPoints)
        XCTAssertNil(model.outcome, "changing the points invalidates the old answer")
        model.solve(app: app)
        try await settle("the segmented fit")
        let separated = try XCTUnwrap(model.outcome, model.statusMessage)
        XCTAssertFalse(separated.candidates.isEmpty, separated.warnings.joined(separator: "\n"))

        let session = try await app.requireRunner().json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", info.sessionPath])
        let reopened = CalibrationModel()
        try await reopened.install(session, app: app)
        XCTAssertEqual(reopened.stage, .boundary)
        XCTAssertEqual(reopened.boundary.segments.map(\.points.count), [4, 4, 4, 4])
        XCTAssertEqual(reopened.boundary.allPoints, model.boundary.allPoints)
    }

    // MARK: Fine

    private func fineStage(_ family: DiscFamily, _ geometry: ProjectGeometry, actual: (inner: Double, outer: Double), rotationDegrees: Double,
                           line: UInt = #line) async throws {
        try await openProject(family, geometry)
        let info = try await createTarget(.fine)
        XCTAssertFalse(model.usesSegments)
        let size = 4096
        let disc = try await renderDisc(info, inner: actual.inner, outer: actual.outer, rotationDegrees: rotationDegrees, size: size)
        try await importAndCorrect(disc, size: size)
        let picture = try Corrected(path: try XCTUnwrap(model.rectifiedFilePath), canvas: model.rectifiedRadiusMm)

        let drawingInner = max(geometry.innerRadiusMm, 26.0), drawingOuter = min(geometry.outerRadiusMm, 56.0)
        let radii = stride(from: drawingInner, to: drawingOuter, count: 90)
        let start = try XCTUnwrap((0..<3600).map { Double($0) / 10 }.first { degrees in
            picture.isDark(radius: radii[0], degrees: degrees) && !picture.isDark(radius: radii[0], degrees: degrees - 0.1)
        }, line: line)
        let curve = follow(picture, radii: radii, from: start, thinLine: true)
        XCTAssertGreaterThan(curve.count, 40, "\(curve.count)", line: line)
        for point in curve { model.addTracePoint(point) }
        XCTAssertTrue(model.canSolve, line: line)

        model.fitDvdPitch = false
        model.solve(app: app)
        try await settle("the fine fit")
        let outcome = try XCTUnwrap(model.outcome, model.statusMessage, line: line)
        XCTAssertTrue(outcome.succeeded, outcome.warnings.joined(separator: "\n"), line: line)
        let best = try XCTUnwrap(model.selectedCandidate, line: line)
        XCTAssertEqual(best.outlines.count, 1, line: line)
        XCTAssertEqual(best.parameters.innerRadiusMm, actual.inner, accuracy: 0.01, line: line)
        XCTAssertEqual(best.parameters.outerRadiusMm, actual.outer, accuracy: 0.01, line: line)

        model.contourConfirmed = true
        XCTAssertNil(model.applyBlockedReason(app: app), line: line)
        model.apply(app: app)
        XCTAssertEqual(app.project?.geometry.innerRadiusMm, best.parameters.innerRadiusMm, line: line)
        XCTAssertEqual(app.project?.geometry.outerRadiusMm, best.parameters.outerRadiusMm, line: line)
    }

    func testFineStageRecoversADvd() async throws {
        try await fineStage(.dvd, ProjectGeometry(innerRadiusMm: 24.1, outerRadiusMm: 58.1, sectors: 2_297_888),
                            actual: (24.103, 58.093), rotationDegrees: 0.41 * 180 / .pi)
    }

    func testFineStageRecoversACd() async throws {
        try await fineStage(.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_848),
                            actual: (24.503, 56.793), rotationDegrees: 40)
    }

    func testFineStageRecoversABluRay() async throws {
        try await fineStage(.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392),
                            actual: (24.002, 57.996), rotationDegrees: 200)
    }

    /// The fine stage is the one stage that measures pitch, on all three families.
    func testFineStageFitsPitchAndAppliesItToTheProject() async throws {
        for (family, geometry) in [(DiscFamily.cd, ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_848)),
                                   (.bd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 12_219_392))] {
            model = CalibrationModel()
            try await openProject(family, geometry)
            let info = try await createTarget(.fine)
            XCTAssertTrue(model.fitDvdPitch)
            // The size of shape measured on real DVDs. Much more winds the arm too fast to trace.
            let actualPitch = (-0.000039, 0.00007, -0.000047)
            let actual = (inner: geometry.innerRadiusMm + 0.002, outer: geometry.outerRadiusMm - 0.003)
            let size = 4096
            let disc = try await renderDisc(info, inner: actual.inner, outer: actual.outer, pitch: actualPitch, rotationDegrees: 10, size: size)
            try await importAndCorrect(disc, size: size)
            let picture = try Corrected(path: try XCTUnwrap(model.rectifiedFilePath), canvas: model.rectifiedRadiusMm)
            let radii = stride(from: 26, to: 56, count: 150)
            let start = try XCTUnwrap((0..<3600).map { Double($0) / 10 }.first { degrees in
                picture.isDark(radius: radii[0], degrees: degrees) && !picture.isDark(radius: radii[0], degrees: degrees - 0.1)
            })
            let traced = follow(picture, radii: radii, from: start, thinLine: true)
            for point in traced { model.addTracePoint(point) }
            model.fitDvdPitch = true
            model.solve(app: app)
            try await settle("the pitch fit")
            let best = try XCTUnwrap(model.selectedCandidate, model.statusMessage)
            // Blu-ray's arm winds faster, so the same tracing is rougher there.
            XCTAssertTrue(best.accepted, "\(family.label) residual \(best.rmsErrorMm)")
            XCTAssertEqual(best.parameters.innerRadiusMm, actual.inner, accuracy: 0.01, family.label)
            XCTAssertEqual(best.parameters.outerRadiusMm, actual.outer, accuracy: 0.01, family.label)
            model.contourConfirmed = true
            model.apply(app: app)
            let applied = try XCTUnwrap(app.project?.geometry)
            XCTAssertEqual(applied.pitchLinear, best.parameters.pitchLinear, family.label)
            XCTAssertEqual(applied.pitchQuadratic, best.parameters.pitchQuadratic, family.label)
            XCTAssertEqual(applied.pitchCubic, best.parameters.pitchCubic, family.label)
            XCTAssertTrue(applied.pitchLinear != 0 || applied.pitchQuadratic != 0 || applied.pitchCubic != 0, "\(family.label) fit no pitch")

            // A project carrying those coefficients generates and previews through the engine.
            let settings = try XCTUnwrap(app.jobSettings)
            let plan = CommandBuilder.helperGeometry(family, settings.geometry)
            XCTAssertEqual(plan[plan.firstIndex(of: "--pitch-cubic")! + 1], CommandBuilder.number(best.parameters.pitchCubic))
        }
    }

    // MARK: Records

    func testARecordForAnotherFamilyCantOverwriteTheProject() async throws {
        try await openProject(.dvd, ProjectGeometry(innerRadiusMm: 24, outerRadiusMm: 58, sectors: 2_295_104))
        let foreign = work.appendingPathComponent("foreign.calibration.json")
        let info = try await app.requireRunner().json(CalibrationSessionInfo.self, CommandBuilder.calibrationCreate(
            sessionPath: foreign.path, stage: .fine, family: .cd,
            geometry: ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_848), interleave: true, invertMapping: false))
        try await model.install(info, app: app)
        XCTAssertEqual(model.stage, .fine)
        XCTAssertTrue(model.targetMatchesStage)
        let reason = try XCTUnwrap(model.applyBlockedReason(app: app))
        XCTAssertTrue(reason.contains("CD"), reason)
    }
}
