import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model
import "SessionStore.js" as SessionStore

// Omasshd — high-contrast bar indicator whenever one or more incoming SSH
// sessions are active on this machine. Designed to pop cleanly on transparent,
// glassy, and opaque bars across light and dark themes, with multi-monitor
// leader election so only one probe loop and one notification run per host.
BarWidget {
  id: root
  moduleName: "io.github.lewapf.omasshd"

  // Live probe state (also settable via `omarchy agent look plugin --set`).
  property var sessions: []
  property int sessionCount: 0
  property bool sshdRunning: false
  property var listeningPorts: [22]
  property bool isStoreLeader: false
  property bool refreshPending: false
  property bool popupOpen: false
  property bool previewMode: false
  property string copiedSessionKey: ""
  property string confirmDisconnectKey: ""
  property string disconnectingKey: ""

  readonly property bool opened: popupOpen
  readonly property real openPanelIndicatorWidth: root.hasActiveSessions ? pill.width : button.iconPaintedWidth

  readonly property bool hideWhenIdle: setting("hideWhenIdle", true)
  readonly property string inlineMode: {
    var raw = setting("inlineMode", "")
    if (raw === "label" || raw === "peer" || raw === "count" || raw === "icon") return raw
    return setting("showLabel", true) ? "label" : "icon"
  }
  readonly property bool notifyOnChange: setting("notifyOnChange", true)
  readonly property bool pulseIndicator: setting("pulseIndicator", true)
  readonly property int pollIntervalMs: Math.max(1000, Math.min(30000, Number(setting("pollIntervalSec", 3)) * 1000))

  readonly property string probeScriptPath: decodeURIComponent(
    Qt.resolvedUrl("probe.sh").toString()
  ).replace(/^(?:file|qs):\/\//, "")

  readonly property string disconnectScriptPath: decodeURIComponent(
    Qt.resolvedUrl("disconnect.sh").toString()
  ).replace(/^(?:file|qs):\/\//, "")

  readonly property bool hasActiveSessions: sessionCount > 0
  readonly property bool widgetShown: hasActiveSessions || !hideWhenIdle || popupOpen
  readonly property color alertColor: (bar && bar.urgent.a > 0) ? bar.urgent : Commons.Color.urgent
  readonly property color pillInk: Model.contrastForeground(alertColor.r, alertColor.g, alertColor.b)
  readonly property color popupText: Commons.Color.popups.text
  readonly property color popupSecondaryText: Util.alpha(Commons.Color.popups.text, 0.78)
  readonly property color popupHintText: Util.alpha(Commons.Color.popups.text, 0.65)
  readonly property string sshGlyph: "\u{F08A9}"

  readonly property var activePeers: Model.uniquePeers(sessions)

  readonly property string barBadgeLabel: Model.formatBarLabel(
    root.inlineMode,
    strings.t("label"),
    root.sessions,
    root.sessionCount,
    Commons.I18n.formatNumber
  )

  function opticalCenterOffset(metrics, sample, boxHeight) {
    var rect = metrics.tightBoundingRect(sample)
    if (!rect || rect.height <= 0 || boxHeight <= 0) return 0
    return Math.round((boxHeight / 2) - (metrics.ascent + rect.y + rect.height / 2))
  }

  readonly property string computedTooltip: {
    if (!hasActiveSessions) return Model.safePlainText(strings.t("tooltip.idle"), 160)
    var peerSummary = activePeers.length > 0 ? activePeers.join(", ") : strings.t("session.tunnel")
    if (sessionCount === 1) {
      return Model.safePlainText(strings.tn("tooltip.active", 1).arg(peerSummary), 200)
    }
    return Model.safePlainText(
      strings.tn("tooltip.active", sessionCount)
        .arg(Commons.I18n.formatNumber(sessionCount))
        .arg(peerSummary),
      200
    )
  }

  function open() {
    popupOpen = true
    refresh()
  }

  function close() {
    popupOpen = false
    confirmDisconnectKey = ""
  }

  function toggle() {
    if (popupOpen) close()
    else open()
  }

  function refresh() {
    if (previewMode) return
    SessionStore.shared.requestRefresh()
  }

  function runProbe() {
    if (previewMode) return
    if (probeProcess.running) {
      refreshPending = true
      return
    }
    refreshPending = false
    probeProcess.running = true
  }

  function syncFromStore(storeState, leaderFlag) {
    root.isStoreLeader = leaderFlag
    if (previewMode) return
    root.sshdRunning = storeState.sshdRunning
    root.listeningPorts = storeState.listeningPorts
    root.sessions = storeState.sessions
    root.sessionCount = storeState.sessionCount
  }

  function sendNotification(title, body) {
    var safeTitle = Model.safePlainText(title, 80)
    var safeBody = Model.safePlainText(body, 160)
    if (safeTitle === "" && safeBody === "") return
    Quickshell.execDetached(["omarchy-notification-send", safeTitle, safeBody])
  }

  function copySession(session) {
    var target = Model.sessionCopyTarget(session)
    if (target === "") return
    Quickshell.execDetached(["wl-copy", "--", target])
    copiedSessionKey = Model.sessionKey(session)
    copyFeedbackTimer.restart()
  }

  function requestDisconnect(session) {
    if (!Model.canDisconnect(session) || disconnectProcess.running) return
    var key = Model.sessionKey(session)
    if (confirmDisconnectKey !== key) {
      confirmDisconnectKey = key
      confirmResetTimer.restart()
      return
    }
    confirmResetTimer.stop()
    confirmDisconnectKey = ""
    disconnectingKey = key
    disconnectProcess.command = [
      "bash",
      root.disconnectScriptPath,
      String(session.id || ""),
      String(session.workerPid || 0),
      String(session.workerStart || "")
    ]
    disconnectProcess.running = true
  }

  function kindLabel(kind) {
    if (kind === "notty") return strings.t("session.notty")
    if (kind === "sftp") return strings.t("session.sftp")
    if (kind === "tailscale") return strings.t("session.tailscale")
    if (kind !== "") return kind
    return strings.t("session.tunnel")
  }

  function applyProbeOutput(rawText) {
    if (previewMode) return
    var prev = SessionStore.shared.getState()
    var snap = Model.parseProbeOutput(rawText)

    if (prev.initialProbeDone && root.notifyOnChange && root.isStoreLeader) {
      var added = Model.newlyConnected(prev.sessions, snap.sessions)
      if (added.length > 0) {
        var first = added[0]
        var body = first.user !== ""
          ? strings.t("notify.connectedBody").arg(first.user).arg(first.peer)
          : strings.t("notify.connectedPeerOnly").arg(first.peer)
        root.sendNotification(strings.t("notify.connectedTitle"), body)
      } else if (prev.sessionCount > 0 && snap.count === 0) {
        root.sendNotification(strings.t("notify.disconnectedTitle"), strings.t("notify.disconnectedBody"))
      }
    }

    SessionStore.shared.setState({
      sshdRunning: snap.sshdRunning,
      listeningPorts: snap.ports,
      sessions: snap.sessions,
      sessionCount: snap.count,
      initialProbeDone: true
    })
  }

  visible: widgetShown
  implicitWidth: widgetShown ? button.implicitWidth : 0
  implicitHeight: widgetShown ? button.implicitHeight : 0

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  Component.onCompleted: {
    SessionStore.shared.register(root)
    if (root.isStoreLeader && !root.previewMode) root.runProbe()
  }

  Component.onDestruction: {
    SessionStore.shared.unregister(root)
  }

  ShellIpc {
    target: "omasshd"

    function refresh(): void { root.refresh() }
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  Timer {
    id: pollTimer
    interval: root.pollIntervalMs
    repeat: true
    running: root.isStoreLeader && !root.previewMode
    onTriggered: root.runProbe()
  }

  Timer {
    id: copyFeedbackTimer
    interval: 1400
    repeat: false
    onTriggered: root.copiedSessionKey = ""
  }

  Timer {
    id: confirmResetTimer
    interval: 3500
    repeat: false
    onTriggered: root.confirmDisconnectKey = ""
  }

  Process {
    id: probeProcess
    command: ["bash", root.probeScriptPath]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyProbeOutput(text)
    }
    onExited: function() {
      if (root.refreshPending) {
        root.refreshPending = false
        Qt.callLater(root.runProbe)
      }
    }
  }

  Process {
    id: disconnectProcess
    onExited: function() {
      root.disconnectingKey = ""
      root.refresh()
    }
  }

  FontMetrics {
    id: pillLabelMetrics
    font.family: button.fontFamily
    font.pixelSize: Style.font.bodySmall
    font.bold: true
  }

  FontMetrics {
    id: captionMetrics
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    active: root.hasActiveSessions
    activeColor: root.alertColor
    dimmed: !root.hasActiveSessions
    text: root.hasActiveSessions ? "" : root.sshGlyph
    labelVisible: !root.hasActiveSessions
    hasVisualContent: root.widgetShown
    fixedWidth: root.hasActiveSessions
      ? (root.vertical ? button.barSize : Math.ceil(pill.implicitWidth + Style.space(8)))
      : -1
    fixedHeight: root.hasActiveSessions
      ? (root.vertical ? Math.ceil(pill.implicitHeight + Style.space(8)) : button.barSize)
      : -1
    tooltipText: root.computedTooltip

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) {
        root.refresh()
      } else {
        root.toggle()
      }
    }

    // Solid high-contrast capsule pill optically centered on the bar midline so
    // it aligns cleanly with neighboring icons and clock text on transparent,
    // glassy, and opaque bars.
    Rectangle {
      id: pill
      visible: root.hasActiveSessions
      anchors.centerIn: parent
      scale: button.pressScale
      readonly property real iconPx: Math.max(Style.space(10), Math.min(Style.bar.iconSize - Style.space(2), Style.font.bodySmall + Style.space(2)))
      implicitWidth: root.vertical
        ? Math.max(Style.space(22), button.barSize - Style.space(6))
        : pillContent.implicitWidth + Style.space(16)
      implicitHeight: root.vertical
        ? pillVerticalContent.implicitHeight + Style.space(12)
        : Math.max(Style.space(18), Math.min(button.barSize - Style.space(8), Style.space(20)))
      width: implicitWidth
      height: implicitHeight
      radius: Style.cornerRadius > 0
        ? Math.round(height / 2)
        : Style.space(2)
      color: root.alertColor
      border.width: Math.max(1, Math.round(Style.spaceReal(1)))
      border.color: Util.alpha(root.pillInk, 0.28)

      Row {
        id: pillContent
        visible: !root.vertical
        anchors.centerIn: parent
        spacing: Style.space(5)

        Rectangle {
          id: liveDot
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(5.5)
          height: Style.space(5.5)
          radius: width / 2
          color: root.pillInk

          SequentialAnimation on opacity {
            running: root.hasActiveSessions && root.pulseIndicator && Style.duration(900) > 0
            loops: Animation.Infinite
            NumberAnimation {
              from: 1.0
              to: 0.25
              duration: Style.duration(900)
              easing.type: Easing.OutCubic
            }
            NumberAnimation {
              from: 0.25
              to: 1.0
              duration: Style.duration(900)
              easing.type: Easing.OutCubic
            }
          }
        }

        OpticalGlyph {
          anchors.verticalCenter: parent.verticalCenter
          width: pill.iconPx
          height: pill.iconPx
          text: root.sshGlyph
          fontFamily: button.fontFamily
          fontSize: pill.iconPx
          paintedSize: pill.iconPx
          color: root.pillInk
        }

        Item {
          visible: root.barBadgeLabel !== ""
          anchors.verticalCenter: parent.verticalCenter
          implicitWidth: pillLabelText.implicitWidth
          implicitHeight: pill.height
          width: implicitWidth
          height: implicitHeight

          Text {
            id: pillLabelText
            textFormat: Text.PlainText
            anchors.centerIn: parent
            anchors.verticalCenterOffset: root.opticalCenterOffset(pillLabelMetrics, "SSH", pillLabelText.implicitHeight)
            text: root.barBadgeLabel
            color: root.pillInk
            font.family: button.fontFamily
            font.pixelSize: Style.font.bodySmall
            font.bold: true
            renderType: Text.NativeRendering
          }
        }
      }

      Column {
        id: pillVerticalContent
        visible: root.vertical
        anchors.centerIn: parent
        spacing: Style.space(3)

        Rectangle {
          anchors.horizontalCenter: parent.horizontalCenter
          width: Style.space(5.5)
          height: Style.space(5.5)
          radius: width / 2
          color: root.pillInk
          opacity: liveDot.opacity
        }

        OpticalGlyph {
          anchors.horizontalCenter: parent.horizontalCenter
          width: pill.iconPx
          height: pill.iconPx
          text: root.sshGlyph
          fontFamily: button.fontFamily
          fontSize: pill.iconPx
          paintedSize: pill.iconPx
          color: root.pillInk
        }

        Text {
          textFormat: Text.PlainText
          visible: root.sessionCount > 1
          anchors.horizontalCenter: parent.horizontalCenter
          text: Commons.I18n.formatNumber(root.sessionCount)
          color: root.pillInk
          font.family: button.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          renderType: Text.NativeRendering
        }
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(340))
    contentHeight: popup.fittedContentHeight(cardColumn.implicitHeight)

    Column {
      id: cardColumn
      width: parent.width
      spacing: Style.space(10)
      LayoutMirroring.childrenInherit: true
      focus: root.popupOpen
      Keys.onEscapePressed: root.close()

      // Header row: title + live count badge
      Item {
        width: parent.width
        height: Math.max(titleRow.implicitHeight, statusBadge.implicitHeight)

        Row {
          id: titleRow
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(7)

          OpticalGlyph {
            anchors.verticalCenter: parent.verticalCenter
            width: Style.font.subtitle
            height: Style.font.subtitle
            text: root.sshGlyph
            fontFamily: Style.font.family
            fontSize: Style.font.subtitle
            paintedSize: Style.font.subtitle
            color: root.hasActiveSessions ? root.alertColor : root.popupSecondaryText
          }

          Text {
            textFormat: Text.PlainText
            anchors.verticalCenter: parent.verticalCenter
            text: strings.t("title")
            color: root.popupText
            font.family: Style.font.family
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }
        }

        Rectangle {
          id: statusBadge
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          implicitWidth: statusBadgeText.implicitWidth + Style.space(14)
          implicitHeight: Math.max(Style.space(20), statusBadgeText.implicitHeight + Style.space(6))
          width: implicitWidth
          height: implicitHeight
          radius: Style.cornerRadius > 0 ? Math.min(height / 2, Style.cornerRadius) : Style.space(3)
          color: root.hasActiveSessions
            ? root.alertColor
            : Util.alpha(root.popupText, 0.12)
          border.width: 1
          border.color: root.hasActiveSessions
            ? Util.alpha(root.pillInk, 0.2)
            : Util.alpha(root.popupText, 0.24)

          Text {
            id: statusBadgeText
            textFormat: Text.PlainText
            anchors.centerIn: parent
            anchors.verticalCenterOffset: root.opticalCenterOffset(captionMetrics, "H", statusBadgeText.implicitHeight)
            text: root.hasActiveSessions
              ? strings.tn("status.active", root.sessionCount).arg(Commons.I18n.formatNumber(root.sessionCount))
              : strings.t("status.idle")
            color: root.hasActiveSessions ? root.pillInk : root.popupSecondaryText
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            font.bold: true
          }
        }
      }

      // Daemon status line
      Text {
        textFormat: Text.PlainText
        width: parent.width
        elide: Text.ElideRight
        text: root.sshdRunning
          ? strings.t("sshd.running").arg(root.listeningPorts.map(function(p) { return ":" + p }).join(", "))
          : strings.t("sshd.stopped")
        color: root.popupSecondaryText
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }

      Rectangle {
        width: parent.width
        height: 1
        color: Util.alpha(root.popupText, 0.18)
      }

      // Empty state
      Text {
        textFormat: Text.PlainText
        visible: !root.hasActiveSessions
        width: parent.width
        wrapMode: Text.WordWrap
        text: strings.t("empty.body")
        color: root.popupSecondaryText
        font.family: Style.font.family
        font.pixelSize: Style.font.bodySmall
      }

      // Scrollable active sessions list (bounded so many sessions never overflow screen)
      Flickable {
        visible: root.hasActiveSessions
        width: parent.width
        height: root.hasActiveSessions ? Math.min(sessionColumn.implicitHeight, Style.space(280)) : 0
        contentWidth: width
        contentHeight: sessionColumn.implicitHeight
        clip: true
        interactive: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: sessionColumn
          width: parent.width
          spacing: Style.space(6)

          Repeater {
            model: root.sessions

            Rectangle {
              id: sessionCard
              required property var modelData
              readonly property string sKey: Model.sessionKey(modelData)
              readonly property bool isCopied: root.copiedSessionKey !== "" && root.copiedSessionKey === sKey
              readonly property bool isConfirming: root.confirmDisconnectKey !== "" && root.confirmDisconnectKey === sKey
              readonly property bool isDisconnecting: root.disconnectingKey !== "" && root.disconnectingKey === sKey
              readonly property bool disconnectable: Model.canDisconnect(modelData)

              width: parent.width
              implicitHeight: sessionRowColumn.implicitHeight + Style.space(16)
              height: implicitHeight
              radius: Style.cornerRadius > 0 ? Math.min(Style.space(6), Style.cornerRadius) : Style.space(3)
              color: sessionMouse.containsMouse
                ? Util.alpha(root.alertColor, 0.24)
                : Util.alpha(root.alertColor, 0.14)
              border.width: 1
              border.color: sessionMouse.containsMouse
                ? Util.alpha(root.alertColor, 0.65)
                : Util.alpha(root.alertColor, 0.45)

              MouseArea {
                id: sessionMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.copySession(sessionCard.modelData)
              }

              Column {
                id: sessionRowColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Style.space(10)
                anchors.rightMargin: Style.space(10)
                spacing: Style.space(6)

                // Top row: user@peer + session kind chip
                Item {
                  width: parent.width
                  height: Math.max(peerLine.implicitHeight, kindTag.implicitHeight)

                  Text {
                    id: peerLine
                    textFormat: Text.PlainText
                    anchors.left: parent.left
                    anchors.right: kindTag.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                    elide: Text.ElideRight
                    text: modelData.user !== ""
                      ? (modelData.user + "@" + modelData.peer)
                      : modelData.peer
                    color: root.popupText
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }

                  Rectangle {
                    id: kindTag
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    implicitWidth: kindTagText.implicitWidth + Style.space(12)
                    implicitHeight: Math.max(Style.space(18), kindTagText.implicitHeight + Style.space(4))
                    width: implicitWidth
                    height: implicitHeight
                    radius: Style.space(3)
                    color: sessionCard.isCopied
                      ? root.alertColor
                      : Util.alpha(root.popupText, 0.14)
                    border.width: 1
                    border.color: sessionCard.isCopied
                      ? Util.alpha(root.pillInk, 0.2)
                      : Util.alpha(root.popupText, 0.22)

                    Text {
                      id: kindTagText
                      textFormat: Text.PlainText
                      anchors.centerIn: parent
                      anchors.verticalCenterOffset: root.opticalCenterOffset(captionMetrics, "x", kindTagText.implicitHeight)
                      text: sessionCard.isCopied
                        ? strings.t("session.copied")
                        : root.kindLabel(modelData.kind)
                      color: sessionCard.isCopied ? root.pillInk : Util.alpha(root.popupText, 0.9)
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      font.bold: sessionCard.isCopied
                    }
                  }
                }

                // Bottom row: connection age/port metadata + guarded Close button
                Item {
                  width: parent.width
                  height: Math.max(metaLine.implicitHeight, disconnectBtn.visible ? disconnectBtn.implicitHeight : 0)

                  Text {
                    id: metaLine
                    textFormat: Text.PlainText
                    anchors.left: parent.left
                    anchors.right: disconnectBtn.visible ? disconnectBtn.left : parent.right
                    anchors.rightMargin: disconnectBtn.visible ? Style.space(8) : 0
                    anchors.verticalCenter: parent.verticalCenter
                    elide: Text.ElideRight
                    color: root.popupSecondaryText
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    text: {
                      var parts = []
                      if (modelData.ageSec > 0) {
                        parts.push(strings.t("session.started").arg(Model.formatDuration(modelData.ageSec)))
                      }
                      if (modelData.localPort > 0) {
                        parts.push(strings.t("session.port").arg(Commons.I18n.formatNumber(modelData.localPort)))
                      }
                      if (modelData.connections > 1) {
                        parts.push(
                          strings.tn("session.connections", modelData.connections)
                            .arg(Commons.I18n.formatNumber(modelData.connections))
                        )
                      }
                      return parts.length > 0 ? parts.join(" · ") : strings.t("session.tunnel")
                    }
                  }

                  Rectangle {
                    id: disconnectBtn
                    visible: sessionCard.disconnectable
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    implicitWidth: disconnectBtnText.implicitWidth + Style.space(12)
                    implicitHeight: Math.max(Style.space(18), disconnectBtnText.implicitHeight + Style.space(4))
                    width: implicitWidth
                    height: implicitHeight
                    radius: Style.cornerRadius > 0 ? Math.min(Style.space(4), Style.cornerRadius) : Style.space(2)
                    color: sessionCard.isConfirming
                      ? root.alertColor
                      : (disconnectArea.containsMouse
                        ? Util.alpha(root.alertColor, 0.35)
                        : Util.alpha(root.popupText, 0.1))
                    border.width: 1
                    border.color: sessionCard.isConfirming
                      ? Util.alpha(root.pillInk, 0.25)
                      : Util.alpha(root.alertColor, 0.55)

                    Text {
                      id: disconnectBtnText
                      textFormat: Text.PlainText
                      anchors.centerIn: parent
                      anchors.verticalCenterOffset: root.opticalCenterOffset(captionMetrics, "H", disconnectBtnText.implicitHeight)
                      text: sessionCard.isDisconnecting
                        ? strings.t("action.disconnecting")
                        : (sessionCard.isConfirming
                          ? strings.t("action.confirmDisconnect")
                          : strings.t("action.disconnect"))
                      color: sessionCard.isConfirming ? root.pillInk : root.popupText
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      font.bold: sessionCard.isConfirming
                    }

                    MouseArea {
                      id: disconnectArea
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.requestDisconnect(sessionCard.modelData)
                    }
                  }
                }
              }
            }
          }
        }
      }

      // Footer row
      Item {
        width: parent.width
        height: Math.max(hintText.implicitHeight, refreshBtn.implicitHeight)

        Text {
          id: hintText
          textFormat: Text.PlainText
          anchors.left: parent.left
          anchors.right: refreshBtn.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          elide: Text.ElideRight
          text: strings.t("hint.refresh")
          color: root.popupHintText
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }

        Rectangle {
          id: refreshBtn
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          implicitWidth: refreshBtnText.implicitWidth + Style.space(16)
          implicitHeight: Math.max(Style.space(22), refreshBtnText.implicitHeight + Style.space(8))
          width: implicitWidth
          height: implicitHeight
          radius: Style.cornerRadius > 0 ? Math.min(Style.space(4), Style.cornerRadius) : Style.space(2)
          color: refreshArea.containsMouse
            ? Util.alpha(root.popupText, 0.2)
            : Util.alpha(root.popupText, 0.1)
          border.width: 1
          border.color: Util.alpha(root.popupText, 0.28)

          Text {
            id: refreshBtnText
            textFormat: Text.PlainText
            anchors.centerIn: parent
            anchors.verticalCenterOffset: root.opticalCenterOffset(captionMetrics, "H", refreshBtnText.implicitHeight)
            text: strings.t("action.refresh")
            color: root.popupText
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          MouseArea {
            id: refreshArea
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.refresh()
          }
        }
      }
    }
  }
}
