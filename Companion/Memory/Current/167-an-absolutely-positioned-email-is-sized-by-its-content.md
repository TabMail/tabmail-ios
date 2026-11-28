# 167 — An email made only of absolutely positioned blocks is sized by its content (ios#1680, 2026-11-28)

**Status:** Current. Applies to `_measureBodyHeightJS` (`window.__tmMeasureBodyHeight`, installed in
the document-start render bootstrap) and its three callers: `monitorHeightJS.report` (and its early
`requestFit` gate), `_postDisclosureHeightJS`, and `fitViewportJS`'s `postAfterWiden` re-reads.
Related: memory 037 (render pipeline, ADR-IOS-039), memory 136 (rule hidden behind text).

## Symptom

A report generator's HTML export (a `<style>` rule `div.<class> div {position:absolute}`, every
section a `div` with `top`/`left`/`width:720px`/`height`) opened to an empty card, and a refetch did
not help. Device log: `HeightDiag onload body: scroll=0 offset=0 rectH=0.00` while
`html: scroll=1070`; the body's one child `DIV rect=288x0.0`; `overflowingDescendants` listed the
blocks below the body with `pos=absolute`.

## Cause

Every height read used `document.body.scrollHeight` and the body's bounding rect, never
`documentElement.scrollHeight`, which carries the layout-viewport floor (memory 037, height arm). An
absolutely positioned element with no positioned ancestor belongs to the initial containing block
(the viewport), so it counts in the root's scrollable overflow and not in the body's. With no in-flow
content the body measured 0, `report()` never posted (`h > 0` fails, and the early `requestFit` waited
for `body.scrollHeight > 1`), and the card kept its seed height. The width fit was already right:
`measureMaxRight` reads element rects, so the 720px blocks still widen the layout viewport.

## Fix

One shared measure, `window.__tmMeasureBodyHeight()`, returns `{ h, scroll, rect }`. `h` is the
existing body measurement (`rect > 0 && rect < scroll ? rect : scroll`). Only when that is 0 does it
scan the body's elements and take the lowest bottom edge of any rendered one (non-zero width and
height) below the body's top. Emails with in-flow content keep the body measurement and pay nothing
extra. Measured on macOS WebKit with the wrapper's CSS (probe, 2026-11-28): the report fixture gives
`h=1030` (body scroll 0, rect 0); with a sender `body{border-top:12px}` too (rect 12, scroll 0, so the
body measurement is 0); a static paragraph above the blocks gives `h=18` (see the limit below).

**Rejected: `position: relative` on the wrapper's `body`.** It makes the body the containing block, so
the blocks count in `body.scrollHeight` with no script change, but it moves every absolutely
positioned element of an email whose sender styles the body with a border or padding: the containing
block becomes the body's padding edge. The `EmailRuleBehindTextTests.bodyRuleHiddenBehindText` fixture
(a 12px body top border with a label at `top:0` over it) shows it: the label moves 12px down, off the
rule it hides (Codex review r1). The scan changes nothing for any email whose body has a height.

**Known limits (not fixed, unreported):**
- An email with some in-flow content AND absolutely positioned blocks below it still measures only
  the in-flow part (the body measurement is non-zero, so no scan).
- The scan reads element boxes, not what is painted: a block clipped by an `overflow:hidden` or
  `clip` ancestor still counts at its full height, leaving blank space under the content.

## Tests

`EmailAbsoluteLayoutHeightTests.absolutelyPositionedEmailIsSizedToItsContent` (production
`HostedRenderView`, a fresh message key, light mode): the card holds the whole lower section at
WebKit's own page scale (`scrollView.zoomScale`, not the fit's stamp), with at most 4pt of slack; the
720px layout is scaled below 1x with the right-edge marker inside the card; and a snapshot shows both
green markers (bottom and right edge) painted. Red on the pre-fix code (the card never gets a height).
`EmailRenderPipelineTests.monitorRequestsEarlyFit` / `monitorPostsScrollAndRect` pin that the monitor
calls the shared measure.
