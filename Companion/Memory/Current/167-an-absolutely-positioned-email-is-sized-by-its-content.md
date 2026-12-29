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
take the lowest bottom edge of any rendered element in the body (non-zero width and height), in
document coordinates: the card shows the document from its top, so a sender's body margin or border
is not subtracted (an earlier draft measured from the body's top and cut that much off the bottom).
Emails with in-flow content keep the body measurement and pay nothing extra. Measured on macOS WebKit
with the wrapper's CSS (probe, 2026-11-28): the report fixture gives `h=1030` (body scroll 0, rect
0); a sender `body{margin-top:40px}` with a block ending at 300px gives 300; a static paragraph above
the blocks gives `h=50` (see the limit below).

**It reads boxes, not paint, on purpose.** A block cut off by an ancestor's `overflow`, or hidden
with `visibility`, still counts in full, so such an email can get blank space below its content but
never loses any. Following CSS clipping instead was built and reviewed (2026-11-28): clip by
`overflow-y`, then by containing block (absolute escapes a static clipper; fixed escapes all but a
transformed one), then `display: contents`. Each added rule exposed another sender CSS shape where
the walk cut visible content off: an inline `position:relative; overflow:hidden` span (overflow does
not apply to inline boxes, yet it holds absolute children), the individual `translate`/`rotate`/
`scale` properties, and more unread containing-block triggers (`filter`, `perspective`, `contain`,
`will-change`). Under-measuring hides mail; over-measuring leaves blank space. The walk stays the
plain lowest-box scan.

**Late images.** The body never resizes in such an email, so `monitorHeightJS`'s `ResizeObserver`
stays silent when an image grows a block. The monitor's image wakeup used to attach a listener per
image and skip any image that was `complete` at document end, which includes every remote image
before `deferredImageLoadJS` swaps its `src` in. It is now one capture-phase `load`/`error` listener
on the document (those events do not bubble, but they capture), so it hears every image: in flight,
swapped in later, or added by the sender's markup later. (`fixImageAspectRatioJS` reports only when
it corrects a distorted image, so a proportional late image had no wakeup at all.) A burst of
settles (the deferred loader swaps every remote image in one pass) shares one pending 50ms re-read,
so a sender's many images cost one walk, not one per image; the slot clears as it runs, so a later
settle gets its own.

**Text lines.** An element box ends where the element's height says, but text can overflow it: a
fixed-height block (an exporter sized it for its own font, and iOS wraps more lines) has line boxes
below its border box and no descendant element to carry them, so the element walk alone ended at
the block and cut the last lines off. The scan also reads one `Range` over the body's contents,
whose bounding rectangle covers every text line box at any depth (and the top-level element boxes).
Probe on macOS WebKit: a 20px block with wrapping text measured 20 before and 119 after (the last
glyph's bottom).

**A closed `<details>`.** WebKit still lays out the content of a closed `<details>` (probe: the
hidden 300px block reports its full rectangle, and its text its line box), so it counts while the
section is closed and opening it changes nothing; there is no wakeup for `toggle`. The cost is
blank space under a closed section, the same direction as clipped blocks. A `toggle` wakeup was
built and then deleted when the probe showed the measure never changes on toggle. If a WebKit release stops laying out closed content, the measure case for it
turns red before opened text could be cut off. A sender rule that hides the closed content
(`display: none`) removes its boxes, so opening it then grows the block with no wakeup: ios#1691 (accepted, `IOS-UI-009`).

**The monitor keeps its dedup, by height and layout width (2026-12-27, ios#2321).** `report()` drops a
measurement whose height and layout width both equal the last ones it posted. Until then it compared the
height alone, but the card's height is the page's height at the scale of its layout width. A turned email
of a fixed size measured the same CSS height, posted nothing and kept the card height from before the
turn, which cut its end off on the email screen. In the attached email's sheet the page posted its new
height with the old width first, and the same height with the right width was then dropped. Deleting the
dedup was tried in ios#1680: it also fixes an A -> B -> A sequence where another producer moved the card
at the same width, but it changes the path for every email. That sequence stays ios#1690 (accepted,
`IOS-UI-009`). An opening whose card widens after the first post can now post twice, with the same card.

**A box with its width cap lifted keeps its width at every fit (2026-12-28, ios#2352).** `fitViewportJS` has two
steps for wide blocks. The strip sets `width:auto` on a `div`, `p`, `section` or `hr` wider than the card; the lift takes
the wrapper's `max-width: 100%` off an absolute box inside an absolute or fixed box (the page box of a report export, whose
outer box is about 1px wide). At the first fit the page box was still capped and passed the strip. After a turn it was 720px
wide, the strip took its width, and a box that holds only absolute boxes shrank to nothing: the email was blank until it was
opened again. Both steps now read one list, `boxesInAbsoluteBoxes`, and the strip leaves those boxes alone. It also leaves such
a box alone at the first fit if it is already wider than the card there (a `min-width`, or a containing block wider than the
card), up to the screen's width: `constrainWidthsJS` takes the width of any wider box before the fit. An absolute box that
isn't in another one is still stripped.

**The list is made before any width is read, and must stay so (2026-12-28, ios#2354).** `viewportResetJS` puts the viewport back
to the device's width, but the first layout read after it can still give the page's old, wide layout. The strip used to read the
first box's width as its first step: it saw the old width, took it, and a report's first box shrank to nothing. A picture that came
late and stuck out of that box (at most 100% of it) was then 0 wide, also when the email was opened again. Measured on the email screen:
18 of 18 pictures lost before the list, 0 of 18 with it; in a web view of its own, a trial that read each width first and asked for the containing block
afterwards still lost 20 of 20. The list reads `offsetParent`, a layout of its own, for every absolute box.

**Rejected: `position: relative` on the wrapper's `body`.** It makes the body the containing block, so
the blocks count in `body.scrollHeight` with no script change, but it moves every absolutely
positioned element of an email whose sender styles the body with a border or padding: the containing
block becomes the body's padding edge. The `EmailRuleBehindTextTests.bodyRuleHiddenBehindText` fixture
(a 12px body top border with a label at `top:0` over it) shows it: the label moves 12px down, off the
rule it hides. The scan changes nothing for any email whose body has a height.

**Accepted costs (not fixed):**
- An email with some in-flow content AND absolutely positioned blocks below it still measures only
  the in-flow part (the body measurement is non-zero, so no scan).
- Clipped or `visibility:hidden` blocks, and the content of a closed `<details>`, count in full
  (blank space below the content; see above).
- `fixImageAspectRatioJS` still reports once per corrected image (flag-guarded, at most once each);
  on an empty-bodied email each report is one walk. Transient, bounded by the image count.
- A sender stylesheet whose layout depends on the viewport height (a `height` media query that
  moves a block in or out of flow) can make the card alternate between two heights, since applying
  one height changes the viewport that picks the other. Equal-height dropping cannot stop an
  alternation. This is not new: an in-flow email with such a query loops the same way through the
  body's size observer. It is traced from source, not seen in real mail: ios#1688 (P5).
- Opening a sender `<details>` whose closed content the sender hides with `display: none`:
  ios#1691 (accepted, `IOS-UI-009`).
- A stale height after A -> B -> A at one width: ios#1690 (accepted, `IOS-UI-009`; the monitor's dedup, kept on
  purpose, see above).
- A height that arrives during a pinch-zoom is dropped by the native side and not replayed when the
  gesture ends. This affects every email, not only these: ios#1687 (P4).

## Tests

`EmailAbsoluteLayoutHeightTests` (production `HostedRenderView`, a fresh message key, light mode):
- `absolutelyPositionedEmailIsSizedToItsContent`: the card holds the whole lower section at
  WebKit's own page scale (`scrollView.zoomScale`, not the fit's stamp), with at most 4pt of slack;
  the 720px layout is scaled below 1x with the right-edge marker inside the card; and a snapshot
  shows both green markers (bottom and right edge) painted. Red on the pre-fix code (the card never
  gets a height). It also checks the first layout requested the early fit (`__tmFitRequested`).
- `measureFollowsTheLowestBox` (seven cases): a sender body margin; a block clipped by its parent
  still counting in full (never cut off); text overflowing a fixed-height block counting to its last
  line; a closed `<details>` counting its hidden content; and three controls (nothing rendered measures 0; in-flow
  content keeps the body measurement; an in-flow body whose box is shorter than its scroll height
  keeps the box height).
- `lateImageResizesTheCard` (loaded, and failed with a `[src]` height so the growth is fixed): a
  src-less image inside a block gets its `src` after the card is sized, its `load`/`error` is
  witnessed, and the card follows while the body stays empty.
- `imageBurstReadsOnce`: eight image `load` events in one turn cost exactly one height read, a
  later one exactly one more, and a `load` event from a non-image none.
- `quoteToggleResizesTheCard`: a real quote toggle inside an absolutely positioned block (body
  empty throughout); each click is one disclosure, and the card follows the block both ways.

`EmailHeightAfterTurnTests.aReportInOneBoxKeepsItsText` (email screen and chat card): a report in one clipping page box, in an
absolute box, in a fixed one and with a least width, is turned and turned back twice, and every text is hit at its place each
time. `anOrdinaryBoxIsNarrowed`: an absolute box in a `position:relative` wrapper and a hidden one aren't in the list, so the
email stays at full size. `aLatePictureIsShown`: a picture that comes late in a report's first or second box is 300 wide and both
boxes 720, also turned and turned back.

`EmailRenderPipelineTests.fitViewportPostWidenMeasuresAnEmptyBody` (JSContext widen harness, which
now installs the shared measure): with the body box empty, the widen's three delayed re-reads post
the content height at the widened viewport. Its timers queue, the page is scrolled, and the table
settles lower before each one runs, so each re-read must measure its own geometry, in document
coordinates (three distinct heights in callback order). `monitorRequestsEarlyFit` / `monitorPostsScrollAndRect`
pin that the monitor calls the shared measure; `renderStateIsUnreachableFromTheDocumentWorld` lists
`__tmMeasureBodyHeight` among the render globals (callable in the isolated world, undefined in the
document's).
