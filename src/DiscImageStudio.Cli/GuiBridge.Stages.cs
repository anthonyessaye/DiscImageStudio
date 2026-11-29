using System.Numerics;
using System.Text.Json;
using DiscImageStudio.BluRay;
using DiscImageStudio.Cd;
using DiscImageStudio.Core.Calibration;
using DiscImageStudio.ImageIO;

namespace DiscImageStudio.Cli;

/// <summary>The stages of the Windows calibration workflow. Coarse reads broad bands to get
/// within reach of the disc's radii, boundary refines them from a wavy boundary, and fine
/// traces a thin cross arm, which can also fit the track pitch.</summary>
internal static partial class GuiBridge
{
    private const int HighResolutionTargetSize = 8192;
    private const double PhysicalMinimumRadiusMm = 7.5;

    private static readonly Lazy<BluRayGray8Raster> BluRayReferenceRaster = new(() => new(
        CalibrationReferencePattern.PixelSize, CalibrationReferencePattern.PixelSize,
        CalibrationReferencePattern.ReadGrayPixels()));

    /// <summary>No stage keeps the target every earlier version of this bridge made.</summary>
    private static CalibrationArtwork StageArtwork(string? stage, CalibrationParameters parameters)
    {
        switch (stage)
        {
            case null: return CalibrationArtwork.SweptReference;
            case "coarse":
                if (!CalibrationWideBandPattern.SupportsAngleSweep(parameters))
                    throw new ArgumentException("This disc type, capacity or drawing range does not support coarse angle calibration. Check the preset and sector count, or use boundary calibration.");
                return CalibrationArtwork.AngleSweepBands;
            case "boundary": return CalibrationArtwork.WavyBoundary;
            case "fine": return CalibrationArtwork.ReferenceCross;
            default: throw new ArgumentException($"Unknown calibration stage '{stage}'.");
        }
    }

    /// <summary>The stage a saved record belongs to. Windows also measures rings on older cross
    /// targets; here they trace the cross, which those targets still support.</summary>
    private static string StageOf(CalibrationSession session)
    {
        CalibrationTarget target = session.Target;
        if (target.HasClockRuler || target.HasRadialArcDashes) return "windowsOnly";
        if (target.HasWideAddressBands) return "coarse";
        return target.HasSingleRadialLine || target.HasBoundaryPattern ? "boundary" : "fine";
    }

    /// <summary>The band edges to mark, in order of increasing radius.</summary>
    private static object[] BandEdges(CalibrationTarget target)
    {
        if (!target.HasWideAddressBands) return [];
        IReadOnlyList<CalibrationRing> bands = target.VisibleRings;
        int count = bands.Count;
        return CalibrationRingFitter.WideBandEdgeOrder.Where(id => id < 2 * count).Select(id =>
        {
            CalibrationRing band = bands[id % count];
            bool outer = id >= count;
            return (object)new
            {
                id,
                band = id % count + 1,
                isOuter = outer,
                nominalRadiusMm = outer ? band.InnerRadiusMm + band.WidthMm : band.InnerRadiusMm,
            };
        }).ToArray();
    }

    /// <summary>Marks made on Windows that this app has no editor for stay in the record, as
    /// long as the photo and its correction are unchanged.</summary>
    private static CalibrationPhotoSession? KeepWindowsMeasurements(CalibrationSession session, CalibrationPhotoSession? incoming)
    {
        if (incoming is null || session.Photo is not { } saved || !incoming.RectificationConfirmed
            || saved.ImagePngBase64 != incoming.ImagePngBase64
            || saved.PhysicalOuterRadiusMm != incoming.PhysicalOuterRadiusMm
            || !saved.OuterBoundary.SequenceEqual(incoming.OuterBoundary)
            || !saved.HoleBoundary.SequenceEqual(incoming.HoleBoundary))
            return incoming;
        bool bands = session.Target.HasWideAddressBands;
        IReadOnlyList<CalibrationRingObservation>? rings = bands ? incoming.RingObservations : saved.RingObservations;
        CalibrationRingArcDraft? draft = saved.ArcDraft;
        if (draft is { Points.Count: > 0 } && rings?.Any(ring => ring.RingIndex == draft.RingIndex) == true) draft = null;
        return incoming with
        {
            RingObservations = rings,
            UseRingSeed = !bands && saved.UseRingSeed,
            ArcDraft = draft,
            BandRaySelection = draft is null ? incoming.BandRaySelection : null,
            PreferredClockAngleDegrees = saved.PreferredClockAngleDegrees,
            RadialArcLengths = saved.RadialArcLengths,
        };
    }

    private static bool SamePhoto(CalibrationPhotoSession? a, CalibrationPhotoSession? b) =>
        a is not null && b is not null && JsonSerializer.Serialize(a, Json) == JsonSerializer.Serialize(b, Json);

    private static bool ResidualAccepted(double rms, double maximum) =>
        double.IsFinite(rms) && double.IsFinite(maximum) && rms <= 0.35 && maximum <= 0.8;

    /// <summary>The estimate a coarse measurement can safely hand on, or null. Windows applies
    /// the same test before a band or ring estimate can be used.</summary>
    private static CalibrationParameters? RingEstimateAccepted(CalibrationFitResult fit, double physicalRadius) =>
        fit.Succeeded && fit.Candidates.FirstOrDefault() is { } candidate
        && candidate.Parameters.InnerRadiusMm >= PhysicalMinimumRadiusMm && candidate.Parameters.OuterRadiusMm <= physicalRadius
        && ResidualAccepted(candidate.RmsErrorMm, candidate.MaxErrorMm)
            ? candidate.Parameters
            : null;

    /// <summary>Estimates the radii from the marked band edges. When all six lie along one radius
    /// it also reads the angle marks in the corrected photo, which refines the estimate.</summary>
    private static object CalibrationRings(Options options, CancellationToken token)
    {
        CalibrationSession session = CalibrationSessionJson.Load(options.Require("session"));
        CalibrationTarget target = session.Target;
        if (!target.HasWideAddressBands)
            throw new ArgumentException("This record has no band edges to measure.");
        CalibrationPhotoSession photo = session.Photo
            ?? throw new ArgumentException("Import and correct a photo of this disc first.");
        IReadOnlyList<CalibrationRingObservation> observations = photo.RingObservations ?? [];
        double physical = photo.PhysicalOuterRadiusMm;

        CalibrationFitResult fit = CalibrationRingFitter.Fit(target, observations, token);
        CalibrationParameters? estimate = RingEstimateAccepted(fit, physical);
        bool oneRay = AllSixOnOneRay(observations);
        CalibrationAngleSweepResult? sweep = null;
        if (target.HasAngleSweep && oneRay && estimate is not null && options.Optional("input") is { } input)
        {
            double canvas = physical + 3;
            double? first = observations.OrderBy(o => o.RingIndex).FirstOrDefault(o => o.Points is { Count: 1 })?.Points?[0] is { } point
                ? BearingDegrees(point) : null;
            sweep = CalibrationAngleSweepReader.Read(target, observations, canvas, RectifiedSampler(input, canvas), first, token);
        }
        CalibrationParameters? corrected = sweep?.Corrected is { } p
            && p.InnerRadiusMm >= PhysicalMinimumRadiusMm && p.OuterRadiusMm <= physical && p.OuterRadiusMm > p.InnerRadiusMm ? p : null;
        CalibrationWideBandIntervals intervals = CalibrationRingFitter.GetWideBandIntervals(target, observations);
        CalibrationFitCandidate? best = fit.Candidates.FirstOrDefault();
        return new
        {
            succeeded = fit.Succeeded,
            warnings = fit.Warnings,
            estimate = best is null ? null : new { parameters = best.Parameters, rmsErrorMm = best.RmsErrorMm, maxErrorMm = best.MaxErrorMm },
            accepted = estimate is not null,
            oneRay,
            sweepStatus = sweep?.Status.ToString(),
            sweepStations = sweep?.StationCount ?? 0,
            degreesPerTurnOffset = sweep?.DegreesPerTurnOffset ?? [],
            corrected,
            // Corrected radii win when the angle marks could be read. Either way only radii carry
            // over: broad bands measure them at constant pitch, and say nothing about pitch shape.
            apply = corrected ?? estimate,
            segmentWidthsMm = intervals.SegmentWidthsMm,
            innerEdgeSpacingsMm = intervals.InnerEdgeSpacingsMm,
            predictedInnerEdgeSpacingsMm = intervals.PredictedInnerEdgeSpacingsMm,
        };
    }

    private static double BearingDegrees(CalibrationPoint p) => Math.Atan2(p.Y, p.X) * 180 / Math.PI;

    private static bool AllSixOnOneRay(IReadOnlyList<CalibrationRingObservation> observations)
    {
        if (observations.Count != 6 || observations.Any(o => o.Points is not { Count: 1 })) return false;
        double[] angles = observations.Select(o => BearingDegrees(o.Points![0])).ToArray();
        return angles.All(a => angles.All(b => Math.Abs(Math.IEEERemainder(a - b, 360)) <= 3));
    }

    /// <summary>Colour at a position in disc millimetres on a corrected photo, in [0,1], with the
    /// same pixel convention the correction used. Outside the photo reads as black.</summary>
    private static Func<double, double, Vector3> RectifiedSampler(string path, double canvasRadius)
    {
        BgraRaster raster = RasterCodec.LoadBgra32(path);
        if (raster.Width != raster.Height) throw new ArgumentException("A corrected photo must be square.");
        int size = raster.Width;
        byte[] pixels = raster.Pixels;
        double center = (size - 1) / 2.0, scale = size / (2 * canvasRadius);
        Vector3 Rgb(int offset) => new(pixels[offset + 2], pixels[offset + 1], pixels[offset]);
        return (xMm, yMm) =>
        {
            double x = center + xMm * scale, y = center + yMm * scale;
            int x0 = (int)Math.Floor(x), y0 = (int)Math.Floor(y);
            if ((uint)x0 >= (uint)(size - 1) || (uint)y0 >= (uint)(size - 1)) return Vector3.Zero;
            int top = 4 * (y0 * size + x0), bottom = top + 4 * size;
            float fx = (float)(x - x0), fy = (float)(y - y0);
            return Vector3.Lerp(Vector3.Lerp(Rgb(top), Rgb(top + 4), fx),
                Vector3.Lerp(Rgb(bottom), Rgb(bottom + 4), fx), fy) * (1f / 255);
        };
    }
}
