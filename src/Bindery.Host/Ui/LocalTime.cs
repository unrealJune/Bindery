using System.Globalization;
using Microsoft.AspNetCore.Html;
using Microsoft.AspNetCore.Mvc.Rendering;

namespace Bindery.Host.Ui;

/// <summary>
/// A moment that reads in the viewer's own time zone.
/// </summary>
/// <remarks>
/// The host cannot know the viewer's zone — a container's <c>ToLocalTime()</c> is the
/// server's, usually UTC — so the element carries the instant and <c>bindery.js</c> rewrites
/// its text in the browser. The server-rendered text is the fallback for no JavaScript and is
/// labelled UTC rather than passed off as local.
/// </remarks>
public static class LocalTime
{
    /// <summary>Weekday and time with the zone named: <c>Wed 11:42 AM PST</c>.</summary>
    public static IHtmlContent Clock(DateTimeOffset value) =>
        Render(value, "clock", value.UtcDateTime.ToString("ddd HH:mm", CultureInfo.InvariantCulture) + " UTC");

    /// <summary>The viewer's calendar day for an instant: <c>Wed 2 Dec</c>.</summary>
    public static IHtmlContent Day(DateTimeOffset value) =>
        Render(value, "day", value.UtcDateTime.ToString("ddd d MMM", CultureInfo.InvariantCulture));

    private static IHtmlContent Render(DateTimeOffset value, string style, string fallback)
    {
        var tag = new TagBuilder("time");
        tag.Attributes["datetime"] = value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        tag.Attributes["data-local"] = style;
        tag.Attributes["title"] = "Shown in UTC; your browser converts it to local time.";
        tag.InnerHtml.Append(fallback);
        return tag;
    }
}
