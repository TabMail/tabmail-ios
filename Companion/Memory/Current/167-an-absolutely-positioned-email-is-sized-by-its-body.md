# 167 — An email made only of absolutely positioned blocks is sized by its body (ios#1680, 2026-11-28)

**Status:** Current. Applies to the `body` rule in `EmailHTMLWrapper.wrapHTML` and to every height
read in `AutoSizingHTMLView` (`monitorHeightJS.report`, `_postDisclosureHeightJS`, the fit settle
re-read). Related: memory 037 (render pipeline, ADR-IOS-039).

## Symptom

A report generator's HTML export (a `<style>` rule `div.<class> div {position:absolute}`, every
section a `div` with `top`/`left`/`width:720px`/`height`) opened to an empty card, and a refetch
did not help. Device log: `HeightDiag onload body: scroll=0 offset=0 rectH=0.00` while
`html: scroll=1070`; the body's one child `DIV rect=288x0.0`; `overflowingDescendants` listed the
blocks below the body with `pos=absolute`.

## Cause

Every height read uses `document.body.scrollHeight` (and the body's bounding rect), never
`documentElement.scrollHeight`, which carries the layout-viewport floor (memory 037, height arm).
An absolutely positioned element with no positioned ancestor belongs to the initial containing block
(the viewport), so it counts in the root's scrollable overflow and not in the body's. With no in-flow
content the body is 0px tall, `report()` never posts (`h > 0` fails, and the early `requestFit`
waits for `body.scrollHeight > 1`), and the card keeps its seed height.

## Fix

`position: relative` on the wrapper's `body` rule. The body becomes the containing block of such
elements, so they count in `body.scrollHeight`. Measured on macOS WebKit with the wrapper's CSS
(probe, 2026-11-28): body scrollHeight 0 → 1030 for blocks ending at 1030px, html scrollHeight
1030 both ways. The width fit was already right: `measureMaxRight` reads rects, which do not depend
on the containing block, and the 720px blocks still widen the layout viewport.

Why this is safe for other emails:
- The body starts at the viewport's top-left corner (html and body have no margin or padding) and
  has the same width, so `top`/`left`/`right` offsets land where they did. Only a `bottom` offset
  or a percentage height moves: it now resolves against the body's content height rather than the
  viewport height, which in steady state is the card height, so it was the same number anyway.
- No `z-index`, so no new stacking context; `offsetParent` was already the body.
- The height choice `rect > 0 && rect < scroll ? rect : scroll` still takes the body's rect for any
  email with in-flow content, so for those the measured height is unchanged even when an absolutely
  positioned element now raises the scrollHeight. Only a body whose box is 0px tall changes, from
  0 (blank) to its content.

**Known limit (not fixed):** an email with some in-flow content AND absolutely positioned blocks
below it still measures only the in-flow part, because of that rect preference. No such email has
been reported.

## Tests

`EmailAbsoluteLayoutHeightTests.absolutelyPositionedEmailIsSizedToItsContent` (production
`HostedRenderView`): the card covers the lowest block, the text is revealed inside it, and the 720px
layout is scaled to the card width. Red on the pre-fix wrapper (the card never gets a height).
