-- Custom cover digests uploaded via the WebUI, stored on disk beside the database.
ALTER TABLE series ADD COLUMN custom_cover_sha256 TEXT;
ALTER TABLE work ADD COLUMN custom_cover_sha256 TEXT;
ALTER TABLE edition ADD COLUMN custom_cover_sha256 TEXT;
