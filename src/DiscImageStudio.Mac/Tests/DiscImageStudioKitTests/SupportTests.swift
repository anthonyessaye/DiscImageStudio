import XCTest
@testable import DiscImageStudioKit

final class CommandBuilderTests: XCTestCase {
    private func settings(_ family: DiscFamily, dataDirectory: String = "", label: String = "") -> DiscJobSettings {
        DiscJobSettings(
            family: family,
            geometry: ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_849, pitchLinear: 0.001),
            tone: ToneProfile(ditherStrength: 0.75, levels: 4, brightness: -3, srgbLinearization: true),
            invertMapping: true,
            outputs: ProjectOutputs(outputPath: "/o/out", writeCue: false, dataDirectory: dataDirectory, volumeLabel: label, interleave: true, filesAtOuterRing: true)
        )
    }

    private func value(_ arguments: [String], _ key: String) -> String? {
        arguments.firstIndex(of: key).map { arguments[$0 + 1] }
    }

    func testCdAudioCarriesInterleaveAndCueButNoFileOptions() {
        let a = CommandBuilder.generate(settings(.cd), compositePath: "/c.png")
        XCTAssertEqual(a.first, "cd-generate")
        XCTAssertEqual(value(a, "--sectors"), "359849")
        XCTAssertEqual(value(a, "--tone-levels"), "4")
        XCTAssertEqual(value(a, "--cue"), "false")
        XCTAssertEqual(value(a, "--interleave"), "true")
        XCTAssertNil(value(a, "--data-dir"))
    }

    func testCdWithFilesBecomesADataImage() {
        let a = CommandBuilder.generate(settings(.cd, dataDirectory: "/files"), compositePath: "/c.png")
        XCTAssertEqual(value(a, "--data-dir"), "/files")
        XCTAssertEqual(value(a, "--file-position"), "outer")
        XCTAssertEqual(value(a, "--volume-label"), "CD_IMAGE")
        XCTAssertNil(value(a, "--cue"))
    }

    func testDvdAndBluRayForceTwoToneLevelsAndUseTheirDefaultLabels() {
        let dvd = CommandBuilder.generate(settings(.dvd), compositePath: "/c.png")
        XCTAssertEqual(dvd.first, "solve")
        XCTAssertEqual(value(dvd, "--tone-levels"), "2")
        XCTAssertEqual(value(dvd, "--volume-label"), "DISC_IMAGE")
        XCTAssertEqual(value(dvd, "--fill-sectors"), "359849")
        XCTAssertEqual(value(dvd, "--pitch-linear"), "0.001")

        let bd = CommandBuilder.generate(settings(.bd), compositePath: "/c.png")
        XCTAssertEqual(bd.first, "bd-generate")
        XCTAssertEqual(value(bd, "--tone-levels"), "2")
        XCTAssertEqual(value(bd, "--volume-label"), "BD_IMAGE")
        XCTAssertEqual(value(bd, "--invert"), "true")
    }

    func testDvdWithFilesDoesNotFillTheWholeDisc() {
        let a = CommandBuilder.generate(settings(.dvd, dataDirectory: "/files", label: "MINE"), compositePath: "/c.png")
        XCTAssertNil(value(a, "--fill-sectors"))
        XCTAssertEqual(value(a, "--data-dir"), "/files")
        XCTAssertEqual(value(a, "--volume-label"), "MINE")
    }

    func testNumbersKeepFullPrecision() {
        XCTAssertEqual(Double(CommandBuilder.number(23.991460627731737)), 23.991460627731737)
        XCTAssertEqual(Double(CommandBuilder.number(-3.9256854319227684E-05)), -3.9256854319227684E-05)
    }

    func testCdReadbackStepDependsOnTrackKind() {
        let s = settings(.cd)
        let measured = MeasuredGeometry(geometry: s.geometry)
        let audio = CommandBuilder.readback(s, measured: measured, artifactPath: "/t.wav", outputPath: "/o.png", size: 900, samplesPerSector: 16)
        XCTAssertEqual(value(audio, "--byte-step"), "147")
        XCTAssertEqual(value(audio, "--deinterleave"), "true")
        let data = CommandBuilder.readback(s, measured: measured, artifactPath: "/t.ISO", outputPath: "/o.png", size: 900, samplesPerSector: 16)
        XCTAssertEqual(value(data, "--byte-step"), "128")
        XCTAssertNil(value(data, "--deinterleave"))
    }

    func testDvdProjectionPassesTheDrawingRange() {
        let s = settings(.dvd)
        let a = CommandBuilder.projection(s, measured: MeasuredGeometry(geometry: s.geometry), sourcePath: "/s.png", outputPath: "/o.png",
                                          size: 512, samplesPerSector: 8, drawing: (start: 32, end: 1032))
        XCTAssertEqual(value(a, "--lba"), "32")
        XCTAssertEqual(value(a, "--fill-sectors"), "1000")
    }
}

final class CubicPitchArgumentTests: XCTestCase {
    private let g = ProjectGeometry(innerRadiusMm: 24.5, outerRadiusMm: 56.8, sectors: 359_849,
                                    pitchLinear: 0.1234567890123, pitchQuadratic: -3.9256854319227684E-05, pitchCubic: 7e-7)
    private let m = MeasuredGeometry(innerRadiusMm: 24.4, outerRadiusMm: 56.7, pitchLinear: 0.2, pitchQuadratic: -0.3, pitchCubic: 0.4)

    private func settings(_ family: DiscFamily) -> DiscJobSettings {
        DiscJobSettings(family: family, geometry: g, tone: .photo, invertMapping: false, outputs: ProjectOutputs(outputPath: "/o/out"))
    }

    private func value(_ arguments: [String], _ key: String) -> String? {
        arguments.firstIndex(of: key).map { arguments[$0 + 1] }
    }

    private func assertGenerationPitch(_ a: [String], line: UInt = #line) {
        XCTAssertEqual(value(a, "--pitch-linear"), "0.1234567890123", line: line)
        XCTAssertEqual(value(a, "--pitch-quadratic").flatMap(Double.init), -3.9256854319227684E-05, line: line)
        XCTAssertEqual(value(a, "--pitch-cubic").flatMap(Double.init), 7e-7, line: line)
    }

    private func assertMeasuredPitch(_ a: [String], line: UInt = #line) {
        XCTAssertEqual(value(a, "--actual-pitch-linear"), "0.2", line: line)
        XCTAssertEqual(value(a, "--actual-pitch-quadratic"), "-0.3", line: line)
        XCTAssertEqual(value(a, "--actual-pitch-cubic"), "0.4", line: line)
    }

    func testGenerationCarriesTheProjectsPitchForEveryFamily() {
        for family in DiscFamily.allCases {
            assertGenerationPitch(CommandBuilder.generate(settings(family), compositePath: "/c.png"))
        }
        var withFiles = settings(.cd)
        withFiles.outputs.dataDirectory = "/files"
        assertGenerationPitch(CommandBuilder.generate(withFiles, compositePath: "/c.png"))
    }

    func testProjectionCarriesBothGeneratedAndMeasuredPitchForEveryFamily() {
        for family in DiscFamily.allCases {
            let a = CommandBuilder.projection(settings(family), measured: m, sourcePath: "/s.png", outputPath: "/o.png",
                                              size: 512, samplesPerSector: 8, drawing: nil)
            assertGenerationPitch(a)
            assertMeasuredPitch(a)
        }
    }

    func testReadbackFollowsTheMeasuredPitch() {
        let cd = CommandBuilder.readback(settings(.cd), measured: m, artifactPath: "/t.wav", outputPath: "/o.png", size: 512, samplesPerSector: 8)
        XCTAssertEqual(value(cd, "--pitch-linear"), "0.2")
        XCTAssertEqual(value(cd, "--pitch-cubic"), "0.4")
        assertMeasuredPitch(CommandBuilder.readback(settings(.bd), measured: m, artifactPath: "/t.iso", outputPath: "/o.png", size: 512, samplesPerSector: 8))
    }

    func testTonePreviewsAndHelpersCarryPitch() {
        for family in DiscFamily.allCases {
            assertGenerationPitch(CommandBuilder.tonePreview(settings(family), sourcePath: "/s.png", outputPath: "/o.png"))
            assertGenerationPitch(CommandBuilder.helperGeometry(family, g))
            assertGenerationPitch(CommandBuilder.drawingPlan(settings(family)))
            assertMeasuredPitch(CommandBuilder.overlay(settings(family), measured: m, path: "/o.png", drawing: (0, 10)))
        }
    }

    func testCalibrationCreateNamesItsStageAndCarriesPitch() {
        let a = CommandBuilder.calibrationCreate(sessionPath: "/s.json", stage: .boundary, family: .bd, geometry: g, interleave: true, invertMapping: true)
        XCTAssertEqual(value(a, "--stage"), "boundary")
        XCTAssertEqual(value(a, "--invert"), "true")
        assertGenerationPitch(a)
        let dvd = CommandBuilder.calibrationCreate(sessionPath: "/s.json", stage: .coarse, family: .dvd, geometry: g, interleave: true, invertMapping: false)
        XCTAssertEqual(value(dvd, "--sectors"), "359849")
    }
}

final class CalibrationMeasurementTests: XCTestCase {
    private let edges = [(0, 1, false), (3, 1, true), (1, 2, false), (4, 2, true), (2, 3, false), (5, 3, true)].enumerated().map { index, edge in
        CalibrationBandEdge(id: edge.0, band: edge.1, isOuter: edge.2, nominalRadiusMm: 26 + Double(index) * 5)
    }

    private func onRay(_ radius: Double, degrees: Double = 30) -> CalibrationPoint {
        CalibrationPoint(x: radius * cos(degrees * .pi / 180), y: radius * sin(degrees * .pi / 180))
    }

    func testEdgesAreMarkedInRadialOrderAlongOneRay() {
        var board = BandEdgeBoard(edges: edges)
        XCTAssertEqual(board.selectedID, 0)
        for (index, radius) in [26.0, 31, 36, 41, 46, 51].enumerated() {
            XCTAssertFalse(board.isComplete)
            XCTAssertEqual(board.selectedID, edges[index].id)
            XCTAssertNil(board.mark(onRay(radius, degrees: 30 + Double(index) * 0.5), physicalOuterRadiusMm: 60))
        }
        XCTAssertTrue(board.isComplete)
        XCTAssertTrue(board.allOnOneRay)
        XCTAssertTrue(board.canEstimate)
        XCTAssertEqual(board.saved.map(\.ringIndex), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(board.saved[1].radiusMm, 36, accuracy: 1e-9)
    }

    func testBadClicksAreRefusedAndChangeNothing() {
        var board = BandEdgeBoard(edges: edges)
        XCTAssertEqual(board.mark(onRay(5), physicalOuterRadiusMm: 60), .offDisc)
        XCTAssertEqual(board.mark(onRay(61), physicalOuterRadiusMm: 60), .offDisc)
        XCTAssertNil(board.mark(onRay(26), physicalOuterRadiusMm: 60))
        XCTAssertEqual(board.mark(onRay(31, degrees: 40), physicalOuterRadiusMm: 60), .offRay)
        XCTAssertEqual(board.mark(onRay(25), physicalOuterRadiusMm: 60), .crossesAnotherEdge)
        XCTAssertEqual(board.markedCount, 1)
        board.selectedID = 0
        XCTAssertEqual(board.mark(onRay(26.5), physicalOuterRadiusMm: 60), .alreadyMarked)
    }

    func testRayAcrossTheAngleSeamCountsAsOneRay() {
        var board = BandEdgeBoard(edges: edges)
        XCTAssertNil(board.mark(onRay(26, degrees: 179.5), physicalOuterRadiusMm: 60))
        XCTAssertNil(board.mark(onRay(31, degrees: -179.5), physicalOuterRadiusMm: 60))
    }

    func testEstimateNeedsBothEdgesOfTheFirstAndLastBands() {
        var board = BandEdgeBoard(edges: edges)
        for radius in [26.0, 31] { _ = board.mark(onRay(radius), physicalOuterRadiusMm: 60) }
        XCTAssertFalse(board.canEstimate)
        board.selectedID = 2
        _ = board.mark(onRay(46), physicalOuterRadiusMm: 60)
        XCTAssertFalse(board.canEstimate)
        board.selectedID = 5
        _ = board.mark(onRay(51), physicalOuterRadiusMm: 60)
        XCTAssertTrue(board.canEstimate)
        XCTAssertFalse(board.allOnOneRay)
    }

    func testRestartClearsReadingsButKeepsAnOlderTargetsArcReadings() {
        let saved = [CalibrationRingObservation(ringIndex: 0, radiusMm: 26),
                     CalibrationRingObservation(ringIndex: 3, radiusMm: 31, points: [CalibrationPoint(x: 31, y: 0)])]
        var older = BandEdgeBoard(edges: edges, hasAngleMarks: false, schemaVersion: 12, saved: saved)
        older.restart()
        XCTAssertEqual(older.saved.map(\.ringIndex), [0])
        var current = BandEdgeBoard(edges: edges, saved: saved)
        current.restart()
        XCTAssertEqual(current.markedCount, 0)
        XCTAssertEqual(current.selectedID, 0)
    }

    func testSavedSelectionIsRestoredOnlyIfItExists() {
        XCTAssertEqual(BandEdgeBoard(edges: edges, selectedID: 4).selectedID, 4)
        XCTAssertEqual(BandEdgeBoard(edges: edges, selectedID: 99).selectedID, 0)
    }

    func testBoundaryPointCountRules() {
        var trace = BoundaryTrace()
        for i in 0..<5 { trace.add(onRay(30 + Double(i))) }
        XCTAssertFalse(trace.hasEnoughPoints, "5 points on one section")
        trace.add(onRay(36))
        XCTAssertTrue(trace.hasEnoughPoints, "6 continuous points")
        trace.addSegment()
        trace.add(onRay(40))
        XCTAssertFalse(trace.hasEnoughPoints, "a started section needs 3 points")
        trace.deleteSelected()
        XCTAssertTrue(trace.hasEnoughPoints)

        var short = BoundaryTrace()
        for segment in 0..<4 {
            if segment > 0 { short.addSegment() }
            for i in 0..<3 { short.add(onRay(30 + Double(segment * 5 + i))) }
        }
        XCTAssertEqual(short.segments.count, 4)
        XCTAssertTrue(short.hasEnoughPoints, "4 short sections of 3 points")
        short.addSegment()
        XCTAssertEqual(short.segments.count, 5)
        short.addSegment()
        XCTAssertEqual(short.segments.count, 5, "an empty section is reused")
    }

    func testBoundaryPointsKeepClickOrder() {
        var trace = BoundaryTrace()
        trace.add(onRay(40))
        trace.add(onRay(30))
        XCTAssertEqual(trace.allPoints.map { Int(hypot($0.x, $0.y).rounded()) }, [40, 30])
        trace.remove(segmentID: 0, pointIndex: 0)
        XCTAssertEqual(trace.pointCount, 1)
        trace.clear()
        XCTAssertEqual(trace, BoundaryTrace())
    }

    func testCapacityIsReadFromMatchingMediaOnly() throws {
        XCTAssertEqual(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .dvd, isBlank: true, freeBlocks: 2_295_104), family: .dvd), 2_295_104)
        // Used sectors count, which the free count alone would miss.
        XCTAssertEqual(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .cd, isBlank: false, freeBlocks: 0, totalBlocks: 359_849), family: .cd), 359_849)
        XCTAssertThrowsError(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .cd, isBlank: true, freeBlocks: 359_849), family: .dvd))
        XCTAssertThrowsError(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .bd, isBlank: true, freeBlocks: 12_219_393), family: .bd))
        XCTAssertThrowsError(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .bd, isBlank: true, freeBlocks: 33), family: .bd))
        XCTAssertThrowsError(try CalibrationRules.sectors(from: DiscMedia(mediaClass: .dvd, isBlank: true, freeBlocks: 0), family: .dvd))
    }

    func testCalibrationPhotoSizeLimits() {
        XCTAssertEqual(DesignComposer.calibrationPhotoMaxSize(width: 4032, height: 3024), 4032, "a phone photo keeps its size")
        XCTAssertEqual(DesignComposer.calibrationPhotoMaxSize(width: 10000, height: 100), 8192)
        let side = DesignComposer.calibrationPhotoMaxSize(width: 8000, height: 8000)
        XCTAssertLessThanOrEqual(side * side, 32 * 1024 * 1024)
        XCTAssertGreaterThan(side, 5700)
    }
}

final class EngineTextTests: XCTestCase {
    private func catalog(_ json: String) throws -> EngineText {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try json.write(to: directory.appendingPathComponent("c.json"), atomically: true, encoding: .utf8)
        return EngineText(catalogDirectories: [directory])
    }

    func testTranslatesExactAndFormattedMessages() throws {
        let text = try catalog(#"""
        {"你好。": {"zh-CN": "你好。", "en": "Hello."},
         "需要 {0:N0} 字节，实际 {1:N0}。": {"en": "Need {0:N0} bytes, found {1:N0}."}}
        """#)
        XCTAssertEqual(text.translate("你好。"), "Hello.")
        XCTAssertEqual(text.translate("需要 1,024 字节，实际 7。"), "Need 1,024 bytes, found 7.")
    }

    /// The app bundles both catalogs in one folder, and both can define the same message.
    func testMacCatalogWinsOverSharedCatalogsInTheSameFolder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        for (name, english) in [("Zebra.json", "shared"), ("engine-messages.json", "mac"), ("Alpha.json", "shared")] {
            let json = #"{"固定。": {"en": "\#(english)"}, "数量 {0:N0}。": {"en": "\#(english) {0:N0}"}, "数量 {0} 个。": {"en": "other {0}"}}"#
            try json.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let text = EngineText(catalogDirectories: [directory])
        XCTAssertEqual(text.translate("固定。"), "mac")
        XCTAssertEqual(text.translate("数量 7。"), "mac 7")
    }

    func testLeavesUnknownMessagesAlone() throws {
        XCTAssertEqual(try catalog("{}").translate("未知"), "未知")
    }
}

final class BurnServiceTests: XCTestCase {
    /// Real `hdiutil burn -list` output, including the path's spaces and trailing tab.
    private let driveList = """
    TEAC DV-W28S-VT via USB (DRDeviceSupportLevelUnsupported)
    \tIOService:/AppleARMPE/USB2.0 Hub@01100000/IODVDServices\t
    PIONEER BD-RW BDR-XD07 via USB (DRDeviceSupportLevelFull)
    \tIOService:/AppleARMPE/second/IODVDServices\t
    """

    func testParsesDriveList() {
        let devices = BurnService.parseDeviceList(driveList)
        XCTAssertEqual(devices.map(\.index), [1, 2])
        XCTAssertEqual(devices.map(\.name), ["TEAC DV-W28S-VT", "PIONEER BD-RW BDR-XD07"])
        XCTAssertEqual(devices[0].servicePath, "IOService:/AppleARMPE/USB2.0 Hub@01100000/IODVDServices")
    }

    func testEmptyDriveList() {
        XCTAssertEqual(BurnService.parseDeviceList(""), [])
    }

    func testParsesPuppetStrings() {
        XCTAssertEqual(BurnService.parseBurnLine("PERCENT:50.0"), .progress(0.5))
        XCTAssertEqual(BurnService.parseBurnLine("PERCENT:-1"), .progress(nil))
        XCTAssertEqual(BurnService.parseBurnLine("MESSAGE:Writing"), .message("Writing"))
        XCTAssertNil(BurnService.parseBurnLine("  "))
    }

    func testAudioBurnPutsTheFolderLast() {
        XCTAssertEqual(BurnService.audioBurnArguments(folder: "/f", speed: 4, testBurn: true),
                       ["burn", "-audio", "-speed", "4", "-test", "/f"])
    }
}
