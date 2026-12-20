# Design System: AMOLED Music (Terminal YouTube Music Player)
**Project ID:** `projects/10556425877282516733`

## 1. Visual Theme & Atmosphere
An **ultra-clean, battery-conscious AMOLED dark** music streaming experience that balances **modern editorial clarity** with **utilitarian monospace precision**. Pure pitch-black canvases eliminate screen glow and conserve OLED power, while crisp hairline borders and subtle charcoal surface steps create quiet, distraction-free hierarchy. High-energy crimson-rose accents guide primary playback actions without cluttering the listening space.

---

## 2. Color Palette & Roles
* **Pure Void Black (`#000000`):** Primary background and base surface (`background`, `surface`) — turns off OLED pixels for maximum contrast and minimal battery draw.
* **Abyssal Obsidian (`#050506`) & Deep Charcoal (`#070709`):** Lowest-elevation surface tones (`surface-dim`, `surface-container-lowest`) for subtle recessed areas.
* **Midnight Slate (`#0D0D10`):** Low-elevation container surface (`surface-container-low`) used for active track rows, search inputs, and interactive artist cards.
* **Graphite Surface (`#141418`):** Mid-elevation container (`surface-container`) for active navigation items, secondary buttons, and hover states.
* **Elevated Charcoal (`#1C1C22`) & Steel Surface (`#26262E`):** High-elevation surfaces (`surface-container-high`, `surface-container-highest`) for hover feedback and raised controls.
* **Crimson Rose (`#E11D48`):** Primary brand accent (`primary`) used for main play buttons ("Tümünü Çal"), active equalizer indicators, and focused input borders.
* **Deep Ruby (`#BE123C`):** Primary hover state (`primary-hover`) for interactive primary buttons.
* **Soft Coral Rose (`#FB7185`):** Focus ring and secondary highlight accent (`accent`).
* **Dark Velvet Maroon (`#2D0812`) & Blush Tint (`#FFCCD5`):** Primary container (`primary-container`) and its high-contrast foreground text (`on-primary-container`).
* **Crisp Alabaster (`#F4F4F6`) & Pure White (`#FFFFFF`):** Primary text on dark surfaces (`on-surface`, `on-background`) and text on crimson primary buttons (`on-primary`).
* **Cool Silver (`#A1A1AA`) & Muted Zinc (`#71717A`):** Secondary metadata, artist names, and placeholder text (`on-surface-variant`, `text-muted`).
* **Hairline Zinc (`#27272A`) & Slate Border (`#3F3F46`):** Subtle `1px` structural dividers (`outline-variant`) and stronger focus/control borders (`outline`).
* **Emerald Mint (`#34D399`) & Soft Coral Red (`#F87171`):** Semantic success (`success`) and error (`error`) feedback states.

---

## 3. Typography Rules
* **Display & Headlines (`Wix Madefor Display`):** Used for page headers and section titles with tight negative tracking (`-0.75px` at `40px` desktop display, `-0.5px` at `28px` mobile display) and `600`–`700` weight to anchor each screen clearly.
* **Body & UI Labels (`Instrument Sans`):** Clean, neutral sans-serif for track titles (`15px` / `400`), subtitles (`13px` / `400`), and interactive button/tab labels (`14px` / `600`, `12px` / `500`).
* **Metadata & Counters (`Source Code Pro`):** Monospace `12px` (`500` weight) with `tabular-nums` for track indices (`#`), durations (`03:34`), and library counts (`42 favori • 8 sanatçı`), preserving the utilitarian terminal character.

---

## 4. Component Stylings
* **Buttons:**
  * *Primary Action ("Tümünü Çal"):* **Pill-shaped** (`9999px` radius), filled with Crimson Rose (`#E11D48`), crisp white label and filled play icon, transitioning smoothly (`120ms ease-out`) to Deep Ruby (`#BE123C`) on hover.
  * *Secondary / Icon Buttons ("Karıştır", Filter Chips):* **Pill-shaped** (`9999px` radius), Graphite Surface (`#141418`) or Midnight Slate (`#0D0D10`) fill with a `1px` Hairline Zinc (`#27272A`) border and Cool Silver (`#A1A1AA`) icon.
* **Cards & Containers:**
  * *Track Rows:* **Gently rounded corners** (`12px` radius) with Midnight Slate (`#0D0D10`) fill for active/hovered rows, separated by `1px` Hairline Zinc (`#27272A`) dividers, zero drop shadows (flat, border-defined depth).
  * *Interactive Artist Cards:* **Generously rounded corners** (`16px` radius), Midnight Slate (`#0D0D10`) background, `1px` Hairline Zinc (`#27272A`) border, circular (`9999px`) artist avatar, centered title and tabular count.
* **Inputs & Forms:**
  * *Search Bars:* **Pill-shaped** (`9999px` radius), Midnight Slate (`#0D0D10`) fill, `1px` Hairline Zinc (`#27272A`) stroke that shifts to Crimson Rose (`#E11D48`) on focus, with a leading search icon (`18px`) and muted placeholder text (`#71717A`).

---

## 5. Layout Principles
* **Flat Depth & Hairline Structure:** Elevation is communicated strictly through surface brightness steps (`#000000` → `#0D0D10` → `#141418` → `#1C1C22`) and `1px` borders (`#27272A`) rather than heavy shadows or blur effects.
* **Spacing Rhythm:** Built on a consistent `4px` base scale (`4px` xs, `8px` sm, `16px` md, `24px` lg, `32px` xl, `48px` 2xl).
* **Responsive Navigation:** Desktop uses a fixed `240px` (`w-60`) left navigation rail with a right hairline border (`#27272A`) and bottom library summary, paired with a centered `max-w-5xl` content column (`4-column` artist grid). Mobile stacks into a single-column vertical flow with full-width pill action buttons, `16px` horizontal padding, and reserved bottom clearance (`pb-36`) for the persistent mini-player dock.
