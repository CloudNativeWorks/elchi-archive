---
name: Elchi Archive
description: The public download portal for Elchi, signed like an airport terminal. Pick the way, copy the command, verify the file.
colors:
  signal-yellow: "#ffd200"
  pale-yellow: "#fff4c2"
  ink: "#111111"
  ink-2: "#333333"
  ink-3: "#595959"
  rule-grey: "#e2e2dc"
  code-ground: "#f3f3ef"
  code-bar: "#e9e9e3"
  white: "#ffffff"
typography:
  display:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "clamp(32px, 3.8vw, 54px)"
    fontWeight: 700
    lineHeight: 1.1
    letterSpacing: "-0.01em"
  headline:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "clamp(30px, 3.4vw, 46px)"
    fontWeight: 700
    lineHeight: 1.1
  title:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "30px"
    fontWeight: 700
    lineHeight: 1.2
  sign-label:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "23px"
    fontWeight: 700
    lineHeight: 1.15
  subtitle:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "21px"
    fontWeight: 700
    lineHeight: 1.25
  sign-label-compact:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "20px"
    fontWeight: 700
    lineHeight: 1.15
  subtitle-compact:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "18px"
    fontWeight: 700
    lineHeight: 1.25
  lead:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "17px"
    fontWeight: 700
    lineHeight: 1.3
  body:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "16px"
    fontWeight: 400
    lineHeight: 1.55
  label:
    fontFamily: "Atkinson Hyperlegible Next, system-ui, -apple-system, Segoe UI, sans-serif"
    fontSize: "15px"
    fontWeight: 400
    lineHeight: 1.4
  mono-command:
    fontFamily: "Atkinson Hyperlegible Mono, ui-monospace, SF Mono, Menlo, Consolas, monospace"
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.75
  mono-version:
    fontFamily: "Atkinson Hyperlegible Mono, ui-monospace, SF Mono, Menlo, Consolas, monospace"
    fontSize: "22px"
    fontWeight: 700
    lineHeight: 1.2
  mono-hash:
    fontFamily: "Atkinson Hyperlegible Mono, ui-monospace, SF Mono, Menlo, Consolas, monospace"
    fontSize: "13.5px"
    fontWeight: 400
    lineHeight: 1.5
rounded:
  none: "0px"
spacing:
  hair: "6px"
  sm: "14px"
  md: "28px"
  lg: "40px"
  xl: "56px"
  xxl: "72px"
  gutter: "48px"
  gutter-mobile: "20px"
components:
  sign:
    backgroundColor: "transparent"
    textColor: "{colors.ink}"
    typography: "{typography.sign-label}"
    rounded: "{rounded.none}"
    padding: "0 0 0 20px"
    height: "92px"
  sign-selected:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.white}"
    rounded: "{rounded.none}"
  sign-arrow:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.white}"
    width: "64px"
  sign-arrow-selected:
    backgroundColor: "{colors.signal-yellow}"
    textColor: "{colors.ink}"
    width: "64px"
  segment:
    backgroundColor: "transparent"
    textColor: "{colors.ink}"
    rounded: "{rounded.none}"
    padding: "0 18px"
    height: "44px"
  segment-selected:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.signal-yellow}"
    rounded: "{rounded.none}"
  copy-button:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.white}"
    rounded: "{rounded.none}"
    padding: "0 14px"
    height: "30px"
  copy-button-hover:
    backgroundColor: "{colors.ink-2}"
    textColor: "{colors.white}"
  copy-button-done:
    backgroundColor: "{colors.signal-yellow}"
    textColor: "{colors.ink}"
  command-box:
    backgroundColor: "{colors.code-ground}"
    textColor: "{colors.ink}"
    typography: "{typography.mono-command}"
    rounded: "{rounded.none}"
    padding: "14px 18px"
  download-mark:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.white}"
    size: "26px"
  download-mark-hover:
    backgroundColor: "{colors.signal-yellow}"
    textColor: "{colors.ink}"
    size: "26px"
  next-mark:
    backgroundColor: "{colors.signal-yellow}"
    textColor: "{colors.ink}"
    size: "32px"
  latest-tag:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.signal-yellow}"
    padding: "2px 8px"
  route-line:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.white}"
    height: "44px"
  note:
    backgroundColor: "{colors.pale-yellow}"
    textColor: "{colors.ink}"
    padding: "12px 16px"
  info:
    backgroundColor: "{colors.code-ground}"
    textColor: "{colors.ink-2}"
    padding: "12px 16px"
---

# Design System: Elchi Archive

## Overview

**Creative North Star: "The Terminal Sign"**

The archive is signed like an airport: a full-width yellow band asks one question, black-outlined signs answer it, and the chosen sign turns black with its arrow pointing down at the command for that way. A pale band asks the second question when the path has one. Below that the page is white and quiet: one heading, one line of context, the command, and a narrow column saying what the path installs and what it needs. Every surface exists to pick a path, copy a command, or verify a file.

The world is white paper, near-black ink and a single signal yellow. Square corners, 2px ink outlines, flat fills, no shadows, no gradients, no imagery. Depth is replaced by inversion: a selected thing goes ink-black, and the mark inside it goes yellow. Arrows are drawn as SVG strokes with square caps and sit in solid square tiles.

This is its own look, simpler than elchi.io and deliberately not a copy of it: no terrain or contour drawing, no relief, no big rounded marketing panels, no map lettering. The Elchi logo and the product name stay, at the left of the header, in their own colours.

**Key Characteristics:**
- Yellow means "decide here" or "you are here", nothing else.
- Selection is inversion to ink, never a tint, glow or lift.
- Square everything: 0px radius on every control, band and box.
- Drawn SVG arrows in square tiles are the only iconography.
- One sans (Atkinson Hyperlegible Next) for language; its Mono only for what gets typed or compared.
- Commands render exactly as they paste.

## Colors

One loud colour on white and ink; everything else is a grey doing a job.

### Primary
- **Signal Yellow** (#ffd200): the decision band behind "Where does Elchi run?", and the current-route marks: the selected sign's arrow tile, a selected segment's label, the route line's path name, separators and Change link, the open disclosure square, the Next mark, the copied-state of Copy, the hovered download mark, the "latest" tag text, and text selection.

### Secondary
- **Pale Yellow** (#fff4c2): the second decision band (layout or variant question, the Releases component picker) and warning notes that must be read before running something. Also the link hover wash and the sha Copy hover.

### Neutral
- **Ink** (#111111): text, 2px outlines, arrow tiles, selected sign and segment fills, the route line, section rules (2px) under release versions and above Reference and Verify.
- **Ink 2** (#333333): running paragraphs, list text, flag descriptions, header nav links; Copy hover.
- **Ink 3** (#595959): dates, file descriptions, defaults, footnotes, table headers, hashes in the aside. The lightest text allowed.
- **Rule Grey** (#e2e2dc): 1px dividers: header bottom, disclosure rows, aside lists, release file rows, footer.
- **Code Ground** (#f3f3ef): command boxes, inline code, info notes, the port table, the prerequisite strip.
- **Code Bar** (#e9e9e3): reserved code-bar ground (declared, not currently painted).
- **White** (#ffffff): the page.

The Elchi logo carries its own blue (#0066cc) and grey (#86868B). Those belong to the logo only and are not palette colours.

### Named Rules
**The Two Places Rule.** Signal yellow appears only as a decision band or as a mark of the current route or a just-completed action. It never fills a card, a heading, a badge for decoration, or a button at rest.

**The Pale Is Second Rule.** Pale yellow is the second question and the "read this first" note. A note that is merely informative sits on code ground instead.

## Typography

**Display Font:** Atkinson Hyperlegible Next (with system-ui, -apple-system, Segoe UI, sans-serif), self-hosted woff2, variable 200 to 800.
**Body Font:** Atkinson Hyperlegible Next.
**Label/Mono Font:** Atkinson Hyperlegible Mono (with ui-monospace, SF Mono, Menlo, Consolas, monospace), self-hosted woff2.

**Character:** A legibility face set heavy and plain, like signage lettering; its Mono shares the same letter shapes so a version string reads as part of the same voice.

### Hierarchy
- **Display** (700, clamp(32px, 3.8vw, 54px), 1.1, -0.01em): the one decision question in the yellow band.
- **Headline** (700, clamp(30px, 3.4vw, 46px), 1.1): section heads, Releases and Verify a download.
- **Title** (700, 30px, 1.2; 22px at ≤720): the chosen variant's heading, the Reference heading, the release panel heading.
- **Sign label** (700, 23px, 1.15; 20px at ≤720) with a 15px sub line: the four signs.
- **Subtitle** (700, 21px to 22px): the second-band question (18px at ≤720), reference h3, release sub-heads, Verify h3.
- **Body** (400, 16px, 1.55): paragraphs, capped at 72ch.
- **Label** (400 or 700, 15px): nav, aside lists, notes, flag tables, route line. 13.5px to 14px for dates, defaults and footnotes.
- **Mono command** (400, 13px, 1.75): command boxes.
- **Mono version** (700, 22px, 1.2): release version heads. 500 13px in the aside's installs list.
- **Mono hash** (400, 13.5px): sha256 values.

### Named Rules
**The Typed Or Compared Rule.** Mono is for strings a person types, pastes or compares: commands, flags, paths, versions, hashes, ports. Prose, labels and buttons stay in Next.

**The Heavy Or Regular Rule.** Weights are 700 for anything that names or labels and 400 for reading text. No light weights, no italics for emphasis.

## Layout

A single centred wrap, max 1360px, with a 48px gutter (20px at ≤720). Bands run full width; their content sits in the same wrap.

The install section is a stack: yellow band (32px top, 36px bottom) with the question and a four-column sign grid at 6px gaps; pale band (min 76px) with the second question and segments inline; then the path body, a two-column grid of a fluid main column and a 280px aside at a 56px gap (40px top, 72px bottom). The aside is sticky at top 64px with its own scroll. When the signs scroll away, a 44px ink route line slides down from the top (transform, .22s) naming the current path and variant.

Rhythm runs 6 / 14 / 28 / 40 / 56 / 72px: 6px between signs and segments, 14px around commands and notes, 28px before Next, 40px between reference sections, 56px section-head tops, 72px section bottoms.

**At ≤1100px** the signs become two columns, the path body one column, and the content reorders: quick start first, then the aside (no longer sticky, its section index in two columns), then the reference. Verify's three columns stack.

**At ≤720px** the signs stack to one column (72px tall, 52px arrow tile), the header wraps with the nav on its own line, the aside's section index is hidden, flag and port tables collapse, and release file rows become a two-row grid: file and download on top, sha below.

### Named Rules
**The Choose Before You Read Rule.** The decision bands and the command come before any reference depth at every width. Reordering may move the aside; it never pushes the command below reference material.

## Elevation & Depth

Flat. No box-shadow anywhere and no gradients. Depth is said with inversion (ink fill, yellow mark), 2px ink rules, and the contrast between white page, code ground and the two yellows. The route line is the only layer that floats, and it does so by being solid ink, not by casting a shadow.

### Named Rules
**The Inversion Not Lift Rule.** A selected or active element inverts to ink. Nothing rises, glows or casts a shadow.

## Shapes

Square corners throughout (0px) on signs, segments, buttons, command boxes, notes and marks. Outlines are 2px ink on interactive choices, 1px ink on the small sha Copy, 1px rule grey on dividers, 2px ink as a section rule. Marks are solid squares (64px sign tile, 32px Next, 26px download, 22px disclosure) with a centred drawn arrow.

### The arrow system
One drawn arrow, a 24-unit SVG: a shaft and an open head, `stroke-width 2.6`, `stroke-linecap square`, `fill none`, `stroke currentColor`. Right-pointing (`M4 12h15M13 6l6 6-6 6`) means "this way" (signs, Next, route separator); down-pointing (`M12 4v15M6 13l6 6 6-6`) means "it lands here" (download). A selected sign rotates its right arrow 90deg to point down at the command (.24s). Arrows take the tile's text colour: white on ink, ink on yellow.

## Components

### Signs (the first decision)
Wayfinding boards, one per install path, in a tablist.
- **Shape:** square, 2px ink outline, min 92px tall; a label and one sub line on the left, a 64px ink arrow tile on the right running full height.
- **Rest:** transparent on the yellow band, ink text, white arrow on ink.
- **Hover:** a 40% white wash.
- **Selected:** ink fill, white text, the arrow tile turns signal yellow with an ink arrow rotated to point down.
- **Focus:** 3px ink outline, 3px offset.

### Segments (the second decision)
Square choice buttons on the pale band, used for the layout/variant question and the Releases component picker.
- **Shape:** 44px tall, 18px side padding, 2px ink outline, 700 16px (40px / 15px in the compact wrap variant).
- **Hover:** a 35% signal-yellow wash.
- **Selected:** ink fill with signal-yellow text.

### Command box
The product. A code-ground box with a 1px #d9d9d2 border, a right-aligned Copy bar on top, and the command below in Mono 13px / 1.75, `white-space: pre`, horizontal scroll, never wrapped.
- **Copy:** 30px ink button, white 700 14px label; hover Ink 2; after copying it turns signal yellow and reads "Copied" for 1.6s, announced through a live region.

### Notes
- **Info** (code ground, Ink 2 text): context.
- **Note** (pale yellow, ink text): read this before running. Both 12px 16px padding, 15px, max 72ch.

### Releases
A version head in Mono 700 22px over a 2px ink rule, with the latest tag (ink, yellow text, 13px 700) and the date in Ink 3. File rows divided by rule grey: file name bold with a description, a shortened sha in Mono with a small outlined Copy (pale-yellow hover, yellow when done), and a Download link led by a 26px ink download mark that turns yellow on hover.

### Navigation
- **Header:** 64px, logo plus "Archive" in 700 17px, nav links in 15px Ink 2 underlined on hover, GitHub bold at the right, a 1px rule below.
- **Route line:** fixed 44px ink bar, white text, the path name in yellow, a yellow drawn arrow as separator, a yellow Change link.
- **Next link:** 32px yellow Next mark with an ink arrow, then the link in 700 17px.
- **Links:** ink, 1.5px underline at 40% ink, 3px offset; hover makes the underline solid and washes pale yellow.

### Disclosures
Reference groups. A 1px rule-grey row, a 22px ink square marker that turns signal yellow when open, the summary in 700, content indented 34px (0 at ≤720).

## Do's and Don'ts

### Do:
- **Do** keep every command box `white-space: pre` with one complete command per line; a continued command uses an explicit trailing ` \` on each line it continues.
- **Do** keep signal yellow (#ffd200) to decision bands and current-route or just-done marks.
- **Do** show selection by inverting to ink with a yellow or white mark.
- **Do** draw every arrow as the 2.6-stroke square-cap SVG inside a solid square tile.
- **Do** set commands, versions and hashes in Atkinson Hyperlegible Mono and everything else in Atkinson Hyperlegible Next.
- **Do** keep 0px corners and 2px ink outlines on interactive choices.
- **Do** keep the Elchi logo in the header in its own colours.

### Don't:
- **Don't** copy elchi.io's relief style: no terrain or contour lines, no relief shading, no big rounded marketing panels, no map lettering.
- **Don't** add box-shadows, gradients or rounded corners.
- **Don't** use yellow as a decorative fill, a heading colour or a resting button colour.
- **Don't** wrap, reflow or split a command across lines without a continuation, and don't put two commands on one line.
- **Don't** use emoji, icon fonts or text characters as icons.
- **Don't** add decoration that does not help pick a path, copy a command or verify a download.
