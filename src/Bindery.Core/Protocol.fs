/// The plugin protocol, as data.
///
/// This is the F# half of the argument for having an F# core: every message in
/// `docs/PLUGIN-PROTOCOL.md` is a sum or product of other messages, the terminal states
/// are genuinely alternatives rather than a status string plus a pile of maybe-fields,
/// and the compiler will not let a new event kind be forgotten at a match site.
///
/// Parsers here are total. They return `Result` and never throw, because their input is
/// written by someone else's container.
module Bindery.Core.Protocol

open System
open System.Text
open System.Text.Json
open Bindery.Core

/// The protocol version this build implements.
[<Literal>]
let ProtocolVersion = 1

// ---------------------------------------------------------------- manifest

type FieldType =
    | StringField
    | SecretField
    | TextField
    | BoolField
    | IntField
    | SelectField
    | UrlField

    member this.Wire =
        match this with
        | StringField -> "string"
        | SecretField -> "secret"
        | TextField -> "text"
        | BoolField -> "bool"
        | IntField -> "int"
        | SelectField -> "select"
        | UrlField -> "url"

    /// Whether a value of this type must never be rendered back to a browser or logged.
    member this.IsSecret = this = SecretField

module FieldType =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "string" -> Some StringField
        | "secret" -> Some SecretField
        | "text" -> Some TextField
        | "bool" -> Some BoolField
        | "int" -> Some IntField
        | "select" -> Some SelectField
        | "url" -> Some UrlField
        | _ -> None

type SelectOption = { Value: string; Label: string }

/// Whose value a config field holds (protocol 4.1).
type ConfigScope =
    /// One value for the whole installation, set by an admin.
    | InstallScope
    /// Each person's own value, never shown to anyone else.
    | UserScope

    member this.Wire =
        match this with
        | InstallScope -> "install"
        | UserScope -> "user"

module ConfigScope =
    /// Absent means install, the behaviour every plugin had before scopes existed. An
    /// unrecognized value means user: a typo must never share one person's login with
    /// everyone.
    let ofWire (value: string option) =
        match value |> Option.map (fun raw -> raw.Trim().ToLowerInvariant()) with
        | None
        | Some "install" -> InstallScope
        | Some _ -> UserScope

/// Who may use an action or see a nav entry (protocol 5 and 6).
type Access =
    | MemberAccess
    | AdminAccess

    member this.Wire =
        match this with
        | MemberAccess -> "member"
        | AdminAccess -> "admin"

    /// Whether a person with the given role may use something declared with this access.
    member this.Permits(isAdmin: bool) = isAdmin || this = MemberAccess

module Access =
    /// Absent means member. An unrecognized value means admin, so a typo fails closed.
    let ofWire (value: string option) =
        match value |> Option.map (fun raw -> raw.Trim().ToLowerInvariant()) with
        | None
        | Some "member" -> MemberAccess
        | Some _ -> AdminAccess

type ConfigField =
    { Key: string
      Label: string
      Type: FieldType
      Required: bool
      Default: string option
      Help: string option
      Placeholder: string option
      Options: SelectOption list
      Min: int option
      Max: int option
      Pattern: string option
      /// Only meaningful in a manifest's `config`; action input and account fields are
      /// already a person's own and ignore it.
      Scope: ConfigScope }

type UiMode =
    | Declarative
    | Fragment
    | Sandboxed

    member this.Wire =
        match this with
        | Declarative -> "declarative"
        | Fragment -> "fragment"
        | Sandboxed -> "sandboxed"

    /// Whether the host must reverse-proxy HTML for this plugin at all.
    member this.ServesHtml = this <> Declarative

    /// Whether what comes back is inlined into Bindery's own origin, and so must be
    /// sanitized. False for `Sandboxed`, where the document is handed to an opaque-origin
    /// iframe and holds no authority worth stripping.
    member this.RequiresSanitizing = this = Fragment

    /// Whether the host loads the plugin's document into a sandboxed frame.
    member this.RunsInFrame = this = Sandboxed

module UiMode =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "fragment" -> Some Fragment
        | "sandboxed" -> Some Sandboxed
        // The tier was specified as `iframe` before it was built. Accepting the old name
        // costs one line and keeps any manifest written against the earlier spec working.
        | "iframe" -> Some Sandboxed
        | "declarative" -> Some Declarative
        | _ -> None

type NavEntry =
    { Label: string
      Path: string
      Icon: string option
      Section: string option
      /// Visibility only. What protects a screen is `PluginUi.AdminPaths`.
      Access: Access }

type PluginUi =
    { Mode: UiMode
      Entry: string
      Nav: NavEntry list
      /// Path prefixes only an admin may reach. The host refuses everyone else before
      /// anything is forwarded.
      AdminPaths: string list }

    /// Whether a request for `path` (relative to the UI mount) falls under an admin path.
    ///
    /// The plugin will read the path after its own percent-decoding, and the host's router
    /// may already have decoded it once, so the comparison is made against every decoding
    /// of it — and is admin if *any* of them is. Backslashes read as slashes, empty and dot
    /// segments are resolved, and case is ignored. Each of those can only make a path more
    /// likely to count as admin, which is the direction a mistake here has to fail in.
    member this.IsAdminPath(path: string) =
        if List.isEmpty this.AdminPaths then
            false
        else
            let segments (value: string) =
                let query = value.IndexOfAny([| '?'; '#' |])
                let bare = if query >= 0 then value.Substring(0, query) else value

                (([], bare.Replace('\\', '/').Split('/'))
                 ||> Array.fold (fun stack segment ->
                     match segment with
                     | ""
                     | "." -> stack
                     | ".." ->
                         match stack with
                         | _ :: rest -> rest
                         | [] -> []
                     | name -> name.ToLowerInvariant() :: stack))
                |> List.rev

            let decodings =
                let rec loop (current: string) depth acc =
                    let next =
                        try
                            Uri.UnescapeDataString(current)
                        with _ ->
                            current

                    if next = current || depth >= 4 then acc else loop next (depth + 1) (next :: acc)

                loop path 0 [ path ]

            let rec under prefix candidate =
                match prefix, candidate with
                | [], _ -> true
                | p :: ps, c :: cs when p = c -> under ps cs
                | _ -> false

            let prefixes = this.AdminPaths |> List.map segments

            decodings
            |> List.exists (fun form ->
                let requested = segments form
                prefixes |> List.exists (fun prefix -> under prefix requested))

type Capabilities =
    { Probe: bool
      Update: bool
      Metadata: bool
      Cover: bool
      Cancel: bool
      /// The plugin may POST a change hint to Bindery (protocol 3.7). Opt-in: a plugin
      /// that never sets it is simply polled, which is the behaviour every plugin had
      /// before the capability existed.
      Notify: bool
      /// The plugin serves library search, holds, and loans (protocol 3.8).
      Circulation: bool
      /// The plugin adds to books another plugin downloaded (protocol 3.9).
      Supplement: bool }

    static member Default =
        { Probe = false
          Update = false
          Metadata = false
          Cover = false
          Cancel = true
          Notify = false
          Circulation = false
          Supplement = false }

type ItemAction =
    | DownloadItem
    | InertItem

type ActionOutput =
    | ListOutput of itemAction: ItemAction
    | TextOutput
    | MessageOutput

    member this.Wire =
        match this with
        | ListOutput _ -> "list"
        | TextOutput -> "text"
        | MessageOutput -> "message"

type PluginAction =
    { Name: string
      Label: string
      Description: string option
      Input: ConfigField list
      Output: ActionOutput
      Access: Access
      /// Opt-in to read-only keyword search (protocol 5).
      Search: bool }

/// Whether a library item is a copy on a shelf or a licence on a lending platform. The
/// protocol makes this explicit on every item because the two behave nothing alike: a ready
/// physical hold means a trip to a branch, a ready digital one means opening an app.
type Medium =
    | Physical
    | Digital

    member this.Wire =
        match this with
        | Physical -> "physical"
        | Digital -> "digital"

module Medium =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "physical" -> Some Physical
        | "digital" -> Some Digital
        | _ -> None

type HoldOperation =
    | CancelHold
    | SuspendHold
    | ResumeHold

    member this.Wire =
        match this with
        | CancelHold -> "cancel"
        | SuspendHold -> "suspend"
        | ResumeHold -> "resume"

module HoldOperation =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "cancel" -> Some CancelHold
        | "suspend" -> Some SuspendHold
        | "resume" -> Some ResumeHold
        | _ -> None

/// The manifest's `circulation` block (protocol 3.8): what a person fills in to connect
/// their own library account, and what the plugin can do with it.
type CirculationSpec =
    { AccountFields: ConfigField list
      Mediums: Medium list
      HoldOperations: HoldOperation list }

/// Which books a supplement adds to (protocol 3.9). Patterns are tested against the job's URL
/// and the primary's `sourceUrl`; empty means "only where a person turns it on".
type SupplementSpec =
    { Matches: string list
      /// Serves `supplement/status` and `/setup` (protocol 3.9): a book can be registered with
      /// it directly, and the host can ask what it really holds instead of guessing from `Matches`.
      Setup: bool }

type Manifest =
    { ProtocolVersion: int
      Name: string
      DisplayName: string
      Version: string
      Homepage: string option
      Description: string option
      Priority: int
      Matches: string list
      Formats: string list
      Capabilities: Capabilities
      Config: ConfigField list
      Actions: PluginAction list
      /// Present only when the plugin declares `capabilities.circulation` *and* a usable
      /// account schema. A capability with nothing to fill in is not a capability.
      Circulation: CirculationSpec option
      /// Present exactly when the plugin declares `capabilities.supplement`; the block itself
      /// is optional, so a missing one is an empty pattern list rather than no capability.
      Supplement: SupplementSpec option
      Ui: PluginUi }

    member this.SecretKeys =
        this.Config |> List.filter (fun field -> field.Type.IsSecret) |> List.map (fun field -> field.Key)

    /// Config fields an admin sets once for everybody.
    member this.InstallConfig = this.Config |> List.filter (fun field -> field.Scope = InstallScope)

    /// Config fields each person sets for themselves.
    member this.UserConfig = this.Config |> List.filter (fun field -> field.Scope = UserScope)

// ---------------------------------------------------------------- messages

type ArtifactKind =
    | BookArtifact
    | CoverArtifact

type Artifact =
    { Id: string
      Filename: string
      Format: string
      ContentType: string option
      Kind: ArtifactKind
      Primary: bool
      Bytes: int64 option
      Sha256: string option }

type BookMetadata =
    { Title: string
      Authors: string list
      Series: string option
      SeriesIndex: float option
      Summary: string option
      Language: string option
      Tags: string list
      SourceId: string option
      SourceUrl: string option
      Publisher: string option
      Chapters: int option
      Published: DateTimeOffset option
      Updated: DateTimeOffset option }

    static member Empty =
        { Title = ""
          Authors = []
          Series = None
          SeriesIndex = None
          Summary = None
          Language = None
          Tags = []
          SourceId = None
          SourceUrl = None
          Publisher = None
          Chapters = None
          Published = None
          Updated = None }

type ErrorCode =
    | UnsupportedUrl
    | NotFound
    | AuthRequired
    | RateLimited
    | NetworkError
    | ParseError
    | Cancelled
    | InternalError
    /// Circulation (protocol 3.8): the item cannot be held at all.
    | NotHoldable
    /// Circulation: the account already holds this item.
    | AlreadyHeld
    /// Circulation: the account is at the library's hold limit.
    | HoldLimit
    /// Circulation: the library has blocked the account (fines, an expired card).
    | AccountBlocked
    /// A code this build does not know. Additive changes must not break older hosts.
    | UnknownCode of code: string

    member this.Wire =
        match this with
        | UnsupportedUrl -> "unsupported_url"
        | NotFound -> "not_found"
        | AuthRequired -> "auth_required"
        | RateLimited -> "rate_limited"
        | NetworkError -> "network"
        | ParseError -> "parse"
        | Cancelled -> "cancelled"
        | InternalError -> "internal"
        | NotHoldable -> "not_holdable"
        | AlreadyHeld -> "already_held"
        | HoldLimit -> "hold_limit"
        | AccountBlocked -> "account_blocked"
        | UnknownCode value -> value

    /// The default when a plugin omits `retryable`. Unknown codes are treated as
    /// `internal`: retryable, because unrecognized failures are more often transient.
    member this.RetryableByDefault =
        match this with
        | RateLimited
        | NetworkError
        | InternalError
        | UnknownCode _ -> true
        | UnsupportedUrl
        | NotFound
        | AuthRequired
        | ParseError
        | Cancelled
        | NotHoldable
        | AlreadyHeld
        | HoldLimit
        | AccountBlocked -> false

module ErrorCode =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "unsupported_url" -> UnsupportedUrl
        | "not_found" -> NotFound
        | "auth_required" -> AuthRequired
        | "rate_limited" -> RateLimited
        | "network" -> NetworkError
        | "parse" -> ParseError
        | "cancelled" -> Cancelled
        | "internal" -> InternalError
        | "not_holdable" -> NotHoldable
        | "already_held" -> AlreadyHeld
        | "hold_limit" -> HoldLimit
        | "account_blocked" -> AccountBlocked
        | other -> UnknownCode other

type ProtocolError =
    { Code: ErrorCode
      Message: string
      Retryable: bool }

    static member Of(code: ErrorCode, message: string) =
        { Code = code; Message = message; Retryable = code.RetryableByDefault }

/// How a download ended. Three genuinely different outcomes, so three cases — not one
/// record with a status string and two sets of fields that are only sometimes populated.
type DownloadOutcome =
    | Succeeded of artifacts: Artifact list * metadata: BookMetadata
    | Unchanged
    | Failed of error: ProtocolError

/// Qualified access is required because an unqualified `Error` case would shadow
/// `Result.Error`, which every parser in this file returns.
[<RequireQualifiedAccess>]
type LogLevel =
    | Debug
    | Info
    | Warn
    | Error

    member this.Wire =
        match this with
        | LogLevel.Debug -> "debug"
        | LogLevel.Info -> "info"
        | LogLevel.Warn -> "warn"
        | LogLevel.Error -> "error"

module LogLevel =
    let ofWire (value: string) =
        match value.Trim().ToLowerInvariant() with
        | "debug" -> Some LogLevel.Debug
        | "info" -> Some LogLevel.Info
        | "warn" | "warning" -> Some LogLevel.Warn
        | "error" -> Some LogLevel.Error
        | _ -> None

/// One line of the NDJSON stream.
type PluginEvent =
    | Progress of percent: float option * message: string option
    | LogLine of level: LogLevel * message: string
    | Result of outcome: DownloadOutcome
    /// An event kind this build does not implement. The protocol requires consumers to
    /// ignore these, and making that an explicit case means "ignore" is a decision at
    /// every match site rather than a silently missing branch.
    | Unrecognized of kind: string

// ---------------------------------------------------------------- requests

type DownloadOptions =
    { Update: bool
      KnownSourceId: string option
      KnownUpdated: DateTimeOffset option
      Formats: string list }

    static member Default =
        { Update = false
          KnownSourceId = None
          KnownUpdated = None
          Formats = [] }

type DownloadRequest =
    { JobId: Guid
      Url: string
      Config: Map<string, string>
      Options: DownloadOptions }

/// The file a supplement is handed, as the host describes it after uploading it (protocol 3.9).
type SupplementBase =
    { Filename: string
      Format: string
      Bytes: int64
      Sha256: string }

type SupplementRequest =
    { JobId: Guid
      Url: string
      Config: Map<string, string>
      Options: DownloadOptions
      /// The primary plugin's name. Informational only.
      Primary: string
      /// The book's opaque id (protocol 3.9 setup), once the book exists.
      Book: string option
      Base: SupplementBase
      /// What the primary said the work is.
      Metadata: BookMetadata }

/// One of a supplement's works, as `status` and `setup` describe it (protocol 3.9). Plain,
/// single-line text from the plugin; the host escapes it like any other.
type SupplementWork =
    { Id: string
      Title: string
      Detail: string option }

/// What a supplement holds for a book, and what setting it up asks for (protocol 3.9 setup).
type SupplementStatus =
    { /// The work it adds to this book from, when the book is registered.
      Registered: SupplementWork option
      /// Works the person might mean, when it is not. Suggestions — never a match.
      Candidates: SupplementWork list
      /// Setup fields, §4 descriptors. Never secrets: these are rendered back.
      Fields: ConfigField list
      /// Current values of those fields for this book.
      Values: Map<string, string> }

/// What the host asks a supplement to do in `setup`.
type SupplementSetup =
    { Book: string
      /// An existing work to attach the book to, or None for a new work made for it.
      Work: string option
      Urls: string list
      Title: string
      Authors: string list
      Values: Map<string, string> }

type ProbeResult =
    { Supported: bool
      Confidence: float
      Reason: string option }

type ActionItem =
    { Title: string
      Url: string option
      Subtitle: string option
      Thumbnail: string option }

type ActionOutcome =
    | ItemsResult of items: ActionItem list
    | TextResult of text: string
    | MessageResult of level: LogLevel * message: string
    | ActionFailed of error: ProtocolError

// ---------------------------------------------------------------- parsing

module internal Parse =
    let field (element: JsonElement) : ConfigField option =
        match Json.tryText "key" element, Json.tryText "label" element, Json.tryText "type" element with
        | Some key, Some label, Some rawType ->
            FieldType.ofWire rawType
            |> Option.map (fun fieldType ->
                { Key = key
                  Label = label
                  Type = fieldType
                  Required = Json.boolOr false "required" element
                  // A default on a secret is a protocol violation; drop it rather than
                  // let it become a prefilled password in a form.
                  Default = (if fieldType.IsSecret then None else Json.tryString "default" element)
                  Help = Json.tryText "help" element
                  Placeholder = Json.tryString "placeholder" element
                  Options =
                    Json.items "options" element
                    |> List.choose (fun option ->
                        // An empty value is a real choice — "None" — so it is read as a
                        // string, not as text that blank would make absent.
                        Json.tryString "value" option
                        |> Option.map (fun value ->
                            { Value = value
                              Label = Json.stringOr (if value = "" then "None" else value) "label" option }))
                  Min = Json.tryInt "min" element
                  Max = Json.tryInt "max" element
                  Pattern = Json.tryText "pattern" element
                  Scope = ConfigScope.ofWire (Json.tryText "scope" element) })
        | _ -> None

    let capabilities (element: JsonElement) =
        match Json.tryProp "capabilities" element with
        | None -> Capabilities.Default
        | Some caps ->
            { Probe = Json.boolOr false "probe" caps
              Update = Json.boolOr false "update" caps
              Metadata = Json.boolOr false "metadata" caps
              Cover = Json.boolOr false "cover" caps
              Cancel = Json.boolOr true "cancel" caps
              Notify = Json.boolOr false "notify" caps
              Circulation = Json.boolOr false "circulation" caps
              Supplement = Json.boolOr false "supplement" caps }

    let circulation (caps: Capabilities) (element: JsonElement) : CirculationSpec option =
        if not caps.Circulation then
            None
        else
            match Json.tryProp "circulation" element with
            | None -> None
            | Some block ->
                match Json.items "accountFields" block |> List.choose field with
                | [] -> None
                | fields ->
                    let mediums =
                        match Json.strings "mediums" block |> List.choose Medium.ofWire |> List.distinct with
                        | [] -> [ Physical; Digital ]
                        | declared -> declared

                    let operations =
                        match Json.tryProp "holdOperations" block with
                        | None -> [ CancelHold ]
                        | Some _ -> Json.strings "holdOperations" block |> List.choose HoldOperation.ofWire |> List.distinct

                    Some
                        { AccountFields = fields
                          Mediums = mediums
                          HoldOperations = operations }

    let supplement (caps: Capabilities) (element: JsonElement) : SupplementSpec option =
        if not caps.Supplement then
            None
        else
            match Json.tryProp "supplement" element with
            | None -> Some { Matches = []; Setup = false }
            | Some block ->
                Some
                    { Matches = Json.strings "matches" block
                      Setup = Json.boolOr false "setup" block }

    /// A UI path is only accepted if it is rooted and cannot climb out of the plugin's
    /// mount point. A bad one is dropped rather than corrected.
    let private uiPath (value: string) =
        if value.StartsWith "/"
           && not (value.StartsWith "//")
           && not (value.Contains "..")
           && not (value.Contains "\\")
        then Some value
        else None

    let ui (element: JsonElement) =
        match Json.tryProp "ui" element with
        | None ->
            { Mode = Declarative
              Entry = "/"
              Nav = []
              AdminPaths = [] }
        | Some ui ->
            { Mode = Json.tryText "mode" ui |> Option.bind UiMode.ofWire |> Option.defaultValue Declarative
              Entry = Json.tryText "entry" ui |> Option.bind uiPath |> Option.defaultValue "/"
              Nav =
                Json.items "nav" ui
                |> List.choose (fun entry ->
                    match Json.tryText "label" entry, Json.tryText "path" entry with
                    | Some label, Some path when (uiPath path).IsSome ->
                        Some
                            { Label = label
                              Path = path
                              Icon = Json.tryText "icon" entry
                              Section = Json.tryText "section" entry
                              Access = Access.ofWire (Json.tryText "access" entry) }
                    | _ -> None)
              // Not run through `uiPath`: dropping a malformed prefix would quietly *narrow*
              // what is protected. `IsAdminPath` normalizes both sides instead, so a sloppy
              // prefix still protects what it plainly meant to.
              AdminPaths = Json.strings "adminPaths" ui }

    let action (element: JsonElement) : PluginAction option =
        match Json.tryText "name" element, Json.tryText "label" element with
        | Some name, Some label ->
            let output =
                match Json.tryProp "output" element with
                | None -> Some MessageOutput
                | Some output ->
                    match Json.tryText "kind" output with
                    | Some "list" ->
                        Some(
                            ListOutput(
                                if Json.stringOr "none" "itemAction" output = "download" then
                                    DownloadItem
                                else
                                    InertItem))
                    | Some "text" -> Some TextOutput
                    | Some "message" -> Some MessageOutput
                    | _ -> None

            output
            |> Option.map (fun output ->
                { Name = name
                  Label = label
                  Description = Json.tryText "description" element
                  Input = Json.items "input" element |> List.choose field
                  Output = output
                  Access = Access.ofWire (Json.tryText "access" element)
                  Search = Json.tryProp "search" element |> Option.exists (fun flag -> flag.ValueKind = JsonValueKind.True) })
        | _ -> None

    let artifact (element: JsonElement) : Artifact option =
        match Json.tryText "id" element, Json.tryText "filename" element, Json.tryText "format" element with
        | Some id, Some filename, Some format ->
            Some
                { Id = id
                  Filename = filename
                  Format = format.ToLowerInvariant()
                  ContentType = Json.tryText "contentType" element
                  Kind = (if Json.stringOr "book" "kind" element = "cover" then CoverArtifact else BookArtifact)
                  Primary = Json.boolOr false "primary" element
                  Bytes = Json.tryLong "bytes" element
                  Sha256 = Json.tryText "sha256" element |> Option.map (fun value -> value.ToLowerInvariant()) }
        | _ -> None

    let metadata (element: JsonElement) : Result<BookMetadata, string> =
        match Json.tryText "title" element with
        | None -> Error "result metadata is missing a title"
        | Some title ->
            Ok
                { Title = title
                  Authors = Json.strings "authors" element
                  Series = Json.tryText "series" element
                  SeriesIndex = Json.tryFloat "seriesIndex" element
                  Summary = Json.tryText "summary" element
                  Language = Json.tryText "language" element
                  Tags = Json.strings "tags" element |> List.distinct
                  SourceId = Json.tryText "sourceId" element
                  SourceUrl = Json.tryText "sourceUrl" element
                  Publisher = Json.tryText "publisher" element
                  Chapters = Json.tryInt "chapters" element
                  Published = Json.tryTimestamp "published" element
                  Updated = Json.tryTimestamp "updated" element }

    let error (element: JsonElement) : ProtocolError =
        match Json.tryProp "error" element with
        | None -> ProtocolError.Of(InternalError, "plugin reported an error without describing it")
        | Some err ->
            let code = Json.tryText "code" err |> Option.map ErrorCode.ofWire |> Option.defaultValue InternalError

            { Code = code
              Message = Json.stringOr "the plugin gave no reason" "message" err
              Retryable = Json.tryBool "retryable" err |> Option.defaultValue code.RetryableByDefault }

module Manifest =
    /// Names go into URLs, config keys, and file paths, so the constraint is enforced
    /// rather than assumed.
    let private namePattern =
        Text.RegularExpressions.Regex(@"^[a-z0-9][a-z0-9-]{0,31}$", Text.RegularExpressions.RegexOptions.Compiled)

    let isValidName (name: string) = namePattern.IsMatch name

    let parseElement (element: JsonElement) : Result<Manifest, string> =
        match Json.tryInt "protocolVersion" element with
        | None -> Error "manifest is missing 'protocolVersion'"
        | Some version when version <> ProtocolVersion ->
            Error(sprintf "manifest declares protocolVersion %d; this build implements %d" version ProtocolVersion)
        | Some version ->
            match Json.tryText "name" element with
            | None -> Error "manifest is missing 'name'"
            | Some name when not (isValidName name) ->
                Error(sprintf "manifest name %s must match ^[a-z0-9][a-z0-9-]{0,31}$" name)
            | Some name ->
                match Json.tryText "version" element with
                | None -> Error "manifest is missing 'version'"
                | Some pluginVersion ->
                    let capabilities = Parse.capabilities element
                    let actions = Json.items "actions" element |> List.choose Parse.action

                    let invalidSearch action =
                        action.Search
                        && (action.Output <> ListOutput DownloadItem
                            || match action.Input with
                               | [ field ] -> field.Key <> "q" || field.Type <> StringField || not field.Required
                               | _ -> true)

                    if actions |> List.exists invalidSearch then
                        Error "search actions require one required string input 'q' and a downloadable list output"
                    else
                        Ok
                            { ProtocolVersion = version
                              Name = name
                              DisplayName = Json.stringOr name "displayName" element
                              Version = pluginVersion
                              Homepage = Json.tryText "homepage" element
                              Description = Json.tryText "description" element
                              Priority = Json.intOr 0 "priority" element
                              Matches = Json.strings "matches" element
                              Formats =
                                (match Json.strings "formats" element with
                                 | [] -> [ "epub" ]
                                 | formats -> formats |> List.map (fun f -> f.ToLowerInvariant()))
                              Capabilities = capabilities
                              Config = Json.items "config" element |> List.choose Parse.field
                              Actions = actions
                              Circulation = Parse.circulation capabilities element
                              Supplement = Parse.supplement capabilities element
                              Ui = Parse.ui element }

    let parse (text: string) : Result<Manifest, string> =
        Json.parse text |> Result.bind parseElement

module Event =
    let parseElement (element: JsonElement) : Result<PluginEvent, string> =
        match Json.tryText "event" element with
        | None -> Error "NDJSON line has no 'event' member"
        | Some "progress" ->
            let percent =
                Json.tryFloat "percent" element
                |> Option.map (fun value -> Math.Clamp(value, 0.0, 100.0))

            Ok(Progress(percent, Json.tryText "message" element))
        | Some "log" ->
            let level = Json.tryText "level" element |> Option.bind LogLevel.ofWire |> Option.defaultValue LogLevel.Info
            Ok(LogLine(level, Json.stringOr "" "message" element))
        | Some "result" ->
            match Json.tryText "status" element with
            | Some "unchanged" -> Ok(Result Unchanged)
            | Some "error" -> Ok(Result(Failed(Parse.error element)))
            | Some "ok" ->
                let artifacts = Json.items "artifacts" element |> List.choose Parse.artifact

                if artifacts.IsEmpty then
                    Error "an 'ok' result carries at least one artifact"
                elif artifacts |> List.filter (fun a -> a.Primary) |> List.length <> 1 then
                    Error "an 'ok' result carries exactly one primary artifact"
                elif artifacts |> List.map (fun a -> a.Id) |> List.distinct |> List.length <> artifacts.Length then
                    Error "artifact ids must be unique within a job"
                else
                    match Json.tryProp "metadata" element with
                    | None -> Error "an 'ok' result carries metadata"
                    | Some metadata ->
                        Parse.metadata metadata
                        |> Result.map (fun metadata -> Result(Succeeded(artifacts, metadata)))
            | Some other -> Error(sprintf "unknown result status '%s'" other)
            | None -> Error "result event has no 'status'"
        | Some other -> Ok(Unrecognized other)

    let parse (line: string) : Result<PluginEvent, string> =
        Json.parse line |> Result.bind parseElement

module Probe =
    let parse (text: string) : Result<ProbeResult, string> =
        Json.parse text
        |> Result.bind (fun element ->
            match Json.tryBool "supported" element with
            | None -> Error "probe response is missing 'supported'"
            | Some supported ->
                Ok
                    { Supported = supported
                      Confidence =
                        Json.tryFloat "confidence" element
                        |> Option.map (fun value -> Math.Clamp(value, 0.0, 1.0))
                        |> Option.defaultValue (if supported then 1.0 else 0.0)
                      Reason = Json.tryText "reason" element })

/// Setup replies (protocol 3.9). Lenient like the rest: a malformed candidate or field is
/// dropped and text is collapsed to one line and capped, so nothing a plugin sends can break
/// the page — but a field typed `secret` is dropped outright, because these are rendered back.
module Setup =
    let private maxCandidates = 10

    let private line (limit: int) (value: string) =
        let collapsed = String.Join(" ", value.Split((null: char[]), StringSplitOptions.RemoveEmptyEntries))
        if collapsed.Length > limit then collapsed.Substring(0, limit) else collapsed

    let work (element: JsonElement) : SupplementWork option =
        match Json.tryText "id" element with
        | Some id when id.Length <= 128 ->
            Some
                { Id = id
                  Title = Json.tryText "title" element |> Option.map (line 200) |> Option.defaultValue id
                  Detail = Json.tryText "detail" element |> Option.map (line 200) |> Option.filter (fun d -> d <> "") }
        | _ -> None

    let private values (element: JsonElement) =
        match Json.tryProp "values" element with
        | Some block when block.ValueKind = JsonValueKind.Object ->
            block.EnumerateObject()
            |> Seq.choose (fun prop ->
                match prop.Value.ValueKind with
                | JsonValueKind.String -> Some(prop.Name, prop.Value.GetString())
                | JsonValueKind.Number | JsonValueKind.True | JsonValueKind.False -> Some(prop.Name, prop.Value.GetRawText())
                | _ -> None)
            |> Map.ofSeq
        | _ -> Map.empty

    let parseStatus (text: string) : Result<SupplementStatus, string> =
        Json.parse text
        |> Result.bind (fun element ->
            let fields =
                Json.items "fields" element
                |> List.choose Parse.field
                |> List.filter (fun field -> not field.Type.IsSecret)

            let status registered candidates =
                { Registered = registered
                  Candidates = candidates
                  Fields = fields
                  Values = values element }

            match Json.tryBool "registered" element with
            | None -> Error "status response is missing 'registered'"
            | Some true ->
                match Json.tryProp "work" element |> Option.bind work with
                | Some found -> Ok(status (Some found) [])
                | None -> Error "a registered book needs a 'work' with an 'id'"
            | Some false ->
                Json.items "candidates" element
                |> List.choose work
                |> List.distinctBy (fun candidate -> candidate.Id)
                |> List.truncate maxCandidates
                |> status None
                |> Ok)

    /// The work a successful `setup` names, when it says.
    let parseSetup (text: string) : Result<SupplementWork option, string> =
        Json.parse text
        |> Result.bind (fun element ->
            match Json.tryBool "registered" element with
            | Some true -> Ok(Json.tryProp "work" element |> Option.bind work)
            | _ -> Error "setup response did not say 'registered': true")

    /// The plugin's own reason for refusing a setup, from the §7 envelope, when it gave one.
    let refusal (text: string) : string option =
        match Json.parse text with
        | Ok element when (Json.tryProp "error" element).IsSome -> Some(line 300 (Parse.error element).Message)
        | _ -> None

module Action =
    let parse (text: string) : Result<ActionOutcome, string> =
        Json.parse text
        |> Result.bind (fun element ->
            match Json.stringOr "ok" "status" element with
            | "error" -> Ok(ActionFailed(Parse.error element))
            | _ ->
                match Json.tryProp "output" element with
                | None -> Error "action response is missing 'output'"
                | Some output ->
                    match Json.tryText "kind" output with
                    | Some "list" ->
                        Json.items "items" output
                        |> List.choose (fun item ->
                            Json.tryText "title" item
                            |> Option.map (fun title ->
                                { Title = title
                                  Url = Json.tryText "url" item
                                  Subtitle = Json.tryText "subtitle" item
                                  Thumbnail = Json.tryText "thumbnail" item }))
                        |> ItemsResult
                        |> Ok
                    | Some "text" -> Ok(TextResult(Json.stringOr "" "text" output))
                    | Some "message" ->
                        let level = Json.tryText "level" output |> Option.bind LogLevel.ofWire |> Option.defaultValue LogLevel.Info
                        Ok(MessageResult(level, Json.stringOr "" "message" output))
                    | Some other -> Error(sprintf "unknown action output kind '%s'" other)
                    | None -> Error "action output is missing 'kind'")

// ---------------------------------------------------------------- writing

module Request =
    let private write (build: Utf8JsonWriter -> unit) =
        use stream = new IO.MemoryStream()
        use writer = new Utf8JsonWriter(stream)
        build writer
        writer.Flush()
        Encoding.UTF8.GetString(stream.ToArray())

    let download (request: DownloadRequest) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("jobId", request.JobId.ToString "D")
            writer.WriteString("url", request.Url)

            writer.WriteStartObject "config"

            for KeyValue(key, value) in request.Config do
                writer.WriteString(key, value)

            writer.WriteEndObject()

            writer.WriteStartObject "options"
            writer.WriteBoolean("update", request.Options.Update)
            Json.writeOptString writer "knownSourceId" request.Options.KnownSourceId
            Json.writeOptTimestamp writer "knownUpdated" request.Options.KnownUpdated
            Json.writeStringArray writer "formats" request.Options.Formats
            writer.WriteEndObject()

            writer.WriteEndObject())

    let private writeMetadata (writer: Utf8JsonWriter) (metadata: BookMetadata) =
        writer.WriteStartObject "metadata"
        writer.WriteString("title", metadata.Title)
        Json.writeStringArray writer "authors" metadata.Authors
        Json.writeOptString writer "series" metadata.Series
        Json.writeOptFloat writer "seriesIndex" metadata.SeriesIndex
        Json.writeOptString writer "summary" metadata.Summary
        Json.writeOptString writer "language" metadata.Language
        Json.writeStringArray writer "tags" metadata.Tags
        Json.writeOptString writer "sourceId" metadata.SourceId
        Json.writeOptString writer "sourceUrl" metadata.SourceUrl
        Json.writeOptString writer "publisher" metadata.Publisher
        Json.writeOptInt writer "chapters" metadata.Chapters
        Json.writeOptTimestamp writer "published" metadata.Published
        Json.writeOptTimestamp writer "updated" metadata.Updated
        writer.WriteEndObject()

    let supplement (request: SupplementRequest) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("jobId", request.JobId.ToString "D")
            writer.WriteString("url", request.Url)

            writer.WriteStartObject "config"

            for KeyValue(key, value) in request.Config do
                writer.WriteString(key, value)

            writer.WriteEndObject()

            writer.WriteStartObject "options"
            writer.WriteBoolean("update", request.Options.Update)
            Json.writeOptString writer "knownSourceId" request.Options.KnownSourceId
            Json.writeOptTimestamp writer "knownUpdated" request.Options.KnownUpdated
            Json.writeStringArray writer "formats" request.Options.Formats
            writer.WriteEndObject()

            writer.WriteString("primary", request.Primary)
            Json.writeOptString writer "book" request.Book

            writer.WriteStartObject "base"
            writer.WriteString("filename", request.Base.Filename)
            writer.WriteString("format", request.Base.Format)
            writer.WriteNumber("bytes", request.Base.Bytes)
            writer.WriteString("sha256", request.Base.Sha256)
            writer.WriteEndObject()

            writeMetadata writer request.Metadata
            writer.WriteEndObject())

    let supplementStatus (book: string) (urls: string list) (title: string) (authors: string list) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("book", book)
            Json.writeStringArray writer "urls" urls
            writer.WriteString("title", title)
            Json.writeStringArray writer "authors" authors
            writer.WriteEndObject())

    let supplementSetup (setup: SupplementSetup) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("book", setup.Book)

            match setup.Work with
            | Some work -> writer.WriteString("work", work)
            | None -> writer.WriteNull "work"

            Json.writeStringArray writer "urls" setup.Urls
            writer.WriteString("title", setup.Title)
            Json.writeStringArray writer "authors" setup.Authors
            writer.WriteStartObject "values"

            for KeyValue(key, value) in setup.Values do
                writer.WriteString(key, value)

            writer.WriteEndObject()
            writer.WriteEndObject())

    let probe (url: string) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("url", url)
            writer.WriteEndObject())

    let action (name: string) (input: Map<string, string>) (config: Map<string, string>) : string =
        write (fun writer ->
            writer.WriteStartObject()
            writer.WriteString("action", name)

            writer.WriteStartObject "input"

            for KeyValue(key, value) in input do
                writer.WriteString(key, value)

            writer.WriteEndObject()

            writer.WriteStartObject "config"

            for KeyValue(key, value) in config do
                writer.WriteString(key, value)

            writer.WriteEndObject()
            writer.WriteEndObject())

// ---------------------------------------------------------------- supplements

/// The rules for laying a supplement's answer over the primary's (protocol 3.9).
module Supplement =
    /// A supplement's metadata over the primary's, member by member: whatever the supplement
    /// states wins, whatever it leaves out is kept. Except identity. `sourceId` and
    /// `sourceUrl` are what make updates and duplicate detection work, and they belong to
    /// the source the book is fetched from; a supplement that could change them could move
    /// a book onto another work, or make the next update miss it.
    let overlay (primary: BookMetadata) (supplement: BookMetadata) : BookMetadata =
        let pick (theirs: 'a option) (ours: 'a option) = match theirs with Some _ -> theirs | None -> ours
        let pickList (theirs: 'a list) (ours: 'a list) = if List.isEmpty theirs then ours else theirs

        { Title = (if String.IsNullOrWhiteSpace supplement.Title then primary.Title else supplement.Title)
          Authors = pickList supplement.Authors primary.Authors
          Series = pick supplement.Series primary.Series
          SeriesIndex = pick supplement.SeriesIndex primary.SeriesIndex
          Summary = pick supplement.Summary primary.Summary
          Language = pick supplement.Language primary.Language
          Tags = pickList supplement.Tags primary.Tags
          SourceId = primary.SourceId
          SourceUrl = primary.SourceUrl
          Publisher = pick supplement.Publisher primary.Publisher
          Chapters = pick supplement.Chapters primary.Chapters
          Published = pick supplement.Published primary.Published
          Updated = pick supplement.Updated primary.Updated }
