using Bindery.Host.Data;
using Bindery.Host.Highlights;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Bindery.Host.Pages;

public sealed class HighlightsModel(HighlightService highlights) : PageModel
{
    private const int Size = 50;

    [FromQuery(Name = "q")]
    public string? Query { get; set; }

    [FromQuery(Name = "p")]
    public int PageIndex { get; set; }

    public int PageCount { get; private set; }

    public IReadOnlyList<HighlightEntity> Items { get; private set; } = [];

    public async Task OnGetAsync(CancellationToken cancellationToken)
    {
        PageIndex = Math.Clamp(PageIndex, 0, 100_000);
        (Items, var total) = await highlights.RecentAsync(Identity.SubjectOf(User), Query, PageIndex, Size, cancellationToken);
        PageCount = (total + Size - 1) / Size;
    }

    public async Task<IActionResult> OnPostEditAsync(Guid highlight, string? note, string? color, Guid? book, CancellationToken cancellationToken)
    {
        TempData["Notice"] = await highlights.EditAsync(Identity.SubjectOf(User), highlight, note, color, cancellationToken)
            ?? "Highlight saved.";
        return Back(book);
    }

    public async Task<IActionResult> OnPostDeleteAsync(Guid highlight, Guid? book, CancellationToken cancellationToken)
    {
        TempData["Notice"] = await highlights.DeleteAsync(Identity.SubjectOf(User), highlight, cancellationToken)
            ? "Highlight deleted, here and on your devices when they next sync. You can bring it back from Deleted and earlier versions."
            : "That highlight is gone.";
        return Back(book);
    }

    /// <summary>To the book the form was on, or the list.</summary>
    private IActionResult Back(Guid? book) =>
        book is { } id ? RedirectToPage("/Book", null, new { id }, "highlights") : RedirectToPage();
}

/// <summary>One highlight, and whether the page it is on needs to say which book it is from.</summary>
public sealed record HighlightCard(HighlightEntity Highlight, bool ShowBook);
