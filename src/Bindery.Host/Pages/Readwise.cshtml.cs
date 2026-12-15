using Bindery.Host.Readwise;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Bindery.Host.Pages;

/// <summary>One person's Readwise connection. The token goes in and never comes back out.</summary>
public sealed class ReadwiseModel(ReadwiseService readwise) : PageModel
{
    public bool Enabled => readwise.Enabled;

    public ReadwiseStatus? Status { get; private set; }

    public async Task OnGetAsync(CancellationToken cancellationToken) =>
        Status = await readwise.StatusAsync(Identity.SubjectOf(User), cancellationToken);

    public async Task<IActionResult> OnPostConnectAsync(string? token, CancellationToken cancellationToken)
    {
        TempData["Notice"] = await readwise.ConnectAsync(Identity.SubjectOf(User), token, cancellationToken)
            ?? "Readwise is connected. Your highlights will start arriving there within a minute or two.";
        return RedirectToPage();
    }

    public async Task<IActionResult> OnPostDisconnectAsync(CancellationToken cancellationToken)
    {
        await readwise.DisconnectAsync(Identity.SubjectOf(User), cancellationToken);
        TempData["Notice"] = "Readwise is disconnected. What was already sent is still in your Readwise account.";
        return RedirectToPage();
    }
}
