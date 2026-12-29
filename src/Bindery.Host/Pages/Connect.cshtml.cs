using System.Text.RegularExpressions;
using Bindery.Host.Security;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;

namespace Bindery.Host.Pages;

/// <summary>
/// Where a person lets the native app act for them (docs/CLIENT-API.md §2.2). The page needs a
/// session like any other, so signing in happens on the way here.
/// </summary>
/// <remarks>
/// It always asks, even of someone already signed in: any app or web page can open this
/// address, and the button is what makes the grant theirs. The return address is fixed, so
/// there is nothing here to turn into an open redirect.
/// </remarks>
public sealed partial class ConnectModel(DeviceSignIn signIn) : PageModel
{
    private const int MaxName = 80;

    [BindProperty(SupportsGet = true)]
    public string? Name { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? Challenge { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? State { get; set; }

    public bool IsUsable => DeviceSignIn.IsChallenge(Challenge) && State is not null && StateShape().IsMatch(State);

    public string DeviceName
    {
        get
        {
            var name = Name?.Trim();
            return string.IsNullOrEmpty(name) ? "Unnamed device" : name.Length > MaxName ? name[..MaxName] : name;
        }
    }

    public IActionResult OnGet()
    {
        if (!IsUsable)
        {
            Response.StatusCode = StatusCodes.Status400BadRequest;
            return Page();
        }

        SecurityHeaders.AllowReturnToApp(Response);
        return Page();
    }

    public IActionResult OnPost()
    {
        if (!IsUsable)
        {
            return BadRequest();
        }

        var code = signIn.Grant(Identity.SubjectOf(User), DeviceName, Challenge!);
        Response.Headers.CacheControl = "no-store";
        return Redirect($"bindery://signin?code={code}&state={State}");
    }

    [GeneratedRegex(@"\A[A-Za-z0-9_-]{8,128}\z")]
    private static partial Regex StateShape();
}
