import Foundation

/// The six band edges of a coarse target, marked one at a time along a single radius. These are
/// the Windows page's rules. Marking along one radius keeps neighbouring widths comparable, and
/// it's what lets the engine read the angle marks.
public struct BandEdgeBoard: Equatable, Sendable {
    public static let rayToleranceDegrees = 3.0
    public static let minimumRadiusMm = 7.5

    public enum Rejection: Equatable, Sendable {
        case alreadyMarked, offDisc, offRay, crossesAnotherEdge

        public func message(edge: String) -> String {
            switch self {
            case .alreadyMarked: "The \(edge) already has a reading. Remeasure the selected edge to replace it."
            case .offDisc: "Points must lie between the centre hole and the disc's outer edge."
            case .offRay: "Click along the same guide. Keep the bearings within 3° of each other, or clear the points to change direction."
            case .crossesAnotherEdge: "This radius would cross a previously marked edge. Check the selected edge and click again."
            }
        }
    }

    /// In order of increasing radius.
    public let edges: [CalibrationBandEdge]
    /// True on the current target. Older band targets keep readings that have no single point.
    public let hasAngleMarks: Bool
    public let schemaVersion: Int
    public private(set) var observations: [Int: CalibrationRingObservation] = [:]
    public var selectedID: Int?

    public init(edges: [CalibrationBandEdge] = [], hasAngleMarks: Bool = true, schemaVersion: Int = 13,
                saved: [CalibrationRingObservation] = [], selectedID: Int? = nil) {
        self.edges = edges
        self.hasAngleMarks = hasAngleMarks
        self.schemaVersion = schemaVersion
        for observation in saved { observations[observation.ringIndex] = observation }
        self.selectedID = selectedID.flatMap { id in edges.contains { $0.id == id } ? id : nil } ?? nextUnmarked(after: nil)
    }

    public var saved: [CalibrationRingObservation] { observations.keys.sorted().compactMap { observations[$0] } }
    public var markedCount: Int { observations.count }
    public var selectedEdge: CalibrationBandEdge? { edges.first { $0.id == selectedID } }
    public var isComplete: Bool { !edges.isEmpty && observations.count == edges.count }

    private static func bearing(_ point: CalibrationPoint) -> Double { atan2(point.y, point.x) * 180 / .pi }

    /// The direction set by the first click, in degrees with y down.
    public var rayAngleDegrees: Double? {
        saved.first { $0.points?.count == 1 }?.points.map { Self.bearing($0[0]) }
    }

    /// Whether the engine can read the angle marks from these readings.
    public var allOnOneRay: Bool {
        guard observations.count == 6, saved.allSatisfy({ $0.points?.count == 1 }) else { return false }
        let angles = saved.map { Self.bearing($0.points![0]) }
        return angles.allSatisfy { a in angles.allSatisfy { b in Self.isWithinRay(a, b) } }
    }

    /// Both edges of the first and last bands, or just their inner edges on the oldest targets.
    public var canEstimate: Bool {
        let count = edges.count / 2
        guard count > 0, observations[0] != nil, observations[count - 1] != nil else { return false }
        return (schemaVersion == 11 && observations.keys.allSatisfy { $0 < count })
            || (observations[count] != nil && observations[2 * count - 1] != nil)
    }

    private static func isWithinRay(_ first: Double, _ second: Double) -> Bool {
        abs(remainder(first - second, 360)) <= rayToleranceDegrees
    }

    /// Records a click for the selected edge and moves on to the next unmarked one.
    public mutating func mark(_ point: CalibrationPoint, physicalOuterRadiusMm: Double) -> Rejection? {
        guard let selected = selectedID else { return nil }
        if observations[selected] != nil { return .alreadyMarked }
        let radius = hypot(point.x, point.y)
        guard radius.isFinite, radius >= Self.minimumRadiusMm, radius <= physicalOuterRadiusMm else { return .offDisc }
        let angle = Self.bearing(point)
        if saved.contains(where: { $0.points?.count == 1 && !Self.isWithinRay(angle, Self.bearing($0.points![0])) }) {
            return .offRay
        }
        var beforeSelection = true
        for edge in edges {
            if edge.id == selected {
                beforeSelection = false
            } else if let other = observations[edge.id], beforeSelection ? other.radiusMm >= radius : other.radiusMm <= radius {
                return .crossesAnotherEdge
            }
        }
        observations[selected] = CalibrationRingObservation(ringIndex: selected, radiusMm: radius, points: [point])
        selectedID = nextUnmarked(after: selected) ?? selected
        return nil
    }

    public mutating func removeSelected() {
        if let selectedID { observations[selectedID] = nil }
    }

    /// Clears the readings that follow the guide, so the direction can change.
    public mutating func restart() {
        observations = hasAngleMarks ? [:] : observations.filter { $0.value.points?.count != 1 }
        selectedID = nextUnmarked(after: nil) ?? edges.first?.id
    }

    private func nextUnmarked(after id: Int?) -> Int? {
        guard !edges.isEmpty else { return nil }
        let start = id.flatMap { id in edges.firstIndex { $0.id == id }.map { $0 + 1 } } ?? 0
        for step in 0..<edges.count {
            let edge = edges[(start + step) % edges.count]
            if observations[edge.id] == nil { return edge.id }
        }
        return nil
    }

    /// What to tell the user about the current readings or result. Mirrors the Windows summary.
    public func summary(outcome: CalibrationRingsOutcome?, translate: (String) -> String = { $0 }) -> String {
        guard let outcome else {
            return "\(markedCount) of \(edges.count) boundaries measured. Both edges of bands 1 and 3 allow an estimate. Add band 2 to check both light gaps and inner-edge spacings."
        }
        guard let estimate = outcome.estimate else {
            return outcome.warnings.map(translate).joined(separator: "\n")
        }
        let p = estimate.parameters
        let radii = String(format: "Estimated initial radii: %.2f mm inner, %.2f mm outer.", p.innerRadiusMm, p.outerRadiusMm)
        guard outcome.accepted else {
            return radii + "\nThe estimate falls outside the disc or the residual is too large. Check the disc size, ring numbers, and arc alignment."
        }
        guard hasAngleMarks else {
            return radii + "\n" + (markedCount == 2
                ? "Two edges determine the two radii. Measure band 2 to check the readings."
                : String(format: "Maximum residual across measured boundaries: %.2f mm. Photo scale affects all readings.", estimate.maxErrorMm))
        }
        if let corrected = outcome.corrected {
            let offsets = outcome.degreesPerTurnOffset.map { String(format: "%+.2f°", $0) }.joined(separator: " / ")
            return String(format: "Corrected radii: inner %.3f mm, outer %.3f mm; %d angle marks verified. Band estimate: %.3f / %.3f mm. Apply uses the corrected values.",
                          corrected.innerRadiusMm, corrected.outerRadiusMm, outcome.sweepStations, p.innerRadiusMm, p.outerRadiusMm)
                + "\nAngle offsets per nominal turn at the inner, middle and outer marks: \(offsets). Positive values mean the same sectors span a larger angle on the disc."
        }
        let hint = markedCount < 6
            ? "Estimate from band edges only. Mark all six boundaries to read the angle marks."
            : !outcome.oneRay
                ? "The saved measurements are retained. To read the angle marks, mark all six boundaries along one radius."
                : "The stripes were too weak or the readings disagreed. Only the band-edge estimate is available. Try photographing the same disc with different lighting."
        return radii + "\n" + hint
    }
}

/// The separate sections traced along a boundary target. Points stay in the order they were
/// clicked, because the fitter treats neighbours in a section as connected along the boundary.
public struct BoundaryTrace: Equatable, Sendable {
    public static let maximumSegments = 64
    public static let maximumPoints = 4000
    public static let minimumSegments = 4
    public static let minimumPointsPerSegment = 3
    public static let minimumContinuousPoints = 6

    public private(set) var segments: [CalibrationBoundarySegment]
    public var selectedID: Int

    public init(saved: [CalibrationBoundarySegment] = []) {
        segments = saved.isEmpty ? [CalibrationBoundarySegment(id: 0)] : saved
        selectedID = segments[0].id
    }

    public var pointCount: Int { segments.reduce(0) { $0 + $1.points.count } }
    /// Every point in segment order, the order the engine's outlier indices count in.
    public var allPoints: [CalibrationPoint] { segments.flatMap(\.points) }
    public var isEmpty: Bool { pointCount == 0 }

    /// The engine's point-count gate. Coverage and whether the fit is well determined are
    /// checked by the fit itself.
    public var hasEnoughPoints: Bool {
        let filled = segments.filter { !$0.points.isEmpty }
        return !filled.isEmpty && filled.allSatisfy { $0.points.count >= Self.minimumPointsPerSegment }
            && (filled.count >= Self.minimumSegments || filled.contains { $0.points.count >= Self.minimumContinuousPoints })
    }

    public func label(_ segment: CalibrationBoundarySegment) -> String {
        "Segment \(segment.id + 1) · \(segment.points.count) points"
    }

    public mutating func add(_ point: CalibrationPoint) {
        guard pointCount < Self.maximumPoints, let index = segments.firstIndex(where: { $0.id == selectedID }) else { return }
        segments[index].points.append(point)
    }

    public mutating func remove(segmentID: Int, pointIndex: Int) {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }),
              segments[index].points.indices.contains(pointIndex) else { return }
        segments[index].points.remove(at: pointIndex)
    }

    /// Reuses an empty section rather than piling up unmarked ones.
    public mutating func addSegment() {
        if let empty = segments.first(where: { $0.points.isEmpty }) {
            selectedID = empty.id
            return
        }
        guard segments.count < Self.maximumSegments,
              let id = (0..<Self.maximumSegments).first(where: { candidate in !segments.contains { $0.id == candidate } })
        else { return }
        segments.append(CalibrationBoundarySegment(id: id))
        selectedID = id
    }

    public mutating func deleteSelected() {
        segments.removeAll { $0.id == selectedID }
        if segments.isEmpty { segments = [CalibrationBoundarySegment(id: 0)] }
        selectedID = segments[0].id
    }

    public mutating func clear() {
        self = BoundaryTrace()
    }
}

public enum CalibrationRules {
    /// The disc's sector count for a new target, once it's known to suit this project's family.
    public static func sectors(from media: DiscMedia, family: DiscFamily) throws -> Int64 {
        let matches: Bool
        switch family {
        case .cd: matches = media.mediaClass == .cd
        case .dvd: matches = media.mediaClass == .dvd
        case .bd: matches = media.mediaClass == .bd
        }
        guard matches else {
            throw DiscBurnFailure("The disc in the drive is a \(media.mediaClass.rawValue), but this project is for \(family.label).")
        }
        let sectors = media.totalBlocks
        var valid = sectors > 0 && sectors <= Int64(UInt32.max)
        if family == .bd { valid = valid && sectors <= 12_219_392 && sectors % 32 == 0 }
        guard valid else {
            throw DiscBurnFailure("Read \(sectors.formatted()) sectors, outside the supported range for \(family.label) calibration.")
        }
        return sectors
    }
}
