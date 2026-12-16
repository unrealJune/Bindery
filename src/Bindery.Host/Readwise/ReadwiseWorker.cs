using Bindery.Host.Configuration;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Readwise;

/// <summary>Keeps connected Readwise accounts up to date. Nobody connected, nothing is sent.</summary>
public sealed class ReadwiseWorker(
    IServiceScopeFactory scopes,
    IOptions<BinderyOptions> options,
    ILogger<ReadwiseWorker> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var settings = options.Value.Readwise;

        if (!settings.Enabled || !settings.SyncEnabled)
        {
            return;
        }

        using var timer = new PeriodicTimer(settings.SweepInterval);

        while (await timer.WaitForNextTickAsync(stoppingToken))
        {
            try
            {
                using var scope = scopes.CreateScope();
                var readwise = scope.ServiceProvider.GetRequiredService<ReadwiseService>();

                foreach (var owner in await readwise.DueAsync(DateTimeOffset.UtcNow, stoppingToken))
                {
                    await readwise.SyncAsync(owner, stoppingToken);
                }
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "Readwise sweep failed");
            }
        }
    }
}
