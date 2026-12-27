import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "getcourt_snow"
const CELL_WIDTH = 6
const MAX_BURSTS = 240
const IDLE_FROST_DELAY = 10
const FROST_GROW_RATE = 1 / 16
const FROST_THAW_RATE = 1.35

export default class extends Controller {
  static targets = ["canvas", "toggle"]

  connect() {
    this.ctx = this.canvasTarget.getContext("2d")
    this.enabled = localStorage.getItem(STORAGE_KEY) !== "off"
    this.reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.pointerWind = 0
    this.targetWind = 0
    this.lastPointerX = null
    this.lastPointerY = null
    this.time = 0
    this.rafId = null
    this.lastFrame = 0
    this.bursts = []
    this.drift = new Float32Array(0)
    this.frostBranches = []
    this.idleTime = 0
    this.frost = 0
    this.isDark = document.documentElement.classList.contains("dark")

    this.handleResize = this.resize.bind(this)
    this.handleVisibility = this.onVisibilityChange.bind(this)
    this.handlePointerMove = this.onPointerMove.bind(this)
    this.handlePointerDown = this.onPointerDown.bind(this)
    this.handleActivity = this.onActivity.bind(this)
    this.tick = this.render.bind(this)

    this.themeObserver = new MutationObserver(() => {
      this.isDark = document.documentElement.classList.contains("dark")
      if (this.reducedMotion && this.enabled) this.drawFrame(0)
    })
    this.themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] })

    window.addEventListener("resize", this.handleResize, { passive: true })
    document.addEventListener("visibilitychange", this.handleVisibility)
    window.addEventListener("pointermove", this.handlePointerMove, { passive: true })
    window.addEventListener("pointerdown", this.handlePointerDown, { passive: true })
    window.addEventListener("scroll", this.handleActivity, { passive: true })
    window.addEventListener("wheel", this.handleActivity, { passive: true })
    window.addEventListener("keydown", this.handleActivity, { passive: true })

    this.resize()
    this.syncState()
  }

  disconnect() {
    this.stop()
    this.themeObserver?.disconnect()
    window.removeEventListener("resize", this.handleResize)
    document.removeEventListener("visibilitychange", this.handleVisibility)
    window.removeEventListener("pointermove", this.handlePointerMove)
    window.removeEventListener("pointerdown", this.handlePointerDown)
    window.removeEventListener("scroll", this.handleActivity)
    window.removeEventListener("wheel", this.handleActivity)
    window.removeEventListener("keydown", this.handleActivity)
  }

  toggle() {
    this.enabled = !this.enabled
    localStorage.setItem(STORAGE_KEY, this.enabled ? "on" : "off")
    if (!this.enabled) {
      this.drift.fill(0)
      this.bursts = []
      this.idleTime = 0
      this.frost = 0
    }
    this.syncState()
  }

  syncState() {
    document.documentElement.classList.toggle("winter-snow-hidden", !this.enabled)
    if (this.hasToggleTarget) {
      this.toggleTarget.setAttribute("aria-pressed", String(this.enabled))
    }

    if (this.enabled) {
      if (this.reducedMotion) {
        this.stop()
        this.drawFrame(0)
      } else {
        this.start()
      }
    } else {
      this.stop()
      this.clear()
    }
  }

  onVisibilityChange() {
    if (document.hidden) {
      this.stop()
    } else if (this.enabled && !this.reducedMotion) {
      this.lastFrame = 0
      this.idleTime = 0
      this.start()
    }
  }

  onActivity() {
    this.idleTime = 0
  }

  onPointerMove(event) {
    if (!this.enabled || !this.width) return

    if (event.pointerType !== "touch") {
      const normalized = (event.clientX / this.width) * 2 - 1
      this.targetWind = normalized * 18
    }

    const x = event.clientX
    const y = event.clientY
    const dx = this.lastPointerX === null ? 0 : x - this.lastPointerX
    const dy = this.lastPointerY === null ? 0 : y - this.lastPointerY
    this.lastPointerX = x
    this.lastPointerY = y

    if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) {
      this.idleTime = 0
      if (!this.reducedMotion) {
        this.brushDrift(x, y, dx, dy)
      }
    }
  }

  onPointerDown(event) {
    this.idleTime = 0
    if (!this.enabled || this.reducedMotion) return
    if (event.pointerType !== "touch" && event.button !== 0) return
    if (event.target?.closest?.("a, button, input, select, textarea, label, [role='button']")) return

    this.scoopChunk(event.clientX, event.clientY)
  }

  resize() {
    const dpr = Math.min(window.devicePixelRatio || 1, 2)
    this.width = window.innerWidth
    this.height = window.innerHeight
    this.isMobile = this.width < 768
    this.driftBaseY = this.isMobile ? this.height - 56 : this.height
    this.maxDrift = this.isMobile ? 42 : 76

    this.canvasTarget.width = Math.floor(this.width * dpr)
    this.canvasTarget.height = Math.floor(this.height * dpr)
    this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0)

    this.resizeDrift()
    this.buildFrostBranches()
    this.buildFlakes()
    if (this.reducedMotion && this.enabled) this.drawFrame(0)
  }

  buildFrostBranches() {
    const w = this.width
    const h = this.height
    const scale = this.isMobile ? 0.58 : 1
    const branches = []

    // Seeded pseudo-random so resize gives crisp, consistent ice ferns
    let seed = 1337
    const rand = () => {
      seed = (seed * 16807) % 2147483647
      return (seed - 1) / 2147483646
    }

    const addBranch = (x, y, angle, length, startAt) => {
      const twigs = []
      const count = 4 + Math.floor(rand() * 3)
      for (let i = 1; i <= count; i++) {
        const t = i / (count + 0.6)
        const twigLen = length * (0.24 + (1 - t) * 0.24) * (0.75 + rand() * 0.45)
        const spread = 0.48 + rand() * 0.28
        twigs.push({ t, angle: angle - spread, len: twigLen })
        twigs.push({ t, angle: angle + spread, len: twigLen })
      }
      branches.push({ x, y, angle, length, startAt, twigs })
    }

    // 4 corners: delicate frost ferns creeping diagonally inward
    const corners = [
      { x: 0, y: 0, base: Math.PI * 0.25 },
      { x: w, y: 0, base: Math.PI * 0.75 },
      { x: 0, y: h, base: -Math.PI * 0.25 },
      { x: w, y: h, base: -Math.PI * 0.75 }
    ]

    for (const c of corners) {
      const fanCount = this.isMobile ? 4 : 6
      for (let i = 0; i < fanCount; i++) {
        const spread = ((i / (fanCount - 1)) - 0.5) * 1.15
        const angle = c.base + spread + (rand() - 0.5) * 0.14
        const edgeBias = 1 - Math.abs(spread) * 0.35
        const len = (72 + rand() * 68) * scale * edgeBias
        addBranch(c.x, c.y, angle, len, rand() * 0.28)
      }
    }

    // Sparse edge needles along top, bottom, left, right borders
    const horizStep = this.isMobile ? 130 : 170
    for (let x = horizStep * 0.7; x < w - horizStep * 0.5; x += horizStep) {
      const jx = x + (rand() - 0.5) * 40
      addBranch(jx, 0, Math.PI * 0.5 + (rand() - 0.5) * 0.6, (28 + rand() * 30) * scale, 0.2 + rand() * 0.35)
      addBranch(jx, h, -Math.PI * 0.5 + (rand() - 0.5) * 0.6, (24 + rand() * 26) * scale, 0.25 + rand() * 0.35)
    }

    const vertStep = this.isMobile ? 140 : 180
    for (let y = vertStep * 0.7; y < h - vertStep * 0.5; y += vertStep) {
      const jy = y + (rand() - 0.5) * 40
      addBranch(0, jy, (rand() - 0.5) * 0.6, (28 + rand() * 32) * scale, 0.2 + rand() * 0.35)
      addBranch(w, jy, Math.PI + (rand() - 0.5) * 0.6, (28 + rand() * 32) * scale, 0.2 + rand() * 0.35)
    }

    this.frostBranches = branches
  }

  resizeDrift() {
    const newCols = Math.ceil(this.width / CELL_WIDTH) + 1
    const oldDrift = this.drift
    const next = new Float32Array(newCols)

    if (oldDrift && oldDrift.length > 1) {
      for (let i = 0; i < newCols; i++) {
        const srcIdx = Math.min(
          oldDrift.length - 1,
          Math.round((i / Math.max(newCols - 1, 1)) * (oldDrift.length - 1))
        )
        next[i] = Math.min(oldDrift[srcIdx], this.maxDrift)
      }
    }

    this.drift = next
  }

  driftHeightAt(x) {
    if (!this.drift.length) return 0
    const idx = Math.max(0, Math.min(this.drift.length - 1, Math.round(x / CELL_WIDTH)))
    return this.drift[idx]
  }

  depositSnow(x, amount, spread = 4) {
    const center = Math.round(x / CELL_WIDTH)
    const len = this.drift.length
    if (!len) return

    for (let offset = -spread; offset <= spread; offset++) {
      const idx = center + offset
      if (idx < 0 || idx >= len) continue
      const weight = Math.exp(-(offset * offset) / (spread * spread * 0.45))
      this.drift[idx] = Math.min(this.maxDrift, this.drift[idx] + amount * weight)
    }
  }

  relaxDrift() {
    const drift = this.drift
    const len = drift.length
    const maxSlope = 1.8

    for (let i = 0; i < len - 1; i++) {
      const diff = drift[i] - drift[i + 1]
      if (Math.abs(diff) > maxSlope) {
        const shift = (diff - Math.sign(diff) * maxSlope) * 0.32
        drift[i] -= shift
        drift[i + 1] += shift
      }
    }
  }

  brushDrift(x, y, dx, dy) {
    const h = this.driftHeightAt(x)
    if (h < 1.5) return

    const surfaceY = this.driftBaseY - h
    if (y < surfaceY - 16 || y > this.driftBaseY + 6) return

    const radiusCells = 5
    const center = Math.round(x / CELL_WIDTH)
    const speed = Math.min(Math.hypot(dx, dy), 45)
    const strength = Math.min(0.85, 0.28 + speed * 0.014)
    const pushDir = dx === 0 ? (Math.random() < 0.5 ? -1 : 1) : Math.sign(dx)
    let removed = 0

    for (let offset = -radiusCells; offset <= radiusCells; offset++) {
      const idx = center + offset
      if (idx < 0 || idx >= this.drift.length) continue
      const falloff = 1 - Math.abs(offset) / (radiusCells + 1)
      const cut = this.drift[idx] * strength * falloff
      if (cut > 0.2) {
        this.drift[idx] = Math.max(0, this.drift[idx] - cut)
        removed += cut
      }
    }

    if (removed > 0.8) {
      // Push a small fraction of snow to the side of the swipe
      const sideX = x + pushDir * (radiusCells * CELL_WIDTH + 6)
      this.depositSnow(sideX, Math.min(removed * 0.06, 2.2), 3)

      const count = Math.min(12, Math.max(2, Math.round(removed / 5)))
      for (let i = 0; i < count; i++) {
        this.spawnBurst(
          x + (Math.random() - 0.5) * 26,
          Math.min(this.driftBaseY - 2, surfaceY + Math.random() * Math.min(h, 14)),
          dx * (2.5 + Math.random() * 2.5) + (Math.random() - 0.5) * 70,
          -45 - Math.random() * 95 + Math.min(0, dy * 1.5),
          1.4 + Math.random() * 2.6,
          false
        )
      }
    }
  }

  scoopChunk(x, y) {
    const h = this.driftHeightAt(x)
    if (h < 3) return

    const surfaceY = this.driftBaseY - h
    if (y < surfaceY - 18 || y > this.driftBaseY + 6) return

    const radiusCells = this.isMobile ? 7 : 10
    const center = Math.round(x / CELL_WIDTH)
    let removed = 0

    for (let offset = -radiusCells; offset <= radiusCells; offset++) {
      const idx = center + offset
      if (idx < 0 || idx >= this.drift.length) continue
      const norm = offset / radiusCells
      const falloff = Math.max(0, 1 - norm * norm)
      const cut = this.drift[idx] * (0.82 * falloff)
      if (cut > 0.2) {
        this.drift[idx] = Math.max(0, this.drift[idx] - cut)
        removed += cut
      }
    }

    if (removed < 2) return

    // Big snow chunks flying out of the crater
    const chunkCount = Math.min(6, Math.max(2, Math.round(removed / 35)))
    for (let i = 0; i < chunkCount; i++) {
      this.spawnBurst(
        x + (Math.random() - 0.5) * 34,
        surfaceY + Math.random() * Math.min(h * 0.7, 18),
        (Math.random() - 0.5) * 180,
        -135 - Math.random() * 145,
        4.5 + Math.random() * 5.0,
        true
      )
    }

    // Fine powder spray around the chunk
    const sprayCount = Math.min(28, Math.max(10, Math.round(removed / 8)))
    for (let i = 0; i < sprayCount; i++) {
      this.spawnBurst(
        x + (Math.random() - 0.5) * 44,
        surfaceY + Math.random() * Math.min(h, 20),
        (Math.random() - 0.5) * 230,
        -70 - Math.random() * 170,
        1.4 + Math.random() * 2.8,
        false
      )
    }
  }

  spawnBurst(x, y, vx, vy, radius, isChunk) {
    if (this.bursts.length >= MAX_BURSTS) this.bursts.shift()
    this.bursts.push({
      x,
      y,
      vx,
      vy,
      radius,
      isChunk,
      angle: Math.random() * Math.PI * 2,
      spin: (Math.random() - 0.5) * 6,
      life: 0,
      maxLife: isChunk ? 0.95 + Math.random() * 0.45 : 0.65 + Math.random() * 0.45,
      alpha: isChunk ? 0.92 : 0.65 + Math.random() * 0.3
    })
  }

  buildFlakes() {
    const area = this.width * this.height
    const isMobile = this.width < 768
    const maxCount = isMobile ? 42 : 95
    const count = Math.max(24, Math.min(maxCount, Math.round(area / (isMobile ? 9500 : 15500))))

    this.flakes = Array.from({ length: count }, (_, idx) => {
      const layer = idx % 10 === 0 ? 2 : idx % 3 === 0 ? 1 : 0
      return this.spawnFlake(layer, Math.random() * this.height)
    })
  }

  spawnFlake(layer, y = -16) {
    const isCrystal = layer === 2
    const radius = isCrystal
      ? 4.2 + Math.random() * 3.8
      : layer === 1
        ? 2.2 + Math.random() * 2.1
        : 1.0 + Math.random() * 1.4

    const speed = isCrystal
      ? 24 + Math.random() * 18
      : layer === 1
        ? 18 + Math.random() * 16
        : 10 + Math.random() * 12

    return {
      layer,
      isCrystal,
      x: Math.random() * (this.width + 40) - 20,
      y,
      radius,
      speed,
      swayAmp: isCrystal ? 18 + Math.random() * 18 : 8 + Math.random() * 14,
      swayFreq: 0.45 + Math.random() * 0.75,
      phase: Math.random() * Math.PI * 2,
      angle: Math.random() * Math.PI * 2,
      spin: (Math.random() - 0.5) * (isCrystal ? 0.85 : 0.3),
      alpha: isCrystal
        ? 0.55 + Math.random() * 0.35
        : layer === 1
          ? 0.35 + Math.random() * 0.4
          : 0.2 + Math.random() * 0.32
    }
  }

  start() {
    if (this.rafId !== null || document.hidden) return
    this.rafId = requestAnimationFrame(this.tick)
  }

  stop() {
    if (this.rafId !== null) {
      cancelAnimationFrame(this.rafId)
      this.rafId = null
    }
  }

  clear() {
    this.ctx.clearRect(0, 0, this.width, this.height)
  }

  render(timestamp) {
    if (!this.lastFrame) this.lastFrame = timestamp
    const dt = Math.min((timestamp - this.lastFrame) / 1000, 0.05)
    this.lastFrame = timestamp

    this.drawFrame(dt)
    this.rafId = requestAnimationFrame(this.tick)
  }

  drawFrame(dt) {
    this.time += dt
    this.pointerWind += (this.targetWind - this.pointerWind) * Math.min(dt * 1.6, 1)
    this.clear()

    const ctx = this.ctx
    const dark = this.isDark

    for (const flake of this.flakes) {
      if (dt > 0) {
        flake.y += flake.speed * dt
        flake.x += (Math.sin(this.time * flake.swayFreq + flake.phase) * flake.swayAmp + this.pointerWind * (flake.layer * 0.35 + 0.3)) * dt
        flake.angle += flake.spin * dt

        const landingY = this.driftBaseY - this.driftHeightAt(flake.x)
        if (flake.y >= landingY) {
          const amount = flake.isCrystal ? 11 : flake.layer === 1 ? 7.5 : 4.8
          this.depositSnow(flake.x, amount, flake.isCrystal ? 9 : 7)
          Object.assign(flake, this.spawnFlake(flake.layer, -18))
        }
        if (flake.x < -30) flake.x = this.width + 20
        if (flake.x > this.width + 30) flake.x = -20
      }

      if (flake.isCrystal) {
        this.drawCrystal(ctx, flake, dark)
      } else {
        ctx.beginPath()
        ctx.arc(flake.x, flake.y, flake.radius, 0, Math.PI * 2)
        if (dark) {
          ctx.fillStyle = `rgba(226, 240, 255, ${flake.alpha.toFixed(3)})`
          ctx.fill()
        } else {
          ctx.fillStyle = `rgba(147, 178, 228, ${(flake.alpha * 0.72).toFixed(3)})`
          ctx.fill()
          if (flake.layer === 1) {
            ctx.beginPath()
            ctx.arc(flake.x - flake.radius * 0.25, flake.y - flake.radius * 0.25, flake.radius * 0.48, 0, Math.PI * 2)
            ctx.fillStyle = `rgba(255, 255, 255, ${(flake.alpha * 0.85).toFixed(3)})`
            ctx.fill()
          }
        }
      }
    }

    if (dt > 0) {
      this.relaxDrift()
      this.updateFrost(dt)
    }
    if (this.frost > 0.005) this.drawFrost(ctx, dark)
    this.drawDrift(ctx, dark)
    this.updateAndDrawBursts(ctx, dt, dark)
  }

  updateFrost(dt) {
    this.idleTime += dt
    if (this.idleTime >= IDLE_FROST_DELAY) {
      this.frost = Math.min(1, this.frost + dt * FROST_GROW_RATE)
    } else if (this.frost > 0) {
      this.frost = Math.max(0, this.frost - dt * FROST_THAW_RATE)
    }
  }

  drawFrost(ctx, dark) {
    const f = this.frost
    const ease = f * f * (3 - 2 * f)
    const w = this.width
    const h = this.height

    ctx.save()

    // 1. Soft frosted glass edge mist (leaves center completely clear)
    const edgeSize = (this.isMobile ? 28 : 44) * (0.4 + 0.6 * ease)
    const edgeAlpha = (dark ? 0.16 : 0.24) * ease
    const edgeColor = dark ? `rgba(198, 228, 255, ${edgeAlpha.toFixed(3)})` : `rgba(147, 197, 253, ${edgeAlpha.toFixed(3)})`
    const transparent = dark ? "rgba(198, 228, 255, 0)" : "rgba(147, 197, 253, 0)"

    const edges = [
      [0, 0, 0, edgeSize, 0, 0, w, edgeSize],
      [0, h, 0, h - edgeSize, 0, h - edgeSize, w, edgeSize],
      [0, 0, edgeSize, 0, 0, 0, edgeSize, h],
      [w, 0, w - edgeSize, 0, w - edgeSize, 0, edgeSize, h]
    ]
    for (const [x0, y0, x1, y1, rx, ry, rw, rh] of edges) {
      const grad = ctx.createLinearGradient(x0, y0, x1, y1)
      grad.addColorStop(0, edgeColor)
      grad.addColorStop(1, transparent)
      ctx.fillStyle = grad
      ctx.fillRect(rx, ry, rw, rh)
    }

    // 2. Corner icy haze
    const cornerRadius = (this.isMobile ? 130 : 210) * (0.45 + 0.55 * ease)
    const cornerAlpha = (dark ? 0.22 : 0.30) * ease
    const cornerInner = dark ? `rgba(216, 238, 255, ${cornerAlpha.toFixed(3)})` : `rgba(186, 220, 255, ${cornerAlpha.toFixed(3)})`
    const cornerMid = dark ? `rgba(190, 222, 255, ${(cornerAlpha * 0.38).toFixed(3)})` : `rgba(147, 197, 253, ${(cornerAlpha * 0.42).toFixed(3)})`

    for (const [cx, cy] of [[0, 0], [w, 0], [0, h], [w, h]]) {
      const rad = ctx.createRadialGradient(cx, cy, 0, cx, cy, cornerRadius)
      rad.addColorStop(0, cornerInner)
      rad.addColorStop(0.45, cornerMid)
      rad.addColorStop(1, transparent)
      ctx.fillStyle = rad
      ctx.fillRect(cx === 0 ? 0 : w - cornerRadius, cy === 0 ? 0 : h - cornerRadius, cornerRadius, cornerRadius)
    }

    // 3. Crystalline frost fern branches creeping inward from corners & borders
    const crystalAlpha = (dark ? 0.46 : 0.52) * ease
    ctx.strokeStyle = dark
      ? `rgba(224, 242, 255, ${crystalAlpha.toFixed(3)})`
      : `rgba(120, 172, 232, ${crystalAlpha.toFixed(3)})`
    ctx.lineCap = "round"
    ctx.lineWidth = 1.05

    ctx.beginPath()
    for (const b of this.frostBranches) {
      const progress = Math.max(0, Math.min(1, (f - b.startAt) / (1 - b.startAt)))
      if (progress <= 0.01) continue

      const len = b.length * progress
      const ex = b.x + Math.cos(b.angle) * len
      const ey = b.y + Math.sin(b.angle) * len
      ctx.moveTo(b.x, b.y)
      ctx.lineTo(ex, ey)

      for (const twig of b.twigs) {
        if (progress <= twig.t) continue
        const twigProg = Math.min(1, (progress - twig.t) / (1 - twig.t))
        const tx = b.x + Math.cos(b.angle) * (b.length * twig.t)
        const ty = b.y + Math.sin(b.angle) * (b.length * twig.t)
        const tlen = twig.len * twigProg
        ctx.moveTo(tx, ty)
        ctx.lineTo(tx + Math.cos(twig.angle) * tlen, ty + Math.sin(twig.angle) * tlen)
      }
    }
    ctx.stroke()

    ctx.restore()
  }

  drawDrift(ctx, dark) {
    const drift = this.drift
    const len = drift.length
    if (len < 2) return

    let maxH = 0
    for (let i = 0; i < len; i++) {
      if (drift[i] > maxH) maxH = drift[i]
    }
    if (maxH < 0.5) return

    const baseY = this.driftBaseY

    ctx.beginPath()
    ctx.moveTo(0, baseY)
    ctx.lineTo(0, baseY - drift[0])

    for (let i = 0; i < len - 1; i++) {
      const x0 = i * CELL_WIDTH
      const y0 = baseY - drift[i]
      const x1 = (i + 1) * CELL_WIDTH
      const y1 = baseY - drift[i + 1]
      const midX = (x0 + x1) * 0.5
      const midY = (y0 + y1) * 0.5
      ctx.quadraticCurveTo(x0, y0, midX, midY)
    }

    const lastX = (len - 1) * CELL_WIDTH
    ctx.lineTo(lastX, baseY - drift[len - 1])
    ctx.lineTo(lastX, baseY)
    ctx.closePath()

    const grad = ctx.createLinearGradient(0, baseY - maxH, 0, baseY)
    if (dark) {
      grad.addColorStop(0, "rgba(226, 240, 255, 0.48)")
      grad.addColorStop(1, "rgba(186, 214, 248, 0.24)")
    } else {
      grad.addColorStop(0, "rgba(255, 255, 255, 0.94)")
      grad.addColorStop(1, "rgba(219, 234, 254, 0.80)")
    }
    ctx.fillStyle = grad
    ctx.fill()

    // Subtle ridge highlight along the snow surface
    ctx.beginPath()
    ctx.moveTo(0, baseY - drift[0])
    for (let i = 0; i < len - 1; i++) {
      const x0 = i * CELL_WIDTH
      const y0 = baseY - drift[i]
      const x1 = (i + 1) * CELL_WIDTH
      const y1 = baseY - drift[i + 1]
      ctx.quadraticCurveTo(x0, y0, (x0 + x1) * 0.5, (y0 + y1) * 0.5)
    }
    ctx.lineTo(lastX, baseY - drift[len - 1])
    ctx.strokeStyle = dark ? "rgba(235, 246, 255, 0.58)" : "rgba(186, 210, 242, 0.72)"
    ctx.lineWidth = 1.2
    ctx.stroke()
  }

  updateAndDrawBursts(ctx, dt, dark) {
    if (!this.bursts.length) return

    const gravity = 420
    const next = []

    for (const p of this.bursts) {
      if (dt > 0) {
        p.life += dt
        if (p.life >= p.maxLife) continue
        p.vy += gravity * dt
        p.vx *= Math.pow(0.86, dt * 60 / 10)
        p.x += p.vx * dt
        p.y += p.vy * dt
        p.angle += p.spin * dt
      }

      const fade = Math.max(0, 1 - p.life / p.maxLife)
      const alpha = p.alpha * fade

      if (p.isChunk) {
        ctx.save()
        ctx.translate(p.x, p.y)
        ctx.rotate(p.angle)
        ctx.fillStyle = dark
          ? `rgba(230, 243, 255, ${(alpha * 0.65).toFixed(3)})`
          : `rgba(255, 255, 255, ${(alpha * 0.95).toFixed(3)})`
        ctx.strokeStyle = dark
          ? `rgba(240, 248, 255, ${(alpha * 0.45).toFixed(3)})`
          : `rgba(170, 200, 238, ${(alpha * 0.65).toFixed(3)})`
        ctx.lineWidth = 0.8
        ctx.beginPath()
        ctx.ellipse(0, 0, p.radius * 1.15, p.radius * 0.78, 0, 0, Math.PI * 2)
        ctx.fill()
        ctx.stroke()
        ctx.restore()
      } else {
        ctx.beginPath()
        ctx.arc(p.x, p.y, p.radius, 0, Math.PI * 2)
        ctx.fillStyle = dark
          ? `rgba(232, 244, 255, ${(alpha * 0.85).toFixed(3)})`
          : `rgba(165, 196, 238, ${(alpha * 0.8).toFixed(3)})`
        ctx.fill()
      }

      next.push(p)
    }

    this.bursts = next
  }

  drawCrystal(ctx, flake, dark) {
    const r = flake.radius
    const branch = r * 0.42
    const alpha = dark ? flake.alpha : Math.min(flake.alpha * 0.85, 0.75)

    ctx.save()
    ctx.translate(flake.x, flake.y)
    ctx.rotate(flake.angle)
    ctx.strokeStyle = dark
      ? `rgba(232, 244, 255, ${alpha.toFixed(3)})`
      : `rgba(122, 158, 219, ${alpha.toFixed(3)})`
    ctx.lineWidth = 1.05
    ctx.lineCap = "round"

    ctx.beginPath()
    for (let i = 0; i < 6; i++) {
      const a = (Math.PI / 3) * i
      const cos = Math.cos(a)
      const sin = Math.sin(a)
      ctx.moveTo(0, 0)
      ctx.lineTo(cos * r, sin * r)

      const mx = cos * r * 0.58
      const my = sin * r * 0.58
      const a1 = a + Math.PI / 5
      const a2 = a - Math.PI / 5
      ctx.moveTo(mx, my)
      ctx.lineTo(mx + Math.cos(a1) * branch, my + Math.sin(a1) * branch)
      ctx.moveTo(mx, my)
      ctx.lineTo(mx + Math.cos(a2) * branch, my + Math.sin(a2) * branch)
    }
    ctx.stroke()
    ctx.restore()
  }
}
