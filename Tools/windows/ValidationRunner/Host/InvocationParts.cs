using System.IO;

namespace GraphCode.Validation.Host;

/// <summary>
/// Splits one full invocation over several machines. Contracts is every suite that no
/// other part claims, so a new suite always lands in exactly one part.
/// Test-ValidationRunnerParts.ps1 then proves the reports cover every required unit.
/// </summary>
public static class InvocationParts
{
    public const string Capture = "capture";
    public const string CaptureScenes = "capture-scenes";
    public const string CaptureQuickChat = "capture-quick-chat";
    public const string Scenarios = "scenarios";
    public const string Contracts = "contracts";

    public static readonly IReadOnlyList<string> All = [Capture, CaptureScenes, CaptureQuickChat, Scenarios, Contracts];

    // Chosen only to balance the parts. None of these needs the Swift toolchain, which
    // CI installs for the contracts part alone.
    private static readonly string[] ScenarioSuites =
        ["ps.ui-scenario", "ps.action-worker", "host.legacy-ownership.shell-scope"];

    // Run beside the capture scenes, which leave that machine room for them. The
    // ownership.mixed-* suites cannot move: contracts proves a composite unit from them.
    internal static readonly string[] BesideScenesSuites =
        ["ownership.controlled-capture", "ownership.retention", "ownership.startup", "ownership.shell-scope-native",
         "ps.pester-version", "ps.isolated-process-environment", "ps.action-identity"];

    private static string PartOf(string suite) =>
        suite == "ps.ui-capture" ? Capture :
        suite == "ps.ui-capture-scenes" || BesideScenesSuites.Contains(suite, StringComparer.Ordinal) ? CaptureScenes :
        suite is "ps.ui-capture-quick-chat" or "host.missing-providers" ? CaptureQuickChat :
        ScenarioSuites.Contains(suite, StringComparer.Ordinal) ||
            suite.StartsWith("ui.", StringComparison.Ordinal) ? Scenarios : Contracts;

    public static IReadOnlyList<IValidationSuite> Suites(string part, IReadOnlyList<IValidationSuite> suites)
    {
        if (!All.Contains(part, StringComparer.Ordinal)) throw new ArgumentException($"Unknown invocation part: {part}");
        var missing = ScenarioSuites.Concat(BesideScenesSuites)
            .Concat(["ps.ui-capture", "ps.ui-capture-scenes", "ps.ui-capture-quick-chat", "host.missing-providers"])
            .Where(id => suites.All(suite => suite.Id != id)).ToArray();
        if (missing.Length != 0)
            throw new InvalidDataException("Invocation parts name unregistered suites: " + string.Join(", ", missing));
        return suites.Where(suite => PartOf(suite.Id) == part).ToArray();
    }

    /// <summary>
    /// The units this part must prove. Contracts keeps composites and anything without
    /// an executor, so an orphaned unit still fails instead of vanishing from every part.
    /// </summary>
    public static IReadOnlyList<RequiredUnit> Required(
        string part, IReadOnlyList<RequiredUnit> required, IReadOnlyList<IValidationSuite> suites)
    {
        var own = Suites(part, suites).SelectMany(suite => suite.UnitIds).ToHashSet(StringComparer.Ordinal);
        if (part != Contracts) return required.Where(unit => own.Contains(unit.Id)).ToArray();
        var claimed = All.Where(other => other != Contracts).SelectMany(other => Suites(other, suites))
            .SelectMany(suite => suite.UnitIds).ToHashSet(StringComparer.Ordinal);
        return required.Where(unit => !claimed.Contains(unit.Id)).ToArray();
    }
}
