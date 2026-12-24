using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace Biatec.Chat.Tools.Dex.Swap;

public static class SwapServiceCollectionExtensions
{
    /// <summary>
    /// Registers the <c>dex.swap</c> executor. Needs <c>AddBuildersClient</c>, the liquidity builder with its on-chain pool
    /// registry (<c>AddLiquidityBuilder</c> in the Api) and the Biatec MCP client to be registered.
    /// </summary>
    public static IServiceCollection AddSwapExecutor(this IServiceCollection services, IConfiguration configuration)
    {
        services.Configure<SwapOptions>(configuration.GetSection(SwapOptions.Section));
        services.TryAddScoped<ISwapPoolDirectory, SwapPoolDirectory>();
        services.TryAddSingleton(TimeProvider.System);
        services.AddScoped<SwapExecutor>();
        return services;
    }
}
