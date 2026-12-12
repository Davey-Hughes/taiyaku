-- The versions a pair was scored under, fingerprint::VERSION and
-- volume_match::SCORER_VERSION: a pair counts as scored only under its own,
-- so a build that prints or scores another way scores each pair again on its
-- next lookup, and the match pass reads match_lookup's versions from now on.
-- Every row already stored was scored under version 1 of both, the only
-- versions there have been.
ALTER TABLE content_match ADD COLUMN fingerprint_version INTEGER NOT NULL DEFAULT 1;
ALTER TABLE content_match ADD COLUMN scorer_version INTEGER NOT NULL DEFAULT 1;
-- The libraries with matching on that reach a chapter's loose paths, as its
-- lookup read them (O778): ascending ids joined by commas. NULL says
-- nothing, so each chapter looked up before this migration is due once.
ALTER TABLE chapter_lookup ADD COLUMN libraries TEXT;
