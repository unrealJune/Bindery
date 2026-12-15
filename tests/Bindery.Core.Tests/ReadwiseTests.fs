module Bindery.Core.Tests.ReadwiseTests

open System
open Xunit
open Bindery.Core.Readwise

let private current = { Current.Revision = 5L; Deleted = false; Shelved = true }
let private copy = { Copy.Revision = 5L; RemoteId = Some 9L; Gone = false }

[<Fact>]
let ``a highlight Readwise has not seen is created, and one already there is left alone`` () =
    Assert.Equal(Step.Create, next current None)
    Assert.Equal(Step.Nothing, next current (Some copy))

[<Fact>]
let ``a changed highlight is updated and a deleted one removed`` () =
    let older = Some { copy with Revision = 4L }
    Assert.Equal(Step.Update 9L, next current older)
    Assert.Equal(Step.Remove 9L, next { current with Deleted = true } older)

[<Fact>]
let ``what was never sent is not deleted there`` () =
    Assert.Equal(Step.Nothing, next { current with Deleted = true } None)
    Assert.Equal(Step.Nothing, next { current with Deleted = true } (Some { copy with Revision = 4L; RemoteId = None }))

[<Fact>]
let ``a highlight in a book off the shelf is not sent, but a copy already there can still be removed`` () =
    Assert.Equal(Step.Nothing, next { current with Shelved = false } None)
    Assert.Equal(Step.Remove 9L, next { current with Shelved = false; Deleted = true } (Some { copy with Revision = 4L }))

[<Fact>]
let ``one the person deleted at Readwise is never sent again`` () =
    Assert.Equal(Step.Nothing, next current (Some { copy with Revision = 1L; Gone = true }))

[<Fact>]
let ``a rejected highlight is tried again only once it changes`` () =
    let rejected = { copy with RemoteId = None }
    Assert.Equal(Step.Nothing, next current (Some rejected))
    Assert.Equal(Step.Create, next { current with Revision = 6L } (Some rejected))

[<Theory>]
[<InlineData(200)>]
[<InlineData(204)>]
let ``success is success`` status = Assert.Equal(Verdict.Accepted, judge status)

[<Fact>]
let ``only a refused token stops the account, and only a bad highlight is skipped`` () =
    Assert.Equal(Verdict.Refused, judge 401)
    Assert.Equal(Verdict.Missing, judge 404)
    Assert.Equal(Verdict.Rejected, judge 400)

    for status in [ 302; 408; 429; 500; 503 ] do
        Assert.Equal(Verdict.Later, judge status)

[<Fact>]
let ``waits double up to six hours, unless Readwise says how long`` () =
    Assert.Equal(TimeSpan.FromMinutes 1.0, wait 1 None)
    Assert.Equal(TimeSpan.FromMinutes 4.0, wait 3 None)
    Assert.Equal(TimeSpan.FromHours 6.0, wait 500 None)
    Assert.Equal(TimeSpan.FromSeconds 12.0, wait 3 (Some(TimeSpan.FromSeconds 12.0)))
    Assert.Equal(TimeSpan.FromDays 1.0, wait 1 (Some(TimeSpan.FromDays 90.0)))

[<Fact>]
let ``locations grow through the book`` () =
    Assert.True(location 0 0.9 < location 0 1.0)
    Assert.True(location 0 1.0 < location 1 0.0)
    Assert.True(location Int32.MaxValue 1.0 > 0)

[<Fact>]
let ``a token is trimmed, and anything that could not be a header is refused`` () =
    Assert.Equal(Some "abcdefgh12", tidyToken "  abcdefgh12\n")
    Assert.Equal(None, tidyToken "abcdefgh\r\nX-Evil: 1")
    Assert.Equal(None, tidyToken "short")
    Assert.Equal(None, tidyToken null)

[<Fact>]
let ``titles and authors fit`` () =
    Assert.Equal("Untitled", title " ")
    Assert.Equal(MaxTitle, (title (String('x', 900))).Length)
    Assert.Equal(Some "A, B", author [ "A"; ""; "B" ])
    Assert.Equal(None, author [])
