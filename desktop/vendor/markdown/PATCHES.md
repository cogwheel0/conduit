# markdown 1.0.0, patched

A copy of `markdown` 1.0.0 (wooorm/markdown-rs) from crates.io (MIT, see
`license`), used through `[patch.crates-io]` in `desktop/Cargo.toml`, so GPUI's
text views and the app's own calls read with the same parser. Only `src/`, the
README, the licence and the manifest are kept, without its dev-dependencies and
its `rust-version`. The manifest says `publish = false`, so the licence notices
list the crate once (`packaging/notices`).

Its tests, the library's and ours, run in `desktop/` with
`cargo test -p markdown --lib --locked`; the workspace's tests leave them out.

## Changes

Each of the first five cures a text that made 1.0.0 panic or read what follows
wrongly. Other texts give the same tree.

1. `src/construct/list_item.rs`: a list item that ends in an unclosed block of
   code, math or HTML ends where the next one begins
   (wooorm/markdown-rs#299). Upstream's open pull request #267.
2. `src/construct/partial_whitespace.rs`: what a link's or an image's title has
   before a line break is no whitespace of the text (#300). The first half of the
   last commit of upstream's open pull request #207; the second half, which
   keeps such spaces elsewhere too, is left out.
3. `src/construct/gfm_autolink_literal.rs`: an email address in an image's title
   is no link. Upstream's open pull request #263.
4. `src/construct/gfm_table.rs`, `src/construct/document.rs`,
   `src/tokenizer.rs`: a table ends with its container, also where the next one
   begins with `<` (#301, Conduit's own), and a head row leaves nothing behind
   for a later table or HTML (upstream's open pull request #264).
   Left as it is: a line that begins with a tag never closed, right behind a list
   item (`- a`, then `<b _`), stands behind the list, not in the item. 1.0.0 does
   that behind most items; behind one like a table's head it no longer hides it.
5. `src/construct/heading_setext.rs`: a heading's underline that follows no
   paragraph, and so begins the next one, no longer breaks that one's own
   underline (#22, #210). Upstream's open pull request #287.
6. `src/guard.rs`, `src/lib.rs`, Conduit's own: `to_mdast` catches a panic of the
   parser and gives the text as it is written, as a tree like any other, so it is
   kept and not read again. `is_reading` lets a panic hook tell such a panic from
   one that ends the app. This needs `panic = "unwind"`, the default.

7. `src/nesting.rs`, `src/lib.rs`, `src/construct/document.rs`, `Cargo.toml`,
   Conduit's own: quotes, lists and footnotes are read up to 10 deep, marks in
   words up to 8, and a block of HTML up to 20. What is deeper is text. A block
   of HTML with more tags than that is counted with html5ever and
   markup5ever_rcdom, in the versions gpui-base brings into the app: nothing new
   is downloaded or shipped.

Drop this copy once a release has the first five, and see then whether the guard
and the limit are still wanted.
