# 167 — An email made only of absolutely positioned blocks is sized by its content (ios#1680, 2026-11-28)

**Status:** Current. Applies to `_measureBodyHeightJS` (`window.__tmMeasureBodyHeight`, installed in
the document-start render bootstrap), its three callers, and `monitorHeightJS`'s image wakeup. Callers: `monitorHeightJS.report` (and its early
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
walk the body's elements and take the lowest painted bottom edge of any rendered one (non-zero width
and height), in document coordinates: the card shows the document from its top, so a sender's body
margin or border is not subtracted (an earlier draft measured from the body's top and cut that much
off the bottom; Codex review r2). An element inside an ancestor that clips vertically (`overflow-y`
other than `visible`) counts only up to that ancestor's bottom, and the clip follows CSS containing
blocks: an absolutely positioned element escapes a clipping ancestor unless that ancestor, or an
element between them, is positioned or transformed; a fixed one escapes every clipping ancestor
outside its nearest transformed one. A `display: contents` element has no box, so it neither clips
nor holds anything (its `position` is ignored); a `display: none` subtree is skipped. Emails with
in-flow content keep the body measurement and pay nothing extra. Measured on macOS WebKit with the
wrapper's CSS (probe, 2026-11-28): the report fixture gives `h=1030` (body scroll 0, rect 0); a
sender `body{margin-top:40px}` with a block ending at 300px gives 300; a block clipped by a
positioned 300px parent gives 300; a block under a static `overflow:hidden` parent gives its full
500, also through a `display:contents;position:relative` wrapper; a fixed block at 600-700px inside
a transformed 120px clipping section gives 120, and 700 without the transform; a static paragraph
above the blocks gives `h=50` (see the limit below).

**Late images.** The body never resizes in such an email, so `monitorHeightJS`'s `ResizeObserver`
stays silent when an image grows a block. The monitor's image wakeup used to attach a listener per
image and skip any image that was `complete` at document end, which includes every remote image
before `deferredImageLoadJS` swaps its `src` in. It is now one capture-phase `load`/`error` listener
on the document (those events do not bubble, but they capture), so it hears every image: in flight,
swapped in later, or added by the sender's markup later. Each fire still goes through `report()`'s
`lastH` dedup. (`fixImageAspectRatioJS` reports only when it corrects a distorted image, so a
proportional late image had no wakeup at all.) A burst of settles (the deferred loader swaps every
remote image in one pass) shares one pending 50ms re-read, so a sender's many images cost one walk,
not one per image; the slot clears as it runs, so a later settle gets its own.

**Same height, new viewport.** `report()` used to drop a post whose CSS height equalled the last one.
Fixed-size content (these reports) keeps its CSS height through a width re-fit (the card widens, the
viewport resets, and no widen is needed any more), but its point height changes with the viewport,
so the card kept the old point height and cut the bottom off. The dedup now compares height AND
viewport; Swift already drops a post whose point height is unchanged.

**Rejected: `position: relative` on the wrapper's `body`.** It makes the body the containing block, so
the blocks count in `body.scrollHeight` with no script change, but it moves every absolutely
positioned element of an email whose sender styles the body with a border or padding: the containing
block becomes the body's padding edge. The `EmailRuleBehindTextTests.bodyRuleHiddenBehindText` fixture
(a 12px body top border with a label at `top:0` over it) shows it: the label moves 12px down, off the
rule it hides (Codex review r1). The scan changes nothing for any email whose body has a height.

**Known limits (not fixed, unreported):**
- An email with some in-flow content AND absolutely positioned blocks below it still measures only
  the in-flow part (the body measurement is non-zero, so no scan).
- The walk reads boxes and the `overflow` clip only: `clip-path`, `clip` and masks are not read, so
  a block hidden that way still counts at its full height; of the properties that make an element
  hold fixed or absolute descendants, only `position` and `transform` are read (`filter`,
  `perspective`, `contain`, `will-change` are not).
- `fitViewportJS`'s delayed `postAfterWiden` re-reads use the shared measure but have no test of
  their own: they exist for WebKit's stale layout right after a viewport widen, which no fixture
  reproduces on demand, and absolutely positioned fixed-size blocks do not reflow with the widen.

## Tests

`EmailAbsoluteLayoutHeightTests` (production `HostedRenderView`, a fresh message key, light mode):
- `absolutelyPositionedEmailIsSizedToItsContent`: the card holds the whole lower section at
  WebKit's own page scale (`scrollView.zoomScale`, not the fit's stamp), with at most 4pt of slack;
  the 720px layout is scaled below 1x with the right-edge marker inside the card; and a snapshot
  shows both green markers (bottom and right edge) painted. Red on the pre-fix code (the card never
  gets a height).
  It also checks the first layout requested the early fit (`__tmFitRequested`).
- `measureFollowsThePaintedBottom` (eight cases): a sender body margin, a positioned clipping
  parent, a static clipping parent the block escapes (also through a boxless `display:contents`
  wrapper), a fixed block inside a transformed clipping parent and its untransformed control, and
  two controls (nothing rendered measures 0; in-flow content keeps the body measurement).
- `lateImageResizesTheCard` (loaded and failed): a src-less image inside a block gets its `src`
  after the card is sized and changes the block while the body stays empty; the card follows.
- `imageBurstReadsOnce`: eight images settling together cost at most four height reads (one in
  practice), and a `load` event from a non-image reads nothing.
- `sameHeightNewViewportResizesTheCard`: the fit's layout-viewport stamp is moved by hand and the
  monitor asked to report; the card takes the new point height.
- `quoteToggleResizesTheCard`: a real quote toggle inside an absolutely positioned block (body
  empty throughout); each click is one disclosure, and the card follows the block both ways.

`EmailRenderPipelineTests.monitorRequestsEarlyFit` / `monitorPostsScrollAndRect` pin that the monitor
calls the shared measure; `renderStateIsUnreachableFromTheDocumentWorld` lists
`__tmMeasureBodyHeight` among the render globals (callable in the isolated world, undefined in the
document's).
