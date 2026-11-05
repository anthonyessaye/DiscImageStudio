import DiscImageStudioKit
import SwiftUI
import UniformTypeIdentifiers

/// The staged calibration workflow, the same as the Windows app's. Each stage burns its own known
/// target, then photographs the disc, corrects the photo's perspective, and measures it. Coarse
/// marks broad band edges to get close to the disc's radii. Boundary refines them along a wavy
/// boundary. Fine traces one thin cross arm, which can also fit the track pitch. Each stage's
/// result becomes the project geometry that the next stage's target is made from.
@MainActor
final class CalibrationModel: ObservableObject {
    enum Step: Int, CaseIterable, Identifiable {
        case target, photo, trace
        var id: Int { rawValue }
        func title(stage: CalibrationStage) -> String {
            switch self {
            case .target: "1 Target"
            case .photo: "2 Photo"
            case .trace: stage == .coarse ? "3 Mark" : "3 Trace"
            }
        }
    }

    static let boundaryRangesMm = [0.005, 0.01, 0.02, 0.05]
    static let minimumPointRadiusMm = 7.5

    @Published var stage: CalibrationStage = .coarse
    @Published var step: Step = .target
    @Published var info: CalibrationSessionInfo?
    @Published var targetImage: NSImage?
    @Published var outputPath = ""
    @Published var recorders: [BurnDevice] = []
    @Published var selectedRecorder: Int?

    @Published var photo: NSImage?
    @Published var photoPixelSize = CGSize.zero
    @Published var photoBase64: String?
    @Published var outerPoints: [CalibrationPoint] = []
    @Published var holePoints: [CalibrationPoint] = []
    @Published var physicalOuterRadiusMm = 60.0
    @Published var rectificationSummary = ""

    @Published var rectified: NSImage?
    @Published var rectifiedRadiusMm = 63.0
    @Published var zoom = 1.0

    // Coarse
    @Published var bandBoard = BandEdgeBoard()
    @Published var bandHint: String?
    @Published var rings: CalibrationRingsOutcome?

    // Boundary and fine
    @Published var tracePoints: [CalibrationPoint] = []
    @Published var boundary = BoundaryTrace()
    @Published var autoRange = true
    @Published var radiusRangeMm = 0.02
    @Published var fitDvdPitch = true
    @Published var outcome: CalibrationFitOutcome?
    @Published var selectedCandidateID: String?
    @Published var contourConfirmed = false

    @Published var isBusy = false
    @Published var statusMessage = "Create a target, or open a saved calibration record."

    private var photoFilePath: String?
    private(set) var rectifiedFilePath: String?

    // MARK: Where we are

    /// A record belongs to one stage, so it can't be burned or measured from another.
    var targetMatchesStage: Bool { info?.stage == stage }
    var needsStageTarget: Bool { info != nil && !targetMatchesStage }

    var stageMismatchMessage: String {
        info?.stage == .windowsOnly
            ? "This record's target uses an older measuring method that's only in the Windows app. It's kept as it was. To use this app, create a target for the selected stage."
            : "This record belongs to a different stage. Create a target for the selected stage, or open the record for your disc."
    }

    var usesSegments: Bool { info?.hasBoundaryPattern == true }
    /// A 12 cm CD is what the band positions on a CD target are measured against.
    var canMeasureAtPhotoSize: Bool { info?.parameters.family != .cd || !(info?.hasWideBands ?? false) || physicalOuterRadiusMm == 60 }

    var selectedCandidate: CalibrationCandidate? {
        outcome?.candidates.first { $0.id == selectedCandidateID }
    }

    var measuredPoints: [CalibrationPoint] { usesSegments ? boundary.allPoints : tracePoints }

    var canSolve: Bool {
        guard targetMatchesStage, rectified != nil, !isBusy else { return false }
        return usesSegments ? boundary.hasEnoughPoints : tracePoints.count >= 6
    }

    private var previewReady: Bool {
        guard let candidate = selectedCandidate else { return false }
        return candidate.outlineError == nil && !candidate.outlines.isEmpty
    }

    private func recordMatchesProject(_ app: AppModel) -> Bool {
        info?.parameters.family == app.project?.discFamily
    }

    /// As on Windows, the residual checks warn but don't block: the photo is the evidence, so the
    /// user's comparison of the prediction against it decides.
    func applyBlockedReason(app: AppModel) -> String? {
        if isBusy { return "Wait for the calculation to finish." }
        if !recordMatchesProject(app) {
            return "This record is for a \(info?.parameters.family.label ?? "different") disc, but the project is for \(app.project?.discFamily.label ?? "another type")."
        }
        if rectified == nil { return "Correct the photo, then trace and fit." }
        guard let outcome else { return "Finish tracing, then fit. Fit again after opening a record or changing points." }
        if outcome.candidates.isEmpty { return "No valid candidate. Add or correct points as indicated, then fit again." }
        guard selectedCandidate != nil else { return "Select a candidate and inspect its predicted outline." }
        if !previewReady { return "This candidate's prediction couldn't be drawn. Choose another candidate, or fit again." }
        if !contourConfirmed { return "Compare the prediction with the photo. If they match, check the box above to apply." }
        return nil
    }

    private func invalidateFit() {
        outcome = nil
        selectedCandidateID = nil
        contourConfirmed = false
    }

    private func resetMeasurements() {
        tracePoints = []
        boundary.clear()
        bandBoard = BandEdgeBoard(edges: info?.bandEdges ?? [], hasAngleMarks: info?.hasAngleSweep ?? true,
                                  schemaVersion: info?.schemaVersion ?? 13)
        bandHint = nil
        rings = nil
        invalidateFit()
    }

    private func perform(_ message: String, app: AppModel, _ action: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        statusMessage = message
        Task {
            defer { isBusy = false }
            do {
                try await action()
            } catch {
                statusMessage = app.text.translate(error.localizedDescription)
                app.report(error, title: "Calibration step didn't finish")
            }
        }
    }

    func selectStage(_ newStage: CalibrationStage) {
        guard newStage != stage else { return }
        stage = newStage
        if !targetMatchesStage {
            step = .target
        } else if rectified != nil {
            step = .trace
        } else {
            step = .photo
        }
    }

    // MARK: Target

    func createTarget(app: AppModel) {
        guard let project = app.project,
              let url = FilePanels.save(defaultName: "\(project.name)-\(stage.rawValue).calibration.json",
                                        directory: app.projectURL?.deletingLastPathComponent(), types: [.json])
        else { return }
        createTarget(at: url, app: app)
    }

    func createTarget(at url: URL, app: AppModel) {
        guard let project = app.project else { return }
        let stage = stage
        perform("Creating the target…", app: app) { [self] in
            let created = try await app.requireRunner().json(CalibrationSessionInfo.self, CommandBuilder.calibrationCreate(
                sessionPath: url.path, stage: stage, family: project.discFamily, geometry: project.geometry,
                interleave: project.outputs.interleave, invertMapping: project.bluRay?.invertMapping ?? false))
            try await install(created, app: app)
            outputPath = ""
            statusMessage = "Target created. Generate it and burn it, then photograph the disc."
        }
    }

    func openSession(app: AppModel) {
        guard let url = FilePanels.open(types: [.json]) else { return }
        perform("Opening the calibration record…", app: app) { [self] in
            let runner = try app.requireRunner()
            let opened = try await runner.json(CalibrationSessionInfo.self, ["gui-calibration-info", "--session", url.path])
            try await install(opened, app: app)
            outputPath = ""
            statusMessage = opened.stage == .windowsOnly ? stageMismatchMessage : "Opened the calibration record."
        }
    }

    func install(_ session: CalibrationSessionInfo, app: AppModel) async throws {
        let runner = try app.requireRunner()
        info = session
        if session.stage != .windowsOnly { stage = session.stage }
        fitDvdPitch = session.fitOptions?.fitDvdPitch ?? true
        autoRange = session.fitOptions?.autoRange ?? true
        radiusRangeMm = session.fitOptions?.radiusRangeMm ?? (session.hasBoundaryPattern ? 0.01 : 0.02)
        if session.hasBoundaryPattern, !Self.boundaryRangesMm.contains(radiusRangeMm) { radiusRangeMm = 0.01 }
        rectified = nil
        rectificationSummary = ""
        resetMeasurements()
        step = .target

        let targetFile = try app.cacheFile("calibration-target-\(session.id.prefix(8)).png")
        _ = try await runner.capture(["gui-calibration-render", "--session", session.sessionPath, "--output", targetFile.path, "--size", "900"])
        targetImage = NSImage(contentsOf: targetFile)

        if let saved = session.photo, let data = Data(base64Encoded: saved.imagePngBase64) {
            let file = try app.cacheFile("calibration-photo-\(session.id.prefix(8)).png")
            try data.write(to: file)
            setPhoto(file: file, base64: saved.imagePngBase64)
            outerPoints = saved.outerBoundary
            holePoints = saved.holeBoundary
            physicalOuterRadiusMm = saved.physicalOuterRadiusMm
            tracePoints = session.hasBoundaryPattern ? [] : saved.traces.flatMap(\.points).sorted { radius($0) < radius($1) }
            boundary = BoundaryTrace(saved: saved.boundarySegments ?? [])
            bandBoard = BandEdgeBoard(edges: session.bandEdges, hasAngleMarks: session.hasAngleSweep, schemaVersion: session.schemaVersion,
                                      saved: saved.ringObservations ?? [], selectedID: saved.bandRaySelection)
            if saved.rectificationConfirmed {
                try await rectifyNow(app: app)
                step = .trace
            } else {
                step = .photo
            }
        } else {
            photo = nil
            photoBase64 = nil
            photoFilePath = nil
            outerPoints = []
            holePoints = []
        }
    }

    func exportPattern(app: AppModel) {
        guard let info else { return }
        let suffix = info.hasWideBands ? "-preview" : ""
        guard let url = FilePanels.save(defaultName: "calibration-\(info.id.prefix(8))\(suffix).png", types: [.png]) else { return }
        perform("Exporting the pattern…", app: app) { [self] in
            try await saveSession(app: app)
            _ = try await app.requireRunner().capture(["gui-calibration-render", "--session", info.sessionPath, "--output", url.path, "--encoding", "true"])
            statusMessage = info.hasWideBands
                ? "Schematic and calibration record saved. This target can't be burned from a picture, so generate it from this page."
                : "Pattern and calibration record exported. To keep its scale correct, burn the generated file from this page."
        }
    }

    func chooseOutput() {
        guard let info else { return }
        let isDisc = info.parameters.family != .cd
        if let url = FilePanels.save(defaultName: "calibration-\(info.id.prefix(8)).\(isDisc ? "iso" : "wav")",
                                     types: isDisc ? [.iso] : [.wav, .raw]) {
            outputPath = url.path
        }
    }

    func generate(app: AppModel) {
        guard let info, targetMatchesStage else { return }
        if outputPath.isEmpty { chooseOutput() }
        guard !outputPath.isEmpty else { return }
        let output = outputPath
        Task {
            do {
                let runner = try app.requireRunner()
                try await saveSession(app: app)
                try await app.runJob(title: "Generating the calibration file…") {
                    try runner.start(["gui-calibration-generate", "--session", info.sessionPath, "--output", output])
                }
                app.lastArtifactPath = output
                // Measurements from here on belong with the record that sits beside this disc's file.
                let sidecar = URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("calibration.json")
                self.info?.sessionPath = sidecar.path
                statusMessage = "Generated, with its calibration record beside it. Burn it, then import a photo of the disc."
            } catch {
                app.report(error, title: "Couldn't generate the calibration file")
            }
        }
    }

    /// Fills in the project's sector count from the disc in the drive. This writes nothing to the disc.
    func readDiscSectors(app: AppModel) {
        guard let project = app.project else { return }
        perform("Reading total sectors from the disc…", app: app) { [self] in
            recorders = await BurnService.listDevices()
            let recorder = recorders.first { $0.index == selectedRecorder } ?? (recorders.count == 1 ? recorders.first : nil)
            selectedRecorder = recorder?.index
            guard let recorder else {
                statusMessage = recorders.isEmpty
                    ? "No recorder found. Connect a recorder and retry, or enter the sector count in Project Settings."
                    : "Choose the recorder containing your disc, then read it again."
                return
            }
            let sectors = try CalibrationRules.sectors(from: try DiscBurner.loadedMedia(device: recorder), family: project.discFamily)
            var document = project
            document.geometry.sectors = sectors
            // The engine's rules decide what's valid, as they do on opening the file.
            try await app.check(document)
            app.updateProject(recompose: true) { $0.geometry.sectors = sectors }
            statusMessage = "\(recorder.name) · \(project.discFamily.label). Entered \(sectors.formatted()) sectors."
        }
    }

    // MARK: Photo

    func setPhoto(file: URL, base64: String) {
        photoFilePath = file.path
        photoBase64 = base64
        photo = NSImage(contentsOf: file)
        if let rep = photo?.representations.first {
            photoPixelSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
    }

    func importPhoto(app: AppModel) {
        guard let url = FilePanels.open(types: [.jpeg, .png, .heic, .tiff, .bmp]) else { return }
        perform("Loading the photo…", app: app) { [self] in
            // Fixed once on import, so outline points, the saved record and correction all share
            // one coordinate system. This also applies the photo's orientation tag.
            guard let image = DesignComposer.loadCalibrationPhoto(path: url.path) else {
                throw ComposerError.unreadableImage(url.path)
            }
            let data = try DesignComposer.pngData(image)
            let file = try app.cacheFile("calibration-photo-\(UUID().uuidString.prefix(8)).png")
            try data.write(to: file)
            setPhoto(file: file, base64: data.base64EncodedString())
            suggestOutlines()
            clearRectification()
            step = .photo
            statusMessage = "Drag the cyan points onto the disc's outer edge, and the orange points onto the centre hole's edge."
        }
    }

    /// Starting outlines centred on the photo, which the user then drags into place.
    func suggestOutlines(count: Int = 8) {
        let width = photoPixelSize.width, height = photoPixelSize.height
        func ring(_ ratio: Double) -> [CalibrationPoint] {
            (0..<count).map { index in
                let angle = -Double.pi / 2 + 2 * .pi * Double(index) / Double(count)
                return CalibrationPoint(x: (width - 1) / 2 + width * 0.43 * ratio * cos(angle),
                                        y: (height - 1) / 2 + height * 0.43 * ratio * sin(angle))
            }
        }
        outerPoints = ring(1)
        holePoints = ring(0.125)
        clearRectification()
    }

    /// Everything measured on a corrected photo stops being valid when its correction changes.
    private func clearRectification() {
        if let rectifiedFilePath { try? FileManager.default.removeItem(atPath: rectifiedFilePath) }
        rectifiedFilePath = nil
        rectified = nil
        rectificationSummary = ""
        resetMeasurements()
    }

    func outlinesEdited() {
        if rectified != nil { clearRectification() }
    }

    func setDiscSize(_ radius: Double) {
        guard radius != physicalOuterRadiusMm else { return }
        physicalOuterRadiusMm = radius
        clearRectification()
    }

    private func rectifyNow(app: AppModel) async throws {
        guard let photoFilePath else { return }
        let runner = try app.requireRunner()
        let requestFile = try app.cacheFile("calibration-photo-request-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: requestFile) }
        let request = PhotoRectifyRequest(outer: outerPoints, hole: holePoints, physicalOuterRadiusMm: physicalOuterRadiusMm)
        try JSONEncoder().encode(request).write(to: requestFile)
        let output = try app.cacheFile("calibration-rectified-\(UUID().uuidString.prefix(8)).png")
        let result = try await runner.json(PhotoRectifyResult.self, [
            "gui-photo-rectify", "--request", requestFile.path, "--input", photoFilePath, "--output", output.path,
        ])
        guard result.succeeded else {
            throw CLIFailure(message: result.message, exitCode: 1, wasCancelled: false)
        }
        if let rectifiedFilePath { try? FileManager.default.removeItem(atPath: rectifiedFilePath) }
        rectifiedFilePath = output.path
        rectified = NSImage(contentsOf: output)
        rectifiedRadiusMm = result.canvasRadiusMm ?? physicalOuterRadiusMm + 3
        rectificationSummary = String(format: "Outer edge error %.1f px · hole error %.1f px", result.outerRmsPixels, result.holeRmsPixels)
    }

    func rectify(app: AppModel) {
        perform("Correcting the photo…", app: app) { [self] in
            try await rectifyNow(app: app)
            resetMeasurements()
            step = .trace
            try await saveSession(app: app)
            statusMessage = stage == .coarse
                ? "Along one direction, mark the inner and outer edges of all three bands, working outwards."
                : "Click along the curve from the inside out, at least 6 points."
        }
    }

    // MARK: Coarse: band edges

    func markBandEdge(_ point: CalibrationPoint) {
        guard canMeasureAtPhotoSize else {
            bandHint = "This target is for a standard 12 cm CD. Return to the photo step to check the physical size."
            return
        }
        let edge = bandBoard.selectedEdge?.label.lowercased() ?? "edge"
        if let rejection = bandBoard.mark(point, physicalOuterRadiusMm: physicalOuterRadiusMm) {
            bandHint = rejection.message(edge: edge)
        } else {
            bandHint = nil
            rings = nil
        }
    }

    func removeSelectedBandEdge() {
        bandBoard.removeSelected()
        bandHint = nil
        rings = nil
    }

    func restartBandEdges() {
        bandBoard.restart()
        bandHint = nil
        rings = nil
    }

    var bandGuidance: String {
        if let bandHint { return bandHint }
        guard let edge = bandBoard.selectedEdge else { return "" }
        if bandBoard.isComplete { return "All six edges have been measured. You can now estimate the radii." }
        return bandBoard.rayAngleDegrees == nil
            ? "Click the \(edge.label.lowercased()) on the photo to set the reading direction."
            : "Click the \(edge.label.lowercased()) along the guide."
    }

    func solveBandEdges(app: AppModel) {
        guard let info, let rectifiedFilePath else { return }
        perform("Estimating radii from the marked edges…", app: app) { [self] in
            rings = nil
            try await saveSession(app: app)
            let result = try await app.requireRunner().json(CalibrationRingsOutcome.self, [
                "gui-calibration-rings", "--session", info.sessionPath, "--input", rectifiedFilePath,
            ])
            rings = result
            statusMessage = bandBoard.summary(outcome: result, translate: app.text.translate)
        }
    }

    /// Broad bands measure radii at constant pitch, so the project's pitch stays as it was.
    func applyBandEstimate(app: AppModel) {
        guard let p = rings?.apply, let info, recordMatchesProject(app) else { return }
        app.applyCalibration(p, includePitch: false, interleave: info.parameters.family == .cd ? info.cdInterleave : nil)
        statusMessage = String(format: "Set the estimated inner radius to %.3f mm and outer radius to %.3f mm for the next target.", p.innerRadiusMm, p.outerRadiusMm)
    }

    // MARK: Boundary and fine: points on a curve

    private func radius(_ point: CalibrationPoint) -> Double { hypot(point.x, point.y) }

    /// Fine and single-line traces stay ordered by radius, the inside-out order the fitter
    /// requires. Boundary sections keep the order they were clicked in.
    func addTracePoint(_ point: CalibrationPoint) {
        guard radius(point) >= Self.minimumPointRadiusMm, radius(point) <= physicalOuterRadiusMm else { return }
        if usesSegments {
            boundary.add(point)
        } else {
            guard tracePoints.count < BoundaryTrace.maximumPoints else { return }
            let index = tracePoints.firstIndex { radius($0) > radius(point) } ?? tracePoints.count
            tracePoints.insert(point, at: index)
        }
        invalidateFit()
    }

    func removeTracePoint(at index: Int) {
        guard tracePoints.indices.contains(index) else { return }
        tracePoints.remove(at: index)
        invalidateFit()
    }

    func removeSegmentPoint(segmentID: Int, index: Int) {
        boundary.remove(segmentID: segmentID, pointIndex: index)
        invalidateFit()
    }

    func clearTrace() {
        tracePoints = []
        boundary.clear()
        invalidateFit()
    }

    func addSegment() {
        boundary.addSegment()
    }

    func deleteSegment() {
        boundary.deleteSelected()
        invalidateFit()
    }

    /// A different search means a different answer, so the old one can't be applied.
    func searchChanged() {
        invalidateFit()
    }

    private func saveSession(app: AppModel) async throws {
        guard let info else { return }
        let runner = try app.requireRunner()
        let requestFile = try app.cacheFile("calibration-save-\(UUID().uuidString.prefix(8)).json")
        defer { try? FileManager.default.removeItem(at: requestFile) }
        let confirmed = rectified != nil
        let saved: CalibrationPhoto? = photoBase64.map { base64 in
            CalibrationPhoto(
                imagePngBase64: base64, outerBoundary: outerPoints, holeBoundary: holePoints,
                physicalOuterRadiusMm: physicalOuterRadiusMm,
                rectificationConfirmed: confirmed,
                traces: info.hasBoundaryPattern || info.hasWideBands || tracePoints.isEmpty ? [] : [CalibrationCrossTrace(points: tracePoints)],
                isCoarseMode: info.hasWideBands ? true : nil,
                ringObservations: info.hasWideBands && !bandBoard.saved.isEmpty ? bandBoard.saved : nil,
                bandRaySelection: info.hasWideBands && confirmed && canMeasureAtPhotoSize ? bandBoard.selectedID : nil,
                boundarySegments: info.hasBoundaryPattern && confirmed ? boundary.segments : nil
            )
        }
        let request = CalibrationSaveRequest(photo: saved, radiusRangeMm: radiusRangeMm, autoRange: autoRange, fitDvdPitch: fitDvdPitch)
        try JSONEncoder().encode(request).write(to: requestFile)
        _ = try await runner.capture(["gui-calibration-save", "--session", info.sessionPath, "--request", requestFile.path])
    }

    func save(app: AppModel) {
        perform("Saving…", app: app) { [self] in
            try await saveSession(app: app)
            statusMessage = "Saved the target, photo, outlines and measurements."
        }
    }

    func solve(app: AppModel) {
        guard let info else { return }
        let segments = usesSegments
        perform("Fitting all \(measuredPoints.count) points…", app: app) { [self] in
            invalidateFit()
            try await saveSession(app: app)
            let result = try await app.requireRunner().json(CalibrationFitOutcome.self, [
                "gui-calibration-fit", "--session", info.sessionPath,
                "--auto", String(autoRange && !segments), "--range", CommandBuilder.number(radiusRangeMm), "--fit-dvd-pitch", String(fitDvdPitch),
            ])
            outcome = result
            selectedCandidateID = result.candidates.first?.id
            statusMessage = fitStatus(result, app: app)
        }
    }

    private func fitStatus(_ result: CalibrationFitOutcome, app: AppModel) -> String {
        let reasons = result.warnings.map(app.text.translate).joined(separator: "\n")
        let count = measuredPoints.count
        if !result.succeeded {
            return result.candidates.isEmpty
                ? "The fit didn't pass, and all \(count) points were kept.\n\(reasons)"
                : "Automatic checks didn't pass. All \(count) points and the candidates were kept. A candidate can still be applied after confirming it matches the photo.\n\(reasons)"
        }
        if selectedCandidate?.accepted == false {
            return "Point errors are high. Correct the red points and fit again, or confirm the match to the photo to apply this candidate."
        }
        var message = "Check that the orange prediction follows your points before applying."
        if result.rangeExpanded { message += String(format: " The search widened to ±%.3g mm.", result.rangeMm) }
        if result.boundaryLimited { message += " The best fit is near the search limit, so add points or check their positions." }
        return message
    }

    /// Writes the measured geometry into the project. The target record stays as it was.
    func apply(app: AppModel) {
        guard applyBlockedReason(app: app) == nil, let p = selectedCandidate?.parameters else { return }
        app.applyCalibration(p, includePitch: true, interleave: nil)
        statusMessage = stage == .fine
            ? "Applied to the project's \(p.family.label) geometry."
            : "Set the refined parameters for the next target."
    }
}

struct CalibrationView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var model: CalibrationModel

    var body: some View {
        HSplitView {
            stageArea.frame(minWidth: 460)
            inspector.frame(minWidth: 300, idealWidth: 330, maxWidth: 380)
        }
    }

    // MARK: Stage area

    @ViewBuilder private var stageArea: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                switch model.step {
                case .target:
                    if let image = model.targetImage {
                        Image(nsImage: image).resizable().scaledToFit().padding(12)
                    } else {
                        ContentUnavailableView("No target yet", systemImage: "scope",
                                               description: Text("Create a target from this project's geometry."))
                    }
                case .photo:
                    if let photo = model.photo {
                        PhotoOutlineEditor(image: photo, pixelSize: model.photoPixelSize, outer: $model.outerPoints, hole: $model.holePoints,
                                           onEdit: model.outlinesEdited)
                    } else {
                        ContentUnavailableView("No photo yet", systemImage: "camera",
                                               description: Text("Import a photo of the burned disc."))
                    }
                case .trace:
                    if let rectified = model.rectified {
                        if model.stage == .coarse {
                            BandEdgeEditor(model: model, image: rectified)
                        } else {
                            TraceEditor(model: model, image: rectified)
                        }
                    } else {
                        ContentUnavailableView("Correct the photo first", systemImage: "perspective",
                                               description: Text("Measuring uses the corrected photo."))
                    }
                }
                if model.isBusy { ProgressView() }
            }
            Divider()
            Text(model.statusMessage)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .textSelection(.enabled)
        }
    }

    // MARK: Inspector

    private var inspector: some View {
        Form {
            Section {
                Picker("Stage", selection: Binding(get: { model.stage }, set: { model.selectStage($0) })) {
                    ForEach(CalibrationStage.selectable) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Text(model.stage.purpose).font(.caption).foregroundStyle(.secondary)
                Picker("Step", selection: $model.step) {
                    ForEach(CalibrationModel.Step.allCases) { Text($0.title(stage: model.stage)).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                if model.needsStageTarget {
                    Text(model.stageMismatchMessage).font(.caption).foregroundStyle(.orange)
                }
            }
            switch model.step {
            case .target: targetSection
            case .photo: photoSection
            case .trace:
                if model.targetMatchesStage {
                    if model.stage == .coarse { bandSection } else { traceSection }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var geometrySummary: String {
        guard let g = app.project?.geometry else { return "" }
        var summary = "\(CommandBuilder.number(g.innerRadiusMm))–\(CommandBuilder.number(g.outerRadiusMm)) mm · \(g.sectors.formatted()) sectors"
        if g.pitchLinear != 0 || g.pitchQuadratic != 0 || g.pitchCubic != 0 {
            summary += " · pitch \(CommandBuilder.number(g.pitchLinear)), \(CommandBuilder.number(g.pitchQuadratic)), \(CommandBuilder.number(g.pitchCubic))"
        }
        return summary
    }

    @ViewBuilder private var targetSection: some View {
        Section("New target") {
            LabeledContent(app.project?.discFamily.label ?? "Disc", value: geometrySummary)
            Button("Create \(model.stage.title) Target") { model.createTarget(app: app) }
                .disabled(model.isBusy)
            if model.recorders.count > 1 {
                Picker("Recorder", selection: $model.selectedRecorder) {
                    ForEach(model.recorders) { Text($0.name).tag(Optional($0.index)) }
                }
            }
            Button("Read Sector Count from Disc") { model.readDiscSectors(app: app) }
                .disabled(model.isBusy)
            Button("Project Settings…") { app.showingProjectSettings = true }
            Text("A new target uses the project's geometry, which each stage's result updates.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Calibration record") {
            Button("Open Calibration Record…") { model.openSession(app: app) }
                .disabled(model.isBusy)
            if let info = model.info {
                LabeledContent("Stage", value: info.stage.title)
                LabeledContent("Disc", value: info.parameters.family.label)
                LabeledContent("Radii", value: "\(CommandBuilder.number(info.parameters.innerRadiusMm))–\(CommandBuilder.number(info.parameters.outerRadiusMm)) mm")
                LabeledContent("Sectors", value: info.parameters.sectors.formatted())
            }
        }
        if model.info != nil {
            Section("Generate") {
                PathRow(title: "Save to", path: model.outputPath) { model.chooseOutput() }
                Button("Generate Calibration File") { model.generate(app: app) }
                    .disabled(app.job != nil || !model.targetMatchesStage)
                Button(model.info?.hasWideBands == true ? "Export Preview PNG…" : "Export Pattern PNG…") { model.exportPattern(app: app) }
                    .disabled(!model.targetMatchesStage || model.isBusy)
                Button("Go to Burn") { app.workspace = .burn }
                    .disabled(!model.targetMatchesStage)
                Button("Next: Photo") { model.step = .photo }
                    .disabled(!model.targetMatchesStage)
            }
        }
    }

    @ViewBuilder private var photoSection: some View {
        Section("Photo") {
            Button("Import Photo…") { model.importPhoto(app: app) }
                .disabled(!model.targetMatchesStage || model.isBusy)
            Picker("Disc size", selection: Binding(get: { model.physicalOuterRadiusMm }, set: { model.setDiscSize($0) })) {
                Text("12 cm").tag(60.0)
                Text("8 cm").tag(40.0)
            }
            .pickerStyle(.segmented)
            Button("Reset Outlines") { model.suggestOutlines() }
                .disabled(model.photo == nil)
            Button("Correct Photo") { model.rectify(app: app) }
                .disabled(model.photo == nil || model.isBusy || !model.targetMatchesStage)
            if !model.rectificationSummary.isEmpty {
                Text(model.rectificationSummary).font(.caption).foregroundStyle(.secondary)
            }
        }
        Section {
            Text("Place the points on the disc's physical edges, not the edge of the burned area or the clear plastic ring.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var zoomRow: some View {
        Picker("Zoom", selection: $model.zoom) {
            Text("Fit").tag(1.0)
            Text("2×").tag(2.0)
            Text("4×").tag(4.0)
        }
        .pickerStyle(.segmented)
    }

    // MARK: Coarse

    @ViewBuilder private var bandSection: some View {
        Section("Band edges") {
            Picker("Edge", selection: $model.bandBoard.selectedID) {
                ForEach(model.bandBoard.edges) { edge in
                    Text(bandEdgeTitle(edge)).tag(Optional(edge.id))
                }
            }
            zoomRow
            Text(model.bandGuidance)
                .font(.caption).foregroundStyle(model.bandHint == nil ? Color.secondary : Color.orange)
            Text("Along one direction, mark the inner and outer edges of all three bands, working outwards. Click the boundary with the blank gap, avoiding stripes inside the bands.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Remeasure Selected Edge") { model.removeSelectedBandEdge() }
                .disabled(model.bandBoard.selectedEdge.map { edge in model.bandBoard.saved.contains { $0.ringIndex == edge.id } } != true)
            Button("Clear All Edges and Start Over") { model.restartBandEdges() }
                .disabled(model.bandBoard.saved.isEmpty)
        }
        Section("Estimate") {
            Text(model.bandBoard.summary(outcome: model.rings, translate: app.text.translate))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let rings = model.rings {
                ForEach(bandIntervalLines(rings), id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(model.info?.hasAngleSweep == true ? "Estimate Radii and Read Angle Marks" : "Estimate Radii") { model.solveBandEdges(app: app) }
                .disabled(!model.bandBoard.canEstimate || model.isBusy)
            Button("Use as Initial Radii for New Targets") { model.applyBandEstimate(app: app) }
                .disabled(model.rings?.apply == nil || model.info?.parameters.family != app.project?.discFamily)
            Button("Save Record") { model.save(app: app) }
                .disabled(model.isBusy)
            Button("Continue to Boundary") { model.selectStage(.boundary) }
        }
    }

    private func bandEdgeTitle(_ edge: CalibrationBandEdge) -> String {
        if let reading = model.bandBoard.saved.first(where: { $0.ringIndex == edge.id }) {
            return String(format: "%@ · %.3f mm", edge.label, reading.radiusMm)
        }
        return edge.label
    }

    private func bandIntervalLines(_ rings: CalibrationRingsOutcome) -> [String] {
        func join(_ values: [Double?]) -> String {
            values.map { $0.map { String(format: "%.2f", $0) } ?? "—" }.joined(separator: " / ")
        }
        var lines = ["Measured widths, dark / light / dark / light / dark (mm): \(join(rings.segmentWidthsMm))",
                     "Measured inner-edge spacings, 1→2 / 2→3 (mm): \(join(rings.innerEdgeSpacingsMm))"]
        if rings.predictedInnerEdgeSpacingsMm.contains(where: { $0 != nil }) {
            lines.append("Spacings predicted from outer edges 1 and 3 (mm): \(join(rings.predictedInnerEdgeSpacingsMm))")
        }
        return lines
    }

    // MARK: Boundary and fine

    private var traceHint: String {
        if model.usesSegments {
            return "Trace the clear boundary in the photo, including bends and turns. One continuous section needs at least 6 points spanning 55% of the recording width. Start another segment where it's hidden. Use either two or more long sections with at least 6 points and 10% width each, or at least 4 short sections with 3 points each. Together they must span 55% of the width."
        }
        if model.info?.artwork == "SingleRadialLine" {
            return "Mark at least six points along the centre of the broad line, from the hub outwards. Include clear inner and outer sections, and add points along bends."
        }
        return "Place points evenly along one clear arm from inside to outside. At least 6 are needed, and at least 16 are recommended. Click a point to remove it."
    }

    @ViewBuilder private var traceSection: some View {
        Section(model.usesSegments ? "Boundary" : "Curve") {
            if model.usesSegments {
                Picker("Segment", selection: $model.boundary.selectedID) {
                    ForEach(model.boundary.segments) { Text(model.boundary.label($0)).tag($0.id) }
                }
                HStack {
                    Button("New Segment") { model.addSegment() }
                        .disabled(model.boundary.segments.count >= BoundaryTrace.maximumSegments)
                    Button("Delete Segment") { model.deleteSegment() }
                        .disabled(model.boundary.segments.count <= 1 && model.boundary.isEmpty)
                }
            } else {
                LabeledContent("Points", value: String(model.tracePoints.count))
            }
            zoomRow
            Button("Clear Points") { model.clearTrace() }
                .disabled(model.measuredPoints.isEmpty)
            Text(traceHint).font(.caption).foregroundStyle(.secondary)
            if let p = model.info?.parameters {
                Text("Starts from the recorded radii: \(CommandBuilder.number(p.innerRadiusMm)) mm inner and \(CommandBuilder.number(p.outerRadiusMm)) mm outer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let outcome = model.outcome, !outcome.candidates.isEmpty {
            Section("Result") {
                Picker("Candidate", selection: Binding(
                    get: { model.selectedCandidateID },
                    set: { id in
                        model.selectedCandidateID = id
                        model.contourConfirmed = false
                    }
                )) {
                    ForEach(Array(outcome.candidates.enumerated()), id: \.element.id) { index, candidate in
                        Text(String(format: "Candidate %d · %.3f mm", index + 1, candidate.rmsErrorMm)).tag(Optional(candidate.id))
                    }
                }
                if let candidate = model.selectedCandidate {
                    LabeledContent("Inner radius", value: String(format: "%.6f mm", candidate.parameters.innerRadiusMm))
                    LabeledContent("Outer radius", value: String(format: "%.6f mm", candidate.parameters.outerRadiusMm))
                    if candidate.parameters.pitchLinear != 0 || candidate.parameters.pitchQuadratic != 0 || candidate.parameters.pitchCubic != 0 {
                        LabeledContent("Pitch, linear", value: String(format: "%.6g", candidate.parameters.pitchLinear))
                        LabeledContent("Pitch, quadratic", value: String(format: "%.6g", candidate.parameters.pitchQuadratic))
                        LabeledContent("Pitch, cubic", value: String(format: "%.6g", candidate.parameters.pitchCubic))
                    }
                    LabeledContent("Mean error", value: String(format: "%.3f mm", candidate.rmsErrorMm))
                    LabeledContent("Largest error", value: String(format: "%.3f mm", candidate.maxErrorMm))
                    if !candidate.accepted {
                        Text("Point errors are high. Correct the red points and fit again, or confirm the match to the photo to apply this candidate.")
                            .font(.caption).foregroundStyle(.red)
                    }
                    if !candidate.recommended {
                        Text("This candidate is not the recommended result. Compare its prediction with the visible photo before applying.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !candidate.outlierPointIndices.isEmpty {
                        Text("\(candidate.outlierPointIndices.count) points are flagged in red for being far from the prediction.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(model.usesSegments
                           ? "I checked both predicted boundaries against the visible photographed sections"
                           : "I checked the full curve; its shape and turns match", isOn: $model.contourConfirmed)
                    Button(model.stage == .fine ? "Apply to Project" : "Use Refined Parameters for New Targets") { model.apply(app: app) }
                        .disabled(model.applyBlockedReason(app: app) != nil)
                    if let reason = model.applyBlockedReason(app: app) {
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.stage == .boundary {
                        Button("Continue to Fine") { model.selectStage(.fine) }
                    }
                }
                ForEach(outcome.warnings, id: \.self) { warning in
                    Text(app.text.translate(warning)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        Section("Search") {
            if model.usesSegments {
                Picker("Radius range", selection: $model.radiusRangeMm) {
                    ForEach(CalibrationModel.boundaryRangesMm, id: \.self) { Text("±\(CommandBuilder.number($0)) mm").tag($0) }
                }
            } else {
                Toggle("Automatic range", isOn: $model.autoRange)
                if !model.autoRange {
                    NumberField(title: "Radius range", value: $model.radiusRangeMm, unit: "mm")
                }
            }
            if model.stage == .fine {
                Toggle("Fit track pitch", isOn: $model.fitDvdPitch)
            }
            Button("Fit Geometry") { model.solve(app: app) }
                .disabled(!model.canSolve)
            Button("Save Record") { model.save(app: app) }
                .disabled(model.info == nil || model.isBusy)
        }
        .onChange(of: model.radiusRangeMm) { _, _ in model.searchChanged() }
        .onChange(of: model.autoRange) { _, _ in model.searchChanged() }
        .onChange(of: model.fitDvdPitch) { _, _ in model.searchChanged() }
    }
}

/// Fits an image of a given size into the view and converts between the two spaces.
private struct FitMapping {
    var viewSize: CGSize
    var imageSize: CGSize

    var scale: CGFloat { min(viewSize.width / max(imageSize.width, 1), viewSize.height / max(imageSize.height, 1)) }
    var origin: CGPoint {
        CGPoint(x: (viewSize.width - imageSize.width * scale) / 2, y: (viewSize.height - imageSize.height * scale) / 2)
    }
    var imageRect: CGRect {
        CGRect(origin: origin, size: CGSize(width: imageSize.width * scale, height: imageSize.height * scale))
    }
    func toView(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
    func toImage(_ point: CGPoint) -> (x: Double, y: Double) { ((point.x - origin.x) / scale, (point.y - origin.y) / scale) }
}

/// Drag the outer-edge and hole-edge control points into place on the photo.
struct PhotoOutlineEditor: View {
    let image: NSImage
    let pixelSize: CGSize
    @Binding var outer: [CalibrationPoint]
    @Binding var hole: [CalibrationPoint]
    var onEdit: () -> Void = {}
    @State private var dragging: (isOuter: Bool, index: Int)?

    var body: some View {
        GeometryReader { proxy in
            let map = FitMapping(viewSize: proxy.size, imageSize: pixelSize)
            ZStack(alignment: .topLeading) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: map.imageRect.width, height: map.imageRect.height)
                    .offset(x: map.imageRect.minX, y: map.imageRect.minY)
                Canvas { context, _ in
                    drawRing(&context, outer, color: .cyan, map)
                    drawRing(&context, hole, color: .orange, map)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragging == nil { dragging = nearest(to: value.startLocation, map) }
                        guard let dragging else { return }
                        let position = map.toImage(value.location)
                        let point = CalibrationPoint(x: min(max(position.x, 0), pixelSize.width - 1),
                                                     y: min(max(position.y, 0), pixelSize.height - 1))
                        if dragging.isOuter { outer[dragging.index] = point } else { hole[dragging.index] = point }
                        onEdit()
                    }
                    .onEnded { _ in dragging = nil }
            )
        }
        .padding(12)
    }

    private func drawRing(_ context: inout GraphicsContext, _ points: [CalibrationPoint], color: Color, _ map: FitMapping) {
        guard points.count > 1 else { return }
        var path = Path()
        path.addLines(points.map { map.toView($0.x, $0.y) })
        path.closeSubpath()
        context.stroke(path, with: .color(color), lineWidth: 1.5)
        for point in points {
            let p = map.toView(point.x, point.y)
            let box = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
            context.fill(Path(ellipseIn: box), with: .color(color))
            context.stroke(Path(ellipseIn: box), with: .color(.white), lineWidth: 1)
        }
    }

    private func nearest(to location: CGPoint, _ map: FitMapping) -> (isOuter: Bool, index: Int)? {
        var best: (isOuter: Bool, index: Int)?
        var bestDistance: CGFloat = 24
        for (isOuter, points) in [(true, outer), (false, hole)] {
            for (index, point) in points.enumerated() {
                let p = map.toView(point.x, point.y)
                let d = hypot(p.x - location.x, p.y - location.y)
                if d < bestDistance {
                    bestDistance = d
                    best = (isOuter, index)
                }
            }
        }
        return best
    }
}

/// A corrected photo with marks over it, in disc millimetres centred on the disc with y down.
/// It can zoom in, because a click at the fitted size is only good to a few tenths of a millimetre.
private struct RectifiedCanvas: View {
    let image: NSImage
    let radiusMm: Double
    let zoom: Double
    let draw: (inout GraphicsContext, (CalibrationPoint) -> CGPoint) -> Void
    let tap: (CalibrationPoint, CGPoint, (CalibrationPoint) -> CGPoint) -> Void

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height) * zoom
            let mmPerPoint = 2 * radiusMm / max(side, 1)
            let toView = { (p: CalibrationPoint) in
                CGPoint(x: side / 2 + p.x / mmPerPoint, y: side / 2 + p.y / mmPerPoint)
            }
            ScrollView([.horizontal, .vertical]) {
                ZStack {
                    Image(nsImage: image).resizable().interpolation(.high)
                    Canvas { context, _ in draw(&context, toView) }
                }
                .frame(width: side, height: side)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    tap(CalibrationPoint(x: (location.x - side / 2) * mmPerPoint, y: (location.y - side / 2) * mmPerPoint), location, toView)
                }
                .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
            }
        }
        .padding(12)
    }
}

private func drawDot(_ context: inout GraphicsContext, at p: CGPoint, color: Color, size: CGFloat = 8) {
    let box = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
    context.fill(Path(ellipseIn: box), with: .color(color))
    context.stroke(Path(ellipseIn: box), with: .color(.white), lineWidth: 1)
}

/// Click each band edge in turn along one radius. The first click sets the guide.
struct BandEdgeEditor: View {
    @ObservedObject var model: CalibrationModel
    let image: NSImage

    var body: some View {
        RectifiedCanvas(image: image, radiusMm: model.rectifiedRadiusMm, zoom: model.zoom) { context, toView in
            let board = model.bandBoard
            if let angle = board.rayAngleDegrees {
                let a = angle * .pi / 180, r = model.physicalOuterRadiusMm
                var guide = Path()
                guide.move(to: toView(CalibrationPoint(x: 0, y: 0)))
                guide.addLine(to: toView(CalibrationPoint(x: r * cos(a), y: r * sin(a))))
                context.stroke(guide, with: .color(.yellow.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
            }
            for edge in board.edges {
                guard let reading = board.saved.first(where: { $0.ringIndex == edge.id }) else { continue }
                let selected = edge.id == board.selectedID
                for point in reading.points ?? [] {
                    let p = toView(point)
                    drawDot(&context, at: p, color: selected ? .orange : .cyan)
                    context.draw(Text(edge.badge).font(.caption2.bold()).foregroundColor(.orange),
                                 at: CGPoint(x: p.x + 7, y: p.y - 7), anchor: .bottomLeading)
                }
            }
        } tap: { point, _, _ in
            model.markBandEdge(point)
        }
    }
}

/// Click to mark the curve on the corrected photo, and click a point to remove it. A boundary
/// target's sections are drawn separately, because they aren't connected to each other.
struct TraceEditor: View {
    @ObservedObject var model: CalibrationModel
    let image: NSImage

    var body: some View {
        RectifiedCanvas(image: image, radiusMm: model.rectifiedRadiusMm, zoom: model.zoom) { context, toView in
            if let candidate = model.selectedCandidate {
                for outline in candidate.outlines where outline.count > 1 {
                    var path = Path()
                    path.addLines(outline.map(toView))
                    context.stroke(path, with: .color(.orange), lineWidth: 2)
                }
            }
            let outliers = Set(model.selectedCandidate?.outlierPointIndices ?? [])
            if model.usesSegments {
                var flatIndex = 0
                for segment in model.boundary.segments {
                    let selected = segment.id == model.boundary.selectedID
                    if segment.points.count > 1 {
                        var path = Path()
                        path.addLines(segment.points.map(toView))
                        context.stroke(path, with: .color(selected ? .cyan : .cyan.opacity(0.5)), lineWidth: selected ? 1.5 : 1)
                    }
                    for point in segment.points {
                        drawDot(&context, at: toView(point), color: outliers.contains(flatIndex) ? .red : selected ? .cyan : .blue)
                        flatIndex += 1
                    }
                }
            } else {
                for (index, point) in model.tracePoints.enumerated() {
                    drawDot(&context, at: toView(point), color: outliers.contains(index) ? .red : .cyan)
                }
            }
        } tap: { point, location, toView in
            func isHit(_ candidate: CalibrationPoint) -> Bool {
                let p = toView(candidate)
                return hypot(p.x - location.x, p.y - location.y) < 8
            }
            if model.usesSegments {
                for segment in model.boundary.segments {
                    if let index = segment.points.firstIndex(where: isHit) {
                        model.removeSegmentPoint(segmentID: segment.id, index: index)
                        return
                    }
                }
                model.addTracePoint(point)
            } else if let index = model.tracePoints.firstIndex(where: isHit) {
                model.removeTracePoint(at: index)
            } else {
                model.addTracePoint(point)
            }
        }
    }
}
