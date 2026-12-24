import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// SSH tunnel manager for the bar. Each tunnel is an `ssh -N -L` port forward run as a
// transient systemd --user service (see scripts/tunnel-ctl.sh), so it survives the
// shell restarting and is restarted by systemd when it drops. Design rules: DESIGN.md
// in omarchy-conduit-vpn.
//
//   bar icon      : open the list
//   row switch    : start / stop the tunnel (Enter)
//   row copy icon : copy 127.0.0.1:<port> (tunnel is up) (c)
//   row gear      : edit or delete (Right, or click the row)
//   header +      : add a tunnel (a)
Panel {
  id: root
  moduleName: "io.github.andriar.conduit-tunnel"
  ipcTarget: "io.github.andriar.conduit-tunnel"
  manageIpc: false

  readonly property int refreshSec: Math.max(1, Number(setting("refreshIntervalSec", 3)))

  // [{ id, name, target, localPort, remoteHost, remotePort }] saved in tunnels.json
  property var tunnels: []
  // id -> { active, sub, restarts, since, listening, reason } from the status script
  property var states: ({})
  property double nowMs: 0
  property string busyId: ""

  // "list" | "edit"
  property string view: "list"
  property string editId: ""
  property string formError: ""
  property string formNote: ""
  property bool pasteError: false
  property bool saving: false
  property bool confirmDelete: false
  property bool startAfterSave: false

  property string statusText: ""
  property bool statusError: false

  // For "tunnel dropped" notifications: only a tunnel that was up and that the user
  // did not stop on purpose counts.
  property var prevState: ({})
  property var manualStop: ({})

  // "Start automatically": nothing starts until there is a network, and each tunnel is
  // tried once per session.
  property bool online: false
  property var autostartTried: ({})
  property var autostartRetry: ({})   // id -> { n, at }: tunnels autostart started and may retry
  property bool autostartForm: false
  property bool askPasswordForm: false

  readonly property string i18nDir: String(Qt.resolvedUrl("i18n")).replace(/^qs:\/\//, "")
  readonly property string scriptsDir: String(Qt.resolvedUrl("scripts")).replace(/^file:\/\//, "")
  Commons.Translations { id: strings; directory: root.i18nDir }

  readonly property Item nameFieldItem: panel.loadedContent ? panel.loadedContent.nameField : null
  readonly property Item serverFieldItem: panel.loadedContent ? panel.loadedContent.serverField : null
  readonly property Item localFieldItem: panel.loadedContent ? panel.loadedContent.localField : null
  readonly property Item hostFieldItem: panel.loadedContent ? panel.loadedContent.hostField : null
  readonly property Item portFieldItem: panel.loadedContent ? panel.loadedContent.portField : null

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  // Words are set in a sans; addresses and ports keep the bar's monospace.
  readonly property string fontFamily: "Adwaita Sans"
  readonly property string monoFamily: bar ? bar.fontFamily : Style.font.family

  // The list view: sections and rows (see Model.arrange), and the tunnel the keyboard is on.
  property var placeMemo: ({})
  property string cursorId: ""
  readonly property var items: Model.arrange(tunnels, function(t) {
    if (states[t.id] === undefined) return ""
    if (isProblem(t)) return "attention"
    return Model.isRunning(stateOfId(t.id)) ? "running" : "stopped"
  }, placeMemo)
  readonly property var rowIds: items.filter(function(x) { return x.type === "row" }).map(function(x) { return x.id })

  readonly property var upNames: {
    var names = []
    for (var i = 0; i < tunnels.length; i++)
      if (Model.stateOf(states[tunnels[i].id]) === "up") names.push(tunnels[i].name)
    return names
  }
  readonly property bool anyUp: upNames.length > 0
  readonly property bool anyConnecting: {
    for (var i = 0; i < tunnels.length; i++)
      if (Model.stateOf(states[tunnels[i].id]) === "connecting") return true
    return false
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---- helpers -------------------------------------------------------------

  function tunnelById(id) {
    for (var i = 0; i < tunnels.length; i++) if (tunnels[i].id === id) return tunnels[i]
    return null
  }

  // A tunnel by id or by exact name (for the IPC commands below).
  function findTunnel(key) {
    for (var i = 0; i < tunnels.length; i++)
      if (tunnels[i].id === key || tunnels[i].name === key) return tunnels[i]
    return null
  }

  // Number of tunnels that are up, shown as a dot numeral in the header.
  readonly property int upCount: {
    var n = 0
    for (var i = 0; i < tunnels.length; i++) if (Model.stateOf(states[tunnels[i].id]) === "up") n++
    return n
  }

  // Status light shape for a tunnel state: a failed tunnel or a busy port is a fault.
  function ledOf(st) {
    if (st === "up") return "up"
    if (st === "connecting") return "connecting"
    if (st === "failed" || st === "conflict") return "fault"
    return "down"
  }

  function stateOfId(id) {
    return Model.stateOf(states[id])
  }

  function setStatus(text, isError) {
    root.statusText = text
    root.statusError = isError
  }

  function reasonText(t, s) {
    var key = Model.reasonKey(s ? s.reason : "")
    if (key === "") return ""
    if (key === "reason.hostKey") return strings.t(key).arg(t.target)
    if (key === "reason.generic") return strings.t(key).arg(s.reason)
    return strings.t(key)
  }

  function uptimeText(s) {
    var u = Model.uptime(Math.floor(root.nowMs / 1000), s ? s.since : 0)
    if (!u) return ""
    var text = strings.t(u.key)
    if (u.a !== undefined) text = text.arg(u.a)
    if (u.b !== undefined) text = text.arg(u.b)
    return text
  }

  // The second line of a row: words, and the address set apart in monospace.
  function detailOf(t) {
    var s = root.states[t.id]
    var st = Model.stateOf(s)
    var why = root.reasonText(t, s)
    if (st === "up") return { text: root.uptimeText(s) || strings.t("state.connected"), address: Model.address(t) }
    if (st === "failed") return { text: why !== "" ? why : strings.t("state.failed"), address: "" }
    if (st === "conflict") return { text: strings.t("state.portBusy").arg(t.localPort), address: "" }
    if (st === "connecting") return why !== "" ? { text: why, address: "" } : { text: strings.t("state.connecting"), address: Model.address(t) }
    return { text: "", address: Model.address(t) }
  }

  function moveCursor(dy) {
    var n = root.rowIds.length
    if (n === 0) return
    var i = root.rowIds.indexOf(root.cursorId)
    root.cursorId = root.rowIds[i < 0 ? 0 : Math.max(0, Math.min(n - 1, i + dy))]
  }

  function isProblem(t) {
    var st = root.stateOfId(t.id)
    if (st === "failed" || st === "conflict") return true
    return st === "connecting" && root.reasonText(t, root.states[t.id]) !== ""
  }

  // ---- status polling ------------------------------------------------------

  function refresh() {
    if (pollProc.running || !root.loaded) return
    var specs = []
    for (var i = 0; i < tunnels.length; i++) specs.push(tunnels[i].id + ":" + tunnels[i].localPort)
    pollProc.environment = { "SPECS": specs.join(" ") }
    pollProc.running = true
  }

  property bool loaded: false

  function runAutostart() {
    if (ctlProc.running || !root.loaded || root.saving) return
    var due = Model.dueForAutostart(root.tunnels, root.states, root.online, root.autostartTried)
    if (due.length === 0) return
    var t = root.tunnelById(due[0])
    root.autostartTried[t.id] = true
    if (root.runCtl("start", t, true)) root.autostartRetry[t.id] = { n: 0, at: Date.now() }
  }

  // A tunnel autostart started that failed because the server was unreachable is tried again a few times.
  function runAutostartRetry() {
    if (ctlProc.running || !root.loaded || root.saving) return
    var id = Model.retryDue(root.tunnels, root.states, root.online, root.autostartRetry, Date.now())
    if (id === "") return
    var t = root.tunnelById(id)
    var n = root.autostartRetry[id].n + 1
    if (root.runCtl("start", t, true)) root.autostartRetry[id] = { n: n, at: Date.now() }
  }

  function onPolled(text) {
    root.states = Model.parsePoll(text)
    root.online = Model.parseOnline(text)
    root.nowMs = Date.now()
    var handled = Model.handledThisSession(root.tunnels, root.states)
    for (var h = 0; h < handled.length; h++) root.autostartTried[handled[h]] = true
    var dropped = Model.detectDrops(root.tunnels, root.states, root.prevState, root.manualStop, root.busyId)
    for (var i = 0; i < dropped.length; i++) {
      var t = root.tunnelById(dropped[i])
      root.notify(strings.t("notice.droppedTitle"),
        strings.t("notice.dropped").arg(t.name).arg(root.reasonText(t, root.states[t.id])), true)
    }
    for (var k in root.autostartRetry) if (Model.stateOf(root.states[k]) === "up") delete root.autostartRetry[k]
    root.runAutostart()
    root.runAutostartRetry()
  }

  // Names are the user's own text, but may come from a pasted command: "--" stops a leading "-"
  // being read as an option, and markup is escaped for notification daemons that render it.
  function notify(summary, body, critical, timeoutMs) {
    var esc = function(x) { return String(x).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;") }
    var cmd = ["notify-send"]
    if (critical) cmd.push("-u", "critical")
    if (timeoutMs) cmd.push("-t", String(timeoutMs))
    cmd.push("--", esc(summary), esc(body))
    Quickshell.execDetached(cmd)
  }

  // ---- start / stop --------------------------------------------------------

  function runCtl(act, t, fromAutostart) {
    if (ctlProc.running || !t) return false
    // Anything the user does with a tunnel ends autostart's retries for it.
    if (fromAutostart !== true) delete root.autostartRetry[t.id]
    // Whatever the user (or IPC) does with a tunnel, autostart has no say in it any more this session.
    root.autostartTried[t.id] = true
    root.busyId = t.id
    setStatus("", false)
    root.manualStop[t.id] = act === "stop"
    ctlProc.command = ["bash", root.scriptsDir + "/tunnel-ctl.sh", act]
    ctlProc.environment = {
      "TID": t.id, "TARGET": t.target, "LP": String(t.localPort),
      "RH": t.remoteHost, "RP": String(t.remotePort),
      "ASKPASS": t.askPassword === true ? "1" : ""
    }
    ctlProc.running = true
    return true
  }

  function toggleTunnel(t) {
    runCtl(Model.isRunning(root.stateOfId(t.id)) ? "stop" : "start", t)
  }

  function copyAddress(t) {
    var addr = Model.address(t)
    Quickshell.execDetached(["wl-copy", addr])
    root.notify("Conduit", strings.t("notice.copied").arg(addr), false, 2000)
  }

  // ---- add / edit ----------------------------------------------------------

  function openEdit(id) {
    root.editId = id
    root.formError = ""
    root.formNote = ""
    root.pasteError = false
    root.confirmDelete = false
    root.view = "edit"
    Qt.callLater(function() { root.fillForm(id) })
  }

  function fillForm(id) {
    if (root.view !== "edit") return
    if (!nameFieldItem || !serverFieldItem || !localFieldItem || !hostFieldItem || !portFieldItem) {
      Qt.callLater(function() { root.fillForm(id) })
      return
    }
    var t = id !== "" ? root.tunnelById(id) : null
    nameFieldItem.text = t ? t.name : ""
    serverFieldItem.text = t ? t.target : ""
    localFieldItem.text = t ? String(t.localPort) : ""
    hostFieldItem.text = t ? t.remoteHost : ""
    portFieldItem.text = t ? String(t.remotePort) : ""
    root.autostartForm = t ? t.autostart === true : false
    root.askPasswordForm = t ? t.askPassword === true : false
    nameFieldItem.forceActiveFocus()
  }

  function closeEdit() {
    root.view = "list"
    root.confirmDelete = false
    root.formError = ""
    root.formNote = ""
    root.pasteError = false
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }

  function summaryText() {
    if (!nameFieldItem) return ""
    var server = String(serverFieldItem.text).trim()
    var host = String(hostFieldItem.text).trim()
    if (server === "" || host === "" || String(localFieldItem.text) === "" || String(portFieldItem.text) === "") return ""
    return strings.t("form.summary").arg(localFieldItem.text).arg(host).arg(portFieldItem.text).arg(server)
  }

  // The SSH server field got a whole `ssh -L ...` command: read it into the fields.
  // The text is only parsed (see Model.parseSshCommand). It is never run.
  function applyPaste(text) {
    var r = Model.parseSshCommand(text)
    if (!r.ok) {
      root.formNote = ""
      root.pasteError = true
      root.formError = r.arg !== undefined ? strings.t(r.error).arg(r.arg) : strings.t(r.error)
      return
    }
    root.pasteError = false
    root.formError = ""
    serverFieldItem.text = r.target
    localFieldItem.text = String(r.localPort)
    hostFieldItem.text = r.remoteHost
    portFieldItem.text = String(r.remotePort)
    if (String(nameFieldItem.text).trim() === "") nameFieldItem.text = r.name
    var notes = [strings.t("paste.ok")]
    for (var i = 0; i < r.notes.length; i++) notes.push(strings.t(r.notes[i]))
    root.formNote = notes.join(" ")
  }

  function saveForm(startAfter) {
    if (saveProc.running || !nameFieldItem) return
    var candidate = {
      id: root.editId !== "" ? root.editId : Model.newId(root.tunnels.map(function(x) { return x.id })),
      name: String(nameFieldItem.text).trim(),
      target: String(serverFieldItem.text).trim(),
      localPort: String(localFieldItem.text).trim(),
      remoteHost: String(hostFieldItem.text).trim(),
      remotePort: String(portFieldItem.text).trim(),
      askPassword: root.askPasswordForm,
      // A tunnel that asks for a password never starts by itself.
      autostart: root.autostartForm && !root.askPasswordForm
    }
    var key = Model.validate(candidate, root.tunnels)
    if (key !== "") {
      root.formError = key === "val.portTaken" ? strings.t(key).arg(candidate.localPort) : strings.t(key)
      return
    }
    candidate.localPort = Number(candidate.localPort)
    candidate.remotePort = Number(candidate.remotePort)
    // "Start automatically" applies from the next session. Saving must not start the tunnel
    // behind the user's back; "Save & Start" is the way to start it now.
    root.autostartTried[candidate.id] = true

    var list = root.tunnels.slice()
    var found = false
    for (var i = 0; i < list.length; i++) if (list[i].id === candidate.id) { list[i] = candidate; found = true }
    if (!found) list.push(candidate)

    root.formError = ""
    root.formNote = ""
    root.pasteError = false
    root.saving = true
    root.tunnels = list
    root.startAfterSave = startAfter === true
    root.pendingStart = candidate.id
    root.persist()
  }

  property string pendingStart: ""

  // A save or delete that arrives while another save is running is not lost: it runs right after.
  property bool persistQueued: false
  // Likewise a start/restart requested while another control command is running.
  property var queuedCtl: null

  function persist() {
    if (saveProc.running) { root.persistQueued = true; return }
    saveProc.environment = { "TUNNELS_JSON": JSON.stringify(root.tunnels, null, 2) }
    saveProc.running = true
  }

  function deleteFromForm() {
    if (!root.confirmDelete) { root.confirmDelete = true; return }
    var t = root.tunnelById(root.editId)
    if (!t) { closeEdit(); return }
    // Stop it first so no orphan service keeps a port open.
    root.manualStop[t.id] = true
    stopThenForget.environment = { "TID": t.id }
    stopThenForget.running = true
  }

  // ---- reopen -------------------------------------------------------------

  onOpenedChanged: if (opened) {
    view = "list"
    placeMemo = ({})
    cursorId = ""
    setStatus("", false)
    refresh()
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }

  Component.onCompleted: loadProc.running = true

  // ---- processes -----------------------------------------------------------

  Process {
    id: loadProc
    command: ["bash", "-c", "cat \"${XDG_CONFIG_HOME:-$HOME/.config}/omarchy-conduit-tunnel/tunnels.json\" 2>/dev/null"]
    stdout: StdioCollector {
      onStreamFinished: {
        var raw = []
        var unreadable = false
        var body = String(text).trim()
        if (body !== "") {
          try { raw = JSON.parse(body) } catch (e) { raw = []; unreadable = true }
        }
        root.tunnels = Model.clean(raw)
        // A file that does not parse, or entries that did not validate, would be lost for good
        // by the next save. Keep a copy first and say so.
        var lost = unreadable || (Array.isArray(raw) && raw.length > root.tunnels.length) || (body !== "" && !Array.isArray(raw))
        if (lost) {
          backupProc.running = true
          root.notify("Conduit", strings.t("notice.loadRepaired"), true)
        }
        root.loaded = true
        root.refresh()
      }
    }
  }

  Process {
    id: backupProc
    command: [
      "bash", "-c",
      "umask 077; d=\"${XDG_CONFIG_HOME:-$HOME/.config}/omarchy-conduit-tunnel\"; " +
      "cp \"$d/tunnels.json\" \"$d/tunnels.json.bak.$(date +%s)\" 2>/dev/null; true"
    ]
  }

  Process {
    id: saveProc
    // The file holds hostnames, so it is private to the user (umask 077) and replaced atomically.
    command: [
      "bash", "-c",
      "umask 077; d=\"${XDG_CONFIG_HOME:-$HOME/.config}/omarchy-conduit-tunnel\"; mkdir -p \"$d\" && " +
      "tmp=$(mktemp \"$d/.tunnels.XXXXXX\") && printf '%s\\n' \"$TUNNELS_JSON\" > \"$tmp\" && mv \"$tmp\" \"$d/tunnels.json\""
    ]
    onExited: function(exitCode) {
      root.saving = false
      var again = root.persistQueued
      root.persistQueued = false
      if (again) root.persist()
      if (exitCode !== 0) {
        root.notify("Conduit", strings.t("notice.saveFailed"), true)
        loadProc.running = true
        return
      }
      var id = root.pendingStart
      root.pendingStart = ""
      root.closeEdit()
      var t = root.tunnelById(id)
      if (t && (root.startAfterSave || Model.isRunning(root.stateOfId(id)))) {
        // A running tunnel is restarted so the new settings take effect.
        if (!root.runCtl("restart", t)) root.queuedCtl = { act: "restart", id: t.id }
      }
      root.refresh()
    }
  }

  Process {
    id: stopThenForget
    command: ["bash", "-c", "bash \"$1/tunnel-ctl.sh\" stop", "_", root.scriptsDir]
    onExited: function(exitCode) {
      root.tunnels = root.tunnels.filter(function(t) { return t.id !== root.editId })
      root.persist()
      root.closeEdit()
      root.refresh()
    }
  }

  Process {
    id: pollProc
    command: ["bash", root.scriptsDir + "/tunnel-status.sh"]
    stdout: StdioCollector {
      onStreamFinished: root.onPolled(text)
    }
  }

  Process {
    id: ctlProc
    stderr: StdioCollector {
      id: ctlErr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      var id = root.busyId
      root.busyId = ""
      if (exitCode !== 0) {
        var t = root.tunnelById(id)
        var msg = strings.t("notice.startFailed").arg(t ? t.name : id).arg(String(ctlErr.text).trim().substring(0, 160))
        root.setStatus(msg, true)
        root.notify("Conduit", msg, true)
      }
      var q = root.queuedCtl
      root.queuedCtl = null
      if (q) { var qt = root.tunnelById(q.id); if (qt) root.runCtl(q.act, qt) }
      root.refresh()
    }
  }

  Timer {
    interval: root.refreshSec * 1000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  // Command line and keybinding access:
  //   omarchy-shell io.github.andriar.conduit-tunnel start "<name or id>"
  //   omarchy-shell io.github.andriar.conduit-tunnel stop "<name or id>"
  //   omarchy-shell io.github.andriar.conduit-tunnel status
  ShellIpc {
    target: root.ipcTarget

    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }

    function start(key: string): string {
      var t = root.findTunnel(key)
      if (!t) return "unknown tunnel: " + key
      if (Model.isRunning(root.stateOfId(t.id))) return "already running: " + t.name
      if (!root.runCtl("start", t)) return "busy, try again"
      return "starting " + t.name
    }

    function stop(key: string): string {
      var t = root.findTunnel(key)
      if (!t) return "unknown tunnel: " + key
      if (!root.runCtl("stop", t)) return "busy, try again"
      return "stopping " + t.name
    }

    function status(): string {
      var lines = []
      for (var i = 0; i < root.tunnels.length; i++) {
        var t = root.tunnels[i]
        lines.push(t.id + "\t" + t.name + "\t" + root.stateOfId(t.id) + "\t" + Model.address(t) + "\t" + (t.autostart ? "autostart" : "") + "\t" + (t.askPassword ? "askpass" : ""))
      }
      return lines.join("\n")
    }
  }

  // ---- bar icon ------------------------------------------------------------

  ConduitBarIcon {
    id: button
    anchors.fill: parent
    bar: root.bar
    icon: "tunnel"
    active: root.anyUp
    activeColor: root.foreground
    opacity: root.busyId !== "" || root.anyConnecting ? 0.5 : (root.anyUp ? 1.0 : 0.7)
    tooltipText: root.anyUp
      ? strings.t("bar.up").arg(root.upNames.join(", "))
      : (root.anyConnecting ? strings.t("bar.connecting") : strings.t("bar.down"))
    onPressed: function(buttonCode) { root.toggle() }
  }

  // ---- popup ---------------------------------------------------------------

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    padding: Style.space(24)
    contentWidth: panel.fittedContentWidth(Style.space(432))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(552))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias nameField: nameField
      property alias serverField: serverField
      property alias localField: localField
      property alias hostField: hostField
      property alias portField: portField
      implicitHeight: column.implicitHeight
      anchors.fill: parent
      // The text fields own the keyboard while the form is open.
      blocked: root.view !== "list"
      onCloseRequested: root.close()
      onMoveRequested: function(dx, dy) {
        if (blank.visible) { blank.actionFocused = true; return }
        // Right opens the settings of the selected tunnel.
        if (dx > 0 && root.cursorId !== "") root.openEdit(root.cursorId)
        else if (dy !== 0) root.moveCursor(dy)
      }
      onActivateRequested: {
        var t = root.tunnelById(root.cursorId)
        if (blank.visible) blank.activate()
        else if (t) root.toggleTunnel(t)
      }
      onTextKey: function(key) {
        var t = root.tunnelById(root.cursorId)
        if (key === "a") root.openEdit("")
        else if (key === "c" && t && root.stateOfId(t.id) === "up") root.copyAddress(t)
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        width: parent.width
        // The panel's padding is the only inset: everything starts at the same edge.
        spacing: Style.space(18)

        // A short fade when the view changes (list <-> add/edit), so the swap is not a hard cut.
        Connections {
          target: root
          function onViewChanged() { viewFade.restart() }
        }
        NumberAnimation {
          id: viewFade
          target: column
          property: "opacity"
          from: 0; to: 1
          duration: Style.duration(160)
          easing.type: Easing.OutCubic
        }

        // ================= list view =================

        Item {
          visible: root.view === "list"
          width: parent.width
          height: addButton.implicitHeight

          Text {
            id: listTitle
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: strings.t("list.title")
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Math.round(Style.font.title * 1.2)
            font.weight: Font.DemiBold
          }
          ConduitDotNumeral {
            id: count
            visible: !blank.visible
            anchors.left: listTitle.right
            anchors.leftMargin: Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            slots: String(Math.min(99, root.upCount)).length
            pitch: Style.space(5)
            lit: root.foreground
            text: String(Math.min(99, root.upCount))
          }
          Text {
            visible: !blank.visible
            anchors.left: count.right
            anchors.leftMargin: Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: strings.t("list.ofRunning").arg(Commons.I18n.formatNumber(root.tunnels.length))
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          ConduitIconButton {
            id: addButton
            anchors.right: parent.right
            anchors.rightMargin: -(width - Style.space(18)) / 2
            anchors.verticalCenter: parent.verticalCenter
            icon: "plus"
            tooltipText: strings.t("tip.add")
            foreground: root.foreground
            fontFamily: root.fontFamily
            onClicked: root.openEdit("")
          }
        }

        Text {
          id: statusMessage
          visible: root.view === "list" && root.statusText !== ""
          onTextChanged: if (text !== "") statusFade.restart()
          NumberAnimation { id: statusFade; target: statusMessage; property: "opacity"; from: 0; to: 1; duration: Style.duration(160); easing.type: Easing.OutCubic }
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.WordWrap
          color: root.foreground
          font.bold: root.statusError
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          text: root.statusText
        }

        ConduitEmptyState {
          id: blank
          onVisibleChanged: actionFocused = false
          visible: root.view === "list" && (!root.loaded || root.tunnels.length === 0)
          width: parent.width
          kind: root.loaded ? "empty" : "loading"
          icon: "tunnel"
          title: root.loaded ? strings.t("list.emptyTitle") : strings.t("list.loading")
          hint: strings.t("list.emptyHint")
          actionText: strings.t("list.add")
          ambient: root.opened
          foreground: root.foreground
          fontFamily: root.fontFamily
          onAction: root.openEdit("")
        }

        Flickable {
          id: list
          visible: root.view === "list" && !blank.visible
          // The hover fill reaches 12 px past the text, so the list does too.
          x: -Style.space(12)
          width: parent.width + Style.space(24)
          height: Math.min(contentHeight, Style.space(432))
          contentHeight: rows.implicitHeight
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          // Scroll just enough to show a row the keyboard moved to.
          function reveal(item) {
            if (item.y < contentY) contentY = item.y
            else if (item.y + item.height > contentY + height) contentY = item.y + item.height - height
          }

          Column {
            id: rows
            x: Style.space(12)
            width: list.width - Style.space(24)

            Repeater {
              // A count, not the array, so a poll does not rebuild the rows.
              model: root.items.length

              delegate: Item {
                id: row
                required property int index
                readonly property var item: root.items[index] || ({ type: "row", id: "" })
                readonly property bool label: item.type === "section"
                readonly property var tunnel: label ? null : root.tunnelById(item.id)
                readonly property string st: tunnel ? root.stateOfId(tunnel.id) : "down"
                readonly property var info: tunnel ? root.detailOf(tunnel) : ({ text: "", address: "" })
                readonly property bool fault: tunnel !== null && root.isProblem(tunnel)
                readonly property bool busy: tunnel !== null && (root.busyId === tunnel.id || st === "connecting")
                readonly property bool selected: tunnel !== null && root.cursorId === tunnel.id
                readonly property bool hot: tunnel !== null && (hover.hovered || selected)
                onSelectedChanged: if (selected) list.reveal(row)

                width: rows.width
                height: label ? (index === 0 ? Style.space(24) : Style.space(42)) : Math.max(Style.space(48), body.implicitHeight + Style.space(12))

                ConduitSectionLabel {
                  visible: row.label
                  anchors.bottom: parent.bottom
                  text: row.label ? strings.t("section." + row.item.name) : ""
                  foreground: root.foreground
                  font.family: root.fontFamily
                }

                Rectangle {
                  visible: !row.label
                  anchors.fill: parent
                  anchors.leftMargin: -Style.space(12)
                  anchors.rightMargin: -Style.space(12)
                  radius: Style.space(12)
                  color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, row.hot ? 0.07 : 0)
                  Behavior on color { ColorAnimation { duration: Style.duration(90) } }
                }

                HoverHandler { id: hover }
                MouseArea {
                  anchors.fill: parent
                  enabled: !row.label
                  onClicked: root.openEdit(row.item.id)
                }

                // The fault light sits in the margin, so every name starts at the same edge.
                ConduitStatusLED {
                  visible: row.fault
                  x: -Style.space(12)
                  anchors.verticalCenter: parent.verticalCenter
                  size: Style.space(9)
                  ink: root.foreground
                  signal: root.urgent
                  state_: row.st === "connecting" ? "connecting" : "fault"
                  ambient: root.opened
                }

                Column {
                  id: body
                  visible: !row.label
                  anchors.left: parent.left
                  anchors.right: controls.left
                  anchors.rightMargin: Style.space(12)
                  anchors.verticalCenter: parent.verticalCenter

                  Text {
                    textFormat: Text.PlainText
                    width: parent.width
                    elide: Text.ElideRight
                    text: row.tunnel ? row.tunnel.name : ""
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.weight: Font.Medium
                  }
                  Row {
                    width: parent.width
                    Text {
                      id: words
                      textFormat: Text.PlainText
                      // What went wrong is read in full; everything else stays on one line.
                      width: row.fault ? parent.width : Math.min(implicitWidth, parent.width - address.width)
                      wrapMode: row.fault ? Text.WordWrap : Text.NoWrap
                      maximumLineCount: row.fault ? 3 : 1
                      elide: Text.ElideRight
                      text: row.info.text
                      color: row.fault ? root.foreground : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.bodySmall
                    }
                    Text {
                      id: address
                      textFormat: Text.PlainText
                      text: row.info.address === "" ? "" : (words.text === "" ? "" : " · ") + row.info.address
                      width: implicitWidth
                      color: root.dim
                      font.family: root.monoFamily
                      font.pixelSize: Style.font.bodySmall
                    }
                  }
                }

                Row {
                  id: controls
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(6)

                  // A row shows its switch; copy and settings come with hover or the keyboard.
                  ConduitIconButton {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: row.hot && row.st === "up"
                    icon: "copy"
                    tooltipText: strings.t("tip.copy")
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    onClicked: root.copyAddress(row.tunnel)
                  }
                  ConduitIconButton {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: row.hot
                    icon: "gear"
                    tooltipText: strings.t("tip.settings")
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    onClicked: root.openEdit(row.tunnel.id)
                  }
                  ConduitSwitch {
                    anchors.verticalCenter: parent.verticalCenter
                    visible: !row.label
                    checked: row.st === "up" || row.st === "connecting"
                    busy: row.busy
                    foreground: root.foreground
                    onToggled: root.toggleTunnel(row.tunnel)
                  }
                }
              }
            }
          }
        }

        // ================= add / edit view =================

        Row {
          visible: root.view === "edit"
          x: -Style.space(9)
          width: parent.width + Style.space(18)
          spacing: Style.space(6)

          ConduitIconButton {
            anchors.verticalCenter: parent.verticalCenter
            icon: "back"
            tooltipText: strings.t("tip.back")
            foreground: root.foreground
            fontFamily: root.fontFamily
            onClicked: root.closeEdit()
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            width: parent.width - Style.space(40)
            elide: Text.ElideRight
            text: root.editId !== "" && root.tunnelById(root.editId) ? root.tunnelById(root.editId).name : strings.t("form.titleNew")
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.title
            font.weight: Font.DemiBold
          }
        }

        Column {
          visible: root.view === "edit"
          width: parent.width

          ConduitSectionLabel {
            text: strings.t("form.connection")
            foreground: root.foreground
            font.family: root.fontFamily
          }
          Item {
            width: parent.width
            height: Style.space(48)
            Text {
              id: nameFieldLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(96)
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: strings.t("form.name")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
            ConduitField {
              id: nameField
              anchors.left: nameFieldLabel.right
              anchors.leftMargin: Style.space(12)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              enabled: !root.saving
              foreground: root.foreground
              font.pixelSize: Style.font.body
              horizontalPadding: Style.spacing.controlGap
              verticalPadding: Style.spacing.controlPaddingY
              Keys.onEscapePressed: root.closeEdit()
              font.family: root.fontFamily
              placeholderText: strings.t("form.namePlaceholder")
              onAccepted: serverField.forceActiveFocus()
            }
          }
          Item {
            width: parent.width
            height: Style.space(48)
            Text {
              id: serverFieldLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(96)
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: strings.t("form.server")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
            ConduitField {
              id: serverField
              anchors.left: serverFieldLabel.right
              anchors.leftMargin: Style.space(12)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              enabled: !root.saving
              foreground: root.foreground
              font.pixelSize: Style.font.body
              horizontalPadding: Style.spacing.controlGap
              verticalPadding: Style.spacing.controlPaddingY
              Keys.onEscapePressed: root.closeEdit()
              font.family: root.monoFamily
              placeholderText: strings.t("form.serverPlaceholder")
              onAccepted: localField.forceActiveFocus()
              // A whole ssh command pasted here fills in every field.
              onTextChanged: {
                if (Model.looksLikeSsh(text)) root.applyPaste(text)
                else if (root.pasteError) { root.formError = ""; root.pasteError = false }
              }
            }
          }
          Item {
            width: parent.width
            height: Style.space(48)
            Text {
              id: localFieldLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(96)
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: strings.t("form.localPort")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
            ConduitField {
              id: localField
              anchors.left: localFieldLabel.right
              anchors.leftMargin: Style.space(12)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              enabled: !root.saving
              foreground: root.foreground
              font.pixelSize: Style.font.body
              horizontalPadding: Style.spacing.controlGap
              verticalPadding: Style.spacing.controlPaddingY
              Keys.onEscapePressed: root.closeEdit()
              font.family: root.monoFamily
              placeholderText: "5432"
              inputMethodHints: Qt.ImhDigitsOnly
              maximumLength: 5
              onAccepted: hostField.forceActiveFocus()
            }
          }
          // Remote host and port share a line: host and port, as ssh writes them.
          Item {
            width: parent.width
            height: Style.space(48)
            Text {
              id: remoteLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(96)
              elide: Text.ElideRight
              textFormat: Text.PlainText
              text: strings.t("form.remote")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
            }
            ConduitField {
              id: hostField
              anchors.left: remoteLabel.right
              anchors.leftMargin: Style.space(12)
              anchors.right: portField.left
              anchors.rightMargin: Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              enabled: !root.saving
              placeholderText: strings.t("form.remoteHostPlaceholder")
              foreground: root.foreground
              font.family: root.monoFamily
              font.pixelSize: Style.font.body
              horizontalPadding: Style.spacing.controlGap
              verticalPadding: Style.spacing.controlPaddingY
              onAccepted: portField.forceActiveFocus()
              Keys.onEscapePressed: root.closeEdit()
            }
            ConduitField {
              id: portField
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(84)
              enabled: !root.saving
              placeholderText: "5432"
              inputMethodHints: Qt.ImhDigitsOnly
              maximumLength: 5
              foreground: root.foreground
              font.family: root.monoFamily
              font.pixelSize: Style.font.body
              horizontalPadding: Style.spacing.controlGap
              verticalPadding: Style.spacing.controlPaddingY
              onAccepted: root.saveForm(true)
              Keys.onEscapePressed: root.closeEdit()
            }
          }
        }

        Text {
          visible: root.view === "edit" && root.summaryText() !== ""
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.WordWrap
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          text: root.summaryText()
        }

        Text {
          id: formErrorMessage
          visible: root.view === "edit" && root.formError !== ""
          onTextChanged: if (text !== "") formErrorFade.restart()
          NumberAnimation { id: formErrorFade; target: formErrorMessage; property: "opacity"; from: 0; to: 1; duration: Style.duration(160); easing.type: Easing.OutCubic }
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.WordWrap
          color: root.foreground
          font.bold: true
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          text: root.formError
        }

        Text {
          visible: root.view === "edit" && root.formNote !== ""
          textFormat: Text.PlainText
          width: parent.width
          wrapMode: Text.WordWrap
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          text: root.formNote
        }

        Column {
          visible: root.view === "edit"
          width: parent.width
          spacing: Style.space(12)

        ConduitToggleRow {
          width: parent.width
          title: strings.t("form.pw.title")
          subtitle: root.askPasswordForm ? strings.t("form.pw.on") : strings.t("form.pw.off")
          checked: root.askPasswordForm
          foreground: root.foreground
          fontFamily: root.fontFamily
          onToggled: {
            root.askPasswordForm = !root.askPasswordForm
            if (root.askPasswordForm) root.autostartForm = false
          }
        }

        ConduitToggleRow {
          visible: !root.askPasswordForm
          width: parent.width
          title: strings.t("form.auto.title")
          subtitle: root.autostartForm ? strings.t("form.auto.on") : strings.t("form.auto.off")
          checked: root.autostartForm
          foreground: root.foreground
          fontFamily: root.fontFamily
          onToggled: root.autostartForm = !root.autostartForm
        }

        }

        // Delete sits apart on the left as quiet text; the save buttons share its line.
        Item {
          visible: root.view === "edit"
          width: parent.width
          height: saveActions.implicitHeight

          ConduitButton {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            visible: root.editId !== ""
            quiet: true
            danger: true
            text: root.confirmDelete ? strings.t("form.deleteConfirm") : strings.t("form.delete")
            foreground: root.foreground
            fontFamily: root.fontFamily
            onClicked: root.deleteFromForm()
          }
          Row {
            id: saveActions
            anchors.right: parent.right
            spacing: Style.space(12)

            ConduitButton {
              text: strings.t("form.save")
              enabled: !root.saving
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.saveForm(false)
            }
            ConduitButton {
              text: root.saving ? strings.t("form.saving") : strings.t("form.saveStart")
              primary: true
              enabled: !root.saving
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.saveForm(true)
            }
          }
        }
      }
    }
  }
}
