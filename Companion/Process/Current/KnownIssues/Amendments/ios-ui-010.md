# IOS-UI-010

- Register classification: `accepted`
- New post-freeze record (2026-12-29) added through the amendment surface; no row in the
  hash-pinned archive and therefore no original row hash.

## Status

📋 **ACCEPTED LIMITATION (2026-12-29, #2355, closed as *not planned*).** A picture beside text in an
email's table can be shown much too small, or not at all, in some newsletters.

## Subsystem and search terms

small picture; missing picture; newsletter; table squeezed to the card; `constrainWidthsJS`;
`img { max-width: 100% !important }`; `EmailHTMLWrapper`; `AutoSizingHTMLView`; #2355

## The behaviour

A table wider than the phone is squeezed to the card. The wrapper's width limit for pictures lets a
picture shrink as far as the text beside it wants, so the text takes the room. In 25 of 643 emails
made from public templates at least one picture was gone or under two thirds of the size it could have.

## Why accepted, not fixed

Four rules that give such a picture more room were tried, and each one broke another layout:

- a style rule alone made many more emails worse than better;
- a least width on the picture let it pass a small box or a limit its sender set;
- a least width on its table cell broke words in attached emails, and dropped text below the picture
  where a sender lays the cells out as blocks;
- the same only in real table rows still pushed down a table that stood beside another one, and cut
  off columns made of `div`s on the right.

A cut-off email is worse than a small picture.
