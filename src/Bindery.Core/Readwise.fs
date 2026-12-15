/// What a person's Readwise account has to be told about their highlights, and what its
/// answers mean.
///
/// One way only: Bindery is where highlights live, and Readwise gets a copy. Pure; the host
/// does the talking.
module Bindery.Core.Readwise

open System

[<Literal>]
let MaxTitle = 511

[<Literal>]
let MaxAuthor = 1024

/// The highlight as Bindery has it now.
type Current =
    { Revision: int64
      Deleted: bool
      /// Whether the book is on the person's shelf.
      Shelved: bool }

/// What is known about its copy at Readwise.
type Copy =
    { /// The revision last dealt with.
      Revision: int64
      /// Readwise's own id, when it is known.
      RemoteId: int64 option
      /// Deleted at Readwise. The person did that there, so it is not sent again.
      Gone: bool }

[<RequireQualifiedAccess>]
type Step =
    | Nothing
    | Create
    | Update of remoteId: int64
    | Remove of remoteId: int64

let next (current: Current) (copy: Copy option) =
    match copy with
    | None when current.Deleted || not current.Shelved -> Step.Nothing
    | None -> Step.Create
    | Some copy when copy.Gone || copy.Revision = current.Revision -> Step.Nothing
    | Some { RemoteId = Some id } when current.Deleted -> Step.Remove id
    | Some { RemoteId = Some id } -> Step.Update id
    | Some _ when current.Deleted || not current.Shelved -> Step.Nothing
    | Some _ -> Step.Create

/// What an answer from Readwise means for the work waiting.
[<RequireQualifiedAccess>]
type Verdict =
    | Accepted
    /// The access token no longer works. Stop until its owner gives another.
    | Refused
    /// The thing asked about is not there.
    | Missing
    /// This highlight will never be accepted as it is. Move on to the next.
    | Rejected
    /// Nothing wrong with the request. Stop for now and try again.
    | Later

let judge status =
    match status with
    | status when status >= 200 && status < 300 -> Verdict.Accepted
    | 401
    | 403 -> Verdict.Refused
    | 404 -> Verdict.Missing
    | 400
    | 413
    | 422 -> Verdict.Rejected
    | _ -> Verdict.Later

/// How long to wait after `failures` failures in a row: what Readwise asked for if it said,
/// otherwise a minute, doubling to six hours.
let wait (failures: int) (asked: TimeSpan option) =
    let backoff = TimeSpan.FromMinutes(min 360.0 (Math.Pow(2.0, float (min 20 (max 0 (failures - 1))))))

    match asked with
    | Some asked when asked > TimeSpan.Zero -> min asked (TimeSpan.FromDays 1.0)
    | _ -> backoff

/// Readwise orders a book's highlights by a whole number. This one grows through the book.
let location (spineIndex: int) (progression: float) =
    (min (max 0 spineIndex) 200000) * 10000 + int (Math.Clamp(progression, 0.0, 1.0) * 9999.0)

/// An access token as pasted, or nothing when it cannot be one.
let tidyToken (pasted: string) =
    let token = if isNull pasted then "" else pasted.Trim()

    if token.Length >= 8 && token.Length <= 200 && token |> Seq.forall (fun c -> c > ' ' && c <= '~') then
        Some token
    else
        None

let private cut length (text: string) =
    if text.Length <= length then text
    elif Char.IsHighSurrogate text.[length - 1] then text.Substring(0, length - 1)
    else text.Substring(0, length)

let title (value: string) =
    if String.IsNullOrWhiteSpace value then "Untitled" else cut MaxTitle (value.Trim())

/// Several authors as one line, the way Readwise shows them.
let author (names: string seq) =
    match String.Join(", ", names |> Seq.filter (fun name -> not (String.IsNullOrWhiteSpace name))) with
    | "" -> None
    | joined -> Some(cut MaxAuthor joined)
