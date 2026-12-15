module Bindery.Core.Tests.HighlightTests

open System
open Xunit
open Bindery.Core.Highlights

let private passage =
    { Text = "It was a bright cold day"
      Note = None
      Color = "yellow"
      Before = None
      After = None
      Chapter = None }

let private tidied value =
    match tidy value with
    | Ok result -> result
    | Error problem -> failwith problem

[<Fact>]
let ``an unstated colour is yellow and an unknown one is refused`` () =
    Assert.Equal("yellow", (tidied { passage with Color = "" }).Color)
    Assert.True(Result.isError (tidy { passage with Color = "mauve" }))

[<Fact>]
let ``text is required and nothing the person chose is cut short`` () =
    Assert.True(Result.isError (tidy { passage with Text = " \n " }))
    Assert.True(Result.isError (tidy { passage with Text = String('a', MaxText + 1) }))
    Assert.True(Result.isError (tidy { passage with Note = Some(String('a', MaxNote + 1)) }))
    Assert.Equal(MaxText, (tidied { passage with Text = String('a', MaxText) }).Text.Length)

[<Fact>]
let ``surroundings keep the side nearest the passage`` () =
    let result =
        tidied
            { passage with
                Before = Some(String('x', 100) + "near")
                After = Some("near" + String('x', 100)) }

    Assert.EndsWith("near", result.Before.Value)
    Assert.StartsWith("near", result.After.Value)
    Assert.Equal(ContextLength, result.Before.Value.Length)
    Assert.Equal(ContextLength, result.After.Value.Length)

[<Fact>]
let ``trimming never leaves half a character`` () =
    let emoji = String.replicate 60 "📖"
    let result = tidied { passage with Before = Some("a" + emoji + "b"); After = Some("a" + emoji) }

    Assert.False(Char.IsLowSurrogate result.Before.Value.[0])
    Assert.False(Char.IsHighSurrogate(Seq.last result.After.Value))

[<Fact>]
let ``a blank note is no note`` () =
    Assert.Equal(None, (tidied { passage with Note = Some "  " }).Note)

[<Fact>]
let ``the newest change wins and a retry changes nothing`` () =
    let at = DateTimeOffset(2026, 12, 14, 12, 0, 0, TimeSpan.Zero)

    Assert.Equal(Verdict.Store, decide at (at.AddSeconds 1.0) false)
    Assert.Equal(Verdict.Superseded, decide at (at.AddSeconds -1.0) false)
    Assert.Equal(Verdict.AlreadyStored, decide at at true)
    Assert.Equal(Verdict.Superseded, decide at at false)

[<Fact>]
let ``only replaced words are a loss`` () =
    Assert.False(losesWords "a" None "a" (Some "note"))
    Assert.False(losesWords "a" (Some "note") "a" (Some "note"))
    Assert.True(losesWords "a" (Some "note") "a" None)
    Assert.True(losesWords "a" (Some "note") "a" (Some "other"))
    Assert.True(losesWords "a" None "b" None)
