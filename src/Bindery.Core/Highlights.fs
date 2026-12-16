/// What a highlight may contain, and which of two versions of one is kept.
///
/// The rules of docs/CLIENT-API.md §5 that are about the data itself. Finding the passage in
/// a book is each reader's job (§5.2): only it has the text laid out.
module Bindery.Core.Highlights

open System

/// The colours every client can show. The first is what an unstated one means.
let colors = [ "yellow"; "green"; "blue"; "pink"; "purple" ]

let defaultColor = List.head colors

[<Literal>]
let MaxText = 8191

[<Literal>]
let MaxNote = 8191

/// Characters of surrounding text kept on each side.
[<Literal>]
let ContextLength = 64

[<Literal>]
let MaxChapter = 300

/// The words of a highlight: everything about it but its place and its times.
type Passage =
    { Text: string
      Note: string option
      Color: string
      Before: string option
      After: string option
      Chapter: string option }

let private present (value: string option) =
    value |> Option.filter (fun text -> not (String.IsNullOrWhiteSpace text))

/// Never cut between the two halves of a surrogate pair: half a character is not text.
let private keepStart length (text: string) =
    if text.Length <= length then text
    elif Char.IsHighSurrogate text.[length - 1] then text.Substring(0, length - 1)
    else text.Substring(0, length)

let private keepEnd length (text: string) =
    if text.Length <= length then text
    else
        let start = text.Length - length
        if Char.IsLowSurrogate text.[start] then text.Substring(start + 1) else text.Substring start

/// The passage as it is stored, or why it cannot be. What is only a hint (the surroundings,
/// the chapter's title) is trimmed to fit; what the person chose or wrote never is.
let tidy (passage: Passage) : Result<Passage, string> =
    let note = present passage.Note
    let color = if String.IsNullOrEmpty passage.Color then defaultColor else passage.Color

    if String.IsNullOrWhiteSpace passage.Text then
        Error "A highlight needs the text it marks."
    elif passage.Text.Length > MaxText then
        Error $"The highlighted text is longer than {MaxText} characters."
    elif (note |> Option.exists (fun text -> text.Length > MaxNote)) then
        Error $"The note is longer than {MaxNote} characters."
    elif not (List.contains color colors) then
        Error("The color must be one of: " + String.Join(", ", colors) + ".")
    else
        Ok
            { Text = passage.Text
              Note = note
              Color = color
              Before = present passage.Before |> Option.map (keepEnd ContextLength)
              After = present passage.After |> Option.map (keepStart ContextLength)
              Chapter = present passage.Chapter |> Option.map (fun title -> keepStart MaxChapter (title.Trim())) }

/// Whether replacing one version of a highlight with another loses something its owner
/// wrote or chose to mark. A new color, or a note where there was none, loses nothing.
let losesWords (text: string) (note: string option) (nextText: string) (nextNote: string option) =
    text <> nextText || (Option.isSome note && note <> nextNote)

/// What to do with an incoming version of a highlight that is already stored.
[<RequireQualifiedAccess>]
type Verdict =
    | Store
    /// The same change again, such as a retry after a timeout.
    | AlreadyStored
    | Superseded

/// The newest change wins, whether it is an edit or a deletion. When two different changes
/// claim the same instant, the one that arrived first stands, so every device agrees.
let decide (storedAt: DateTimeOffset) (incomingAt: DateTimeOffset) (same: bool) =
    if same && incomingAt <= storedAt then Verdict.AlreadyStored
    elif incomingAt > storedAt then Verdict.Store
    else Verdict.Superseded
