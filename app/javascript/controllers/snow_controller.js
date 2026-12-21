import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "getcourt_snow"

export default class extends Controller {
  static targets = ["canvas", "toggle"]

  connect() {
    this.ctx = this.canvasTarget.getContext("2d")
    this.enabled = localStorage.getItem(STORAGE_KEY) !== "off"
    this.reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.pointerWind = 0
    this.targetWind = 0
    this.time = 0
    this.rafId = null
    this.lastFrame = 0
    this.isDark = document.documentElement.classList.contains("dark")

    this.handleResize = this.resize.bind(this)
    this.handleVisibility = this.onVisibilityChange.bind(this)
    this.handlePointerMove = this.onPointerMove.bind(this)
    this.tick = this.render.bind(this)

    this.themeObserver = new MutationObserver(() => {
      this.isDark = document.documentElement.classList.contains("dark")
      if (this.reducedMotion && this.enabled) this.drawFrame(0)
    })
    this.themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] })

    window.addEventListener("resize", this.handleResize, { passive: true })
    document.addEventListener("visibilitychange", this.handleVisibility)
    window.addEventListener("pointermove", this.handlePointerMove, { passive: true })

    this.resize()
    this.syncState()
  }

  disconnect() {
    this.stop()
    this.themeObserver?.disconnect()
    window.removeEventListener("resize", this.handleResize)
    document.removeEventListener("visibilitychange", this.handleVisibility)
    window.removeEventListener("pointermove", this.handlePointerMove)
  }

  toggle() {
    this.enabled = !this.enabled
    localStorage.setItem(STORAGE_KEY, this.enabled ? "on" : "off")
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
      this.start()
    }
  }

  onPointerMove(event) {
    if (event.pointerType === "touch" || !this.width) return
    const normalized = (event.clientX / this.width) * 2 - 1
    this.targetWind = normalized * 18
  }

  resize() {
    const dpr = Math.min(window.devicePixelRatio || 1, 2)
    this.width = window.innerWidth
    this.height = window.innerHeight
    this.canvasTarget.width = Math.floor(this.width * dpr)
    this.canvasTarget.height = Math.floor(this.height * dpr)
    this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    this.buildFlakes()
    if (this.reducedMotion && this.enabled) this.drawFrame(0)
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

        if (flake.y > this.height + 20) {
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
