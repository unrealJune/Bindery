using Bindery.Host.Configuration;
using Bindery.Host.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Circulation;

/// <summary>
/// Keeps every connected library account current, so a hold becoming ready is noticed
/// without anyone opening the page.
/// </summary>
/// <remarks>
/// Picking <em>which</em> accounts are due is all this does; the sync itself is
/// <see cref="CirculationService.SyncAsync(CirculationAccountEntity, CancellationToken)"/>,
/// the same path the "Sync now" button takes. Each account carries its own next-attempt time:
/// the regular interval after a success, a growing backoff after failures
/// (<c>Circulation.SyncHealth</c>). An account waiting for its owner — refused credentials,
/// confirmed — has none, and is skipped until the person acts: retrying a wrong PIN every
/// half hour is how a library card gets locked.
/// </remarks>
public sealed class CirculationSyncWorker(
    IServiceScopeFactory scopes,
    IOptions<BinderyOptions> options,
    ILogger<CirculationSyncWorker> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var settings = options.Value.Circulation;

        if (!settings.SyncEnabled)
        {
            logger.LogInformation("circulation sync disabled");
            return;
        }

        // Jitter, as the update scheduler does: a rollout must not log every card in at once.
        await Task.Delay(TimeSpan.FromSeconds(Random.Shared.Next(15, 60)), stoppingToken);

        using var timer = new PeriodicTimer(settings.SweepInterval);

        do
        {
            try
            {
                await SweepAsync(stoppingToken);
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
            {
                return;
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "circulation sweep failed");
            }
        }
        while (await timer.WaitForNextTickAsync(stoppingToken));
    }

    private async Task SweepAsync(CancellationToken cancellationToken)
    {
        using var scope = scopes.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<BinderyDbContext>();
        var service = scope.ServiceProvider.GetRequiredService<CirculationService>();

        foreach (var account in await DueAsync(db, options.Value.Circulation, DateTimeOffset.UtcNow, cancellationToken))
        {
            cancellationToken.ThrowIfCancellationRequested();

            // Failures are logged, with the plugin's own words, by the service.
            await service.SyncAsync(account, cancellationToken);
        }
    }

    /// <summary>Accounts whose next sync is due, most overdue first. Public for tests.</summary>
    public static async Task<List<CirculationAccountEntity>> DueAsync(
        BinderyDbContext db,
        CirculationOptions settings,
        DateTimeOffset now,
        CancellationToken cancellationToken)
    {
        var cutoff = now - settings.SyncInterval;

        // Accounts from before next-attempt times existed have none, and go by their last
        // attempt as everything used to; the first sync gives them one.
        return await db.CirculationAccounts
            .Where(account => !account.NeedsAttention)
            .Where(account => account.NextAttemptAt != null
                ? account.NextAttemptAt <= now
                : account.LastAttemptAt == null || account.LastAttemptAt <= cutoff)
            .OrderBy(account => account.NextAttemptAt ?? account.LastAttemptAt)
            .Take(Math.Max(1, settings.MaxPerSweep))
            .ToListAsync(cancellationToken);
    }
}
