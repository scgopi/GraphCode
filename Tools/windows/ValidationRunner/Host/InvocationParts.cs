using System.IO;

namespace GraphCode.Validation.Host;

/// <summary>
/// Splits one full invocation over two machines. Capture is every suite named here;
/// contracts is everything else, so a new suite always lands in exactly one part.
/// Test-ValidationRunnerParts.ps1 then proves the two reports cover every required unit.
/// </summary>
public static class InvocationParts
{
    public const string Capture = "capture";
    public const string Contracts = "contracts";

    // The capture suite is over half of a full run. The other two only balance it,
    // and none of the three needs the Swift toolchain.
    private static readonly string[] CaptureSuites =
        ["ps.ui-capture", "ps.action-worker", "ui.cards-pilot-contracts"];

    public static IReadOnlyList<IValidationSuite> Suites(string part, IReadOnlyList<IValidationSuite> suites)
    {
        if (part is not (Capture or Contracts)) throw new ArgumentException($"Unknown invocation part: {part}");
        var missing = CaptureSuites.Where(id => suites.All(suite => suite.Id != id)).ToArray();
        if (missing.Length != 0)
            throw new InvalidDataException("Capture part names unregistered suites: " + string.Join(", ", missing));
        return suites.Where(suite => CaptureSuites.Contains(suite.Id, StringComparer.Ordinal) == (part == Capture)).ToArray();
    }

    /// <summary>
    /// The units this part must prove. Contracts keeps composites and anything without
    /// an executor, so an orphaned unit still fails instead of vanishing from both parts.
    /// </summary>
    public static IReadOnlyList<RequiredUnit> Required(
        string part, IReadOnlyList<RequiredUnit> required, IReadOnlyList<IValidationSuite> suites)
    {
        var captured = Suites(Capture, suites).SelectMany(suite => suite.UnitIds).ToHashSet(StringComparer.Ordinal);
        _ = Suites(part, suites);
        return required.Where(unit => captured.Contains(unit.Id) == (part == Capture)).ToArray();
    }
}
