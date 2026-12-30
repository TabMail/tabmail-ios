# IOS-UI-011

- Register classification: `accepted`
- New post-freeze record (2026-12-29) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-29, #2394, closed as *not planned*).** On iOS 26.0 an email can stay too large
for its card when it is fitted again after a pinch. Later versions of iOS do it right.

## Subsystem and search terms

pinch; zoom; right side cut off; email too large; picture loads late; turned phone; iOS 26.0; `zoomScale`;
`resetAndFit`; `fitViewportJS`; `AutoSizingHTMLView`; #2394

## The behaviour

The right side of the email is cut off. Measured with real pinches in the simulator, in two cases:

1. A picture that makes the email wider arrives after a pinch.
2. A wide email is pinched, then the phone is turned and turned back.

iOS 26.5 and 27.2 show both right. iOS 26.1 to 26.4 were not measured.

## Why accepted, not fixed

After a pinch, iOS 26.0 doesn't set the new size when the page asks for it. Setting it ourselves works only once the
email has been drawn at the wrong size, so it would visibly jump a second time. Nothing is lost: the email is complete.
