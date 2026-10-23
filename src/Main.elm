module Main exposing
    ( LayoutMode(..)
    , Model
    , Msg(..)
    , init
    , main
    , previewDelay
    , update
    )

import Array
import Browser
import Browser.Dom
import Browser.Events
import Decoders exposing (..)
import Editor
import FileTree
import Find
import Frontmatter
import Html exposing (..)
import Html.Attributes exposing (..)
import Html.Events exposing (..)
import Html.Keyed
import Html.Lazy
import Icon
import Json.Decode as D
import Json.Encode as E
import Markdown
import Palette
import Ports
import Preferences exposing (Picker(..), Preferences)
import Preview
import PreviewSync exposing (SyncPoint, syncAnchors)
import Settings exposing (RebindTarget(..))
import Splits exposing (DragState, DragTarget(..))
import Process
import Task
import TextBuffer exposing (Cursor)
import Tooltip
import Types exposing (..)
import VirtualEditor
import Yaml


type LayoutMode
    = EditorOnly
    | Split
    | PreviewOnly


layoutName : LayoutMode -> String
layoutName mode =
    case mode of
        EditorOnly ->
            "editor"

        Split ->
            "split"

        PreviewOnly ->
            "preview"


layoutFromString : String -> LayoutMode
layoutFromString name =
    case name of
        "editor" ->
            EditorOnly

        "preview" ->
            PreviewOnly

        _ ->
            Split


nextLayout : LayoutMode -> LayoutMode
nextLayout mode =
    case mode of
        EditorOnly ->
            Split

        Split ->
            PreviewOnly

        PreviewOnly ->
            EditorOnly

type alias Model =
    { fileTree : FileTree.Model
    , editor : Editor.Model
    , previewHtml : List (List (Html Msg))
    , parseCache : Markdown.Cache Msg
    , parseProgress : Maybe (Markdown.Progress Msg)
    , framePainted : Bool -- a frame has painted since the last background step
    , frontmatter : Maybe Yaml.Value
    , debounceGeneration : Int
    , recoveryGeneration : Int
    , navigationBusy : Bool
    , treeRead : Maybe FilePath -- the document the tree asked for and has not received
    , treeBurst : Bool -- the tree has already opened a document for this run of moves
    , pendingExport : Maybe String
    , savingContent : Maybe String
    , reloadGeneration : Int
    , pendingReload : Maybe { id : Int, path : FilePath, editGeneration : Int }
    , preferences : Preferences
    , layoutMode : LayoutMode
    , layoutCycleKey : KeyBinding
    , previewFindCount : ( Int, Int )
    , settingsOpen : Bool
    , settingsFocus : Int
    , expandedPicker : Maybe Picker
    , pickerFilter : String
    , sidebarFraction : Float
    , editorFraction : Float
    , drag : Maybe DragState
    , windowWidth : Float
    , outline : List Markdown.OutlineEntry
    , leftSidebarVisible : Bool
    , sidebarFocused : Bool
    , rightSidebarVisible : Bool
    , rightSidebarFraction : Float
    , outlineMaxLevel : Int
    , leftToggleKey : KeyBinding
    , rightToggleKey : KeyBinding
    , rebinding : Maybe RebindTarget
    , errorMessage : Maybe String
    , closeAfterSave : Bool
    , find : Find.Model
    , palette : Palette.Model
    , focusNextOpen : Bool
    , pendingSearchQuery : String
    , pendingSearchLine : Maybe Int
    , revealNextOpen : Bool -- the next file to open was chosen with "open and reveal"

    -- recently opened files, newest first, with a cursor for back/forward
    , history : List FilePath
    , historyPos : Int
    , navigating : Bool -- this open came from the history, so do not record it
    , counts : Counts
    , countsScan : Maybe CountsScan

    -- the (source line, anchor id) pairs the preview's scroll is mapped
    -- through, and the measured pair the editor is currently between
    , headingAnchors : List ( Int, String )
    , syncPoints : List SyncPoint
    }


type alias Counts =
    { words : Int, characters : Int, lines : Int }


{-| A word count that walks the editor's lines a few thousand at a time.
`String.words` over a whole large document allocates a list of every token,
which is far too much to do in one frame while opening a file.
-}
type alias CountsScan =
    { index : Int
    , words : Int
    }


type Msg
    = FileTreeMsg FileTree.Msg
    | EditorMsg Editor.Msg
    | FromElectron D.Value
    | MetricsMeasured D.Value
    | KeyDown String Bool Bool Bool Bool
    | DebouncedParse Int
    | ParseStep Int
    | Frame
    | TreeOpenDue FilePath
    | CountsStep Int
    | RecoveryDraftDue Int
    | ToggleSettings
    | SetLayoutMode LayoutMode
    | CycleLayout
    | SetPreference (Preferences -> Preferences)
    | SetSoftWrap Bool
    | ExpandPicker (Maybe Picker)
    | PickerFilterChanged String
    | CloseSettings
    | SettingsKeyDown String
    | SettingsFocused Int
    | DividerMouseDown DragTarget Float
    | DividerMouseMove Float
    | DividerMouseUp
    | DividerDoubleClick DragTarget
    | WindowResized Int Int
    | ToggleLeftSidebar
    | ToggleRightSidebar
    | SetOutlineMaxLevel Int
    | ScrollToHeading String
    | StartRebind RebindTarget
    | DismissError
    | OpenFind Bool
    | FindMsg Find.Msg
    | PaletteMsg Palette.Msg
    | NavigateHistory Int
    | SyncPointsMeasured (List SyncPoint)
    | NoOp


defaultOutlineMaxLevel : Int
defaultOutlineMaxLevel =
    3


outlineMinLevel : Int
outlineMinLevel =
    1


outlineMaxLevelLimit : Int
outlineMaxLevelLimit =
    6


defaultLeftToggleKey : KeyBinding
defaultLeftToggleKey =
    { key = "1", meta = True, ctrl = False, shift = False, alt = False }


defaultRightToggleKey : KeyBinding
defaultRightToggleKey =
    { key = "3", meta = True, ctrl = False, shift = False, alt = False }


defaultWindowWidth : Float
defaultWindowWidth =
    1400


focusSilently : String -> Cmd Msg
focusSilently elementId =
    ignoreResult (Browser.Dom.focus elementId)


{-| The settings dropdown's messages are handled here, as the state they change
is still on this model.
-}
settingsMsg : Settings.Msg -> Msg
settingsMsg msg =
    case msg of
        Settings.SetPreference change ->
            SetPreference change

        Settings.SetSoftWrap enabled ->
            SetSoftWrap enabled

        Settings.ExpandPicker picker ->
            ExpandPicker picker

        Settings.PickerFilterChanged text ->
            PickerFilterChanged text

        Settings.CloseSettings ->
            CloseSettings

        Settings.SettingsKeyDown key ->
            SettingsKeyDown key

        Settings.SettingsFocused idx ->
            SettingsFocused idx

        Settings.SetOutlineMaxLevel level ->
            SetOutlineMaxLevel level

        Settings.StartRebind target ->
            StartRebind target

        Settings.NoOp ->
            NoOp


init : D.Value -> ( Model, Cmd Msg )
init flagsValue =
    let
        flag name decoder default =
            D.decodeValue (D.field name decoder) flagsValue
                |> Result.withDefault default

        preferences =
            Preferences.decode flagsValue
    in
    ( { fileTree = FileTree.init
      , editor = Editor.update (Editor.SetSoftWrap preferences.softWrap) Editor.init
      , previewHtml = []
      , parseCache = Markdown.emptyCache
      , parseProgress = Nothing
      , framePainted = False
      , frontmatter = Nothing
      , debounceGeneration = 0
      , recoveryGeneration = 0
      , navigationBusy = False
      , treeRead = Nothing
      , treeBurst = False
      , pendingExport = Nothing
      , savingContent = Nothing
      , reloadGeneration = 0
      , pendingReload = Nothing
      , preferences = preferences
      , layoutMode = layoutFromString (flag "layoutMode" D.string "split")
      , layoutCycleKey = flag "layoutCycleKey" keyBindingDecoder { key = "2", meta = True, ctrl = False, shift = False, alt = False }
      , previewFindCount = ( 0, 0 )
      , settingsOpen = False
      , settingsFocus = 0
      , expandedPicker = Nothing
      , pickerFilter = ""
      , sidebarFraction = flag "sidebarFraction" D.float Splits.defaultSidebarFraction
      , editorFraction = flag "editorFraction" D.float Splits.defaultEditorFraction
      , drag = Nothing
      , windowWidth = flag "windowWidth" D.float defaultWindowWidth
      , outline = []
      , leftSidebarVisible = flag "leftSidebarVisible" D.bool True
      , sidebarFocused = False
      , rightSidebarVisible = flag "rightSidebarVisible" D.bool False
      , rightSidebarFraction = flag "rightSidebarFraction" D.float Splits.defaultRightSidebarFraction
      , outlineMaxLevel =
            flag "outlineMaxLevel" D.int defaultOutlineMaxLevel
                |> clamp outlineMinLevel outlineMaxLevelLimit
      , leftToggleKey = flag "leftToggleKey" keyBindingDecoder defaultLeftToggleKey
      , rightToggleKey = flag "rightToggleKey" keyBindingDecoder defaultRightToggleKey
      , rebinding = Nothing
      , errorMessage = Nothing
      , closeAfterSave = False
      , find = Find.init
      , palette = Palette.init
      , focusNextOpen = False
      , pendingSearchQuery = ""
      , pendingSearchLine = Nothing
      , revealNextOpen = False
      , history = []
      , historyPos = 0
      , navigating = False
      , counts = emptyCounts
      , countsScan = Nothing
      , headingAnchors = []
      , syncPoints = []
      }
    , Cmd.none
    )


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        NoOp ->
            ( model, Cmd.none )

        CycleLayout ->
            update (SetLayoutMode (nextLayout model.layoutMode)) model

        SetLayoutMode mode ->
            if mode == model.layoutMode then
                ( model, Cmd.none )

            else
                let
                    newModel =
                        { model
                            | layoutMode = mode
                            , drag = Nothing
                            , settingsOpen = False
                            , syncPoints = []
                            , previewFindCount = ( 0, 0 )
                            , find =
                                if mode == PreviewOnly then
                                    Find.showReplace False model.find

                                else
                                    Find.refresh model.editor.lines model.find
                        }
                in
                ( newModel
                , Cmd.batch
                    [ saveSplitsCmd newModel
                    , command "layoutChanged"
                        [ ( "mode", E.string (layoutName mode) )
                        ]
                    , previewFindCmd 0 newModel
                    , measureSyncPoints newModel
                    ]
                )

        ToggleSettings ->
            let
                open =
                    not model.settingsOpen
            in
            ( { model | settingsOpen = open, settingsFocus = 0, expandedPicker = Nothing, pickerFilter = "" }
            , if open then
                focusSilently (Settings.pickerId ThemePicker)

              else
                Cmd.none
            )

        SetPreference change ->
            savePreferences (Preferences.clamp (change model.preferences)) model

        SetSoftWrap enabled ->
            -- Editor owns the behaviour; Preferences carries the persisted copy.
            let
                ( changed, cmd ) =
                    update (EditorMsg (Editor.SetSoftWrap enabled)) model

                prefs =
                    model.preferences
            in
            savePreferences { prefs | softWrap = enabled } changed
                |> Tuple.mapSecond (\saveCmd -> Cmd.batch [ cmd, saveCmd ])

        ExpandPicker picker ->
            ( { model | expandedPicker = picker, pickerFilter = "", settingsFocus = 0 }
            , case picker of
                Just _ ->
                    focusSilently Settings.pickerSearchId

                Nothing ->
                    Cmd.none
            )

        PickerFilterChanged text ->
            ( { model | pickerFilter = text, settingsFocus = 0 }, Cmd.none )

        CloseSettings ->
            ( { model | settingsOpen = False }, Cmd.none )

        SettingsFocused idx ->
            ( { model | settingsFocus = idx }, Cmd.none )

        SettingsKeyDown key ->
            let
                visible =
                    Settings.visibleSettingsOptions model

                itemCount =
                    List.length visible

                focus =
                    model.settingsFocus

                moveFocus newFocus =
                    ( { model | settingsFocus = newFocus }
                    , focusSilently (Settings.settingsItemId newFocus)
                    )

                activateFocused =
                    Maybe.map2
                        (\picker ( optionValue, _ ) ->
                            update (SetPreference (Preferences.select picker optionValue)) model
                        )
                        model.expandedPicker
                        (List.head (List.drop focus visible))
                        |> Maybe.withDefault ( model, Cmd.none )
            in
            if key == "Escape" then
                ( { model | settingsOpen = False }, Cmd.none )

            else if itemCount == 0 then
                ( model, Cmd.none )

            else
                case key of
                    "ArrowDown" ->
                        moveFocus (Basics.min (itemCount - 1) (focus + 1))

                    "ArrowUp" ->
                        moveFocus (Basics.max 0 (focus - 1))

                    "Enter" ->
                        activateFocused

                    " " ->
                        activateFocused

                    "Home" ->
                        moveFocus 0

                    "End" ->
                        moveFocus (itemCount - 1)

                    _ ->
                        ( model, Cmd.none )

        DividerMouseDown target clientX ->
            ( Splits.startDrag target clientX model, Cmd.none )

        DividerMouseMove clientX ->
            ( Splits.drag clientX model, Cmd.none )

        DividerMouseUp ->
            ( Splits.endDrag model, saveSplitsCmd model )

        DividerDoubleClick target ->
            let
                newModel =
                    Splits.resetFraction target model
            in
            ( newModel, saveSplitsCmd newModel )

        WindowResized w _ ->
            ( { model | windowWidth = toFloat w }, Cmd.none )

        ToggleLeftSidebar ->
            -- IntelliJ and Token treat the shortcut as a focus command first:
            -- a hidden sidebar opens and takes the keyboard, a visible one
            -- takes the keyboard too, and only a sidebar that already holds
            -- it closes again, handing the keyboard back to the editor.
            let
                closing =
                    model.leftSidebarVisible && model.sidebarFocused

                newModel =
                    { model | leftSidebarVisible = not closing }

                saveCmd =
                    if newModel.leftSidebarVisible == model.leftSidebarVisible then
                        Cmd.none

                    else
                        saveSplitsCmd newModel
            in
            if closing then
                ( { newModel | sidebarFocused = False }
                , Cmd.batch
                    [ saveCmd
                    , command "focusElement" [ ( "id", E.string (documentFocusId newModel) ) ]
                    ]
                )

            else
                let
                    ( newTree, outCmds ) =
                        FileTree.update FileTree.FocusActive newModel.fileTree
                in
                ( { newModel | fileTree = newTree, sidebarFocused = True }
                , Cmd.batch
                    [ saveCmd
                    , outCmdsToPortCmds newModel outCmds
                    ]
                )

        ToggleRightSidebar ->
            let
                newModel =
                    { model | rightSidebarVisible = not model.rightSidebarVisible }
            in
            ( newModel, saveSplitsCmd newModel )

        SetOutlineMaxLevel level ->
            let
                newModel =
                    { model | outlineMaxLevel = clamp outlineMinLevel outlineMaxLevelLimit level }
            in
            ( newModel, saveSplitsCmd newModel )

        ScrollToHeading anchorId ->
            ( model, scrollToHeadingCmd anchorId model )

        StartRebind target ->
            ( { model | rebinding = Just target }, Cmd.none )

        OpenFind withReplace ->
            let
                ( visibleModel, layoutCmd ) =
                    if withReplace && model.layoutMode == PreviewOnly then
                        update (SetLayoutMode Split) model

                    else
                        ( model, Cmd.none )

                seed =
                    if model.layoutMode == PreviewOnly || String.contains "\n" (Editor.selectedText model.editor) then
                        ""

                    else
                        Editor.selectedText model.editor

                newModel =
                    { visibleModel | find = Find.open withReplace seed model.editor.lines visibleModel.find }
            in
            ( newModel
            , Cmd.batch [ layoutCmd, focusSilently Find.inputId, previewFindCmd 0 newModel ]
            )

        FindMsg subMsg ->
            let
                ( find, outCmds ) =
                    Find.update subMsg (model.layoutMode == PreviewOnly) model.editor.lines model.find
            in
            List.foldl runFindCmd ( { model | find = find }, Cmd.none ) outCmds

        PaletteMsg subMsg ->
            let
                ( updated, outCmds ) =
                    Palette.update subMsg model.fileTree.rootPath model.palette

                ( palette, peekCmds ) =
                    Palette.settle model.preferences.palettePeek updated

                opensDocument =
                    List.any
                        (\c ->
                            case c of
                                Palette.CmdReadFile _ _ _ ->
                                    True

                                _ ->
                                    False
                        )
                        outCmds

                revealNext =
                    List.any
                        (\outCmd ->
                            case outCmd of
                                Palette.CmdReadFile _ _ True ->
                                    True

                                _ ->
                                    False
                        )
                        outCmds
            in
            ( { model
                | palette = palette
                , focusNextOpen = opensDocument || model.focusNextOpen
                , treeRead =
                    -- An open from the palette supersedes a tree read in flight.
                    if opensDocument then
                        Nothing

                    else
                        model.treeRead
                , treeBurst =
                    if opensDocument then
                        False

                    else
                        model.treeBurst
                , pendingSearchQuery =
                    if opensDocument then
                        Palette.query model.palette

                    else
                        model.pendingSearchQuery
                , revealNextOpen = revealNext || model.revealNextOpen
              }
            , Cmd.batch (List.map (runPaletteCmd model) (outCmds ++ peekCmds))
            )

        SyncPointsMeasured points ->
            -- re-sync straight away: the editor may have been scrolled while
            -- the measurement was pending, and an edit that changed the
            -- rendered heights leaves the preview where the old map put it
            let
                measured =
                    { model | syncPoints = points }
            in
            if model.parseProgress /= Nothing then
                ( measured, Cmd.none )

            else
                ( { measured | pendingSearchLine = Nothing }
                , case model.pendingSearchLine of
                    Just line ->
                        let
                            before =
                                model.editor.content
                                    |> String.split "\n"
                                    |> List.take (line - 1)
                                    |> String.join "\n"

                            body =
                                (Frontmatter.extract model.editor.content).body

                            bodyStart =
                                List.length (String.split "\n" model.editor.content) - List.length (String.split "\n" body)

                            inMetadata =
                                line <= bodyStart

                            visibleBefore =
                                if inMetadata then
                                    before

                                else
                                    (Frontmatter.extract before).body

                            -- Preserve which hit was chosen when the query occurs on several lines.
                            occurrence =
                                String.indexes (String.toLower (String.trim model.pendingSearchQuery)) (String.toLower visibleBefore)
                                    |> List.length
                        in
                        command "navigateSearchPreview"
                            [ ( "query", E.string model.pendingSearchQuery )
                            , ( "occurrence", E.int occurrence )
                            , ( "metadata", E.bool inMetadata )
                            ]

                    Nothing ->
                        syncPreview measured.editor measured
                )

        NavigateHistory delta ->
            let
                target =
                    model.historyPos + delta
            in
            case List.drop target model.history |> List.head of
                Just path ->
                    if target < 0 then
                        ( model, Cmd.none )

                    else
                        ( { model | historyPos = target, navigating = True, treeRead = Nothing, treeBurst = False }
                        , command "readFile" [ ( "path", E.string path ) ]
                        )

                Nothing ->
                    ( model, Cmd.none )

        DismissError ->
            ( { model | errorMessage = Nothing }, Cmd.none )

        FileTreeMsg subMsg ->
            let
                ( newTree, outCmds ) =
                    FileTree.update subMsg model.fileTree

                focusCmd =
                    case newTree.focused of
                        Just path ->
                            if newTree.focused /= model.fileTree.focused then
                                focusSilently (treeItemId path)

                            else
                                Cmd.none

                        Nothing ->
                            Cmd.none

                -- The tree reports DOM focus entering and leaving the panel;
                -- Main owns the flag the toggle shortcut reads. A click in
                -- the sidebar hands the keyboard to the tree, and the DOM
                -- focus event only confirms that a frame later, so record it
                -- straight away. The navigation keys and the row clicks only
                -- ever arrive when the tree holds the keyboard, so they
                -- prove it too.
                sidebarFocused =
                    case subMsg of
                        FileTree.FocusChanged hasFocus ->
                            hasFocus

                        _ ->
                            if FileTree.takesKeyboard subMsg then
                                True

                            else
                                model.sidebarFocused

                -- Where the tree's cursor points after this message. While
                -- the cursor is here, a response for any other document is a
                -- straggler: rendering it would burn a parse and drag the
                -- cursor back to a row the user has already left.
                treeRead =
                    if FileTree.takesKeyboard subMsg then
                        newTree.focused

                    else
                        model.treeRead

                -- From here on the tree is mid-run: further moves coalesce
                -- until the document that lands is opened. A click is a
                -- deliberate pick, so it ends any run.
                treeBurst =
                    outCmds
                        |> List.foldl
                            (\c acc ->
                                case c of
                                    FileTree.CmdOpenFocused _ ->
                                        Just True

                                    FileTree.CmdReadFile _ ->
                                        Just False

                                    _ ->
                                        acc
                            )
                            Nothing
                        |> Maybe.withDefault model.treeBurst
            in
            ( { model
                | fileTree = newTree
                , sidebarFocused = sidebarFocused
                , treeRead = treeRead
                , treeBurst = treeBurst
              }
            , Cmd.batch [ outCmdsToPortCmds model outCmds, focusCmd ]
            )

        EditorMsg subMsg ->
            if model.navigationBusy && (case subMsg of
                Editor.MetricsChanged _ -> False
                Editor.ScrollChanged _ _ -> False
                _ -> True
            ) then
                ( model, Cmd.none )

            else
                updateEditor subMsg model

        DebouncedParse gen ->
            if gen == model.debounceGeneration then
                -- the search shares the edit debounce: rescanning a large
                -- document on every keystroke is not worth a live count
                startParse model.parseCache { model | find = Find.refresh model.editor.lines model.find }

            else
                ( model, Cmd.none )

        CountsStep gen ->
            case model.countsScan of
                Just scan ->
                    if gen /= model.debounceGeneration then
                        ( { model | countsScan = Nothing }, Cmd.none )

                    else
                        let
                            lines =
                                model.editor.lines

                            total =
                                Array.length lines

                            ( nextIndex, words ) =
                                scanWords countsStepBudget scan total lines

                            done =
                                nextIndex >= total
                        in
                        ( { model
                            | countsScan =
                                if done then
                                    Nothing

                                else
                                    Just { index = nextIndex, words = words }
                            , counts =
                                if done then
                                    let
                                        settled =
                                            provisionalCounts model
                                    in
                                    { settled | words = words }

                                else
                                    model.counts
                          }
                        , if done then
                            Cmd.none

                          else
                            Task.perform (\_ -> CountsStep gen) (Process.sleep 0)
                        )

                Nothing ->
                    ( model, Cmd.none )

        TreeOpenDue path ->
            -- The coalescer ran out of presses. If the cursor stayed on the row
            -- it was scheduled for, this run of moves is over: open it, unless
            -- it is already the document on screen.
            if model.fileTree.focused /= Just path then
                -- The cursor moved on; a later timer is responsible for it.
                ( model, Cmd.none )

            else if model.editor.filePath == Just path then
                -- Already on screen: this run of moves is over.
                ( { model | treeBurst = False }, Cmd.none )

            else
                ( { model | treeRead = Just path, treeBurst = False }
                , outCmdToCommand model (FileTree.CmdReadFile path)
                )

        Frame ->
            if model.framePainted then
                let
                    ( afterParse, _ ) =
                        update (ParseStep model.debounceGeneration) model
                in
                ( { afterParse | framePainted = False }, Cmd.none )

            else
                ( { model | framePainted = True }, Cmd.none )

        ParseStep gen ->
            case model.parseProgress of
                Just progress ->
                    if gen == model.debounceGeneration then
                        continueParse parseStepBudget progress model

                    else
                        ( model, Cmd.none )

                Nothing ->
                    ( model, Cmd.none )

        RecoveryDraftDue gen ->
            if gen == model.recoveryGeneration && model.editor.dirtyState == Dirty then
                ( model, saveRecoveryDraftCmd model.editor )

            else
                ( model, Cmd.none )

        KeyDown key metaKey ctrlKey shiftKey altKey ->
            case model.rebinding of
                Just target ->
                    if key == "Escape" then
                        ( { model | rebinding = Nothing }, Cmd.none )

                    else if isModifierKey key || not (metaKey || ctrlKey || altKey) then
                        -- Wait for a non-modifier key held with at least one
                        -- modifier, so a stray bare keypress can't clobber the
                        -- binding (and plain typing stays harmless).
                        ( model, Cmd.none )

                    else
                        let
                            binding =
                                { key = key
                                , meta = metaKey
                                , ctrl = ctrlKey
                                , shift = shiftKey
                                , alt = altKey
                                }

                            newModel =
                                case target of
                                    RebindLeft ->
                                        { model | leftToggleKey = binding, rebinding = Nothing }

                                    RebindRight ->
                                        { model | rightToggleKey = binding, rebinding = Nothing }

                                    RebindLayout ->
                                        { model | layoutCycleKey = binding, rebinding = Nothing }
                        in
                        ( newModel, saveSplitsCmd newModel )

                Nothing ->
                    if String.toLower key == "s" && (metaKey || ctrlKey) then
                        saveFileAs shiftKey model

                    else if key == "Escape" && model.settingsOpen then
                        ( { model | settingsOpen = False }, Cmd.none )

                    else if key == "f" && (metaKey || ctrlKey) && shiftKey then
                        update (PaletteMsg (Palette.Open Palette.Search)) model

                    else if key == "f" && (metaKey || ctrlKey) then
                        update (OpenFind altKey) model

                    else if key == "p" && (metaKey || ctrlKey) then
                        update (PaletteMsg (Palette.Open Palette.Files)) model

                    else if key == "Escape" && Palette.isOpen model.palette then
                        update (PaletteMsg Palette.Close) model

                    else if key == "[" && (metaKey || ctrlKey) then
                        update (NavigateHistory 1) model

                    else if key == "]" && (metaKey || ctrlKey) then
                        update (NavigateHistory -1) model

                    else if key == "g" && (metaKey || ctrlKey) && Find.isOpen model.find then
                        update
                            (FindMsg
                                (Find.Step
                                    (if shiftKey then
                                        -1

                                     else
                                        1
                                    )
                                )
                            )
                            model

                    else if key == "Escape" && Find.isOpen model.find then
                        update (FindMsg Find.Close) model

                    else if matchesBinding model.leftToggleKey key metaKey ctrlKey shiftKey altKey then
                        update ToggleLeftSidebar model

                    else if matchesBinding model.layoutCycleKey key metaKey ctrlKey shiftKey altKey then
                        update CycleLayout model

                    else if matchesBinding model.rightToggleKey key metaKey ctrlKey shiftKey altKey then
                        update ToggleRightSidebar model

                    else
                        ( model, Cmd.none )

        FromElectron value ->
            case D.decodeValue (D.field "tag" D.string) value of
                Ok tag ->
                    handlePortMessage tag value model

                Err _ ->
                    ( model, Cmd.none )

        MetricsMeasured value ->
            case D.decodeValue VirtualEditor.metricsDecoder value of
                Ok metrics ->
                    -- js/editor-metrics.js remeasures on any pane resize and on
                    -- every font change, so this is also where the preview's
                    -- rendered positions are known to have moved
                    let
                        ( measured, scrollCmd ) =
                            update (EditorMsg (Editor.MetricsChanged metrics)) model
                    in
                    ( measured, Cmd.batch [ scrollCmd, measureSyncPoints measured ] )

                Err _ ->
                    ( model, Cmd.none )


emptyCounts : Counts
emptyCounts =
    { words = 0, characters = 0, lines = 0 }


{-| Characters and lines are free, so they are right from the first frame. The
word count has to scan the whole document, so it waits for the parse to
finish and rides along with the frame that completes it.
-}
provisionalCounts : Model -> Counts
provisionalCounts model =
    { words = model.counts.words
    , characters = String.length model.editor.content
    , lines = Array.length model.editor.lines
    }


{-| Lines scanned per frame while counting words. A line here is a few dozen
characters, so this stays comfortably inside a frame.
-}
countsStepBudget : Int
countsStepBudget =
    2000


{-| Count words over `budget` more lines. Splitting on newlines is safe: a word
never spans one, so the per-line totals add up to the document's.
-}
scanWords : Int -> CountsScan -> Int -> Array.Array String -> ( Int, Int )
scanWords budget scan total lines =
    scanLines budget scan.index scan.words total lines


scanLines : Int -> Int -> Int -> Int -> Array.Array String -> ( Int, Int )
scanLines budget index words total lines =
    if budget <= 0 || index >= total then
        ( index, words )

    else
        let
            line =
                Array.get index lines |> Maybe.withDefault ""
        in
        scanLines (budget - 1) (index + 1) (words + wordsIn line) total lines


{-| `String.words` reports a single empty word for a blank line, which would
inflate the total by one per blank line in the document.
-}
wordsIn : String -> Int
wordsIn line =
    case String.words line of
        [ "" ] ->
            0

        found ->
            List.length found


{-| How many recently opened files back/forward can reach. -}
historyLimit : Int
historyLimit =
    50


{-| Show the active match: select it in the editor and scroll it into view.
Focus stays in the find field, so Enter keeps stepping through matches.
-}
updateEditor : Editor.Msg -> Model -> ( Model, Cmd Msg )
updateEditor subMsg model =
    let
        newEditor =
            Editor.update subMsg model.editor

        -- an auto-scrolling drag sets the offsets itself; the caret is
        -- meant to be at the edge, so it must not be followed as well
        scrollDuringDrag =
            ignoreResult (Browser.Dom.setViewportOf "veditor" newEditor.scrollLeft newEditor.scrollTop)

        -- Keep the caret on screen after it moves, except during a
        -- drag: there the caret sits at the edge on purpose and the
        -- auto-scroll owns the offsets. Chromium also emits a
        -- mousemove after every scroll, so following the caret here
        -- would fight the drag frame by frame.
        followCaret =
            case ( (newEditor.cursor /= model.editor.cursor || newEditor.affinity /= model.editor.affinity || newEditor.content /= model.editor.content) && not (Editor.dragging newEditor), Editor.caretFollow newEditor ) of
                ( True, Just target ) ->
                    ignoreResult (Browser.Dom.setViewportOf "veditor" target.left target.top)

                _ ->
                    Cmd.none
    in
    if newEditor.content /= model.editor.content then
        let
            gen =
                model.debounceGeneration + 1

            recoveryGen =
                model.recoveryGeneration + 1
        in
        ( { model
            | editor = newEditor
            , debounceGeneration = gen
            , recoveryGeneration = recoveryGen
            , pendingReload = Nothing
          }
        , Cmd.batch
            [ Task.perform (\_ -> DebouncedParse gen) (Process.sleep (previewDelay newEditor.content))
            , Task.perform (\_ -> RecoveryDraftDue recoveryGen) (Process.sleep 1000)
            , setTitleCmd newEditor
            , sessionCmd newEditor
            , setDirtyCmd True
            , followCaret
            ]
        )

    else if subMsg == Editor.AutoScrolled then
        -- a frame that scrolled nothing (the drag ended, or the pointer
        -- came back inside) must not push a stale offset at the DOM
        ( { model | editor = newEditor }
        , if ( newEditor.scrollTop, newEditor.scrollLeft ) /= ( model.editor.scrollTop, model.editor.scrollLeft ) then
            scrollDuringDrag

          else
            Cmd.none
        )

    else
        ( { model | editor = newEditor }
        , Cmd.batch
            [ followCaret
            , sessionCmd newEditor
            , syncPreview newEditor model
            , case subMsg of
                Editor.SetSoftWrap _ ->
                    scrollDuringDrag

                Editor.MetricsChanged _ ->
                    if ( newEditor.scrollTop, newEditor.scrollLeft ) /= ( model.editor.scrollTop, model.editor.scrollLeft ) then
                        scrollDuringDrag

                    else
                        Cmd.none

                _ ->
                    Cmd.none
            ]
        )



{-| Where focus goes when an overlay closes: the visible document pane. -}
documentFocusId : Model -> String
documentFocusId model =
    if model.layoutMode == PreviewOnly then
        "preview-container"

    else
        "veditor-input"


runPaletteCmd : Model -> Palette.OutCmd -> Cmd Msg
runPaletteCmd model outCmd =
    case outCmd of
        Palette.CmdFocusInput ->
            focusSilently Palette.inputId

        Palette.CmdFocusDocument ->
            focusSilently (documentFocusId model)

        Palette.CmdListFiles root ->
            command "listFiles" [ ( "path", E.string root ) ]

        Palette.CmdDebounceSearch generation ->
            Task.perform (\_ -> PaletteMsg (Palette.SearchDue generation)) (Process.sleep Palette.searchDelay)

        Palette.CmdSearch root text ->
            command "searchWorkspace" [ ( "path", E.string root ), ( "query", E.string text ) ]

        Palette.CmdReadFile path line _ ->
            command "readFile" (( "path", E.string path ) :: lineField line)

        Palette.CmdDebouncePeek generation ->
            Task.perform (\_ -> PaletteMsg (Palette.PeekDue generation)) (Process.sleep Palette.peekDelay)

        Palette.CmdPeek path line ->
            command "peekFile" (( "path", E.string path ) :: lineField line)

        Palette.CmdCopyText text ->
            command "copyText" [ ( "text", E.string text ) ]

        Palette.CmdRevealPath path ->
            command "revealPath" [ ( "path", E.string path ) ]


lineField : Maybe Int -> List ( String, E.Value )
lineField line =
    case line of
        Just n ->
            [ ( "line", E.int n ) ]

        Nothing ->
            []


{-| Store a palette whose rows changed, and peek at the row now highlighted. -}
settlePalette : Palette.Model -> Model -> ( Model, Cmd Msg )
settlePalette updated model =
    let
        ( palette, outCmds ) =
            Palette.settle model.preferences.palettePeek updated
    in
    ( { model | palette = palette }, Cmd.batch (List.map (runPaletteCmd model) outCmds) )


runFindCmd : Find.OutCmd -> ( Model, Cmd Msg ) -> ( Model, Cmd Msg )
runFindCmd outCmd ( model, cmd ) =
    Tuple.mapSecond (\next -> Cmd.batch [ cmd, next ]) <|
        case outCmd of
            Find.CmdFocusDocument ->
                ( model, focusSilently (documentFocusId model) )

            Find.CmdPreviewFind delta ->
                ( model, previewFindCmd delta model )

            Find.CmdGoToActive ->
                goToActive model

            Find.CmdReplace ranges ->
                applyReplacement ranges model


goToActive : Model -> ( Model, Cmd Msg )
goToActive model =
    case Find.activeMatch model.find of
        Just range ->
            let
                editor =
                    Editor.selectRange range model.editor
            in
            ( { model | editor = editor }
            , case Editor.caretFollow editor of
                Just target ->
                    ignoreResult (Browser.Dom.setViewportOf "veditor" target.left target.top)

                Nothing ->
                    Cmd.none
            )

        Nothing ->
            ( model, Cmd.none )


{-| Replace the given matches and re-run the search over the result. -}
applyReplacement : List ( Cursor, Cursor ) -> Model -> ( Model, Cmd Msg )
applyReplacement ranges model =
    let
        edited =
            Editor.replaceRanges ranges model.find.replacement model.editor

        gen =
            model.debounceGeneration + 1
    in
    ( { model
        | editor = edited
        , find = Find.refresh edited.lines model.find
        , debounceGeneration = gen
        , recoveryGeneration = model.recoveryGeneration + 1
      }
    , Cmd.batch
        [ Task.perform (\_ -> DebouncedParse gen) (Process.sleep (previewDelay edited.content))
        , Task.perform (\_ -> RecoveryDraftDue (model.recoveryGeneration + 1)) (Process.sleep 1000)
        , setDirtyCmd (edited.dirtyState == Dirty)
        , setTitleCmd edited
        ]
    )


{-| Begin a progressive parse of the editor content: the first step is
small so the first screen paints at once; the rest continues in
`ParseStep`s between frames. An edit to an already-parsed document reuses
the cache, so it usually completes in this first step.
-}
startParse : Markdown.Cache Msg -> Model -> ( Model, Cmd Msg )
startParse previous model =
    let
        ( progress, frontmatter ) =
            Markdown.begin previous { path = model.editor.filePath, version = model.debounceGeneration } model.editor.content

        ( parsed, parseCmd ) =
            continueParse firstParseBudget progress
                { model
                    | frontmatter = frontmatter
                    , counts = provisionalCounts model
                    , countsScan = Just { index = 0, words = 0 }
                }
    in
    ( parsed
    , Cmd.batch
        [ parseCmd
        , Task.perform (\_ -> CountsStep model.debounceGeneration) (Process.sleep 0)
        ]
    )


continueParse : Int -> Markdown.Progress Msg -> Model -> ( Model, Cmd Msg )
continueParse budget progress model =
    let
        stepped =
            Markdown.step budget progress

        complete =
            Markdown.isComplete stepped
    in
    let
        parsed =
            { model
                | previewHtml = Markdown.htmlChunks stepped
                , outline = Markdown.outline stepped
                , headingAnchors =
                    if complete then
                        syncAnchors model.editor.content (Markdown.outline stepped)

                    else
                        model.headingAnchors
                , parseCache = Markdown.cache stepped
                , parseProgress =
                    if complete then
                        Nothing

                    else
                        Just stepped
                , framePainted = False
            }
    in
    ( if complete then
        { parsed | pendingExport = Nothing }

      else
        parsed
    , if complete then
        Cmd.batch
            [ measureSyncPoints parsed
            , case parsed.pendingExport of
                Just format ->
                    command "exportDocument"
                        [ ( "format", E.string format )
                        , ( "path", E.string (Maybe.withDefault "" parsed.editor.filePath) )
                        , ( "generation", E.int parsed.debounceGeneration )
                        , ( "title", E.string (Maybe.map baseName parsed.editor.filePath |> Maybe.withDefault "document") )
                        , ( "base", E.string (Maybe.map (\p -> "file://" ++ dirName p ++ "/") parsed.editor.filePath |> Maybe.withDefault "") )
                        ]

                Nothing ->
                    Cmd.none
            ]

      else
        Cmd.none
    )


{-| How long the tree waits after the cursor stops moving before it asks for
the document.

The first move of a run opens immediately, so a single press stays instant.
Once the cursor keeps moving, each later open waits this long and is
superseded by the next press, so holding an arrow key only ever reads and
parses the document it lands on.
-}
treeOpenDelay : Float
treeOpenDelay =
    120


{-| Is this document one the tree asked for and then moved its cursor away
from? Rendering it would burn a parse and drag the cursor back to a row the
user has already left.
-}
staleTreeRead : Model -> FilePath -> Bool
staleTreeRead model path =
    case model.treeRead of
        Just pending ->
            pending /= path

        Nothing ->
            False


{-| Characters of uncached source parsed before the first paint. -}
firstParseBudget : Int
firstParseBudget =
    15000


{-| Characters of uncached source per follow-up step (~60-90ms of work). -}
parseStepBudget : Int
parseStepBudget =
    60000


previewDelay : String -> Float
previewDelay content =
    -- Re-parsing is chunk-cached, so an update costs ~20-50ms even for very
    -- large documents; the debounce only needs to coalesce fast typing.
    if String.length content > 1000000 then
        400

    else if String.length content > 250000 then
        150

    else
        50


saveFile : Model -> ( Model, Cmd Msg )
saveFile =
    saveFileAs False


saveFileAs : Bool -> Model -> ( Model, Cmd Msg )
saveFileAs saveAs model =
    case ( model.editor.filePath, model.savingContent ) of
        ( path, Nothing ) ->
            ( { model | savingContent = Just model.editor.content, pendingReload = Nothing }
            , command "writeFile"
                [ ( "path", path |> Maybe.map E.string |> Maybe.withDefault E.null )
                , ( "saveAs", E.bool saveAs )
                , ( "content", E.string model.editor.content )
                , ( "expectedRevision", model.editor.revision |> Maybe.map E.string |> Maybe.withDefault E.null )
                ]
            )

        _ ->
            ( model, Cmd.none )


handlePortMessage : String -> D.Value -> Model -> ( Model, Cmd Msg )
handlePortMessage tag value model =
    case tag of
        "folderOpened" ->
            case D.decodeValue dirEntriesDecoder value of
                Ok ( path, entries ) ->
                    ( { model | fileTree = FileTree.handleFolderOpened path entries model.fileTree }
                      -- The root starts expanded, so watch it like Toggle would.
                    , outCmdsToPortCmds model [ FileTree.CmdWatchDir path ]
                    )

                Err _ ->
                    ( model, Cmd.none )

        "dirContents" ->
            case D.decodeValue dirEntriesDecoder value of
                Ok ( path, entries ) ->
                    let
                        ( tree, treeCmds ) =
                            FileTree.handleDirContents path entries model.fileTree
                    in
                    ( { model | fileTree = tree }
                    , Cmd.batch
                        [ outCmdsToPortCmds model treeCmds
                        , case ( model.fileTree.pendingReveal, tree.pendingReveal ) of
                            ( Just target, Nothing ) ->
                                revealScrollCmd target

                            _ ->
                                Cmd.none
                        ]
                    )

                Err _ ->
                    ( model, Cmd.none )

        "navigationCancelled" ->
            ( { model
                | navigating = False
                , historyPos = List.indexedMap Tuple.pair model.history |> List.filter (\( _, path ) -> Just path == model.editor.filePath) |> List.head |> Maybe.map Tuple.first |> Maybe.withDefault model.historyPos
                , fileTree = Maybe.map (\path -> FileTree.select path model.fileTree) model.editor.filePath |> Maybe.withDefault model.fileTree
              }
            , Cmd.none
            )

        "navigationBusy" ->
            ( { model | navigationBusy = D.decodeValue (D.field "busy" D.bool) value |> Result.withDefault False }, Cmd.none )

        "requestDocumentState" ->
            ( model
            , command "documentState"
                (( "id", D.decodeValue (D.field "id" D.int) value |> Result.withDefault 0 |> E.int )
                    :: ( "content", E.string model.editor.content )
                    :: ( "dirty", E.bool (model.editor.dirtyState == Dirty) )
                    :: ( "revision", model.editor.revision |> Maybe.map E.string |> Maybe.withDefault E.null )
                    :: sessionFields model.editor
                )
            )

        "documentClosed" ->
            let
                empty =
                    Editor.setContent "" "" "" False model.editor

                editor =
                    { empty | filePath = Nothing, revision = Nothing }
            in
            startParse Markdown.emptyCache
                { model | editor = editor, savingContent = Nothing, pendingReload = Nothing, history = [], historyPos = 0, pendingExport = Nothing, debounceGeneration = model.debounceGeneration + 1 }
                |> (\( updated, cmd ) -> ( updated, Cmd.batch [ cmd, setDirtyCmd False, setTitleCmd editor, sessionCmd editor ] ))

        "restoreSession" ->
            case D.decodeValue (D.map4 (\line col top left -> ( { line = line, col = col }, top, left )) (D.field "line" D.int) (D.field "col" D.int) (D.field "top" D.float) (D.field "left" D.float)) value of
                Ok ( cursor, top, left ) ->
                    let
                        editor =
                            Editor.restorePosition cursor top left model.editor
                    in
                    ( { model | editor = editor }
                    , Cmd.batch [ sessionCmd editor, ignoreResult (Browser.Dom.setViewportOf "veditor" editor.scrollLeft editor.scrollTop) ]
                    )

                Err _ ->
                    ( model, Cmd.none )

        "fileSavedAs" ->
            case D.decodeValue fileContentDecoder value of
                Ok file ->
                    if D.decodeValue (D.field "originalPath" (D.nullable D.string)) value /= Ok model.editor.filePath then
                        ( model, Cmd.none )

                    else
                        let
                            old =
                                model.editor

                            editor =
                                { old | filePath = Just file.path }
                        in
                        handlePortMessage "fileSaved" value
                            { model
                                | editor = editor
                                , savingContent = Just file.content
                                , fileTree = FileTree.select file.path model.fileTree
                                , history = file.path :: List.filter ((/=) file.path) model.history |> List.take historyLimit
                                , historyPos = 0
                            }

                Err _ ->
                    ( model, Cmd.none )

        "saveRequested" ->
            saveFile model

        "saveAsRequested" ->
            saveFileAs True model

        "fileContent" ->
            case D.decodeValue fileContentDecoder value of
                Ok file ->
                    if staleTreeRead model file.path then
                        -- The tree asked for this document and has since moved
                        -- its cursor elsewhere. Rendering it would burn a full
                        -- parse and drag the cursor back, so drop it and stop
                        -- waiting: the document the cursor wants will answer
                        -- for itself.
                        ( { model | treeRead = Nothing }, Cmd.none )

                    else
                        let
                            newEditor =
                                Editor.setContent file.path file.content file.revision file.dirty model.editor
                                    |> (case file.line of
                                            Just line ->
                                                Editor.gotoLine line

                                            Nothing ->
                                                identity
                                       )

                            gen =
                                model.debounceGeneration + 1

                            revealOpened =
                                model.preferences.revealInSidebar || model.revealNextOpen

                            ( tree, treeCmds ) =
                                if revealOpened then
                                    FileTree.reveal file.path model.fileTree

                                else
                                    ( FileTree.select file.path model.fileTree, [] )

                            ( parsedModel, parseCmd ) =
                                startParse Markdown.emptyCache
                                    { model
                                        | editor = newEditor
                                        , fileTree = tree
                                        , debounceGeneration = gen
                                        , pendingSearchLine = file.line
                                    }
                        in
                        ( { parsedModel
                            | closeAfterSave = False
                            , savingContent = Nothing
                            , pendingReload = Nothing
                            , history =
                                if model.navigating then
                                    model.history

                                else
                                    file.path :: List.filter ((/=) file.path) model.history |> List.take historyLimit
                            , historyPos =
                                if model.navigating then
                                    model.historyPos

                                else
                                    0
                            , navigating = False
                            , focusNextOpen = False
                            , revealNextOpen = False
                            , treeRead = Nothing
                          }
                        , Cmd.batch
                            [ setTitleCmd newEditor
                            , sessionCmd newEditor
                            , setDirtyCmd file.dirty
                            , parseCmd
                            , outCmdsToPortCmds model treeCmds
                            , if revealOpened then
                                revealScrollCmd file.path

                              else
                                Cmd.none

                            -- Match the browser viewport to the new virtual rows,
                            -- including ordinary file opens while scrolled down.
                            , if model.focusNextOpen then
                                command "focusDocument" [ ( "id", E.string (documentFocusId model) ) ]

                              else
                                Cmd.none
                            , ignoreResult (Browser.Dom.setViewportOf "veditor" newEditor.scrollLeft newEditor.scrollTop)
                            ]
                        )

                Err _ ->
                    ( model, Cmd.none )

        "fileReloaded" ->
            case ( model.pendingReload, D.decodeValue (D.map2 Tuple.pair (D.field "reloadId" D.int) fileContentDecoder) value ) of
                ( Just pending, Ok ( reloadId, file ) ) ->
                    if reloadId /= pending.id then
                        ( model, Cmd.none )

                    else
                        let
                            settled =
                                { model | pendingReload = Nothing }
                        in
                        if file.path /= pending.path || model.editor.filePath /= Just file.path || pending.editGeneration /= model.debounceGeneration || model.editor.dirtyState /= Clean || model.savingContent /= Nothing then
                            ( settled, Cmd.none )

                        else if model.editor.revision == Just file.revision && model.editor.content == file.content then
                            -- The watcher can report our own save after its acknowledgement.
                            -- Keep scroll, selection, undo and pending preview work intact.
                            ( settled, Cmd.none )

                        else
                            let
                                newEditor =
                                    Editor.reloadContent file.path file.content file.revision model.editor

                                ( parsed, parseCmd ) =
                                    startParse model.parseCache
                                        { settled
                                            | editor = newEditor
                                            , debounceGeneration = model.debounceGeneration + 1
                                        }
                            in
                            ( parsed
                            , Cmd.batch
                                [ parseCmd
                                , ignoreResult (Browser.Dom.setViewportOf "veditor" newEditor.scrollLeft newEditor.scrollTop)
                                ]
                            )

                _ ->
                    ( model, Cmd.none )

        "fileSaved" ->
            case D.decodeValue fileSavedDecoder value of
                Ok ( path, revision ) ->
                    let
                        savedContent =
                            D.decodeValue (D.field "content" D.string) value
                                |> Result.withDefault (Maybe.withDefault model.editor.content model.savingContent)

                        newEditor =
                            if model.editor.filePath == Just path then
                                Editor.markSaved savedContent revision model.editor

                            else
                                model.editor

                        updatedModel =
                            { model | editor = newEditor, savingContent = Nothing }
                    in
                    if model.closeAfterSave && newEditor.dirtyState == Dirty then
                        let
                            ( resaveModel, resaveCmd ) =
                                saveFile updatedModel
                        in
                        ( { resaveModel | closeAfterSave = True }, resaveCmd )

                    else
                        -- The pending close is consumed here; leaving it set
                        -- would turn the next ordinary save into a close.
                        ( { updatedModel | closeAfterSave = False }
                        , Cmd.batch
                            [ setTitleCmd newEditor
                            , sessionCmd newEditor
                            , setDirtyCmd (newEditor.dirtyState == Dirty)
                            , if model.closeAfterSave then
                                closeWindowCmd

                              else
                                Cmd.none
                            ]
                        )

                Err _ ->
                    ( model, Cmd.none )

        "fsEvent" ->
            case D.decodeValue fsEventDecoder value of
                Ok ( event, path ) ->
                    let
                        newTree =
                            FileTree.handleFsEvent event path model.fileTree

                        -- If the currently open file changed externally and is clean, reload it
                        shouldReload =
                            event
                                == "change"
                                && model.editor.filePath
                                == Just path
                                && model.editor.dirtyState
                                == Clean
                                && model.savingContent == Nothing

                        reloadId =
                            model.reloadGeneration + 1
                    in
                    ( { model
                        | fileTree = newTree
                        , reloadGeneration =
                            if shouldReload then
                                reloadId

                            else
                                model.reloadGeneration
                        , pendingReload =
                            if shouldReload then
                                Just { id = reloadId, path = path, editGeneration = model.debounceGeneration }

                            else
                                model.pendingReload
                      }
                    , if shouldReload then
                        command "readFile" [ ( "path", E.string path ), ( "reloadId", E.int reloadId ) ]

                      else
                        Cmd.none
                    )

                Err _ ->
                    ( model, Cmd.none )

        "exportRequested" ->
            case D.decodeValue (D.field "format" D.string) value of
                Ok format ->
                    startParse model.parseCache { model | pendingExport = Just format }

                Err _ ->
                    ( model, Cmd.none )

        "attachmentSaved" ->
            case D.decodeValue (D.field "relative" D.string) value of
                Ok relative ->
                    update (EditorMsg (Editor.InsertText ("![](" ++ relative ++ ")"))) model

                Err _ ->
                    ( model, Cmd.none )

        "fileList" ->
            case D.decodeValue (D.field "files" (D.list fileItemDecoder)) value of
                Ok items ->
                    settlePalette (Palette.setResults items model.palette) model

                Err _ ->
                    ( model, Cmd.none )

        "filePeek" ->
            case D.decodeValue peekDecoder value of
                Ok peek ->
                    ( { model | palette = Palette.setPeek peek model.palette }, Cmd.none )

                Err _ ->
                    ( model, Cmd.none )

        "searchResults" ->
            case D.decodeValue searchResultsDecoder value of
                Ok ( query, hits ) ->
                    -- a slower search that finished after the query moved on
                    -- must not replace what is on screen now
                    if String.trim (Palette.query model.palette) == query then
                        settlePalette (Palette.setResults hits model.palette) model

                    else
                        ( model, Cmd.none )

                Err _ ->
                    ( model, Cmd.none )

        "treeCommand" ->
            case D.decodeValue treeCommandDecoder value of
                Ok ( name, path ) ->
                    let
                        ( newTree, outCmds ) =
                            FileTree.startCommand name path model.fileTree
                    in
                    ( { model | fileTree = newTree }, outCmdsToPortCmds model outCmds )

                Err _ ->
                    ( model, Cmd.none )

        "renamed" ->
            case D.decodeValue renamedDecoder value of
                Ok ( from, to ) ->
                    ( { model
                        | fileTree = FileTree.handleRenamed from to model.fileTree
                        , editor = Editor.followRename from to model.editor
                      }
                    , Cmd.batch [ setTitleCmd (Editor.followRename from to model.editor), sessionCmd (Editor.followRename from to model.editor) ]
                    )

                Err _ ->
                    ( model, Cmd.none )

        "saveAndClose" ->
            let
                ( newModel, saveCmd ) =
                    saveFile model
            in
            ( { newModel | closeAfterSave = True }, saveCmd )

        "saveCancelled" ->
            ( { model | closeAfterSave = False, savingContent = Nothing }
            , Cmd.none
            )

        "previewFindResult" ->
            if model.layoutMode == PreviewOnly && Find.isOpen model.find && (D.decodeValue (D.field "query" D.string) value == Ok model.find.query) && (D.decodeValue (D.field "caseSensitive" D.bool) value == Ok model.find.caseSensitive) then
                case D.decodeValue (D.map2 Tuple.pair (D.field "current" D.int) (D.field "total" D.int)) value of
                    Ok counts ->
                        ( { model | previewFindCount = counts }, Cmd.none )

                    Err _ ->
                        ( model, Cmd.none )

            else
                ( model, Cmd.none )

        "toggleSettings" ->
            update ToggleSettings model

        "triggerOpenFolder" ->
            ( model
            , command "openFolder" []
            )

        "error" ->
            ( { model
                | errorMessage =
                    D.decodeValue (D.field "message" D.string) value
                        |> Result.toMaybe
                , closeAfterSave = False
                , savingContent = Nothing

                -- A read that failed never answers, so stop waiting for it.
                , treeRead = Nothing
                , treeBurst = False
              }
            , Cmd.none
            )

        _ ->
            ( model, Cmd.none )



-- TITLE AND DIRTY STATE


setTitleCmd : Editor.Model -> Cmd Msg
setTitleCmd editor =
    let
        title =
            case editor.filePath of
                Just path ->
                    "Fence — "
                        ++ baseName path
                        ++ (if editor.dirtyState == Dirty then
                                " *"

                            else
                                ""
                           )

                Nothing ->
                    "Fence"
    in
    command "setTitle" [ ( "title", E.string title ) ]


setDirtyCmd : Bool -> Cmd Msg
setDirtyCmd dirty =
    command "setDirty" [ ( "dirty", E.bool dirty ) ]


closeWindowCmd : Cmd Msg
closeWindowCmd =
    command "closeWindow" []


sessionFields : Editor.Model -> List ( String, E.Value )
sessionFields editor =
    [ ( "path", editor.filePath |> Maybe.map E.string |> Maybe.withDefault E.null )
    , ( "line", E.int editor.cursor.line )
    , ( "col", E.int editor.cursor.col )
    , ( "top", E.float editor.scrollTop )
    , ( "left", E.float editor.scrollLeft )
    ]


sessionCmd : Editor.Model -> Cmd Msg
sessionCmd editor =
    command "saveSession" (sessionFields editor)


saveRecoveryDraftCmd : Editor.Model -> Cmd Msg
saveRecoveryDraftCmd editor =
    case editor.filePath of
        Just path ->
            command "saveRecoveryDraft"
                [ ( "path", E.string path )
                , ( "content", E.string editor.content )
                , ( "revision", editor.revision |> Maybe.map E.string |> Maybe.withDefault E.null )
                ]

        Nothing ->
            Cmd.none



{-| A message to the main process: a tag naming the command, plus its fields.
-}
command : String -> List ( String, E.Value ) -> Cmd Msg
command tag fields =
    Ports.toElectron (E.object (( "tag", E.string tag ) :: fields))


{-| Bring a tree row into the sidebar's viewport without focusing it. Rows
already in view stay put; a row that is not rendered yet is a no-op.
-}
revealScrollCmd : FilePath -> Cmd Msg
revealScrollCmd path =
    Task.map3
        (\row pane viewport ->
            let
                rowTop =
                    row.element.y - pane.element.y

                rowBottom =
                    rowTop + row.element.height
            in
            if rowTop >= 0 && rowBottom <= viewport.viewport.height then
                Nothing

            else
                Just (Basics.max 0 (viewport.viewport.y + rowTop - (viewport.viewport.height - row.element.height) / 2))
        )
        (Browser.Dom.getElement (treeItemId path))
        (Browser.Dom.getElement "sidebar-content")
        (Browser.Dom.getViewportOf "sidebar-content")
        |> Task.andThen
            (\target ->
                case target of
                    Just y ->
                        Browser.Dom.setViewportOf "sidebar-content" 0 y

                    Nothing ->
                        Task.succeed ()
            )
        |> ignoreResult


{-| Run a task purely for its effect.
-}
ignoreResult : Task.Task x a -> Cmd Msg
ignoreResult =
    Task.attempt (\_ -> NoOp)


savePreferences : Preferences -> Model -> ( Model, Cmd Msg )
savePreferences prefs model =
    ( { model | preferences = prefs }, command "setPreferences" (Preferences.encode prefs) )


saveSplitsCmd : Model -> Cmd Msg
saveSplitsCmd model =
    command "saveSplits" (Splits.encode (layoutName model.layoutMode) model)




-- PREVIEW SYNC (see PreviewSync.elm)


syncPreview : Editor.Model -> Model -> Cmd Msg
syncPreview editor model =
    PreviewSync.syncPreview NoOp (model.layoutMode == Split) model.syncPoints editor


measureSyncPoints : Model -> Cmd Msg
measureSyncPoints model =
    PreviewSync.measureSyncPoints SyncPointsMeasured (model.layoutMode == Split) model.headingAnchors model.editor


scrollToHeadingCmd : String -> Model -> Cmd Msg
scrollToHeadingCmd anchorId model =
    PreviewSync.scrollToHeadingCmd NoOp (model.layoutMode == PreviewOnly) model.headingAnchors model.editor anchorId


{-| Is this `event.key` value a bare modifier key (no real character)?
-}
isModifierKey : String -> Bool
isModifierKey key =
    List.member key [ "Meta", "Control", "Shift", "Alt", "CapsLock" ]



-- PORT COMMAND HELPERS


outCmdsToPortCmds : Model -> List FileTree.OutCmd -> Cmd Msg
outCmdsToPortCmds model cmds =
    Cmd.batch (List.map (outCmdToCommand model) cmds)


outCmdToCommand : Model -> FileTree.OutCmd -> Cmd Msg
outCmdToCommand model cmd =
    let
        forPath tag path =
            command tag [ ( "path", E.string path ) ]
    in
    case cmd of
        FileTree.CmdOpenFolder ->
            command "openFolder" []

        FileTree.CmdReadDir path ->
            forPath "readDir" path

        FileTree.CmdReadFile path ->
            forPath "readFile" path

        FileTree.CmdWatchDir path ->
            forPath "watchDir" path

        FileTree.CmdUnwatchDir path ->
            forPath "unwatchDir" path

        FileTree.CmdCreateFile dir name ->
            command "createFile" [ ( "dir", E.string dir ), ( "name", E.string name ) ]

        FileTree.CmdCreateDir dir name ->
            command "createDir" [ ( "dir", E.string dir ), ( "name", E.string name ) ]

        FileTree.CmdRename path name ->
            command "renamePath" [ ( "path", E.string path ), ( "name", E.string name ) ]

        FileTree.CmdTrash path ->
            forPath "trashPath" path

        FileTree.CmdFocusEditInput ->
            focusSilently treeEditInputId

        FileTree.CmdFocusActive path ->
            focusSilently (treeItemId path)

        FileTree.CmdFocusDocument ->
            command "focusDocument" [ ( "id", E.string (documentFocusId model) ) ]

        FileTree.CmdOpenFocused path ->
            let
                openNow =
                    if model.treeBurst then
                        -- The cursor is on the move: wait for it to settle so
                        -- only the document it lands on is read and parsed.
                        Cmd.none

                    else
                        -- First move of a run: open straight away, so a single
                        -- press feels instant and only a held key coalesces.
                        outCmdToCommand model (FileTree.CmdReadFile path)
            in
            -- Always schedule the settle check. It opens the document when the
            -- run ends, and otherwise just marks the run as over.
            Cmd.batch
                [ openNow
                , Task.perform (\_ -> TreeOpenDue path) (Process.sleep treeOpenDelay)
                ]



keyDecoder : D.Decoder Msg
keyDecoder =
    D.map5 KeyDown
        (D.field "key" D.string)
        (D.field "metaKey" D.bool)
        (D.field "ctrlKey" D.bool)
        (D.field "shiftKey" D.bool)
        (D.field "altKey" D.bool)



-- SUBSCRIPTIONS


subscriptions : Model -> Sub Msg
subscriptions model =
    Sub.batch
        [ Ports.fromElectron FromElectron
        , Ports.editorMetrics MetricsMeasured
        , Browser.Events.onKeyDown keyDecoder
        , Browser.Events.onResize WindowResized
        , -- Background parse steps run one per painted frame, so a large
          -- document paints its first screen before the rest fills in.
          if model.parseProgress /= Nothing then
            Browser.Events.onAnimationFrame (\_ -> Frame)

          else
            Sub.none
        , case model.drag of
            Just _ ->
                Sub.batch
                    [ Browser.Events.onMouseMove
                        (D.map DividerMouseMove (D.field "clientX" D.float))
                    , Browser.Events.onMouseUp
                        (D.succeed DividerMouseUp)
                    ]

            Nothing ->
                Sub.none
        , -- A drag continues outside the editor, so it is followed on the
          -- document, and each frame may scroll further while it is held
          -- past an edge.
          if Editor.dragging model.editor then
            Sub.batch
                [ Browser.Events.onMouseMove
                    (D.map2 (\x y -> EditorMsg (Editor.PointerMoved x y))
                        (D.field "clientX" D.float)
                        (D.field "clientY" D.float)
                    )
                , Browser.Events.onMouseUp (D.succeed (EditorMsg Editor.PointerUp))
                , Browser.Events.onAnimationFrame (\_ -> EditorMsg Editor.AutoScrolled)
                ]

          else
            Sub.none
        ]



-- VIEW


pct : Float -> String
pct f =
    String.fromFloat (f * 100) ++ "%"



view : Model -> Html Msg
view model =
    let
        leftFraction =
            if model.leftSidebarVisible then
                model.sidebarFraction

            else
                0

        rightFraction =
            if model.rightSidebarVisible then
                model.rightSidebarFraction

            else
                0

        -- Editor/preview share whatever the sidebars leave behind.
        middleRegion =
            Basics.max 0 (1 - leftFraction - rightFraction)

        editorTrack =
            model.editorFraction * middleRegion

        -- Keyed cells preserve pane DOM when sidebars or modes change. Even
        -- a hidden pane keeps its cell, so grid columns match the children.
        -- lazy: keeps typing from rebuilding the tree/preview virtual DOM
        -- when their inputs haven't changed.
        leftSection =
            if model.leftSidebarVisible then
                [ ( "sidebar", ( pct model.sidebarFraction, Html.map FileTreeMsg (Html.Lazy.lazy FileTree.view model.fileTree) ) )
                , ( "sidebar-divider", ( "2px", Splits.viewDivider DividerMouseDown DividerDoubleClick DraggingSidebar ) )
                ]

            else
                []

        middleSection =
            [ ( "editor"
              , ( if model.layoutMode == Split then
                    pct editorTrack

                  else if model.layoutMode == EditorOnly then
                    "1fr"

                  else
                    "0px"
                , viewEditorPane model
                )
              )
            , ( "editor-divider"
              , ( if model.layoutMode == Split then
                    "2px"

                  else
                    "0px"
                , if model.layoutMode == Split then
                    Splits.viewDivider DividerMouseDown DividerDoubleClick DraggingEditor

                  else
                    text ""
                )
              )
            , ( "preview"
              , ( if model.layoutMode == EditorOnly then
                    "0px"

                  else
                    "1fr"
                , viewPreviewPane model
                )
              )
            ]

        rightSection =
            if model.rightSidebarVisible then
                [ ( "outline-divider", ( "2px", Splits.viewDivider DividerMouseDown DividerDoubleClick DraggingRightSidebar ) )
                , ( "outline", ( pct model.rightSidebarFraction, viewOutline model ) )
                ]

            else
                []

        sections =
            leftSection ++ middleSection ++ rightSection

        gridColumns =
            String.join " " (List.map (Tuple.second >> Tuple.first) sections)

        prefs =
            model.preferences
    in
    div []
        [ div
            ([ class "app-shell"
             , attribute "aria-busy"
                (if model.navigationBusy then
                    "true"

                 else
                    "false"
                )
             , classList
                [ ( "navigation-busy", model.navigationBusy )
                , ( "hide-pane-headers", not prefs.showPaneHeaders )
                , ( "preview-mono", prefs.previewUsesEditorFont )
                ]
             ]
                ++ (case Preferences.previewWidthPx prefs of
                        Just px ->
                            -- Elm's `style` cannot set a CSS custom property.
                            [ attribute "style" ("--preview-max-width: " ++ String.fromInt px ++ "px") ]

                        Nothing ->
                            []
                   )
            )
            [ viewTitleBar model
            , Html.Keyed.node "div"
                [ class "app-layout"
                , attribute "data-layout" (layoutName model.layoutMode)
                , classList [ ( "dragging", model.drag /= Nothing ) ]
                , style "grid-template-columns" gridColumns
                ]
                (List.map (Tuple.mapSecond (\( _, pane ) -> div [ class "layout-cell" ] [ pane ])) sections)
            ]
        , if Palette.isOpen model.palette then
            Html.map PaletteMsg (Palette.view model.preferences.palettePeek model.palette)

          else
            text ""
        , case model.errorMessage of
            Just message ->
                div [ class "error-banner", attribute "data-testid" "error-banner", onClick DismissError, title "Click to dismiss" ]
                    [ text message ]

            Nothing ->
                text ""
        ]


{-| The editor, with the find bar layered over it when it is open. -}
viewEditorPane : Model -> Html Msg
viewEditorPane model =
    div
        [ class "editor-pane-wrap"
        , style "display"
            (if model.layoutMode == PreviewOnly then
                "none"

             else
                "flex"
            )
        ]
        [ Html.map EditorMsg
            (Editor.view
                { highlights =
                    if Find.isOpen model.find then
                        Array.toList (Find.matches model.find)

                    else
                        []
                , activeHighlight =
                    if Find.isOpen model.find then
                        Find.activeMatch model.find

                    else
                        Nothing
                , status = countsLabel model.counts
                }
                model.editor
            )
        , if Find.isOpen model.find && model.layoutMode /= PreviewOnly then
            Html.map FindMsg (Find.view (Find.count model.find) model.find)

          else
            text ""
        ]


previewFindCmd : Int -> Model -> Cmd Msg
previewFindCmd delta model =
    command "previewFind"
        [ ( "opened", E.bool (model.layoutMode == PreviewOnly && Find.isOpen model.find) )
        , ( "query", E.string model.find.query )
        , ( "caseSensitive", E.bool model.find.caseSensitive )
        , ( "delta", E.int delta )
        , ( "limit", E.int Find.matchLimit )
        ]


viewPreviewPane : Model -> Html Msg
viewPreviewPane model =
    div
        ([ class "preview-pane-wrap"
         , attribute "data-render-generation" (String.fromInt model.debounceGeneration)
         , classList [ ( "pane-offscreen", model.layoutMode == EditorOnly ) ]
         ]
            ++ (if model.layoutMode == EditorOnly then
                    [ attribute "inert" "", attribute "aria-hidden" "true", style "width" (String.fromFloat (model.windowWidth * model.editorFraction) ++ "px") ]

                else
                    []
               )
        )
        [ Html.Lazy.lazy3 Preview.view model.editor.filePath model.frontmatter model.previewHtml
        , if model.layoutMode == PreviewOnly && Find.isOpen model.find then
            Html.map FindMsg (Find.view model.previewFindCount model.find)

          else
            text ""
        ]


viewLayoutSelector : Model -> Html Msg
viewLayoutSelector model =
    let
        segment mode label body icon =
            button
                ([ class "icon-button layout-segment"
                 , id ("layout-" ++ layoutName mode)
                 , attribute "data-testid" ("layout-" ++ layoutName mode)
                 , attribute "role" "radio"
                 , attribute "aria-label" label
                 , attribute "aria-checked"
                    (if model.layoutMode == mode then
                        "true"

                     else
                        "false"
                    )
                 , tabindex
                    (if model.layoutMode == mode then
                        0

                     else
                        -1
                    )
                 , onClick (SetLayoutMode mode)
                 , preventDefaultOn "keydown"
                    (D.field "key" D.string
                        |> D.map
                            (\key ->
                                case key of
                                    "ArrowRight" ->
                                        ( SetLayoutMode (nextLayout mode), True )

                                    "ArrowLeft" ->
                                        ( SetLayoutMode (nextLayout (nextLayout mode)), True )

                                    "Home" ->
                                        ( SetLayoutMode EditorOnly, True )

                                    "End" ->
                                        ( SetLayoutMode PreviewOnly, True )

                                    _ ->
                                        ( NoOp, False )
                            )
                    )
                 ]
                    ++ Tooltip.host (tipName mode)
                )
                [ icon 16
                , Tooltip.view (tipName mode)
                    { heading = label
                    , body = body
                    , shortcut = Just (keyBindingLabel model.layoutCycleKey)
                    }
                ]

        tipName mode =
            "layout-" ++ layoutName mode
    in
    div [ class "layout-selector", attribute "role" "radiogroup", attribute "aria-label" "Document layout" ]
        [ segment EditorOnly "Editor only" "Hide the preview and give the editor the full width." Icon.editorLayout
        , segment Split "Editor and preview" "Editor on the left, live preview on the right." Icon.splitLayout
        , segment PreviewOnly "Preview only" "Hide the editor and show only the rendered document." Icon.previewLayout
        ]


{-| The right sidebar: a clickable outline of the document's headings,
filtered to the configured maximum depth.
-}
viewOutline : Model -> Html Msg
viewOutline model =
    let
        entries =
            List.filter (\e -> e.level <= model.outlineMaxLevel) model.outline
    in
    div [ class "outline-pane", attribute "data-testid" "outline-pane" ]
        [ div [ class "pane-header" ]
            [ span [] [ text "Outline" ] ]
        , div [ class "outline-content" ]
            (if List.isEmpty entries then
                [ div [ class "outline-empty", attribute "data-testid" "outline-empty" ] [ text "No headings" ] ]

             else
                List.map viewOutlineEntry entries
            )
        ]


{-| Word, line and character counts, shown in the editor's pane header. -}
countsLabel : Counts -> String
countsLabel counts =
    let
        plural n word =
            String.fromInt n
                ++ " "
                ++ word
                ++ (if n == 1 then
                        ""

                    else
                        "s"
                   )
    in
    String.join " · " [ plural counts.words "word", plural counts.lines "line", plural counts.characters "character" ]


viewOutlineEntry : Markdown.OutlineEntry -> Html Msg
viewOutlineEntry entry =
    button
        [ class "outline-entry"
        , attribute "data-testid" "outline-entry"
        , attribute "data-heading-id" entry.id
        , class ("outline-level-" ++ String.fromInt entry.level)
        , onClick (ScrollToHeading entry.id)
        ]
        [ text entry.text ]


viewTitleBar : Model -> Html Msg
viewTitleBar model =
    div [ class "titlebar", attribute "data-testid" "titlebar" ]
        [ div [ class "titlebar-traffic-pad" ] []
        , div [ class "titlebar-title" ]
            [ span [ class "titlebar-app-name" ] [ text "Fence" ]
            , case model.editor.filePath of
                Just path ->
                    span []
                        [ span [ class "titlebar-separator" ] [ text " — " ]
                        , span [ class "titlebar-filename", attribute "data-testid" "titlebar-filename" ]
                            [ text
                                (baseName path
                                    ++ (if model.editor.dirtyState == Dirty then
                                            " *"

                                        else
                                            ""
                                       )
                                )
                            ]
                        ]

                Nothing ->
                    text ""
            ]
        , div [ class "titlebar-actions" ]
            [ viewLayoutSelector model
            , button
                ([ class "icon-button open-folder-btn"
                 , attribute "data-testid" "open-folder-button"
                 , attribute "aria-label" "Open folder"
                 , onClick (FileTreeMsg FileTree.OpenFolder)
                 ]
                    ++ Tooltip.host "open-folder"
                )
                [ Icon.folderPlus 16
                , Tooltip.view "open-folder"
                    { heading = "Open folder"
                    , body = "Choose a folder as the workspace; its Markdown files fill the sidebar."
                    , shortcut = Nothing
                    }
                ]
            , button
                ([ class "icon-button settings-btn", attribute "data-testid" "settings-button", onClick ToggleSettings ]
                    ++ Tooltip.host "settings"
                )
                [ Icon.settings 16
                , Tooltip.view "settings"
                    { heading = "Settings"
                    , body = "Theme, fonts, preview width, layout and shortcuts."
                    , shortcut = Nothing
                    }
                ]
            , if model.settingsOpen then
                Html.map settingsMsg (Settings.view model.editor.softWrap model)

              else
                text ""
            ]
        ]


main : Program D.Value Model Msg
main =
    Browser.element
        { init = init
        , update = update
        , subscriptions = subscriptions
        , view = view
        }
