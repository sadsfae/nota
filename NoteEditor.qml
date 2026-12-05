import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons as Commons
import qs.Ui
import "NoteStore.js" as Store

// Nota floating note window. A regular toplevel window (like Omacalc), so it can
// be dragged to another monitor or workspace; Hyprland floats it via a window
// rule. The shell drives show/hide through this plugin's own open()/close() and
// its `opened` property: summon() calls open(), hide() calls close(), and
// isPluginOpen() reads `opened`.
Item {
  id: root

  property var shell: null
  property var manifest: null

  readonly property string pluginId: (manifest && manifest.id) ? String(manifest.id) : "io.github.sadsfae.nota"
  readonly property string home: Quickshell.env("HOME")
  readonly property string configPath: home + "/.config/omarchy/nota.json"

  readonly property color textColor: Commons.Color.popups.text
  readonly property color surfaceColor: Commons.Color.popups.background
  readonly property color borderColor: Commons.Color.popups.border
  readonly property color accentColor: Commons.Color.accent

  property bool opened: false
  property bool restoring: false
  property bool saveAsOpen: false
  property bool saveError: false

  property string draft: ""
  property bool ready: false

  // dirty is computed from what is known to be on disk, so it also clears
  // when the user reverts to the last saved text without another write
  // (FileView.setText no-ops on equal content and never emits saved()).
  // An oversized draft counts as dirty: it cannot be written without losing
  // the part beyond the cap, and the user must shrink it or save elsewhere.
  readonly property bool oversizedDraft: Store.oversized(root.draft)
  readonly property bool dirty: root.ready && (Store.needsWrite(root.draft, root.lastSavedText) || root.oversizedDraft)

  // Content known to be on disk for the current note path.
  property string lastSavedText: ""
  // Text handed to the in-flight noteFile / exportFile write.
  property string pendingText: ""
  property string pendingExportText: ""
  // One-shot: skip the noteFile load that races the save-as write after the
  // default path switches (setPath starts an async read of the new path).
  property bool skipNextLoad: false
  // Hold a config-side defaultPath change while a draft is unsaved: the draft
  // stays bound to its original file until it is saved or discarded.
  property string pendingDefaultPath: ""
  // True while a held path switch is moving the write target to the new note;
  // edits stay disabled until the destination loads.
  property bool switchingPath: false
  // A write is in flight on noteFile; a second setText while one is in flight
  // cancels it and emits saved() for the superseded write, corrupting the
  // baseline.
  property bool writeInFlight: false
  // True while noteFile.setText is on the stack: a saved() arriving then
  // belongs to a canceled, superseded write.
  property bool inSetText: false
  // Text of the last failed write; FileView no-ops on rewriting it, so
  // flush must not start (or get stuck on) a retry until the text changes.
  property string lastFailedText: ""
  // True when the loaded note exceeds the write cap and is shown read-only.
  property bool oversizedNote: false
  // True when the destination exists but could not be read: it stays read-only
  // and unwritable so autosave cannot overwrite an unreadable note.
  property bool readFailed: false
  // Save-as target whose export must succeed before it becomes the default.
  property string pendingMakeDefault: ""
  // Exported text that must be confirmed on disk before it becomes the default.
  property string pendingDefaultText: ""
  // One export at a time: pendingMakeDefault and pendingExportText are single
  // slots, so an overlapping Save As would bind the readback to the wrong
  // request or adopt a destination whose save was never verified.
  property bool exportBusy: false

  property string defaultPath: ""
  property int autosaveMs: 400
  property bool rememberPosition: true
  property int cardWidth: 680
  property int cardHeight: 440

  property string saveAsPath: ""
  property bool saveAsMakeDefault: true

  readonly property string notePath: Store.expandPath(root.home, root.defaultPath)
  readonly property string noteName: Store.noteName(root.notePath)

  // --- Shell plugin contract ----------------------------------------------
  // summon() -> open(), hide() -> close(), isPluginOpen() reads `opened`.
  function open(payloadJson) {
    root.opened = true
    root.attach()
    Qt.callLater(function() {
      if (root.opened) { editor.forceActiveFocus(); editor.cursorPosition = editor.length }
    })
  }

  function close() {
    root.flushNow()
    root.opened = false
    root.saveAsOpen = false
  }

  function dismiss() { root.close() }

  function parseLoose(raw) {
    try { return JSON.parse(String(raw || "")) || {} } catch (e) { return {} }
  }

  function attach() {
    root.saveError = false
    configFile.reload()
  }

  function applyConfig(raw) {
    var cfg = Store.normalizeConfig(root.parseLoose(raw), root.home)
    if (cfg.defaultPath !== root.defaultPath) {
      // Bind the editable buffer to the loaded destination: hold the switch
      // while a draft is unsaved, and keep edits disabled until the
      // destination loads, so no edit is lost or autosaved over it.
      root.pendingDefaultPath = cfg.defaultPath
      if (!root.dirty) root.applyPendingPath()
    }
    root.autosaveMs = cfg.autosaveMs
    root.rememberPosition = cfg.rememberPosition
    root.ready = true
    // A dirty draft means the last write failed; keep the edits instead of
    // reloading the file and losing them.
    if (!root.dirty && !root.switchingPath) noteFile.reload()
  }

  // The held path change lands once the draft is saved or discarded. Deferred
  // (callLater) so the switch runs after the save callback completes and the
  // destination load cannot be discarded mid-write.
  onDirtyChanged: {
    if (!root.dirty && root.pendingDefaultPath) Qt.callLater(root.applyPendingPath)
  }

  function applyPendingPath() {
    if (!root.pendingDefaultPath) return
    root.switchingPath = true
    root.skipNextLoad = false
    root.defaultPath = root.pendingDefaultPath
    root.pendingDefaultPath = ""
  }

  function saveConfig() {
    configFile.setText(JSON.stringify({
      defaultPath: root.defaultPath,
      autosaveMs: root.autosaveMs,
      rememberPosition: root.rememberPosition
    }, null, 2))
  }

  function noteEdited() {
    saveTimer.restart()
  }

  // Paste at most what keeps the draft under the write cap, so a huge clipboard
  // cannot balloon the editor document. The single clipboard transfer still
  // happens once: Wayland offers no size metadata to check first.
  function pasteCapped() {
    if (editor.readOnly) return
    var budget = Store.MAX_BYTES - Store.utf8Length(root.draft)
    if (budget <= 0) return
    var text = Quickshell.clipboardText || ""
    if (text === "") return
    var paste = Store.clampBytes(text, budget)
    if (paste === "") return
    if (editor.selectionStart !== editor.selectionEnd)
      editor.remove(editor.selectionStart, editor.selectionEnd)
    editor.insert(editor.cursorPosition, paste)
  }

  function flush() {
    if (root.oversizedDraft) {
      root.saveError = true
      return
    }
    if (root.readFailed) {
      root.saveError = true
      return
    }
    if (!root.dirty || root.oversizedNote) return
    if (root.writeInFlight) return
    var text = Store.clampText(root.draft)
    // Only skip a retry of exactly the text a write just failed with; without
    // the saveError gate an empty edit would match the initial "" value.
    if (root.saveError && text === root.lastFailedText) return
    root.writeInFlight = true
    root.pendingText = text
    root.inSetText = true
    noteFile.setText(text)
    root.inSetText = false
  }

  function flushNow() {
    root.saveAsOpen = false
    root.flush()
  }

  function startSaveAs() {
    root.saveAsPath = root.notePath
    root.saveAsMakeDefault = true
    root.saveAsOpen = true
  }

  // Route the write to the typed target whether or not it becomes the default.
  function commitSaveAs(path, makeDefault) {
    if (root.exportBusy) return
    var raw = String(path || "").trim()
    if (!raw) { root.saveAsOpen = false; return }
    var target = Store.expandPath(root.home, raw)
    if (root.readFailed && target === root.notePath) {
      // The buffer is not the destination's content; never write it there.
      root.saveError = true
      root.saveAsOpen = false
      return
    }
    root.saveAsOpen = false
    root.pendingExportText = (root.oversizedNote || root.oversizedDraft) ? root.draft : Store.clampText(root.draft)
    if (target !== root.notePath) {
      // Repath first: the view's equal-content check would otherwise no-op a
      // write of unchanged text to the new path. preload: false keeps the
      // repath from starting a read that the write immediately cancels.
      root.exportBusy = true
      exportFile.path = ""
      exportFile.path = target
      exportFile.setText(root.pendingExportText)
    } else {
      root.pendingText = root.pendingExportText
      // Setting equal text makes FileView no-op (no saved/failed signal), which
      // would leave writeInFlight stuck; only touch the view when a write is
      // needed or already in flight.
      if (root.pendingText !== root.lastSavedText || root.writeInFlight) {
        root.writeInFlight = true
        root.inSetText = true
        noteFile.setText(root.pendingText)
        root.inSetText = false
      }
    }
    if (makeDefault && target !== root.defaultPath) {
      // Keep the previous default until the export is confirmed: the write
      // below is asynchronous, so a failed export must not retarget the note.
      root.pendingDefaultPath = ""
      root.pendingMakeDefault = target
    }
  }

  FileView {
    id: configFile
    path: root.configPath
    atomicWrites: true
    watchChanges: true
    printErrors: false
    onLoaded: root.applyConfig(text())
    onLoadFailed: root.applyConfig("")
  }

  FileView {
    id: noteFile
    path: root.notePath
    atomicWrites: true
    printErrors: false
    onLoaded: {
      if (root.skipNextLoad) { root.skipNextLoad = false; return }
      root.restoring = true
      var loaded = text()
      root.readFailed = false
      if (Store.oversized(loaded)) {
        // Show the note read-only with only the clamped prefix kept in the
        // buffer, so an oversized file cannot pin its whole content in the
        // shell. Save as is disabled for it: move or trim the note with a
        // regular editor.
        root.oversizedNote = true
        root.draft = Store.clampText(loaded)
        root.lastSavedText = root.draft
        editor.text = root.draft
      } else {
        root.oversizedNote = false
        root.draft = Store.clampText(loaded)
        root.lastSavedText = root.draft
        editor.text = root.draft
      }
      root.switchingPath = false
      root.restoring = false
      root.saveError = false
    }
    onLoadFailed: function(error) {
      if (root.skipNextLoad) { root.skipNextLoad = false; return }
      root.restoring = true
      root.oversizedNote = false
      if (error === FileViewError.FileNotFound) {
        // A missing note is a new note: the buffer starts empty and editable.
        root.readFailed = false
        root.draft = ""
        root.lastSavedText = ""
        editor.text = ""
      } else {
        // The file exists but could not be read: keep it read-only and refuse
        // writes, so autosave cannot overwrite a note it failed to load. The
        // previous file's buffer must not stay under this path's name.
        root.readFailed = true
        root.saveError = true
        root.draft = ""
        root.lastSavedText = ""
        editor.text = ""
      }
      root.switchingPath = false
      root.restoring = false
    }
    onSaved: {
      // A saved() arriving while setText is on the stack belongs to a
      // canceled, superseded write; the new write owns the state.
      if (root.inSetText) return
      root.writeInFlight = false
      // The completed write is by definition pendingText; dirty recompares
      // the live draft, so a revert during the write stays dirty and resaves.
      root.lastSavedText = root.pendingText
      root.saveError = false
      if (root.dirty) saveTimer.restart()
    }
    onSaveFailed: function(error) {
      root.writeInFlight = false
      root.lastFailedText = root.pendingText
      root.saveError = true
    }
  }

  FileView {
    id: exportFile
    atomicWrites: true
    preload: false
    printErrors: false
    onSaved: {
      if (root.pendingMakeDefault && exportFile.path === root.pendingMakeDefault) {
        // saved() is not proof the atomic replacement committed; re-read the
        // destination and verify its content before adopting the default.
        root.pendingDefaultText = root.pendingExportText
        verifyFile.path = ""
        verifyFile.path = exportFile.path
        root.saveError = false
      } else {
        // No default adoption follows this save; the export is finished.
        root.exportBusy = false
      }
    }
    onSaveFailed: function(error) {
      root.pendingMakeDefault = ""
      root.pendingDefaultText = ""
      root.exportBusy = false
      root.saveError = true
    }
  }

  FileView {
    id: verifyFile
    atomicWrites: true
    printErrors: false
    // preload must stay true: updatePath only starts a load when preload is
    // set, and the verification read is what confirms the export on disk.
    onLoaded: {
      if (root.pendingMakeDefault && text() === root.pendingDefaultText) {
        // Export confirmed on disk: adopt it as the default. The repath load
        // is skipped so edits made while the export ran are preserved; the
        // verified export text becomes the saved baseline.
        root.skipNextLoad = true
        root.lastSavedText = Store.clampText(root.pendingDefaultText)
        root.defaultPath = root.pendingMakeDefault
        root.pendingMakeDefault = ""
        root.pendingDefaultText = ""
        root.exportBusy = false
        root.saveConfig()
        root.saveError = false
      } else {
        root.pendingMakeDefault = ""
        root.pendingDefaultText = ""
        root.exportBusy = false
        root.saveError = true
      }
    }
    onLoadFailed: function(error) {
      root.pendingMakeDefault = ""
      root.pendingDefaultText = ""
      root.exportBusy = false
      root.saveError = true
    }
  }

  Timer {
    id: saveTimer
    interval: root.autosaveMs
    onTriggered: root.flush()
  }

  // A regular, floating window. Size is a hint; Hyprland floats it and the user
  // can drag it to any monitor or workspace. Position is remembered by the WM.
  FloatingWindow {
    id: window
    title: "Nota"
    visible: root.opened
    implicitWidth: root.cardWidth
    implicitHeight: root.cardHeight
    minimumSize: Qt.size(240, 160)
    color: "transparent"

    BorderSurface {
      anchors.fill: parent
      radius: Math.max(0, Style.cornerRadius)
      color: root.surfaceColor
      borderSpec: Border.flat(root.borderColor, 1)

      ColumnLayout {
        anchors.fill: parent
        anchors.margins: Style.space(10)
        spacing: Style.space(8)

        RowLayout {
          Layout.fillWidth: true
          spacing: Style.spacing.md

          Text {
            textFormat: Text.PlainText
            text: root.noteName
            color: root.textColor
            font.family: Style.font.family
            font.pixelSize: Style.font.title
            font.bold: true
            elide: Text.ElideMiddle
            Layout.fillWidth: true
            Layout.alignment: Qt.AlignVCenter
          }

          Text {
            textFormat: Text.PlainText
            visible: root.dirty && !root.saveError
            text: qsTr("Unsaved")
            color: root.accentColor
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            Layout.alignment: Qt.AlignVCenter
          }

          Text {
            textFormat: Text.PlainText
            visible: root.saveError
            text: qsTr("Save failed")
            color: Commons.Color.urgent
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            Layout.alignment: Qt.AlignVCenter
          }

          Text {
            textFormat: Text.PlainText
            visible: root.oversizedNote
            text: qsTr("Too large")
            color: Commons.Color.urgent
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            Layout.alignment: Qt.AlignVCenter
          }

          Button {
            text: qsTr("Save as...")
            enabled: !root.oversizedNote
            onClicked: root.startSaveAs()
            Layout.alignment: Qt.AlignVCenter
          }

          Button {
            text: qsTr("Close")
            onClicked: root.dismiss()
            Layout.alignment: Qt.AlignVCenter
          }
        }

        // TextArea is not scrollable by itself (Qt docs); the ScrollView makes
        // long notes scrollable with the wheel and keeps the caret in view.
        // No scrollbar is shown: the note area is a clean editor.
        ScrollView {
          Layout.fillWidth: true
          Layout.fillHeight: true
          clip: true
          ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
          ScrollBar.vertical.policy: ScrollBar.AlwaysOff

          TextArea {
            id: editor
            readOnly: root.switchingPath || root.oversizedNote || root.readFailed
            wrapMode: TextEdit.Wrap
            selectByMouse: true
            color: root.textColor
            selectionColor: root.accentColor
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            placeholderText: qsTr("Note")
            placeholderTextColor: Qt.alpha(root.textColor, 0.5)
            onTextChanged: {
              if (root.restoring) return
              root.draft = editor.text
              root.noteEdited()
            }
            Keys.onPressed: function(event) {
              if (event.key === Qt.Key_Escape) {
                root.dismiss()
                event.accepted = true
              } else if ((event.modifiers & Qt.ControlModifier)
                         && (event.key === Qt.Key_V)) {
                // Both Ctrl+V and Ctrl+Shift+V go through the capped paste; the
                // TextArea is plain, so the clipboard text is all it would
                // insert anyway. Keep Ctrl+Shift+V explicit because Qt does not
                // bind it.
                root.pasteCapped()
                event.accepted = true
              }
            }
          }
        }
      }

      SaveDialog {
        id: saveAs
        anchors.fill: parent
        visible: root.saveAsOpen
        path: root.saveAsPath
        makeDefault: root.saveAsMakeDefault
        onCommit: function(path, makeDefault) { root.commitSaveAs(path, makeDefault) }
        onCancel: root.saveAsOpen = false
      }
    }
  }
}
