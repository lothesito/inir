pragma Singleton
pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Pipewire
import qs.modules.common
import qs.modules.common.functions

// Who is using the microphone, the camera or the screen right now. Mic and camera come from PipeWire links (a
// device node feeding an app's stream); cameras opened straight through V4L2 are read from /proc while a device
// exists; screen casts come from niri's event stream.
Singleton {
    id: root

    readonly property var links: Pipewire.links?.values ?? []

    function nameOf(node): string {
        if (!node) return ""
        const props = node.properties ?? {}
        return String(props["application.name"] ?? "") || String(node.description ?? "") || String(node.name ?? "")
    }
    function binaryOf(node): string {
        return String(node?.properties?.["application.process.binary"] ?? "")
    }
    function unique(names): var {
        return names.filter((name, i) => name.length > 0 && names.indexOf(name) === i)
    }
    // The shell's own meters read the mic too; they are not someone listening.
    function ours(node): bool {
        const bin = root.binaryOf(node)
        return bin === "qs" || bin === "quickshell"
    }
    // PipeWire's echo-cancel, filter-chain and loopback capture streams are
    // virtual, grouped graph nodes. Their downstream virtual source can feed
    // a real application, which must still be reported under that app's name.
    function graphCapture(node): bool {
        const props = node?.properties ?? {}
        return String(props["node.virtual"] ?? "") === "true"
            && String(props["node.link-group"] ?? "").length > 0
            && String(props["object.register"] ?? "") === "false"
    }

    readonly property var micLinks: root.links.filter(link => {
        const source = link?.source
        const target = link?.target
        return source && target && !source.isStream && !source.isSink && (source.type & PwNodeType.Audio) !== 0
            && target.isStream && !root.ours(target) && !root.graphCapture(target)
    })
    readonly property var cameraLinks: root.links.filter(link => {
        const source = link?.source
        const target = link?.target
        return source && target && !source.isStream && !source.isSink && (source.type & PwNodeType.Video) !== 0
            && !String(source.name ?? "").startsWith("niri-screen-cast") && !String(source.name ?? "").startsWith("xdpw")
            && target.isStream && !root.ours(target)
    })

    // `privacy simulate`: who pretends to use what, until the shell restarts (testing without a mic, camera or cast).
    property var simulated: ({ mic: [], camera: [], cast: [] })

    property bool micActive: root.micLinks.length > 0 || root.simulated.mic.length > 0
    readonly property var micApps: root.unique(root.micLinks.map(link => root.nameOf(link.target)).concat(root.simulated.mic))

    property var v4l2Apps: []
    readonly property var cameraApps: root.unique(root.cameraLinks.map(link => root.nameOf(link.target)).concat(root.v4l2Apps, root.simulated.camera))
    readonly property bool cameraActive: root.cameraApps.length > 0

    // A paused cast (another OBS scene) is not watching the screen.
    readonly property var casts: (NiriService.casts ?? []).filter(cast => cast?.is_active !== false)
        .concat(root.simulated.cast.map((name, i) => ({ stream_id: -1 - i, session_id: -1 - i, kind: "WlrScreencopy",
            target: { Output: { name: Quickshell.screens[0]?.name ?? "" } }, is_active: true, simulatedBy: name })))
    property bool screenSharing: root.casts.length > 0
    function castViewer(cast): string {
        if (cast?.simulatedBy) return cast.simulatedBy
        if (cast?.pw_node_id !== undefined && cast?.pw_node_id !== null) {
            const link = root.links.find(link => link?.source?.id === cast.pw_node_id && link?.target)
            if (link) return root.nameOf(link.target)
        }
        if (cast?.pid) {
            const window = (NiriService.windows ?? []).find(window => window.pid === cast.pid)
            if (window) return String(window.app_id ?? "")
        }
        return ""
    }
    function castTarget(cast): string {
        const target = cast?.target ?? {}
        if (target.Output) return String(target.Output.name ?? "")
        if (target.Window) {
            const window = (NiriService.windows ?? []).find(window => window.id === target.Window.id)
            return String(window?.title ?? window?.app_id ?? "")
        }
        return ""
    }
    readonly property var castApps: root.unique(root.casts.map(cast => root.castViewer(cast)))
    /// Who is using the microphone, the camera or the screen (PipeWire links, V4L2, niri screencasts). `simulate`
    /// lets you see the marks without one.
    IpcHandler {
        target: "privacy"
        /// Print the apps using the mic and camera and every screencast with who watches it, as JSON
        function status(): string {
            return JSON.stringify({ mic: root.micApps, camera: root.cameraApps,
                screen: root.casts.map(cast => ({ by: root.castViewer(cast), target: root.castTarget(cast), kind: cast.kind })) })
        }
        /// Pretend an app uses something until the shell restarts: `"mic Discord"`, `"camera Zoom"`, `"cast OBS"`, or
        /// `off`. For testing
        function simulate(spec: string): string {
            const words = String(spec ?? "").trim().split(/\s+/)
            const kind = words[0] ?? ""
            const who = words.slice(1).join(" ") || "Test"
            if (kind === "off") root.simulated = { mic: [], camera: [], cast: [] }
            else if (["mic", "camera", "cast"].includes(kind)) {
                const next = Object.assign({}, root.simulated)
                next[kind] = next[kind].concat([who])
                root.simulated = next
            } else return "Use: mic|camera|cast [app], or off"
            return root.ipcStatus()
        }
    }
    function ipcStatus(): string {
        return JSON.stringify({ mic: root.micApps, camera: root.cameraApps, screen: root.castApps })
    }

    readonly property bool anyActive: root.micActive || root.cameraActive || root.screenSharing

    // Cameras opened through V4L2 never show in PipeWire: look at who holds /dev/video* open, only while one exists
    // and only for a family that shows it (flag `cameraWatch`).
    readonly property bool _cameraWatched: Config.ready && Plugins.flag(Plugins.active, "cameraWatch")
    property bool hasCamera: false
    property bool _cameraLegacy: false
    property int _cameraGeneration: 0
    property bool _cameraPending: false
    property bool _cameraSnapshotValid: false

    function refreshCameras(): void {
        if (!root._cameraWatched) return
        if (v4l2.running) {
            root._cameraPending = true
            return
        }
        v4l2.generation = root._cameraGeneration
        v4l2.running = true
    }
    on_CameraWatchedChanged: {
        root._cameraGeneration++
        root._cameraSnapshotValid = false
        root._cameraPending = false
        if (root._cameraWatched) {
            Qt.callLater(root.refreshCameras)
        } else {
            v4l2.running = false
            root.hasCamera = false
            root.v4l2Apps = []
        }
    }
    Component.onCompleted: Qt.callLater(root.refreshCameras)
    Connections {
        target: root._cameraWatched ? DeviceEvents : null
        function onVideoDevicesChanged(): void { cameraSettle.restart() }
    }
    Timer {
        id: cameraSettle
        interval: 250
        onTriggered: root.refreshCameras()
    }
    // udev reports device changes, inotify reports opens and closes. Only a
    // snapshot can identify the holders, including apps outside PipeWire.
    Process {
        id: cameraEvents
        property bool ready: false
        running: root._cameraWatched && root.hasCamera && DeviceEvents.udevAvailable && !cameraSettle.running
        command: ShellExec.parentBoundArgs(["sh", "-c",
            'LC_ALL=C exec inotifywait -m -e open -e close -e delete_self -e move_self -e attrib --format %e -- /dev/video[0-9]*'])
        onRunningChanged: if (!running) ready = false
        stderr: SplitParser {
            onRead: line => {
                if (cameraEvents.running && line.trim() === "Watches established.") {
                    cameraEvents.ready = true
                    // Cover opens between the initial snapshot and arming the watches.
                    cameraChange.start()
                }
            }
        }
        stdout: SplitParser {
            onRead: line => {
                if (/^(OPEN|CLOSE)/.test(line)) {
                    if (!cameraChange.running) cameraChange.start()
                } else cameraSettle.restart() // The device or its permissions changed.
            }
        }
    }
    // Browsers probe several devices in a burst. Wait once from the first
    // event (not the last), so a steady stream cannot starve detection.
    Timer {
        id: cameraChange
        interval: 250
        onTriggered: root.refreshCameras()
    }
    Timer {
        // Reconcile missed events. Keep the original cadence while a device is
        // held, after a failed scan, or without a confirmed event stream.
        interval: cameraEvents.running && cameraEvents.ready && root._cameraSnapshotValid
            && root.v4l2Apps.length === 0 ? 60000 : 5000
        repeat: true
        running: root._cameraWatched && (root.hasCamera || !DeviceEvents.udevAvailable)
        onTriggered: root.refreshCameras()
    }
    Process {
        id: v4l2
        property int generation: 0
        command: root._cameraLegacy
            ? ["sh", "-c", "set -- /dev/video[0-9]*; if [ ! -e \"$1\" ]; then echo no; exit; fi; echo yes; find /proc/[0-9]*/fd -maxdepth 1 -lname '/dev/video*' 2>/dev/null | cut -d/ -f3 | sort -u | while read -r p; do cat \"/proc/$p/comm\"; done 2>/dev/null | sort -u"]
            // Directories already resolves INIR_ACCEL. Preserve the missing-binary fallback.
            : ["sh", "-c", 'test -x "$1" || exit 127; exec "$1" camera-snapshot', "inir-camera", Directories.accelPath]
        stdout: StdioCollector { id: cameraOutput }
        onExited: (code, status) => {
            if (!root._cameraWatched) return
            if (generation === root._cameraGeneration) {
                let snapshot = null
                if (status === 0 && code === 0 && root._cameraLegacy) {
                    const lines = cameraOutput.text.trim().split("\n")
                    if (lines[0] === "yes" || lines[0] === "no")
                        snapshot = { hasCamera: lines[0] === "yes", apps: lines.slice(1) }
                } else if (status === 0 && code === 0) {
                    try { snapshot = JSON.parse(cameraOutput.text) } catch (e) {}
                }
                // An older accel prints its help for an unknown command. Only
                // capability absence, never a scan failure, selects the fallback.
                if (status === 0 && !root._cameraLegacy && (code === 127 || (code === 0 && cameraOutput.text.trim().startsWith("inir-accel ")))) {
                    root._cameraLegacy = true
                    root._cameraPending = true
                }
                root._cameraSnapshotValid = !!snapshot && typeof snapshot.hasCamera === "boolean" && Array.isArray(snapshot.apps)
                if (root._cameraSnapshotValid) {
                    root.hasCamera = snapshot.hasCamera
                    const names = snapshot.hasCamera ? snapshot.apps.filter(name => typeof name === "string"
                        && name.length > 0 && !["pipewire", "wireplumber"].includes(name)) : []
                    if (JSON.stringify(names) !== JSON.stringify(root.v4l2Apps)) root.v4l2Apps = names
                }
            }
            if (root._cameraPending || generation !== root._cameraGeneration) {
                root._cameraPending = false
                Qt.callLater(root.refreshCameras)
            }
        }
    }
}
