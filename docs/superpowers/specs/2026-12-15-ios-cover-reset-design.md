# iOS library-scoped cover reset

When a series is shown in a Taiyaku library, that library's stored cover URL is
authoritative, including `nil`. A successful catalog write replaces the scoped
URL with the incoming value even when it is `nil`; scoped reads return that value.
Global and sibling library cover selection and author handling keep their
existing rules. This supersedes the scoped cover `COALESCE` in the
[iOS sidebar design](2026-12-14-ios-sidebar-libraries-browse-parity-design.md#catalogstore-operations-catalogstoreswift).

Standalone book grid tiles prefer a downloaded thumbnail. In a Taiyaku library,
the next choice is the scoped card's cover URL; a missing URL shows the title
placeholder. In All Libraries and single-source views, the volume cover still
takes priority over the card's cover URL.

The scoped Series Detail header prefers the series cover. During hydration,
the client already projects the first same-library volume artwork onto the
series when it has no cover of its own. With no scoped series cover, the header
uses the first volume's downloaded thumbnail or the title placeholder. The
unscoped header still falls back to the first volume's preferred cover.

## Approaches

Use the scoped URL so clearing it stops the app from requesting the stale or
global cover. Purging the image cache would reload the wrong URL. Keeping the
client's same-library volume fallback preserves artwork the selected library
supplies. The change needs no migration or cache purge.
