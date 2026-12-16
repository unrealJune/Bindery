using Bindery.Host.Highlights;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Bindery.Host.Pages;

/// <summary>What a person deleted, replaced, or lost with a book, and the way back.</summary>
public sealed class KeptHighlightsModel(HighlightService highlights) : PageModel
{
    private const int Size = 50;

    [FromQuery(Name = "p")]
    public int PageIndex { get; set; }

    public int PageCount { get; private set; }

    public IReadOnlyList<KeptHighlight> Items { get; private set; } = [];

    public async Task OnGetAsync(CancellationToken cancellationToken)
    {
        PageIndex = Math.Clamp(PageIndex, 0, 100_000);
        (Items, var total) = await highlights.KeptAsync(Identity.SubjectOf(User), PageIndex, Size, cancellationToken);
        PageCount = (total + Size - 1) / Size;
    }

    public async Task<IActionResult> OnPostBringBackAsync(Guid entry, Guid highlight, CancellationToken cancellationToken)
    {
        TempData["Notice"] = await highlights.BringBackAsync(Identity.SubjectOf(User), entry, highlight, cancellationToken)
            ?? "It is back, here and on your devices when they next sync.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostEraseAsync(Guid entry, Guid highlight, CancellationToken cancellationToken)
    {
        await highlights.EraseAsync(Identity.SubjectOf(User), entry, highlight, cancellationToken);
        TempData["Notice"] = "Erased for good.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostEraseAllAsync(CancellationToken cancellationToken)
    {
        await highlights.EraseAsync(Identity.SubjectOf(User), null, null, cancellationToken);
        TempData["Notice"] = "Everything kept here was erased for good.";
        return RedirectToPage();
    }

    public static string Reason(KeptBecause because) => because switch
    {
        KeptBecause.Edited => "Before an edit",
        KeptBecause.Deleted => "Deleted",
        KeptBecause.Superseded => "Changed on two devices; the other change stands",
        _ => "Its book was removed"
    };
}
