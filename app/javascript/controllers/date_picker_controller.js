import { Controller } from "@hotwired/stimulus"

// Календарь игры: вместо нативного поля даты показывает месяц, в котором
// отмечают все занятия сразу — хоть «пн и чт на этой неделе, пн и ср на
// следующей». Переключатель режима над календарём продолжает расписание за
// последней отметкой: еженедельно по дням недели или ежемесячно по порядковому
// дню недели (а у legacy-серий — по числам месяца до явной смены режима).
export default class extends Controller {
  static targets = ["input", "dateField", "calendar", "title", "grid", "mode", "forecast", "warning", "repeatOption", "monthlyModeInput"]
  static values = {
    selected: Array,
    weekdays: Array,
    months: Array,
    shortMonths: Array,
    ordinals: Array,
    weekdayOrdinalSuffixes: Array,
    monthlyMode: String,
    legacyBoth: Boolean,
    modeDates: String,
    modeWeekly: String,
    modeMonthly: String,
    modeMonthlyWeekday: String,
    modeFinite: String,
    modeNext: String,
    modeFifthWarning: String,
    min: String,
    max: String
  }

  connect() {
    this.selected = new Set(this.selectedValue.filter(Boolean))
    this.month = this.startOfMonth(this.earliest() || this.today())
    this.activeMonthlyMode = this.monthlyModeValue || "weekday"
    this.legacyBoth = Boolean(this.legacyBothValue)

    // Нативное поле остаётся в форме и продолжает возить дату на сервер, но с
    // включённым JS его место занимает календарь.
    this.dateFieldTarget.classList.add("hidden")
    this.calendarTarget.classList.remove("hidden")
    this.render()
  }

  previousMonth() {
    this.month = new Date(this.month.getFullYear(), this.month.getMonth() - 1, 1)
    this.render()
  }

  nextMonth() {
    this.month = new Date(this.month.getFullYear(), this.month.getMonth() + 1, 1)
    this.render()
  }

  // Отметка — это занятие: клик добавляет день и снимает его обратно. Последнюю
  // отметку снять нельзя, иначе у игры не осталось бы даты.
  toggle(event) {
    const iso = event.currentTarget.dataset.date

    if (!this.selected.has(iso)) {
      this.selected.add(iso)
    } else if (this.selected.size > 1) {
      this.selected.delete(iso)
    }

    this.render()
  }

  repeatChanged(event) {
    const wasLegacyBoth = this.legacyBoth
    this.legacyBoth = false
    if (wasLegacyBoth || event.target.value !== "monthly") {
      // После явного ухода с legacy-режима (включая legacy_both -> monthly)
      // выбор «Ежемесячно» работает уже по новому правилу (N-й день недели).
      this.activeMonthlyMode = "weekday"
      if (this.hasMonthlyModeInputTarget) this.monthlyModeInputTarget.value = "weekday"
    }
    this.render()
  }

  get repeatMode() {
    if (this.legacyBoth) return "legacy_both"
    const checked = this.repeatOptionTargets.find((input) => input.checked)
    return checked ? checked.value : "none"
  }

  get weekly() {
    return this.repeatMode === "weekly" || this.repeatMode === "legacy_both"
  }

  get monthly() {
    return this.repeatMode === "monthly" || this.repeatMode === "legacy_both"
  }

  get monthlyByWeekday() {
    return this.activeMonthlyMode !== "day_of_month"
  }

  render() {
    this.titleTarget.textContent = `${this.monthsValue[this.month.getMonth()]} ${this.month.getFullYear()}`
    this.gridTarget.replaceChildren(...this.weekdayHeaders(), ...this.dayCells())

    const dates = this.sortedDates()
    this.inputTarget.value = dates.map((date) => this.iso(date)).join(",")
    this.dateFieldTarget.value = dates.length ? this.iso(dates[0]) : ""
    this.renderMode(dates)
    this.syncPrebooking(dates)
  }

  // Строка под сеткой пересказывает расписание словами: сколько занятий
  // отмечено, правило повтора и три ближайшие даты после последней отметки.
  renderMode(dates) {
    const parts = [ this.modeDatesValue.replace("%{count}", dates.length) ]

    if (this.weekly) {
      parts.push(this.modeWeeklyValue.replace("%{days}", this.weekdayNames(dates)))
    }
    if (this.monthly) {
      if (this.monthlyByWeekday) {
        parts.push(this.modeMonthlyWeekdayValue.replace("%{rules}", this.monthlyWeekdayNames(dates)))
      } else {
        parts.push(this.modeMonthlyValue.replace("%{days}", this.monthDayNames(dates)))
      }
    }
    if (!this.weekly && !this.monthly) {
      parts.push(this.modeFiniteValue)
    }

    this.modeTarget.textContent = parts.join(" · ")

    if (this.hasForecastTarget) {
      const upcoming = (this.weekly || this.monthly) ? this.nextForecastDates(dates, 3) : []
      if (upcoming.length) {
        const formatted = upcoming.map((d) => this.shortDateLabel(d)).join(", ")
        this.forecastTarget.textContent = this.modeNextValue.replace("%{dates}", formatted)
        this.forecastTarget.classList.remove("hidden")
      } else {
        this.forecastTarget.textContent = ""
        this.forecastTarget.classList.add("hidden")
      }
    }

    if (this.hasWarningTarget) {
      const hasFifth = this.monthly && this.monthlyByWeekday && dates.some((d) => this.nthOfMonth(d) === 5)
      if (hasFifth) {
        this.warningTarget.textContent = this.modeFifthWarningValue
        this.warningTarget.classList.remove("hidden")
      } else {
        this.warningTarget.textContent = ""
        this.warningTarget.classList.add("hidden")
      }
    }
  }

  // Предзапись и всё, что происходит после занятия, живёт у серии: одна дата
  // без повтора — обычная разовая игра.
  syncPrebooking(dates) {
    const series = dates.length > 1 || this.weekly || this.monthly
    const seriesOnly = [ "game_prebooking_enabled", "game_reset_lineup", "game_release_court_on_reset" ]

    seriesOnly.forEach((id) => {
      const checkbox = document.getElementById(id)
      if (!checkbox) return

      checkbox.disabled = !series
      // Очистку состава не снимаем: у серии она включена по умолчанию, и
      // щелчок повтором туда-обратно не должен её терять.
      if (!series && id !== "game_reset_lineup") checkbox.checked = false
    })

    const lockedHint = document.getElementById("game_prebooking_locked_hint")
    if (lockedHint) lockedHint.classList.toggle("hidden", series)
  }

  nthOfMonth(date) {
    return Math.floor((date.getDate() - 1) / 7) + 1
  }

  weekdayNames(dates) {
    return [ ...new Set(dates.map((date) => date.getDay())) ]
      .sort((left, right) => ((left + 6) % 7) - ((right + 6) % 7))
      .map((wday) => this.weekdaysValue[wday])
      .join(", ")
  }

  monthDayNames(dates) {
    return [ ...new Set(dates.map((date) => date.getDate())) ].sort((left, right) => left - right).join(", ")
  }

  monthlyWeekdayRules(dates) {
    const seen = new Set()
    const rules = []
    for (const date of dates) {
      const nth = this.nthOfMonth(date)
      const wday = date.getDay()
      const key = `${nth}-${wday}`
      if (!seen.has(key)) {
        seen.add(key)
        rules.push({ nth, wday })
      }
    }
    return rules.sort((a, b) => a.nth - b.nth || ((a.wday + 6) % 7) - ((b.wday + 6) % 7))
  }

  monthlyWeekdayNames(dates) {
    const ordinals = this.ordinalsValue.length === 5 ? this.ordinalsValue : ["1st", "2nd", "3rd", "4th", "5th"]
    const suffixes = Array.isArray(this.weekdayOrdinalSuffixesValue) ? this.weekdayOrdinalSuffixesValue : []
    return this.monthlyWeekdayRules(dates)
      .map(({ nth, wday }) => {
        const ordinal = suffixes.length === 7 ? `${nth}${suffixes[wday]}` : ordinals[nth - 1]
        return `${ordinal} ${this.weekdaysValue[wday]}`
      })
      .join(", ")
  }

  nextForecastDates(dates, count) {
    const last = dates[dates.length - 1]
    if (!last) return []

    const result = []
    const cursor = new Date(last.getFullYear(), last.getMonth(), last.getDate() + 1)
    for (let step = 0; step < 400 && result.length < count; step++) {
      if (this.matchesRepeat(cursor, dates)) {
        result.push(new Date(cursor))
      }
      cursor.setDate(cursor.getDate() + 1)
    }
    return result
  }

  shortDateLabel(date) {
    const month = this.shortMonthsValue[date.getMonth()] || this.monthsValue[date.getMonth()]?.slice(0, 3) || ""
    return `${date.getDate()} ${month}`
  }

  weekdayHeaders() {
    // Неделя начинается с понедельника, а подписи лежат в порядке Date#getDay.
    return [1, 2, 3, 4, 5, 6, 0].map((wday) => {
      const cell = document.createElement("span")
      cell.className = "pb-1 text-center text-[10px] uppercase tracking-wide text-gray-400 dark:text-slate-500"
      cell.textContent = this.weekdaysValue[wday]
      return cell
    })
  }

  dayCells() {
    const cells = []
    const day = this.startOfMonth(this.month)
    day.setDate(day.getDate() - (day.getDay() + 6) % 7)

    while (cells.length < 42) {
      cells.push(this.dayCell(new Date(day)))
      day.setDate(day.getDate() + 1)
    }

    return cells
  }

  dayCell(date) {
    const iso = this.iso(date)
    const cell = document.createElement("button")
    cell.type = "button"
    cell.dataset.date = iso
    cell.textContent = date.getDate()
    cell.disabled = this.outOfRange(iso)
    cell.className = this.cellClasses(date, iso)

    if (!cell.disabled) cell.dataset.action = "click->date-picker#toggle"
    if (date.getMonth() !== this.month.getMonth()) cell.classList.add("opacity-40")
    if (iso === this.iso(this.today())) cell.classList.add("ring-2", "ring-indigo-400", "dark:ring-indigo-300")

    return cell
  }

  cellClasses(date, iso) {
    // cursor-pointer явно: у кнопок в Tailwind v4 курсор по умолчанию обычный.
    const base = "flex min-h-11 cursor-pointer items-center justify-center rounded-md text-sm leading-tight transition disabled:cursor-not-allowed sm:min-h-12"

    if (this.selected.has(iso)) {
      return `${base} bg-indigo-600 font-semibold text-white hover:bg-indigo-700`
    }
    if (this.repeats(date)) {
      // Контур повтора: будущие вхождения визуально отличаются от ручных отметок.
      return `${base} bg-indigo-50 text-indigo-800 ring-1 ring-inset ring-indigo-300 hover:bg-indigo-100 dark:bg-indigo-500/20 dark:text-indigo-100 dark:ring-indigo-400/60 dark:hover:bg-indigo-500/30`
    }

    return `${base} bg-gray-50 text-gray-700 hover:bg-gray-100 disabled:opacity-40 disabled:hover:bg-gray-50 dark:bg-white/5 dark:text-slate-300 dark:hover:bg-white/10`
  }

  // Продолжение расписания начинается за последней отметкой — до неё занятия
  // ровно те, что отмечены руками.
  repeats(date) {
    const dates = this.sortedDates()
    const last = dates[dates.length - 1]
    if (!last || date <= last) return false

    return this.matchesRepeat(date, dates)
  }

  matchesRepeat(date, dates) {
    if (this.weekly && dates.some((selected) => selected.getDay() === date.getDay())) return true
    if (this.monthly) {
      if (this.monthlyByWeekday) {
        const nth = this.nthOfMonth(date)
        const wday = date.getDay()
        return dates.some((selected) => this.nthOfMonth(selected) === nth && selected.getDay() === wday)
      }
      return dates.some((selected) => selected.getDate() === date.getDate())
    }
    return false
  }

  outOfRange(iso) {
    return (this.minValue && iso < this.minValue) || (this.maxValue && iso > this.maxValue)
  }

  sortedDates() {
    return [...this.selected].sort().map((iso) => this.parse(iso))
  }

  earliest() {
    return this.sortedDates()[0]
  }

  // Даты живут в локальном времени: iso8601 через toISOString сдвинул бы день
  // на часовых поясах восточнее Гринвича.
  iso(date) {
    if (!date) return ""

    return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`
  }

  parse(iso) {
    const [year, month, day] = iso.split("-").map(Number)
    return new Date(year, month - 1, day)
  }

  startOfMonth(date) {
    return new Date(date.getFullYear(), date.getMonth(), 1)
  }

  today() {
    const now = new Date()
    return new Date(now.getFullYear(), now.getMonth(), now.getDate())
  }
}
