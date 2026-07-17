import Cocoa
import SceneKit

// MARK: - Process sampling

struct ProcSample {
    let pid: Int32
    let ppid: Int32
    let name: String
    let rssKB: Double
    let cpuPct: Double
    let priority: Int32
}

func fetchProcesses() -> [ProcSample] {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/ps")
    task.arguments = ["-axo", "pid=,ppid=,rss=,%cpu=,pri=,comm="]
    let outPipe = Pipe()
    task.standardOutput = outPipe
    task.standardError = Pipe()

    do {
        try task.run()
    } catch {
        return []
    }

    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return [] }

    var results: [ProcSample] = []
    for rawLine in output.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { continue }
        let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard parts.count >= 6,
              let pid = Int32(parts[0]),
              let ppid = Int32(parts[1]),
              let rss = Double(parts[2]),
              let cpu = Double(parts[3]),
              let pri = Int32(parts[4]) else { continue }
        let fullName = String(parts[5]).trimmingCharacters(in: .whitespaces)
        let shortName = (fullName as NSString).lastPathComponent
        results.append(ProcSample(pid: pid, ppid: ppid, name: shortName, rssKB: rss, cpuPct: cpu, priority: pri))
    }
    return results
}

func sysctlInt32(_ name: String) -> Int32 {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let result = sysctlbyname(name, &value, &size, nil, 0)
    return result == 0 ? value : 0
}

// Processes actually launched by the user: every Dock-visible running
// app, plus each app's own descendant processes (helpers, renderers, etc).
func runningAppPids() -> Set<Int32> {
    var pids: Set<Int32> = []
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        pids.insert(Int32(app.processIdentifier))
    }
    return pids
}

func filterToUserApps(_ samples: [ProcSample]) -> [ProcSample] {
    let appPids = runningAppPids()
    var ppidByPid: [Int32: Int32] = [:]
    for s in samples { ppidByPid[s.pid] = s.ppid }

    var belongsCache: [Int32: Bool] = [:]
    func belongs(_ pid: Int32) -> Bool {
        if let cached = belongsCache[pid] { return cached }
        belongsCache[pid] = false // guard against cycles while resolving
        if appPids.contains(pid) {
            belongsCache[pid] = true
            return true
        }
        guard let parent = ppidByPid[pid], parent != pid else {
            return false
        }
        let result = belongs(parent)
        belongsCache[pid] = result
        return result
    }

    return samples.filter { belongs($0.pid) }
}

// MARK: - Visual mapping

func sizeForMemMB(_ mb: Double) -> CGFloat {
    let v = 0.12 + 0.30 * log10(mb + 1.0)
    return CGFloat(min(max(v, 0.12), 1.35))
}

func colorForMemMB(_ mb: Double) -> NSColor {
    let referenceLog = log10(4097.0) // ~4GB maps to fully red
    let t = min(max(log10(mb + 1.0) / referenceLog, 0.0), 1.0)
    let hue = (1.0 - t) * 0.34 // 0.34 = green, 0.0 = red
    return NSColor(calibratedHue: CGFloat(hue), saturation: 0.85, brightness: 0.95, alpha: 1.0)
}

// MARK: - Orbital placement & real gravity

let pseudoRootPid: Int32 = -1
let maxProcesses = 300 // safety cap; the user-owned set is normally well under this
let refreshInterval: TimeInterval = 4.0

// Two suns = the machine's two CPU clusters (Apple Silicon P-cores and E-cores).
// A process belongs to the cluster its scheduling priority steers it toward:
// macOS runs background/low-priority work (pri <= 20, e.g. DARWIN_BG) on the
// Efficiency cores. This is real scheduler data, but it is a *tendency*, not
// hard affinity — macOS has no API that binds or reports a process's exact core.
let pClusterCenter = SCNVector3(-11, 0, 0)
let eClusterCenter = SCNVector3(11, 0, 0)
let pSunRadius: CGFloat = 1.6
let eSunRadius: CGFloat = 1.0
let eClusterPriorityCutoff: Int32 = 20

// Force-directed "magnet" model (not orbital mechanics):
//  - every process repels every other, bigger bodies push harder
//  - parent-child relations are springs that keep process families together
//  - each process is towed toward its cluster sun, to a distance set by how
//    resource-hungry it is (RAM + CPU): hungry sinks in, idle floats out
let repulsionK: Double = 14.0
let springK: Double = 0.5
let radialK: Double = 1.2
let collisionMargin: CGFloat = 0.2

func scaled(_ v: SCNVector3, _ s: CGFloat) -> SCNVector3 {
    SCNVector3(v.x * s, v.y * s, v.z * s)
}

func stableUnitHash(_ pid: Int32, salt: UInt32) -> Double {
    var x = UInt32(bitPattern: pid) ^ salt
    x ^= x >> 16; x = x &* 0x7feb352d
    x ^= x >> 15; x = x &* 0x846ca68b
    x ^= x >> 16
    return Double(x) / Double(UInt32.max)
}

// A deterministic, roughly-uniform point on the unit sphere for a given pid —
// stable across refreshes regardless of how many other processes currently
// exist (unlike an index-based spread, which reshuffles everyone whenever N changes).
func stableDirectionForPid(_ pid: Int32) -> SCNVector3 {
    let h1 = stableUnitHash(pid, salt: 0x9E37_79B1)
    let h2 = stableUnitHash(pid, salt: 0x85EB_CA6B)
    let z = 2 * h1 - 1
    let phi = 2 * Double.pi * h2
    let r = sqrt(max(0, 1 - z * z))
    return SCNVector3(CGFloat(r * cos(phi)), CGFloat(z), CGFloat(r * sin(phi)))
}

// How hungry a process is, 0 (idle) to 1 (hot): blend of memory footprint and
// recent CPU. 50%+ of one core counts as fully CPU-hot.
func hungerScore(memMB: Double, cpuPct: Double) -> Double {
    let memScore = min(max(log10(memMB + 1.0) / log10(4097.0), 0.0), 1.0)
    let cpuScore = min(max(cpuPct / 50.0, 0.0), 1.0)
    return 0.5 * memScore + 0.5 * cpuScore
}

// The distance from its cluster sun a process settles at: hungry processes
// live close to the core, idle ones float far out.
func homeRadius(memMB: Double, cpuPct: Double, pid: Int32) -> Double {
    let hunger = hungerScore(memMB: memMB, cpuPct: cpuPct)
    let minR = 3.5
    let maxR = 13.0
    let base = maxR - hunger * (maxR - minR)
    // ±10% per-pid jitter: same-hunger processes would otherwise share a shell.
    let jitter = 0.9 + 0.2 * stableUnitHash(pid, salt: 0x0B17_0B17)
    return base * jitter
}

final class BodyState {
    var velocity: SCNVector3
    var radius: CGFloat
    var homeRadius: Double
    var clusterCenter: SCNVector3
    let node: SCNNode
    var parentPid: Int32

    init(velocity: SCNVector3, radius: CGFloat, homeRadius: Double, clusterCenter: SCNVector3, node: SCNNode, parentPid: Int32) {
        self.velocity = velocity
        self.radius = radius
        self.homeRadius = homeRadius
        self.clusterCenter = clusterCenter
        self.node = node
        self.parentPid = parentPid
    }
}

// Force-directed layout step. Three forces, then heavily-damped integration so
// the system settles into a stable arrangement instead of oscillating:
//  1. a radial spring towing each body to its home distance from its cluster sun
//  2. magnet-style repulsion between every pair — bigger bodies push harder
//  3. parent-child springs binding process families
func stepPhysics(bodies: [Int32: BodyState], dt: Double) {
    guard !bodies.isEmpty else { return }
    let pids = Array(bodies.keys)

    var pos: [Int32: SCNVector3] = [:]
    pos.reserveCapacity(pids.count)
    for pid in pids { pos[pid] = bodies[pid]!.node.position }

    var accel: [Int32: SCNVector3] = [:]
    accel.reserveCapacity(pids.count)
    for pid in pids { accel[pid] = SCNVector3(0, 0, 0) }

    // 1. Radial spring toward the cluster sun ("core gravity", hunger-scaled home)
    for pid in pids {
        guard let body = bodies[pid], let p = pos[pid] else { continue }
        let c = body.clusterCenter
        let rx = p.x - c.x, ry = p.y - c.y, rz = p.z - c.z
        let r = sqrt(Double(rx * rx + ry * ry + rz * rz))
        let dir: SCNVector3 = r > 1e-6
            ? SCNVector3(rx / CGFloat(r), ry / CGFloat(r), rz / CGFloat(r))
            : SCNVector3(1, 0, 0)
        let pull = radialK * (body.homeRadius - r) // positive pushes out, negative pulls in
        accel[pid]!.x += dir.x * CGFloat(pull)
        accel[pid]!.y += dir.y * CGFloat(pull)
        accel[pid]!.z += dir.z * CGFloat(pull)
    }

    // 2. Magnet repulsion: the push A feels scales with B's size, so the big
    // memory hogs carve out space around themselves.
    for i in 0..<pids.count {
        let pidA = pids[i]
        guard let pA = pos[pidA], let bodyA = bodies[pidA] else { continue }
        for j in (i + 1)..<pids.count {
            let pidB = pids[j]
            guard let pB = pos[pidB], let bodyB = bodies[pidB] else { continue }
            let dx = Double(pB.x - pA.x), dy = Double(pB.y - pA.y), dz = Double(pB.z - pA.z)
            let r = sqrt(dx * dx + dy * dy + dz * dz)
            guard r > 1e-6 else { continue }
            let soft = max(r, 0.6)
            let ux = dx / r, uy = dy / r, uz = dz / r
            let aOnA = repulsionK * Double(bodyB.radius) / (soft * soft)
            let aOnB = repulsionK * Double(bodyA.radius) / (soft * soft)
            accel[pidA]!.x -= CGFloat(ux * aOnA)
            accel[pidA]!.y -= CGFloat(uy * aOnA)
            accel[pidA]!.z -= CGFloat(uz * aOnA)
            accel[pidB]!.x += CGFloat(ux * aOnB)
            accel[pidB]!.y += CGFloat(uy * aOnB)
            accel[pidB]!.z += CGFloat(uz * aOnB)
        }
    }

    // 3. Parent-child springs: process relations pull families together
    // (and push apart if squeezed closer than their rest length).
    for pid in pids {
        guard let body = bodies[pid], body.parentPid != pseudoRootPid,
              let parent = bodies[body.parentPid],
              let pC = pos[pid], let pP = pos[body.parentPid] else { continue }
        let dx = Double(pP.x - pC.x), dy = Double(pP.y - pC.y), dz = Double(pP.z - pC.z)
        let d = sqrt(dx * dx + dy * dy + dz * dz)
        guard d > 1e-6 else { continue }
        let rest = Double(body.radius + parent.radius) + 2.5
        let a = springK * (d - rest)
        let ux = dx / d, uy = dy / d, uz = dz / d
        accel[pid]!.x += CGFloat(ux * a)
        accel[pid]!.y += CGFloat(uy * a)
        accel[pid]!.z += CGFloat(uz * a)
        accel[body.parentPid]!.x -= CGFloat(ux * a)
        accel[body.parentPid]!.y -= CGFloat(uy * a)
        accel[body.parentPid]!.z -= CGFloat(uz * a)
    }

    // Heavy damping (~95% velocity loss per second) is what makes a
    // force-directed layout converge — the opposite of the orbital sim, where
    // any damping at all was a death-spiral bug.
    let damping = CGFloat(pow(0.05, dt))
    let maxSpeed: CGFloat = 8.0
    for pid in pids {
        guard let body = bodies[pid], let a = accel[pid], var p = pos[pid] else { continue }
        var v = body.velocity
        v.x = (v.x + a.x * CGFloat(dt)) * damping
        v.y = (v.y + a.y * CGFloat(dt)) * damping
        v.z = (v.z + a.z * CGFloat(dt)) * damping
        let speed = sqrt(Double(v.x * v.x + v.y * v.y + v.z * v.z))
        if speed > Double(maxSpeed) {
            let s = maxSpeed / CGFloat(speed)
            v.x *= s
            v.y *= s
            v.z *= s
        }
        p.x += v.x * CGFloat(dt)
        p.y += v.y * CGFloat(dt)
        p.z += v.z * CGFloat(dt)
        body.velocity = v
        body.node.position = p
    }

    // Hard safety net: guarantee no residual overlap even after integration.
    resolveCollisionsInPlace(bodies: bodies, pids: pids)
}

func resolveCollisionsInPlace(bodies: [Int32: BodyState], pids: [Int32]) {
    guard pids.count > 1 else { return }
    let margin = collisionMargin

    for _ in 0..<6 { // runs every frame, so a handful of iterations suffices
        var moved = false

        let suns: [(center: SCNVector3, radius: CGFloat)] = [
            (pClusterCenter, pSunRadius),
            (eClusterCenter, eSunRadius),
        ]
        for i in 0..<pids.count {
            let pidA = pids[i]
            guard let bodyA = bodies[pidA] else { continue }
            for sun in suns {
                let pA0 = bodyA.node.position
                let rx = pA0.x - sun.center.x, ry = pA0.y - sun.center.y, rz = pA0.z - sun.center.z
                let dSun = sqrt(Double(rx * rx + ry * ry + rz * rz))
                let minSun = Double(sun.radius + bodyA.radius) + 0.25
                if dSun < minSun {
                    moved = true
                    let dir: SCNVector3 = dSun < 1e-6
                        ? SCNVector3(1, 0, 0)
                        : SCNVector3(rx / CGFloat(dSun), ry / CGFloat(dSun), rz / CGFloat(dSun))
                    bodyA.node.position = SCNVector3(
                        sun.center.x + dir.x * CGFloat(minSun),
                        sun.center.y + dir.y * CGFloat(minSun),
                        sun.center.z + dir.z * CGFloat(minSun)
                    )
                    let vRadial = Double(bodyA.velocity.x * dir.x + bodyA.velocity.y * dir.y + bodyA.velocity.z * dir.z)
                    if vRadial < 0 {
                        bodyA.velocity.x -= CGFloat(2 * vRadial) * dir.x
                        bodyA.velocity.y -= CGFloat(2 * vRadial) * dir.y
                        bodyA.velocity.z -= CGFloat(2 * vRadial) * dir.z
                    }
                }
            }

            for j in (i + 1)..<pids.count {
                let pidB = pids[j]
                guard let bodyB = bodies[pidB] else { continue }
                let pA = bodyA.node.position
                let pB = bodyB.node.position
                let dx = pB.x - pA.x, dy = pB.y - pA.y, dz = pB.z - pA.z
                let dist = sqrt(Double(dx * dx + dy * dy + dz * dz))
                let minDist = Double(bodyA.radius + bodyB.radius) + Double(margin)
                if dist < minDist {
                    moved = true
                    let push = CGFloat(minDist - dist) / 2 + 0.001
                    let dir: SCNVector3
                    if dist < 1e-6 {
                        let h = stableUnitHash(pidA ^ pidB, salt: 0xABCD_EF01) * 2 * Double.pi
                        dir = SCNVector3(CGFloat(cos(h)), CGFloat(sin(h) * 0.5), CGFloat(sin(h)))
                    } else {
                        let inv = CGFloat(1.0 / dist)
                        dir = SCNVector3(dx * inv, dy * inv, dz * inv)
                    }
                    bodyA.node.position = SCNVector3(pA.x - dir.x * push, pA.y - dir.y * push, pA.z - dir.z * push)
                    bodyB.node.position = SCNVector3(pB.x + dir.x * push, pB.y + dir.y * push, pB.z + dir.z * push)

                    let relVel = SCNVector3(
                        bodyB.velocity.x - bodyA.velocity.x,
                        bodyB.velocity.y - bodyA.velocity.y,
                        bodyB.velocity.z - bodyA.velocity.z
                    )
                    let closing = Double(relVel.x * dir.x + relVel.y * dir.y + relVel.z * dir.z)
                    if closing < 0 {
                        let restitution = 0.6
                        let impulse = CGFloat(-(1 + restitution) * closing / 2)
                        bodyA.velocity.x -= impulse * dir.x
                        bodyA.velocity.y -= impulse * dir.y
                        bodyA.velocity.z -= impulse * dir.z
                        bodyB.velocity.x += impulse * dir.x
                        bodyB.velocity.y += impulse * dir.y
                        bodyB.velocity.z += impulse * dir.z
                    }
                }
            }
        }

        if !moved { break }
    }
}

func buildEdgesGeometry(pairs: [(SCNVector3, SCNVector3)]) -> SCNGeometry {
    if pairs.isEmpty {
        return SCNGeometry()
    }
    var vertices: [SCNVector3] = []
    vertices.reserveCapacity(pairs.count * 2)
    for (a, b) in pairs {
        vertices.append(a)
        vertices.append(b)
    }
    let source = SCNGeometrySource(vertices: vertices)
    let indices: [Int32] = Array(0..<Int32(vertices.count))
    let element = SCNGeometryElement(indices: indices, primitiveType: .line)
    let geometry = SCNGeometry(sources: [source], elements: [element])
    let material = SCNMaterial()
    material.diffuse.contents = NSColor.white.withAlphaComponent(0.28)
    material.lightingModel = .constant
    material.isDoubleSided = true
    geometry.materials = [material]
    return geometry
}

func buildStarfield(count: Int = 900, spread: Float = 90) -> SCNNode {
    var vertices: [SCNVector3] = []
    vertices.reserveCapacity(count)
    for _ in 0..<count {
        let x = Float.random(in: -spread...spread)
        let y = Float.random(in: -spread...spread)
        let z = Float.random(in: -spread...spread)
        vertices.append(SCNVector3(x, y, z))
    }
    let source = SCNGeometrySource(vertices: vertices)
    let indices: [Int32] = Array(0..<Int32(vertices.count))
    let element = SCNGeometryElement(indices: indices, primitiveType: .point)
    element.pointSize = 2
    element.minimumPointScreenSpaceRadius = 1
    element.maximumPointScreenSpaceRadius = 2.5
    let geometry = SCNGeometry(sources: [source], elements: [element])
    let material = SCNMaterial()
    material.diffuse.contents = NSColor(white: 0.65, alpha: 1.0) // below bloom threshold: crisp, not glowing
    material.lightingModel = .constant
    geometry.materials = [material]
    return SCNNode(geometry: geometry)
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var sceneView: SCNView!
    var scene: SCNScene!
    var systemNode: SCNNode!
    var edgesNode: SCNNode!
    var refreshTimer: Timer?
    var physicsTimer: Timer?

    var bodies: [Int32: BodyState] = [:]
    let physicsStep: TimeInterval = 1.0 / 30.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        let contentRect = NSRect(x: 0, y: 0, width: 1280, height: 860)

        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "3dtop — Process Planet Viewer"
        window.center()

        scene = SCNScene()
        scene.background.contents = NSColor.black
        // Distance fog: far planets fade toward black, which is what actually
        // sells depth on a 2D screen once everything is in motion.
        scene.fogColor = NSColor.black
        scene.fogStartDistance = 30
        scene.fogEndDistance = 110

        systemNode = SCNNode()
        scene.rootNode.addChildNode(systemNode)

        scene.rootNode.addChildNode(buildStarfield())

        // Two suns = the two CPU clusters. Both are light sources, so planets
        // get lit hemispheres facing whichever cluster is nearer.
        let pCount = sysctlInt32("hw.perflevel0.physicalcpu")
        let eCount = sysctlInt32("hw.perflevel1.physicalcpu")
        let pSun = makeSunNode(
            radius: pSunRadius,
            color: NSColor(calibratedRed: 1.0, green: 0.85, blue: 0.4, alpha: 1.0),
            lightColor: NSColor(calibratedRed: 1.0, green: 0.97, blue: 0.92, alpha: 1.0),
            lightIntensity: 1500,
            labelText: pCount > 0 ? "P cores ×\(pCount)" : "P cores"
        )
        pSun.position = pClusterCenter
        systemNode.addChildNode(pSun)

        let eSun = makeSunNode(
            radius: eSunRadius,
            color: NSColor(calibratedRed: 0.55, green: 0.75, blue: 1.0, alpha: 1.0),
            lightColor: NSColor(calibratedRed: 0.85, green: 0.92, blue: 1.0, alpha: 1.0),
            lightIntensity: 900,
            labelText: eCount > 0 ? "E cores ×\(eCount)" : "E cores"
        )
        eSun.position = eClusterCenter
        systemNode.addChildNode(eSun)

        // Faint cool-blue ambient fill so the dark sides of planets stay readable.
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 120
        ambient.color = NSColor(calibratedRed: 0.55, green: 0.6, blue: 0.75, alpha: 1.0)
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)

        edgesNode = SCNNode()
        systemNode.addChildNode(edgesNode)

        let camera = SCNCamera()
        camera.zFar = 500
        camera.fieldOfView = 60
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false // no auto-exposure pumping as bright planets pass by
        camera.bloomThreshold = 0.85
        camera.bloomIntensity = 1.1
        camera.bloomBlurRadius = 12
        camera.vignettingPower = 1.0
        camera.vignettingIntensity = 0.6
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 16, 46)
        cameraNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(cameraNode)

        sceneView = SCNView(frame: contentRect)
        sceneView.scene = scene
        sceneView.pointOfView = cameraNode
        sceneView.backgroundColor = .black
        sceneView.allowsCameraControl = true
        sceneView.showsStatistics = false
        sceneView.antialiasingMode = .multisampling2X
        sceneView.preferredFramesPerSecond = 30
        sceneView.isJitteringEnabled = false
        window.contentView = sceneView

        let hud = NSTextField(labelWithString:
            "3dtop — size = memory, color = heat (green→red)  •  your processes only  •  two suns = P/E core clusters (by sched priority)\n" +
            "Hungry (RAM+CPU) sink toward their sun, idle float out  •  processes repel like magnets, parent-child springs bind  •  drag/scroll"
        )
        hud.textColor = .white
        hud.backgroundColor = NSColor.black.withAlphaComponent(0.45)
        hud.isBezeled = false
        hud.drawsBackground = true
        hud.isEditable = false
        hud.font = NSFont.systemFont(ofSize: 12)
        hud.frame = NSRect(x: 12, y: contentRect.height - 46, width: 720, height: 36)
        hud.autoresizingMask = [.maxXMargin, .minYMargin]
        sceneView.addSubview(hud)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        refresh()
        let rt = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(rt, forMode: .common)
        refreshTimer = rt

        let pt = Timer(timeInterval: physicsStep, repeats: true) { [weak self] _ in
            self?.tickPhysics()
        }
        RunLoop.main.add(pt, forMode: .common)
        physicsTimer = pt
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    // Runs on the main thread at a fixed ~30Hz, same as the data-refresh timer —
    // avoids depending on SceneKit's render-loop delegate, which is sensitive to
    // window occlusion/focus state and isn't guaranteed to fire every frame.
    func tickPhysics() {
        stepPhysics(bodies: bodies, dt: physicsStep)

        #if DEBUG_OVERLAP
        let pidList = Array(bodies.keys)
        var worst = 0.0
        var violations = 0
        let debugSuns: [(SCNVector3, CGFloat)] = [(pClusterCenter, pSunRadius), (eClusterCenter, eSunRadius)]
        for i in 0..<pidList.count {
            guard let bodyA = bodies[pidList[i]] else { continue }
            let pA = bodyA.node.position
            for (center, sunR) in debugSuns {
                let sx = Double(pA.x - center.x), sy = Double(pA.y - center.y), sz = Double(pA.z - center.z)
                let dSun = sqrt(sx*sx + sy*sy + sz*sz)
                if dSun < Double(sunR + bodyA.radius) - 0.01 {
                    violations += 1
                    worst = max(worst, Double(sunR + bodyA.radius) - dSun)
                }
            }
            for j in (i+1)..<pidList.count {
                guard let bodyB = bodies[pidList[j]] else { continue }
                let pB = bodyB.node.position
                let dx = Double(pB.x-pA.x), dy = Double(pB.y-pA.y), dz = Double(pB.z-pA.z)
                let dist = sqrt(dx*dx+dy*dy+dz*dz)
                let minDist = Double(bodyA.radius + bodyB.radius)
                if dist < minDist - 0.01 {
                    violations += 1
                    worst = max(worst, minDist - dist)
                }
            }
        }
        FileHandle.standardError.write("OVERLAP-CHECK: \(pidList.count) bodies, \(violations) violations, worst=\(worst)\n".data(using: .utf8)!)
        #endif

        var pairs: [(SCNVector3, SCNVector3)] = []
        for body in bodies.values {
            if body.parentPid == pseudoRootPid {
                pairs.append((body.clusterCenter, body.node.position))
            } else if let parent = bodies[body.parentPid] {
                pairs.append((parent.node.position, body.node.position))
            }
        }
        edgesNode.geometry = buildEdgesGeometry(pairs: pairs)
    }

    func refresh() {
        let allSamples = fetchProcesses()
        let mine = filterToUserApps(allSamples)
        let samples = Array(mine.sorted { $0.rssKB > $1.rssKB }.prefix(maxProcesses))
        var sampleByPid: [Int32: ProcSample] = [:]
        for s in samples { sampleByPid[s.pid] = s }

        var currentPids = Set<Int32>()
        for s in samples {
            currentPids.insert(s.pid)
            let memMB = s.rssKB / 1024.0
            let radius = sizeForMemMB(memMB)
            let color = colorForMemMB(memMB)
            // Memory hogs (>1GB) get a Saturn-style ring; their collision radius
            // grows to cover the ring so the no-touch guarantee includes it.
            let hasRing = memMB > 1024
            let collisionRadius = hasRing ? radius * 1.95 : radius
            // Cluster assignment by scheduling priority (see constants above),
            // re-evaluated every refresh — a process whose priority changes
            // migrates to the other sun.
            let cluster = s.priority <= eClusterPriorityCutoff ? eClusterCenter : pClusterCenter
            let home = homeRadius(memMB: memMB, cpuPct: s.cpuPct, pid: s.pid)

            let effectiveParent: Int32
            if s.pid == s.ppid {
                effectiveParent = pseudoRootPid
            } else if sampleByPid[s.ppid] != nil {
                effectiveParent = s.ppid
            } else {
                effectiveParent = pseudoRootPid
            }

            if let body = bodies[s.pid] {
                body.radius = collisionRadius
                body.homeRadius = home
                body.clusterCenter = cluster
                body.parentPid = effectiveParent
                if let sphere = body.node.geometry as? SCNSphere {
                    SCNTransaction.begin()
                    SCNTransaction.animationDuration = 1.0
                    sphere.radius = radius
                    sphere.firstMaterial?.diffuse.contents = color
                    sphere.firstMaterial?.emission.contents = color
                    SCNTransaction.commit()
                }
                if let label = body.node.childNodes.first(where: { $0.name == "label" }) {
                    updateLabel(label, name: s.name, memMB: memMB, radius: radius)
                }
                updateRing(on: body.node, pid: s.pid, planetRadius: radius, hasRing: hasRing)
            } else {
                let sphere = SCNSphere(radius: radius)
                sphere.segmentCount = 24 // lit shading shows facets more than unlit did
                let material = SCNMaterial()
                material.diffuse.contents = color
                material.lightingModel = .lambert
                // Self-glow keeps the night side readable and the heat colors saturated.
                material.emission.contents = color
                material.emission.intensity = 0.22
                sphere.materials = [material]
                let node = SCNNode(geometry: sphere)

                // Spawn at the home distance from the cluster sun with no velocity;
                // the force layout takes it from there.
                let dir = stableDirectionForPid(s.pid)
                let offset = scaled(dir, CGFloat(home))
                node.position = SCNVector3(cluster.x + offset.x, cluster.y + offset.y, cluster.z + offset.z)
                node.scale = SCNVector3(0.001, 0.001, 0.001)
                node.opacity = 0

                let label = makeLabelNode(name: s.name, memMB: memMB, radius: radius)
                label.name = "label"
                node.addChildNode(label)
                updateRing(on: node, pid: s.pid, planetRadius: radius, hasRing: hasRing)

                systemNode.addChildNode(node)

                bodies[s.pid] = BodyState(velocity: SCNVector3(0, 0, 0), radius: collisionRadius, homeRadius: home, clusterCenter: cluster, node: node, parentPid: effectiveParent)

                SCNTransaction.begin()
                SCNTransaction.animationDuration = 0.8
                node.scale = SCNVector3(1, 1, 1)
                node.opacity = 1
                SCNTransaction.commit()
            }
        }

        for (pid, body) in bodies where !currentPids.contains(pid) {
            let node = body.node
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.6
            node.opacity = 0
            node.scale = SCNVector3(0.001, 0.001, 0.001)
            SCNTransaction.completionBlock = {
                node.removeFromParentNode()
            }
            SCNTransaction.commit()
            bodies.removeValue(forKey: pid)
        }
    }

    // Saturn-style ring for >1GB processes. Named with the planet radius baked in
    // so refreshes only rebuild it when the size actually changes.
    func updateRing(on node: SCNNode, pid: Int32, planetRadius: CGFloat, hasRing: Bool) {
        let existing = node.childNodes.first { $0.name?.hasPrefix("ring") == true }
        guard hasRing else {
            existing?.removeFromParentNode()
            return
        }
        let key = "ring-\(Int(planetRadius * 100))"
        if existing?.name == key { return }
        existing?.removeFromParentNode()

        let tube = SCNTube(innerRadius: planetRadius * 1.35, outerRadius: planetRadius * 1.9, height: 0.02)
        let material = SCNMaterial()
        material.diffuse.contents = NSColor(calibratedWhite: 0.9, alpha: 0.35)
        material.lightingModel = .constant
        material.isDoubleSided = true
        tube.materials = [material]

        let ring = SCNNode(geometry: tube)
        ring.name = key
        let tilt = stableUnitHash(pid, salt: 0x51A7_51A7) // stable per-pid so rings don't jump between refreshes
        ring.eulerAngles = SCNVector3(CGFloat(0.35 + tilt * 0.5), CGFloat(tilt * Double.pi), 0)
        node.addChildNode(ring)
    }

    func makeTextLabelNode(text labelText: String, radius: CGFloat) -> SCNNode {
        let text = SCNText(string: labelText, extrusionDepth: 0)
        text.font = NSFont.systemFont(ofSize: 6)
        text.flatness = 0.5
        let material = SCNMaterial()
        material.diffuse.contents = NSColor.white
        material.lightingModel = .constant
        text.materials = [material]

        let textNode = SCNNode(geometry: text)
        let scale: CGFloat = 0.045
        textNode.scale = SCNVector3(scale, scale, scale)
        textNode.position = SCNVector3(0, radius + 0.35, 0)
        textNode.constraints = [SCNBillboardConstraint()]
        return textNode
    }

    func makeLabelNode(name: String, memMB: Double, radius: CGFloat) -> SCNNode {
        return makeTextLabelNode(text: "\(name)  \(Int(memMB))MB", radius: radius)
    }

    func makeSunNode(radius: CGFloat, color: NSColor, lightColor: NSColor, lightIntensity: CGFloat, labelText: String) -> SCNNode {
        let geometry = SCNSphere(radius: radius)
        geometry.segmentCount = 36
        let material = SCNMaterial()
        material.diffuse.contents = color
        material.emission.contents = color
        material.emission.intensity = 1.6 // above the bloom threshold, so it visibly glows
        material.lightingModel = .constant
        geometry.materials = [material]
        let sun = SCNNode(geometry: geometry)

        let light = SCNLight()
        light.type = .omni
        light.intensity = lightIntensity
        light.color = lightColor
        sun.light = light

        let grow = SCNAction.scale(to: 1.07, duration: 1.6)
        grow.timingMode = .easeInEaseOut
        let shrink = SCNAction.scale(to: 1.0, duration: 1.6)
        shrink.timingMode = .easeInEaseOut
        sun.runAction(.repeatForever(.sequence([grow, shrink])))

        sun.addChildNode(makeTextLabelNode(text: labelText, radius: radius))
        return sun
    }

    func updateLabel(_ labelNode: SCNNode, name: String, memMB: Double, radius: CGFloat) {
        guard let text = labelNode.geometry as? SCNText else { return }
        text.string = "\(name)  \(Int(memMB))MB"
        labelNode.position = SCNVector3(0, radius + 0.35, 0)
    }
}

func buildMainMenu() -> NSMenu {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    appMenuItem.submenu = appMenu
    appMenu.addItem(withTitle: "Quit 3dtop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

    return mainMenu
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = buildMainMenu()
app.run()
