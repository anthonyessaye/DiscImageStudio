using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using DiscImageStudio.BluRay;
using DiscImageStudio.Cd;
using DiscImageStudio.Core;
using DiscImageStudio.Core.Calibration;
using DiscImageStudio.Dvd;
using DiscImageStudio.ImageIO;
using DiscImageStudio.Services;

namespace DiscImageStudio.Cli;

/// <summary>Commands for the macOS app: the engine features that the Windows app calls in
/// process and the disc modules don't expose. Each writes one JSON document to stdout and
/// reports failure the usual way (message on stderr, non-zero exit). They stay out of the
/// module catalog and --help because they are an app interface, not a user-facing one.</summary>
internal static partial class GuiBridge
{
    private const string Prefix = "gui-";
    private const double PhysicalHoleRadiusMm = 7.5;

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        Converters = { new JsonStringEnumConverter() },
    };

    internal static bool IsBridgeCommand(string command)
        => command.StartsWith(Prefix, StringComparison.Ordinal);

    internal static int Run(string[] args)
    {
        Options options = new(args.Skip(1));
        using CancellationTokenSource cancellation = new();
        ConsoleCancelEventHandler onCancel = (_, e) =>
        {
            e.Cancel = true;
            cancellation.Cancel();
        };
        Console.CancelKeyPress += onCancel;
        try
        {
            object result = args[0] switch
            {
                "gui-presets" => Presets(options),
                "gui-project-validate" => ProjectValidate(options),
                "gui-drawing-plan" => DrawingPlan(options),
                "gui-bd-preview" => BluRayPreview(options, cancellation.Token),
                "gui-dvd-tone-preview" => DvdTonePreviewCommand(options, cancellation.Token),
                "gui-artifact-info" => ArtifactInfo(options),
                "gui-sweep-generate" => SweepGenerate(options, cancellation.Token),
                "gui-sweep-simulate" => SweepSimulate(options, cancellation.Token),
                "gui-sweep-read" => SweepRead(options, cancellation.Token),
                "gui-preset-save" => PresetSave(options),
                "gui-preview-overlay" => PreviewOverlay(options, cancellation.Token),
                "gui-calibration-create" => CalibrationCreate(options, cancellation.Token),
                "gui-calibration-info" => CalibrationInfo(options),
                "gui-calibration-save" => CalibrationSave(options),
                "gui-calibration-render" => CalibrationRender(options, cancellation.Token),
                "gui-calibration-generate" => CalibrationGenerate(options, cancellation.Token),
                "gui-calibration-fit" => CalibrationFit(options, cancellation.Token),
                "gui-calibration-rings" => CalibrationRings(options, cancellation.Token),
                "gui-photo-rectify" => PhotoRectify(options, cancellation.Token),
                _ => throw new ArgumentException($"Unknown command '{args[0]}'."),
            };
            Console.WriteLine(JsonSerializer.Serialize(result, Json));
            return 0;
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
        }
    }

    // ---- Presets and projects ----

    private static object Presets(Options options)
    {
        DiscPresetJsonDocument builtIn = DiscPresetJsonStore.LoadBuiltIn();
        string? userFile = options.Optional("user-file");
        return userFile is not null && File.Exists(userFile)
            ? DiscPresetJsonStore.Merge(builtIn, DiscPresetJsonStore.Load(userFile))
            : builtIn;
    }

    /// <summary>Runs the file through the real store, so a project written by the Mac app is
    /// known to open on Windows. Load throws with the reason if it wouldn't.</summary>
    private static object ProjectValidate(Options options)
    {
        ProjectDocument document = ProjectJsonStore.Load(options.Require("input"));
        ProjectJsonStore.Validate(document);
        return new { ok = true, schemaVersion = document.SchemaVersion };
    }

    // ---- Previews ----

    /// <summary>Where the picture is drawn once a files folder takes part of the disc.</summary>
    private static object DrawingPlan(Options options)
    {
        string family = options.Require("family");
        string dataDirectory = options.Require("data-dir");
        string? label = options.Optional("volume-label");
        bool outer = options.Require("file-position") == "outer";
        switch (family)
        {
            case "cd":
            {
                CdDataLayoutPlan plan = CdDataImageGenerator.PrepareLayout(dataDirectory,
                    CdDisc(options, "r0", "r1", "pitch"),
                    label ?? "CD_IMAGE", outer);
                return new { start = (long)plan.DrawingStartLba, end = (long)plan.DrawingEndLbaExclusive };
            }
            case "dvd":
            {
                DvdHybridStreamingPlan plan = DvdStreamingGenerator.PrepareHybrid(dataDirectory, DvdOptions(options),
                    label ?? "DISC_IMAGE", filesAtOuterRing: outer);
                return new { start = (long)plan.DrawingStartLba, end = (long)plan.DrawingStartLba + plan.DrawingSectors };
            }
            case "bd":
            {
                BluRayIsoPlan plan = BluRayIsoGenerator.PrepareDrawing(BluRayDisc(options, "r0", "r1", "pitch"), dataDirectory,
                    label ?? "BD_IMAGE", filesAtOuterRing: outer);
                return new { start = (long)plan.DrawingStartSector, end = (long)plan.DrawingEndSectorExclusive };
            }
            default:
                throw new ArgumentException($"Unknown disc family '{family}'.");
        }
    }

    private static object BluRayPreview(Options options, CancellationToken token)
    {
        string mode = options.Require("mode");
        string input = options.Require("input");
        string output = Path.GetFullPath(options.Require("output"));
        int size = options.Int("size");
        if (mode == "projection")
        {
            BluRayDiscParameters disc = BluRayDisc(options, "r0", "r1", "pitch");
            BluRayPreviewRenderer.RenderProjection(input, output, disc, size, options.Bool("invert"), Tone(options), token);
            return new { output, drawingStart = 0L, drawingEnd = (long)disc.TotalSectors, hasSidecar = false, hasFileRegion = false };
        }

        BluRayDiscParameters actual = BluRayDisc(options, "actual-r0", "actual-r1", "actual-pitch");
        switch (mode)
        {
            case "calibration":
            {
                BluRayDiscParameters generated = BluRayDisc(options, "r0", "r1", "pitch");
                uint start = (uint)options.Long("drawing-start", 0);
                uint end = (uint)options.Long("drawing-end", generated.TotalSectors);
                BluRayPreviewRenderer.RenderCalibration(input, output, generated, actual, start, end, size,
                    options.Bool("invert"), token, Tone(options));
                return new { output, drawingStart = start, drawingEnd = end, hasSidecar = false, hasFileRegion = false };
            }
            case "readback":
            {
                // A finished ISO carries its own range in its sidecar; the current project
                // settings may have moved on since it was generated.
                BluRayIsoMetadata? metadata = BluRayIsoMetadata.TryLoad(input);
                uint start = metadata?.DrawingStartSector ?? 0;
                uint? end = metadata?.DrawingEndSectorExclusive;
                BluRayPreviewRenderer.RenderReadback(input, output, actual, size, token, start, end);
                return new
                {
                    output,
                    drawingStart = start,
                    drawingEnd = end ?? actual.TotalSectors,
                    hasSidecar = metadata is not null,
                    hasFileRegion = metadata?.UdfTimestamp is not null,
                };
            }
            default:
                throw new ArgumentException($"Unknown preview mode '{mode}'.");
        }
    }

    /// <summary>What a generated file's sidecar records, so a file made earlier or on another
    /// machine reads back with the geometry it was made with.</summary>
    private static object ArtifactInfo(Options options)
    {
        string input = options.Require("input");
        switch (options.Require("family"))
        {
            case "cd":
                if (input.EndsWith(".iso", StringComparison.OrdinalIgnoreCase))
                {
                    CdDataImageMetadata? data = CdDataImageMetadata.TryLoad(input);
                    return new
                    {
                        hasSidecar = data is not null,
                        innerRadiusMm = data?.Parameters.InnerRadiusMm,
                        outerRadiusMm = data?.Parameters.OuterRadiusMm,
                        sectors = data?.Parameters.Sectors,
                        pitchLinear = data?.Parameters.PitchLinear,
                        pitchQuadratic = data?.Parameters.PitchQuadratic,
                        pitchCubic = data?.Parameters.PitchCubic,
                        drawingStart = (long?)data?.DrawingStartLba,
                        drawingEnd = (long?)data?.DrawingEndLbaExclusive,
                        hasFileRegion = data is not null,
                    };
                }
                CdTrackMetadata? track = CdTrackMetadata.TryLoad(input);
                return new
                {
                    hasSidecar = track is not null,
                    innerRadiusMm = track?.InnerRadiusMm,
                    outerRadiusMm = track?.OuterRadiusMm,
                    sectors = track?.Sectors,
                    pitchLinear = track?.PitchLinear,
                    pitchQuadratic = track?.PitchQuadratic,
                    pitchCubic = track?.PitchCubic,
                    interleaved = track?.Interleaved,
                    hasFileRegion = false,
                };
            case "dvd":
                DvdImageMetadata? dvd = DvdImageMetadata.TryLoad(input);
                return new
                {
                    hasSidecar = dvd is not null,
                    innerRadiusMm = dvd?.InnerRadiusMm,
                    outerRadiusMm = dvd?.OuterRadiusMm,
                    sectors = (long?)dvd?.TotalSectors,
                    pitchLinear = dvd?.PitchLinear,
                    pitchQuadratic = dvd?.PitchQuadratic,
                    pitchCubic = dvd?.PitchCubic,
                    drawingStart = (long?)dvd?.DrawingStartLba,
                    drawingEnd = (long?)dvd?.DrawingEndLbaExclusive,
                    hasFileRegion = dvd?.HasFileSystem ?? false,
                };
            case "bd":
                BluRayIsoMetadata? bd = BluRayIsoMetadata.TryLoad(input);
                return new
                {
                    hasSidecar = bd is not null,
                    innerRadiusMm = bd?.InnerRadiusMm,
                    outerRadiusMm = bd?.OuterRadiusMm,
                    sectors = (long?)bd?.TotalSectors,
                    pitchLinear = bd?.PitchLinear,
                    pitchQuadratic = bd?.PitchQuadratic,
                    pitchCubic = bd?.PitchCubic,
                    drawingStart = (long?)bd?.DrawingStartSector,
                    drawingEnd = (long?)bd?.DrawingEndSectorExclusive,
                    hasFileRegion = bd?.UdfTimestamp is not null,
                };
            default:
                throw new ArgumentException("Unknown disc family.");
        }
    }

    /// <summary>The Design page's small tone preview for DVD.</summary>
    private static object DvdTonePreviewCommand(Options options, CancellationToken token)
    {
        string output = Path.GetFullPath(options.Require("output"));
        DvdTonePreview.Render(options.Require("input"), output,
            DvdOptions(options) with { Tone = Tone(options) }, options.Int("size"), options.Int("samples-per-sector"), token);
        return new { output };
    }

    /// <summary>Adds or replaces one preset in the user's preset file, which is then merged
    /// over the built-in list by gui-presets.</summary>
    private static object PresetSave(Options options)
    {
        string path = options.Require("user-file");
        DiscPresetJsonDocument document = File.Exists(path)
            ? DiscPresetJsonStore.Load(path)
            : DiscPresetJsonStore.CreateInitialUserDocument();
        string id = options.Require("id");
        string name = options.Require("name");
        string description = options.Optional("description") ?? name;
        double inner = options.Double("r0"), outer = options.Double("r1");
        string family = options.Require("family");
        document = family switch
        {
            "cd" => document with
            {
                CdPresets = [.. document.CdPresets.Where(p => p.Id != id),
                    new CdDiscPresetDefinition(id, name, description, options.Long("sectors"), inner, outer,
                        PitchLinear: options.Double("pitch-linear", 0),
                        PitchQuadratic: options.Double("pitch-quadratic", 0),
                        PitchCubic: options.Double("pitch-cubic", 0))],
            },
            "dvd" => document with
            {
                DvdPresets = [.. document.DvdPresets.Where(p => p.Id != id),
                    new DvdDiscPresetDefinition(id, name, description, (uint)options.Long("sectors"), inner, outer,
                        PitchLinear: options.Double("pitch-linear", 0),
                        PitchQuadratic: options.Double("pitch-quadratic", 0),
                        PitchCubic: options.Double("pitch-cubic", 0))],
            },
            "bd" => document with
            {
                BluRayPresets = [.. (document.BluRayPresets ?? []).Where(p => p.Id != id),
                    new BluRayDiscPresetDefinition(id, name, description, (uint)options.Long("sectors"), inner, outer,
                        options.Bool("invert"),
                        PitchLinear: options.Double("pitch-linear", 0),
                        PitchQuadratic: options.Double("pitch-quadratic", 0),
                        PitchCubic: options.Double("pitch-cubic", 0))],
            },
            _ => throw new ArgumentException($"Unknown disc family '{family}'."),
        };
        DiscPresetJsonStore.Save(path, document);
        return new { id };
    }

    /// <summary>Paints the area files occupy on a preview PNG. Presentation only: generated
    /// images never pass through here. The pixel-to-mm conventions differ per family because
    /// each renderer's own convention has to be matched.</summary>
    private static object PreviewOverlay(Options options, CancellationToken token)
    {
        string path = options.Require("input");
        uint start = (uint)options.Long("drawing-start");
        uint end = (uint)options.Long("drawing-end");
        double inner = options.Double("actual-r0"), outer = options.Double("actual-r1");
        double drawingInner, drawingOuter;
        bool dvdPixels = false;
        double? cdImageOuter = null;
        string family = options.Require("family");
        switch (family)
        {
            case "cd":
            {
                CdDiscParameters disc = CdDisc(options, "actual-r0", "actual-r1", "actual-pitch");
                drawingInner = disc.RadiusFromByte((long)start * CdDiscParameters.BytesPerSector);
                drawingOuter = disc.RadiusFromByte((long)end * CdDiscParameters.BytesPerSector);
                cdImageOuter = disc.ImageOuterRadiusMm;
                break;
            }
            case "dvd":
            {
                DvdStreamingOptions disc = DvdOptions(options, "actual-r0", "actual-r1", "actual-pitch");
                disc.Validate();
                double length = disc.TotalSectors * 38688.0 * disc.ChannelBitLengthNm * 1e-6;
                DvdTrackGeometry geometry = DvdTrackGeometry.Create(disc.InnerRadiusMm, disc.OuterRadiusMm, length,
                    disc.PitchLinear, disc.PitchQuadratic, disc.PitchCubic);
                drawingInner = geometry.RadiusAtArcLength(length * ((double)start / disc.TotalSectors));
                drawingOuter = geometry.RadiusAtArcLength(length * ((double)end / disc.TotalSectors));
                dvdPixels = true;
                break;
            }
            case "bd":
            {
                BluRayDiscParameters disc = BluRayDisc(options, "actual-r0", "actual-r1", "actual-pitch");
                BluRayTrackGeometry geometry = new(disc);
                drawingInner = geometry.AtSector(start).RadiusMm;
                drawingOuter = geometry.AtSector(end).RadiusMm;
                break;
            }
            default:
                throw new ArgumentException($"Unknown disc family '{family}'.");
        }

        BgraRaster raster = RasterCodec.LoadBgra32(path);
        if (raster.Width != raster.Height) throw new ArgumentException("Disc previews must be square.");
        int size = raster.Width;
        double centre = cdImageOuter.HasValue ? size / 2.0 : (size - 1) / 2.0;
        double mmPerPixel = (cdImageOuter ?? outer) * 2 / (dvdPixels ? size - 1 : size);
        for (int y = 0; y < size; y++)
        {
            token.ThrowIfCancellationRequested();
            double dy = (y - centre) * mmPerPixel;
            for (int x = 0; x < size; x++)
            {
                double dx = (x - centre) * mmPerPixel;
                double r2 = dx * dx + dy * dy;
                if (r2 < inner * inner || r2 >= outer * outer
                    || (r2 >= drawingInner * drawingInner && r2 < drawingOuter * drawingOuter))
                    continue;
                int offset = (y * size + x) * 4;
                // #FACC15, the file-region colour in the preview legend.
                raster.Pixels[offset] = 21;
                raster.Pixels[offset + 1] = 204;
                raster.Pixels[offset + 2] = 250;
                raster.Pixels[offset + 3] = 255;
            }
        }
        RasterCodec.SavePng(path, size, size, raster.Pixels, grayscale: false);
        return new { output = path };
    }

    // ---- Calibration ----

    private static object CalibrationCreate(Options options, CancellationToken token)
    {
        string family = options.Require("family");
        CalibrationParameters parameters = family switch
        {
            "cd" => new(CalibrationDiscKind.Cd, options.Double("r0"), options.Double("r1"), options.Long("sectors"),
                CdDiscParameters.StandardLinearVelocityMmPerSecond,
                options.Double("pitch-linear", 0), options.Double("pitch-quadratic", 0), options.Double("pitch-cubic", 0)),
            "dvd" => new(CalibrationDiscKind.Dvd, options.Double("r0"), options.Double("r1"), options.Long("sectors"),
                DvdStreamingOptions.StandardChannelBitLengthNm,
                options.Double("pitch-linear", 0), options.Double("pitch-quadratic", 0), options.Double("pitch-cubic", 0)),
            "bd" => BluRayCalibrationParameters(options),
            _ => throw new ArgumentException($"Unknown disc family '{family}'."),
        };
        ValidateOutput(parameters);
        CalibrationArtwork artwork = StageArtwork(options.Optional("stage"), parameters);
        CalibrationTarget target = CalibrationTarget.Create(parameters, artwork: artwork);
        // The same starting search the Windows page gives each stage's new target.
        CalibrationFitOptions fitOptions = artwork == CalibrationArtwork.WavyBoundary
            ? new(RadiusRangeMm: .01, AutoRange: false)
            : new();
        CalibrationSession session = new(target, [], fitOptions, options.Bool("cd-interleave", true));
        string sessionPath = Path.GetFullPath(options.Require("session"));
        CalibrationSessionJson.Save(sessionPath, session);
        return Describe(session, sessionPath);
    }

    private static CalibrationParameters BluRayCalibrationParameters(Options options)
    {
        BluRayDiscParameters disc = BluRayDisc(options, "r0", "r1", "pitch");
        return new(CalibrationDiscKind.BluRay, disc.InnerRadiusMm, disc.OuterRadiusMm, disc.TotalSectors,
            BluRayDiscParameters.ChannelBitLengthNm,
            disc.PitchLinear, disc.PitchQuadratic, disc.PitchCubic,
            BluRayInvertMapping: options.Bool("invert"),
            DrawingStartSector: 0,
            DrawingEndSectorExclusive: disc.TotalSectors);
    }

    private static void ValidateOutput(CalibrationParameters p)
    {
        p.Validate();
        switch (p.Kind)
        {
            case CalibrationDiscKind.BluRay:
                BluRayParameters(p);
                break;
            case CalibrationDiscKind.Dvd:
                new DvdStreamingOptions(checked((uint)p.Sectors), p.InnerRadiusMm, p.OuterRadiusMm, p.LinearDensity, 0,
                    PitchLinear: p.PitchLinear, PitchQuadratic: p.PitchQuadratic, PitchCubic: p.PitchCubic,
                    UsableSectors: p.UsableSectors is { } usable ? checked((uint)usable) : null).Validate();
                break;
            default:
                new CdDiscParameters(p.InnerRadiusMm, p.OuterRadiusMm, p.Sectors, p.LinearDensity,
                    PitchLinear: p.PitchLinear, PitchQuadratic: p.PitchQuadratic, PitchCubic: p.PitchCubic,
                    UsableSectors: p.UsableSectors).Validate();
                break;
        }
    }

    private static BluRayDiscParameters BluRayParameters(CalibrationParameters p)
    {
        BluRayDiscParameters disc = new(checked((uint)p.Sectors), 1, p.InnerRadiusMm, p.OuterRadiusMm,
            PitchLinear: p.PitchLinear, PitchQuadratic: p.PitchQuadratic, PitchCubic: p.PitchCubic,
            UsableSectors: p.UsableSectors is { } usable ? checked((uint)usable) : null);
        disc.Validate();
        return disc;
    }

    /// <summary>The DVD recipe frozen in the target, including Windows' usable-sector and read
    /// compatibility settings, exactly as the Windows calibration page passes it.</summary>
    private static DvdStreamingOptions DvdOptions(CalibrationTarget target)
    {
        CalibrationParameters p = target.Parameters;
        return new(checked((uint)p.Sectors), p.InnerRadiusMm, p.OuterRadiusMm, p.LinearDensity, 0,
            PitchLinear: p.PitchLinear, PitchQuadratic: p.PitchQuadratic, PitchCubic: p.PitchCubic,
            ReadCompatibility: p.DvdReadCompatibility,
            UsableSectors: p.UsableSectors is { } usable ? checked((uint)usable) : null,
            ReadCompatibilityMode: target.EffectiveDvdReadCompatibilityMode);
    }

    private static object CalibrationInfo(Options options)
    {
        string path = Path.GetFullPath(options.Require("session"));
        CalibrationSession session = CalibrationSessionJson.Load(path);
        ValidateOutput(session.Target.Parameters);
        return Describe(session, path);
    }

    private static object Describe(CalibrationSession session, string path)
    {
        CalibrationTarget target = session.Target;
        CalibrationParameters p = target.Parameters;
        return new
        {
            sessionPath = path,
            id = target.Id,
            schemaVersion = target.SchemaVersion,
            artwork = target.Artwork.ToString(),
            stage = StageOf(session),
            hasBoundaryPattern = target.HasBoundaryPattern,
            hasWideBands = target.HasWideAddressBands,
            hasAngleSweep = target.HasAngleSweep,
            bandEdges = BandEdges(target),
            parameters = p,
            canvasOuterRadiusMm = Math.Max(CalibrationReferencePattern.CanvasRadiusMm, p.OuterRadiusMm),
            cdInterleave = session.CdInterleave,
            fitOptions = session.FitOptions,
            photo = session.Photo,
        };
    }

    /// <summary>Stores the Mac app's photo, boundary and measurements in the session. The
    /// session's Validate decides whether it is acceptable, as it does on Windows.</summary>
    private static object CalibrationSave(Options options)
    {
        string path = Path.GetFullPath(options.Require("session"));
        CalibrationSession session = CalibrationSessionJson.Load(path);
        SaveRequest request = JsonSerializer.Deserialize<SaveRequest>(File.ReadAllText(options.Require("request")), Json)
            ?? throw new ArgumentException("The save request is empty.");
        CalibrationPhotoSession? photo = KeepWindowsMeasurements(session, request.Photo);
        CalibrationSession updated = session with
        {
            Photo = photo,
            // Windows restores a confirmed fit as already approved, so it may only outlive a save
            // that changed nothing it was confirmed against.
            ConfirmedFit = SamePhoto(session.Photo, photo) ? session.ConfirmedFit : null,
            FitOptions = FitOptions(session, request.RadiusRangeMm, request.AutoRange, request.FitDvdPitch),
        };
        string destination = options.Optional("output") is { } output ? Path.GetFullPath(output) : path;
        CalibrationSessionJson.Save(destination, updated);
        return new { sessionPath = destination };
    }

    /// <summary>Boundary-stage targets keep the shape they were generated with and search a
    /// fixed box, so neither a pitch fit nor a wider search applies to them.</summary>
    private static CalibrationFitOptions FitOptions(CalibrationSession session, double range, bool auto, bool fitPitch)
    {
        CalibrationTarget target = session.Target;
        return (session.FitOptions ?? new()) with
        {
            SearchCenter = session.FitOptions?.SearchCenter ?? target.Parameters,
            RadiusRangeMm = range,
            FitDvdPitch = fitPitch && !target.HasSingleRadialLine && !target.HasBoundaryPattern,
            AdaptiveRobustScale = true,
            AutoRange = !target.HasBoundaryPattern && auto,
        };
    }

    /// <summary>Renders the target as it should look on the disc, or on a disc with the given
    /// --actual-* geometry. With --encoding, it writes what Export gives on Windows instead.</summary>
    private static object CalibrationRender(Options options, CancellationToken token)
    {
        CalibrationSession session = CalibrationSessionJson.Load(options.Require("session"));
        CalibrationTarget target = session.Target;
        string output = Path.GetFullPath(options.Require("output"));
        ParallelOptions parallel = new() { CancellationToken = token };
        double defaultCanvas = Math.Max(CalibrationReferencePattern.CanvasRadiusMm, target.Parameters.OuterRadiusMm);
        if (options.Bool("encoding"))
        {
            int encodingSize = WriteEncodingImage(target, output, defaultCanvas, parallel);
            // Windows always leaves the record beside an exported pattern.
            CalibrationSessionJson.Save(Path.ChangeExtension(output, ".calibration.json"), session);
            return new { output, size = encodingSize };
        }

        int size = options.Int("size");
        double canvasRadius = options.Double("canvas", defaultCanvas);
        CalibrationParameters? actual = options.Optional("actual-r0") is null ? null : target.Parameters with
        {
            InnerRadiusMm = options.Double("actual-r0"),
            OuterRadiusMm = options.Double("actual-r1"),
            PitchLinear = options.Double("actual-pitch-linear", target.Parameters.PitchLinear),
            PitchQuadratic = options.Double("actual-pitch-quadratic", target.Parameters.PitchQuadratic),
            PitchCubic = options.Double("actual-pitch-cubic", target.Parameters.PitchCubic),
        };
        RasterCodec.SavePng(output, size, size, RenderTarget(target, canvasRadius, size, actual,
            options.Double("rotation", 0) * Math.PI / 180, parallel), grayscale: true);
        return new { output, size };
    }

    private static byte[] RenderTarget(CalibrationTarget target, double canvasRadius, int size,
        CalibrationParameters? actual, double rotation, ParallelOptions parallel)
    {
        Func<CalibrationPoint, CalibrationPoint?>? inverse = actual is null ? null : target.CreateInverseMapping(actual, rotation);
        CalibrationParameters bounds = actual ?? target.Parameters;
        double inner = bounds.InnerRadiusMm, outer = bounds.OuterRadiusMm;
        byte[] pixels = new byte[checked(size * size)];
        double step = 2 * canvasRadius / size;
        Parallel.For(0, size, parallel, y =>
        {
            double ym = (y + 0.5) * step - canvasRadius;
            for (int x = 0; x < size; x++)
            {
                double xm = (x + 0.5) * step - canvasRadius;
                double r2 = xm * xm + ym * ym;
                byte value = 255;
                if (r2 >= inner * inner - 1e-10 && r2 <= outer * outer + 1e-10)
                {
                    if (inverse is null) value = BinaryGrayscale.Quantize(target.Sample(xm, ym));
                    else if (inverse(new(xm, ym)) is { } source) value = BinaryGrayscale.Quantize(target.Sample(source.X, source.Y));
                }
                pixels[y * size + x] = value;
            }
        });
        return pixels;
    }

    /// <summary>Matches the Windows export. Band targets are addressed by sector rather than
    /// drawn, so they export as a preview. Other targets keep their burned representation.</summary>
    private static int WriteEncodingImage(CalibrationTarget target, string output, double canvas, ParallelOptions parallel)
    {
        if (target.HasClockRuler)
            throw new InvalidOperationException("时钟尺预览是示意图。请从标定页生成 CD 音轨或直接刻录。");
        if (target.HasWideAddressBands)
        {
            int previewSize = target.HasAngleSweep ? HighResolutionTargetSize : CalibrationReferencePattern.PixelSize;
            RasterCodec.SavePng(output, previewSize, previewSize, RenderTarget(target, canvas, previewSize, null, 0, parallel), grayscale: true);
            return previewSize;
        }
        int size = target.SchemaVersion >= 14 ? HighResolutionTargetSize : CalibrationReferencePattern.PixelSize;
        bool originalPng = target.SchemaVersion == 6;
        byte[] pixels = originalPng ? CalibrationReferencePattern.ReadGrayPixels() : new byte[checked(size * size)];
        CalibrationParameters parameters = target.Parameters;
        double centre = parameters.Kind == CalibrationDiscKind.Cd ? size / 2.0 : (size - 1) / 2.0;
        double scale = parameters.OuterRadiusMm / (parameters.Kind == CalibrationDiscKind.Dvd ? (size - 1) / 2.0 : size / 2.0);
        double inner2 = target.DrawingInnerRadiusMm * target.DrawingInnerRadiusMm;
        double outer2 = target.DrawingOuterRadiusMm * target.DrawingOuterRadiusMm;
        Parallel.For(0, size, parallel, y =>
        {
            double ym = (y - centre) * scale;
            for (int x = 0; x < size; x++)
            {
                double xm = (x - centre) * scale;
                double r2 = xm * xm + ym * ym;
                if (!originalPng) pixels[y * size + x] = target.Sample(xm, ym);
                else if (r2 < inner2 - 1e-10 || r2 > outer2 + 1e-10) pixels[y * size + x] = 255;
            }
        });
        RasterCodec.SavePng(output, size, size, pixels, grayscale: true);
        return size;
    }

    private static object CalibrationGenerate(Options options, CancellationToken token)
    {
        CalibrationSession session = CalibrationSessionJson.Load(options.Require("session"));
        CalibrationTarget target = session.Target;
        CalibrationParameters p = target.Parameters;
        ValidateOutput(p);
        string path = Path.GetFullPath(options.Require("output"));
        string extension = Path.GetExtension(path).ToLowerInvariant();
        bool discImage = p.Kind is CalibrationDiscKind.Dvd or CalibrationDiscKind.BluRay;
        if (discImage ? extension != ".iso" : extension is not (".wav" or ".raw"))
            throw new ArgumentException("Choose an .iso output for DVD or BD, or a .wav or .raw output for CD.");

        string directory = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(directory);
        // Generated in a sibling folder so a cancelled or failed job can't damage an earlier
        // output, and the disc image and its calibration record appear together.
        string staging = Path.Combine(directory, $".calibration-{Guid.NewGuid():N}");
        Directory.CreateDirectory(staging);
        try
        {
            string staged = Path.Combine(staging, Path.GetFileName(path));
            switch (p.Kind)
            {
                case CalibrationDiscKind.Cd:
                    CdTrackGenerator.GeneratePattern(target, staged, session.CdInterleave, cancellationToken: token);
                    break;
                case CalibrationDiscKind.BluRay:
                {
                    BluRayDiscParameters disc = BluRayParameters(p);
                    using FileStream output = new(staged, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                    BluRayStreamingGenerator.GenerateToStream(output, new BluRayStreamingOptions(disc, 0, disc.OutputSectors),
                        BluRayPatternMapping(target, disc), progress: null, cancellationToken: token);
                    break;
                }
                default:
                    DvdImageGenerator.GenerateCalibration(target, staged, DvdOptions(target), token);
                    break;
            }
            token.ThrowIfCancellationRequested();
            string sessionFile = Path.ChangeExtension(staged, ".calibration.json");
            CalibrationSessionJson.Save(sessionFile, session);
            foreach (string file in Directory.GetFiles(staging))
                File.Move(file, Path.Combine(directory, Path.GetFileName(file)), overwrite: true);
            return new { output = path, sessionPath = Path.ChangeExtension(path, ".calibration.json") };
        }
        finally
        {
            Directory.Delete(staging, recursive: true);
        }
    }

    /// <summary>Same as Windows' mapping: the pattern inside the saved drawing range, zeros
    /// outside, so the burn stream still covers every address.</summary>
    private static BluRayPatternRangeMapping BluRayPatternMapping(CalibrationTarget target, BluRayDiscParameters disc)
    {
        uint start = checked((uint)target.Parameters.DrawingStartSector);
        uint end = target.Parameters.DrawingEndSectorExclusive == 0
            ? disc.OutputSectors
            : checked((uint)target.Parameters.DrawingEndSectorExclusive);
        if (target.HasWideAddressBands)
            return new BluRayPatternRangeMapping(disc, start, end, target.WideBandSectorRanges, target.Parameters.BluRayInvertMapping,
                target.HasAngleSweep ? new CalibrationAngleSweepSampler(target).Switches : null);
        // Version 14 uses the original PNG orientation (image Y down, track Y up).
        // Older targets and analytic artwork stay on their saved sampler contract.
        if (target.SchemaVersion == 14 && target.Artwork == CalibrationArtwork.ReferenceCross)
            return new BluRayPatternRangeMapping(disc, BluRayReferenceRaster.Value, start, end, target.Parameters.BluRayInvertMapping,
                Math.Max(0, target.DrawingInnerRadiusMm * target.DrawingInnerRadiusMm - 1e-10),
                target.DrawingOuterRadiusMm * target.DrawingOuterRadiusMm + 1e-10);
        return new BluRayPatternRangeMapping(disc,
            // BD track coordinates use Y up; the calibration canvas and original PNG use Y down.
            target.SchemaVersion >= 14 ? (x, y) => target.Sample(x, -y) : target.Sample,
            start, end, target.Parameters.BluRayInvertMapping, allowParallelSampling: true);
    }

    /// <summary>Fits the points saved in the session: separate segments for a boundary target,
    /// and one curve otherwise. Auto mode widens the radius box a step at a time until the optimum
    /// is interior, because a boundary-clamped answer is not a measurement. Mirrors the Windows
    /// calibration page's search.</summary>
    private static object CalibrationFit(Options options, CancellationToken token)
    {
        CalibrationSession session = CalibrationSessionJson.Load(options.Require("session"));
        CalibrationTarget target = session.Target;
        CalibrationPhotoSession? photo = session.Photo;
        IReadOnlyList<CalibrationCrossTrace> traces = target.HasBoundaryPattern ? [] : photo?.Traces ?? [];
        IReadOnlyList<CalibrationBoundarySegment> segments = target.HasBoundaryPattern ? photo?.BoundarySegments ?? [] : [];
        bool auto = options.Bool("auto", session.FitOptions?.AutoRange ?? true);
        CalibrationFitOptions fitOptions = FitOptions(session,
            options.Double("range", session.FitOptions?.RadiusRangeMm ?? 0.02), auto,
            options.Bool("fit-dvd-pitch", session.FitOptions?.FitDvdPitch ?? true));

        // A record that Windows marked as starting from its accepted ring estimate keeps doing so.
        if (photo is { UseRingSeed: true, RingObservations: { } rings }
            && RingEstimateAccepted(CalibrationRingFitter.Fit(target, rings, token), photo.PhysicalOuterRadiusMm) is { } seed)
            fitOptions = fitOptions with { SearchCenter = seed };

        (CalibrationFitResult result, double rangeMm) = target.HasBoundaryPattern
            ? (CalibrationBoundaryFitter.Fit(target, segments, fitOptions, token), fitOptions.RadiusRangeMm)
            : fitOptions.AutoRange == true
                ? FitWithAutoRange(target, traces, fitOptions, token)
                : (CalibrationCrossFitter.Fit(target, traces, fitOptions, token), fitOptions.RadiusRangeMm);

        CalibrationPoint[] points = target.HasBoundaryPattern
            ? segments.SelectMany(s => s.Points).ToArray()
            : traces.SelectMany(t => t.Points).ToArray();
        double[] radii = points.Select(p => Math.Sqrt(p.X * p.X + p.Y * p.Y)).ToArray();
        bool canOutline = radii.Length >= 2 && radii.Max() > radii.Min();
        int predictedArms = target.HasBoundaryPattern ? 2 : 1;
        var candidates = result.Candidates.Select(c =>
        {
            // A poor candidate can wind too tightly to trace. That rules out this candidate,
            // and the others are still worth showing.
            IReadOnlyList<CalibrationPoint>[] outlines = [];
            string? outlineError = null;
            if (canOutline)
            {
                try
                {
                    outlines = Enumerable.Range(0, predictedArms).Select(arm => CalibrationCrossPrediction.GetOutline(target,
                        c.Parameters, radii.Min(), radii.Max(), c.RotationRadians, armIndex: arm, cancellationToken: token)).ToArray();
                }
                catch (Exception error) when (error is InvalidOperationException or ArgumentException)
                {
                    outlineError = error.Message;
                }
            }
            // A point beyond a small multiple of the mean residual is visibly off the curve.
            double threshold = Math.Max(0.2, c.RmsErrorMm * 2.5);
            return new
            {
                parameters = c.Parameters,
                rotationRadians = c.RotationRadians,
                rmsErrorMm = c.RmsErrorMm,
                maxErrorMm = c.MaxErrorMm,
                outlierCount = c.OutlierCount,
                accepted = outlineError is null && ResidualAccepted(c.RmsErrorMm, c.MaxErrorMm),
                // Only the fitter's own answer is a result. Other boundary candidates are for comparison.
                recommended = !target.HasBoundaryPattern
                    || (result.Succeeded && c.Parameters == result.BestParameters && c.RotationRadians == result.RotationRadians),
                outlines,
                outlineError,
                outlierPointIndices = outlines.Length == 0 ? [] : Enumerable.Range(0, points.Length)
                    .Where(i => outlines.Min(outline => DistanceToPolyline(points[i], outline)) > threshold).ToArray(),
            };
        }).ToArray();
        return new
        {
            succeeded = result.Succeeded,
            boundaryLimited = result.BoundaryLimited,
            rangeMm,
            rangeExpanded = rangeMm > fitOptions.RadiusRangeMm,
            warnings = result.Warnings,
            candidates,
        };
    }

    private static (CalibrationFitResult, double) FitWithAutoRange(CalibrationTarget target,
        IReadOnlyList<CalibrationCrossTrace> traces, CalibrationFitOptions options, CancellationToken token)
    {
        CalibrationFitResult? best = null, last = null;
        double bestRange = options.RadiusRangeMm;
        double[] ranges = [options.RadiusRangeMm, 0.1, 0.5, 2, 5];
        foreach (double range in ranges.Where(r => r >= options.RadiusRangeMm).Distinct().OrderBy(r => r))
        {
            token.ThrowIfCancellationRequested();
            CalibrationFitResult result = CalibrationCrossFitter.Fit(target, traces, options with { RadiusRangeMm = range }, token);
            last = result;
            // BD's observed curve continues beyond the drawing band, so a narrow box can return
            // an interior solution with a visibly unusable residual. Keep widening past it.
            bool unusableBluRay = target.Parameters.Kind == CalibrationDiscKind.BluRay && result.RmsErrorMm > 0.8;
            if (result.Succeeded && !result.BoundaryLimited && !unusableBluRay) return (result, range);
            if (result.Succeeded && (best is null || result.RmsErrorMm < best.RmsErrorMm))
            {
                best = result;
                bestRange = range;
            }
            if (!result.Succeeded && IsInputFailure(result)) break;
        }
        return (best ?? last ?? CalibrationCrossFitter.Fit(target, traces, options, token), bestRange);
    }

    // These match the fitter's messages: bad input, which no wider search can rescue.
    private static bool IsInputFailure(CalibrationFitResult result) => result.Warnings.Any(w =>
        w.Contains("至少标出", StringComparison.Ordinal)
        || w.Contains("覆盖范围太窄", StringComparison.Ordinal)
        || w.Contains("向内回退", StringComparison.Ordinal)
        || w.Contains("接近半圈", StringComparison.Ordinal)
        || w.Contains("转角过大", StringComparison.Ordinal));

    private static double DistanceToPolyline(CalibrationPoint point, IReadOnlyList<CalibrationPoint> line)
    {
        double best = double.PositiveInfinity;
        for (int i = 1; i < line.Count; i++)
        {
            double ax = line[i - 1].X, ay = line[i - 1].Y;
            double dx = line[i].X - ax, dy = line[i].Y - ay;
            double t = Math.Clamp(((point.X - ax) * dx + (point.Y - ay) * dy) / Math.Max(1e-30, dx * dx + dy * dy), 0, 1);
            double ex = point.X - ax - t * dx, ey = point.Y - ay - t * dy;
            best = Math.Min(best, ex * ex + ey * ey);
        }
        return Math.Sqrt(best);
    }

    /// <summary>Fits the disc outline in a photo and writes the perspective-corrected image.
    /// The caller has already bounded the photo's size.</summary>
    private static object PhotoRectify(Options options, CancellationToken token)
    {
        PhotoRequest request = JsonSerializer.Deserialize<PhotoRequest>(File.ReadAllText(options.Require("request")), Json)
            ?? throw new ArgumentException("The photo request is empty.");
        CalibrationPhotoFitResult fit = CalibrationPhotoRectifier.Fit(request.Outer, request.Hole,
            request.PhysicalOuterRadiusMm, PhysicalHoleRadiusMm, token);
        if (!fit.Succeeded || fit.Transform is null)
            return new { succeeded = false, message = fit.Message, outerRmsPixels = fit.OuterRmsPixels, holeRmsPixels = fit.HoleRmsPixels };

        double canvasRadius = request.PhysicalOuterRadiusMm + 3;
        if (!fit.Transform.IsValidForDisc(canvasRadius))
            throw new ArgumentException("The photo transform degenerates inside the canvas. Adjust the outline points.");
        BgraRaster source = RasterCodec.LoadBgra32(options.Require("input"));
        int pixelSize = options.Int("size", RectifiedPixelSize(fit.Transform, canvasRadius));
        byte[] pixels = Rectify(source, fit.Transform.DiscToSourceMatrix9, canvasRadius, pixelSize, token);
        string output = Path.GetFullPath(options.Require("output"));
        RasterCodec.SavePng(output, pixelSize, pixelSize, pixels, grayscale: false);
        return new
        {
            succeeded = true,
            message = fit.Message,
            outerRmsPixels = fit.OuterRmsPixels,
            holeRmsPixels = fit.HoleRmsPixels,
            output,
            canvasRadiusMm = canvasRadius,
            pixelSize,
        };
    }

    /// <summary>Keeps source detail at the most magnified part of the projected disc, up to the
    /// shared limit, without tying resolution to photo background or rotation. Same as Windows.</summary>
    private static int RectifiedPixelSize(CalibrationPhotoTransform transform, double canvasRadius)
    {
        double[] m = transform.DiscToSourceMatrix9;
        double ScaleAt(double x, double y)
        {
            double w = m[6] * x + m[7] * y + m[8];
            double u = (m[0] * x + m[1] * y + m[2]) / w;
            double v = (m[3] * x + m[4] * y + m[5]) / w;
            double ux = (m[0] - m[6] * u) / w, uy = (m[1] - m[7] * u) / w;
            double vx = (m[3] - m[6] * v) / w, vy = (m[4] - m[7] * v) / w;
            // Largest singular value of the local source-pixels / disc-mm Jacobian.
            double a = ux * ux + vx * vx, b = ux * uy + vx * vy, c = uy * uy + vy * vy;
            return Math.Sqrt((a + c + Math.Sqrt((a - c) * (a - c) + 4 * b * b)) / 2);
        }
        double maxScale = ScaleAt(0, 0);
        for (int ring = 1; ring <= 2; ring++)
            for (int i = 0; i < 64; i++)
            {
                double angle = i * Math.Tau / 64, radius = canvasRadius * ring / 2;
                maxScale = Math.Max(maxScale, ScaleAt(radius * Math.Cos(angle), radius * Math.Sin(angle)));
            }
        double size = Math.Ceiling(2 * canvasRadius * maxScale - 1e-9);
        return (int)Math.Clamp(size, 32, CalibrationPhotoLimits.MaxRectifiedDimension);
    }

    private static byte[] Rectify(BgraRaster image, double[] matrix, double canvasRadius, int pixelSize, CancellationToken token)
    {
        int width = image.Width, height = image.Height;
        int sourceStride = width * 4, stride = checked(pixelSize * 4);
        byte[] source = image.Pixels;
        byte[] pixels = new byte[checked(stride * pixelSize)];
        double step = 2 * canvasRadius / pixelSize;
        Parallel.For(0, pixelSize, new ParallelOptions { CancellationToken = token }, y =>
        {
            double ym = (y + 0.5) * step - canvasRadius;
            for (int x = 0; x < pixelSize; x++)
            {
                double xm = (x + 0.5) * step - canvasRadius;
                double divisor = matrix[6] * xm + matrix[7] * ym + matrix[8];
                int destination = y * stride + x * 4;
                double sx = (matrix[0] * xm + matrix[1] * ym + matrix[2]) / divisor;
                double sy = (matrix[3] * xm + matrix[4] * ym + matrix[5]) / divisor;
                if (xm * xm + ym * ym > canvasRadius * canvasRadius
                    || !double.IsFinite(sx) || !double.IsFinite(sy) || sx < 0 || sy < 0 || sx > width - 1 || sy > height - 1)
                {
                    pixels[destination] = pixels[destination + 1] = pixels[destination + 2] = pixels[destination + 3] = 255;
                    continue;
                }
                int x0 = (int)Math.Floor(sx), y0 = (int)Math.Floor(sy);
                int x1 = Math.Min(x0 + 1, width - 1), y1 = Math.Min(y0 + 1, height - 1);
                double fx = sx - x0, fy = sy - y0;
                for (int channel = 0; channel < 4; channel++)
                {
                    double value = source[y0 * sourceStride + x0 * 4 + channel] * (1 - fx) * (1 - fy)
                        + source[y0 * sourceStride + x1 * 4 + channel] * fx * (1 - fy)
                        + source[y1 * sourceStride + x0 * 4 + channel] * (1 - fx) * fy
                        + source[y1 * sourceStride + x1 * 4 + channel] * fx * fy;
                    pixels[destination + channel] = (byte)Math.Clamp((int)Math.Round(value), 0, 255);
                }
            }
        });
        token.ThrowIfCancellationRequested();
        return pixels;
    }

    // ---- Option helpers ----

    private static BluRayDiscParameters BluRayDisc(Options options, string innerKey, string outerKey, string pitchKey)
    {
        long sectors = options.Long("total-sectors");
        if (sectors > uint.MaxValue) throw new ArgumentOutOfRangeException(nameof(sectors), "Too many sectors for the BD engine.");
        BluRayDiscParameters disc = new((uint)sectors, 1, options.Double(innerKey), options.Double(outerKey),
            PitchLinear: options.Double($"{pitchKey}-linear", 0),
            PitchQuadratic: options.Double($"{pitchKey}-quadratic", 0),
            PitchCubic: options.Double($"{pitchKey}-cubic", 0));
        disc.Validate();
        return disc;
    }

    private static CdDiscParameters CdDisc(Options options, string innerKey, string outerKey, string pitchKey)
    {
        CdDiscParameters disc = new(options.Double(innerKey), options.Double(outerKey), options.Long("sectors"),
            PitchLinear: options.Double($"{pitchKey}-linear", 0),
            PitchQuadratic: options.Double($"{pitchKey}-quadratic", 0),
            PitchCubic: options.Double($"{pitchKey}-cubic", 0));
        disc.Validate();
        return disc;
    }

    private static DvdStreamingOptions DvdOptions(Options options, string innerKey = "r0", string outerKey = "r1", string pitchKey = "pitch")
    {
        long sectors = options.Long("total-sectors");
        if (sectors > uint.MaxValue) throw new ArgumentOutOfRangeException(nameof(sectors), "Too many sectors for the DVD engine.");
        DvdStreamingOptions disc = new((uint)sectors, options.Double(innerKey), options.Double(outerKey),
            PitchLinear: options.Double($"{pitchKey}-linear", 0),
            PitchQuadratic: options.Double($"{pitchKey}-quadratic", 0),
            PitchCubic: options.Double($"{pitchKey}-cubic", 0));
        disc.Validate();
        return disc;
    }

    private static ToneProfile Tone(Options options) => new(
        options.Double("tone-dither", 0),
        options.Int("tone-levels", ToneProfile.TwoLevels),
        options.Double("tone-brightness", 0),
        options.Bool("tone-gamma"));

    private sealed record SaveRequest(CalibrationPhotoSession? Photo, double RadiusRangeMm, bool AutoRange, bool FitDvdPitch);

    private sealed record PhotoRequest(IReadOnlyList<CalibrationPoint> Outer, IReadOnlyList<CalibrationPoint> Hole, double PhysicalOuterRadiusMm);

    private sealed class Options
    {
        private readonly Dictionary<string, string> _values = new(StringComparer.Ordinal);

        internal Options(IEnumerable<string> arguments)
        {
            string? key = null;
            foreach (string argument in arguments)
            {
                if (key is not null)
                {
                    _values[key] = argument;
                    key = null;
                }
                else if (argument.StartsWith("--", StringComparison.Ordinal))
                {
                    key = argument[2..];
                }
                else
                {
                    throw new ArgumentException($"Unexpected argument '{argument}'.");
                }
            }
            if (key is not null) throw new ArgumentException($"Option --{key} needs a value.");
        }

        internal string? Optional(string key)
            => _values.TryGetValue(key, out string? value) && !string.IsNullOrWhiteSpace(value) ? value : null;

        internal string Require(string key) => Optional(key) ?? throw new ArgumentException($"Missing option --{key}.");

        internal double Double(string key, double? fallback = null)
            => Optional(key) is { } value
                ? double.Parse(value, NumberStyles.Float, CultureInfo.InvariantCulture)
                : fallback ?? throw new ArgumentException($"Missing option --{key}.");

        internal long Long(string key, long? fallback = null)
            => Optional(key) is { } value
                ? long.Parse(value, NumberStyles.Integer, CultureInfo.InvariantCulture)
                : fallback ?? throw new ArgumentException($"Missing option --{key}.");

        internal int Int(string key, int? fallback = null)
            => Optional(key) is { } value
                ? int.Parse(value, NumberStyles.Integer, CultureInfo.InvariantCulture)
                : fallback ?? throw new ArgumentException($"Missing option --{key}.");

        internal bool Bool(string key, bool fallback = false)
            => Optional(key) is { } value ? bool.Parse(value) : fallback;

        internal long Long(string key) => Long(key, null);
    }
}
