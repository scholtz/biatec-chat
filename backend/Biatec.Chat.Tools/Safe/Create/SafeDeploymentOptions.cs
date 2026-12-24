namespace Biatec.Chat.Tools.Safe.Create;

/// <summary>
/// The algo-safe release a deployment must carry unless the operator pins another one (BCHAT-010): the programs of the algo-safe package version
/// the builder sidecar uses (builders/sidecar/package.json). A sidecar test compares the call it builds with these values, so a package update
/// that changes the contract fails until the new release is reviewed and its hashes are written here.
/// </summary>
public static class AlgoSafeRelease
{
    /// <summary>SHA-256 of the compiled approval program. It holds the hash of the validator's code: creating a safe with other validator code fails on chain.</summary>
    public const string ApprovalSha256 = "3f8d0cb07960bf2c8af42fb41b7d7fc2673dd831d987e80ee0e0c43fcefaa0ec";

    /// <summary>SHA-256 of the compiled clear-state program.</summary>
    public const string ClearSha256 = "ed90f0d2da1f1d1abd773c45230651a292a90edbc12a7bf859a493a12a640ce7";
}

/// <summary>
/// What the backend accepts for a deployment on one network (BCHAT-010): the sidecar's deploy call must carry exactly these programs and name this
/// validator. A program hash that is not set means <see cref="AlgoSafeRelease"/>; a validator that is not set is not checked here.
/// The hashes are SHA-256 of the compiled approval and clear-state program bytes, in hex.
/// </summary>
public sealed class SafeDeploymentPin
{
    public string? ApprovalSha256 { get; set; }

    public string? ClearSha256 { get; set; }

    public ulong? ValidatorAppId { get; set; }
}

public sealed class SafeDeploymentOptions
{
    public const string Section = "Safe:Deployment";

    /// <summary>The operator's pins by network name ("mainnet", "testnet").</summary>
    public Dictionary<string, SafeDeploymentPin> Pins { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>The pin in force for a network. Both program hashes are always set: configuration can replace them, not switch them off.</summary>
    public SafeDeploymentPin For(string network)
    {
        var pin = Pins.GetValueOrDefault(network);
        return new SafeDeploymentPin
        {
            ApprovalSha256 = string.IsNullOrWhiteSpace(pin?.ApprovalSha256) ? AlgoSafeRelease.ApprovalSha256 : pin.ApprovalSha256,
            ClearSha256 = string.IsNullOrWhiteSpace(pin?.ClearSha256) ? AlgoSafeRelease.ClearSha256 : pin.ClearSha256,
            ValidatorAppId = pin?.ValidatorAppId,
        };
    }

    /// <summary>A pin that exists but sets nothing (every field empty) is a mistake in the configuration.</summary>
    public static bool Valid(SafeDeploymentOptions o) => o.Pins.Values.All(p => !string.IsNullOrWhiteSpace(p.ApprovalSha256) || !string.IsNullOrWhiteSpace(p.ClearSha256) || p.ValidatorAppId is not null);
}
