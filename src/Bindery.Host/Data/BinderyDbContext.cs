using Microsoft.EntityFrameworkCore;

namespace Bindery.Host.Data;

public class BinderyDbContext(DbContextOptions<BinderyDbContext> options) : DbContext(options)
{
    public DbSet<BookEntity> Books => Set<BookEntity>();

    public DbSet<AuthorEntity> Authors => Set<AuthorEntity>();

    public DbSet<TagEntity> Tags => Set<TagEntity>();

    public DbSet<SeriesEntity> Series => Set<SeriesEntity>();

    public DbSet<BookFileEntity> BookFiles => Set<BookFileEntity>();

    public DbSet<BookSourceEntity> BookSources => Set<BookSourceEntity>();

    public DbSet<BookSupplementEntity> BookSupplements => Set<BookSupplementEntity>();

    public DbSet<BookAuthorEntity> BookAuthors => Set<BookAuthorEntity>();

    public DbSet<BookTagEntity> BookTags => Set<BookTagEntity>();

    public DbSet<DownloadJobEntity> Jobs => Set<DownloadJobEntity>();

    public DbSet<JobLogEntity> JobLog => Set<JobLogEntity>();

    public DbSet<PluginSettingEntity> PluginSettings => Set<PluginSettingEntity>();

    public DbSet<ShelfEntryEntity> Shelves => Set<ShelfEntryEntity>();

    public DbSet<UserEntity> Users => Set<UserEntity>();

    public DbSet<FeedTokenEntity> FeedTokens => Set<FeedTokenEntity>();
    public DbSet<ReadProgressEntity> ReadProgress => Set<ReadProgressEntity>();

    public DbSet<DevicePushEntity> DevicePushes => Set<DevicePushEntity>();

    public DbSet<HighlightEntity> Highlights => Set<HighlightEntity>();

    public DbSet<ReadwiseAccountEntity> ReadwiseAccounts => Set<ReadwiseAccountEntity>();

    public DbSet<ReadwiseExportEntity> ReadwiseExports => Set<ReadwiseExportEntity>();

    public DbSet<CirculationAccountEntity> CirculationAccounts => Set<CirculationAccountEntity>();

    public DbSet<CirculationItemEntity> CirculationItems => Set<CirculationItemEntity>();

    public DbSet<CirculationEventEntity> CirculationEvents => Set<CirculationEventEntity>();

    public DbSet<NotificationEntity> Notifications => Set<NotificationEntity>();

    public DbSet<NotificationPreferenceEntity> NotificationPreferences => Set<NotificationPreferenceEntity>();

    /// <summary>
    /// SQLite has no date type, and its provider refuses to order by or compare a
    /// <see cref="DateTimeOffset"/> at all. Storing UTC ticks makes both work, sorts
    /// correctly as an integer, and round-trips an instant exactly — which is all Bindery
    /// ever stores; every timestamp here is produced as UTC.
    /// </summary>
    protected override void ConfigureConventions(ModelConfigurationBuilder configuration) =>
        configuration
            .Properties<DateTimeOffset>()
            .HaveConversion<UtcTicksConverter>();

    protected override void OnModelCreating(ModelBuilder model)
    {
        model.Entity<BookEntity>(book =>
        {
            book.HasIndex(b => b.SortTitle);
            book.HasIndex(b => b.AddedAt);
            // Duplicate detection on re-download: one book per source identity.
            book.HasIndex(b => new { b.SourcePlugin, b.SourceId });
            book.HasIndex(b => b.DirectoryPath).IsUnique();

            book.HasOne(b => b.Series)
                .WithMany(s => s.Books)
                .HasForeignKey(b => b.SeriesId)
                .OnDelete(DeleteBehavior.SetNull);
        });

        model.Entity<AuthorEntity>(author =>
        {
            author.HasIndex(a => a.Name).IsUnique();
            author.HasIndex(a => a.SortName);
        });

        model.Entity<TagEntity>(tag => tag.HasIndex(t => t.Name).IsUnique());

        model.Entity<SeriesEntity>(series => series.HasIndex(s => s.Name).IsUnique());

        model.Entity<BookAuthorEntity>(join =>
        {
            join.HasKey(ba => new { ba.BookId, ba.AuthorId });

            join.HasOne(ba => ba.Book)
                .WithMany(b => b.Authors)
                .HasForeignKey(ba => ba.BookId)
                .OnDelete(DeleteBehavior.Cascade);

            join.HasOne(ba => ba.Author)
                .WithMany(a => a.Books)
                .HasForeignKey(ba => ba.AuthorId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<BookTagEntity>(join =>
        {
            join.HasKey(bt => new { bt.BookId, bt.TagId });

            join.HasOne(bt => bt.Book)
                .WithMany(b => b.Tags)
                .HasForeignKey(bt => bt.BookId)
                .OnDelete(DeleteBehavior.Cascade);

            join.HasOne(bt => bt.Tag)
                .WithMany(t => t.Books)
                .HasForeignKey(bt => bt.TagId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<BookFileEntity>(file =>
        {
            file.HasIndex(f => new { f.BookId, f.Format }).IsUnique();

            file.HasOne(f => f.Book)
                .WithMany(b => b.Files)
                .HasForeignKey(f => f.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<BookSupplementEntity>(supplement =>
        {
            supplement.HasIndex(s => new { s.BookId, s.Plugin }).IsUnique();
            supplement.HasIndex(s => s.Plugin);

            supplement.HasOne(s => s.Book)
                .WithMany(b => b.Supplements)
                .HasForeignKey(s => s.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<BookSourceEntity>(source =>
        {
            // A source belongs to one book; finding "which book is this URL" is the hot path.
            source.HasIndex(s => new { s.BookId, s.Plugin, s.NormalizedUrl }).IsUnique();
            source.HasIndex(s => s.NormalizedUrl);
            source.HasIndex(s => s.SourceId);

            source.HasOne(s => s.Book)
                .WithMany(b => b.Sources)
                .HasForeignKey(s => s.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<DownloadJobEntity>(job =>
        {
            job.HasIndex(j => j.Status);
            job.HasIndex(j => j.CreatedAt);

            // Losing the book must not lose the record that it was downloaded.
            job.HasOne(j => j.Book)
                .WithMany()
                .HasForeignKey(j => j.BookId)
                .OnDelete(DeleteBehavior.SetNull);
        });

        model.Entity<JobLogEntity>(entry =>
        {
            entry.HasIndex(e => new { e.JobId, e.At });

            entry.HasOne(e => e.Job)
                .WithMany(j => j.Log)
                .HasForeignKey(e => e.JobId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<PluginSettingEntity>(setting =>
        {
            // Two filtered indexes rather than one over (Plugin, Owner, Key): SQLite treats
            // NULLs as distinct in a unique index, so a single index would not stop two
            // install-scoped rows for the same key.
            setting.HasIndex(s => new { s.Plugin, s.Key })
                .IsUnique()
                .HasFilter("\"Owner\" IS NULL");
            setting.HasIndex(s => new { s.Plugin, s.Owner, s.Key })
                .IsUnique()
                .HasFilter("\"Owner\" IS NOT NULL");
        });

        model.Entity<ShelfEntryEntity>(entry =>
        {
            entry.HasKey(e => new { e.BookId, e.Owner });
            entry.HasIndex(e => e.Owner);

            entry.HasOne(e => e.Book)
                .WithMany(b => b.Shelf)
                .HasForeignKey(e => e.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<UserEntity>(user =>
        {
            user.HasKey(u => u.Subject);
            user.HasIndex(u => u.FirstSeenAt);
        });

        model.Entity<FeedTokenEntity>(token =>
        {
            token.HasIndex(t => t.TokenHash).IsUnique();
            token.Ignore(t => t.IsActive);
        });

        model.Entity<DevicePushEntity>(push =>
        {
            push.HasIndex(p => p.TokenId).IsUnique();
            push.HasIndex(p => p.Owner);
        });

        model.Entity<ReadProgressEntity>(progress =>
        {
            // One position per (book, token): a push from the same reader overwrites.
            progress.HasIndex(p => new { p.BookId, p.TokenId }).IsUnique();

            progress.HasOne(p => p.Book)
                .WithMany()
                .HasForeignKey(p => p.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<HighlightEntity>(highlight =>
        {
            highlight.Property(h => h.Id).ValueGeneratedNever();
            highlight.HasIndex(h => new { h.Owner, h.Revision });
            highlight.HasIndex(h => h.BookId);

            highlight.HasOne(h => h.Book)
                .WithMany()
                .HasForeignKey(h => h.BookId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<ReadwiseAccountEntity>(account => account.HasKey(a => a.Owner));

        model.Entity<ReadwiseExportEntity>(export =>
        {
            export.HasKey(e => e.HighlightId);
            export.Property(e => e.HighlightId).ValueGeneratedNever();
            export.HasIndex(e => new { e.Owner, e.RemoteId });
        });

        model.Entity<CirculationAccountEntity>(account =>
        {
            account.HasIndex(a => a.Owner);
            account.HasIndex(a => a.LastAttemptAt);
        });

        model.Entity<CirculationItemEntity>(item =>
        {
            // Not unique: a terminal row is history, and a hold id the library reuses
            // afterwards starts a new row rather than resurrecting the old one.
            item.HasIndex(i => new { i.AccountId, i.Kind, i.ExternalId });
            item.HasIndex(i => i.State);

            item.HasOne(i => i.Account)
                .WithMany(a => a.Items)
                .HasForeignKey(i => i.AccountId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<CirculationEventEntity>(entry =>
        {
            entry.HasIndex(e => new { e.ItemId, e.At });

            entry.HasOne(e => e.Item)
                .WithMany(i => i.Events)
                .HasForeignKey(e => e.ItemId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        model.Entity<NotificationEntity>(notification =>
        {
            notification.HasIndex(n => new { n.Status, n.NextAttemptAt });
            notification.HasIndex(n => new { n.Recipient, n.CreatedAt });
        });

        model.Entity<NotificationPreferenceEntity>(preference => preference.HasKey(p => p.Subject));
    }
}

/// <summary>An instant as UTC ticks, so SQLite can compare and order it.</summary>
public sealed class UtcTicksConverter()
    : Microsoft.EntityFrameworkCore.Storage.ValueConversion.ValueConverter<DateTimeOffset, long>(
        value => value.UtcTicks,
        stored => new DateTimeOffset(stored, TimeSpan.Zero));
