/// When is a filed book next re-checked for new chapters, and when should the scheduler leave
/// a book, or a whole source, alone?
///
/// A pure function of past jobs. Nothing here is stored: the host derives every input from
/// the Jobs table on each sweep, so the database stays rebuildable from a rescan, and losing
/// the jobs only forgets a backoff.
///
/// Two rules:
///
/// - **Per book.** Each failed check of the followed source in a row doubles the wait: 12h,
///   1d, 2d, 4d after one to four failures (with the default 6h interval), then a 7-day cap.
///   A backed-off book comes due up to a fifth early, by an amount fixed per book, so books
///   that failed together drift apart instead of returning in lockstep. One answer (new
///   chapters or nothing new) resets the streak.
/// - **Per source** (a plugin and a site). When 5 different works from one source fail in a
///   row for a reason about the site (blocked, throttled, unreachable, unreadable), not about
///   one work (deleted, unsupported), scheduled checks of that source pause for a day after
///   the latest failure. After that, one book at a time goes through as a probe. An answer
///   closes the breaker. Another failure pauses it for another day.
///
/// Neither rule touches a person's own "Check source", which is queued directly and runs at
/// once. Its outcome counts like any other: a success resets the backoff, and a failure is one
/// more piece of evidence that the source is still refusing.
module Bindery.Core.UpdatePolicy

open System
open Bindery.Core.Protocol

/// How a job ended, as far as scheduling cares.
[<RequireQualifiedAccess>]
type Outcome =
    /// Queued or running, including a failure waiting out its retry delay.
    | Pending
    /// New chapters or nothing new. Either way, the source answered.
    | Answered
    | Failed of code: ErrorCode
    /// Cancelled by a person. It says nothing about the source.
    | Cancelled

type Job =
    { Book: Guid option
      Plugin: string
      Url: string
      Outcome: Outcome
      Queued: DateTimeOffset
      /// When it finished. For a pending job, when it was queued.
      Finished: DateTimeOffset }

type Book =
    { Id: Guid
      Plugin: string
      /// The followed source, the one updates come from.
      Url: string
      Added: DateTimeOffset }

/// What the circuit breaker is keyed on: one plugin reading one site. A plugin that reads
/// many sites can be blocked by one of them and still be fine for the rest.
type Source = { Plugin: string; Host: string }

type Policy =
    { /// How stale a healthy book may get before it is due again.
      Interval: TimeSpan
      /// The longest a failing book waits between scheduled checks.
      MaxBackoff: TimeSpan
      /// The largest fraction of a backed-off wait a book may come early by.
      Jitter: float
      /// Different works from one source failing in a row before the source is paused.
      PauseAfter: int
      /// How long a tripped source is left alone after its latest failure.
      SourcePause: TimeSpan
      /// Books queued per sweep, at most.
      MaxPerSweep: int }

let defaults (interval: TimeSpan) (maxPerSweep: int) =
    { Interval = interval
      MaxBackoff = TimeSpan.FromDays 7.0
      Jitter = 0.2
      PauseAfter = 5
      SourcePause = TimeSpan.FromDays 1.0
      MaxPerSweep = max 1 maxPerSweep }

/// The outcome of a failed job, from its wire error code. A missing code reads as `internal`,
/// as the protocol says an unknown one does.
let failed (code: string | null) =
    match code with
    | null -> Outcome.Failed InternalError
    | code when String.IsNullOrWhiteSpace code -> Outcome.Failed InternalError
    | code -> Outcome.Failed(ErrorCode.ofWire code)

/// The source a URL is fetched from through a plugin. A leading "www." is dropped, so the bare
/// and www forms of one site are one source.
let sourceOf (plugin: string) (url: string) =
    let parsed =
        if String.IsNullOrWhiteSpace url then
            None
        else
            match Uri.TryCreate(url.Trim(), UriKind.Absolute) with
            | true, uri -> Option.ofObj uri
            | _ -> None

    let host =
        match parsed with
        | Some uri ->
            let host = uri.Host.ToLowerInvariant()
            if host.StartsWith("www.", StringComparison.Ordinal) then host.Substring 4 else host
        | None -> ""

    { Plugin = plugin; Host = host }

/// Whether a failure is evidence against the whole site, or only against one work.
let isAboutSource =
    function
    | AuthRequired
    | RateLimited
    | NetworkError
    | ParseError
    | InternalError
    | UnknownCode _ -> true
    | UnsupportedUrl
    | NotFound
    | Cancelled -> false
    // Circulation codes never end a download; if one does, it is about that item.
    | NotHoldable
    | AlreadyHeld
    | HoldLimit
    | AccountBlocked -> false

/// Failed checks of the book's followed source since it last answered.
let failureStreak (book: Book) (jobs: Job seq) =
    let followed = WorkIdentity.normalizeUrl book.Url

    jobs
    |> Seq.filter (fun job -> job.Book = Some book.Id && WorkIdentity.normalizeUrl job.Url = followed)
    |> Seq.choose (fun job ->
        match job.Outcome with
        | Outcome.Answered -> Some(job.Queued, true)
        | Outcome.Failed _ -> Some(job.Queued, false)
        | Outcome.Pending
        | Outcome.Cancelled -> None)
    |> Seq.sortByDescending fst
    |> Seq.takeWhile (snd >> not)
    |> Seq.length

/// A fraction in [0, 1) fixed per book, so its next date does not move between page loads.
let private spread (id: Guid) =
    float (BitConverter.ToUInt32(id.ToByteArray(), 0)) / 4294967296.0

/// How long after its last check a book waits, given how many checks in a row failed.
let wait (policy: Policy) (id: Guid) (failures: int) =
    let interval = float policy.Interval.Ticks

    if failures <= 0 then
        policy.Interval
    else
        let doubled = interval * (2.0 ** float (min failures 32))
        let capped = min doubled (float policy.MaxBackoff.Ticks)
        let early = capped * policy.Jitter * spread id
        TimeSpan.FromTicks(int64 (max interval (capped - early)))

type SourceState =
    | Healthy
    /// Too many works failed in a row. No scheduled checks before `until`.
    | Paused of until: DateTimeOffset
    /// The pause is over. One book at a time may go through to see whether the source is back.
    | Probing

/// Whether scheduled checks of a source go ahead, from the jobs fetched from it.
let sourceState (policy: Policy) (now: DateTimeOffset) (jobs: Job seq) =
    let run =
        jobs
        |> Seq.choose (fun job ->
            match job.Outcome with
            | Outcome.Answered -> Some(job, true)
            | Outcome.Failed code when isAboutSource code -> Some(job, false)
            | Outcome.Failed _
            | Outcome.Pending
            | Outcome.Cancelled -> None)
        |> Seq.sortByDescending (fun (job, _) -> job.Finished)
        |> Seq.takeWhile (snd >> not)
        |> Seq.map fst
        |> Seq.toList

    let works =
        run |> List.map (fun job -> WorkIdentity.normalizeUrl job.Url) |> List.distinct |> List.length

    match run with
    | latest :: _ when works >= policy.PauseAfter ->
        let until = latest.Finished + policy.SourcePause
        if now < until then Paused until else Probing
    | _ -> Healthy

/// Where one book stands with the scheduler.
type Status =
    { /// Failed checks of the followed source in a row.
      Failures: int
      /// When the scheduler next tries it: its own backoff, or its source's pause if later.
      NextTry: DateTimeOffset
      /// Set when the book's source is paused.
      SourcePausedUntil: DateTimeOffset option }

let private lastCheck (book: Book) (jobs: Job list) =
    match jobs with
    | [] -> book.Added
    | _ -> jobs |> List.map (fun job -> job.Queued) |> List.max

/// Where a book stands, from its own jobs and the jobs fetched from its source.
let status (policy: Policy) (now: DateTimeOffset) (book: Book) (bookJobs: Job seq) (sourceJobs: Job seq) =
    let own = bookJobs |> Seq.filter (fun job -> job.Book = Some book.Id) |> Seq.toList
    let failures = failureStreak book own
    let due = lastCheck book own + wait policy book.Id failures
    let source = sourceOf book.Plugin book.Url

    let paused =
        match sourceJobs |> Seq.filter (fun job -> sourceOf job.Plugin job.Url = source) |> sourceState policy now with
        | Paused until -> Some until
        | Healthy
        | Probing -> None

    { Failures = failures
      NextTry = (match paused with Some until when until > due -> until | _ -> due)
      SourcePausedUntil = paused }

/// What one sweep should do.
type Plan =
    { /// Books to queue, longest unchecked first.
      Due: Guid list
      /// Books that would be due at the normal interval but are waiting out a backoff.
      BackingOff: int
      /// Due books held back because their source is paused or already being probed.
      HeldBySource: int
      /// Sources whose scheduled checks are paused.
      PausedSources: Source list }

/// Picks the books to check this sweep. `books` are the candidates the host can update at all
/// (a followed source and a usable plugin); `jobs` is every job, in any state.
let plan (policy: Policy) (now: DateTimeOffset) (books: Book seq) (jobs: Job seq) =
    let jobs = Seq.toList jobs

    let byBook =
        jobs
        |> List.choose (fun job -> job.Book |> Option.map (fun id -> id, job))
        |> List.groupBy fst
        |> List.map (fun (id, rows) -> id, List.map snd rows)
        |> Map.ofList

    let bySource = jobs |> List.groupBy (fun job -> sourceOf job.Plugin job.Url) |> Map.ofList

    let states = bySource |> Map.map (fun _ rows -> sourceState policy now rows)

    let inFlight =
        bySource
        |> Map.filter (fun _ rows -> rows |> List.exists (fun job -> job.Outcome = Outcome.Pending))
        |> Map.keys
        |> Set.ofSeq

    let assessed =
        books
        |> Seq.choose (fun book ->
            let own = byBook |> Map.tryFind book.Id |> Option.defaultValue []

            if own |> List.exists (fun job -> job.Outcome = Outcome.Pending) then
                None
            else
                let last = lastCheck book own
                let failures = failureStreak book own
                Some(book, last, last + wait policy book.Id failures))
        |> Seq.toList

    let backingOff =
        assessed
        |> List.filter (fun (_, last, due) -> due > now && last + policy.Interval <= now)
        |> List.length

    let candidates =
        assessed
        |> List.filter (fun (_, _, due) -> due <= now)
        |> List.sortBy (fun (_, last, _) -> last)
        |> List.map (fun (book, _, _) -> book)

    // One pass, oldest first. A probing source lets exactly one book through, and none while
    // a job from it is still in flight.
    let folder (due, held, probed) (book: Book) =
        let source = sourceOf book.Plugin book.Url

        match states |> Map.tryFind source |> Option.defaultValue Healthy with
        | Paused _ -> due, held + 1, probed
        | Probing when Set.contains source probed -> due, held + 1, probed
        | Probing
        | Healthy when List.length due >= policy.MaxPerSweep -> due, held, probed
        | Probing -> book.Id :: due, held, Set.add source probed
        | Healthy -> book.Id :: due, held, probed

    let due, held, _ = candidates |> List.fold folder ([], 0, inFlight)

    { Due = List.rev due
      BackingOff = backingOff
      HeldBySource = held
      PausedSources =
        states
        |> Map.toList
        |> List.choose (fun (source, state) ->
            match state with
            | Paused _ -> Some source
            | Healthy
            | Probing -> None) }
