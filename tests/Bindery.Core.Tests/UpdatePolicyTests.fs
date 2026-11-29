module Bindery.Core.Tests.UpdatePolicyTests

open System
open Xunit
open Bindery.Core.Protocol
open Bindery.Core.UpdatePolicy

let private now = DateTimeOffset(2026, 11, 29, 12, 0, 0, TimeSpan.Zero)
let private policy = defaults (TimeSpan.FromHours 6.0) 4
let private hours (h: float) = TimeSpan.FromHours h

let private book url =
    { Id = Guid.NewGuid()
      Plugin = "p"
      Url = url
      Added = now - TimeSpan.FromDays 60.0 }

let private job (book: Book) ago outcome =
    { Book = Some book.Id
      Plugin = book.Plugin
      Url = book.Url
      Outcome = outcome
      Queued = now - hours ago
      Finished = now - hours ago + TimeSpan.FromMinutes 1.0 }

let private blocked = Outcome.Failed NetworkError

[<Fact>]
let ``a book that keeps failing waits twice as long each time, up to a week`` () =
    let b = book "https://site.example/a"
    let waits = [ 0..7 ] |> List.map (wait policy b.Id)

    Assert.Equal(hours 6.0, waits.[0])

    // Each wait sits within the jitter of its doubling, never below the interval.
    for failures in 1..7 do
        let ideal = min (6.0 * (2.0 ** float failures)) (24.0 * 7.0)
        let actual = waits.[failures].TotalHours
        Assert.InRange(actual, max 6.0 (ideal * (1.0 - policy.Jitter)), ideal)

    Assert.True(waits.[6] <= TimeSpan.FromDays 7.0)
    Assert.Equal(waits.[6], waits.[7])

[<Fact>]
let ``jitter is fixed per book and spreads books apart`` () =
    let ids = List.init 20 (fun _ -> Guid.NewGuid())
    let first = ids |> List.map (fun id -> wait policy id 3)
    let again = ids |> List.map (fun id -> wait policy id 3)

    Assert.Equal<TimeSpan list>(first, again)
    Assert.True((List.distinct first).Length > 1)

[<Fact>]
let ``one answer resets the streak, and cancellations and other sources do not count`` () =
    let b = book "https://site.example/a"

    let jobs =
        [ job b 1.0 blocked
          job b 2.0 (Outcome.Failed NotFound)
          job b 3.0 Outcome.Cancelled
          { job b 4.0 Outcome.Answered with Url = "https://elsewhere.example/a" }
          job b 5.0 blocked
          job b 6.0 Outcome.Answered
          job b 7.0 blocked ]

    Assert.Equal(3, failureStreak b jobs)
    Assert.Equal(0, failureStreak b [ job b 1.0 Outcome.Answered; job b 2.0 blocked ])

[<Fact>]
let ``a failing book is skipped until its backoff runs out`` () =
    let healthy = book "https://site.example/healthy"
    let failing = book "https://site.example/failing"

    let jobs =
        [ job healthy 7.0 Outcome.Answered
          // Three failures: about a two-day wait, and the last one was seven hours ago.
          job failing 7.0 blocked
          job failing 30.0 blocked
          job failing 60.0 blocked ]

    let result = plan policy now [ healthy; failing ] jobs
    Assert.Equal<Guid list>([ healthy.Id ], result.Due)
    Assert.Equal(1, result.BackingOff)

    let later = plan policy (now + TimeSpan.FromDays 2.0) [ healthy; failing ] jobs
    Assert.Contains(failing.Id, later.Due)

[<Fact>]
let ``a book with a job in flight is never queued again`` () =
    let b = book "https://site.example/a"
    let result = plan policy now [ b ] [ job b 30.0 Outcome.Pending ]
    Assert.Empty(result.Due)

[<Fact>]
let ``five works failing in a row pause their source, and only that source`` () =
    let blockedBooks = List.init 5 (fun i -> book $"https://www.blocked.example/{i}")
    let elsewhere = book "https://fine.example/x"
    let fresh = book "https://blocked.example/new"

    let jobs =
        (blockedBooks |> List.mapi (fun i b -> job b (float (i + 1)) blocked))
        @ [ job elsewhere 7.0 Outcome.Answered ]

    match sourceState policy now jobs with
    | Paused until -> Assert.Equal(now - hours 1.0 + TimeSpan.FromMinutes 1.0 + TimeSpan.FromDays 1.0, until)
    | other -> failwithf "expected Paused, got %A" other

    let result = plan policy now (fresh :: elsewhere :: blockedBooks) jobs
    Assert.Equal<Guid list>([ elsewhere.Id ], result.Due)
    Assert.Equal(1, result.HeldBySource)
    Assert.Equal<Source list>([ { Plugin = "p"; Host = "blocked.example" } ], result.PausedSources)

[<Fact>]
let ``failures about one work, or one work failing repeatedly, do not trip the breaker`` () =
    let one = book "https://blocked.example/1"
    let gone = List.init 5 (fun i -> book $"https://blocked.example/gone{i}")

    let repeated = List.init 8 (fun i -> job one (float (i + 1)) blocked)
    let deleted = gone |> List.map (fun b -> job b 1.0 (Outcome.Failed NotFound))

    Assert.Equal(Healthy, sourceState policy now repeated)
    Assert.Equal(Healthy, sourceState policy now deleted)

[<Fact>]
let ``an answer between failures keeps the source healthy`` () =
    let books = List.init 6 (fun i -> book $"https://site.example/{i}")

    let jobs =
        books
        |> List.mapi (fun i b -> job b (float (i + 1)) (if i = 2 then Outcome.Answered else blocked))

    Assert.Equal(Healthy, sourceState policy now jobs)

[<Fact>]
let ``after the pause one book probes the source at a time`` () =
    let books = List.init 6 (fun i -> book $"https://blocked.example/{i}")
    let jobs = books |> List.mapi (fun i b -> job b (float (100 + i)) blocked)

    Assert.Equal(Probing, sourceState policy now jobs)

    let result = plan policy now books jobs
    Assert.Equal(1, result.Due.Length)
    Assert.Equal(5, result.HeldBySource)

    // While the probe is in flight, nothing else goes.
    let probe = books |> List.find (fun b -> b.Id = result.Due.Head)
    let waiting = plan policy now books (job probe 0.0 Outcome.Pending :: jobs)
    Assert.Empty(waiting.Due)

    // A probe that fails pauses the source again; one that answers closes the breaker.
    let failedProbe = job probe 0.0 blocked :: jobs
    Assert.True(match sourceState policy now failedProbe with Paused _ -> true | _ -> false)
    Assert.Equal(Healthy, sourceState policy now (job probe 0.0 Outcome.Answered :: jobs))

[<Fact>]
let ``a sweep never queues more than its ceiling`` () =
    let books = List.init 10 (fun i -> book $"https://site.example/{i}")
    let result = plan policy now books []
    Assert.Equal(4, result.Due.Length)

[<Fact>]
let ``status reports the backoff and a later source pause`` () =
    let blockedBooks = List.init 5 (fun i -> book $"https://blocked.example/{i}")
    let target = blockedBooks.Head
    let jobs = blockedBooks |> List.map (fun b -> job b 1.0 blocked)

    let s = status policy now target jobs jobs
    Assert.Equal(1, s.Failures)
    Assert.True(s.SourcePausedUntil.IsSome)
    Assert.Equal(s.SourcePausedUntil.Value, s.NextTry)

    let healthy = book "https://fine.example/a"
    let ok = status policy now healthy [ job healthy 1.0 Outcome.Answered ] []
    Assert.Equal(0, ok.Failures)
    Assert.Equal(now - hours 1.0 + hours 6.0, ok.NextTry)
    Assert.True(ok.SourcePausedUntil.IsNone)

[<Fact>]
let ``wire codes map to outcomes, and a missing code is internal`` () =
    Assert.Equal(Outcome.Failed RateLimited, failed "rate_limited")
    Assert.Equal(Outcome.Failed InternalError, failed null)
    Assert.True(isAboutSource NetworkError)
    Assert.False(isAboutSource NotFound)
    Assert.Equal({ Plugin = "p"; Host = "site.example" }, sourceOf "p" "https://WWW.Site.example/x")
