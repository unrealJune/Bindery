using Bindery.Core;
using Bindery.Host.Configuration;
using Bindery.Host.Plugins;
using Microsoft.Extensions.Options;

namespace Bindery.Host.Downloads;

/// <summary>
/// Re-checks filed books for new chapters on a schedule, so an ongoing serial stays current
/// without anyone pressing a button.
/// </summary>
/// <remarks>
/// The whole job is picking <em>which</em> books are due; the actual work is
/// <see cref="DownloadService.EnqueueUpdateAsync"/>, the same path the book page's manual
/// refresh already uses. That reuse is the point — a scheduled update and a hand-triggered
/// one produce an identical job, so there is no second code path that can rot.
///
/// "Last checked" is derived from the Jobs table rather than stored on the book. A book that
/// has never been updated has no update job, and its AddedAt stands in. This keeps the
/// scheduler free of any schema change, which matters because the library on disk is the
/// source of truth and the database is meant to stay rebuildable from a rescan.
///
/// The same goes for failures. A book whose checks keep failing backs off exponentially, and
/// a source (a plugin reading one site) whose books fail in a row is paused, so a site that
/// blocks the server is not asked again every interval forever. Both are worked out from past
/// jobs by <see cref="UpdatePolicy"/> through <see cref="UpdateHealth"/>; nothing is stored.
/// A person's own "Check source" never goes through here and is never held back.
/// </remarks>
public sealed class UpdateScheduler(
    IServiceScopeFactory scopes,
    IOptions<BinderyOptions> options,
    ILogger<UpdateScheduler> logger) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var settings = options.Value.Updates;

        if (!settings.Enabled)
        {
            logger.LogInformation("update scheduler disabled");
            return;
        }

        logger.LogInformation(
            "update scheduler starting: every book re-checked about every {Interval}, sweeping every {Sweep}, at most {Max} per sweep",
            settings.Interval, settings.SweepInterval, settings.MaxPerSweep);

        // A short random offset before the first sweep. Without it every restart — and a
        // rollout restarts the pod — would queue the same books at the same instant.
        await Task.Delay(TimeSpan.FromSeconds(Random.Shared.Next(20, 90)), stoppingToken);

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
                // A sweep that throws must not take the loop with it, or one bad book stops
                // updates for the whole library until the next restart.
                logger.LogError(ex, "update sweep failed");
            }
        }
        while (await timer.WaitForNextTickAsync(stoppingToken));
    }

    private async Task SweepAsync(CancellationToken cancellationToken)
    {
        using var scope = scopes.CreateScope();
        var downloads = scope.ServiceProvider.GetRequiredService<DownloadService>();
        var health = scope.ServiceProvider.GetRequiredService<UpdateHealth>();
        var registry = scope.ServiceProvider.GetRequiredService<PluginRegistry>();

        var usable = registry.Usable.Select(descriptor => descriptor.Name).ToHashSet(StringComparer.Ordinal);

        if (usable.Count == 0)
        {
            return;
        }

        var sweep = await health.PlanAsync(usable, DateTimeOffset.UtcNow, cancellationToken);
        var queued = 0;

        foreach (var book in sweep.Due)
        {
            cancellationToken.ThrowIfCancellationRequested();

            var result = await downloads.EnqueueUpdateAsync(book.Id, requestedBy: null, cancellationToken);

            if (result.Job is null)
            {
                // Not an error: a book can become ineligible between the query and here.
                logger.LogDebug("skipped scheduled update of {Title}: {Problem}", book.Title, result.Problem);
                continue;
            }

            queued++;
            logger.LogInformation("scheduled update of {Title} queued as job {Job}", book.Title, result.Job.Id);
        }

        // One line for everything left alone, never one per book: a blocked site can hold
        // back dozens of books on every sweep.
        if (sweep.BackingOff > 0 || sweep.HeldBySource > 0)
        {
            logger.LogInformation(
                "update sweep queued {Queued}; {BackingOff} books backing off after failed checks; {Held} held by a paused source; paused: {Sources}",
                queued, sweep.BackingOff, sweep.HeldBySource,
                sweep.PausedSources.Count == 0 ? "none" : string.Join(", ", sweep.PausedSources));
        }
    }
}
